import CrucialCore
import Foundation
import XCTest

final class VitalityEngineTests: XCTestCase {
    func testProtectsSystemRoot() {
        let assessment = VitalityEngine.shared.assess(
            url: URL(filePath: "/System/Library/CoreServices/Finder.app"),
            size: 1_024,
            isDirectory: true
        )
        XCTAssertEqual(assessment.level, .vital)
        XCTAssertFalse(assessment.canBeRebuilt)
    }

    func testProtectsGitRepo() {
        let assessment = VitalityEngine.shared.assess(
            url: URL(filePath: "/tmp/sample-project/.git"),
            size: 4_096,
            isDirectory: true
        )
        XCTAssertEqual(assessment.level, .vital)
        XCTAssertGreaterThanOrEqual(assessment.riskScore, 90)
    }

    func testProtectsDesktopSourceFile() {
        let desktopSwift = URL.homeDirectory
            .appending(path: "Desktop")
            .appending(path: "Prototype.swift")
        let assessment = VitalityEngine.shared.assess(url: desktopSwift, size: 512, isDirectory: false)
        XCTAssertEqual(assessment.level, .vital)
    }

    func testClassifiesNodeModulesSafe() {
        let modulesURL = URL(filePath: "/tmp/app/node_modules")
        let assessment = VitalityEngine.shared.assess(url: modulesURL, size: 25_000_000, isDirectory: true)
        XCTAssertEqual(assessment.level, .safeToDelete)
        XCTAssertEqual(assessment.category, .devArtifacts)
        XCTAssertTrue(assessment.canBeRebuilt)
    }
}

final class FileSystemUtilityTests: XCTestCase {
    func testCategorizesExtensions() {
        XCTAssertEqual(FileTypeCategory.categorize(url: URL(filePath: "/tmp/spec.pdf")), .documents)
        XCTAssertEqual(FileTypeCategory.categorize(url: URL(filePath: "/tmp/icon.png")), .images)
        XCTAssertEqual(FileTypeCategory.categorize(url: URL(filePath: "/tmp/demo.mp4")), .media)
        XCTAssertEqual(FileTypeCategory.categorize(url: URL(filePath: "/tmp/build.dmg")), .archives)
        XCTAssertEqual(FileTypeCategory.categorize(url: URL(filePath: "/tmp/App.swift")), .developer)
    }

    func testSizerSkipsSymlinks() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "crucial-sizer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let payload = Data(repeating: 0x41, count: 2048)
        let realFile = root.appending(path: "payload.bin")
        try payload.write(to: realFile)

        let symlinkURL = root.appending(path: "system-link")
        try FileManager.default.createSymbolicLink(
            at: symlinkURL,
            withDestinationURL: URL(filePath: "/System")
        )

        let measured = FileSystemSizer.size(at: root)
        XCTAssertEqual(measured, 2048)
    }
}

final class DuplicateDetectionTests: XCTestCase {
    func testDetectsRealDuplicatesAndRejectsHeaderTailCollisions() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "crucial-dups-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // > 100 KB threshold so production duplicate pipeline processes candidates end-to-end
        let dataA = Data(repeating: 0xAA, count: 120_000)
        var dataC = dataA
        dataC[60_000] = 0x55
        dataC[60_001] = 0x55

        let fileA = root.appending(path: "alpha.bin")
        let fileB = root.appending(path: "beta.bin")
        let fileC = root.appending(path: "gamma.bin")
        try dataA.write(to: fileA)
        try dataA.write(to: fileB)
        try dataC.write(to: fileC)

        let safeAssessment = VitalityAssessment.standardSafe
        let items = [
            FileItem(url: fileA, size: Int64(dataA.count), isDirectory: false, category: .duplicates, assessment: safeAssessment),
            FileItem(url: fileB, size: Int64(dataA.count), isDirectory: false, category: .duplicates, assessment: safeAssessment),
            FileItem(url: fileC, size: Int64(dataC.count), isDirectory: false, category: .duplicates, assessment: safeAssessment)
        ]

