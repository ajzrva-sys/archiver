import XCTest
import Foundation
import Darwin
@testable import ArchiverCore

final class OriginalCleanupTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var output: URL!
    private var fakeTrash: URL!
    private var tools: URL { ProcessInfo.processInfo.environment["ARCHIVER_TOOLS"].map { URL(fileURLWithPath: $0) } ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/Tools") }
    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("OriginalCleanupTests-" + UUID().uuidString, isDirectory: true)
        output = root.appendingPathComponent("Output", isDirectory: true)
        fakeTrash = root.appendingPathComponent("FakeTrash", isDirectory: true)
        try fm.createDirectory(at: output, withIntermediateDirectories: true)
        try fm.createDirectory(at: fakeTrash, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws { if let root { try? fm.removeItem(at: root) } }
    private func file(_ name: String, text: String = "original payload") throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }
    private func move(_ source: URL) throws -> URL {
        let target = fakeTrash.appendingPathComponent(UUID().uuidString + "-" + source.lastPathComponent)
        try fm.moveItem(at: source, to: target)
        return target
    }
    private func run(_ request: ArchiveRequest) throws -> [URL] {
        guard fm.isExecutableFile(atPath: tools.appendingPathComponent("7zz").path) else { throw XCTSkip("Bundled archive tools are required") }
        return try ArchiveEngine(toolsDirectory: tools).run(request, threads: 2, cancellation: CancellationToken(), progress: { _ in }, passwordProvider: { nil })
    }
    func testDisabledPlanCannotTrashEvenWhenCalled() throws {
        let source = try file("kept.txt")
        let plan = try OriginalCleanupPlan.capture(for: ArchiveRequest(operation: .compress, sources: [source]))
        var calls = 0
        XCTAssertTrue(plan.moveToTrash(protecting: [], using: { url in calls += 1; return try self.move(url) }).isEmpty)
        XCTAssertEqual(calls, 0); XCTAssertTrue(fm.fileExists(atPath: source.path))
        XCTAssertNoThrow(try OriginalCleanupPlan.capture(for: ArchiveRequest(operation: .compress, sources: [URL(fileURLWithPath: "/")])) )
    }
    func testSuccessfulCompressionTrashesOnlySelectedFileAndDeduplicatedFolder() throws {
        let folder = root.appendingPathComponent("Folder", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let child = folder.appendingPathComponent("inside.txt")
        try Data("folder payload".utf8).write(to: child)
        let separate = try file("separate.txt"), unrelated = try file("unrelated.txt")
        let request = ArchiveRequest(operation: .compress, sources: [child, folder, separate, folder], destination: output, trashOriginals: true)
        let plan = try OriginalCleanupPlan.capture(for: request)
        var compression = request
        compression.sources = [folder, separate]
        let archives = try run(compression)
        XCTAssertTrue(fm.fileExists(atPath: folder.path)); XCTAssertTrue(fm.fileExists(atPath: separate.path))
        var moved: [String] = []
        let warnings = plan.moveToTrash(protecting: archives, using: { url in moved.append(url.lastPathComponent); return try self.move(url) })
        XCTAssertTrue(warnings.isEmpty, warnings.joined(separator: "\n"))
        XCTAssertEqual(Set(moved), ["Folder", "separate.txt"])
        XCTAssertFalse(fm.fileExists(atPath: folder.path)); XCTAssertFalse(fm.fileExists(atPath: separate.path))
        XCTAssertTrue(fm.fileExists(atPath: unrelated.path)); XCTAssertTrue(fm.fileExists(atPath: archives[0].path))
    }
    func testChangedFileAndDescendantAreKeptWhileIndependentSourceCanTrash() throws {
        let changed = try file("changed.txt"), stable = try file("stable.txt")
        let folder = root.appendingPathComponent("Folder", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let child = folder.appendingPathComponent("child.txt"); try Data("old".utf8).write(to: child)
        let request = ArchiveRequest(operation: .compress, sources: [changed, folder, stable], trashOriginals: true)
        let plan = try OriginalCleanupPlan.capture(for: request)
        let writer = try FileHandle(forWritingTo: changed); try writer.write(contentsOf: Data("modified payload".utf8)); try writer.close()
        try Data("new".utf8).write(to: child)
        let warnings = plan.moveToTrash(protecting: [], using: move)
        XCTAssertEqual(warnings.count, 2)
        XCTAssertTrue(warnings.allSatisfy { $0.contains("changed") })
        XCTAssertTrue(fm.fileExists(atPath: changed.path)); XCTAssertTrue(fm.fileExists(atPath: child.path))
        XCTAssertFalse(fm.fileExists(atPath: stable.path))
    }
    func testChangedMetadataAndReplacedSymlinkAreKeptWithoutFollowingLinks() throws {
        let target = try file("external-target.txt"), metadata = try file("metadata.txt")
        let link = root.appendingPathComponent("selected-link")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        let plan = try OriginalCleanupPlan.capture(for: ArchiveRequest(operation: .compress, sources: [metadata, link], trashOriginals: true))
        let attribute = Data("changed".utf8)
        XCTAssertEqual(attribute.withUnsafeBytes { setxattr(metadata.path, "com.example.cleanup-test", $0.baseAddress, attribute.count, 0, XATTR_NOFOLLOW) }, 0)
        try fm.removeItem(at: link); try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "metadata.txt")
        XCTAssertEqual(plan.moveToTrash(protecting: [], using: move).count, 2)
        XCTAssertTrue(fm.fileExists(atPath: metadata.path)); XCTAssertTrue(fm.fileExists(atPath: target.path))
        let newPlan = try OriginalCleanupPlan.capture(for: ArchiveRequest(operation: .compress, sources: [link], trashOriginals: true))
        XCTAssertTrue(newPlan.moveToTrash(protecting: [], using: move).isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: target.path)); XCTAssertTrue(fm.fileExists(atPath: metadata.path))
    }
    func testChangedOriginalWarningIdentifiesTheChildAndKindOfChange() throws {
        let folder = root.appendingPathComponent("Folder", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let child = folder.appendingPathComponent("child.txt")
        try Data("old".utf8).write(to: child)
        let request = ArchiveRequest(operation: .compress, sources: [folder], trashOriginals: true)
        let modified = try OriginalCleanupPlan.capture(for: request)
        try Data("longer replacement".utf8).write(to: child)
        var calls = 0
        let warnings = modified.moveToTrash(protecting: [], using: { url in calls += 1; return try self.move(url) })
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings[0].contains("child.txt: "), warnings[0])
        XCTAssertTrue(warnings[0].contains("size"), warnings[0])
        XCTAssertEqual(calls, 0)

        let added = try OriginalCleanupPlan.capture(for: request)
        let newChild = folder.appendingPathComponent("new.txt")
        try Data("new".utf8).write(to: newChild)
        XCTAssertTrue(added.moveToTrash(protecting: [], using: move)[0].contains("new.txt: item added"))
        let removed = try OriginalCleanupPlan.capture(for: request)
        try fm.removeItem(at: newChild)
        XCTAssertTrue(removed.moveToTrash(protecting: [], using: move)[0].contains("new.txt: item removed"))

        let metadata = try OriginalCleanupPlan.capture(for: request)
        let data = Data("metadata change".utf8)
        XCTAssertEqual(data.withUnsafeBytes { setxattr(child.path, "com.example.cleanup-diagnostic", $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) }, 0)
        let metadataWarning = metadata.moveToTrash(protecting: [], using: move)[0]
        XCTAssertTrue(metadataWarning.contains("child.txt: filesystem change time (content or metadata)"), metadataWarning)
        XCTAssertTrue(fm.fileExists(atPath: child.path))
    }
    func testAppleDoubleChangesAreIncludedInSourceProtection() throws {
        let folder = root.appendingPathComponent("SidecarFolder")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let sidecar = folder.appendingPathComponent("._file.txt")
        try Data("old".utf8).write(to: sidecar)
        let plan = try OriginalCleanupPlan.capture(for: ArchiveRequest(operation: .compress, sources: [folder], trashOriginals: true))
        try Data("changed sidecar".utf8).write(to: sidecar)
        var called = false
        let warnings = plan.moveToTrash(protecting: [], using: { url in called = true; return try self.move(url) })
        XCTAssertFalse(called); XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(warnings[0].contains("._file.txt"))
        XCTAssertTrue(fm.fileExists(atPath: sidecar.path))
    }
    func testCleanSharingIgnoresOnlyExcludedDirectoryChangeTime() throws {
        let folder = root.appendingPathComponent("MetadataFolder")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let child = folder.appendingPathComponent("payload.txt")
        try Data("protected content".utf8).write(to: child)
        let clean = try OriginalCleanupPlan.capture(for: ArchiveRequest(operation: .compress, sources: [folder], trashOriginals: true, metadataPolicy: .cleanSharing))
        let preserve = try OriginalCleanupPlan.capture(for: ArchiveRequest(operation: .compress, sources: [folder], trashOriginals: true, metadataPolicy: .preserve))
        let attribute = Data("synthetic folder metadata".utf8)
        XCTAssertEqual(attribute.withUnsafeBytes { setxattr(folder.path, "com.example.folder-change", $0.baseAddress, attribute.count, 0, XATTR_NOFOLLOW) }, 0)
        var calls = 0
        XCTAssertEqual(preserve.moveToTrash(protecting: [], using: { url in calls += 1; return try self.move(url) }).count, 1)
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(clean.moveToTrash(protecting: [], using: { url in calls += 1; return try self.move(url) }).isEmpty)
        XCTAssertEqual(calls, 1)

        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("same size before".utf8).write(to: child)
        var original = stat(); XCTAssertEqual(lstat(child.path, &original), 0)
        let changed = try OriginalCleanupPlan.capture(for: ArchiveRequest(operation: .compress, sources: [folder], trashOriginals: true))
        try Data("same size after!".utf8).write(to: child)
        var times = [original.st_atimespec, original.st_mtimespec]
        XCTAssertEqual(utimensat(AT_FDCWD, child.path, &times, AT_SYMLINK_NOFOLLOW), 0)
        XCTAssertEqual(changed.moveToTrash(protecting: [], using: move).count, 1)
        XCTAssertTrue(fm.fileExists(atPath: child.path))
    }
    func testOutputGuardAndTrashFailurePreserveInputsAndOutputs() throws {
        let folder = root.appendingPathComponent("Folder", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let original = folder.appendingPathComponent("original.txt"); try Data("original".utf8).write(to: original)
        let plan = try OriginalCleanupPlan.capture(for: ArchiveRequest(operation: .compress, sources: [folder], trashOriginals: true))
        let published = folder.appendingPathComponent("new.zip"); try Data("published output".utf8).write(to: published)
        var calls = 0
        let warnings = plan.moveToTrash(protecting: [published], using: { url in calls += 1; return try self.move(url) })
        XCTAssertEqual(warnings.count, 1); XCTAssertTrue(warnings[0].contains("finished output")); XCTAssertEqual(calls, 0)
        XCTAssertTrue(fm.fileExists(atPath: original.path)); XCTAssertTrue(fm.fileExists(atPath: published.path))
        let source = try file("failure.txt")
        let failurePlan = try OriginalCleanupPlan.capture(for: ArchiveRequest(operation: .compress, sources: [source], trashOriginals: true))
        XCTAssertEqual(failurePlan.moveToTrash(protecting: [published], using: { _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)) }).count, 1)
        XCTAssertTrue(fm.fileExists(atPath: source.path)); XCTAssertTrue(fm.fileExists(atPath: published.path))
        XCTAssertThrowsError(try OriginalCleanupPlan.capture(for: ArchiveRequest(operation: .compress, sources: [URL(fileURLWithPath: "/")], trashOriginals: true)))
    }
    func testAllPartsOfOnlyThePreciseSelectedMultipartSetAreCaptured() throws {
        let families: [[String]] = [
            ["set.7z.001", "set.7z.002", "set.7z.003"], ["set.001.7z", "set.002.7z", "set.003.7z"],
            ["set.zip.001", "set.zip.002"], ["set.001.zip", "set.002.zip"],
            ["set.part01.rar", "set.part02.rar"], ["set.rar", "set.r00", "set.r01"], ["set.zip", "set.z01", "set.z02"]
        ]
        for (index, family) in families.enumerated() {
            let folder = root.appendingPathComponent("Set\(index)", isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            let parts = family.map { folder.appendingPathComponent($0) }
            for part in parts { try Data("part".utf8).write(to: part) }
            let unrelated = folder.appendingPathComponent("set.backup.zip")
            let lookalike = folder.appendingPathComponent(family[0] + ".bak")
            try Data("keep".utf8).write(to: unrelated); try Data("keep".utf8).write(to: lookalike)
            let plan = try OriginalCleanupPlan.capture(for: ArchiveRequest(operation: .extract, sources: [parts.last!, parts[0]], trashOriginals: true))
            var moved: [String] = []
            XCTAssertTrue(plan.moveToTrash(protecting: [], using: { url in moved.append(url.lastPathComponent); return try self.move(url) }).isEmpty)
            XCTAssertEqual(Set(moved), Set(family)); XCTAssertEqual(moved.count, family.count)
            XCTAssertTrue(fm.fileExists(atPath: unrelated.path)); XCTAssertTrue(fm.fileExists(atPath: lookalike.path))
        }
    }
    func testNormalizedMultipartExtractionPreservesMetadataForCleanupSnapshot() throws {
        let source = try file("payload.txt", text: String(repeating: "archive payload\n", count: 100))
        let native = try run(ArchiveRequest(operation: .compress, sources: [source], destination: output, format: .sevenZip, splitSizeMB: 1))
        let selected = output.appendingPathComponent("Renamed.001.7z"); try fm.moveItem(at: native[0], to: selected)
        let request = ArchiveRequest(operation: .extract, sources: [selected], destination: output, trashOriginals: true)
        let plan = try OriginalCleanupPlan.capture(for: request)
        let extracted = try run(request)
        let warnings = plan.moveToTrash(protecting: extracted, using: move)
        XCTAssertTrue(warnings.isEmpty, warnings.joined(separator: "\n"))
        XCTAssertFalse(fm.fileExists(atPath: selected.path)); XCTAssertTrue(fm.fileExists(atPath: extracted[0].appendingPathComponent("payload.txt").path))
    }
    func testNativeTrashIsReversibleForDisposableFixture() throws {
        let source = try file("ArchiverNativeTrash-" + UUID().uuidString + ".txt", text: "recoverable native Trash fixture")
        let trashDirectory = try fm.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: source, create: true)
        let trashed = trashDirectory.appendingPathComponent(source.lastPathComponent)
        let plan = try OriginalCleanupPlan.capture(for: ArchiveRequest(operation: .compress, sources: [source], trashOriginals: true))
        defer { if !fm.fileExists(atPath: source.path), fm.fileExists(atPath: trashed.path) { try? fm.moveItem(at: trashed, to: source) } }
        let warnings = plan.moveToTrash(protecting: [])
        XCTAssertTrue(warnings.isEmpty, warnings.joined(separator: "\n"))
        XCTAssertFalse(fm.fileExists(atPath: source.path)); XCTAssertTrue(fm.fileExists(atPath: trashed.path))
        XCTAssertEqual(try String(contentsOf: trashed), "recoverable native Trash fixture")
        try fm.moveItem(at: trashed, to: source)
        XCTAssertEqual(try String(contentsOf: source), "recoverable native Trash fixture")
    }

    func testExtractionIgnoresChangeTimeAloneButKeepsModifiedAndReplacedArchives() throws {
        let stable = try file("metadata-only.rar")
        let request = ArchiveRequest(operation: .extract, sources: [stable], trashOriginals: true)
        let plan = try OriginalCleanupPlan.capture(for: request)
        let attribute = Data("download metadata update".utf8)
        XCTAssertEqual(attribute.withUnsafeBytes { setxattr(stable.path, "com.example.extraction-check", $0.baseAddress, attribute.count, 0, XATTR_NOFOLLOW) }, 0)
        XCTAssertTrue(plan.moveToTrash(protecting: [], using: move).isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: stable.path))

        for replace in [false, true] {
            let changed = try file(replace ? "replaced.rar" : "modified.rar")
            let changedPlan = try OriginalCleanupPlan.capture(for: ArchiveRequest(operation: .extract, sources: [changed], trashOriginals: true))
            if replace { try Data("replacement content".utf8).write(to: changed, options: .atomic) }
            else { try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 2)], ofItemAtPath: changed.path) }
            XCTAssertEqual(changedPlan.moveToTrash(protecting: [], using: move).count, 1)
            XCTAssertTrue(fm.fileExists(atPath: changed.path))
        }
    }
}
