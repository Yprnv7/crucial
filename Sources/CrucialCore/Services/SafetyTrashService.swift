import AppKit
import Foundation
import Observation
import os

@Observable
@MainActor
public final class SafetyTrashService {
    public static let shared = SafetyTrashService()

    private static let logger = Logger(subsystem: "com.crucial.cleaner", category: "SafetyTrashService")

    private static let maxHistoryEntries = 200

    public var history: [TrashedRecord] = []
    public var lastDeletedCount: Int = 0
    public var lastFreedBytes: Int64 = 0
    public var lastBatchErrors: [String] = []

    private nonisolated static let protectedResolvedPrefixes: [String] = [
        "/System", "/usr", "/bin", "/sbin", "/private/var", "/private/etc",
        "/dev", "/Library/Extensions", "/Library/KernelExtensions",
        "/Applications/Utilities"
    ]

    private nonisolated static let protectedExactPaths: Set<String> = {
        let home = URL.homeDirectory.path
        return [
            "/", "/Applications", "/Library", "/opt", "/Volumes",
            home,
            "\(home)/Library",
            "\(home)/Desktop",
            "\(home)/Documents",
            "\(home)/Downloads",
            "\(home)/Movies",
            "\(home)/Music",
            "\(home)/Pictures"
        ]
    }()

    private nonisolated static let protectedUserSensitivePrefixes: [String] = {
        let home = URL.homeDirectory.path
        return [
            "\(home)/.ssh",
            "\(home)/.gnupg",
            "\(home)/.aws",
            "\(home)/Library/Keychains",
            "\(home)/Library/Mail",
            "\(home)/Library/Messages"
        ]
    }()

    public nonisolated static func isProtectedPath(_ resolvedPath: String) -> Bool {
        let normalized = resolvedPath.hasSuffix("/") && resolvedPath.count > 1
            ? String(resolvedPath.dropLast())
            : resolvedPath
        if protectedExactPaths.contains(normalized) { return true }
        let matchedSystem = protectedResolvedPrefixes.contains { prefix in
            normalized == prefix || normalized.hasPrefix(prefix + "/")
        }
        if matchedSystem { return true }
        return protectedUserSensitivePrefixes.contains { prefix in
            normalized == prefix || normalized.hasPrefix(prefix + "/")
        }
    }

    private init() {}

    public func trash(item: FileItem) throws {
        guard item.assessment.level != .vital else {
            Self.logger.notice("Blocked Trash attempt on vital item")
            DiagnosticLogStore.shared.record(category: "SafetyTrashService", level: "warning", message: "Blocked Trash attempt on vital item.")
            throw TrashError.protectedItem(item.path)
        }

        let resolved = item.url.resolvingSymlinksInPath().path
        if Self.isProtectedPath(resolved) {
            Self.logger.notice("Blocked Trash attempt on symlink targeting protected path")
            DiagnosticLogStore.shared.record(category: "SafetyTrashService", level: "warning", message: "Blocked Trash attempt on protected symlink target.")
            throw TrashError.symlinkTargetProtected(item.path)
        }

        do {
            var resultingURL: NSURL?
            try FileManager.default.trashItem(at: item.url, resultingItemURL: &resultingURL)
            recordHistory(originalURL: item.url, size: item.size, name: item.name)
            lastDeletedCount = 1
            lastFreedBytes += item.size
        } catch {
            Self.logger.error("Trash failed: \(error.localizedDescription, privacy: .public)")
            DiagnosticLogStore.shared.record(category: "SafetyTrashService", message: "Trash failed: \(error.localizedDescription)")
            throw TrashError.recycleFailed(item.path, error.localizedDescription)
        }
    }

    public func trashBatch(items: [FileItem]) -> (succeeded: Int, failed: Int, bytesFreed: Int64) {
        var successCount = 0
        var failCount = 0
        var freed: Int64 = 0
        var errors: [String] = []

        for item in items {
            do {
                try trash(item: item)
                successCount += 1
                freed += item.size
            } catch {
                failCount += 1
                errors.append("\(item.name): \(error.localizedDescription)")
            }
        }

        lastDeletedCount = successCount
        lastBatchErrors = errors
        return (successCount, failCount, freed)
    }

    public func trashBatchAsync(items: [FileItem]) async -> (succeeded: Int, failed: Int, bytesFreed: Int64, trashedIDs: Set<UUID>) {
        var successCount = 0
        var failCount = 0
        var freed: Int64 = 0
        var errors: [String] = []
        var trashedIDs = Set<UUID>()

        for item in items {
            if item.assessment.level == .vital {
                failCount += 1
                errors.append("\(item.name): Protected item")
                continue
            }
            let resolved = item.url.resolvingSymlinksInPath().path
            if Self.isProtectedPath(resolved) {
                failCount += 1
                errors.append("\(item.name): Resolves to a protected location")
                continue
            }
            let targetURL = item.url
            let result = await Task.detached(priority: .utility) { () -> String? in
                do {
                    try FileManager().trashItem(at: targetURL, resultingItemURL: nil)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value

            if let errMsg = result {
                failCount += 1
                errors.append("\(item.name): \(errMsg)")
                DiagnosticLogStore.shared.record(category: "SafetyTrashService", message: "Trash failed for \(item.name): \(errMsg)")
            } else {
                successCount += 1
                freed += item.size
                trashedIDs.insert(item.id)
                recordHistory(originalURL: item.url, size: item.size, name: item.name)
                lastFreedBytes += item.size
            }
        }

        lastDeletedCount = successCount
        lastBatchErrors = errors
        return (successCount, failCount, freed, trashedIDs)
    }

    /// Safely stages an arbitrary URL (such as an app bundle or residue directory) to Trash without AppleScript injection.
    public func recycleURLSafely(_ url: URL, knownSize: Int64? = nil) async throws {
        let resolved = url.resolvingSymlinksInPath().path
        if Self.isProtectedPath(resolved) {
            Self.logger.notice("Blocked recycleURLSafely targeting protected path")
            DiagnosticLogStore.shared.record(category: "SafetyTrashService", level: "warning", message: "Blocked recycle attempt on protected symlink target.")
            throw TrashError.symlinkTargetProtected(url.path)
        }

        let measuredSize: Int64
        if let knownSize {
            measuredSize = knownSize
        } else {
            measuredSize = await FileSystemSizer.sizeAsync(at: url)
        }

        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                NSWorkspace.shared.recycle([url]) { recycled, recycleError in
                    if let recycleError {
                        continuation.resume(throwing: TrashError.recycleFailed(url.path, recycleError.localizedDescription))
                    } else if recycled.isEmpty {
                        continuation.resume(throwing: TrashError.recycleFailed(url.path, "Finder did not recycle the item."))
                    } else {
                        continuation.resume()
                    }
                }
            }
        }
        recordHistory(originalURL: url, size: measuredSize, name: url.lastPathComponent)
        lastFreedBytes += measuredSize
    }

    private func recordHistory(originalURL: URL, size: Int64, name: String) {
        let record = TrashedRecord(
            originalURL: originalURL,
            trashedAt: .now,
            size: size,
            name: name
        )
        history.insert(record, at: 0)
        if history.count > Self.maxHistoryEntries {
            history.removeLast(history.count - Self.maxHistoryEntries)
        }
    }

    public func openTrash() {
        if let trashURL = FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first {
            NSWorkspace.shared.open(trashURL)
        }
    }
}
