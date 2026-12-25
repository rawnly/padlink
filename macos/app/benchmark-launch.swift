// From the repo root: swift macos/app/benchmark-launch.swift Build/PadLink.app/Contents/MacOS/PadLinkApp
// Supply multiple Release binaries to compare them in randomized order over 30 rounds.
// Requires a graphical session. Measures window visibility, not USB discovery or input latency.
import CoreGraphics
import Foundation

func hasVisibleWindow(pid: pid_t) -> Bool {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    for window in windows ?? [] {
        guard window[kCGWindowOwnerPID as String] as? pid_t == pid,
              window[kCGWindowLayer as String] as? Int == 0,
              let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
              (bounds["Width"] ?? 0) >= 360, (bounds["Height"] ?? 0) >= 300 else { continue }
        return true
    }
    return false
}

func launch(_ executable: URL) throws -> Double {
    let app = Process()
    app.executableURL = executable
    let start = DispatchTime.now().uptimeNanoseconds
    try app.run()
    defer {
        if app.isRunning { app.terminate() }
        app.waitUntilExit()
    }
    while app.isRunning && DispatchTime.now().uptimeNanoseconds - start < 5_000_000_000 {
        if hasVisibleWindow(pid: app.processIdentifier) {
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        }
        usleep(2000)
    }
    throw LaunchError.windowNotVisibleWithinFiveSeconds
}

enum LaunchError: Error {
    case windowNotVisibleWithinFiveSeconds
}

guard CommandLine.arguments.count >= 2 else {
    print("Usage: swift benchmark-launch.swift .build/release/PadLinkApp [other-binary ...]")
    exit(2)
}
let binaries = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
var runs = Array(repeating: [Double](), count: binaries.count)
do {
    for binary in binaries {
        let first = try launch(binary)
        print(binary.path, String(format: "First launch (not necessarily cold): %.1f ms", first))
    }
    for _ in 1...30 {
        for index in binaries.indices.shuffled() {
            runs[index].append(try launch(binaries[index]))
        }
    }
} catch {
    print("Launch benchmark failed: \(error)")
    exit(1)
}
for (binary, samples) in zip(binaries, runs) {
    print(binary.path, "(ms):", samples.map { String(format: "%.1f", $0) }.joined(separator: ", "))
    let sorted = samples.sorted()
    let middle = samples.count / 2
    let median = (sorted[middle - 1] + sorted[middle]) / 2
    let p95 = sorted[Int(ceil(Double(samples.count) * 0.95)) - 1]
    print(String(format: "Median %.1f ms, p95 %.1f ms", median, p95))
}
