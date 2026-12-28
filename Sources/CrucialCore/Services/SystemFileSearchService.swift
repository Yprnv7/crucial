import Foundation
import Observation

@Observable
@MainActor
public final class SystemFileSearchService {
    public static let shared = SystemFileSearchService()

    public var isSearching: Bool = false
    public var searchResults: [FileItem] = []
    public var lastQuery: String = ""
    public var spotlightStatusWarning: String?

    private var searchGeneration: Int = 0

    private init() {}

    public func removeTrashedURL(_ url: URL) {
        searchResults.removeAll { $0.url == url }
    }

    /// Escapes a user string into a safe Spotlight `kMDItemFSName` query (immune to leading `-` flags).
    public nonisolated static func mdfindPredicate(for query: String) -> String {
        let escaped = query
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "*", with: "")
            .replacingOccurrences(of: "?", with: "")
        return "kMDItemFSName == '*\(escaped)*'cd"
    }

    public func search(query: String, maxResults: Int = 300) async -> [FileItem] {
        let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanQuery.isEmpty else {
            searchGeneration += 1
            searchResults = []
            lastQuery = ""
            isSearching = false
            return []
        }

        searchGeneration += 1
        let myGen = searchGeneration
        isSearching = true
        lastQuery = cleanQuery

        let results = await executeQuery(cleanQuery, maxResults: maxResults)
        guard myGen == searchGeneration else { return searchResults }

        searchResults = results
        isSearching = false
        return results
    }

    public func findFiles(matchingKeywords keywords: [String], maxResults: Int = 100) async -> [FileItem] {
        var allFound: [FileItem] = []
        var seenPaths: Set<String> = []

        for kw in keywords {
            let clean = kw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { continue }
            let items = await executeQuery(clean, maxResults: maxResults)
            for item in items where seenPaths.insert(item.path).inserted {
                allFound.append(item)
            }
        }

        let primaryQuery = keywords.first?.lowercased() ?? ""
        let homeDir = URL.homeDirectory.path
        return Array(allFound.sorted { a, b in
            let scoreA = Self.computeRelevanceScore(item: a, query: primaryQuery, homeDir: homeDir)
            let scoreB = Self.computeRelevanceScore(item: b, query: primaryQuery, homeDir: homeDir)
            if scoreA != scoreB { return scoreA > scoreB }
            return a.size > b.size
        }.prefix(maxResults))
    }

    private func executeQuery(_ cleanQuery: String, maxResults: Int) async -> [FileItem] {
        let home = URL.homeDirectory
        let predicate = Self.mdfindPredicate(for: cleanQuery)
        let mdfindRes = await SubprocessRunner.runWithStatus(executable: "/usr/bin/mdfind", arguments: [predicate], timeout: 15.0)
        if mdfindRes.exitCode != 0 {
            spotlightStatusWarning = "Spotlight query returned an error; showing direct Home folder matches."
        } else {
            spotlightStatusWarning = nil
        }

        return await Task.detached(priority: .userInitiated) { () -> [FileItem] in
            Self.processMatches(cleanQuery: cleanQuery, mdfindOutput: mdfindRes.stdout, home: home, maxResults: maxResults)
        }.value
    }

    private nonisolated static func processMatches(
        cleanQuery: String,
        mdfindOutput: String,
        home: URL,
        maxResults: Int
    ) -> [FileItem] {
        var matchedPaths: [String] = []
        var seenPaths: Set<String> = []
        let homeDir = home.path

        let targetDirs = [
            home.appending(path: "Desktop"),
            home.appending(path: "Documents"),
            home.appending(path: "Downloads"),
            home.appending(path: "Movies"),
            home.appending(path: "Music"),
            home.appending(path: "Pictures")
        ]

        for dir in targetDirs {
            guard matchedPaths.count < maxResults else { break }
            guard let contents = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for fileURL in contents {
                if matchedPaths.count >= maxResults { break }
                if fileURL.lastPathComponent.localizedStandardContains(cleanQuery),
                   seenPaths.insert(fileURL.path).inserted {
                    matchedPaths.append(fileURL.path)
                }
            }
        }

        for line in mdfindOutput.components(separatedBy: .newlines) {
            if matchedPaths.count >= maxResults { break }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seenPaths.insert(trimmed).inserted else { continue }
            matchedPaths.append(trimmed)
        }

        var items: [FileItem] = []
        let fm = FileManager.default
        for path in matchedPaths {
            if Task.isCancelled { break }
            let url = URL(fileURLWithPath: path)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir) else { continue }

            let size = isDir.boolValue ? fastBoundedDirectorySize(at: url, maxDepth: 2, entryLimit: 150) : FileSystemSizer.size(at: url)
            let modDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            let category = categorizeFile(url: url)
            let assessment = VitalityEngine.shared.assess(url: url, size: size, isDirectory: isDir.boolValue)

            items.append(FileItem(
                url: url,
                name: url.lastPathComponent,
                size: size,
                isDirectory: isDir.boolValue,
                modificationDate: modDate,
                category: category,
                assessment: assessment,
                isSelected: false
            ))
        }

        let lowerQ = cleanQuery.lowercased()
        return items.sorted { a, b in
            let scoreA = computeRelevanceScore(item: a, query: lowerQ, homeDir: homeDir)
            let scoreB = computeRelevanceScore(item: b, query: lowerQ, homeDir: homeDir)
            if scoreA != scoreB { return scoreA > scoreB }
            return a.size > b.size
        }
    }

    private nonisolated static func computeRelevanceScore(item: FileItem, query: String, homeDir: String) -> Int {
        var score = 0
        let path = item.path.lowercased()
        let name = item.name.lowercased()
        let lowerHome = homeDir.lowercased()

        if path.hasPrefix(lowerHome + "/desktop") || path.hasPrefix(lowerHome + "/documents") || path.hasPrefix(lowerHome + "/downloads") {
            score += 10_000
        } else if path.hasPrefix(lowerHome) {
            score += 5_000
        }

        if path.hasPrefix("/system") || path.hasPrefix("/library") || path.hasPrefix("/private") || path.hasPrefix("/usr") {
            score -= 8_000
        }

        let tokenMatches = ["_\(query).", "-\(query).", " \(query).", "_\(query)_", "-\(query)-", " \(query) "]
        if tokenMatches.contains(where: { name.contains($0) }) {
            score += 4_000
        }
        if name.starts(with: query) {
            score += 2_000
        }

        switch item.fileTypeCategory {
        case .documents: score += 1_500
        case .images, .media: score += 1_000
        case .archives: score += 800
        case .developer: score += 500
        case .system, .other, .all: break
        }

        if item.daysSinceLastAccess < 30 {
            score += 500
        }
        return score
    }

    private nonisolated static func categorizeFile(url: URL) -> JunkCategory {
        let path = url.path.lowercased()
        let ext = url.pathExtension.lowercased()

        if path.contains("deriveddata") || path.contains("node_modules") || path.contains(".build") || ext == "o" {
            return .devArtifacts
        }
        if path.contains("/caches/") || path.contains("/logs/") || ["cache", "tmp", "log", "diag"].contains(ext) {
            return .systemCache
        }
        if path.contains("/downloads/") || ["zip", "dmg", "pkg", "iso", "tar", "gz"].contains(ext) {
            return .largeUnused
        }
        if path.contains("/application support/") {
            return .appResidue
        }
        return .custom
    }

    private nonisolated static func fastBoundedDirectorySize(at url: URL, maxDepth: Int, entryLimit: Int) -> Int64 {
        var remaining = entryLimit
        func walk(_ dir: URL, depth: Int) -> Int64 {
            guard depth <= maxDepth, remaining > 0 else { return 0 }
            guard let contents = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileSizeKey, .isSymbolicLinkKey, .isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                return 0
            }
            var sum: Int64 = 0
            for child in contents {
                guard remaining > 0 else { break }
                remaining -= 1
                let vals = try? child.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey, .isSymbolicLinkKey, .isDirectoryKey])
                if vals?.isSymbolicLink == true { continue }
                if vals?.isDirectory == true {
                    sum += walk(child, depth: depth + 1)
                } else {
                    sum += Int64(vals?.totalFileAllocatedSize ?? vals?.fileSize ?? 0)
                }
            }
            return sum
        }
        return walk(url, depth: 0)
    }
}
