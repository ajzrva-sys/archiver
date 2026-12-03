import XCTest
import Foundation
import Darwin
@testable import ArchiverCore

final class NestedExtractionTests: XCTestCase {
    private var root: URL!
    private var output: URL!
    private var engine: ArchiveEngine!
    private let files = FileManager.default
    private var tools: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/Tools") }

    override func setUpWithError() throws {
        root = files.temporaryDirectory.appendingPathComponent("ArchiverNestedSynthetic-" + UUID().uuidString, isDirectory: true)
        output = root.appendingPathComponent("Output", isDirectory: true)
        try files.createDirectory(at: output, withIntermediateDirectories: true)
        engine = ArchiveEngine(toolsDirectory: tools)
    }
    override func tearDownWithError() throws { if let root { try? files.removeItem(at: root) } }

    private func fixture(_ name: String, _ text: String = "synthetic payload ☃") throws -> URL {
        let file = root.appendingPathComponent(name)
        try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        return file
    }
    private func archive(_ inputs: [URL], name: String, format: ArchiveFormat = .zip, password: String? = nil, split: Int? = nil) throws -> [URL] {
        let destination = root.appendingPathComponent("Archives-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: destination, withIntermediateDirectories: false)
        let generated = try engine.run(ArchiveRequest(operation: .compress, sources: inputs, destination: destination, format: format,
                                                       level: .fast, password: password, splitSizeMB: split, testAfterCreation: false,
                                                       metadataPolicy: .preserve), threads: 2, cancellation: CancellationToken(), progress: { _ in }, passwordProvider: { nil })
        return try generated.map { file in
            let splitSuffix = split == nil ? "" : "." + file.pathExtension
            let renamed = destination.appendingPathComponent(name + splitSuffix)
            try files.moveItem(at: file, to: renamed)
            return renamed
        }
    }
    private func extract(_ archive: URL, nested: Bool = true, mode: ExtractionFolderMode = .named, name: String? = nil,
                         token: CancellationToken = CancellationToken(), progress: @escaping (EngineProgress) -> Void = { _ in },
                         nestedPassword: ((String) -> String?)? = nil) throws -> ArchiveResult {
        let request = ArchiveRequest(operation: .extract, sources: [archive], destination: output, extractionFolderMode: mode,
                                     extractNestedArchives: nested, outputBaseName: name)
        return try engine.extractArchive(archive, destination: output, request: request, threads: 2, cancellation: token,
                                         progress: progress, passwordProvider: { nil }, nestedPasswordProvider: nestedPassword)
    }
    private func assertNoQuarantine(_ root: URL) throws {
        let tree = [root] + (try archiveTreeEntries(root, cancellation: CancellationToken()))
        for file in tree {
            errno = 0
            XCTAssertEqual(getxattr(file.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW), -1, file.path)
            XCTAssertEqual(errno, ENOATTR, file.path)
        }
    }
    private func attribute(_ file: URL, key: String, value: String) throws {
        let data = Data(value.utf8)
        let status = data.withUnsafeBytes { setxattr(file.path, key, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) }
        XCTAssertEqual(status, 0)
    }

    func testEmbeddedArchiveIdentityPreservesCaseAndUsesActualFirstVolume() {
        // These URLs are not created: the distinction must hold even on this case-insensitive test volume.
        let upper = root.appendingPathComponent("Foo.zip")
        let lower = root.appendingPathComponent("foo.zip")
        XCTAssertNotEqual(engine.embeddedSetKey(upper, canonicalFirst: upper), engine.embeddedSetKey(lower, canonicalFirst: lower))
        XCTAssertNotEqual(engine.embeddedSetKey(upper), engine.embeddedSetKey(lower))
        let first = root.appendingPathComponent("Split.7z.001")
        let last = root.appendingPathComponent("Split.7z.003")
        XCTAssertEqual(engine.embeddedSetKey(first, canonicalFirst: first), engine.embeddedSetKey(last, canonicalFirst: first))
        XCTAssertEqual(engine.embeddedSetKey(first), engine.embeddedSetKey(last))
        XCTAssertNotEqual(engine.embeddedSetKey(first), engine.embeddedSetKey(root.appendingPathComponent("split.7z.003")))
    }

    func testNestedExtractionIsOptionalAndRecursesWhileKeepingEmbeddedArchives() throws {
        let source = try fixture("雪.txt")
        let leaf = try archive([source], name: "leaf.zip")[0]
        let middle = try archive([leaf], name: "middle.zip")[0]
        let outer = try archive([middle], name: "outer.zip")[0]
        let original = try Data(contentsOf: outer)
        let off = try extract(outer, nested: false).outputs[0]
        XCTAssertTrue(files.fileExists(atPath: off.appendingPathComponent("middle.zip").path))
        XCTAssertFalse(files.fileExists(atPath: off.appendingPathComponent("middle").path))
        let on = try extract(outer)
        XCTAssertTrue(on.warnings.isEmpty)
        let expanded = on.outputs[0].appendingPathComponent("middle")
        XCTAssertTrue(files.fileExists(atPath: expanded.appendingPathComponent("leaf.zip").path))
        XCTAssertEqual(try Data(contentsOf: expanded.appendingPathComponent("leaf/雪.txt")), try Data(contentsOf: source))
        XCTAssertEqual(try Data(contentsOf: outer), original)
        try assertNoQuarantine(on.outputs[0])
    }

    func testNestedMultipartSetExtractsOnceAndMissingVolumeWarnsOnce() throws {
        let source = root.appendingPathComponent("noise.bin")
        let random = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/urandom"))
        let bytes = try XCTUnwrap(try random.read(upToCount: 2_200_000)); try random.close()
        try bytes.write(to: source)
        let volumes = try archive([source], name: "parts.7z", format: .sevenZip, split: 1)
        XCTAssertGreaterThan(volumes.count, 2)
        let normalized = try volumes.enumerated().map { offset, volume in
            let renamed = volume.deletingLastPathComponent().appendingPathComponent(String(format: "parts.%03d.7z", offset + 1))
            try files.moveItem(at: volume, to: renamed)
            return renamed
        }
        let outer = try archive(normalized, name: "outer.zip")[0]
        let good = try extract(outer)
        XCTAssertTrue(good.warnings.isEmpty)
        let payload = good.outputs[0]
        XCTAssertEqual(try Data(contentsOf: payload.appendingPathComponent("parts/noise.bin")), bytes)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: payload.path).filter { $0.hasPrefix("parts") && !$0.hasSuffix(".7z") }, ["parts"])
        try files.removeItem(at: normalized[1])
        let missing = try archive([normalized[0], normalized[2]], name: "missing.zip")[0]
        let bad = try extract(missing)
        XCTAssertEqual(bad.warnings.count, 1)
        XCTAssertTrue(files.fileExists(atPath: bad.outputs[0].appendingPathComponent("parts.001.7z").path))
        XCTAssertFalse(files.fileExists(atPath: bad.outputs[0].appendingPathComponent("parts").path))
    }

    func testCorruptChildWarnsWithoutBlockingOtherChildrenAndFinalTreeHasNoQuarantine() throws {
        let source = try fixture("metadata.txt")
        try attribute(source, key: "com.apple.quarantine", value: "0083;synthetic;")
        try attribute(source, key: "com.example.archiver-synthetic", value: "keep")
        let child = try archive([source], name: "good.tar", format: .tar)[0]
        let broken = child.deletingLastPathComponent().appendingPathComponent("broken.zip")
        try Data("not an archive".utf8).write(to: broken)
        let outer = try archive([child, broken], name: "outer.tar", format: .tar)[0]
        try attribute(outer, key: "com.apple.quarantine", value: "0083;synthetic;")
        let result = try extract(outer)
        XCTAssertEqual(result.warnings.count, 1)
        XCTAssertTrue(result.warnings[0].contains("broken.zip"))
        XCTAssertTrue(files.fileExists(atPath: result.outputs[0].appendingPathComponent("broken.zip").path))
        let expanded = result.outputs[0].appendingPathComponent("good/metadata.txt")
        XCTAssertEqual(try Data(contentsOf: expanded), try Data(contentsOf: source))
        XCTAssertGreaterThan(getxattr(expanded.path, "com.example.archiver-synthetic", nil, 0, 0, XATTR_NOFOLLOW), 0)
        XCTAssertGreaterThan(getxattr(source.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW), 0)
        XCTAssertGreaterThan(getxattr(outer.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW), 0)
        try assertNoQuarantine(result.outputs[0])
    }

    func testNestedPasswordCanBeEnteredOrSkippedWithoutCancellingOuterExtraction() throws {
        let source = try fixture("secret.txt")
        let child = try archive([source], name: "private.7z", format: .sevenZip, password: "synthetic password")[0]
        let outer = try archive([child], name: "outer.zip")[0]
        var prompted: [String] = []
        let result = try extract(outer, nestedPassword: { name in prompted.append(name); return "synthetic password" })
        XCTAssertEqual(prompted, ["private.7z"])
        XCTAssertTrue(result.warnings.isEmpty)
        XCTAssertTrue(files.fileExists(atPath: result.outputs[0].appendingPathComponent("private/secret.txt").path))
        var wrongPrompts = 0
        let wrong = try extract(outer, nestedPassword: { _ in
            wrongPrompts += 1; return wrongPrompts == 1 ? "wrong synthetic password" : nil
        })
        XCTAssertEqual(wrongPrompts, 2)
        XCTAssertEqual(wrong.warnings.count, 1)
        XCTAssertFalse(files.fileExists(atPath: wrong.outputs[0].appendingPathComponent("private").path))
        let skipped = try extract(outer, nestedPassword: { _ in nil })
        XCTAssertEqual(skipped.warnings.count, 1)
        XCTAssertTrue(skipped.warnings[0].contains("skipped"))
        XCTAssertTrue(files.fileExists(atPath: skipped.outputs[0].appendingPathComponent("private.7z").path))
        XCTAssertFalse(files.fileExists(atPath: skipped.outputs[0].appendingPathComponent("private").path))
    }

    func testNestedWrongPasswordRetriesOnlyThatArchiveAndKeepsCompletedSibling() throws {
        let source = try fixture("secret.txt")
        let encrypted = try archive([source], name: "b-private.7z", format: .sevenZip, password: "synthetic password")[0]
        let good = try archive([source], name: "a-good.zip")[0]
        let sibling = encrypted.deletingLastPathComponent().appendingPathComponent("a-good.zip")
        try files.copyItem(at: good, to: sibling)
        let outer = try archive([sibling, encrypted], name: "siblings.zip")[0]
        var prompts: [String] = []
        var goodStarts = 0
        let result = try extract(outer, progress: { event in
            if event.phase == "Extracting nested archive · a-good.zip" { goodStarts += 1 }
        }, nestedPassword: { name in
            prompts.append(name); return prompts.count == 1 ? "wrong synthetic password" : "synthetic password"
        })
        XCTAssertTrue(result.warnings.isEmpty)
        XCTAssertEqual(prompts, ["b-private.7z", "b-private.7z"])
        XCTAssertEqual(goodStarts, 1, "A password retry must not repeat an already expanded sibling")
        for folder in ["a-good", "b-private"] {
            XCTAssertEqual(try Data(contentsOf: result.outputs[0].appendingPathComponent(folder + "/secret.txt")), try Data(contentsOf: source))
        }
    }

    func testSmartLayoutPromotesSingleFileAndPreservesExtensionOnCollisions() throws {
        let source = try fixture("photo.txt")
        let archive = try archive([source], name: "input.zip")[0]
        let first = try extract(archive, mode: .smart).outputs[0]
        let second = try extract(archive, mode: .smart).outputs[0]
        XCTAssertEqual(first.lastPathComponent, "photo.txt")
        XCTAssertEqual(second.lastPathComponent, "photo 2.txt")
        XCTAssertEqual(try Data(contentsOf: second), try Data(contentsOf: source))
        let named = try extract(archive, mode: .named, name: "Chosen Name").outputs[0]
        XCTAssertEqual(named.lastPathComponent, "Chosen Name")
    }

    func testNamedLayoutReusesRepeatedMatchingFoldersAndNeverOverwritesResults() throws {
        for format in [ArchiveFormat.zip, .tar] {
            let name = "Generated-" + format.suffix
            let source = try fixture("\(name)/\(name)/inside.txt")
            let folder = source.deletingLastPathComponent().deletingLastPathComponent()
            let archive = try archive([folder], name: name + "." + format.suffix, format: format)[0]
            let original = try Data(contentsOf: archive)
            let first = try extract(archive).outputs[0]
            let second = try extract(archive).outputs[0]
            XCTAssertEqual(first.lastPathComponent, name)
            XCTAssertEqual(second.lastPathComponent, name + " 2")
            for result in [first, second] {
                XCTAssertEqual(try files.contentsOfDirectory(atPath: result.path), ["inside.txt"])
                XCTAssertEqual(try Data(contentsOf: result.appendingPathComponent("inside.txt")), try Data(contentsOf: source))
            }
            XCTAssertEqual(try Data(contentsOf: archive), original)
        }
    }

    func testNamedLayoutRetainsOtherEntriesCustomNamesAndRequiredLinkWrapper() throws {
        let source = try fixture("Matching/inside.txt")
        let folder = source.deletingLastPathComponent()
        let ordinary = try archive([folder], name: "Matching.zip")[0]
        let custom = try extract(ordinary, name: "Chosen Name").outputs[0]
        XCTAssertTrue(files.fileExists(atPath: custom.appendingPathComponent("Matching/inside.txt").path))

        let hidden = try fixture("._metadata", "synthetic metadata")
        let withSibling = try archive([folder, hidden], name: "Matching.zip")[0]
        let kept = try extract(withSibling).outputs[0]
        XCTAssertEqual(Set(try archiveDirectoryChildren(kept).map(\.lastPathComponent)), ["Matching", "._metadata"])

        try files.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "../kept-within-wrapper")
        let withLink = try archive([folder], name: "Matching.tar", format: .tar)[0]
        let retained = try extract(withLink).outputs[0]
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: retained.appendingPathComponent("Matching/link").path), "../kept-within-wrapper")

        let file = try fixture("Readme")
        let singleFile = try archive([file], name: "Readme.zip")[0]
        let namedFile = try extract(singleFile).outputs[0]
        XCTAssertEqual(try Data(contentsOf: namedFile.appendingPathComponent("Readme")), try Data(contentsOf: file))
    }

    func testSmartLayoutPromotesFolderButRetainsWrapperForEscapingPromotionLink() throws {
        let ordinary = try fixture("SafeFolder/inside.txt")
        try files.createSymbolicLink(atPath: ordinary.deletingLastPathComponent().appendingPathComponent("safe-link").path, withDestinationPath: "inside.txt")
        let safe = try archive([ordinary.deletingLastPathComponent()], name: "safe.tar", format: .tar)[0]
        XCTAssertEqual(try extract(safe, mode: .smart).outputs[0].lastPathComponent, "SafeFolder")
        let file = try fixture("NeedsWrapper/inside.txt")
        try files.createSymbolicLink(atPath: file.deletingLastPathComponent().appendingPathComponent("dangling").path, withDestinationPath: "../kept-within-wrapper")
        let tricky = try archive([file.deletingLastPathComponent()], name: "wrapper.tar", format: .tar)[0]
        let retained = try extract(tricky, mode: .smart).outputs[0]
        XCTAssertEqual(retained.lastPathComponent, "wrapper")
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: retained.appendingPathComponent("NeedsWrapper/dangling").path), "../kept-within-wrapper")
    }

    func testNestedCancellationPublishesNothingAndCleansOnlyItsOwnStaging() throws {
        let source = try fixture("file.txt")
        let child = try archive([source], name: "child.zip")[0]
        let outer = try archive([child], name: "outer.zip")[0]
        let unrelated = output.appendingPathComponent("untouched.txt")
        try Data("preserve".utf8).write(to: unrelated)
        let token = CancellationToken()
        XCTAssertThrowsError(try extract(outer, token: token, progress: { event in
            if event.phase.contains("nested archive") { token.cancel() }
        }))
        XCTAssertEqual(try files.contentsOfDirectory(atPath: output.path), ["untouched.txt"])
        XCTAssertTrue(files.fileExists(atPath: outer.path))
    }

    func testAppleDoubleNamedArchivesArePreservedCountedAndExpanded() throws {
        let source = try fixture("payload.txt")
        try attribute(source, key: "com.apple.quarantine", value: "0083;synthetic;")
        let child = try archive([source], name: "._child.tar", format: .tar)[0]
        let marker = child.deletingLastPathComponent().appendingPathComponent("marker.txt")
        try Data("synthetic visible file".utf8).write(to: marker)
        let outer = try archive([child, marker], name: "appledouble-names.zip")[0]
        let off = try extract(outer, nested: false, mode: .smart)
        XCTAssertEqual(off.outputs[0].lastPathComponent, "appledouble-names", "Smart layout must count ._ entries rather than drop them when promoting a sole visible file")
        XCTAssertTrue(files.fileExists(atPath: off.outputs[0].appendingPathComponent("._child.tar").path))
        let on = try extract(outer)
        XCTAssertTrue(on.warnings.isEmpty)
        XCTAssertTrue(files.fileExists(atPath: on.outputs[0].appendingPathComponent("._child.tar").path))
        XCTAssertEqual(try Data(contentsOf: on.outputs[0].appendingPathComponent("._child/payload.txt")), try Data(contentsOf: source))
        try assertNoQuarantine(on.outputs[0])
    }

    func testNestedArchiveCountLimitKeepsUnprocessedSetsAndWarns() throws {
        let folder = root.appendingPathComponent("ManyMissingSets", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        for index in 0...1000 {
            try Data("synthetic missing first volume".utf8).write(to: folder.appendingPathComponent(String(format: "set%04d.002.7z", index)))
        }
        let outer = try archive([folder], name: "many.zip")[0]
        let result = try extract(outer)
        XCTAssertEqual(result.warnings.count, 1001)
        XCTAssertTrue(result.warnings.last?.contains("1,000 archive sets") == true)
        let retained = result.outputs[0].appendingPathComponent(folder.lastPathComponent)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: retained.path).count, 1001)
    }

    func testNestedDiscoveryDoesNotFollowArchiveNamedSymlinks() throws {
        let source = try fixture("data.txt")
        let child = try archive([source], name: "real.zip")[0]
        let link = child.deletingLastPathComponent().appendingPathComponent("alias.zip")
        try files.createSymbolicLink(atPath: link.path, withDestinationPath: "real.zip")
        let outer = try archive([child, link], name: "links.tar", format: .tar)[0]
        let result = try extract(outer)
        XCTAssertTrue(result.warnings.isEmpty)
        XCTAssertTrue(files.fileExists(atPath: result.outputs[0].appendingPathComponent("real/data.txt").path))
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: result.outputs[0].appendingPathComponent("alias.zip").path), "real.zip")
        XCTAssertFalse(files.fileExists(atPath: result.outputs[0].appendingPathComponent("alias").path))
    }

    func testNestedRecursionLimitWarnsAndKeepsRemainingArchive() throws {
        let source = try fixture("end.txt")
        var current = try archive([source], name: "level17.zip")[0]
        for index in (0...16).reversed() { current = try archive([current], name: "level\(index).zip")[0] }
        let result = try extract(current)
        XCTAssertEqual(result.warnings.count, 1)
        XCTAssertTrue(result.warnings[0].contains("16 levels"))
        var path = result.outputs[0]
        for index in 1...16 { path.appendPathComponent("level\(index)") }
        XCTAssertTrue(files.fileExists(atPath: path.appendingPathComponent("level17.zip").path))
        XCTAssertFalse(files.fileExists(atPath: path.appendingPathComponent("level17").path))
    }
}
