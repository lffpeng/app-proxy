import Foundation

struct ListedApp: Identifiable {
    static let antigravityCLIID = "agy-cli"
    static let antigravityBundleID = "com.google.antigravity"
    static let desktopLocations = [URL(fileURLWithPath: "/Applications/Antigravity.app"),
                                   FileManager.default.homeDirectoryForCurrentUser
                                    .appendingPathComponent("Applications/Antigravity.app")]

    let url: URL
    let name: String
    let bundleID: String?
    let commandURLs: [URL]

    var isCommandLine: Bool { !commandURLs.isEmpty }
    var isAntigravity: Bool { isCommandLine || bundleID == Self.antigravityBundleID }
    var installFiles: [URL] {
        if isCommandLine { return commandURLs }
        guard isAntigravity else { return [] }
        // Watch directories as well, in case an update renames the helper or main executable.
        let files = ["Contents/Info.plist", "Contents/MacOS", "Contents/Resources/bin",
                     "Contents/Resources/bin/language_server"]
        var watched = files.map { url.appendingPathComponent($0) }
        if let executable = Bundle(url: url)?.executableURL { watched.append(executable) }
        return watched
    }
    var id: String { isCommandLine ? Self.antigravityCLIID : url.path }
    var accessibilityID: String { isCommandLine ? Self.antigravityCLIID : bundleID ?? name }
    var iconPath: String {
        isCommandLine ? "/System/Applications/Utilities/Terminal.app" : url.path
    }

    var sortPriority: Int {
        if bundleID == Self.antigravityBundleID { return 0 }
        return isCommandLine ? 1 : 2
    }

    init?(url: URL) {
        guard url.pathExtension.caseInsensitiveCompare("app") == .orderedSame,
              let bundle = Bundle(url: url),
              bundle.executableURL != nil,
              bundle.bundleIdentifier != FlClash.bundleID,
              bundle.bundleIdentifier != BridgeSession.bundleID,
              bundle.bundleIdentifier != Bundle.main.bundleIdentifier else { return nil }
        self.url = url.standardizedFileURL.resolvingSymlinksInPath()
        let display = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
        self.name = display ?? name ?? url.deletingPathExtension().lastPathComponent
        bundleID = bundle.bundleIdentifier
        commandURLs = []
    }

    private init(commands: [URL]) {
        url = commands[0]
        name = "Antigravity CLI（agy）"
        bundleID = nil
        commandURLs = commands
    }

    static func isAgyExecutable(_ url: URL) -> Bool {
        guard ["agy", "agy-cli"].contains(url.lastPathComponent),
              FileManager.default.isExecutableFile(atPath: url.path) else { return false }
        let executable = url.resolvingSymlinksInPath()
        guard (try? executable.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let file = try? FileHandle(forReadingFrom: executable) else { return false }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 4) else { return false }
        switch [UInt8](header) {
        case [0xcf, 0xfa, 0xed, 0xfe], [0xca, 0xfe, 0xba, 0xbe], [0xca, 0xfe, 0xba, 0xbf]:
            return true
        default:
            return false
        }
    }

    static func antigravityCLI(
        preferred: URL? = nil,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environmentPath: String = ProcessInfo.processInfo.environment["PATH"] ?? ""
    ) -> Self? {
        let files = FileManager.default
        let pathDirectories = environmentPath.split(separator: ":").filter { $0.hasPrefix("/") }
        let directories = [home.appendingPathComponent(".local/bin"), home.appendingPathComponent("bin"),
                           home.appendingPathComponent(".gemini/antigravity-cli/bin"),
                           home.appendingPathComponent(".antigravity/bin"),
                           URL(fileURLWithPath: "/opt/homebrew/bin"), URL(fileURLWithPath: "/usr/local/bin")] +
            pathDirectories.map { URL(fileURLWithPath: String($0), isDirectory: true) }
        var seen = Set<URL>()
        var found: [URL] = []
        if let preferred, isAgyExecutable(preferred) {
            found.append(preferred.standardizedFileURL)
            seen.insert(preferred.standardizedFileURL)
        }
        for directory in directories {
            for name in ["agy", "agy-cli"] {
                let executable = directory.appendingPathComponent(name).standardizedFileURL
                if seen.insert(executable).inserted && files.fileExists(atPath: executable.path) &&
                    isAgyExecutable(executable) {
                    found.append(executable)
                }
            }
        }
        return found.isEmpty ? nil : Self(commands: found)
    }

    // Migrate paths saved by earlier releases only when the replacement is unambiguous.
    static func migrateDesktop(in selection: Set<String>, installed: [String: ListedApp],
                               rememberedPath: String?) -> Set<String> {
        let desktops = installed.values.filter { $0.bundleID == antigravityBundleID }
        guard desktops.count == 1, let desktop = desktops.first else { return selection }
        let missing = selection.filter { path in
            (path == rememberedPath || path.hasSuffix("/Antigravity.app")) && installed[path] == nil
        }
        guard !missing.isEmpty else { return selection }
        return selection.subtracting(missing).union([desktop.id])
    }
}

// An updater may remove the previous binary before publishing its replacement.
// Keep the old path rules for a bounded time during that gap.
struct UpdateWindow {
    private var deadline: ContinuousClock.Instant?

    mutating func shouldWait(missing: Bool, now: ContinuousClock.Instant = .now) -> Bool {
        guard missing else {
            deadline = nil
            return false
        }
        let end = deadline ?? now.advanced(by: .seconds(12))
        deadline = end
        return now < end
    }
}

// Follow symlinks and detect an atomic replacement even when the name stays the same.
struct InstallStamp: Equatable {
    let inode: ino_t
    let modified: Int
    let nanoseconds: Int
    let size: off_t

    init?(_ url: URL) {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        inode = info.st_ino
        modified = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
        size = info.st_size
    }
}
