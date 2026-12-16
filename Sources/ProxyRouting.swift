import AppKit
import Foundation
import Security

struct RoutingError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    init(_ message: String) {
        self.message = message
    }
}

struct BridgeProfile: Encodable, Equatable {
    static let relayID = "antigravity-https"

    struct Proxy: Encodable, Equatable {
        let id: String
        let name = "FlClash"
        let host = "127.0.0.1"
        let type = "socks5"
        let port: Int
        var username: String?
        var password: String?
        let sendDomain = false
    }

    struct Rule: Encodable, Equatable {
        let processNames: String
        let targetHosts: String
        var targetPorts = "*"
        let action: String
        let enabled = true
        let networkProtocol: String

        enum CodingKeys: String, CodingKey {
            case processNames, targetHosts, targetPorts, action, enabled
            case networkProtocol = "protocol"
        }
    }

    let name = "App Proxy"
    let dnsEnabled = false
    let defaultProxyId = "flclash-local"
    var proxyConfigs: [Proxy]
    let proxyRules: [Rule]
    // Local comparison only. A replacement refreshes the running session once.
    private let installedFiles: [String: InstallStamp]
    enum CodingKeys: CodingKey {
        case name, dnsEnabled, defaultProxyId, proxyConfigs, proxyRules
    }
    var needsRelay: Bool { proxyRules.contains { $0.action == Self.relayID } }

    init(apps: [ListedApp], port: Int) throws {
        var stamps: [String: InstallStamp] = [:]
        for file in apps.flatMap(\.installFiles) { stamps[file.path] = InstallStamp(file) }
        installedFiles = stamps
        proxyConfigs = [Proxy(id: defaultProxyId, port: port)]
        var patterns = Set<String>()
        var antigravity = Set<String>()
        let invalid = CharacterSet(charactersIn: ",;*?\\").union(.newlines)
        let dataVolume = "/System/Volumes/Data"
        for app in apps {
            var appPatterns = Set<String>()
            // App bundles include their helpers. An executable matches only its file paths.
            let suffix = app.isCommandLine ? "" : "/Contents/*"
            let urls = app.isCommandLine ? app.commandURLs : [app.url]
            let paths = Set(urls.flatMap { [$0.path, $0.resolvingSymlinksInPath().path] })
            for path in paths {
                guard path.hasPrefix("/"), path.rangeOfCharacter(from: invalid) == nil else {
                    throw RoutingError("\(app.name) 的路径包含代理规则无法识别的字符。")
                }
                appPatterns.insert(path + suffix)
                if path.hasPrefix("/Applications/") || path.hasPrefix("/Users/") ||
                    path.hasPrefix("/opt/") || path.hasPrefix("/usr/local/") {
                    appPatterns.insert(dataVolume + path + suffix)
                } else if path.hasPrefix(dataVolume + "/") {
                    appPatterns.insert(String(path.dropFirst(dataVolume.count)) + suffix)
                }
            }
            if let bundleID = app.bundleID, bundleID.rangeOfCharacter(from: invalid) == nil {
                appPatterns.insert(bundleID)
            }
            patterns.formUnion(appPatterns)
            if app.isAntigravity { antigravity.formUnion(appPatterns) }
        }
        if patterns.isEmpty {
            proxyRules = []
        } else {
            var rules = [
                Rule(processNames: "*", targetHosts: "127.*.*.*;::1;localhost;::ffff:127.0.0.1",
                     action: "DIRECT", networkProtocol: "TCP")
            ]
            if !antigravity.isEmpty {
                rules.append(Rule(processNames: antigravity.sorted().joined(separator: ";"),
                                  targetHosts: "*", targetPorts: "443", action: Self.relayID, networkProtocol: "TCP"))
            }
            rules.append(Rule(processNames: patterns.sorted().joined(separator: ";"), targetHosts: "*",
                              action: defaultProxyId, networkProtocol: "BOTH"))
            proxyRules = rules
        }
    }
}

@MainActor
final class BridgeSession {
    enum Phase: Equatable {
        case starting, approval, configuration, ready, exited
    }

