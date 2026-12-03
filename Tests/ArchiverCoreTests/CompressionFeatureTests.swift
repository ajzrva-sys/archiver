import XCTest
import Foundation
import Darwin
@testable import ArchiverCore

final class CompressionFeatureTests: XCTestCase {
    private var root: URL!
    private var output: URL!
    private var tools: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/Tools") }
    private var engine: ArchiveEngine { ArchiveEngine(toolsDirectory: tools) }
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ArchiverCompressionFeatures-" + UUID().uuidString)
        output = root.appendingPathComponent("Output")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }
    private func write(_ url: URL, _ text: String = "fixture payload") throws { try Data(text.utf8).write(to: url) }
    private func run(_ request: ArchiveRequest, engine: ArchiveEngine? = nil, token: CancellationToken = CancellationToken(), progress: @escaping (EngineProgress) -> Void = { _ in }) throws -> [URL] {
        try (engine ?? self.engine).run(request, threads: 2, cancellation: token, progress: progress, passwordProvider: { nil })
    }
    private func executable(_ url: URL, text: String) throws {
        try write(url, text)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
    func testCleanSharingExcludesOnlyMacJunkAcrossArchiveFormatsAndPreserveRetainsIt() throws {
        let folder = root.appendingPathComponent("Payload")
        let mac = folder.appendingPathComponent("__MACOSX")
        try FileManager.default.createDirectory(at: mac, withIntermediateDirectories: true)
        for name in ["data.txt", ".hidden", ".DS_Store", "._data.txt"] { try write(folder.appendingPathComponent(name)) }
        try write(mac.appendingPathComponent("junk"))
        for format in ArchiveFormat.allCases where format.multiFileFormat == nil {
            for policy in [ArchiveMetadataPolicy.cleanSharing, .preserve] {
                let archive = try run(ArchiveRequest(operation: .compress, sources: [folder], destination: output, format: format, metadataPolicy: policy))[0]
                let published = try run(ArchiveRequest(operation: .extract, sources: [archive], destination: output))[0]
                let extracted = ArchiveEngine.archiveStem(archive.lastPathComponent) == "Payload" ? published : published.appendingPathComponent("Payload")
                XCTAssertTrue(FileManager.default.fileExists(atPath: extracted.appendingPathComponent("data.txt").path), format.rawValue)
                XCTAssertTrue(FileManager.default.fileExists(atPath: extracted.appendingPathComponent(".hidden").path), format.rawValue)
                for name in [".DS_Store", "._data.txt", "__MACOSX"] {
                    // Native tar restores AppleDouble as metadata rather than a sidecar file.
                    if policy == .preserve && name.hasPrefix("._") && format != .zip && format != .sevenZip { continue }
                    XCTAssertEqual(FileManager.default.fileExists(atPath: extracted.appendingPathComponent(name).path), policy == .preserve, "\(format) \(policy) \(name)")
                }
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: mac.appendingPathComponent("junk").path))
    }
    func testCleanTAROmitsXattrsWithoutChangingSourcesAndPreserveKeepsOtherMetadata() throws {
        let source = root.appendingPathComponent("file.txt"); try write(source)
        let attr = Data("preserved metadata".utf8)
        XCTAssertEqual(attr.withUnsafeBytes { setxattr(source.path, "com.example.clean-test", $0.baseAddress, attr.count, 0, 0) }, 0)
        for policy in [ArchiveMetadataPolicy.cleanSharing, .preserve] {
            let archive = try run(ArchiveRequest(operation: .compress, sources: [source], destination: output, format: .tar, metadataPolicy: policy))[0]
            let extracted = try run(ArchiveRequest(operation: .extract, sources: [archive], destination: output))[0].appendingPathComponent("file.txt")
            let size = getxattr(extracted.path, "com.example.clean-test", nil, 0, 0, XATTR_NOFOLLOW)
            XCTAssertEqual(size >= 0, policy == .preserve)
        }
        XCTAssertEqual(getxattr(source.path, "com.example.clean-test", nil, 0, 0, XATTR_NOFOLLOW), attr.count)
    }
    func testTestingFailureOrCancellationCannotPublishOrTrashOriginal() throws {
        let source = root.appendingPathComponent("source.txt"); try write(source)
        let wrapped = root.appendingPathComponent("Tools"); try FileManager.default.createDirectory(at: wrapped, withIntermediateDirectories: false)
        let wrapper = "#!/bin/sh\nif [ \"$1\" = t ]; then exit 91; fi\nexec '" + tools.appendingPathComponent("7zz").path + "' \"$@\"\n"
        try executable(wrapped.appendingPathComponent("7zz"), text: wrapper)
        XCTAssertThrowsError(try run(ArchiveRequest(operation: .compress, sources: [source], destination: output, trashOriginals: true, testAfterCreation: false), engine: ArchiveEngine(toolsDirectory: wrapped)))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
        XCTAssertEqual(try String(contentsOf: source), "fixture payload")
        let token = CancellationToken(); var testing = false
        XCTAssertThrowsError(try run(ArchiveRequest(operation: .compress, sources: [source], destination: output), token: token, progress: { event in
            if event.phase == "Testing archive" { testing = true; token.cancel() }
        }))
        XCTAssertTrue(testing)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }
    func testOutputBasenamesAndCollisionsCannotEscapeDestination() throws {
        let source = root.appendingPathComponent("source.txt"); try write(source)
        for invalid in ["", " ", ".", "..", "../escape", "a/b", "a\\b", "a\0b"] {
            XCTAssertThrowsError(try run(ArchiveRequest(operation: .compress, sources: [source], destination: output, outputBaseName: invalid)))
        }
        let request = ArchiveRequest(operation: .compress, sources: [source], destination: output, outputBaseName: "Café 日本語")
        XCTAssertEqual(try run(request)[0].lastPathComponent, "Café 日本語.zip")
        XCTAssertEqual(try run(request)[0].lastPathComponent, "Café 日本語 2.zip")
    }
    func testPipelineChecksBothSidesAndReapsCancelledChildren() throws {
        let producer = root.appendingPathComponent("producer"), consumer = root.appendingPathComponent("consumer")
        try executable(producer, text: "#!/bin/sh\nexit 19\n")
        try executable(consumer, text: "#!/bin/sh\nexec /bin/cat\n")
        XCTAssertThrowsError(try engine.executePipeline(producer: producer, producerArguments: [], consumer: consumer, consumerArguments: [], cwd: root, cancellation: CancellationToken(), phase: "Fixture", progress: { _ in }, output: nil))
        try executable(producer, text: "#!/bin/sh\nexec /bin/sleep 60\n")
        try executable(consumer, text: "#!/bin/sh\nexit 23\n")
        let failedAt = Date()
        XCTAssertThrowsError(try engine.executePipeline(producer: producer, producerArguments: [], consumer: consumer, consumerArguments: [], cwd: root, cancellation: CancellationToken(), phase: "Fixture", progress: { _ in }, output: nil))
        XCTAssertLessThan(Date().timeIntervalSince(failedAt), 3)
        try executable(consumer, text: "#!/bin/sh\nexec /bin/cat\n")
        let token = CancellationToken()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { token.cancel() }
        let cancelledAt = Date()
        XCTAssertThrowsError(try engine.executePipeline(producer: producer, producerArguments: [], consumer: consumer, consumerArguments: [], cwd: root, cancellation: token, phase: "Fixture", progress: { _ in }, output: nil))
        XCTAssertLessThan(Date().timeIntervalSince(cancelledAt), 3)
    }
    func testArchiveTestingDetectsCorruptLaterSplitVolumes() throws {
        let source = root.appendingPathComponent("random.bin")
        let random = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/urandom"))
        try XCTUnwrap(try random.read(upToCount: 2_300_000)).write(to: source); try random.close()
        for format in [ArchiveFormat.zip, .sevenZip] {
            let volumes = try run(ArchiveRequest(operation: .compress, sources: [source], destination: output, format: format, level: .fast, splitSizeMB: 1))
            XCTAssertGreaterThan(volumes.count, 1)
            let writer = try FileHandle(forWritingTo: volumes[1]); try writer.truncate(atOffset: 100); try writer.close()
            XCTAssertThrowsError(try engine.testCreatedArchive(volumes[0], format: format, threads: 2, cache: PasswordCache(initial: nil, provider: { nil }), cwd: output, cancellation: CancellationToken(), progress: { _ in }))
        }
    }
}
