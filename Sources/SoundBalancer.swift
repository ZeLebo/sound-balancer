import AppKit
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
    @Published private(set) var adjustment: MenuBarAdjustment = .neutral

    private let defaults = UserDefaults.standard
    private var smoothedChange: Float = 0
    private var routing: AudioRouting?
    private var route: Route?
    private var startup: Task<Void, Never>?
    private var attempt: UUID?
    private var retryAt = Date.distantPast

    init() {
        let prefs = UserDefaults.standard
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
        routing?.configure(newSettings)
        refreshImmediately()
    }

    private func refreshImmediately() {
        retryAt = .distantPast
        refresh()
    }

    private func refresh() {
        do {
            let desiredRoute = enabled ? try Route.find(for: selected, scope: scope) : nil
            if desiredRoute != route {
                resetRoute()
                route = desiredRoute
                retryAt = .distantPast
            }
            guard let route = desiredRoute else {
                status = !enabled ? localized("Pause") : selected.isEmpty ? localized("Add an app to get started") : localized("Waiting for an audio process")
                return
            }
            if routing == nil, startup == nil, Date() >= retryAt {
                start(route)
            }
            refreshMeter()
        } catch {
            resetRoute()
            status = error.localizedDescription
        }
    }

    private func refreshMeter() {
        guard let routing else { return }
        let levels = routing.levels
        if meter != levels { meter = levels }
        updateAdjustment(levels.change)
        let nextStatus = levels.hasSignal ? localized("Processing audio") : localized("Connected · no signal")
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

    private func resetRoute() {
        startup?.cancel()
        startup = nil
        attempt = nil
        routing = nil
        route = nil
        meter = nil
        updateAdjustment(nil)
    }

    private func start(_ route: Route) {
        let request = UUID()
        attempt = request
        status = localized("Connecting to Core Audio")
        let initialSettings = settings
        startup = Task.detached { [weak self] in
            // Core Audio can wait for the system consent dialog during IOProc creation.
            let result = Result { try AudioRouting(route: route, settings: initialSettings) }
            await self?.finish(result, request: request, initialSettings: initialSettings)
        }
    }

    private func finish(_ result: Result<AudioRouting, any Error>, request: UUID, initialSettings: AudioSettings) {
        guard attempt == request else { return }
        startup = nil
        attempt = nil
        switch result {
        case .success(let routing):
            if settings != initialSettings { routing.configure(settings) }
            self.routing = routing
            refresh()
        case .failure(let error):
            retryAt = Date().addingTimeInterval(4)
            status = error.localizedDescription
        }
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

private struct AudioScopePicker: NSViewRepresentable {
    @Binding var scope: AudioScope

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: [localized("Selected apps"), localized("System audio")],
            trackingMode: .selectOne,
            target: context.coordinator,
            action: #selector(Coordinator.changeScope(_:))
        )
        control.segmentDistribution = .fillEqually
        control.setAccessibilityLabel(localized("Audio source"))
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.scope = $scope
        control.selectedSegment = scope == .selected ? 0 : 1
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        let intrinsic = nsView.intrinsicContentSize
        guard let width = proposal.width, width.isFinite else { return intrinsic }
        return CGSize(width: width, height: intrinsic.height)
    }

    func makeCoordinator() -> Coordinator { Coordinator(scope: $scope) }

    final class Coordinator: NSObject {
        var scope: Binding<AudioScope>

        init(scope: Binding<AudioScope>) {
            self.scope = scope
        }

        @MainActor @objc func changeScope(_ sender: NSSegmentedControl) {
            scope.wrappedValue = sender.selectedSegment == 0 ? .selected : .system
        }
    }
}

@MainActor
private final class MenuEditor: ObservableObject {
    @Published var draft = AudioPreset.general.apply(to: AudioSettings())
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
                Menu(currentPreset.map { localized($0.rawValue) } ?? localized("Custom")) {
                    ForEach(AudioPreset.allCases, id: \.self) { preset in
                        Button {
                            balancer.apply(preset.apply(to: balancer.settings))
                            editor.draft = preset.apply(to: editor.draft)
                        } label: {
                            if currentPreset == preset {
                                Label(localized(preset.rawValue), systemImage: "checkmark")
                            } else {
                                Text(localized(preset.rawValue))
                            }
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel(localized("Processing preset"))
                .accessibilityValue(currentPreset.map { localized($0.rawValue) } ?? localized("Custom"))
            }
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
            if !editor.draft.valid {
                Text(localized("Use values within the allowed range. The minimum must be below the maximum."))
                    .font(.caption).foregroundStyle(.red)
            }
            Divider()
            AudioScopePicker(scope: Binding(get: { balancer.scope }, set: {
                editor.adding = false
                balancer.setScope($0)
            }))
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

                if balancer.selected.count > 4 {
                    ScrollView {
                        selectedRows
                    }
                    .frame(height: 108)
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
                Button(localized("Apply")) { balancer.apply(editor.draft) }
                    .disabled(!editor.draft.valid || editor.draft == balancer.settings)
            }
        }
        .padding(14)
        .frame(width: 340)
        .onAppear { editor.draft = balancer.settings }
    }

    private var currentPreset: AudioPreset? {
        AudioPreset.allCases.first { $0.apply(to: editor.draft) == editor.draft }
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
                    Button {
                        balancer.remove(app)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(String(format: localized("Remove %@"), app.name))
                }
                .frame(height: 24)
            }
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

    private func field(_ label: String, value: Binding<Double>, bounds: ClosedRange<Int>) -> some View {
        TextField(label, value: value, format: .number.grouping(.never))
            .labelsHidden()
            .multilineTextAlignment(.trailing)
            .frame(width: 62)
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
