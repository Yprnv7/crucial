import Foundation
import Observation
import os

/// Local-only rolling buffer of runtime errors and diagnostic events.
/// Never transmits data off the device; users can copy a summary from Settings.
@Observable
@MainActor
public final class DiagnosticLogStore {
    public static let shared = DiagnosticLogStore()

    private static let maxEntries = 100
    private static let logger = Logger(subsystem: "com.crucial.cleaner", category: "Diagnostics")
    private static let isoFormatter = ISO8601DateFormatter()

    public struct Entry: Identifiable, Sendable, Equatable {
        public let id: UUID
        public let timestamp: Date
        public let category: String
        public let level: String
        public let message: String

        public init(
            id: UUID = UUID(),
            timestamp: Date = .now,
            category: String,
            level: String = "error",
            message: String
        ) {
            self.id = id
            self.timestamp = timestamp
            self.category = category
            self.level = level
            self.message = message
        }
    }

    public private(set) var entries: [Entry] = []

    private init() {}

    public func record(category: String, level: String = "error", message: String) {
        let trimmed = String(message.prefix(400))
        let entry = Entry(category: category, level: level, message: trimmed)
        entries.insert(entry, at: 0)
        if entries.count > Self.maxEntries {
            entries.removeLast(entries.count - Self.maxEntries)
        }
        if level == "error" {
            Self.logger.error("[\(category, privacy: .public)] \(trimmed, privacy: .public)")
        } else {
            Self.logger.notice("[\(category, privacy: .public)] \(trimmed, privacy: .public)")
        }
    }

    public nonisolated static func recordAsync(category: String, level: String = "error", message: String) {
        Task { @MainActor in
            DiagnosticLogStore.shared.record(category: category, level: level, message: message)
        }
    }

    public func clear() {
        entries.removeAll()
    }

    public func exportText() -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif

        var lines: [String] = [
            "Crucial Local Diagnostic Report",
            "App Version: \(version) (\(arch))",
            "macOS: \(osVersion)",
            "Network Telemetry: Disabled (100% offline)",
            "Recorded Events: \(entries.count)"
        ]

        if entries.isEmpty {
            lines.append("No errors or warnings recorded in this session.")
        } else {
            lines.append("")
            for entry in entries.prefix(50) {
                lines.append("[\(Self.isoFormatter.string(from: entry.timestamp))] [\(entry.level.uppercased())] [\(entry.category)] \(entry.message)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
