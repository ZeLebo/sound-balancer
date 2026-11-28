import AppKit
import CoreAudio
import SwiftUI

private enum MenuBarAdjustment {
    case neutral, boosting, reducing

    var symbol: String {
        switch self {
        case .neutral: "waveform"
        case .boosting: "waveform.badge.plus"
        case .reducing: "waveform.badge.minus"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .neutral: "Sound Balancer"
        case .boosting: localized("Sound Balancer, boosting audio")
        case .reducing: localized("Sound Balancer, reducing audio")
        }
    }
}

@MainActor
private final class Balancer: ObservableObject {
    @Published private(set) var selected: [SelectedApp]
    @Published private(set) var settings: AudioSettings
    @Published private(set) var enabled: Bool
    @Published private(set) var scope: AudioScope
    @Published private(set) var status = localized("Waiting")
    @Published private(set) var meter: AudioLevels?
    @Published private(set) var spectrum: [Double] = []
    @Published private(set) var adjustment: MenuBarAdjustment = .neutral
    @Published private(set) var presets: PresetLibrary

    private final class RouteSlot {
        let route: Route
        let request = UUID()
        var processing: ProcessingSettings
        var routing: AudioRouting?
        var startup: Task<Void, Never>?
        var failure: String?
        var retryAt = Date.distantPast

        init(route: Route, processing: ProcessingSettings) {
            self.route = route
            self.processing = processing
        }

        deinit { startup?.cancel() }
    }

    private let defaults = UserDefaults.standard
    private var smoothedChange: Float = 0
    private var showingSpectrum = false
    private var slots: [String: RouteSlot] = [:]
    private var routeFailure: String?

