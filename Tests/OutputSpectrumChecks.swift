import Foundation

@main
enum OutputSpectrumChecks {
    static func main() {
        for rate in [44_100.0, 48_000.0] {
            let analyzer = OutputSpectrum(rate: rate)!
            for (expected, frequency) in EqualizerSettings.frequencies.enumerated() {
                for frame in 0..<4_096 {
                    let value = Float(0.1 * sin(2 * .pi * frequency * Double(frame) / rate))
                    analyzer.append(SIMD2(value, -value))
                }
                let powers = analyzer.powers
                precondition(powers.indices.max { powers[$0] < powers[$1] } == expected)
                precondition(abs(10 * log10(powers[expected]) + 23) < 1)
            }
            for _ in 0..<4_096 { analyzer.append(.zero) }
            precondition(analyzer.powers.allSatisfy { $0 == 0 })
        }
        print("Five frequency bands, opposite-phase stereo, level normalization and silence passed at 44.1 and 48 kHz.")
    }
}
