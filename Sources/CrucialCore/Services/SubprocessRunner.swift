import Foundation
import os

/// Clean Swift Concurrency wrapper over `Process` with drained pipes, timeouts, and cancellation cleanup.
public enum SubprocessRunner: Sendable {
    private static let logger = Logger(subsystem: "com.crucial.cleaner", category: "SubprocessRunner")

    public struct CommandResult: Sendable {
        public let stdout: String
        public let stderr: String
        public let exitCode: Int32

        public init(stdout: String, stderr: String, exitCode: Int32) {
            self.stdout = stdout
            self.stderr = stderr
            self.exitCode = exitCode
        }
    }

    public nonisolated static func runWithStatus(
        executable: String,
        arguments: [String],
        timeout: TimeInterval = 30.0
    ) async -> CommandResult {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            logger.error("Executable missing at path: \(executable, privacy: .public)")
            DiagnosticLogStore.recordAsync(category: "SubprocessRunner", message: "Executable missing at path: \(executable)")
            return CommandResult(stdout: "", stderr: "Executable missing at path: \(executable)", exitCode: -1)
        }

        let processBox = OSAllocatedUnfairLock<Process?>(initialState: nil)
        let timedOut = OSAllocatedUnfairLock(initialState: false)
        let cancelled = OSAllocatedUnfairLock(initialState: false)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let resumed = OSAllocatedUnfairLock(initialState: false)
                let outBuffer = OSAllocatedUnfairLock(initialState: Data())
                let errBuffer = OSAllocatedUnfairLock(initialState: Data())
                let timeoutTask = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

                stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                    } else {
                        outBuffer.withLock { $0.append(chunk) }
                    }
                }

                stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                    } else {
                        errBuffer.withLock { $0.append(chunk) }
                    }
                }

                process.terminationHandler = { proc in
                    timeoutTask.withLock { $0?.cancel(); $0 = nil }
                    processBox.withLock { $0 = nil }
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    let remOut = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    let remErr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForReading.close()

                    let outData = outBuffer.withLock { stored -> Data in
                        var combined = stored
                        combined.append(remOut)
                        return combined
                    }
                    let errData = errBuffer.withLock { stored -> Data in
                        var combined = stored
                        combined.append(remErr)
                        return combined
                    }
                    let stdout = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let stderrRaw = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let didTimeout = timedOut.withLock { $0 }
                    let wasCancelled = cancelled.withLock { $0 }
                    let stderr: String
                    if didTimeout {
                        stderr = "Command timed out after \(Int(timeout))s"
                    } else if wasCancelled {
                        stderr = "Command cancelled"
                    } else {
                        stderr = stderrRaw
                    }
                    let code: Int32 = didTimeout ? -2 : (wasCancelled ? -3 : proc.terminationStatus)
                    if code != 0 && !wasCancelled {
                        let snippet = String(stderr.prefix(240))
                        logger.error("Command failed (\(code)): \(executable, privacy: .public) \(snippet, privacy: .public)")
                        DiagnosticLogStore.recordAsync(category: "SubprocessRunner", message: "Command failed (\(code)): \(URL(fileURLWithPath: executable).lastPathComponent) \(snippet)")
                    }
                    let alreadyResumed = resumed.withLock { state -> Bool in
                        if state { return true }
                        state = true
                        return false
                    }
                    if !alreadyResumed {
                        continuation.resume(returning: CommandResult(stdout: stdout, stderr: stderr, exitCode: code))
                    }
                }

                processBox.withLock { $0 = process }
                if cancelled.withLock({ $0 }) {
                    processBox.withLock { $0 = nil }
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForReading.close()
                    continuation.resume(returning: CommandResult(stdout: "", stderr: "Command cancelled", exitCode: -3))
                    return
                }

                do {
                    try process.run()
                    if timeout > 0 {
                        let timer = Self.scheduleTimeout(seconds: timeout, processBox: processBox) {
                            timedOut.withLock { $0 = true }
                        }
                        timeoutTask.withLock { $0 = timer }
                    }
                } catch {
                    timeoutTask.withLock { $0?.cancel(); $0 = nil }
                    processBox.withLock { $0 = nil }
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForReading.close()
                    logger.error("Failed to launch \(executable, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    DiagnosticLogStore.recordAsync(category: "SubprocessRunner", message: "Failed to launch \(URL(fileURLWithPath: executable).lastPathComponent): \(error.localizedDescription)")
                    let alreadyResumed = resumed.withLock { state -> Bool in
                        if state { return true }
                        state = true
                        return false
                    }
                    if !alreadyResumed {
                        continuation.resume(returning: CommandResult(stdout: "", stderr: error.localizedDescription, exitCode: -1))
                    }
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
            Self.terminateRunningProcess(in: processBox)
        }
    }

    public nonisolated static func run(executable: String, arguments: [String], timeout: TimeInterval = 30.0) async -> String {
        await runWithStatus(executable: executable, arguments: arguments, timeout: timeout).stdout
    }

    public nonisolated static func runData(
        executable: String,
        arguments: [String],
        timeout: TimeInterval = 30.0
    ) async -> Data {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            return Data()
        }

        let processBox = OSAllocatedUnfairLock<Process?>(initialState: nil)
        let cancelled = OSAllocatedUnfairLock(initialState: false)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments

                let stdoutPipe = Pipe()
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = stdoutPipe
                // Discard stderr so large error output cannot fill the 64 KB pipe buffer and deadlock.
                process.standardError = FileHandle.nullDevice

                let resumed = OSAllocatedUnfairLock(initialState: false)
                let buffer = OSAllocatedUnfairLock(initialState: Data())
                let timeoutTask = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

                stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                    } else {
                        buffer.withLock { $0.append(chunk) }
                    }
                }

                process.terminationHandler = { _ in
                    timeoutTask.withLock { $0?.cancel(); $0 = nil }
                    processBox.withLock { $0 = nil }
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    let remaining = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    try? stdoutPipe.fileHandleForReading.close()
                    let data = buffer.withLock { stored -> Data in
                        var combined = stored
                        combined.append(remaining)
                        return combined
                    }
                    let alreadyResumed = resumed.withLock { state -> Bool in
                        if state { return true }
                        state = true
                        return false
                    }
                    if !alreadyResumed {
                        continuation.resume(returning: cancelled.withLock { $0 } ? Data() : data)
                    }
                }

                processBox.withLock { $0 = process }
                if cancelled.withLock({ $0 }) {
                    processBox.withLock { $0 = nil }
                    try? stdoutPipe.fileHandleForReading.close()
                    continuation.resume(returning: Data())
                    return
                }

                do {
                    try process.run()
                    if timeout > 0 {
                        let timer = Self.scheduleTimeout(seconds: timeout, processBox: processBox, onTimeout: nil)
                        timeoutTask.withLock { $0 = timer }
                    }
                } catch {
                    timeoutTask.withLock { $0?.cancel(); $0 = nil }
                    processBox.withLock { $0 = nil }
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    try? stdoutPipe.fileHandleForReading.close()
                    let alreadyResumed = resumed.withLock { state -> Bool in
                        if state { return true }
                        state = true
                        return false
                    }
                    if !alreadyResumed {
                        continuation.resume(returning: Data())
                    }
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
            Self.terminateRunningProcess(in: processBox)
        }
    }

    /// Streams incremental UTF-8 tokens from a long-running process with timeout and cancellation cleanup.
    public nonisolated static func stream(
        executable: String,
        arguments: [String],
        timeout: TimeInterval = 120.0,
        onChunk: @escaping @Sendable (String) -> Void
    ) async -> Int32 {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            return -1
        }

        let processBox = OSAllocatedUnfairLock<Process?>(initialState: nil)
        let timedOut = OSAllocatedUnfairLock(initialState: false)
        let cancelled = OSAllocatedUnfairLock(initialState: false)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let resumed = OSAllocatedUnfairLock(initialState: false)
                let errBuffer = OSAllocatedUnfairLock(initialState: Data())
                let timeoutTask = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

                stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    if data.isEmpty {
                        handle.readabilityHandler = nil
                    } else if let text = String(data: data, encoding: .utf8), !text.isEmpty {
                        onChunk(text)
                    }
                }

                stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    if data.isEmpty {
                        handle.readabilityHandler = nil
                    } else {
                        errBuffer.withLock { $0.append(data) }
                    }
                }

                process.terminationHandler = { proc in
                    timeoutTask.withLock { $0?.cancel(); $0 = nil }
                    processBox.withLock { $0 = nil }
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    let trailing = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    if !trailing.isEmpty, let text = String(data: trailing, encoding: .utf8), !text.isEmpty {
                        onChunk(text)
                    }
                    let remErr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForReading.close()

                    let errData = errBuffer.withLock { stored -> Data in
                        var combined = stored
                        combined.append(remErr)
                        return combined
                    }
                    let didTimeout = timedOut.withLock { $0 }
                    let wasCancelled = cancelled.withLock { $0 }
                    let code: Int32 = didTimeout ? -2 : (wasCancelled ? -3 : proc.terminationStatus)
                    if code != 0 && !wasCancelled {
                        let stderr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let snippet = didTimeout ? "Timed out after \(Int(timeout))s" : String(stderr.prefix(240))
                        logger.error("Streaming command failed (\(code)): \(executable, privacy: .public) \(snippet, privacy: .public)")
                        DiagnosticLogStore.recordAsync(category: "SubprocessRunner", message: "Streaming command failed (\(code)): \(URL(fileURLWithPath: executable).lastPathComponent) \(snippet)")
                    }
                    let alreadyResumed = resumed.withLock { state -> Bool in
                        if state { return true }
                        state = true
                        return false
                    }
                    if !alreadyResumed {
                        continuation.resume(returning: code)
                    }
                }

                processBox.withLock { $0 = process }
                if cancelled.withLock({ $0 }) {
                    processBox.withLock { $0 = nil }
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForReading.close()
                    continuation.resume(returning: -3)
                    return
                }

                do {
                    try process.run()
                    if timeout > 0 {
                        let timer = Self.scheduleTimeout(seconds: timeout, processBox: processBox) {
                            timedOut.withLock { $0 = true }
                        }
                        timeoutTask.withLock { $0 = timer }
                    }
                } catch {
                    timeoutTask.withLock { $0?.cancel(); $0 = nil }
                    processBox.withLock { $0 = nil }
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForReading.close()
                    logger.error("Failed to launch streaming command \(executable, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    DiagnosticLogStore.recordAsync(category: "SubprocessRunner", message: "Failed to launch streaming command \(URL(fileURLWithPath: executable).lastPathComponent): \(error.localizedDescription)")
                    let alreadyResumed = resumed.withLock { state -> Bool in
                        if state { return true }
                        state = true
                        return false
                    }
                    if !alreadyResumed {
                        continuation.resume(returning: -1)
                    }
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
            Self.terminateRunningProcess(in: processBox)
        }
    }

    private nonisolated static func scheduleTimeout(
        seconds: TimeInterval,
        processBox: OSAllocatedUnfairLock<Process?>,
        onTimeout: (@Sendable () -> Void)?
    ) -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            onTimeout?()
            Self.terminateRunningProcess(in: processBox)
        }
    }

    private nonisolated static func terminateRunningProcess(in processBox: OSAllocatedUnfairLock<Process?>) {
        let pid: Int32? = processBox.withLock { proc in
            guard let proc, proc.isRunning else { return nil }
            proc.terminate()
            return proc.processIdentifier
        }
        guard let pid, pid > 0 else { return }
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .milliseconds(1500))
            let stillSamePID = processBox.withLock { proc in
                guard let proc, proc.isRunning else { return false }
                return proc.processIdentifier == pid
            }
            if stillSamePID {
                kill(pid, SIGKILL)
            }
        }
    }
}
