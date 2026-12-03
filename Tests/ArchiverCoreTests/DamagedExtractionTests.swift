import XCTest
import Foundation
@testable import ArchiverCore

final class DamagedExtractionTests: XCTestCase {
    private var root: URL!
    private var engine: ArchiveEngine!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("GeneratedChecksumTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        engine = ArchiveEngine(toolsDirectory: project.appendingPathComponent("Resources/Tools"))
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    // Generate a stored RAR4, including valid headers and one deliberately incorrect payload CRC.
    private func damagedRAR(name: String = "broken.txt") throws -> URL {
        func little(_ value: UInt32, _ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
        func crc(_ bytes: Data) -> UInt32 {
            var value = UInt32.max
            for byte in bytes {
                value ^= UInt32(byte)
                for _ in 0..<8 { value = (value >> 1) ^ (value & 1 == 1 ? 0xEDB88320 : 0) }
            }
            return ~value
        }
        func header(_ kind: UInt8, _ flags: UInt32, _ body: Data) -> Data {
            let bytes = Data([kind]) + little(flags, 2) + little(UInt32(7 + body.count), 2) + body
            return little(crc(bytes) & 0xffff, 2) + bytes
        }
        var archive = Data([0x52, 0x61, 0x72, 0x21, 0x1a, 0x07, 0x00]) + header(0x73, 0, Data(repeating: 0, count: 6))
        for (path, original, actual) in [("good.txt", "intact synthetic data", "intact synthetic data"), (name, "original synthetic data", "Xriginal synthetic data")] {
            let payload = Data(actual.utf8), filename = Data(path.utf8)
            var body = little(UInt32(payload.count), 4) + little(UInt32(payload.count), 4) + Data([3])
            body += little(crc(Data(original.utf8)), 4) + little(0, 4) + Data([20, 0x30])
            body += little(UInt32(filename.count), 2) + little(0x20, 4) + filename
            archive += header(0x74, 0x8000, body) + payload
        }
        archive += header(0x7b, 0, Data())
        let url = root.appendingPathComponent("Generated.rar")
        try archive.write(to: url)
        return url
    }
    private func run(_ request: ArchiveRequest, token: CancellationToken = CancellationToken()) throws -> ArchiveResult {
        try engine.runResult(request, threads: 1, cancellation: token, progress: { _ in }, passwordProvider: { nil })
    }
    func testExplicitRecoveryKeepsGeneratedRARBytesAndOriginalsInLabeledFolder() throws {
        let archive = try damagedRAR(), before = try Data(contentsOf: archive)
        var request = ArchiveRequest(operation: .extract, sources: [archive], destination: root, trashOriginals: true, extractionFolderMode: .smart)
        XCTAssertThrowsError(try run(request)) { error in
            guard case ArchiveEngineError.checksum = error else { return XCTFail("Expected checksum failure: \(error)") }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Generated.rar"])
        request.keepDamagedFiles = true
        let plan = try OriginalCleanupPlan.capture(for: request)
        let result = try run(request), output = try XCTUnwrap(result.outputs.first)
        XCTAssertEqual(output.lastPathComponent, "Generated (Damaged)")
        XCTAssertFalse(result.warnings.isEmpty)
        XCTAssertEqual(try String(contentsOf: output.appendingPathComponent("good.txt"), encoding: .utf8), "intact synthetic data")
        XCTAssertEqual(try String(contentsOf: output.appendingPathComponent("broken.txt"), encoding: .utf8), "Xriginal synthetic data")
        var moves = 0
        XCTAssertTrue(plan.moveToTrash(protecting: result.outputs, using: { url in moves += 1; return url }).isEmpty)
        XCTAssertEqual(moves, 0)
        XCTAssertEqual(try Data(contentsOf: archive), before)
        let again = try run(request)
        XCTAssertNotEqual(again.outputs.first, output, "Recovery never overwrites an earlier result")
    }
    func testRecoveryStillRejectsUnsafePathsAndCancellation() throws {
        let archive = try damagedRAR(name: "../escape.txt")
        var request = ArchiveRequest(operation: .extract, sources: [archive], destination: root)
        request.keepDamagedFiles = true
        XCTAssertThrowsError(try run(request)) { error in
            guard case ArchiveEngineError.unsafe = error else { return XCTFail("Expected path rejection: \(error)") }
        }
        let token = CancellationToken(); token.cancel()
        XCTAssertThrowsError(try run(request, token: token))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Generated.rar"])
    }
    func testChecksumRecoveryExcludesMissingVolumesPasswordAndMixedFailures() {
        XCTAssertTrue(ArchiveEngine.isChecksumFailure("ERROR: CRC Failed : generated.txt\nSub items Errors: 1"))
        for diagnostic in ["ERRORS:\nMissing volume : generated.part2.rar", "ERROR: CRC Failed in encrypted file. Wrong password? : generated.txt", "ERROR: CRC Failed : a.txt\nERROR: Cannot open output file : b.txt", "ERRORS:\nHeaders Error\nERROR: CRC Failed : a.txt", "ERROR: Data Error : a.txt"] {
            XCTAssertFalse(ArchiveEngine.isChecksumFailure(diagnostic), diagnostic)
        }
    }
}