    init() {
        let prefs = UserDefaults.standard
        presets = prefs.data(forKey: "presets").flatMap { try? JSONDecoder().decode(PresetLibrary.self, from: $0) } ?? PresetLibrary()
        selected = prefs.data(forKey: "selectedApps").flatMap { try? JSONDecoder().decode([SelectedApp].self, from: $0) } ?? []
        let saved = prefs.data(forKey: "settings").flatMap { try? JSONDecoder().decode(AudioSettings.self, from: $0) }
        settings = saved.flatMap { $0.valid ? $0 : nil } ?? AudioPreset.general.apply(to: AudioSettings())
        enabled = prefs.object(forKey: "enabled") as? Bool ?? true
        scope = prefs.string(forKey: "audioScope").flatMap(AudioScope.init(rawValue:)) ?? .selected

        let routeTimer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        let meterTimer = Timer(timeInterval: 0.125, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshMeter() }
        }
        RunLoop.main.add(routeTimer, forMode: .common)
        RunLoop.main.add(meterTimer, forMode: .common)
    }

    func toggleProcessing() {
        enabled.toggle()
        defaults.set(enabled, forKey: "enabled")
        refreshImmediately()
    }

    func setScope(_ scope: AudioScope) {
        guard self.scope != scope else { return }
        self.scope = scope
        defaults.set(scope.rawValue, forKey: "audioScope")
        refreshImmediately()
    }

    func add(_ app: SelectedApp) {
        if selected.contains(where: { $0.id == app.id }) { return }
        selected.append(app)
        saveSelection()
    }

    func remove(_ app: SelectedApp) {
        selected.removeAll { $0.id == app.id }
        saveSelection()
    }

    private func saveSelection() {
        defaults.set(try? JSONEncoder().encode(selected), forKey: "selectedApps")
        refreshImmediately()
    }

    func apply(_ newSettings: AudioSettings) {
        guard newSettings.valid, newSettings != settings else { return }
        settings = newSettings
        defaults.set(try? JSONEncoder().encode(newSettings), forKey: "settings")
        refreshImmediately()
    }

    func setDefaultDynamics(_ enabled: Bool) {
        presets.defaultDynamicsEnabled = enabled
        savePresets()
    }

    func setDefaultEqualizer(_ eq: EqualizerSettings?) {
        guard eq?.valid ?? true else { return }
        presets.defaultEqualizer = eq
        savePresets()
    }

    func choose(_ choice: PresetChoice, for app: SelectedApp, equalizer: Bool) {
        var selection = presets.apps[app.id] ?? AppPresets()
        if equalizer {
            selection.equalizer = choice
        } else {
            selection.dynamics = choice
        }
        presets.apps[app.id] = selection
        savePresets()
    }

    func saveDynamics(_ name: String, settings: AudioSettings) {
        guard settings.valid else { return }
        presets.dynamics.append(SavedPreset(name: name, value: settings))
        savePresets()
    }

    func saveEqualizer(_ name: String, settings: EqualizerSettings) {
        guard settings.valid else { return }
        presets.equalizers.append(SavedPreset(name: name, value: settings))
        savePresets()
    }

    private func savePresets() {
        defaults.set(try? JSONEncoder().encode(presets), forKey: "presets")
        refreshImmediately()
    }

    private func refreshImmediately() {
        for slot in slots.values { slot.retryAt = .distantPast }
        refresh()
    }

    private func refresh() {
        do {
            var desired: [String: (Route, ProcessingSettings)] = [:]
            let systemID = ""
            if enabled && scope == .system {
                let processing = presets.resolve(AppPresets(), defaults: settings)
                if !processing.isBypassed, let route = try Route.find(for: [], scope: .system) {
                    desired[systemID] = (route, processing)
                }
            } else if enabled {
                var claimed = Set<AudioObjectID>()
                for app in selected {
                    let processing = presets.resolve(presets.apps[app.id] ?? AppPresets(), defaults: settings)
                    if !processing.isBypassed, let route = try Route.find(for: [app]) {
                        let processes = route.processes.filter { claimed.insert($0).inserted }
                        if !processes.isEmpty {
                            desired[app.id] = (
                                Route(scope: route.scope, processes: processes, output: route.output, rate: route.rate),
                                processing
                            )
                        }
                    }
                }
            }

            routeFailure = nil
            for key in Array(slots.keys) where slots[key]?.route != desired[key]?.0 {
                slots.removeValue(forKey: key)
            }
            for (key, (route, processing)) in desired {
                let slot = slots[key] ?? RouteSlot(route: route, processing: processing)
                slots[key] = slot
                if slot.processing != processing {
                    slot.processing = processing
                    slot.routing?.configure(processing)
                }
                if slot.routing == nil, slot.startup == nil, Date() >= slot.retryAt {
                    start(key, slot: slot)
                }
            }
            refreshMeter()
        } catch {
            slots.removeAll()
            routeFailure = error.localizedDescription
            refreshMeter()
        }
    }

    func showSpectrum(_ visible: Bool) {
        guard showingSpectrum != visible else { return }
        showingSpectrum = visible
        for slot in slots.values { slot.routing?.setSpectrumEnabled(visible) }
        if !visible { spectrum = [] }
    }

    private func refreshMeter() {
        let active = slots.values.compactMap { $0.routing?.levels }
        let levels = AudioLevels.combined(active)
        if meter != levels { meter = levels }
        if showingSpectrum {
            var powers = Array(repeating: Float.zero, count: EqualizerSettings.frequencies.count)
            if levels?.hasSignal == true {
                for slot in slots.values {
                    for (index, power) in (slot.routing?.spectrumPowers ?? []).enumerated() {
                        powers[index] += power
                    }
                }
            }
            let normalized = powers.map { power in
                Double(min(1, max(0, (10 * log10(max(power, 1e-12)) + 75) / 75)))
            }
            if spectrum != normalized { spectrum = normalized }
        }
        updateAdjustment(levels?.change)
        let nextStatus: String
        if !enabled {
            nextStatus = localized("Pause")
        } else if let routeFailure {
            nextStatus = routeFailure
        } else if let levels {
            nextStatus = levels.hasSignal ? localized("Processing audio") : localized("Connected · no signal")
        } else if slots.values.contains(where: { $0.startup != nil }) {
            nextStatus = localized("Connecting to Core Audio")
        } else if let failure = slots.values.compactMap(\.failure).first {
            nextStatus = failure
        } else if scope == .selected && selected.isEmpty {
            nextStatus = localized("Add an app to get started")
        } else if scope == .system || selected.allSatisfy({
            presets.resolve(presets.apps[$0.id] ?? AppPresets(), defaults: settings).isBypassed
        }) {
            nextStatus = localized("No processing")
        } else {
            nextStatus = localized("Waiting for an audio process")
        }
        if status != nextStatus { status = nextStatus }
    }

    private func updateAdjustment(_ change: Float?) {
        smoothedChange = change.map { smoothedChange * 0.75 + $0 * 0.25 } ?? 0
        let next: MenuBarAdjustment
        if smoothedChange >= (adjustment == .boosting ? 0.5 : 1) {
            next = .boosting
        } else if smoothedChange <= (adjustment == .reducing ? -0.5 : -1) {
            next = .reducing
        } else {
            next = .neutral
        }
        if adjustment != next { adjustment = next }
    }

    private func start(_ key: String, slot: RouteSlot) {
        let route = slot.route
        let request = slot.request
        let initial = slot.processing
        slot.startup = Task.detached { [weak self] in
            // Core Audio can wait for the system consent dialog during IOProc creation.
            let result = Result { try AudioRouting(route: route, settings: initial) }
            await self?.finish(result, key: key, request: request, initial: initial)
        }
    }

    private func finish(_ result: Result<AudioRouting, any Error>, key: String, request: UUID, initial: ProcessingSettings) {
        guard let slot = slots[key], slot.request == request else { return }
        slot.startup = nil
        switch result {
        case .success(let routing):
            if slot.processing != initial { routing.configure(slot.processing) }
            routing.setSpectrumEnabled(showingSpectrum)
            slot.routing = routing
            slot.failure = nil
        case .failure(let error):
            slot.retryAt = Date().addingTimeInterval(4)
            slot.failure = error.localizedDescription
        }
        refreshMeter()
    }
}

