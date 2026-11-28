import Foundation

@main
enum ProcessingChecks {
    static let rate = 48_000.0

    static func render(_ settings: ProcessingSettings, frequency: Double) -> Double {
        let processor = AudioProcessor(rate: rate, settings: settings)
        var energy = 0.0
        for frame in 0..<48_000 {
            let sample = Float(0.025 * sin(2 * .pi * frequency * Double(frame) / rate))
            let result = processor.process(sample, sample)
            precondition(result.x == result.y)
            if frame >= 24_000 { energy += Double(result.x) * Double(result.x) }
        }
        return 10 * log10(energy / 24_000)
    }

    static func main() throws {
        let flat = ProcessingSettings()
        let effects = AudioProcessor(rate: rate, settings: flat)
        precondition(effects.process(0.2, -0.3) == SIMD2(0.2, -0.3))
        let voice = EqualizerSettings(gains: [0, 0, -6, 0, 0])
        let eqOnly = ProcessingSettings(equalizer: voice)
        let normalizer = AudioPreset.general.apply(to: AudioSettings())
        let dynamicsOnly = ProcessingSettings(dynamics: normalizer)
        let combined = ProcessingSettings(dynamics: normalizer, equalizer: voice)
        let original = render(flat, frequency: 1_000)
        precondition(abs(render(eqOnly, frequency: 1_000) - original + 6) < 0.05)
        precondition(abs(render(eqOnly, frequency: 100) - render(flat, frequency: 100)) < 0.2)
        precondition(render(dynamicsOnly, frequency: 1_000) > original + 10)
        precondition(render(combined, frequency: 1_000) > render(eqOnly, frequency: 1_000) + 10)

        var library = PresetLibrary()
        let preset = SavedPreset(name: "Call EQ", value: voice)
        library.equalizers = [preset]
        library.apps["test.call"] = AppPresets(dynamics: .off, equalizer: .saved(preset.id))
        library.apps["test.music"] = AppPresets(dynamics: .builtIn(AudioPreset.music.rawValue), equalizer: .off)
        let decoded = try JSONDecoder().decode(PresetLibrary.self, from: JSONEncoder().encode(library))
        precondition(decoded.resolve(decoded.apps["test.call"]!, defaults: normalizer) == eqOnly)
        precondition(decoded.resolve(decoded.apps["test.music"]!, defaults: normalizer).equalizer == nil)
        precondition(decoded.resolve(AppPresets(), defaults: normalizer) == dynamicsOnly)
        print("Bypass, EQ alone, dynamics alone, both stages and saved per-app presets passed.")
    }
}
