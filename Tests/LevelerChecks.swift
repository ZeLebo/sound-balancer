import Foundation

@main
enum LevelerChecks {
    static let rate = 48_000.0

    static func render(_ leveler: Leveler, db: Double, seconds: Double) -> Double {
        let amplitude = Float(sqrt(2) * pow(10, db / 20))
        var energy = 0.0
        let frames = Int(rate * seconds)
        let measured = min(frames, Int(rate / 2))
        for frame in 0..<frames {
            let x = amplitude * Float(sin(2 * Double.pi * 440 * Double(frame) / rate))
            let y = Double(leveler.process(x, x).x)
            if frame >= frames - measured { energy += y * y }
        }
        return 10 * log10(energy / Double(measured))
    }

    static func main() {
        let settings = AudioSettings()
        let quiet = Leveler(rate: rate, settings: settings)
        let loud = Leveler(rate: rate, settings: settings)
        let quietDB = render(quiet, db: -42, seconds: 12)
        let loudDB = render(loud, db: -6, seconds: 12)
        precondition(abs(loudDB - quietDB - 6) < 0.5)
        print(String(format: "36 dB in → %.2f dB out (%.2f to %.2f dBFS)", loudDB - quietDB, quietDB, loudDB))

        let beforePause = quiet.gainDB
        _ = render(quiet, db: -.infinity, seconds: 0.015)
        precondition(abs(quiet.gainDB - beforePause) < 0.01)
        _ = render(quiet, db: -.infinity, seconds: 0.025)
        precondition(quiet.gainDB < beforePause && quiet.gainDB > beforePause / 2)
        _ = render(quiet, db: -.infinity, seconds: 0.2)
        precondition(quiet.gainDB < beforePause / 3)

        let previous = Leveler(rate: rate, settings: AudioSettings(attack: 100, hold: 500, release: 1500))
        let film = Leveler(rate: rate, settings: settings)
        let music = Leveler(rate: rate, settings: AudioPreset.music.apply(to: settings))
        let general = Leveler(rate: rate, settings: AudioPreset.general.apply(to: settings))
        for leveler in [previous, film, music, general] {
            _ = render(leveler, db: -6, seconds: 2)
            _ = render(leveler, db: -42, seconds: 0.15)
        }
        let oldDialogue = render(previous, db: -42, seconds: 0.05)
        let filmDialogue = render(film, db: -42, seconds: 0.05)
        let musicDialogue = render(music, db: -42, seconds: 0.05)
        let generalDialogue = render(general, db: -42, seconds: 0.05)
        precondition(filmDialogue > -27 && filmDialogue > oldDialogue + 20)
        precondition(musicDialogue < filmDialogue - 6)
        precondition(generalDialogue > musicDialogue + 5 && generalDialogue < filmDialogue)
        _ = render(film, db: -42, seconds: 0.05)
        precondition(render(film, db: -42, seconds: 0.05) >= settings.minimum)
        print(String(format: "Quiet scene, 150–200 ms: old timings %.1f, Film %.1f, General %.1f, Music %.1f dBFS",
                     oldDialogue, filmDialogue, generalDialogue, musicDialogue))

        var narrow = settings
        narrow.minimum = -31
        narrow.maximum = -29
        for preset in AudioPreset.allCases {
            let applied = preset.apply(to: narrow)
            precondition(applied.valid && applied.minimum == narrow.minimum && applied.maximum == narrow.maximum)
        }
        let beforeUpdate = loud.gainDB
        loud.configure(narrow)
        precondition(loud.gainDB == beforeUpdate)
        let lower = render(Leveler(rate: rate, settings: narrow), db: -42, seconds: 12)
        let upper = render(loud, db: -6, seconds: 12)
        precondition(abs(lower + 31) < 0.2 && abs(upper + 29) < 0.2)
        print(String(format: "Configured RMS range: %.2f to %.2f dBFS", lower, upper))

        let peakLeveler = Leveler(rate: rate, settings: settings)
        _ = render(peakLeveler, db: -42, seconds: 3)
        _ = peakLeveler.process(1, -1)
        var peak: Float = 0
        for _ in 0..<Int(rate / 20) {
            peak = max(peak, abs(peakLeveler.process(0, 0).x))
        }
        precondition(peak > 0.1 && Double(peak) <= pow(10, -1.0 / 20) + 1e-6)
        precondition(peakLeveler.process(0, 0) == .zero)
        var invalid = settings
        invalid.minimum = .nan
        precondition(!invalid.valid)
        print("Hold, release, live configuration, silence and peak limiter passed.")
    }
}
