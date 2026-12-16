import Foundation
import os

enum ShellDiscovery {
    static func loginPath() async -> String? {
        await Task.detached(priority: .utility) { readLoginPath() }.value
    }

    private static func readLoginPath() -> String? {
        guard let account = getpwuid(getuid()), let shellPath = account.pointee.pw_shell else { return nil }
        let shell = URL(fileURLWithPath: String(cString: shellPath))
        let marker = "__APP_PROXY_LOGIN_PATH__="
        let command: String
        switch shell.lastPathComponent {
        case "zsh", "bash", "sh", "ksh":
            command = "printf '\(marker)%s\\n' \"$PATH\""
        case "fish":
            command = "printf '\(marker)%s\\n' (string join : $PATH)"
        default:
            return nil
        }

        let output = Pipe()
        let process = Process()
        process.executableURL = shell
        process.arguments = ["-ilc", command]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        let buffer = OSAllocatedUnfairLock(initialState: Data())
        let finished = DispatchSemaphore(value: 0)
        output.fileHandleForReading.readabilityHandler = { handle in
            let bytes = handle.availableData
            if bytes.isEmpty {
                handle.readabilityHandler = nil
                finished.signal()
                return
            }
            buffer.withLock {
                $0.append(bytes)
                if $0.count > 65_536 { $0 = Data($0.suffix(65_536)) }
            }
        }
        defer { output.fileHandleForReading.readabilityHandler = nil }
        do {
            try process.run()
        } catch {
            return nil
        }
        try? output.fileHandleForWriting.close()
        if finished.wait(timeout: .now() + .seconds(2)) == .timedOut, process.isRunning {
            process.terminate()
        }
        return buffer.withLock { bytes in
            String(decoding: bytes, as: UTF8.self).split(separator: "\n").reversed()
                .first { $0.hasPrefix(marker) }
                .map { String($0.dropFirst(marker.count)) }
        }
    }
}
