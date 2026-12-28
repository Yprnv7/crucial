import Foundation
import Observation
import os

@Observable
@MainActor
public final class SystemMaintenanceService {
    public static let shared = SystemMaintenanceService()

    private static let logger = Logger(subsystem: "com.crucial.cleaner", category: "SystemMaintenanceService")

    public var tasks: [MaintenanceTaskItem] = [
        MaintenanceTaskItem(
            name: "Thin APFS Local Snapshots",
            subtitle: "Reclaims purgeable space held by stale Time Machine local snapshots.",
            iconName: "clock.arrow.circlepath"
        ),
        MaintenanceTaskItem(
            name: "Flush macOS DNS Cache",
            subtitle: "Clears local DNS resolution caches to resolve stale host lookups.",
            iconName: "network"
        ),
        MaintenanceTaskItem(
            name: "Reclaim Inactive Disk Cache",
            subtitle: "Runs macOS purge to release inactive filesystem buffer memory.",
            iconName: "memorychip"
        ),
        MaintenanceTaskItem(
            name: "Verify Spotlight Index Status",
            subtitle: "Audits metadata indexing health on the root APFS volume.",
            iconName: "magnifyingglass.circle"
        )
    ]

    public var isRunningAll: Bool = false

    private init() {}

    public func runAllTasks() async {
        guard !isRunningAll else { return }
        isRunningAll = true
        for idx in tasks.indices {
            await executeTask(at: idx)
        }
        isRunningAll = false
        FileScannerService.shared.refreshDiskSpace()
    }

    public nonisolated static func evaluateTaskResult(
        taskIndex: Int,
        result: SubprocessRunner.CommandResult
    ) -> (message: String, didFail: Bool) {
        switch taskIndex {
        case 0:
            if result.exitCode == 0 {
                let msg = result.stdout.localizedStandardContains("Thinned")
                    ? "APFS local snapshots thinned."
                    : "No eligible Time Machine local snapshots to thin."
                return (msg, false)
            }
            let detail = result.stderr.isEmpty ? result.stdout : result.stderr
            let msg = detail.isEmpty ? "tmutil failed (exit \(result.exitCode))." : "Snapshot thinning failed: \(detail)"
            return (msg, true)

        case 1:
            if result.exitCode == 0 {
                return ("User DNS cache flushed. System mDNSResponder reload requires admin ('sudo killall -HUP mDNSResponder').", false)
            }
            let detail = result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr
            return ("DNS cache flush failed: \(detail)", true)

        case 2:
            if result.exitCode == 0 {
                return ("Inactive buffer pages cleared.", false)
            }
            let detail = result.stderr.isEmpty ? result.stdout : result.stderr
            if detail.localizedStandardContains("Operation not permitted") {
                return ("Requires administrator privileges. Run 'sudo purge' in Terminal.", true)
            }
            return ("purge failed (exit \(result.exitCode)): \(detail)", true)

        case 3:
            if result.exitCode == 0 {
                if result.stdout.localizedStandardContains("Indexing enabled") {
                    return ("Spotlight indexing verified active.", false)
                }
                if result.stdout.localizedStandardContains("Indexing disabled") {
                    return ("Spotlight indexing is disabled on /.", false)
                }
                return (result.stdout.isEmpty ? "Spotlight status checked." : result.stdout, false)
            }
            let detail = result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr
            return ("Spotlight check failed: \(detail)", true)

        default:
            return ("Unknown maintenance task.", true)
        }
    }

    public func executeTask(at index: Int) async {
        guard tasks.indices.contains(index) else { return }
        tasks[index].isExecuting = true
        tasks[index].didFail = false
        tasks[index].resultMessage = nil

        let result: SubprocessRunner.CommandResult
        switch index {
        case 0:
            result = await SubprocessRunner.runWithStatus(
                executable: "/usr/bin/tmutil",
                arguments: ["thinlocalsnapshots", "/", "10000000000", "4"]
            )
        case 1:
            result = await SubprocessRunner.runWithStatus(
                executable: "/usr/bin/dscacheutil",
                arguments: ["-flushcache"]
            )
        case 2:
            result = await SubprocessRunner.runWithStatus(
                executable: "/usr/sbin/purge",
                arguments: []
            )
        case 3:
            result = await SubprocessRunner.runWithStatus(
                executable: "/usr/bin/mdutil",
                arguments: ["-s", "/"]
            )
        default:
            tasks[index].isExecuting = false
            return
        }

        let outcome = Self.evaluateTaskResult(taskIndex: index, result: result)
        tasks[index].resultMessage = outcome.message
        tasks[index].didFail = outcome.didFail
        tasks[index].isCompleted = !outcome.didFail
        if outcome.didFail {
            Self.logger.error("Maintenance task \(index) failed: \(outcome.message, privacy: .public)")
            DiagnosticLogStore.shared.record(category: "SystemMaintenanceService", message: outcome.message)
        } else {
            Self.logger.info("Maintenance task \(index) completed")
        }

        tasks[index].isExecuting = false
    }
}
