import Foundation
import Observation
import os

@Observable
@MainActor
public final class StartupManagerService {
    public static let shared = StartupManagerService()

    private static let logger = Logger(subsystem: "com.crucial.cleaner", category: "StartupManagerService")

    public var items: [StartupItemInfo] = []
    public var isScanning: Bool = false
    public var lastErrorMessage: String?

    private init() {}

    public func scanStartupItems() async {
        isScanning = true
        lastErrorMessage = nil

        let discovered = await Task.detached(priority: .utility) { () -> [StartupItemInfo] in
            Self.loadLaunchAgents()
        }.value

        items = discovered
        isScanning = false
    }

    private nonisolated static func loadLaunchAgents() -> [StartupItemInfo] {
        let searchDirs: [(url: URL, isSystem: Bool)] = [
            (URL.homeDirectory.appending(path: "Library/LaunchAgents"), false),
            (URL(fileURLWithPath: "/Library/LaunchAgents"), true)
        ]

        var discovered: [StartupItemInfo] = []
        for target in searchDirs {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: target.url,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for url in files {
                let isPlist = url.pathExtension == "plist" || url.lastPathComponent.contains(".plist")
                guard isPlist else { continue }
                if let info = parseLaunchAgent(url: url, isSystem: target.isSystem) {
                    discovered.append(info)
                }
            }
        }
        return discovered.sorted { a, b in
            if a.isOrphaned != b.isOrphaned {
                return a.isOrphaned
            }
            if a.isSystemLevel != b.isSystemLevel {
                return !a.isSystemLevel
            }
            return a.label.localizedCaseInsensitiveCompare(b.label) == .orderedAscending
        }
    }

    private nonisolated static func parseLaunchAgent(url: URL, isSystem: Bool) -> StartupItemInfo? {
        guard let data = try? Data(contentsOf: url),
              let dict = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
        else {
            let label = url.deletingPathExtension().lastPathComponent
            let isEnabled = !url.path.hasSuffix(".disabled")
            return StartupItemInfo(
                label: label,
                plistURL: url,
                executablePath: nil,
                isOrphaned: false,
                isEnabled: isEnabled,
                isSystemLevel: isSystem
            )
        }

        let label = dict["Label"] as? String ?? url.deletingPathExtension().lastPathComponent
        let args = dict["ProgramArguments"] as? [String]
        let program = dict["Program"] as? String ?? args?.first

        var isOrphaned = false
        if let rawExec = program, !rawExec.isEmpty {
            let expanded = NSString(string: rawExec).expandingTildeInPath
            // Ignore bare command names resolved via PATH (e.g., "python3") so they are not falsely marked orphaned.
            if expanded.hasPrefix("/") {
                isOrphaned = !FileManager.default.fileExists(atPath: expanded)
            }
        }

        let isEnabled = !url.path.hasSuffix(".disabled") && ((dict["Disabled"] as? Bool) != true)
        return StartupItemInfo(
            label: label,
            plistURL: url,
            executablePath: program,
            isOrphaned: isOrphaned,
            isEnabled: isEnabled,
            isSystemLevel: isSystem
        )
    }

    /// Computes the enabled or disabled plist URL safely by modifying only a trailing `.disabled` suffix.
    public nonisolated static func toggledPlistURL(for currentURL: URL, isEnabled: Bool) -> URL {
        let currentPath = currentURL.path
        if isEnabled {
            return currentPath.hasSuffix(".disabled")
                ? currentURL
                : URL(fileURLWithPath: currentPath + ".disabled")
        }
        let suffix = ".disabled"
        let stripped = currentPath.hasSuffix(suffix)
            ? String(currentPath.dropLast(suffix.count))
            : currentPath
        return URL(fileURLWithPath: stripped)
    }

    public func toggleItem(_ item: StartupItemInfo) {
        let currentPath = item.plistURL.path
        let newURL = Self.toggledPlistURL(for: item.plistURL, isEnabled: item.isEnabled)
        let domainTarget = item.isSystemLevel ? "system" : "gui/\(getuid())"

        Task {
            if item.isEnabled && !item.isSystemLevel {
                // Unload active user agent before renaming (ignore non-zero if already unloaded)
                _ = await SubprocessRunner.runWithStatus(
                    executable: "/bin/launchctl",
                    arguments: ["bootout", domainTarget, currentPath]
                )
            }

            do {
                try FileManager.default.moveItem(at: item.plistURL, to: newURL)
                if !item.isEnabled && !item.isSystemLevel {
                    let boot = await SubprocessRunner.runWithStatus(
                        executable: "/bin/launchctl",
                        arguments: ["bootstrap", domainTarget, newURL.path]
                    )
                    if boot.exitCode != 0 {
                        let detail = boot.stderr.isEmpty ? "exit \(boot.exitCode)" : boot.stderr
                        lastErrorMessage = "Enabled '\(item.label)' on disk, but launchctl bootstrap reported: \(detail)"
                        Self.logger.error("launchctl bootstrap failed for \(item.label, privacy: .public): \(detail, privacy: .public)")
                        DiagnosticLogStore.shared.record(category: "StartupManagerService", message: lastErrorMessage ?? "launchctl bootstrap failed")
                    } else {
                        lastErrorMessage = nil
                    }
                } else {
                    lastErrorMessage = nil
                }
                await scanStartupItems()
            } catch {
                lastErrorMessage = "Permission denied modifying '\(item.label)': \(error.localizedDescription)"
                Self.logger.error("Failed toggling \(item.label, privacy: .public): \(error.localizedDescription, privacy: .public)")
                DiagnosticLogStore.shared.record(category: "StartupManagerService", message: lastErrorMessage ?? "Toggle failed")
            }
        }
    }

    public func trashItem(_ item: StartupItemInfo) {
        let domainTarget = item.isSystemLevel ? "system" : "gui/\(getuid())"
        Task {
            if !item.isSystemLevel && item.isEnabled {
                _ = await SubprocessRunner.runWithStatus(
                    executable: "/bin/launchctl",
                    arguments: ["bootout", domainTarget, item.plistURL.path]
                )
            }
            do {
                try await SafetyTrashService.shared.recycleURLSafely(item.plistURL)
                items.removeAll { $0.id == item.id }
                lastErrorMessage = nil
            } catch {
                lastErrorMessage = "Could not move '\(item.label)' to Trash: \(error.localizedDescription)"
                Self.logger.error("Failed trashing \(item.label, privacy: .public): \(error.localizedDescription, privacy: .public)")
                DiagnosticLogStore.shared.record(category: "StartupManagerService", message: lastErrorMessage ?? "Trash failed")
            }
        }
    }
}