        let (groups, wasted) = DuplicateFinderService.detectDuplicates(in: items)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.duplicates.count, 1)
        XCTAssertEqual(wasted, Int64(dataA.count))
    }
}

@MainActor
final class SafetyAndDiagnosticTests: XCTestCase {
    func testBlocksVitalAndSymlinkTrash() throws {
        let vitalItem = FileItem(
            url: URL(filePath: "/tmp/nonexistent-vital"),
            size: 100,
            isDirectory: false,
            category: .custom,
            assessment: .protectedSystem
        )

        XCTAssertThrowsError(try SafetyTrashService.shared.trash(item: vitalItem)) { error in
            if case TrashError.protectedItem = error {
                return
            }
            XCTFail("Expected TrashError.protectedItem, got \(error)")
        }

        let root = FileManager.default.temporaryDirectory
            .appending(path: "crucial-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let symlinkURL = root.appending(path: "sneaky-link")
        try FileManager.default.createSymbolicLink(
            at: symlinkURL,
            withDestinationURL: URL(filePath: "/System")
        )

        let symlinkItem = FileItem(
            url: symlinkURL,
            size: 100,
            isDirectory: false,
            category: .systemCache,
            assessment: .standardSafe
        )

        XCTAssertThrowsError(try SafetyTrashService.shared.trash(item: symlinkItem)) { error in
            if case TrashError.symlinkTargetProtected = error {
                return
            }
            XCTFail("Expected TrashError.symlinkTargetProtected, got \(error)")
        }
    }

    func testDiagnosticCopyClean() async {
        let sample = FileItem(
            url: URL(filePath: "/tmp/sample-project/node_modules"),
            size: 12_000_000,
            isDirectory: true,
            category: .devArtifacts,
            assessment: .standardSafe
        )

        let profile = await FileDiagnosticEngine.shared.profile(item: sample)
        let emDash = "\u{2014}"
        XCTAssertFalse(profile.functionalPurpose.contains(emDash))
        XCTAssertFalse(profile.immediateImpact.contains(emDash))
        XCTAssertFalse(profile.deletionVerdict.contains(emDash))
        XCTAssertTrue(profile.safetyConfidencePercent >= 0 && profile.safetyConfidencePercent <= 100)
    }

    func testProtectedPathUsesSegmentBoundaries() {
        XCTAssertTrue(SafetyTrashService.isProtectedPath("/"))
        XCTAssertTrue(SafetyTrashService.isProtectedPath("/bin"))
        XCTAssertTrue(SafetyTrashService.isProtectedPath("/bin/sh"))
        XCTAssertTrue(SafetyTrashService.isProtectedPath("/System/Library"))
        XCTAssertFalse(SafetyTrashService.isProtectedPath("/binary_export"))
        XCTAssertFalse(SafetyTrashService.isProtectedPath("/Users/demo/Downloads/file.zip"))
    }

    func testSupportFolderProtectionExcludesVendorsAndSystemDirs() {
        XCTAssertTrue(VitalityEngine.isSupportFolderProtectedOrInstalled("CrashReporter", installedNames: []))
        XCTAssertTrue(VitalityEngine.isSupportFolderProtectedOrInstalled("Google", installedNames: []))
        XCTAssertTrue(VitalityEngine.isSupportFolderProtectedOrInstalled("astryx", installedNames: []))
        XCTAssertTrue(VitalityEngine.isSupportFolderProtectedOrInstalled("com.apple.spotlight", installedNames: []))
        XCTAssertTrue(VitalityEngine.isSupportFolderProtectedOrInstalled("MyApp", installedNames: ["myapp"]))
        XCTAssertFalse(VitalityEngine.isSupportFolderProtectedOrInstalled("SomeRemovedOldApp", installedNames: ["myapp"]))
    }

    func testCPUMonitorReturnsBoundedValues() {
        let cpu = CPUMonitorService.readProcessCPU()
        let mem = CPUMonitorService.readProcessMemoryMB()
        XCTAssertGreaterThanOrEqual(cpu, 0.0)
        XCTAssertLessThanOrEqual(cpu, 800.0)
        XCTAssertGreaterThan(mem, 0.0)
    }
}
