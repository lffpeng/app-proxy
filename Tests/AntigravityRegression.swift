import Foundation

// Run with ./test.sh. Fixtures never replace installed applications.
@main
struct AntigravityRegression {
    static func main() throws {
        try checkUpdates()
        try checkDesktopMigration()
        checkUpdateWindow()
        checkServerName()
        print("Antigravity routing tests passed")
    }

    private static func checkUpdates() throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let bin = home.appendingPathComponent(".local/bin")
        try files.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: home) }
        let command = bin.appendingPathComponent("agy")
        let before = home.appendingPathComponent("v1")
        let after = home.appendingPathComponent("v2")
        let fixture = URL(fileURLWithPath: "/usr/bin/true")
        try files.copyItem(at: fixture, to: before)
        try files.copyItem(at: fixture, to: after)
        try files.createSymbolicLink(at: command, withDestinationURL: before)

        func profile() throws -> BridgeProfile {
            let cli = ListedApp.antigravityCLI(home: home, environmentPath: "")!
            precondition(cli.id == ListedApp.antigravityCLIID)
            return try BridgeProfile(apps: [cli], port: 7890)
        }
        let original = try profile()
        precondition(original.proxyRules.first?.action == "DIRECT")
        let https = original.proxyRules.first { $0.action == BridgeProfile.relayID }!
        precondition(https.targetPorts == "443" && https.networkProtocol == "TCP")
        precondition(https.processNames.contains(before.path))
        precondition(!https.processNames.contains("/Antigravity.app/"))
        precondition(original.proxyRules.last?.networkProtocol == "BOTH")

        try files.removeItem(at: command)
        try files.createSymbolicLink(at: command, withDestinationURL: after)
        let redirected = try profile()
        precondition(original != redirected)
        precondition(redirected.proxyRules[1].processNames.contains(after.path))
        precondition(!redirected.proxyRules[1].processNames.contains(before.path))

        // Same name, same size and same modification time, but a new file identity.
        let replacement = home.appendingPathComponent("replacement")
        try files.copyItem(at: fixture, to: replacement)
        try files.removeItem(at: after)
        try files.moveItem(at: replacement, to: after)
        let updated = try profile()
        let stable = try profile()
        precondition(updated != redirected && updated == stable)
        try files.removeItem(at: command)
        let replacementCLI = home.appendingPathComponent("agy-cli")
        try files.moveItem(at: after, to: replacementCLI)
        let moved = ListedApp.antigravityCLI(preferred: command, home: home, environmentPath: home.path)!
        precondition(moved.id == ListedApp.antigravityCLIID && moved.commandURLs.contains(replacementCLI))
        let off = try BridgeProfile(apps: [], port: 7890)
        precondition(!off.needsRelay && off.proxyRules.isEmpty)
    }

    private static func checkDesktopMigration() throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: home) }
        func desktop(_ name: String) throws -> ListedApp {
            let app = home.appendingPathComponent(name + ".app")
            let contents = app.appendingPathComponent("Contents")
            let bin = contents.appendingPathComponent("MacOS")
            try files.createDirectory(at: bin, withIntermediateDirectories: true)
            try files.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: bin.appendingPathComponent(name))
            let plist = ["CFBundleIdentifier": ListedApp.antigravityBundleID, "CFBundleExecutable": name,
                         "CFBundlePackageType": "APPL", "CFBundleName": name]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
            return ListedApp(url: app)!
        }
        let oldPath = home.appendingPathComponent("Original.app").path
        let original: Set<String> = [oldPath, ListedApp.antigravityCLIID]
        let app = try desktop("Renamed")
        let migrated = ListedApp.migrateDesktop(in: original, installed: [app.id: app], rememberedPath: oldPath)
        precondition(migrated == [app.id, ListedApp.antigravityCLIID])
        let second = try desktop("Another")
        let ambiguous = ListedApp.migrateDesktop(in: original, installed: [app.id: app, second.id: second],
                                                 rememberedPath: oldPath)
        precondition(ambiguous == original)
        let profile = try BridgeProfile(apps: [app], port: 7890)
        precondition(profile.proxyRules[1].processNames.contains(app.id + "/Contents/*"))
        precondition(!profile.proxyRules[1].processNames.contains(".local/bin/agy"))
        let newHelper = app.url.appendingPathComponent("Contents/Resources/bin/renamed_helper")
        try files.createDirectory(at: newHelper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: newHelper)
        let replaced = try BridgeProfile(apps: [app], port: 7890)
        precondition(replaced != profile)
    }

    private static func checkUpdateWindow() {
        var window = UpdateWindow()
        let start = ContinuousClock.now
        precondition(window.shouldWait(missing: true, now: start))
        precondition(window.shouldWait(missing: true, now: start + .seconds(8)))
        precondition(!window.shouldWait(missing: true, now: start + .seconds(12)))
        precondition(!window.shouldWait(missing: false, now: start + .seconds(13)))
        precondition(window.shouldWait(missing: true, now: start + .seconds(14)))
        precondition(!window.shouldWait(missing: false, now: start + .seconds(15)))
    }

    private static func checkServerName() {
        let name = Data("api.example.org".utf8)
        func vector(_ bytes: Data) -> Data { Data([0, UInt8(bytes.count)]) + bytes }
        let serverNames = vector(Data([0]) + vector(name))
        let extensionData = Data([0, 0]) + vector(serverNames)
        var hello = Data(repeating: 0, count: 34)
        hello.append(contentsOf: [0, 0, 2, 0x13, 1, 1, 0])
        hello.append(vector(extensionData))
        let message = Data([1, 0]) + vector(hello)
        precondition(ClientHello.serverName(in: message) == name)
        for count in 0..<message.count {
            precondition(ClientHello.serverName(in: message.prefix(count)) == nil)
        }
        var invalid = message
        invalid[invalid.count - 1] = 0
        precondition(ClientHello.serverName(in: invalid) == nil)
    }
}
