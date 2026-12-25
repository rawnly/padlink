import Darwin
import Foundation

/// Launches the bundled `Contents/MacOS/padlink-share` CLI without elevation.
/// Replace this one launch file with the approved helper backend when it exists.
@MainActor
final class PadLinkShareProcess: PadLinkShareBackend {
    let executableURL: URL
    private var process: Process?
    private var pipes: [Pipe] = []
    private var activeRunID: UUID?

    var executablePath: String { executableURL.path }
    var backendDescription: String { executableURL.path }

    init(executableURL: URL) {
        self.executableURL = executableURL
    }

    /// Resolves only the sibling `padlink-share` next to the running app executable.
    static func bundled() -> PadLinkShareProcess {
        let running = Bundle.main.executableURL
            ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        return PadLinkShareProcess(executableURL: bundledHelperURL(forExecutable: running))
    }

    nonisolated static func bundledHelperURL(forExecutable executableURL: URL) -> URL {
        executableURL
            .deletingLastPathComponent()
            .appendingPathComponent("padlink-share")
    }

    func listControllers() async throws -> [PadLinkController] {
        try requireExecutable()
        let helperURL = executableURL
        let result = try await Task.detached(priority: .userInitiated) {
            try runListProcess(executableURL: helperURL)
        }.value
        if result.exitCode != 0 {
            throw PadLinkShareLaunchError.listFailed(
                exitCode: result.exitCode,
                message: trimmedHelperMessage(result.standardError)
            )
        }
        return PadLinkControllerList.parse(result.standardOutput)
    }

    func startShare(
        controller: PadLinkController,
        listenAddress: PadLinkLocalAddress
    ) throws -> AsyncStream<PadLinkShareEvent> {
        if let existing = process, !existing.isRunning {
            process = nil
            pipes = []
            activeRunID = nil
        }
        guard process == nil else { throw PadLinkShareLaunchError.alreadySharing }
        try requireExecutable()

        let arguments = ["share", "--device", controller.busID, "--listen", listenAddress.address]
        let helper = Process()
        helper.executableURL = executableURL
        helper.arguments = arguments
        helper.standardInput = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        helper.standardOutput = stdoutPipe
        helper.standardError = stderrPipe

        let (stream, continuation) = AsyncStream<PadLinkShareEvent>.makeStream()
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor [weak self] in self?.stopShare() }
        }

        let readers = DispatchGroup()
        startLineReader(
            handle: stdoutPipe.fileHandleForReading,
            group: readers,
            continuation: continuation,
            source: .standardOutput
        )
        startLineReader(
            handle: stderrPipe.fileHandleForReading,
            group: readers,
            continuation: continuation,
            source: .standardError
        )

        let runID = UUID()
        helper.terminationHandler = { [weak self] finished in
            let exit: PadLinkShareExit = finished.terminationReason == .uncaughtSignal
                ? .signaled(finished.terminationStatus)
                : .exited(code: finished.terminationStatus)
            readers.notify(queue: .global(qos: .utility)) {
                continuation.yield(.exited(exit))
                continuation.finish()
                Task { @MainActor [weak self] in
                    self?.finishProcess(runID: runID)
                }
            }
        }

        continuation.yield(.launching(arguments: arguments))
        do {
            try helper.run()
        } catch {
            stdoutPipe.fileHandleForWriting.closeFile()
            stderrPipe.fileHandleForWriting.closeFile()
            continuation.finish()
            throw PadLinkShareLaunchError.launchFailed(message: error.localizedDescription)
        }

        process = helper
        activeRunID = runID
        pipes = [stdoutPipe, stderrPipe]
        return stream
    }

    func stopShare() {
        guard let process, process.isRunning else { return }
        process.terminate()
    }

    private func requireExecutable() throws {
        let path = executableURL.path
        guard FileManager.default.fileExists(atPath: path) else {
            throw PadLinkShareLaunchError.bundledExecutableMissing(expectedPath: path)
        }
        guard FileManager.default.isExecutableFile(atPath: path) else {
            throw PadLinkShareLaunchError.bundledExecutableNotExecutable(path: path)
        }
    }

    private func finishProcess(runID: UUID) {
        guard activeRunID == runID else { return }
        process = nil
        activeRunID = nil
        pipes = []
    }
}

private struct PadLinkListResult: Sendable {
    let exitCode: Int32
    let standardOutput: String
    let standardError: String
}

private func runListProcess(executableURL: URL) throws -> PadLinkListResult {
    let helper = Process()
    helper.executableURL = executableURL
    helper.arguments = ["list"]
    helper.standardInput = FileHandle.nullDevice

    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    helper.standardOutput = stdoutPipe
    helper.standardError = stderrPipe

    do {
        try helper.run()
    } catch {
        throw PadLinkShareLaunchError.launchFailed(message: error.localizedDescription)
    }

    let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
    let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
    helper.waitUntilExit()

    return PadLinkListResult(
        exitCode: helper.terminationStatus,
        standardOutput: String(decoding: stdoutData, as: UTF8.self),
        standardError: String(decoding: stderrData, as: UTF8.self)
    )
}

private func trimmedHelperMessage(_ message: String) -> String {
    let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.hasPrefix("padlink-share: ") else { return trimmed }
    return String(trimmed.dropFirst("padlink-share: ".count))
}

private enum PadLinkLineSource: Sendable {
    case standardOutput
    case standardError

    func event(for line: String) -> PadLinkShareEvent {
        switch self {
        case .standardOutput:
            .standardOutput(line)
        case .standardError:
            .standardError(line)
        }
    }
}

private func startLineReader(
    handle: FileHandle,
    group: DispatchGroup,
    continuation: AsyncStream<PadLinkShareEvent>.Continuation,
    source: PadLinkLineSource
) {
    group.enter()
    DispatchQueue.global(qos: .utility).async {
        defer {
            try? handle.close()
            group.leave()
        }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let descriptor = handle.fileDescriptor
        while true {
            let count = chunk.withUnsafeMutableBytes { raw in
                Darwin.read(descriptor, raw.baseAddress, raw.count)
            }
            if count > 0 {
                buffer.append(contentsOf: chunk[0..<count])
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                break
            }

            while let newline = buffer.firstIndex(of: 0x0A) {
                var lineData = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                if lineData.last == 0x0D {
                    lineData.removeLast()
                }
                continuation.yield(source.event(for: String(decoding: lineData, as: UTF8.self)))
            }
        }

        if !buffer.isEmpty {
            var lineData = buffer[buffer.startIndex..<buffer.endIndex]
            if lineData.last == 0x0D {
                lineData.removeLast()
            }
            continuation.yield(source.event(for: String(decoding: lineData, as: UTF8.self)))
        }
    }
}
