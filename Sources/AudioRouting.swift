import CoreAudio
import Foundation
import Synchronization

struct SelectedApp: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let path: String

    init?(_ url: URL) {
        guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
              id != Bundle.main.bundleIdentifier else { return nil }
        self.id = id
        name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? url.deletingPathExtension().lastPathComponent
        path = url.resolvingSymlinksInPath().path
    }
}

struct AudioFailure: LocalizedError {
    let operation: String
    let status: OSStatus?

    init(_ operation: String, _ status: OSStatus? = nil) {
        self.operation = operation
        self.status = status
    }

    var errorDescription: String? {
        let message = localized(operation)
        if let status { return "\(message) (Core Audio \(status))" }
        return message
    }
}

private func check(_ status: OSStatus, _ operation: String) throws {
    guard status == noErr else { throw AudioFailure(operation, status) }
}

private func address(
    _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope
) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

private func property<T>(
    _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) throws -> T {
    var key = address(selector, scope)
    var size = UInt32(MemoryLayout<T>.size)
    var value = initial
    let status = withUnsafeMutableBytes(of: &value) {
        AudioObjectGetPropertyData(object, &key, 0, nil, &size, $0.baseAddress!)
    }
    try check(status, "Could not read the audio device property")
    return value
}

private func list(
    _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
) throws -> [AudioObjectID] {
    var key = address(selector, scope)
    var size: UInt32 = 0
    try check(AudioObjectGetPropertyDataSize(object, &key, 0, nil, &size), "Could not determine the Core Audio list size")
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    if ids.isEmpty { return [] }
    let status = ids.withUnsafeMutableBytes {
        AudioObjectGetPropertyData(object, &key, 0, nil, &size, $0.baseAddress!)
    }
    try check(status, "Could not read the Core Audio list")
    return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
}

private func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    let value = try? property(object, selector, nil as Unmanaged<CFString>?)
    return value.map { $0.takeRetainedValue() as String }
}

private enum AudioProcessOwner {
    private typealias ResponsiblePID = @convention(c) (pid_t) -> pid_t
    private static let webKitPath = "/System/Library/Frameworks/WebKit.framework"
    private static let resolvedWebKitPath = URL(fileURLWithPath: webKitPath).resolvingSymlinksInPath().path

    // WebKit XPC services live outside the host app's bundle and are parented by launchd.
    // This macOS SPI is optional. Unresolved services are left out of the tap.
    private static let responsiblePID: ResponsiblePID? = {
        guard let handle = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(handle) }
        guard let symbol = dlsym(handle, "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(symbol, to: ResponsiblePID.self)
    }()

    static func matches(pid: pid_t, identifier: String?, apps: [SelectedApp]) -> Bool {
        if let identifier, apps.contains(where: { $0.id == identifier }) { return true }
        guard let executable = executablePath(pid) else { return false }
        if apps.contains(where: { executable.hasPrefix($0.path + "/Contents/") }) { return true }
        guard identifier?.hasPrefix("com.apple.WebKit.") == true,
              executable.hasPrefix(webKitPath + "/") || executable.hasPrefix(resolvedWebKitPath + "/"),
              let owner = responsiblePID?(pid), owner > 1, owner != pid,
              let host = executablePath(owner) else { return false }
        return apps.contains { host.hasPrefix($0.path + "/Contents/") }
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return path.withUnsafeBufferPointer { String(validatingCString: $0.baseAddress!) }
    }
}

enum AudioScope: String {
    case selected
    case system
}

struct Route: Equatable, Sendable {
    let scope: AudioScope
    // Included process IDs in selected mode, excluded process IDs in system mode.
    let processes: [AudioObjectID]
    let output: AudioObjectID
    let rate: Double

