import Foundation
import Observation

@Observable
@MainActor
public final class SystemMaintenanceService {
    public static let shared = SystemMaintenanceService()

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
        isRunningAll = true
        for idx in tasks.indices {
            await executeTask(at: idx)
        }
        isRunningAll = false
        FileScannerService.shared.refreshDiskSpace()
    }

    public func executeTask(at index: Int) async {
        guard tasks.indices.contains(index) else { return }
        tasks[index].isExecuting = true
        tasks[index].didFail = false
        tasks[index].resultMessage = nil

        switch index {
        case 0:
            let result = await SubprocessRunner.runWithStatus(
                executable: "/usr/bin/tmutil",
                arguments: ["thinlocalsnapshots", "/", "10000000000", "4"]
            )
            if result.exitCode == 0 {
                tasks[index].resultMessage = result.stdout.localizedStandardContains("Thinned")
                    ? "APFS local snapshots thinned."
                    : "No eligible Time Machine local snapshots to thin."
                tasks[index].isCompleted = true
            } else {
                let detail = result.stderr.isEmpty ? result.stdout : result.stderr
                tasks[index].resultMessage = detail.isEmpty
                    ? "tmutil failed (exit \(result.exitCode))."
                    : "Snapshot thinning failed: \(detail)"
                tasks[index].didFail = true
                tasks[index].isCompleted = false
            }

        case 1:
            let result = await SubprocessRunner.runWithStatus(
                executable: "/usr/bin/dscacheutil",
                arguments: ["-flushcache"]
            )
            if result.exitCode == 0 {
                tasks[index].resultMessage = "User DNS cache flushed. System mDNSResponder reload requires admin ('sudo killall -HUP mDNSResponder')."
                tasks[index].isCompleted = true
            } else {
                let detail = result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr
                tasks[index].resultMessage = "DNS cache flush failed: \(detail)"
                tasks[index].didFail = true
                tasks[index].isCompleted = false
            }

        case 2:
            let result = await SubprocessRunner.runWithStatus(
                executable: "/usr/sbin/purge",
                arguments: []
            )
            if result.exitCode == 0 {
                tasks[index].resultMessage = "Inactive buffer pages cleared."
                tasks[index].isCompleted = true
            } else {
                let detail = result.stderr.isEmpty ? result.stdout : result.stderr
                if detail.localizedStandardContains("Operation not permitted") {
                    tasks[index].resultMessage = "Requires administrator privileges. Run 'sudo purge' in Terminal."
                } else {
                    tasks[index].resultMessage = "purge failed (exit \(result.exitCode)): \(detail)"
                }
                tasks[index].didFail = true
                tasks[index].isCompleted = false
            }

        case 3:
            let result = await SubprocessRunner.runWithStatus(
                executable: "/usr/bin/mdutil",
                arguments: ["-s", "/"]
            )
            if result.exitCode == 0 {
                if result.stdout.localizedStandardContains("Indexing enabled") {
                    tasks[index].resultMessage = "Spotlight indexing verified active."
                } else if result.stdout.localizedStandardContains("Indexing disabled") {
                    tasks[index].resultMessage = "Spotlight indexing is disabled on /."
                } else {
                    tasks[index].resultMessage = result.stdout.isEmpty ? "Spotlight status checked." : result.stdout
                }
                tasks[index].isCompleted = true
            } else {
                let detail = result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr
                tasks[index].resultMessage = "Spotlight check failed: \(detail)"
                tasks[index].didFail = true
                tasks[index].isCompleted = false
            }

        default:
            break
        }

        tasks[index].isExecuting = false
    }
}