@main
struct SoundBalancer: App {
    @StateObject private var balancer = Balancer()

    var body: some Scene {
        MenuBarExtra {
            BalancerMenu(balancer: balancer)
        } label: {
            Image(systemName: balancer.enabled ? balancer.adjustment.symbol : "waveform.slash")
                .accessibilityLabel(balancer.enabled ? balancer.adjustment.accessibilityLabel : localized("Sound Balancer, paused"))
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuSegmentPicker: NSViewRepresentable {
    let labels: [String]
    let accessibilityTitle: String
    @Binding var selection: Int

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: labels,
            trackingMode: .selectOne,
            target: context.coordinator,
            action: #selector(Coordinator.selectSegment(_:))
        )
        control.segmentDistribution = .fillEqually
        control.setAccessibilityLabel(accessibilityTitle)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        control.selectedSegment = selection
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        let intrinsic = nsView.intrinsicContentSize
        guard let width = proposal.width, width.isFinite else { return intrinsic }
        return CGSize(width: width, height: intrinsic.height)
    }

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    final class Coordinator: NSObject {
        var selection: Binding<Int>

        init(selection: Binding<Int>) {
            self.selection = selection
        }

        @MainActor @objc func selectSegment(_ sender: NSSegmentedControl) {
            guard sender.selectedSegment >= 0 else { return }
            selection.wrappedValue = sender.selectedSegment
        }
    }
}

private struct VerticalGainSlider: NSViewRepresentable {
    let label: String
    @Binding var gain: Double

    func makeNSView(context: Context) -> NSSlider {
        let slider = NSSlider(value: gain, minValue: -12, maxValue: 12,
                              target: context.coordinator, action: #selector(Coordinator.changeGain(_:)))
        slider.isVertical = true
        slider.isContinuous = true
        slider.setAccessibilityLabel(label)
        return slider
    }

    func updateNSView(_ slider: NSSlider, context: Context) {
        context.coordinator.gain = $gain
        slider.doubleValue = gain
    }

    func makeCoordinator() -> Coordinator { Coordinator(gain: $gain) }

    final class Coordinator: NSObject {
        var gain: Binding<Double>

        init(gain: Binding<Double>) { self.gain = gain }

        @MainActor @objc func changeGain(_ sender: NSSlider) {
            gain.wrappedValue = sender.doubleValue.rounded()
        }
    }
}

@MainActor
private final class MenuEditor: ObservableObject {
    @Published var draft = AudioPreset.general.apply(to: AudioSettings())
    @Published var equalizer = false
    @Published var eqDraft = EqualizerSettings()
    @Published var eqEnabled = false
    @Published var saving = false
    @Published var presetName = ""
    @Published var adding = false
    @Published var query = ""
    @Published var candidates: [SelectedApp] = []
}

private struct BalancerMenu: View {
    @ObservedObject var balancer: Balancer
    @StateObject private var editor = MenuEditor()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Sound Balancer").font(.headline)
                Spacer()
                Button(balancer.enabled ? localized("Pause") : localized("Resume"), action: balancer.toggleProcessing)
            }
            Text(balancer.status).font(.callout).foregroundStyle(.secondary)
            liveLevels

