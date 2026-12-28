import CryptoKit
import Foundation
import Observation
import os

@Observable
@MainActor
public final class DuplicateFinderService {
    public static let shared = DuplicateFinderService()

    private static let logger = Logger(subsystem: "com.crucial.cleaner", category: "DuplicateFinderService")
    private static let signposter = OSSignposter(logger: logger)

    public var duplicateGroups: [DuplicateGroup] = []
    public var isScanning: Bool = false
    public var progressMessage: String = ""
    public var totalWastedBytes: Int64 = 0
    public var lastErrorMessage: String?

    private var activeTask: Task<([DuplicateGroup], Int64), Never>?

    private init() {}

    public func cancelScan() {
        activeTask?.cancel()
        activeTask = nil
        isScanning = false
        progressMessage = "Scan cancelled."
    }

    public func scanHomeMediaAndItems(extraItems: [FileItem]) async {
        let home = URL.homeDirectory
        let mediaDirs = [
            home.appending(path: "Desktop"),
            home.appending(path: "Documents"),
            home.appending(path: "Downloads"),
            home.appending(path: "Pictures"),
            home.appending(path: "Movies"),
            home.appending(path: "Music")
        ]

        activeTask?.cancel()
        isScanning = true
        lastErrorMessage = nil
        duplicateGroups = []
        totalWastedBytes = 0
        progressMessage = "Collecting candidate files from Home folders and scan results..."

        let gathered = await Task.detached(priority: .utility) { () -> [FileItem] in
            Self.collectCandidateFiles(mediaDirs: mediaDirs, extraItems: extraItems)
        }.value

        guard !Task.isCancelled else {
            isScanning = false
            return
        }
        await scanForDuplicates(in: gathered)
    }

