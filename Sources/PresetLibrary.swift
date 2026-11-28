import Foundation

struct SavedPreset<Value: Codable>: Codable, Identifiable {
    let id: UUID
    let name: String
    let value: Value

    init(name: String, value: Value) {
        id = UUID()
        self.name = name
        self.value = value
    }
}

enum PresetChoice: Codable, Equatable {
    case inherited
    case off
    case builtIn(String)
    case saved(UUID)
}

struct AppPresets: Codable, Equatable {
    var dynamics: PresetChoice = .inherited
    var equalizer: PresetChoice = .inherited
}

struct PresetLibrary: Codable {
    var dynamics: [SavedPreset<AudioSettings>] = []
    var equalizers: [SavedPreset<EqualizerSettings>] = []
    var apps: [String: AppPresets] = [:]
    var defaultDynamicsEnabled = true
    var defaultEqualizer: EqualizerSettings?

    func resolve(_ selection: AppPresets, defaults: AudioSettings) -> ProcessingSettings {
        let dynamicSettings: AudioSettings?
        switch selection.dynamics {
        case .inherited: dynamicSettings = defaultDynamicsEnabled ? defaults : nil
        case .off: dynamicSettings = nil
        case .builtIn(let id): dynamicSettings = AudioPreset(rawValue: id)?.apply(to: defaults)
        case .saved(let id): dynamicSettings = dynamics.first { $0.id == id && $0.value.valid }?.value
        }
        let eq: EqualizerSettings?
        switch selection.equalizer {
        case .inherited: eq = defaultEqualizer.flatMap { $0.valid ? $0 : nil }
        case .off: eq = nil
        case .builtIn(let id): eq = EqualizerPreset(rawValue: id)?.settings
        case .saved(let id): eq = equalizers.first { $0.id == id && $0.value.valid }?.value
        }
        return ProcessingSettings(dynamics: dynamicSettings, equalizer: eq)
    }
}
