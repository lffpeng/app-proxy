import Foundation

// Run from the project root with the swiftc command in README.md.
@main
struct AntigravityRegression {
    static func main() throws {
        try checkUpdates()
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
        let off = try BridgeProfile(apps: [], port: 7890)
        precondition(!off.needsRelay && off.proxyRules.isEmpty)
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
