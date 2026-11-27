import AppKit
import SwiftUI

@MainActor
private final class Balancer: ObservableObject {
    @Published private(set) var selected: [SelectedApp]
    @Published private(set) var settings: AudioSettings
    @Published private(set) var enabled: Bool
    @Published private(set) var status = "Ожидание"
    @Published private(set) var meter = ""

    private let defaults = UserDefaults.standard
    private var timer: Timer?
    private var routing: AudioRouting?
    private var route: Route?
    private var startup: Task<Void, Never>?
    private var attempt: UUID?
    private var retryAt = Date.distantPast

    init() {
        let prefs = UserDefaults.standard
        selected = prefs.data(forKey: "selectedApps").flatMap { try? JSONDecoder().decode([SelectedApp].self, from: $0) } ?? []
        let saved = prefs.data(forKey: "settings").flatMap { try? JSONDecoder().decode(AudioSettings.self, from: $0) }
        settings = saved.flatMap { $0.valid ? $0 : nil } ?? AudioSettings()
        enabled = prefs.object(forKey: "enabled") as? Bool ?? true

        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func toggleProcessing() {
        enabled.toggle()
        defaults.set(enabled, forKey: "enabled")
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
            let desiredRoute = enabled ? try Route.find(for: selected) : nil
            if desiredRoute != route {
                resetRoute()
                route = desiredRoute
                retryAt = .distantPast
            }
            guard let route = desiredRoute else {
                status = !enabled ? "Пауза" : selected.isEmpty ? "Добавьте приложение" : "Ожидание звука от выбранных приложений"
                meter = ""
                return
            }
            if routing == nil, startup == nil, Date() >= retryAt {
                start(route)
            }
            if let routing {
                let levels = routing.levels
                status = levels.input > -110 ? "Обработка включена" : "Tap активен · ожидание сигнала"
                meter = levels.input > -110 || levels.output > -110
                    ? String(format: "%.1f → %.1f dBFS RMS", levels.input, levels.output) : ""
            }
        } catch {
            resetRoute()
            status = error.localizedDescription
            meter = ""
        }
    }

    private func resetRoute() {
        startup?.cancel()
        startup = nil
        attempt = nil
        routing = nil
        route = nil
    }

    private func start(_ route: Route) {
        let request = UUID()
        attempt = request
        meter = ""
        status = "Подключение Core Audio"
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
        MenuBarExtra("Sound Balancer", systemImage: "waveform") {
            BalancerMenu(balancer: balancer)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
private final class MenuEditor: ObservableObject {
    @Published var draft = AudioSettings()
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
                Button(balancer.enabled ? "Пауза" : "Включить", action: balancer.toggleProcessing)
            }
            Text(balancer.status).font(.callout).foregroundStyle(.secondary)
            if !balancer.meter.isEmpty {
                Text(balancer.meter).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }

            Divider()
            HStack {
                Text("Приложения").font(.subheadline.bold())
                Spacer()
                Button(editor.adding ? "Закрыть" : "Добавить…") {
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
                TextField("Название или путь к .app", text: $editor.query)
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
                            Text("Приложения не найдены").foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(height: 118)
            }

            Divider()
            HStack {
                Text("Обработка").font(.subheadline.bold())
                Spacer()
                Menu(currentPreset?.rawValue ?? "Свои настройки") {
                    ForEach(AudioPreset.allCases, id: \.self) { preset in
                        Button {
                            balancer.apply(preset.apply(to: balancer.settings))
                            editor.draft = preset.apply(to: editor.draft)
                        } label: {
                            if currentPreset == preset {
                                Label(preset.rawValue, systemImage: "checkmark")
                            } else {
                                Text(preset.rawValue)
                            }
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("Пресет обработки")
                .accessibilityValue(currentPreset?.rawValue ?? "Свои настройки")
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
                slider("Перепад, дБ", value: $editor.draft.range, bounds: 3...12)
                slider("Attack, мс", value: $editor.draft.attack, bounds: 5...2000, time: true)
                slider("Hold, мс", value: $editor.draft.hold, bounds: 0...10000, time: true)
                slider("Release, мс", value: $editor.draft.release, bounds: 50...10000, time: true)
                GridRow {
                    Text("Мин. уровень RMS, dBFS").gridCellColumns(2)
                    field("Мин. уровень RMS, dBFS", value: $editor.draft.minimum, bounds: -60...0)
                }
                GridRow {
                    Text("Макс. уровень RMS, dBFS").gridCellColumns(2)
                    field("Макс. уровень RMS, dBFS", value: $editor.draft.maximum, bounds: -60...0)
                }
            }
            if !editor.draft.valid {
                Text("Проверьте допустимые значения. Минимум должен быть ниже максимума.")
                    .font(.caption).foregroundStyle(.red)
            }
            HStack {
                Button("Выйти") { NSApp.terminate(nil) }
                Spacer()
                Button("Применить") { balancer.apply(editor.draft) }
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
                    .accessibilityLabel("Удалить \(app.name)")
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
            .help("Допустимые значения: \(bounds.lowerBound)…\(bounds.upperBound)")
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
