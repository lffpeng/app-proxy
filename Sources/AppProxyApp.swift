import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AppProxyModel: ObservableObject {
    enum Status {
        case checking, ready, noBridge, updateBridge, noFlClash, flClashStopped, noSOCKSPort
        case starting, approval, configuration, paused, waitingForUpdate, missingAntigravity
    }

    @Published private(set) var apps: [ListedApp] = []
    @Published private(set) var selected: Set<String>
    @Published private(set) var applied: Set<String> = []
    @Published private(set) var status = Status.checking
    @Published private(set) var busy = false
    @Published private(set) var port: Int?
    @Published var filter = ""
    @Published var error: String?

    private let flClash = FlClash()
    private let preferences = UserDefaults.standard
    private static let selectedKey = "ProxiedApplicationPaths"
    private static let customKey = "AdditionalApplicationPaths"
    private static let agyPathKey = "AntigravityCLIPath"
    private static let desktopPathKey = "AntigravityDesktopPath"
    private var updateWindow = UpdateWindow()
    private var session: BridgeSession?
    private var activeProfile: BridgeProfile?
    private var failedProfile: BridgeProfile?
    private var loginPath: String?
    private var lastLoginPathCheck: ContinuousClock.Instant?
    private var statusTimer: AnyCancellable?
    private var recentExits: [ContinuousClock.Instant] = []
    private var lastShellFiles: [InstallStamp?]?
    private var checking = false
    private var quitting = false

    var routedApps: Set<String> {
        guard session?.running == true, let port, activeProfile?.proxyConfigs.first?.port == port else { return [] }
        return applied
    }

    init() {
        selected = Set(preferences.stringArray(forKey: Self.selectedKey) ?? [])
        refreshApps()
        refreshStatus()
        statusTimer = Timer.publish(every: 4, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in self?.checkForUpdates() }
        refreshLoginPath()
    }

    private func findCLI() -> ListedApp? {
        let preferred = preferences.string(forKey: Self.agyPathKey).map { URL(fileURLWithPath: $0) }
        let finderPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let searchPath = [loginPath, finderPath].compactMap { $0 }.joined(separator: ":")
        return ListedApp.antigravityCLI(preferred: preferred, environmentPath: searchPath)
    }

    private var desktopPath: String? { preferences.string(forKey: Self.desktopPathKey) }

    var missingAntigravityNames: String {
        let present = Set(apps.map(\.id))
        let missing = selected.subtracting(present)
        var names = [String]()
        if missing.contains(ListedApp.antigravityCLIID) { names.append("agy CLI") }
        if missing.contains(where: { $0 == desktopPath || $0.hasSuffix("/Antigravity.app") }) {
            names.append("Antigravity 桌面端")
        }
        return names.joined(separator: " 和 ")
    }

    private func rememberDesktop() {
        if let desktop = apps.first(where: { $0.bundleID == ListedApp.antigravityBundleID && selected.contains($0.id) }),
           desktop.id != desktopPath {
            preferences.set(desktop.id, forKey: Self.desktopPathKey)
        }
    }

    private func checkForUpdates() {
        guard !busy, !checking, !quitting else { return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let files = [".zshrc", ".zprofile", ".zshenv", ".profile", ".bash_profile", ".bashrc", ".config/fish/config.fish"]
            .map { InstallStamp(home.appendingPathComponent($0)) }
        if let lastShellFiles, files != lastShellFiles {
            lastLoginPathCheck = nil
            refreshLoginPath()
        }
        lastShellFiles = files

        let previous = apps.first(where: \.isCommandLine)?.commandURLs
        let desktops = Set(apps.filter { $0.bundleID == ListedApp.antigravityBundleID }.map(\.url))
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: ListedApp.antigravityBundleID)
            .compactMap(\.bundleURL)
        let saved = selected.filter { $0 == desktopPath || $0.hasSuffix("/Antigravity.app") }
        let locations = ListedApp.desktopLocations + running + saved.map { URL(fileURLWithPath: $0) }
        let paths = Set(locations.map { $0.standardizedFileURL.resolvingSymlinksInPath().path })
        let missing = desktops.contains { !FileManager.default.fileExists(atPath: $0.path) }
        let added = paths.subtracting(desktops.map(\.path)).contains { FileManager.default.fileExists(atPath: $0) }
        if findCLI()?.commandURLs != previous || missing || added { refreshApps() }
        refreshStatus()
    }

    func refreshLoginPath() {
        let now = ContinuousClock.now
        if let lastLoginPathCheck, lastLoginPathCheck.duration(to: now) < .seconds(10) { return }
        lastLoginPathCheck = now
        Task {
            guard let detected = await ShellDiscovery.loginPath(), detected != loginPath else { return }
            loginPath = detected
            refreshApps()
            refreshStatus()
        }
    }

    func refreshApps() {
        let homeApplications = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
        let directories: [URL] = [
            URL(fileURLWithPath: "/Applications"), homeApplications,
            URL(fileURLWithPath: "/System/Applications")
        ]
        var paths = directories.flatMap { directory -> [URL] in
            guard let contents = FileManager.default.enumerator(at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsPackageDescendants, .skipsHiddenFiles]) else { return [] }
            return contents.compactMap { item in
                guard let url = item as? URL, url.pathExtension.lowercased() == "app" else { return nil }
                return url
            }
        }
        paths += NSWorkspace.shared.runningApplications.compactMap {
            $0.activationPolicy == .regular ? $0.bundleURL : nil
        }
        if let desktop = NSWorkspace.shared.urlForApplication(withBundleIdentifier: ListedApp.antigravityBundleID) {
            paths.append(desktop)
        }
        let additional = preferences.stringArray(forKey: Self.customKey) ?? []
        paths += (additional + selected.filter { $0.hasPrefix("/") }).map { URL(fileURLWithPath: $0) }

        var found: [String: ListedApp] = [:]
        for path in paths {
            if FileManager.default.fileExists(atPath: path.path), let app = ListedApp(url: path) { found[app.id] = app }
        }
        if let cli = findCLI() { found[cli.id] = cli }
        let migrated = ListedApp.migrateDesktop(in: selected, installed: found, rememberedPath: desktopPath)
        if !busy, migrated != selected {
            selected = migrated
            preferences.set(selected.sorted(), forKey: Self.selectedKey)
        }
        apps = found.values.sorted { first, second in
            if first.sortPriority != second.sortPriority { return first.sortPriority < second.sortPriority }
            let order = first.name.localizedStandardCompare(second.name)
            return order == .orderedSame ? first.id < second.id : order == .orderedAscending
        }
        rememberDesktop()
    }

    func refreshStatus() {
        guard !busy, !checking, !quitting else { return }
        if let session, !session.running, activeProfile != nil {
            let now = ContinuousClock.now
            recentExits.removeAll { $0.duration(to: now) > .seconds(60) }
            recentExits.append(now)
            failedProfile = recentExits.count > 3 ? activeProfile : nil
            if session.hasExited { self.session = nil }
            activeProfile = nil
            applied = []
        }
        guard BridgeSession.isInstalled && BridgeSession.supportsCLI else {
            port = nil
            failedProfile = nil
            status = BridgeSession.isInstalled ? .updateBridge : .noBridge
            return
        }
        guard flClash.isRunning else {
            port = nil
            failedProfile = nil
            status = flClash.url == nil ? .noFlClash : .flClashStopped
            return
        }
        checking = true
        Task {
            let detected = await flClash.detectPort()
            checking = false
            guard !busy, !quitting else { return }
            port = detected
            guard let detected else {
                failedProfile = nil
                status = .noSOCKSPort
                return
            }
            do {
                let missing = !missingAntigravityNames.isEmpty
                let retainRules = missing && activeProfile?.needsRelay == true &&
                    activeProfile?.proxyConfigs.first?.port == detected
                if updateWindow.shouldWait(missing: retainRules) {
                    status = .waitingForUpdate
                    return
                }
                let current = try profile(for: selected, port: detected)
                if current == activeProfile && (session == nil || session?.running == true) {
                    status = missing ? .missingAntigravity : .ready
                } else if current != nil && current == failedProfile {
                    status = .paused
                } else {
                    change(to: selected, profile: current)
                }
            } catch {
                status = .paused
            }
        }
    }

    func set(_ on: Bool, for app: ListedApp) {
        guard !busy, !quitting, !on || port != nil else { return }
        var updated = selected
        if on { updated.insert(app.id) } else { updated.remove(app.id) }
        if updated != selected { applyChoice(updated) }
    }

    func retry() {
        guard !busy, !quitting, port != nil else { return }
        recentExits.removeAll()
        refreshApps()
        applyChoice(selected)
    }

    private func profile(for selected: Set<String>, port: Int?) throws -> BridgeProfile? {
        let entries = apps.filter { selected.contains($0.id) }
        guard let port, !entries.isEmpty else { return nil }
        return try BridgeProfile(apps: entries, port: port)
    }

    private func applyChoice(_ requested: Set<String>) {
        do {
            let current = try profile(for: requested, port: port ?? activeProfile?.proxyConfigs.first?.port)
            change(to: requested, profile: current)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func change(to requested: Set<String>, profile: BridgeProfile?) {
        let previousProfile = activeProfile
        let previousApps = applied
        let present = Set(apps.filter { requested.contains($0.id) }.map(\.id))
        busy = true
        error = nil
        status = .starting
        Task {
            do {
                if profile != activeProfile || session?.running == false {
                    try await activate(profile, paths: present)
                }
                selected = requested
                rememberDesktop()
                preferences.set(selected.sorted(), forKey: Self.selectedKey)
                failedProfile = nil
            } catch {
                let problem = error.localizedDescription
                failedProfile = profile
                if !quitting, let previousProfile, activeProfile != previousProfile {
                    try? await activate(previousProfile, paths: previousApps)
                }
                if !quitting { self.error = problem }
            }
            status = port == nil ? .checking : .ready
            busy = false
            refreshStatus()
        }
    }

    private func activate(_ profile: BridgeProfile?, paths: Set<String>) async throws {
        guard !quitting else { throw CancellationError() }
        if let session { try await session.stop() }
        session = nil
        activeProfile = nil
        applied = []
        guard let profile, !quitting else { return }

        let connected = try await BridgeSession(profile: profile)
        guard !quitting else {
            try await connected.stop()
            throw CancellationError()
        }
        session = connected
        do {
            try await connected.waitUntilReady { phase in
                guard !quitting else { return }
                switch phase {
                case .approval: status = .approval
                case .configuration: status = .configuration
                default: break
                }
            }
            guard !quitting else { throw CancellationError() }
            activeProfile = profile
            applied = paths
        } catch {
            try? await connected.stop()
            if session === connected && connected.hasExited { session = nil }
            throw error
        }
    }

    func shutDown() async {
        quitting = true
        if let session { try? await session.stop() }
    }

    func chooseApp() {
        let panel = NSOpenPanel()
        panel.title = "添加应用"
        panel.prompt = "添加"
        panel.message = "选择一个 macOS 应用，或 agy 可执行文件。"
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle, .unixExecutable]
        panel.canChooseDirectories = false
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            if ListedApp.isAgyExecutable(url) {
                self.preferences.set(url.path, forKey: Self.agyPathKey)
                self.refreshApps()
                self.refreshStatus()
                return
            }
            guard let app = ListedApp(url: url) else {
                self.error = "请选择一个 macOS 应用，或 agy 可执行文件。"
                return
            }
            var added = Set(self.preferences.stringArray(forKey: Self.customKey) ?? [])
            added.insert(app.id)
            self.preferences.set(added.sorted(), forKey: Self.customKey)
            self.refreshApps()
        }
    }

    func openFlClash() {
        NSWorkspace.shared.open(flClash.url ?? FlClash.downloadURL)
    }

    func openExtensionsSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.ExtensionsPreferences") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct AppProxyWindow: View {
    @ObservedObject var model: AppProxyModel
    @FocusState private var focusSearch: Bool

    private var visibleApps: [ListedApp] {
        let query = model.filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? model.apps : model.apps.filter {
            $0.name.localizedStandardContains(query) ||
            $0.accessibilityID.localizedStandardContains(query) ||
            $0.url.deletingPathExtension().lastPathComponent.localizedStandardContains(query)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if model.status != .ready {
                statusMessage
                    .padding(.horizontal, 28)
                    .padding(.bottom, 16)
            }
            searchBar
                .padding(.horizontal, 28)
                .padding(.bottom, 12)

            if visibleApps.isEmpty {
                ContentUnavailableView.search(text: model.filter)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(visibleApps) { app in
                            appRow(app)
                            Divider().overlay(.quaternary).padding(.leading, 60)
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.8))
                .clipShape(.rect(cornerRadius: 13))
                .overlay {
                    RoundedRectangle(cornerRadius: 13)
                        .strokeBorder(.primary.opacity(0.09))
                        .allowsHitTesting(false)
                }
                .padding(.horizontal, 28)
            }

            HStack {
                Text("\(model.apps.count) 个应用").foregroundStyle(.secondary)
                Spacer()
                let activeCount = model.routedApps.count
                Text("\(activeCount) 个应用使用代理")
                    .foregroundStyle(activeCount == 0 ? Color.secondary : Color.accentColor)
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 29)
            .padding(.vertical, 15)
        }
        .frame(minWidth: 460, minHeight: 435)
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(Color(red: 0.36, green: 0.32, blue: 0.82))
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshApps()
            model.refreshStatus()
            model.refreshLoginPath()
        }
        .onExitCommand {
            model.filter = ""
            focusSearch = false
        }
        .alert("应用代理", isPresented: Binding(
            get: { model.error != nil },
            set: { if !$0 { model.error = nil } }
        )) {
            Button("好", role: .cancel) { model.error = nil }
        } message: {
            Text(model.error ?? "")
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 23, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 46, height: 46)
                .background {
                    RoundedRectangle(cornerRadius: 13)
                        .fill(LinearGradient(
                            colors: [Color(red: 0.49, green: 0.43, blue: 0.95),
                                     Color(red: 0.28, green: 0.24, blue: 0.70)],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        ))
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("应用代理").font(.system(size: 25, weight: .bold))
                Text("打开走 FlClash，关闭走系统默认")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Label {
                if let port = model.port {
                    Text("FlClash · \(String(port))")
                } else {
                    Text("FlClash")
                }
            } icon: {
                Circle()
                    .fill(model.status == .ready ? Color.green : Color.orange)
                    .frame(width: 6, height: 6)
            }
            .font(.system(size: 11, weight: .semibold))
            .padding(.vertical, 6)
            .padding(.horizontal, 9)
            .background(.primary.opacity(0.06), in: Capsule())
            .padding(.top, 3)
        }
        .padding(.horizontal, 28)
        .padding(.top, 17)
        .padding(.bottom, 20)
    }

    private var statusMessage: some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
            Group {
                switch model.status {
                case .ready: EmptyView()
                case .checking: Text("正在检查本地代理…")
                case .noBridge: Text("首次使用需要安装 ProxyBridge。")
                case .updateBridge: Text("请将 ProxyBridge 更新到 4.1.3 或更新版本。")
                case .noFlClash: Text("请先安装 FlClash。")
                case .flClashStopped: Text("请打开 FlClash 并启动代理。")
                case .noSOCKSPort: Text("请在 FlClash 中启用本地混合端口或 SOCKS5 端口。")
                case .starting: Text("正在应用代理设置…")
                case .approval: Text("请在系统设置中启用 ProxyBridge 网络扩展。")
                case .configuration: Text("如果 macOS 询问，请允许添加网络配置。")
                case .paused: Text("已保存的应用代理目前未生效。")
                case .waitingForUpdate: Text("正在等待 \(model.missingAntigravityNames) 完成替换，暂时保留原规则。")
                case .missingAntigravity: Text("暂未找到 \(model.missingAntigravityNames)，检测到后会自动恢复。")
                }
            }
            .font(.system(size: 12))
            .frame(maxWidth: .infinity, alignment: .leading)
            if model.status == .approval {
                Button("系统设置") { model.openExtensionsSettings() }
            } else if model.status == .noBridge {
                Button("安装 ProxyBridge") { BridgeSession.openInstaller() }
            } else if model.status == .updateBridge {
                Button("更新 ProxyBridge") { BridgeSession.openInstaller() }
            } else if model.status == .noFlClash {
                Button("下载 FlClash") { model.openFlClash() }
            } else if model.status == .flClashStopped || model.status == .noSOCKSPort {
                Button("打开 FlClash") { model.openFlClash() }
            } else if model.status == .paused {
                Button("重连") { model.retry() }
            }
        }
        .padding(9)
        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索应用", text: $model.filter)
                    .textFieldStyle(.plain)
                    .focused($focusSearch)
                    .accessibilityIdentifier("AppSearch")
                if !model.filter.isEmpty {
                    Button { model.filter = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

            Button {
                model.chooseApp()
            } label: {
                Label("添加应用", systemImage: "plus")
            }
            .controlSize(.regular)
        }
    }

    private func appRow(_ app: ListedApp) -> some View {
        let selected = model.selected.contains(app.id)
        let active = model.routedApps.contains(app.id)
        return HStack(spacing: 12) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: app.iconPath))
                .resizable()
                .interpolation(.high)
                .frame(width: 34, height: 34)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(app.name).font(.system(size: 13, weight: .semibold))
                Text(active ? "FlClash" : (selected ? "等待连接" : "系统默认"))
                    .font(.system(size: 11))
                    .foregroundStyle(active ? Color.accentColor : Color.secondary)
            }
            Spacer()
            Toggle(app.name, isOn: Binding(
                get: { selected },
                set: { model.set($0, for: app) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(model.busy || (!selected && model.port == nil))
            .accessibilityIdentifier(app.accessibilityID)
            .accessibilityHint("打开时应用 FlClash 代理规则")
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 8)
        .frame(height: 56)
    }
}

@MainActor
final class AppProxyDelegate: NSObject, NSApplicationDelegate {
    let model = AppProxyModel()

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await model.shutDown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct AppProxyApp: App {
    @NSApplicationDelegateAdaptor(AppProxyDelegate.self) private var delegate

    var body: some Scene {
        Window("应用代理", id: "applications") {
            AppProxyWindow(model: delegate.model)
        }
        .defaultSize(width: 560, height: 595)
        .defaultPosition(.center)
        .windowResizability(.contentMinSize)
    }
}
