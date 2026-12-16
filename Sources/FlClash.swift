import AppKit
import Network
import os

struct FlClash {
    static let bundleID = "com.follow.clash"
    static let downloadURL = URL(string: "https://github.com/chen08209/FlClash/releases/latest")!

    var url: URL? {
        let candidates = [
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID),
            URL(fileURLWithPath: "/Applications/FlClash.app"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/FlClash.app")
        ]
        return candidates.compactMap { $0 }.first { Bundle(url: $0)?.bundleIdentifier == Self.bundleID }
    }

    private var runningApps: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID)
    }

    var isRunning: Bool { !runningApps.isEmpty }

    func detectPort() async -> Int? {
        let corePaths = Set(runningApps.compactMap(\.bundleURL).flatMap { app in
            let binary = app.appendingPathComponent("Contents/MacOS/FlClashCore")
            return [binary.path, binary.resolvingSymlinksInPath().path]
        })
        guard !corePaths.isEmpty else { return nil }
        let preferred = preferredPorts()
        return await Task.detached(priority: .utility) { () -> Int? in
            let listeners = Self.output("/usr/sbin/netstat", ["-anv", "-p", "tcp"]) ?? ""
            let ordered: [Int]
            if listeners.split(separator: "\n").contains(where: { $0.hasPrefix("Proto") }) {
                let processes = Self.output("/bin/ps", ["-axo", "pid=,comm="]) ?? ""
                let ports = Self.listeningPorts(netstat: listeners, processes: processes, corePaths: corePaths)
                ordered = preferred.filter { ports.contains($0) } + ports.subtracting(preferred).sorted()
            } else {
                // macOS may redact the socket table for a process launched by Finder.
                ordered = preferred
            }
            return ordered.first(where: Self.acceptsSOCKS5)
        }.value
    }

    private func preferredPorts() -> [Int] {
        CFPreferencesAppSynchronize(Self.bundleID as CFString)
        let home = FileManager.default.homeDirectoryForCurrentUser
        let prefs = home.appendingPathComponent("Library/Preferences/\(Self.bundleID).plist")
        let plist = (try? Data(contentsOf: prefs)).flatMap {
            (try? PropertyListSerialization.propertyList(from: $0, format: nil)) as? [String: Any]
        }
        let raw = CFPreferencesCopyAppValue("flutter.config" as CFString, Self.bundleID as CFString) as? String
            ?? (plist?["flutter.config"] as? String)
        let keys = ["mixed-port", "socks-port"]
        if let raw, let settings = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any],
           let config = settings["patchClashConfig"] as? [String: Any] {
            return keys.compactMap { config[$0] as? Int }.filter { (1...65535).contains($0) }
        }

        let path = home.appendingPathComponent("Library/Application Support/\(Self.bundleID)/config.yaml")
        guard let handle = try? FileHandle(forReadingFrom: path) else { return [] }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 32_768) else { return [] }
        let config = String(decoding: data, as: UTF8.self)
        let pairs = config.split(separator: "\n").filter { $0.first?.isWhitespace == false }.compactMap { line -> (String, Int)? in
            let fields = line.split(separator: ":", maxSplits: 1)
            guard fields.count == 2, keys.contains(String(fields[0])),
                  let first = fields[1].split(separator: "#").first,
                  let value = Int(first.trimmingCharacters(in: .whitespaces)), (1...65535).contains(value) else { return nil }
            return (String(fields[0]), value)
        }
        return keys.compactMap { key in pairs.first { $0.0 == key }?.1 }
    }

    static func listeningPorts(netstat: String, processes: String, corePaths: Set<String>) -> Set<Int> {
        let coreIDs = Set(processes.split(separator: "\n").compactMap { line -> String? in
            let columns = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard columns.count == 2 else { return nil }
            let path = String(columns[1])
            let dataVolume = "/System/Volumes/Data"
            let normalized = path.hasPrefix(dataVolume + "/") ? String(path.dropFirst(dataVolume.count)) : path
            guard corePaths.contains(path) || corePaths.contains(normalized) else { return nil }
            return String(columns[0])
        })
        let lines = netstat.split(separator: "\n")
        let header = lines.first { $0.hasPrefix("Proto") }?.split(whereSeparator: \.isWhitespace) ?? []
        let pidIndex: Int?
        if let pid = header.firstIndex(of: "pid"),
           let state = header.firstIndex(of: "(state)") {
            // "Local Address" and "Foreign Address" occupy one data column each.
            pidIndex = 5 + header.distance(from: state, to: pid)
        } else {
            pidIndex = nil
        }

        return Set(lines.compactMap { line -> Int? in
            let columns = line.split(whereSeparator: \.isWhitespace)
            guard columns.count > 5, ["tcp4", "tcp46"].contains(columns[0]),
                  columns[5] == "LISTEN", let dot = columns[3].lastIndex(of: ".") else { return nil }
            let host = columns[3][..<dot]
            guard ["127.0.0.1", "*", "0.0.0.0"].contains(host),
                  let port = Int(columns[3][columns[3].index(after: dot)...]),
                  (1...65535).contains(port) else { return nil }

            if let owner = columns.dropFirst(6).first(where: { $0.hasPrefix("FlClashCore:") }),
               coreIDs.contains(String(owner.dropFirst("FlClashCore:".count))) { return port }
            if let pidIndex, columns.indices.contains(pidIndex), coreIDs.contains(String(columns[pidIndex])) {
                return port
            }
            return nil
        })
    }

    static func acceptsSOCKS5(_ port: Int) -> Bool {
        guard let number = UInt16(exactly: port), let port = NWEndpoint.Port(rawValue: number) else { return false }
        let connection = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        let result = OSAllocatedUnfairLock(initialState: false)
        let finished = DispatchSemaphore(value: 0)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                connection.send(content: Data([5, 1, 0]), completion: .contentProcessed { error in
                    guard error == nil else { finished.signal(); return }
                    connection.receive(minimumIncompleteLength: 2, maximumLength: 2) { data, _, _, error in
                        result.withLock { $0 = error == nil && data == Data([5, 0]) }
                        finished.signal()
                    }
                })
            case .failed, .cancelled:
                finished.signal()
            default:
                break
            }
        }
        connection.start(queue: DispatchQueue(label: "AppProxy.SOCKS5Probe"))
        let responded = finished.wait(timeout: .now() + .milliseconds(700)) == .success
        connection.stateUpdateHandler = nil
        connection.cancel()
        return responded && result.withLock { $0 }
    }

    private static func output(_ program: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
        } catch {
            return nil
        }
    }
}