    nonisolated static let bundleID = "com.interceptsuite.ProxyBridge"
    private static let app = URL(fileURLWithPath: "/Applications/ProxyBridge.app")
    static let executable = app.appendingPathComponent("Contents/MacOS/ProxyBridge")
    private static let supportedVersion = "4.1.3"
    static var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: executable.path) }
    static var supportsCLI: Bool {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let settings = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let version = settings["CFBundleShortVersionString"] as? String else {
            return false
        }
        return version.compare(supportedVersion, options: .numeric) != .orderedAscending
    }

    static func openInstaller() {
        let resource = Bundle.main.url(forResource: "ProxyBridge-4.1.3-Installer", withExtension: "pkg")
        let release = URL(string: "https://github.com/InterceptSuite/ProxyBridge/releases/tag/v4.1.3_Macos")!
        NSWorkspace.shared.open(resource ?? release)
    }

    private let process = Process()
    private let pipe = Pipe()
    private let expectedRules: Int
    private var relay: HostnameRelay?
    private var buffer = Data()
    private var error: String?
    private(set) var phase = Phase.starting
    private var countMatches = false
    private var stopping = false

    var running: Bool { process.isRunning && relay?.running != false }
    var hasExited: Bool { !process.isRunning }

    init(profile: BridgeProfile, verbose: Bool = false) async throws {
        try Self.validateInstallation()
        expectedRules = profile.proxyRules.count
        var configured = profile
        if profile.needsRelay, let port = profile.proxyConfigs.first?.port {
            let service = try HostnameRelay(port: port)
            relay = service
            do {
                configured.proxyConfigs.append(try await service.start())
            } catch {
                service.stop()
                throw error
            }
        }

        let input = Pipe()
        process.executableURL = Self.executable
        process.arguments = ["--cli", "--profile", "-", "--verbose", verbose ? "2" : "0"]
        process.standardInput = input
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            Task { @MainActor [weak self] in self?.consume(data) }
        }
        do {
            let encoded = try JSONEncoder().encode(configured)
            try process.run()
            signal(SIGPIPE, SIG_IGN)
            try input.fileHandleForWriting.write(contentsOf: encoded)
            try input.fileHandleForWriting.close()
        } catch {
            relay?.stop()
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            pipe.fileHandleForReading.readabilityHandler = nil
            throw error
        }
    }

    private static func validateInstallation() throws {
        guard isInstalled else {
            throw RoutingError("请先安装经过签名的 ProxyBridge。")
        }
        guard supportsCLI else {
            throw RoutingError("请将 ProxyBridge 更新到 \(supportedVersion) 或更新版本。")
        }
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let signingRequirement = "anchor apple generic and identifier \"com.interceptsuite.ProxyBridge\" and certificate leaf[subject.OU] = \"L4HJT32Z59\""
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess,
              let code,
              SecRequirementCreateWithString(signingRequirement as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess else {
            throw RoutingError("无法验证 ProxyBridge 的开发者签名。")
        }
    }

    private func consume(_ chunk: Data) {
        buffer.append(chunk)
        while let newline = buffer.firstIndex(of: 10) {
            let line = String(decoding: buffer[..<newline], as: UTF8.self)
            buffer.removeSubrange(...newline)
            if line.contains("waiting for your approval") {
                phase = .approval
            } else if line.hasPrefix("Network configuration:") {
                phase = .configuration
            } else if line.hasPrefix("Profile "), line.hasSuffix(", \(expectedRules) rules applied") {
                countMatches = true
            } else if line.hasPrefix("Redirecting traffic.") {
                if countMatches { phase = .ready }
                else { error = "ProxyBridge 未接受全部应用规则。" }
            } else if line.hasPrefix("ERROR:") {
                if line.contains("Another ProxyBridge CLI") || line.contains("ProxyBridge app is running") {
                    error = "请退出其他正在运行的 ProxyBridge 会话。"
                } else {
                    error = line
                }
            }
        }
        if buffer.count > 65_536 { buffer = Data(buffer.suffix(4_096)) }
        if chunk.isEmpty {
            relay?.stop()
            phase = .exited
        }
    }

    func waitUntilReady(onPhase: (Phase) -> Void) async throws {
        let start = ContinuousClock.now
        while start.duration(to: .now) < .seconds(310) {
            onPhase(phase)
            if let error { throw RoutingError(error) }
            if phase == .ready && running { return }
            if relay?.running == false { throw RoutingError("Antigravity 域名转发已停止。") }
            if phase == .exited || !process.isRunning {
                try await Task.sleep(for: .milliseconds(120))
                throw RoutingError(error ?? "ProxyBridge 已退出。请检查 macOS 网络扩展是否获准启用。")
            }
            try await Task.sleep(for: .milliseconds(120))
        }
        throw RoutingError("等待 macOS 启用 ProxyBridge 超时。")
    }

    func stop() async throws {
        if !stopping {
            stopping = true
            relay?.stop()
            if process.isRunning { process.terminate() }
        }
        let start = ContinuousClock.now
        while process.isRunning && start.duration(to: .now) < .seconds(7) {
            try await Task.sleep(for: .milliseconds(70))
        }
        guard !process.isRunning else { throw RoutingError("ProxyBridge 正在停止，请稍后重试。") }
        pipe.fileHandleForReading.readabilityHandler = nil
    }
}
