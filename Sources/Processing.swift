import Foundation

struct EqualizerSettings: Codable, Equatable, Sendable {
    static let frequencies: [Double] = [100, 300, 1_000, 3_000, 8_000]
    var gains: [Double] = [0, 0, 0, 0, 0]

    var valid: Bool {
        gains.count == Self.frequencies.count && gains.allSatisfy { (-12...12).contains($0) }
    }

    var isFlat: Bool { gains.allSatisfy { $0 == 0 } }
}

enum EqualizerPreset: String, CaseIterable {
    case bass = "Bass boost"
    case voice = "Voice clarity"
    case treble = "Treble boost"

    var settings: EqualizerSettings {
        switch self {
        case .bass: EqualizerSettings(gains: [5, 2, 0, 0, 0])
        case .voice: EqualizerSettings(gains: [-3, -2, 1, 4, 1])
        case .treble: EqualizerSettings(gains: [0, 0, 0, 2, 5])
        }
    }
}

struct ProcessingSettings: Equatable, Sendable {
    var dynamics: AudioSettings?
    var equalizer: EqualizerSettings?

    var isBypassed: Bool { dynamics == nil && (equalizer?.isFlat ?? true) }
}

private struct EQBand {
    private let b0: Double
    private let b1: Double
    private let b2: Double
    private let a1: Double
    private let a2: Double
    private var z1 = SIMD2<Double>.zero
    private var z2 = SIMD2<Double>.zero

    init(frequency: Double, gain: Double, rate: Double) {
        if gain == 0 || frequency >= rate * 0.48 {
            (b0, b1, b2, a1, a2) = (1, 0, 0, 0, 0)
            return
        }
        // RBJ Audio EQ Cookbook peaking filter, Q = 0.9.
        let angle = 2 * .pi * frequency / rate
        let amplitude = pow(10, gain / 40)
        let alpha = sin(angle) / 1.8
        let a0 = 1 + alpha / amplitude
        b0 = (1 + alpha * amplitude) / a0
        b1 = -2 * cos(angle) / a0
        b2 = (1 - alpha * amplitude) / a0
        a1 = b1
        a2 = (1 - alpha / amplitude) / a0
    }

    mutating func process(_ input: SIMD2<Double>) -> SIMD2<Double> {
        let output = input * b0 + z1
        z1 = input * b1 - output * a1 + z2
        z2 = input * b2 - output * a2
        return output
    }
}

final class AudioProcessor {
    private let rate: Double
    private let leveler: Leveler
    private var settings: ProcessingSettings
    private var bands: [EQBand]
    private var headroom: Double

    init(rate: Double, settings: ProcessingSettings) {
        self.rate = rate
        self.settings = settings
        leveler = Leveler(rate: rate, settings: settings.dynamics ?? AudioSettings())
        bands = Self.makeBands(settings.equalizer, rate: rate)
        headroom = Self.headroom(for: settings, rate: rate)
    }

    // Reconfiguration runs only on the IO callback; the fixed bank never grows there.
    func configure(_ next: ProcessingSettings) {
        if settings.equalizer != next.equalizer {
            for (index, frequency) in EqualizerSettings.frequencies.enumerated() {
                bands[index] = EQBand(frequency: frequency, gain: next.equalizer?.gains[index] ?? 0, rate: rate)
            }
        }
        if let dynamics = next.dynamics, dynamics != settings.dynamics {
            if settings.dynamics == nil { leveler.reset() }
            leveler.configure(dynamics)
        }
        headroom = Self.headroom(for: next, rate: rate)
        settings = next
    }

    func process(_ left: Float, _ right: Float) -> SIMD2<Float> {
        var signal = SIMD2(left.isFinite ? Double(left) : 0, right.isFinite ? Double(right) : 0)
        if let equalizer = settings.equalizer, !equalizer.isFlat {
            for index in bands.indices {
                signal = bands[index].process(signal)
            }
            signal *= headroom
        }
        if settings.dynamics != nil {
            return leveler.process(Float(signal.x), Float(signal.y))
        }
        return SIMD2(Float(signal.x), Float(signal.y))
    }

    private static func makeBands(_ settings: EqualizerSettings?, rate: Double) -> [EQBand] {
        EqualizerSettings.frequencies.enumerated().map {
            EQBand(frequency: $0.element, gain: settings?.gains[$0.offset] ?? 0, rate: rate)
        }
    }

    private static func headroom(for settings: ProcessingSettings, rate: Double) -> Double {
        guard settings.dynamics == nil, let eq = settings.equalizer else { return 1 }
        var boost = 0.0
        for (index, frequency) in EqualizerSettings.frequencies.enumerated() where frequency < rate * 0.48 {
            boost += max(0, eq.gains[index])
        }
        return pow(10, -boost / 20)
    }
}