            Divider()
            HStack {
                Text(localized("Processing")).font(.subheadline.bold())
                Spacer()
                processingPresets
            }
            MenuSegmentPicker(
                labels: [localized("Dynamics"), localized("Equalizer")],
                accessibilityTitle: localized("Processing"),
                selection: Binding(get: { editor.equalizer ? 1 : 0 }, set: { editor.equalizer = $0 == 1 })
            )
            .onChange(of: editor.equalizer) {
                editor.saving = false
                balancer.showSpectrum(editor.equalizer)
            }
            if editor.equalizer {
                equalizerControls
            } else {
                dynamicsControls
            }
            presetSavingControls

            Divider()
            MenuSegmentPicker(
                labels: [localized("Selected apps"), localized("System audio")],
                accessibilityTitle: localized("Audio source"),
                selection: Binding(get: { balancer.scope == .selected ? 0 : 1 }, set: {
                    editor.adding = false
                    balancer.setScope($0 == 0 ? .selected : .system)
                })
            )
            if balancer.scope == .selected {
                HStack {
                    Text(localized("Applications")).font(.subheadline.bold())
                    Spacer()
                    Button(editor.adding ? localized("Close") : localized("Add…")) {
                        editor.adding.toggle()
                        editor.query = ""
                        if editor.adding { editor.candidates = installedApps() }
                    }
                }

                if !balancer.selected.isEmpty {
                    HStack {
                        Spacer()
                        Text(localized("Dynamics")).frame(width: 82, alignment: .leading)
                        Text(localized("EQ")).frame(width: 82, alignment: .leading)
                        Color.clear.frame(width: 16, height: 1)
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                }
                if balancer.selected.count > 4 {
                    ScrollView {
                        selectedRows
                    }
                    .frame(height: 124)
                } else if !balancer.selected.isEmpty {
                    selectedRows
                }
                if editor.adding {
                    TextField(localized("Name or path to .app"), text: $editor.query)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(matches) { app in
                                Button {
                                    balancer.add(app)
                                    editor.adding = false
                                } label: {
                                    appLabel(app).frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.borderless)
                            }
                            if matches.isEmpty {
                                Text(localized("No apps found")).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(height: 118)
                }
            }

            HStack {
                Button(localized("Quit")) { NSApp.terminate(nil) }
                Spacer()
                Button(localized("Apply")) {
                    if editor.equalizer {
                        balancer.setDefaultEqualizer(editor.eqEnabled ? editor.eqDraft : nil)
                    } else {
                        useDefaultDynamics(editor.draft)
                    }
                }
                .disabled(!validDraft || !hasDraftChanges)
            }
        }
        .padding(14)
        .frame(width: 340)
        .onAppear {
            editor.draft = balancer.settings
            let equalizer = balancer.presets.defaultEqualizer.flatMap { $0.valid ? $0 : nil }
            editor.eqDraft = equalizer ?? EqualizerSettings()
            editor.eqEnabled = equalizer != nil
            balancer.showSpectrum(editor.equalizer)
        }
        .onDisappear { balancer.showSpectrum(false) }
    }

    private var validDraft: Bool {
        editor.equalizer ? editor.eqDraft.valid : editor.draft.valid
    }