    private nonisolated static func collectCandidateFiles(mediaDirs: [URL], extraItems: [FileItem]) -> [FileItem] {
        var seen = Set<String>()
        var combined: [FileItem] = []
        for item in extraItems where !item.isDirectory && item.size > 100_000 {
            if seen.insert(item.path).inserted {
                combined.append(item)
            }
        }
        let keys: Set<URLResourceKey> = [
            .isSymbolicLinkKey, .isDirectoryKey, .fileSizeKey,
            .totalFileAllocatedSizeKey, .creationDateKey, .contentModificationDateKey
        ]
        for dir in mediaDirs {
            if Task.isCancelled { break }
            guard let enumerator = FileManager().enumerator(
                at: dir,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            for case let url as URL in enumerator {
                if Task.isCancelled { break }
                guard let vals = try? url.resourceValues(forKeys: keys) else { continue }
                if vals.isSymbolicLink == true {
                    enumerator.skipDescendants()
                    continue
                }
                if vals.isDirectory == true { continue }
                let size = Int64(vals.fileSize ?? vals.totalFileAllocatedSize ?? 0)
                guard size > 100_000, seen.insert(url.path).inserted else { continue }
                let assessment = VitalityEngine.shared.assess(url: url, size: size, isDirectory: false)
                combined.append(FileItem(
                    url: url,
                    size: size,
                    isDirectory: false,
                    creationDate: vals.creationDate,
                    modificationDate: vals.contentModificationDate,
                    category: .duplicates,
                    assessment: assessment
                ))
            }
        }
        return combined
    }

    public func scanForDuplicates(in items: [FileItem]) async {
        activeTask?.cancel()
        isScanning = true
        lastErrorMessage = nil
        duplicateGroups = []
        totalWastedBytes = 0
        progressMessage = "Grouping \(items.count) candidate files by exact byte size..."
        let interval = Self.signposter.beginInterval("DuplicateScan")

        let task = Task.detached(priority: .utility) { () -> ([DuplicateGroup], Int64) in
            Self.detectDuplicates(in: items)
        }
        activeTask = task
        let result = await task.value

        Self.signposter.endInterval("DuplicateScan", interval)
        activeTask = nil
        guard !Task.isCancelled else {
            isScanning = false
            return
        }
        duplicateGroups = result.0
        totalWastedBytes = result.1
        Self.logger.info("Duplicate scan finished: \(result.0.count) groups, \(result.1) bytes wasted")
        isScanning = false
        progressMessage = result.0.isEmpty ? "No duplicate files (> 100 KB) detected." : ""
    }

    /// Runs the 3-stage pipeline:
    /// 1) Exact byte size grouping -> 2) 4 KB header+tail fingerprint -> 3) Full SHA-256 verification.
    public nonisolated static func detectDuplicates(in items: [FileItem]) -> ([DuplicateGroup], Int64) {
        let candidates = items.filter { !$0.isDirectory && $0.size > 100_000 }
        let sizeGroups = Dictionary(grouping: candidates, by: \.size).filter { $0.value.count > 1 }

        var groups: [DuplicateGroup] = []
        var totalWasted: Int64 = 0

        for (_, matchingSizeItems) in sizeGroups {
            if Task.isCancelled { break }

            // Stage 2: 4 KB header + tail fast pre-filter
            var preHashDict: [String: [FileItem]] = [:]
            for item in matchingSizeItems {
                if Task.isCancelled { break }
                if let preHash = computeHeaderTailHash(for: item.url, size: item.size) {
                    preHashDict[preHash, default: []].append(item)
                }
            }

            // Stage 3: Full SHA-256 cryptographic confirmation only on pre-filter matches
            for (_, preMatched) in preHashDict where preMatched.count > 1 {
                if Task.isCancelled { break }
                var fullHashDict: [String: [FileItem]] = [:]
                for item in preMatched {
                    if Task.isCancelled { break }
                    if let fullHash = computeFullSHA256(for: item.url) {
                        fullHashDict[fullHash, default: []].append(item)
                    }
                }

                for (hash, verifiedFiles) in fullHashDict where verifiedFiles.count > 1 {
                    let sorted = verifiedFiles.sorted { a, b in
                        let dateA = a.creationDate ?? a.modificationDate ?? .distantFuture
                        let dateB = b.creationDate ?? b.modificationDate ?? .distantFuture
                        if dateA != dateB { return dateA < dateB }
                        return a.path < b.path
                    }
                    guard let original = sorted.first else { continue }
                    let duplicates = Array(sorted.dropFirst())
                    let group = DuplicateGroup(
                        hash: hash,
                        size: original.size,
                        original: original,
                        duplicates: duplicates
                    )
                    groups.append(group)
                    totalWasted += group.totalWastedBytes
                }
            }
        }

        return (groups.sorted { $0.totalWastedBytes > $1.totalWastedBytes }, totalWasted)
    }

    private nonisolated static func computeHeaderTailHash(for url: URL, size: Int64) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        let chunkLen = 4096
        var hasher = SHA256()
        do {
            guard let head = try handle.read(upToCount: chunkLen), !head.isEmpty else {
                return nil
            }
            hasher.update(data: head)

            if size > Int64(chunkLen) {
                let tailOffset = UInt64(max(0, size - Int64(chunkLen)))
                try handle.seek(toOffset: tailOffset)
                guard let tail = try handle.read(upToCount: chunkLen), !tail.isEmpty else {
                    return nil
                }
                hasher.update(data: tail)
            }
        } catch {
            return nil
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func computeFullSHA256(for url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        var hasher = SHA256()
        var totalRead: Int64 = 0
        var failed = false
        while autoreleasepool(invoking: {
            if Task.isCancelled {
                failed = true
                return false
            }
            do {
                guard let data = try handle.read(upToCount: 64 * 1024), !data.isEmpty else {
                    return false
                }
                hasher.update(data: data)
                totalRead += Int64(data.count)
                return true
            } catch {
                failed = true
                return false
            }
        }) {}

        guard !failed, totalRead > 0 else { return nil }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func removeTrashedURL(_ url: URL) {
        for i in duplicateGroups.indices {
            duplicateGroups[i].duplicates.removeAll { $0.url == url }
        }
        duplicateGroups.removeAll { $0.duplicates.isEmpty }
        recalculateWastedBytes()
    }

    public func trashDuplicate(item: FileItem) {
        do {
            try SafetyTrashService.shared.trash(item: item)
            for i in duplicateGroups.indices {
                duplicateGroups[i].duplicates.removeAll { $0.id == item.id }
            }
            duplicateGroups.removeAll { $0.duplicates.isEmpty }
            recalculateWastedBytes()
            lastErrorMessage = nil
        } catch {
            lastErrorMessage = error.localizedDescription
            Self.logger.error("Failed trashing duplicate: \(error.localizedDescription, privacy: .public)")
            DiagnosticLogStore.shared.record(category: "DuplicateFinderService", message: error.localizedDescription)
        }
    }

    public func trashAllDuplicates() async {
        let extras = duplicateGroups.flatMap(\.duplicates)
        let outcome = await SafetyTrashService.shared.trashBatchAsync(items: extras)
        let trashedIDs = outcome.trashedIDs

        for i in duplicateGroups.indices {
            duplicateGroups[i].duplicates.removeAll { trashedIDs.contains($0.id) }
        }
        duplicateGroups.removeAll { $0.duplicates.isEmpty }
        recalculateWastedBytes()
        let failures = SafetyTrashService.shared.lastBatchErrors
        lastErrorMessage = failures.isEmpty ? nil : failures.joined(separator: "\n")
        if !failures.isEmpty {
            Self.logger.error("Bulk duplicate trash had \(failures.count) failures")
            DiagnosticLogStore.shared.record(category: "DuplicateFinderService", message: "Bulk duplicate trash had \(failures.count) failures.")
        }
    }

    private func recalculateWastedBytes() {
        totalWastedBytes = duplicateGroups.reduce(0) { $0 + $1.totalWastedBytes }
    }
}
