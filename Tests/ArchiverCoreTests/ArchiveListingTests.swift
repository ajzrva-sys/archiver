import XCTest
@testable import ArchiverCore

final class ArchiveListingTests: XCTestCase {
    private let engine = ArchiveEngine(toolsDirectory: URL(fileURLWithPath: "/unused"))

    func testSplitUTF8FieldsCRLFAndUnterminatedFinalEntry() throws {
        let validator = ArchiveListingValidator(engine: engine)
        let listing = "Path = /header/archive.tar\r\n----------\r\nPath = folder/雪.txt\r\nSymbolic Link = ../日本語.txt\r\nHard Link = 日本語.txt"
        for byte in listing.utf8 { try validator.consume(Data([byte])) }
        try validator.finish()
    }

    func testLargeListingThroughProcessChecksUnsafeEntriesPastFormerLimit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ArchiverListing-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("listing.txt")
        FileManager.default.createFile(atPath: file.path, contents: Data("----------\n".utf8))
        let writer = try FileHandle(forWritingTo: file)
        try writer.seekToEnd()
        let entry = "Path = folder/" + String(repeating: "x", count: 100) + ".txt\nSize = 0\nPacked Size = 0\nMode = -rw-r--r--\n\n"
        let block = Data(String(repeating: entry, count: 1024).utf8)
        for _ in 0..<210 { try writer.write(contentsOf: block) }
        XCTAssertGreaterThan(try writer.offset(), 32 * 1024 * 1024)

        func inspect() throws {
            _ = try engine.execute(URL(fileURLWithPath: "/bin/cat"), [file.path], cwd: root,
                                   cancellation: CancellationToken(), phase: "Checking archive", progress: { _ in },
                                   password: nil, listingValidator: ArchiveListingValidator(engine: engine))
        }
        try inspect()
        // The rejected entry is beyond the old cap and the retained diagnostic tail.
        try writer.write(contentsOf: Data("Path = late-link\nSymbolic Link = ../../outside".utf8))
        try inspectUnsafe(inspect)
        try writer.close()
    }

    func testTraversalAndEscapingLinksAreRejectedAcrossChunkBoundaries() throws {
        for entry in ["Path = ../outside", "Path = /outside", "Path = C:\\outside",
                      "Path = link\nSymbolic Link = ../../outside", "Path = hard\nHard Link = ../outside"] {
            let validator = ArchiveListingValidator(engine: engine)
            try inspectUnsafe {
                for byte in ("----------\n" + entry).utf8 { try validator.consume(Data([byte])) }
                try validator.finish()
            }
        }
    }

    func testMissingDividerAndUnboundedFieldFailClosed() throws {
        XCTAssertThrowsError(try engine.validateListing("Path = safe.txt\n"))
        let validator = ArchiveListingValidator(engine: engine)
        try validator.consume(Data("----------\nPath = ".utf8))
        XCTAssertThrowsError(try validator.consume(Data(repeating: 120, count: 1024 * 1024)))
    }

    private func inspectUnsafe(_ inspect: () throws -> Void) throws {
        XCTAssertThrowsError(try inspect()) { error in
            guard case ArchiveEngineError.unsafe = error else { return XCTFail("Expected unsafe entry: \(error)") }
        }
    }
}