    static func find(for apps: [SelectedApp], scope: AudioScope = .selected) throws -> Route? {
        if scope == .selected, apps.isEmpty { return nil }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var excludesSelf = false
        let processes = try list(system, kAudioHardwarePropertyProcessObjectList).filter { process in
            guard let pid = try? property(process, kAudioProcessPropertyPID, pid_t(0)),
                  pid > 0 else { return false }
            let identifier = string(process, kAudioProcessPropertyBundleID)
            if scope == .system {
                if pid == getpid() {
                    excludesSelf = true
                    return true
                }
                return identifier != nil && identifier == Bundle.main.bundleIdentifier
            }
            return pid != getpid() && AudioProcessOwner.matches(pid: pid, identifier: identifier, apps: apps)
        }.sorted()
        if scope == .system, !excludesSelf {
            throw AudioFailure("Could not exclude Sound Balancer's own output")
        }
        if processes.isEmpty { return nil }
        let output = try property(system, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
        guard output != 0 else { throw AudioFailure("System output is unavailable") }
        let rate = try property(output, kAudioDevicePropertyNominalSampleRate, Float64(0))
        guard rate.isFinite, (8_000...384_000).contains(rate) else {
            throw AudioFailure("The system output sample rate is unsupported")
        }
        return Route(scope: scope, processes: processes, output: output, rate: rate)
    }
}

struct AudioLevels: Equatable {
    let input: Float
    let output: Float
    var hasSignal: Bool { max(input, output) > -110 }
    var change: Float? { min(input, output) > -110 ? output - input : nil }

    static func combined(_ levels: [AudioLevels]) -> AudioLevels? {
        if levels.count < 2 { return levels.first }
        // Summing powers shows activity across routes without reading back the device output.
        func total(_ path: KeyPath<AudioLevels, Float>) -> Float {
            let power = levels.reduce(0) { $0 + pow(10, $1[keyPath: path] / 10) }
            return 10 * log10(max(power, 1e-12))
        }
        return AudioLevels(input: total(\.input), output: total(\.output))
    }
}

struct TapStreamFormat {
    enum Error: LocalizedError {
        case unsupportedPCM
        case mismatchedSampleRates

        var errorDescription: String? {
            switch self {
            case .unsupportedPCM: localized("The audio device format is unsupported")
            case .mismatchedSampleRates: localized("The audio tap and system output have different sample rates")
            }
        }
    }

    let channels: Int
    let sampleRate: Double

    init(input: AudioStreamBasicDescription, outputs: [AudioStreamBasicDescription]) throws {
        guard (1...2).contains(input.mChannelsPerFrame), !outputs.isEmpty,
              ([input] + outputs).allSatisfy({
                  $0.mFormatID == kAudioFormatLinearPCM && $0.mBitsPerChannel == 32
                      && $0.mFormatFlags & kAudioFormatFlagIsFloat != 0
                      && $0.mChannelsPerFrame > 0 && $0.mBytesPerFrame == 4 * $0.mChannelsPerFrame
                      && (8_000...384_000).contains($0.mSampleRate)
              }) else { throw Error.unsupportedPCM }
        guard outputs.allSatisfy({ abs($0.mSampleRate - input.mSampleRate) < 1 }) else {
            throw Error.mismatchedSampleRates
        }
        channels = Int(input.mChannelsPerFrame)
        sampleRate = input.mSampleRate
    }
}

private final class Renderer: @unchecked Sendable {
    let levels = Atomic<UInt64>(0)
    let spectrum: OutputSpectrum?
    private let tapIndex: Int
    private let inputChannels: Int
    private let outputLayout: [Int]
    private let processor: AudioProcessor
    private let pendingSettings = Mutex<ProcessingSettings?>(nil)
    private let meterFrames: Int
    private var inputPower = 0.0
    private var outputPower = 0.0
    private var framesMeasured = 0

    init(tapIndex: Int, outputLayout: [Int], format: TapStreamFormat, settings: ProcessingSettings) {
        self.tapIndex = tapIndex
        inputChannels = format.channels
        self.outputLayout = outputLayout
        processor = AudioProcessor(rate: format.sampleRate, settings: settings)
        meterFrames = Int(format.sampleRate / 8)
        spectrum = OutputSpectrum(rate: format.sampleRate)
    }