    private var hasDraftChanges: Bool {
        if editor.equalizer {
            return (editor.eqEnabled ? editor.eqDraft : nil) != balancer.presets.defaultEqualizer
        }
        return editor.draft != balancer.settings
    }

    private var currentPreset: String {
        if editor.equalizer {
            if !editor.eqEnabled { return localized("No processing") }
            if let preset = EqualizerPreset.allCases.first(where: { $0.settings == editor.eqDraft }) {
                return localized(preset.rawValue)
            }
            return balancer.presets.equalizers.first { $0.value == editor.eqDraft }?.name ?? localized("Custom")
        }
        if !balancer.presets.defaultDynamicsEnabled { return localized("No processing") }
        if let preset = AudioPreset.allCases.first(where: { $0.apply(to: editor.draft) == editor.draft }) {
            return localized(preset.rawValue)
        }
        return balancer.presets.dynamics.first { $0.value == editor.draft }?.name ?? localized("Custom")
    }

    private var processingPresets: some View {
        Menu(currentPreset) {
            Button(localized("No processing")) {
                if editor.equalizer {
                    editor.eqEnabled = false
                    balancer.setDefaultEqualizer(nil)
                } else {
                    balancer.setDefaultDynamics(false)
                }
            }
            if editor.equalizer {
                ForEach(EqualizerPreset.allCases, id: \.self) { preset in
                    Button(localized(preset.rawValue)) { useDefaultEqualizer(preset.settings) }
                }
                ForEach(balancer.presets.equalizers) { preset in
                    Button(preset.name) { useDefaultEqualizer(preset.value) }
                }
            } else {
                ForEach(AudioPreset.allCases, id: \.self) { preset in
                    Button(localized(preset.rawValue)) { useDefaultDynamics(preset.apply(to: balancer.settings)) }
                }
                ForEach(balancer.presets.dynamics) { preset in
                    Button(preset.name) { useDefaultDynamics(preset.value) }
                }
            }
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel(localized("Processing preset"))
        .accessibilityValue(currentPreset)
    }

    private func useDefaultDynamics(_ settings: AudioSettings) {
        editor.draft = settings
        balancer.apply(settings)
        balancer.setDefaultDynamics(true)
    }

    private func useDefaultEqualizer(_ settings: EqualizerSettings) {
        guard settings.valid else { return }
        editor.eqDraft = settings
        editor.eqEnabled = true
        balancer.setDefaultEqualizer(settings)
    }

    private var dynamicsControls: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
            slider(localized("Range, dB"), value: $editor.draft.range, bounds: 3...12)
            slider(localized("Attack, ms"), value: $editor.draft.attack, bounds: 5...2000, time: true)
            slider(localized("Hold, ms"), value: $editor.draft.hold, bounds: 0...10000, time: true)
            slider(localized("Release, ms"), value: $editor.draft.release, bounds: 50...10000, time: true)
            GridRow {
                Text(localized("Minimum RMS, dBFS")).gridCellColumns(2)
                field(localized("Minimum RMS, dBFS"), value: $editor.draft.minimum, bounds: -60...0)
            }
            GridRow {
                Text(localized("Maximum RMS, dBFS")).gridCellColumns(2)
                field(localized("Maximum RMS, dBFS"), value: $editor.draft.maximum, bounds: -60...0)
            }
        }
    }

