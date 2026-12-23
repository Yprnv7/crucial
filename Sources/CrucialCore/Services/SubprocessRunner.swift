import Foundation
import os

/// Clean Swift Concurrency wrapper over `Process` without GCD callbacks or blocking waits on the main actor.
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

    public nonisolated static func runWithStatus(executable: String, arguments: [String]) async -> CommandResult {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            logger.error("Executable missing at path: \(executable, privacy: .public)")
            DiagnosticLogStore.recordAsync(category: "SubprocessRunner", message: "Executable missing at path: \(executable)")
            return CommandResult(stdout: "", stderr: "Executable missing at path: \(executable)", exitCode: -1)
        }

        return await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            let resumed = OSAllocatedUnfairLock(initialState: false)
            let outBuffer = OSAllocatedUnfairLock(initialState: Data())
            let errBuffer = OSAllocatedUnfairLock(initialState: Data())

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
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                let remOut = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let remErr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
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
                let stderr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if proc.terminationStatus != 0 {
                    let snippet = String(stderr.prefix(240))
                    logger.error("Command failed (\(proc.terminationStatus)): \(executable, privacy: .public) \(snippet, privacy: .public)")
                    DiagnosticLogStore.recordAsync(category: "SubprocessRunner", message: "Command failed (\(proc.terminationStatus)): \(URL(fileURLWithPath: executable).lastPathComponent) \(snippet)")
                }
                let alreadyResumed = resumed.withLock { state -> Bool in
                    if state { return true }
                    state = true
                    return false
                }
                if !alreadyResumed {
                    continuation.resume(returning: CommandResult(stdout: stdout, stderr: stderr, exitCode: proc.terminationStatus))
                }
            }

            do {
                try process.run()
            } catch {
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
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
    }

    public nonisolated static func run(executable: String, arguments: [String]) async -> String {
        await runWithStatus(executable: executable, arguments: arguments).stdout
    }

    public nonisolated static func runData(executable: String, arguments: [String]) async -> Data {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            return Data()
        }

        return await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments

            let stdoutPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = Pipe()

            let resumed = OSAllocatedUnfairLock(initialState: false)
            let buffer = OSAllocatedUnfairLock(initialState: Data())

            stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                } else {
                    buffer.withLock { $0.append(chunk) }
                }
            }

            process.terminationHandler = { _ in
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                let remaining = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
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
                    continuation.resume(returning: data)
                }
            }

            do {
                try process.run()
            } catch {
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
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
    }

    /// Streams incremental UTF-8 tokens from a long-running process on a cooperative background worker.
    public nonisolated static func stream(
        executable: String,
        arguments: [String],
        onChunk: @escaping @Sendable (String) -> Void
    ) async -> Int32 {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            return -1
        }

        return await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            let resumed = OSAllocatedUnfairLock(initialState: false)
            let errBuffer = OSAllocatedUnfairLock(initialState: Data())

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
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                let trailing = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                if !trailing.isEmpty, let text = String(data: trailing, encoding: .utf8), !text.isEmpty {
                    onChunk(text)
                }
                let remErr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errBuffer.withLock { stored -> Data in
                    var combined = stored
                    combined.append(remErr)
                    return combined
                }
                if proc.terminationStatus != 0 {
                    let stderr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let snippet = String(stderr.prefix(240))
                    logger.error("Streaming command failed (\(proc.terminationStatus)): \(executable, privacy: .public) \(snippet, privacy: .public)")
                    DiagnosticLogStore.recordAsync(category: "SubprocessRunner", message: "Streaming command failed (\(proc.terminationStatus)): \(URL(fileURLWithPath: executable).lastPathComponent) \(snippet)")
                }
                let alreadyResumed = resumed.withLock { state -> Bool in
                    if state { return true }
                    state = true
                    return false
                }
                if !alreadyResumed {
                    continuation.resume(returning: proc.terminationStatus)
                }
            }

            do {
                try process.run()
            } catch {
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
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
    }
}