    func render(_ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>) {
        if let update = pendingSettings.withLockIfAvailable({ state in
            defer { state = nil }
            return state
        }) ?? nil {
            processor.configure(update)
        }
        let outputs = UnsafeMutableAudioBufferListPointer(output)
        for buffer in outputs {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }

        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard inputs.indices.contains(tapIndex), inputs[tapIndex].mNumberChannels == inputChannels,
              let source = inputs[tapIndex].mData?.assumingMemoryBound(to: Float.self),
              !outputs.isEmpty, outputs[0].mNumberChannels == outputLayout[0],
              let first = outputs[0].mData?.assumingMemoryBound(to: Float.self) else {
            levels.store(0, ordering: .relaxed)
            spectrum?.reset()
            return
        }

        let width = outputLayout[0]
        let inputStride = MemoryLayout<Float>.stride * inputChannels
        var frames = min(Int(inputs[tapIndex].mDataByteSize) / inputStride, Int(outputs[0].mDataByteSize) / (4 * width))
        var second: UnsafeMutablePointer<Float>?
        if width == 1, outputLayout.count > 1, outputs.count > 1, outputs[1].mNumberChannels == 1 {
            second = outputs[1].mData?.assumingMemoryBound(to: Float.self)
            if second != nil { frames = min(frames, Int(outputs[1].mDataByteSize) / 4) }
        }

        let analyzer = spectrum.flatMap { $0.enabled.load(ordering: .relaxed) ? $0 : nil }
        if analyzer == nil { spectrum?.reset() }
        for frame in 0..<frames {
            let start = frame * inputChannels
            let left = source[start]
            let right = source[start + inputChannels - 1]
            let sample = processor.process(left, right)
            if width > 1 {
                first[frame * width] = sample.x
                first[frame * width + 1] = sample.y
            } else if let second {
                first[frame] = sample.x
                second[frame] = sample.y
            } else {
                first[frame] = (sample.x + sample.y) * 0.5
            }
            if left.isFinite && right.isFinite {
                inputPower += (Double(left) * Double(left) + Double(right) * Double(right)) * 0.5
            }
            if width > 1 || second != nil {
                outputPower += (Double(sample.x) * Double(sample.x) + Double(sample.y) * Double(sample.y)) * 0.5
                analyzer?.append(sample)
            } else {
                let mono = Double(first[frame])
                outputPower += mono * mono
                analyzer?.append(SIMD2(repeating: first[frame]))
            }
        }
        framesMeasured += frames
        if framesMeasured >= meterFrames {
            let inputBits = Float(inputPower / Double(framesMeasured)).bitPattern
            let outputBits = Float(outputPower / Double(framesMeasured)).bitPattern
            levels.store(UInt64(inputBits) << 32 | UInt64(outputBits), ordering: .relaxed)
            inputPower = 0
            outputPower = 0
            framesMeasured = 0
        }
    }

    func configure(_ settings: ProcessingSettings) {
        pendingSettings.withLock { $0 = settings }
    }
}

// Setup finishes before the route is handed to the menu. The audio thread only touches Renderer.
final class AudioRouting: @unchecked Sendable {
    private var tap: AudioObjectID = 0
    private var device: AudioObjectID = 0
    private var callback: AudioDeviceIOProcID?
    private var started = false
    private var renderer: Renderer?

    var levels: AudioLevels {
        let packed = renderer?.levels.load(ordering: .relaxed) ?? 0
        let input = Float(bitPattern: UInt32(truncatingIfNeeded: packed >> 32))
        let output = Float(bitPattern: UInt32(truncatingIfNeeded: packed))
        return AudioLevels(input: 10 * log10(max(input, 1e-12)), output: 10 * log10(max(output, 1e-12)))
    }

    func configure(_ settings: ProcessingSettings) {
        renderer?.configure(settings)
    }

    var spectrumPowers: [Float] { renderer?.spectrum?.powers ?? [] }

    func setSpectrumEnabled(_ enabled: Bool) {
        renderer?.spectrum?.setEnabled(enabled)
    }

    init(route: Route, settings: ProcessingSettings) throws {
        do {
            try start(route, settings)
        } catch {
            stop()
            throw error
        }
    }

    deinit { stop() }