    private var equalizerControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(localized("Output spectrum")).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .bottom, spacing: 8) {
                ForEach(EqualizerSettings.frequencies.indices, id: \.self) { index in
                    let frequency = Int(EqualizerSettings.frequencies[index])
                    let label = frequency < 1000
                        ? String(format: localized("%@ Hz"), frequency.formatted())
                        : String(format: localized("%@ kHz"), (frequency / 1000).formatted())
                    let gain = Binding(get: { editor.eqDraft.gains[index] }, set: {
                        editor.eqDraft.gains[index] = $0
                        editor.eqEnabled = true
                    })
                    let level = balancer.spectrum.indices.contains(index) ? balancer.spectrum[index] : 0
                    VStack(spacing: 6) {
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 6).fill(.secondary.opacity(0.10))
                            RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.32))
                                .frame(height: 108 * level)
                                .animation(.linear(duration: 0.125), value: level)
                            VerticalGainSlider(label: label, gain: gain)
                                .frame(width: 22, height: 104)
                                .frame(maxHeight: .infinity, alignment: .center)
                        }
                        .frame(height: 108)
                        Text(label).font(.caption).lineLimit(1)
                        field(label, value: gain, bounds: -12...12, width: 43)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private var presetSavingControls: some View {
        VStack(alignment: .leading, spacing: 5) {
            if !validDraft {
                Text(editor.equalizer ? localized("Use EQ gains between −12 and +12 dB.")
                     : localized("Use values within the allowed range. The minimum must be below the maximum."))
                    .font(.caption).foregroundStyle(.red)
            }
            if editor.saving {
                let name = editor.presetName.trimmingCharacters(in: .whitespacesAndNewlines)
                let names = editor.equalizer ? balancer.presets.equalizers.map(\.name) : balancer.presets.dynamics.map(\.name)
                HStack {
                    TextField(localized("Preset name"), text: $editor.presetName)
                    Button(localized("Save")) {
                        if editor.equalizer { balancer.saveEqualizer(name, settings: editor.eqDraft) }
                        else { balancer.saveDynamics(name, settings: editor.draft) }
                        editor.saving = false
                    }
                    .disabled(!validDraft || name.isEmpty || name.count > 60
                              || names.contains { $0.localizedCaseInsensitiveCompare(name) == .orderedSame })
                    Button(localized("Cancel")) { editor.saving = false }
                }
            } else {
                Button(localized("Save as preset…")) {
                    editor.presetName = ""
                    editor.saving = true
                }
                .disabled(!validDraft)
            }
        }
    }

    private var liveLevels: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(localized("Levels · dBFS RMS"))
                Spacer()
                if let change = balancer.meter?.change {
                    Text(String(format: localized("Change %@ dB"), String(format: "%+.1f", change))).monospacedDigit()
                }
            }
            .foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 4) {
                meterRow(localized("Input"), level: balancer.meter?.input, color: .secondary)
                meterRow(localized("Output"), level: balancer.meter?.output, color: .accentColor)
            }
        }
        .font(.caption)
    }

    private func meterRow(_ label: String, level: Float?, color: Color) -> some View {
        let value = level ?? -.infinity
        let position = Double(min(1, max(0, (value + 60) / 60)))
        return GridRow {
            Text(label)
            Capsule()
                .fill(.secondary.opacity(0.2))
                .overlay(alignment: .leading) {
                    GeometryReader { geometry in
                        Capsule().fill(color).frame(width: geometry.size.width * position)
                    }
                }
                .frame(height: 5)
                .accessibilityHidden(true)
            Text(value > -110 ? String(format: "%.1f", value) : "—")
                .monospacedDigit()
                .frame(minWidth: 40, alignment: .trailing)
        }
    }

    private var selectedRows: some View {
        VStack(spacing: 4) {
            ForEach(balancer.selected) { app in
                HStack {
                    appLabel(app)
                    Spacer()
                    appPresetMenu(app, equalizer: false)
                    appPresetMenu(app, equalizer: true)
                    Button {
                        balancer.remove(app)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(String(format: localized("Remove %@"), app.name))
                }
                .frame(height: 28)
            }
        }
    }

    private func appPresetMenu(_ app: SelectedApp, equalizer: Bool) -> some View {
        let selection = balancer.presets.apps[app.id] ?? AppPresets()
        let choice = equalizer ? selection.equalizer : selection.dynamics
        let stage = localized(equalizer ? "EQ" : "Dynamics")
        let title = appPresetTitle(choice, equalizer: equalizer)
        return Menu {
            appPresetOption(localized("Default"), choice: .inherited, current: choice, app: app, equalizer: equalizer)
            appPresetOption(localized("No processing"), choice: .off, current: choice, app: app, equalizer: equalizer)
            if equalizer {
                ForEach(EqualizerPreset.allCases, id: \.self) { preset in
                    appPresetOption(localized(preset.rawValue), choice: .builtIn(preset.rawValue), current: choice, app: app, equalizer: true)
                }
                ForEach(balancer.presets.equalizers) { preset in
                    appPresetOption(preset.name, choice: .saved(preset.id), current: choice, app: app, equalizer: true)
                }
            } else {
                ForEach(AudioPreset.allCases, id: \.self) { preset in
                    appPresetOption(localized(preset.rawValue), choice: .builtIn(preset.rawValue), current: choice, app: app, equalizer: false)
                }
                ForEach(balancer.presets.dynamics) { preset in
                    appPresetOption(preset.name, choice: .saved(preset.id), current: choice, app: app, equalizer: false)
                }
            }
        } label: {
            Text(title).font(.caption).lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .frame(width: 82, alignment: .leading)
        .help("\(stage) · \(title)")
        .accessibilityLabel("\(app.name) · \(stage)")
        .accessibilityValue(title)
    }

    private func appPresetTitle(_ choice: PresetChoice, equalizer: Bool) -> String {
        switch choice {
        case .inherited: localized("Default")
        case .off: localized("Off")
        case .builtIn(let name): localized(name)
        case .saved(let id):
            (equalizer ? balancer.presets.equalizers.first { $0.id == id }?.name
                       : balancer.presets.dynamics.first { $0.id == id }?.name) ?? localized("Off")
        }
    }

    private func appPresetOption(_ title: String, choice: PresetChoice, current: PresetChoice,
                                 app: SelectedApp, equalizer: Bool) -> some View {
        Button {
            balancer.choose(choice, for: app, equalizer: equalizer)
        } label: {
            if choice == current { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
    }

    private func slider(_ label: String, value: Binding<Double>, bounds: ClosedRange<Int>, time: Bool = false) -> some View {
        let lower = Double(bounds.lowerBound)
        let upper = Double(bounds.upperBound)
        let position = Binding<Double> {
            let clamped = min(upper, max(lower, value.wrappedValue))
            return time ? log1p(clamped) : clamped
        } set: {
            value.wrappedValue = min(upper, max(lower, (time ? expm1($0) : $0).rounded()))
        }
        return GridRow {
            Text(label)
            Slider(value: position, in: time ? log1p(lower)...log1p(upper) : lower...upper) {
                Text(label)
            }
            .accessibilityValue(value.wrappedValue.formatted())
            .labelsHidden()
            field(label, value: value, bounds: bounds)
        }
    }

    private func field(_ label: String, value: Binding<Double>, bounds: ClosedRange<Int>, width: CGFloat = 62) -> some View {
        TextField(label, value: value, format: .number.grouping(.never))
            .labelsHidden()
            .multilineTextAlignment(.trailing)
            .frame(width: width)
            .help(String(format: localized("Allowed range %@–%@"), bounds.lowerBound.formatted(), bounds.upperBound.formatted()))
    }

    private func appLabel(_ app: SelectedApp) -> some View {
        HStack(spacing: 7) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: app.path))
                .resizable().frame(width: 17, height: 17)
            Text(app.name).lineLimit(1)
        }
    }

    private var matches: [SelectedApp] {
        let term = editor.query.trimmingCharacters(in: .whitespaces)
        let path = (term as NSString).expandingTildeInPath
        let direct = path.hasPrefix("/") && URL(fileURLWithPath: path).pathExtension.lowercased() == "app"
            ? SelectedApp(URL(fileURLWithPath: path)) : nil
        let visible = editor.candidates.filter { term.isEmpty || $0.name.localizedCaseInsensitiveContains(term) }
        let apps = direct.map { candidate in [candidate] + visible.filter { $0.id != candidate.id } } ?? visible
        return apps.filter { app in !balancer.selected.contains { $0.id == app.id } }
    }

    private func installedApps() -> [SelectedApp] {
        let roots = ["/Applications", "/System/Applications", FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
        var urls = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.bundleURL)
        for root in roots {
            guard let enumerator = FileManager.default.enumerator(
                at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            for case let url as URL in enumerator where url.pathExtension.lowercased() == "app" {
                urls.append(url)
                enumerator.skipDescendants()
            }
        }

        var seen = Set<String>()
        return urls.compactMap(SelectedApp.init).filter { seen.insert($0.id).inserted }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
