import Foundation

struct AudioSettings: Codable, Equatable {
    var range = 6.0
    var attack = 15.0
    var hold = 20.0
    var release = 50.0
    var minimum = -24.0
    var maximum = -16.0

    var valid: Bool {
        (3...12).contains(range) && (5...2000).contains(attack)
            && (0...10000).contains(hold) && (50...10000).contains(release)
            && (-60...0).contains(minimum) && (-60...0).contains(maximum)
            && minimum < maximum
    }
}

enum AudioPreset: String, CaseIterable {
    case general = "General"
    case film = "Movies / YouTube"
    case music = "Music"
    case games = "Games"

    func apply(to settings: AudioSettings) -> AudioSettings {
        var result = settings
        switch self {
        case .general:
            (result.range, result.attack, result.hold, result.release) = (8, 60, 30, 100)
        case .film:
            result = AudioSettings(minimum: settings.minimum, maximum: settings.maximum)
        case .music:
            (result.range, result.attack, result.hold, result.release) = (10, 90, 100, 550)
        case .games:
            (result.range, result.attack, result.hold, result.release) = (8, 10, 50, 110)
        }
        return result
    }
}

final class Leveler {
    private struct Peak {
        var value: Double = 0
        var frame: Int = 0
    }

    private let rate: Double
    private var settings: AudioSettings
    private var cutRate = 0.0
    private var releaseRate = 0.0
    private var powerWindow: [Double]
    private let limiterRate: Double
    private var holdSamples = 0
    private let silencePower = pow(10.0, -55.0 / 10)
    private let ceiling = pow(10.0, -1.0 / 20)
    private var delay: [SIMD2<Double>]
    private var peaks: [Peak]
    private var position = 0
    private var frame = 0
    private var head = 0
    private var tail = 0
    private var holdRemaining = 0
    private var silentSamples = 0
    private var energy = 0.0
    private var powerPosition = 0
    private(set) var gainDB = 0.0
    private var limiterGain = 1.0

    init(rate: Double, settings: AudioSettings) {
        self.rate = rate
        self.settings = settings
        powerWindow = Array(repeating: 0, count: Int(ceil(rate * 0.020)))
        limiterRate = exp(-1 / (rate * 0.060))
        let latency = Int(ceil(rate * 0.005))
        delay = Array(repeating: .zero, count: latency)
        peaks = Array(repeating: Peak(), count: latency + 2)
        configure(settings)
    }

    func configure(_ settings: AudioSettings) {
        self.settings = settings
        cutRate = exp(-1 / (rate * settings.attack / 1000))
        releaseRate = exp(-1 / (rate * settings.release / 1000))
        holdSamples = Int((rate * settings.hold / 1000).rounded())
        holdRemaining = min(holdRemaining, holdSamples)
    }

    func reset() {
        for index in delay.indices { delay[index] = .zero }
        for index in powerWindow.indices { powerWindow[index] = 0 }
        position = 0
        frame = 0
        head = 0
        tail = 0
        holdRemaining = 0
        silentSamples = 0
        energy = 0
        powerPosition = 0
        gainDB = 0
        limiterGain = 1
    }

    func process(_ left: Float, _ right: Float) -> SIMD2<Float> {
        let input = SIMD2(left.isFinite ? Double(left) : 0, right.isFinite ? Double(right) : 0)
        let power = (input.x * input.x + input.y * input.y) * 0.5
        // A loud scene leaves the RMS window completely after 20 ms.
        energy += power - powerWindow[powerPosition]
        powerWindow[powerPosition] = power
        powerPosition = (powerPosition + 1) % powerWindow.count
        let averagePower = energy / Double(powerWindow.count)
        holdRemaining = max(0, holdRemaining - 1)
        silentSamples = power < silencePower ? min(silentSamples + 1, holdSamples + 1) : 0

        if silentSamples > 0 {
            if silentSamples > holdSamples { gainDB *= releaseRate }
        } else if averagePower < silencePower {
            gainDB *= releaseRate
        } else {
            let level = 10 * log10(averagePower)
            let center = (settings.minimum + settings.maximum) * 0.5
            let compressed = center + (level + 24) * settings.range / 36
            let targetLevel = min(settings.maximum, max(settings.minimum, compressed))
            let targetGain = min(24, max(-30, targetLevel - level))
            if targetGain < gainDB {
                gainDB = cutRate * gainDB + (1 - cutRate) * targetGain
                holdRemaining = holdSamples
            } else if holdRemaining == 0 {
                gainDB = releaseRate * gainDB + (1 - releaseRate) * targetGain
            }
        }

        let scaled = input * pow(10, gainDB / 20)
        let peak = max(abs(scaled.x), abs(scaled.y))
        let count = peaks.count
        // The queue includes the delayed frame and every peak within its lookahead.
        while head != tail && peaks[head].frame < frame - delay.count {
            head = (head + 1) % count
        }
        while head != tail {
            let previous = (tail + count - 1) % count
            if peaks[previous].value > peak { break }
            tail = previous
        }
        peaks[tail] = Peak(value: peak, frame: frame)
        tail = (tail + 1) % count
        frame += 1

        let limit = min(1, ceiling / max(peaks[head].value, 1e-12))
        limiterGain = limit < limiterGain ? limit : limiterRate * limiterGain + (1 - limiterRate) * limit
        let output = delay[position] * limiterGain
        delay[position] = scaled
        position = (position + 1) % delay.count
        return SIMD2(Float(output.x), Float(output.y))
    }
}
