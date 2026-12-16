import AppKit
import Darwin

let identifier = "com.ping.local.appproxy"
let candidate = URL(fileURLWithPath: CommandLine.arguments[1])
let destination = URL(fileURLWithPath: CommandLine.arguments[2])
let files = FileManager.default
let existing = files.fileExists(atPath: destination.path)

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func waitFor(_ seconds: TimeInterval, until condition: () -> Bool) -> Bool {
    let limit = Date().addingTimeInterval(seconds)
    while !condition() && Date() < limit {
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    return condition()
}

func running() -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: identifier).filter { !$0.isTerminated }
}

func openInstalled() -> Bool {
    let open = Process()
    open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    open.arguments = [destination.path]
    do { try open.run() } catch { return false }
    open.waitUntilExit()
    guard open.terminationStatus == 0 else { return false }
    return waitFor(12) {
        running().contains {
            $0.bundleURL?.resolvingSymlinksInPath().path == destination.resolvingSymlinksInPath().path &&
            $0.isFinishedLaunching
        }
    }
}

func swapBundles() -> Bool {
    renamex_np(candidate.path, destination.path, UInt32(RENAME_SWAP)) == 0
}

guard Bundle(url: candidate)?.bundleIdentifier == identifier,
      !existing || Bundle(url: destination)?.bundleIdentifier == identifier else {
    fail("应用标识不匹配，请检查安装路径。")
}
let previous = running()
for app in previous { app.terminate() }
guard waitFor(12, until: { previous.allSatisfy(\.isTerminated) }) else {
    fail("应用代理仍在运行，请退出后重试。")
}

// On an upgrade the previous bundle stays in staging until launch succeeds.
let marker = candidate.deletingLastPathComponent().appendingPathComponent("keep-previous")
if existing { try Data().write(to: marker) }
let installed = existing ? swapBundles() : renamex_np(candidate.path, destination.path, UInt32(RENAME_EXCL)) == 0
if !installed {
    let message = String(cString: strerror(errno))
    try? files.removeItem(at: marker)
    if existing && !previous.isEmpty { _ = openInstalled() }
    fail("无法安装应用代理（\(message)）。")
}
if !openInstalled() {
    if existing {
        guard swapBundles() else {
            fail("自动回退失败，旧版位于 \(candidate.path)。")
        }
        try? files.removeItem(at: marker)
        if !previous.isEmpty { _ = openInstalled() }
        fail("新版启动失败，已恢复旧版。")
    }
    fail("已安装，请从访达打开应用代理。")
}
if existing { try files.removeItem(at: marker) }