    private func start(_ route: Route, _ settings: ProcessingSettings) throws {
        try Task.checkCancellation()
        guard let outputUID = string(route.output, kAudioDevicePropertyDeviceUID) else {
            throw AudioFailure("Could not identify the system output")
        }
        let description = switch route.scope {
        case .selected: CATapDescription(stereoMixdownOfProcesses: route.processes)
        case .system: CATapDescription(stereoGlobalTapButExcludeProcesses: route.processes)
        }
        do {
            try connect(description, route: route, outputUID: outputUID, settings: settings)
        } catch TapStreamFormat.Error.mismatchedSampleRates {
            // A device-stream tap follows the output format when the stereo mix is on a different clock.
            stop()
            let outputStreams = try list(route.output, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
            guard outputStreams.count == 1 else { throw TapStreamFormat.Error.mismatchedSampleRates }
            let deviceTap = switch route.scope {
            case .selected: CATapDescription(processes: route.processes, deviceUID: outputUID, stream: 0)
            case .system: CATapDescription(excludingProcesses: route.processes, deviceUID: outputUID, stream: 0)
            }
            try connect(deviceTap, route: route, outputUID: outputUID, settings: settings)
        }
    }

    private func connect(_ description: CATapDescription, route: Route, outputUID: String, settings: ProcessingSettings) throws {
        try Task.checkCancellation()
        let physicalInputs = try list(route.output, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        description.name = "Sound Balancer"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        try check(AudioHardwareCreateProcessTap(description, &tap), "Could not create the process tap")
        guard let tapUID = string(tap, kAudioTapPropertyUID) else {
            throw AudioFailure("Could not identify the process tap")
        }
        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Sound Balancer",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: 1]],
            kAudioAggregateDeviceIsPrivateKey: 1
        ]
        try check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &device), "Could not create the playback route")

        let inputs = try list(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        let outputs = try list(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        guard inputs.count == physicalInputs.count + 1, let tapIndex = inputs.indices.last, !outputs.isEmpty else {
            throw AudioFailure("The route has no tap input or system output")
        }
        let tapFormat = try property(inputs[tapIndex], kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription())
        let outputFormats = try outputs.map {
            try property($0, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription())
        }
        let format = try TapStreamFormat(input: tapFormat, outputs: outputFormats)
        let renderer = Renderer(
            tapIndex: tapIndex, outputLayout: outputFormats.map { Int($0.mChannelsPerFrame) },
            format: format, settings: settings
        )
        self.renderer = renderer
        try check(AudioDeviceCreateIOProcIDWithBlock(&callback, device, nil) { _, input, _, output, _ in
            renderer.render(input, output)
        }, "Could not connect audio processing")
        guard let callback else { throw AudioFailure("Core Audio did not create the audio callback") }
        try enableOnlyTap(callback, inputCount: inputs.count, tapIndex: tapIndex)
        try Task.checkCancellation()
        try check(AudioDeviceStart(device, callback), "Could not start audio capture. Check the macOS permission")
        started = true
        try Task.checkCancellation()
    }

    private func enableOnlyTap(_ callback: AudioDeviceIOProcID, inputCount: Int, tapIndex: Int) throws {
        // The aggregate appends tap streams after physical inputs. Disable every physical input.
        if inputCount == 1 { return }
        let offset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!
        let size = offset + inputCount * MemoryLayout<UInt32>.stride
        let usage = UnsafeMutableRawPointer.allocate(
            byteCount: size, alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment
        )
        defer { usage.deallocate() }
        usage.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        usage.storeBytes(of: unsafeBitCast(callback, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        usage.storeBytes(of: UInt32(inputCount), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        usage.storeBytes(of: UInt32(1), toByteOffset: offset + tapIndex * MemoryLayout<UInt32>.stride, as: UInt32.self)
        var key = address(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        try check(AudioObjectSetPropertyData(device, &key, 0, nil, UInt32(size), usage), "Could not disable physical inputs")
    }

    private func stop() {
        if let callback {
            if started { AudioDeviceStop(device, callback) }
            AudioDeviceDestroyIOProcID(device, callback)
            self.callback = nil
        }
        if device != 0 {
            AudioHardwareDestroyAggregateDevice(device)
            device = 0
        }
        if tap != 0 {
            AudioHardwareDestroyProcessTap(tap)
            tap = 0
        }
    }
}
