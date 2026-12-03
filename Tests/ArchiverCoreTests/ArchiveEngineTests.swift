import XCTest
import Foundation
import Darwin
@testable import ArchiverCore

final class ArchiveEngineTests: XCTestCase {
    private var root: URL!
    private var destination: URL!
    private var engine: ArchiveEngine!
    private let fm = FileManager.default
    private var project: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("ArchiverTests-" + UUID().uuidString, isDirectory: true)
        destination = root.appendingPathComponent("Output", isDirectory: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let tools = ProcessInfo.processInfo.environment["ARCHIVER_TOOLS"].map { URL(fileURLWithPath: $0) } ?? project.appendingPathComponent("Resources/Tools")
        guard fm.isExecutableFile(atPath: tools.appendingPathComponent("7zz").path), fm.isExecutableFile(atPath: tools.appendingPathComponent("zstd").path), fm.isExecutableFile(atPath: tools.appendingPathComponent("bzip3").path) else { throw XCTSkip("Bundled archive tools are required") }
        engine = ArchiveEngine(toolsDirectory: tools)
    }
    override func tearDownWithError() throws { if let root { try? fm.removeItem(at: root) } }
    private func run(_ request: ArchiveRequest, token: CancellationToken = CancellationToken(), password: @escaping () -> String? = { nil }) throws -> [URL] {
        try engine.run(request, threads: 2, cancellation: token, progress: { _ in }, passwordProvider: password)
    }
    private func sample() throws -> URL {
        let folder = root.appendingPathComponent("Sample.v1", isDirectory: true)
        let nested = folder.appendingPathComponent("nested", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("Unicode payload ☃ 日本語\n".utf8).write(to: nested.appendingPathComponent("雪.txt"))
        try fm.createSymbolicLink(atPath: folder.appendingPathComponent("relative-link").path, withDestinationPath: "nested/雪.txt")
        return folder
    }
    private func verify(_ output: URL, source: URL, wrapped: Bool = false) throws {
        let extracted = wrapped ? output.appendingPathComponent(source.lastPathComponent) : output
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent("nested/雪.txt")), try Data(contentsOf: source.appendingPathComponent("nested/雪.txt")))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: extracted.appendingPathComponent("relative-link").path), "nested/雪.txt")
    }
    func testRoundTripEveryCreationFormatPreservesSourceAndRelativeSymlink() throws {
        let source = try sample()
        for format in ArchiveFormat.allCases where format.multiFileFormat == nil {
            let archive = try XCTUnwrap(run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: format)).first)
            XCTAssertTrue(archive.lastPathComponent.hasPrefix("Sample.v1."), format.rawValue)
            let extracted = try XCTUnwrap(run(ArchiveRequest(operation: .extract, sources: [archive], destination: destination)).first)
            try verify(extracted, source: source)
            XCTAssertTrue(fm.fileExists(atPath: source.appendingPathComponent("nested/雪.txt").path))
        }
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: destination.path).contains { $0.hasPrefix(".archiver-") })
    }
    func testEncryptedZIPAnd7zUsePrivateStdinAndCachePassword() throws {
        let source = try sample()
        for format in [ArchiveFormat.zip, .sevenZip] {
            let secret = format == .zip ? "private ASCII secret" : "sëcret 日本語"
            let archive = try run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: format, password: secret))[0]
            var prompts = 0
            let extracted = try run(ArchiveRequest(operation: .extract, sources: [archive], destination: destination), password: { prompts += 1; return secret })[0]
            XCTAssertEqual(prompts, 1)
            try verify(extracted, source: source)
            let before = Set(try fm.contentsOfDirectory(atPath: destination.path))
            var rejectedPrompts = 0
            XCTAssertThrowsError(try run(ArchiveRequest(operation: .extract, sources: [archive], destination: destination), password: {
                rejectedPrompts += 1; return rejectedPrompts == 1 ? "incorrect" : nil
            }))
            XCTAssertEqual(rejectedPrompts, 2, "A rejected password must prompt again before cancellation")
            XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: destination.path)), before)
        }
    }
    func testWrongExtractionPasswordPromptsAgainForHeadersAndPayloads() throws {
        let source = try sample()
        for (format, encryptNames) in [(ArchiveFormat.zip, false), (.sevenZip, true), (.sevenZip, false)] {
            let secret = "synthetic private password"
            let archive = try run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: format,
                                                 password: secret, encryptFilenames: encryptNames))[0]
            var prompts = 0
            let output = try run(ArchiveRequest(operation: .extract, sources: [archive], destination: destination), password: {
                prompts += 1
                return prompts == 1 ? "wrong synthetic password" : secret
            })[0]
            XCTAssertEqual(prompts, 2, "Both header and payload rejection must accept a fresh entry")
            let wrapped = ArchiveEngine.archiveStem(archive.lastPathComponent) != source.lastPathComponent
            try verify(output, source: source, wrapped: wrapped)
            var initialPasswordPrompts = 0
            let fromInitial = try run(ArchiveRequest(operation: .extract, sources: [archive], destination: destination, password: "wrong initial value"), password: {
                initialPasswordPrompts += 1; return secret
            })[0]
            XCTAssertEqual(initialPasswordPrompts, 1, "A rejected initial password must be discarded")
            try verify(fromInitial, source: source, wrapped: wrapped)
        }
    }

    func testWrongPasswordThenCancelCleansPrivateAttemptAndPreservesExistingOutput() throws {
        let source = try sample()
        let archive = try run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: .zip,
                                             password: "synthetic private password"))[0]
        let unrelated = destination.appendingPathComponent("keep.txt")
        let bytes = Data("existing output".utf8); try bytes.write(to: unrelated)
        let before = Set(try fm.contentsOfDirectory(atPath: destination.path))
        let token = CancellationToken()
        var prompts = 0
        XCTAssertThrowsError(try run(ArchiveRequest(operation: .extract, sources: [archive], destination: destination), token: token, password: {
            prompts += 1
            if prompts == 1 { return "wrong synthetic password" }
            token.cancel(); return nil
        })) { error in
            guard case ArchiveEngineError.cancelled = error else { return XCTFail("Expected cancellation after password retry: \(error)") }
        }
        XCTAssertEqual(prompts, 2)
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: destination.path)), before)
        XCTAssertEqual(try Data(contentsOf: unrelated), bytes)
        XCTAssertTrue(fm.fileExists(atPath: archive.path))
        XCTAssertTrue(fm.fileExists(atPath: source.path))
    }

    func testPasswordErrorClassificationDistinguishesExplicitDiagnosticsFromOtherFailures() {
        let input = Pipe()
        let state = ProcessOutput(limit: 1024, phase: "Extracting", progress: { _ in }, password: nil, input: input.fileHandleForWriting)
        state.consume(Data("  0% 2".utf8), stream: 0)
        state.consume(Data("ERROR: Data Error in encrypted file. Wrong".utf8), stream: 1)
        state.consume(Data("100%\u{08}\u{08}".utf8), stream: 0)
        state.consume(Data(" password? : synthetic.txt\n".utf8), stream: 1)
        XCTAssertTrue(state.rejectedPassword, "Progress output must not obscure a split password-rejection diagnostic")
        for diagnostic in ["ERROR: Wrong password : file.txt", "ERROR: Data Error in encrypted file. Wrong password? : file.txt",
                           "ERROR: CRC Failed in encrypted file. Wrong password? : file.txt", "ERROR: Checksum error in encrypted file. Wrong password? : file.txt",
                           "ERROR: fixture.rar : Cannot open encrypted archive. Wrong password?", "Cannot open encrypted archive. Wrong password?"] {
            XCTAssertTrue(ArchiveEngine.isPasswordFailure(diagnostic), diagnostic)
        }
        for diagnostic in ["ERROR: CRC Failed : damaged.txt", "ERROR: Headers Error", "ERROR: Unexpected end of archive",
                           "ERROR: /synthetic/Wrong password.zip : Is not archive", "Enter password:\nERROR: Data Error"] {
            XCTAssertFalse(ArchiveEngine.isPasswordFailure(diagnostic), diagnostic)
        }
    }

    func test7zFilenameEncryptionToggleKeepsContentsEncryptedAndPasswordOutOfArguments() throws {
        let source = root.appendingPathComponent("private filename.txt")
        let payload = Data("encrypted payload".utf8); try payload.write(to: source)
        let bundled = ProcessInfo.processInfo.environment["ARCHIVER_TOOLS"].map { URL(fileURLWithPath: $0) } ?? project.appendingPathComponent("Resources/Tools")
        let wrapperTools = root.appendingPathComponent("PasswordWrapper", isDirectory: true)
        try fm.createDirectory(at: wrapperTools, withIntermediateDirectories: false)
        let log = root.appendingPathComponent("7zz-arguments.txt"), wrapper = wrapperTools.appendingPathComponent("7zz")
        func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\"'\"'") + "'" }
        let script = "#!/bin/sh\nprintf '%s\\n' \"$@\" >> " + quoted(log.path) + "\nexec " + quoted(bundled.appendingPathComponent("7zz").path) + " \"$@\"\n"
        try Data(script.utf8).write(to: wrapper); try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let localEngine = ArchiveEngine(toolsDirectory: wrapperTools), secret = "private test password"
        func inspect(_ command: String, _ archive: URL) throws -> (Int32, String) {
            let process = Process(), pipe = Pipe()
            process.executableURL = bundled.appendingPathComponent("7zz"); process.arguments = [command, "-bd"] + (command == "l" ? ["-slt"] : []) + ["--", archive.path]
            process.standardInput = FileHandle.nullDevice; process.standardOutput = pipe; process.standardError = pipe
            try process.run(); process.waitUntilExit()
            return (process.terminationStatus, String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
        for hidden in [true, false] {
            let archive = try localEngine.run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: .sevenZip, password: secret, encryptFilenames: hidden), threads: 2, cancellation: CancellationToken(), progress: { _ in }, passwordProvider: { nil })[0]
            let listing = try inspect("l", archive)
            let entry = "\nPath = " + source.lastPathComponent + "\n"
            if hidden { XCTAssertNotEqual(listing.0, 0); XCTAssertFalse(listing.1.contains(entry)) }
            else { XCTAssertEqual(listing.0, 0); XCTAssertTrue(listing.1.contains(entry)) }
            XCTAssertNotEqual(try inspect("t", archive).0, 0, "Content must still require a password")
            let extracted = try run(ArchiveRequest(operation: .extract, sources: [archive], destination: destination, password: secret))[0]
            XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent(source.lastPathComponent)), payload)
        }
        let arguments = try String(contentsOf: log)
        XCTAssertTrue(arguments.contains("-mhe=on")); XCTAssertTrue(arguments.contains("-mhe=off")); XCTAssertFalse(arguments.contains(secret))
    }
    func testSplitZIPAnd7zGroupSelectedVolumesAndDetectMissingPart() throws {
        let source = root.appendingPathComponent("random.bin")
        let random = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/urandom"))
        let bytes = try XCTUnwrap(try random.read(upToCount: 2_300_000)); try random.close()
        try bytes.write(to: source)
        for format in [ArchiveFormat.zip, .sevenZip] {
            let volumes = try run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: format, level: .fast, splitSizeMB: 1))
            XCTAssertGreaterThanOrEqual(volumes.count, 3)
            XCTAssertEqual(try ArchiveEngine.groupedArchives(Array(volumes.reversed())).map { $0.resolvingSymlinksInPath() }, [volumes[0].resolvingSymlinksInPath()])
            let extracted = try run(ArchiveRequest(operation: .extract, sources: Array(volumes.reversed()), destination: destination))[0]
            XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent(source.lastPathComponent)), bytes)
            try fm.removeItem(at: volumes[1])
            XCTAssertThrowsError(try ArchiveEngine.groupedArchives([volumes[2]]))
        }
    }
    func testCollisionDoesNotOverwriteExistingArchiveOrFolder() throws {
        let source = try sample()
        let request = ArchiveRequest(operation: .compress, sources: [source], destination: destination)
        let first = try run(request)[0]
        let original = try Data(contentsOf: first)
        let second = try run(request)[0]
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try Data(contentsOf: first), original)
        let extracted1 = try run(ArchiveRequest(operation: .extract, sources: [first], destination: destination))[0]
        let extracted2 = try run(ArchiveRequest(operation: .extract, sources: [first], destination: destination))[0]
        XCTAssertNotEqual(extracted1, extracted2)
        try verify(extracted1, source: source); try verify(extracted2, source: source)
    }
    func testTARQuarantineRemovedAndOtherAttributesPreserved() throws {
        let source = try sample(), file = source.appendingPathComponent("nested/雪.txt")
        try setAttribute(file, "com.apple.quarantine", "0083;fixture;ArchiverTests;")
        try setAttribute(file, "com.example.archiver-test", "keep this metadata")
        try setAttribute(source, "com.apple.quarantine", "0083;fixture;ArchiverTests;")
        let archive = try run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: .tar, metadataPolicy: .preserve))[0]
        try setAttribute(archive, "com.apple.quarantine", "0083;fixture;ArchiveSource;")
        let extracted = try run(ArchiveRequest(operation: .extract, sources: [archive], destination: destination))[0]
        let extractedFile = extracted.appendingPathComponent("nested/雪.txt")
        XCTAssertNil(getAttribute(extractedFile, "com.apple.quarantine"))
        XCTAssertNil(getAttribute(extracted, "com.apple.quarantine"))
        XCTAssertEqual(getAttribute(extractedFile, "com.example.archiver-test"), "keep this metadata")
        XCTAssertNotNil(getAttribute(file, "com.apple.quarantine"))
        XCTAssertEqual(getAttribute(file, "com.example.archiver-test"), "keep this metadata")
        XCTAssertEqual(getAttribute(archive, "com.apple.quarantine"), "0083;fixture;ArchiveSource;")
        var tree = [extracted]
        if let enumerator = fm.enumerator(at: extracted, includingPropertiesForKeys: nil) { while let url = enumerator.nextObject() as? URL { tree.append(url) } }
        for url in tree {
            errno = 0
            XCTAssertEqual(getxattr(url.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW), -1, url.path)
            XCTAssertEqual(errno, ENOATTR, url.path)
        }
    }
    func testQuarantineCleanupPreservesReadOnlyFileAndDirectoryPermissions() throws {
        let directory = destination.appendingPathComponent("readonly", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let clean = directory.appendingPathComponent("clean.bin"), quarantined = directory.appendingPathComponent("quarantined.bin")
        let bytes = Data("Readonly payload".utf8)
        try bytes.write(to: clean); try bytes.write(to: quarantined)
        try setAttribute(quarantined, "com.apple.quarantine", "0083;fixture;Readonly;")
        try setAttribute(quarantined, "com.example.archiver-test", "keep")
        try setAttribute(directory, "com.apple.quarantine", "0083;fixture;Readonly;")
        try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: clean.path)
        try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: quarantined.path)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { _ = chmod(directory.path, 0o700) }
        try engine.validateAndScrub(destination, cancellation: CancellationToken())
        for file in [clean, quarantined] {
            var info = stat(); XCTAssertEqual(lstat(file.path, &info), 0)
            XCTAssertEqual(info.st_mode & 0o7777, 0o400)
            XCTAssertNil(getAttribute(file, "com.apple.quarantine"))
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
        var info = stat(); XCTAssertEqual(lstat(directory.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o7777, 0o500)
        XCTAssertNil(getAttribute(directory, "com.apple.quarantine"))
        XCTAssertEqual(getAttribute(quarantined, "com.example.archiver-test"), "keep")
    }
    func testQuarantineCleanupRestoresReadOnlyPermissionsWhenRemovalFails() throws {
        let file = destination.appendingPathComponent("denied.bin")
        try Data("Protected".utf8).write(to: file)
        try setAttribute(file, "com.apple.quarantine", "0083;fixture;Denied;")
        _ = try engine.execute(URL(fileURLWithPath: "/bin/chmod"), ["+a", "user:\(NSUserName()) deny writeextattr", file.path], cwd: destination,
                               cancellation: CancellationToken(), phase: "Test setup", progress: { _ in }, password: nil)
        try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        XCTAssertThrowsError(try engine.validateAndScrub(destination, cancellation: CancellationToken()))
        var info = stat(); XCTAssertEqual(lstat(file.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o7777, 0o400)
        XCTAssertEqual(getAttribute(file, "com.apple.quarantine"), "0083;fixture;Denied;")
    }
    func testExtractionFinalizationToleratesArchiveChangeTimeOnly() throws {
        let source = try sample()
        let archive = try run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: .tar))[0]
        let request = ArchiveRequest(operation: .extract, sources: [archive], destination: destination)
        let checkpoint = try ExtractionCheckpoint(archive: archive, request: request, warnings: [])
        var changed = false
        let result = try engine.run(request, threads: 2, cancellation: CancellationToken(), progress: { event in
            guard event.phase == "Checking archive", !changed else { return }
            changed = true
            try! self.setAttribute(archive, "com.example.download-metadata", "updated")
        }, passwordProvider: { nil })
        XCTAssertTrue(changed)
        XCTAssertNotEqual(try ExtractionCheckpoint.identity(archive), checkpoint.sourceIdentity)
        XCTAssertTrue(try checkpoint.matches(archive, request: request))
        try verify(result[0], source: source)
    }

    func testChangedArchiveKeepsPayloadAndSavesCheckpointBeforeRejectingRetry() throws {
        let source = try sample()
        for change in ["size", "mtime", "replacement"] {
            let archive = try run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: .tar))[0]
            let request = ArchiveRequest(operation: .extract, sources: [archive], destination: destination)
            let work = try engine.stage(in: destination)
            let payload = work.appendingPathComponent("payload")
            try fm.createDirectory(at: payload, withIntermediateDirectories: false)
            let file = payload.appendingPathComponent("retained.txt")
            try Data("retain these bytes".utf8).write(to: file)
            let checkpoint = try ExtractionCheckpoint(archive: archive, request: request, warnings: [])
            let pending = PendingExtraction(workDirectory: work, checkpoint: checkpoint)
            switch change {
            case "size":
                let handle = try FileHandle(forWritingTo: archive)
                try handle.truncate(atOffset: 1); try handle.close()
            case "mtime": try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 2)], ofItemAtPath: archive.path)
            default:
                let data = try Data(contentsOf: archive)
                let attributes = try fm.attributesOfItem(atPath: archive.path)
                try data.write(to: archive, options: .atomic)
                try fm.setAttributes([.modificationDate: attributes[.modificationDate]!], ofItemAtPath: archive.path)
            }
            let reopened = ArchiveEngine(toolsDirectory: root.appendingPathComponent("no-archive-tools"))
            for _ in 0..<2 {
                XCTAssertThrowsError(try reopened.resumeExtraction(pending, cancellation: CancellationToken(), progress: { _ in })) { error in
                    XCTAssertTrue(error is ExtractionFinalizationError)
                    XCTAssertTrue(error.localizedDescription.contains("original archive changed"), error.localizedDescription)
                }
                XCTAssertEqual(try Data(contentsOf: file), Data("retain these bytes".utf8))
                let saved = try JSONDecoder().decode(ExtractionCheckpoint.self, from: Data(contentsOf: work.appendingPathComponent(ArchiveEngine.extractionCheckpointName)))
                XCTAssertEqual(saved.sourceIdentity, checkpoint.sourceIdentity)
            }
            try fm.removeItem(at: work)
        }
    }

    func testFailedFinalizationKeepsPayloadAndReopeningResumesWithoutArchiveTools() throws {
        let source = try sample(), file = source.appendingPathComponent("nested/雪.txt")
        try setAttribute(file, "com.apple.quarantine", "0083;fixture;Resume;")
        let archive = try run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: .tar, metadataPolicy: .preserve))[0]
        let original = try Data(contentsOf: archive)
        let request = ArchiveRequest(operation: .extract, sources: [archive], destination: destination, password: "never serialize this password")
        var pending: PendingExtraction?
        var injected = false
        XCTAssertThrowsError(try engine.run(request, threads: 2, cancellation: CancellationToken(), progress: { event in
            guard event.phase == "Removing quarantine", !injected else { return }
            injected = true
            let work = try! self.fm.contentsOfDirectory(at: self.destination, includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasPrefix(".archiver-") }!
            let extracted = work.appendingPathComponent("payload/Sample.v1/nested/雪.txt")
            _ = try! self.engine.execute(URL(fileURLWithPath: "/bin/chmod"), ["+a", "user:\(NSUserName()) deny writeextattr", extracted.path], cwd: self.destination,
                                        cancellation: CancellationToken(), phase: "Test setup", progress: { _ in }, password: nil)
            _ = chmod(extracted.path, 0o400)
        }, passwordProvider: { nil })) { error in
            pending = (error as? ExtractionFinalizationError)?.pending
        }
        let retained = try XCTUnwrap(pending)
        let extracted = retained.payload.appendingPathComponent("Sample.v1/nested/雪.txt")
        XCTAssertEqual(try Data(contentsOf: extracted), try Data(contentsOf: file))
        let receipt = try String(contentsOf: retained.workDirectory.appendingPathComponent(ArchiveEngine.extractionCheckpointName))
        XCTAssertFalse(receipt.contains("never serialize this password"))
        // Both the in-memory Retry path and a reopened legacy checkpoint must
        // tolerate archive metadata changes without invoking an archive tool.
        try setAttribute(archive, "com.example.download-metadata", "first update")
        XCTAssertThrowsError(try engine.resumeExtraction(retained, cancellation: CancellationToken(), progress: { _ in })) { error in
            XCTAssertFalse(error.localizedDescription.contains("original archive changed"), error.localizedDescription)
        }
        XCTAssertTrue(fm.fileExists(atPath: retained.payload.path))
        try setAttribute(archive, "com.example.download-metadata", "second update")
        _ = try engine.execute(URL(fileURLWithPath: "/bin/chmod"), ["-N", extracted.path], cwd: destination,
                               cancellation: CancellationToken(), phase: "Test setup", progress: { _ in }, password: nil)
        let reopened = ArchiveEngine(toolsDirectory: root.appendingPathComponent("no-archive-tools"))
        var phases: [String] = []
        let result = try reopened.run(request, threads: 2, cancellation: CancellationToken(), progress: { phases.append($0.phase) }, passwordProvider: { XCTFail("Retry must not ask for an archive password"); return nil })
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(try Data(contentsOf: result[0].appendingPathComponent("nested/雪.txt")), try Data(contentsOf: file))
        XCTAssertNil(getAttribute(result[0].appendingPathComponent("nested/雪.txt"), "com.apple.quarantine"))
        XCTAssertFalse(phases.contains("Checking archive")); XCTAssertFalse(phases.contains("Extracting"))
        XCTAssertFalse(fm.fileExists(atPath: retained.workDirectory.path))
        XCTAssertEqual(try Data(contentsOf: archive), original)
    }
    func testFailedCheckpointSaveKeepsUnpackedPayloadForIdenticalRetry() throws {
        let source = try sample()
        let archive = try run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: .tar))[0]
        let request = ArchiveRequest(operation: .extract, sources: [archive], destination: destination)
        var pending: PendingExtraction?
        var injected = false
        XCTAssertThrowsError(try engine.run(request, threads: 2, cancellation: CancellationToken(), progress: { event in
            guard event.phase == "Checking archive", !injected else { return }
            injected = true
            let work = try! self.fm.contentsOfDirectory(at: self.destination, includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasPrefix(".archiver-") }!
            try! self.fm.createDirectory(at: work.appendingPathComponent(ArchiveEngine.extractionCheckpointName), withIntermediateDirectories: false)
        }, passwordProvider: { nil })) { error in
            pending = (error as? ExtractionFinalizationError)?.pending
        }
        let retained = try XCTUnwrap(pending)
        XCTAssertTrue(fm.fileExists(atPath: retained.payload.appendingPathComponent("Sample.v1/nested/雪.txt").path))
        try fm.removeItem(at: retained.workDirectory.appendingPathComponent(ArchiveEngine.extractionCheckpointName))
        let reopened = ArchiveEngine(toolsDirectory: root.appendingPathComponent("no-archive-tools"))
        let result = try reopened.resumeExtraction(retained, cancellation: CancellationToken(), progress: { _ in })
        try verify(result.outputs[0], source: source)
        XCTAssertFalse(fm.fileExists(atPath: retained.workDirectory.path))
    }
    func testPublicationFailureKeepsCleanPayloadForRetry() throws {
        let source = try sample()
        let archive = try run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: .tar))[0]
        let request = ArchiveRequest(operation: .extract, sources: [archive], destination: destination)
        var pending: PendingExtraction?
        defer { _ = chmod(destination.path, 0o700) }
        XCTAssertThrowsError(try engine.run(request, threads: 2, cancellation: CancellationToken(), progress: { event in
            if event.phase == "Removing quarantine" { _ = chmod(self.destination.path, 0o500) }
        }, passwordProvider: { nil })) { error in
            pending = (error as? ExtractionFinalizationError)?.pending
        }
        let retained = try XCTUnwrap(pending)
        XCTAssertTrue(fm.fileExists(atPath: retained.payload.appendingPathComponent("Sample.v1/nested/雪.txt").path))
        _ = chmod(destination.path, 0o700)
        let reopened = ArchiveEngine(toolsDirectory: root.appendingPathComponent("no-archive-tools"))
        let result = try reopened.resumeExtraction(retained, cancellation: CancellationToken(), progress: { _ in })
        try verify(result.outputs[0], source: source)
        XCTAssertFalse(fm.fileExists(atPath: retained.workDirectory.path))
    }
    func testTraversalAndEscapingLinksRejectedBeforePublication() throws {
        for (name, type, link) in [("../escape.txt", "0", ""), ("/tmp/archiver-escape", "0", ""), ("hard", "1", "../../outside")] {
            let archive = root.appendingPathComponent(UUID().uuidString + ".tar")
            try tarFixture(name: name, type: type, link: link).write(to: archive)
            XCTAssertThrowsError(try run(ArchiveRequest(operation: .extract, sources: [archive], destination: destination)))
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: destination.path).isEmpty)
        }
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("escape.txt").path))
    }
    func testTARExternalSymlinksPreserveTargetsAndNeverScrubThem() throws {
        let external = URL(fileURLWithPath: "/tmp/ArchiverLink-" + UUID().uuidString)
        let bytes = Data("Protected external target".utf8)
        try bytes.write(to: external)
        defer { try? fm.removeItem(at: external) }
        try setAttribute(external, "com.apple.quarantine", "0083;fixture;ExternalTarget;")
        let archive = root.appendingPathComponent("external-links.tar")
        let links = [("absolute", external.path), ("relative", "../../outside"), ("dangling", "/missing/archiver-target")]
        var contents = Data()
        for (name, target) in links { contents += tarFixture(name: name, type: "2", link: target).prefix(512) }
        contents += tarFixture(name: "payload.txt", type: "0", link: "")
        try contents.write(to: archive)
        let compressed = try run(ArchiveRequest(operation: .compress, sources: [archive], destination: destination, format: .zstd))[0]
        for input in [archive, compressed] {
            let output = try run(ArchiveRequest(operation: .extract, sources: [input], destination: destination))[0]
            for (name, target) in links {
                let link = output.appendingPathComponent(name)
                XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), target)
                XCTAssertNil(getAttribute(link, "com.apple.quarantine"))
            }
            XCTAssertTrue(fm.fileExists(atPath: output.appendingPathComponent("payload.txt").path))
            XCTAssertEqual(try Data(contentsOf: external), bytes)
            XCTAssertEqual(getAttribute(external, "com.apple.quarantine"), "0083;fixture;ExternalTarget;")
        }
    }
    func testSameNamedFolderCollapsesWhenTheOnlyExternalLinksAreAbsolute() throws {
        let archive = root.appendingPathComponent("Bundle.tar")
        var contents = Data()
        for (name, type, link) in [("Bundle/payload.txt", "0", ""), ("Bundle/tool", "2", "/usr/bin/true")] {
            contents += tarFixture(name: name, type: type, link: link).prefix(512)
        }
        contents += Data(repeating: 0, count: 1024)
        try contents.write(to: archive)
        let output = try run(ArchiveRequest(operation: .extract, sources: [archive], destination: destination, extractionFolderMode: .named))[0]
        XCTAssertEqual(output.lastPathComponent, "Bundle")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: output.path).sorted(), ["payload.txt", "tool"])
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: output.appendingPathComponent("tool").path), "/usr/bin/true")
        XCTAssertFalse(fm.fileExists(atPath: output.appendingPathComponent("Bundle").path))

        let escaping = root.appendingPathComponent("Escaping.tar")
        contents = Data()
        for (name, type, link) in [("Escaping/payload.txt", "0", ""), ("Escaping/up", "2", "../../outside")] {
            contents += tarFixture(name: name, type: type, link: link).prefix(512)
        }
        contents += Data(repeating: 0, count: 1024)
        try contents.write(to: escaping)
        let wrapped = try run(ArchiveRequest(operation: .extract, sources: [escaping], destination: destination, extractionFolderMode: .named))[0]
        XCTAssertEqual(wrapped.lastPathComponent, "Escaping")
        XCTAssertTrue(fm.fileExists(atPath: wrapped.appendingPathComponent("Escaping/payload.txt").path))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: wrapped.appendingPathComponent("Escaping/up").path), "../../outside")
    }
    func testTARNeverWritesThroughExternalSymlinksOrLinkChains() throws {
        let external = URL(fileURLWithPath: "/tmp/ArchiverLink-" + UUID().uuidString)
        try fm.createDirectory(at: external, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: external) }
        let target = external.appendingPathComponent("payload.txt"), bytes = Data("Protected target".utf8)
        try bytes.write(to: target)
        let attempts = [
            [("link", "2", external.path), ("link/payload.txt", "0", "")],
            [("first", "2", "second"), ("second", "2", external.path), ("first/payload.txt", "0", "")],
            [("link", "2", external.path), ("alias", "1", "link"), ("alias/payload.txt", "0", "")]
        ]
        for entries in attempts {
            let archive = root.appendingPathComponent(UUID().uuidString + ".tar")
            var contents = Data()
            for (name, kind, link) in entries { contents += tarFixture(name: name, type: kind, link: link).prefix(512) }
            contents += Data(repeating: 0, count: 1024)
            try contents.write(to: archive)
            XCTAssertThrowsError(try run(ArchiveRequest(operation: .extract, sources: [archive], destination: destination)))
            XCTAssertEqual(try Data(contentsOf: target), bytes)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: external.path), ["payload.txt"])
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: destination.path).isEmpty)
        }
    }
    func testRARAndRAR5FixturesExtract() throws {
        for (name, expected) in [("legacy.rar", "test.txt"), ("rar5.rar", "helloworld.txt")] {
            let archive = project.appendingPathComponent("Tests/Fixtures/" + name)
            let extracted = try run(ArchiveRequest(operation: .extract, sources: [archive], destination: destination))[0]
            XCTAssertTrue(fm.fileExists(atPath: extracted.appendingPathComponent(expected).path))
        }
    }
    func testCancellationAndCorruptInputLeaveNoPublishedOrStagedOutput() throws {
        let source = try sample()
        let token = CancellationToken(); token.cancel()
        XCTAssertThrowsError(try run(ArchiveRequest(operation: .compress, sources: [source], destination: destination), token: token))
        let corrupt = root.appendingPathComponent("broken.zip")
        try Data("This is not an archive".utf8).write(to: corrupt)
        XCTAssertThrowsError(try run(ArchiveRequest(operation: .extract, sources: [corrupt], destination: destination)))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: destination.path).isEmpty)
    }
    func testActiveChildCancellationStopsAndCleansStaging() throws {
        let source = root.appendingPathComponent("large.bin")
        let random = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/urandom"))
        try XCTUnwrap(try random.read(upToCount: 24_000_000)).write(to: source); try random.close()
        let token = CancellationToken()
        let lock = NSLock()
        var sawActivity = false
        let started = Date()
        XCTAssertThrowsError(try engine.run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: .sevenZip, level: .smallest), threads: 2, cancellation: token, progress: { event in
            if event.phase == "Compressing" && (event.completedBytes > 0 || (event.fraction ?? 0) > 0) {
                lock.lock(); sawActivity = true; lock.unlock(); token.cancel()
            }
        }, passwordProvider: { nil }))
        lock.lock(); let active = sawActivity; lock.unlock()
        XCTAssertTrue(active, "Cancellation must reach a running child, not only the preflight check")
        XCTAssertLessThan(Date().timeIntervalSince(started), 8)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: destination.path).isEmpty)
        XCTAssertEqual(try source.resourceValues(forKeys: [.fileSizeKey]).fileSize, 24_000_000)
    }
    func testSimultaneousJobsPublishDistinctOutputsAndFailureIsIndependent() throws {
        let source = try sample(), corrupt = root.appendingPathComponent("bad.zip")
        try Data("invalid".utf8).write(to: corrupt)
        let tools = ProcessInfo.processInfo.environment["ARCHIVER_TOOLS"].map { URL(fileURLWithPath: $0) } ?? project.appendingPathComponent("Resources/Tools")
        let group = DispatchGroup(), lock = NSLock()
        var outputs: [URL] = [], failures = 0
        for index in 0..<3 {
            group.enter()
            DispatchQueue.global().async {
                defer { group.leave() }
                do {
                    let request = ArchiveRequest(operation: index == 2 ? .extract : .compress, sources: [index == 2 ? corrupt : source], destination: self.destination)
                    let result = try ArchiveEngine(toolsDirectory: tools).run(request, threads: 1, cancellation: CancellationToken(), progress: { _ in }, passwordProvider: { nil })
                    lock.lock(); outputs += result; lock.unlock()
                } catch { lock.lock(); failures += 1; lock.unlock() }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 15), .success)
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(Set(outputs).count, 2)
        for archive in outputs {
            let extracted = try run(ArchiveRequest(operation: .extract, sources: [archive], destination: destination))[0]
            try verify(extracted, source: source, wrapped: ArchiveEngine.archiveStem(archive.lastPathComponent) != source.lastPathComponent)
        }
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: destination.path).contains { $0.hasPrefix(".archiver-") })
    }
    func testUnsafeZIPNamesAndLinksNeverPublish() throws {
        for (name, target) in [("../escape.txt", ""), ("../escape\nPath = safe", ""), ("link", "../../outside")] {
            let archive = root.appendingPathComponent(UUID().uuidString + ".zip")
            try zipFixture(name: name, link: target).write(to: archive)
            XCTAssertThrowsError(try run(ArchiveRequest(operation: .extract, sources: [archive], destination: destination)))
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: destination.path).isEmpty)
        }
    }
    func testTARReportsOutputBytesAndRate() throws {
        let source = try sample()
        var readings: [EngineProgress] = []
        _ = try engine.run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: .tar), threads: 1, cancellation: CancellationToken(), progress: { readings.append($0) }, passwordProvider: { nil })
        XCTAssertTrue(readings.contains { $0.phase == "Compressing" && $0.completedBytes > 0 && $0.bytesPerSecond > 0 })
        XCTAssertGreaterThan(readings.last?.completedBytes ?? 0, 0)
    }
    func testUnicodeZIPPasswordHasClearErrorBeforeStarting() throws {
        let source = try sample()
        XCTAssertThrowsError(try run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, password: "日本語"))) { error in
            XCTAssertTrue(error.localizedDescription.contains("7z"))
        }
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: destination.path).isEmpty)
    }
    func testCannotCompressIntoSelectedFolder() throws {
        let source = try sample()
        XCTAssertThrowsError(try run(ArchiveRequest(operation: .compress, sources: [source], destination: source)))
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: source.path).contains { $0.hasPrefix(".archiver-") })
    }
    func testStandaloneZstandardRoundTripAliasesAndQuarantine() throws {
        let source = root.appendingPathComponent("日本語 report.txt")
        let bytes = Data("Standalone Zstandard payload\n".utf8)
        try bytes.write(to: source)
        let archive = try run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: .zstd))[0]
        XCTAssertEqual(archive.lastPathComponent, source.lastPathComponent + ".zst")
        try setAttribute(archive, "com.apple.quarantine", "0083;fixture;ArchiveSource;")
        for suffix in ["zst", "zstd"] {
            let input: URL
            if suffix == "zstd" {
                input = destination.appendingPathComponent(source.lastPathComponent + ".zstd")
                try fm.copyItem(at: archive, to: input)
            } else { input = archive }
            XCTAssertTrue(ArchiveEngine.isArchive(input))
            let extracted = try run(ArchiveRequest(operation: .extract, sources: [input], destination: destination))[0]
            let payload = extracted.appendingPathComponent(source.lastPathComponent)
            XCTAssertEqual(try Data(contentsOf: payload), bytes)
            XCTAssertNil(getAttribute(payload, "com.apple.quarantine"))
            XCTAssertEqual(getAttribute(input, "com.apple.quarantine"), "0083;fixture;ArchiveSource;")
        }
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: destination.path).contains { $0.hasPrefix(".archiver-") })
    }
    func testStandaloneZstandardRejectsFoldersAndCombinedFiles() throws {
        let folder = try sample()
        let one = folder.appendingPathComponent("nested/雪.txt"), two = root.appendingPathComponent("second.txt")
        try Data("second source".utf8).write(to: two)
        for sources in [[folder], [one, two], [folder.appendingPathComponent("relative-link")]] {
            XCTAssertThrowsError(try run(ArchiveRequest(operation: .compress, sources: sources, destination: destination, format: .zstd))) { error in
                XCTAssertTrue(error.localizedDescription.contains("TAR.ZST"))
            }
        }
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: destination.path).isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: one.path)); XCTAssertTrue(fm.fileExists(atPath: two.path))
    }
    func testStandaloneZstandardPassesRequestedThreadBudget() throws {
        let bundled = ProcessInfo.processInfo.environment["ARCHIVER_TOOLS"].map { URL(fileURLWithPath: $0) } ?? project.appendingPathComponent("Resources/Tools")
        let wrapperTools = root.appendingPathComponent("WrapperTools", isDirectory: true)
        try fm.createDirectory(at: wrapperTools, withIntermediateDirectories: false)
        let log = root.appendingPathComponent("zstd-arguments.txt"), wrapper = wrapperTools.appendingPathComponent("zstd")
        func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\"'\"'") + "'" }
        let script = "#!/bin/sh\nprintf '%s\\n' \"$@\" >> " + quoted(log.path) + "\nexec " + quoted(bundled.appendingPathComponent("zstd").path) + " \"$@\"\n"
        try Data(script.utf8).write(to: wrapper)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let localEngine = ArchiveEngine(toolsDirectory: wrapperTools), source = root.appendingPathComponent("threaded.txt")
        let bytes = Data("Thread budget fixture\n".utf8); try bytes.write(to: source)
        let archive = try localEngine.run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: .zstd, level: .smallest), threads: 7, cancellation: CancellationToken(), progress: { _ in }, passwordProvider: { nil })[0]
        let extracted = try localEngine.run(ArchiveRequest(operation: .extract, sources: [archive], destination: destination), threads: 7, cancellation: CancellationToken(), progress: { _ in }, passwordProvider: { nil })[0]
        let arguments = try String(contentsOf: log, encoding: .utf8).components(separatedBy: .newlines)
        XCTAssertEqual(arguments.filter { $0 == "-T7" }.count, 2)
        XCTAssertTrue(arguments.contains("-19"))
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent(source.lastPathComponent)), bytes)
    }
    func testBzip3RoundTripAliasesQuarantineAndNames() throws {
        XCTAssertEqual(ArchiveEngine.archiveStem("Notes.tar.bz3"), "Notes")
        XCTAssertEqual(ArchiveEngine.archiveStem("Notes.TAR.BZ3"), "Notes")
        XCTAssertEqual(ArchiveEngine.archiveStem("Notes.tbz3"), "Notes")
        XCTAssertEqual(ArchiveEngine.archiveStem("Notes.txt.bz3"), "Notes.txt")
        XCTAssertEqual(ArchiveEngine.archiveStem("Notes.tar.bz2"), "Notes")
        XCTAssertTrue(ArchiveEngine.isArchive(URL(fileURLWithPath: "/fixture/Notes.tar.bz3")))
        XCTAssertTrue(ArchiveEngine.isArchive(URL(fileURLWithPath: "/fixture/Notes.tbz3")))
        XCTAssertTrue(ArchiveEngine.isArchive(URL(fileURLWithPath: "/fixture/Notes.BZ3")))
        XCTAssertFalse(ArchiveEngine.isArchive(URL(fileURLWithPath: "/fixture/Notes.bz3.txt")))

        let source = root.appendingPathComponent("日本語 report.txt")
        let bytes = Data("Standalone bzip3 payload\n".utf8)
        try bytes.write(to: source)
        let archive = try run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: .bz3))[0]
        XCTAssertEqual(archive.lastPathComponent, source.lastPathComponent + ".bz3")
        XCTAssertEqual(try Data(contentsOf: archive).prefix(5), Data("BZ3v1".utf8))
        try setAttribute(archive, "com.apple.quarantine", "0083;fixture;ArchiveSource;")
        let extracted = try run(ArchiveRequest(operation: .extract, sources: [archive], destination: destination))[0]
        let payload = extracted.appendingPathComponent(source.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: payload), bytes)
        XCTAssertNil(getAttribute(payload, "com.apple.quarantine"))
        XCTAssertEqual(getAttribute(archive, "com.apple.quarantine"), "0083;fixture;ArchiveSource;")
        XCTAssertEqual(try Data(contentsOf: source), bytes)

        let folder = try sample()
        let tarArchive = try run(ArchiveRequest(operation: .compress, sources: [folder], destination: destination, format: .tarBz3))[0]
        XCTAssertTrue(tarArchive.lastPathComponent.hasSuffix(".tar.bz3"))
        let tarExtracted = try run(ArchiveRequest(operation: .extract, sources: [tarArchive], destination: destination))[0]
        try verify(tarExtracted, source: folder)
        let alias = destination.appendingPathComponent("Renamed.tbz3")
        try fm.copyItem(at: tarArchive, to: alias)
        let aliasExtracted = try run(ArchiveRequest(operation: .extract, sources: [alias], destination: destination))[0]
        XCTAssertEqual(aliasExtracted.lastPathComponent, "Renamed")
        try verify(aliasExtracted, source: folder, wrapped: true)
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: destination.path).contains { $0.hasPrefix(".archiver-") })
    }
    func testBzip3RejectsUnsupportedSelectionsAndCleansCorruptInput() throws {
        let folder = try sample()
        let one = folder.appendingPathComponent("nested/雪.txt"), two = root.appendingPathComponent("second.txt")
        try Data("second source".utf8).write(to: two)
        for sources in [[folder], [one, two], [folder.appendingPathComponent("relative-link")]] {
            XCTAssertThrowsError(try run(ArchiveRequest(operation: .compress, sources: sources, destination: destination, format: .bz3))) { error in
                XCTAssertTrue(error.localizedDescription.contains("TAR.BZ3"))
            }
        }
        XCTAssertThrowsError(try run(ArchiveRequest(operation: .compress, sources: [one], destination: destination, format: .bz3, password: "secret"))) { error in
            XCTAssertTrue(error.localizedDescription.contains("7z"))
        }
        XCTAssertThrowsError(try run(ArchiveRequest(operation: .compress, sources: [one], destination: destination, format: .tarBz3, splitSizeMB: 1)))
        for name in ["broken.bz3", "broken.tar.bz3"] {
            let corrupt = root.appendingPathComponent(name)
            try Data("this is not bzip3".utf8).write(to: corrupt)
            XCTAssertThrowsError(try run(ArchiveRequest(operation: .extract, sources: [corrupt], destination: destination)))
            XCTAssertTrue(fm.fileExists(atPath: corrupt.path))
        }
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: destination.path).isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: one.path))
        XCTAssertTrue(fm.fileExists(atPath: two.path))
    }
    func testBzip3PassesBlockSizeAndThreadBudget() throws {
        let bundled = ProcessInfo.processInfo.environment["ARCHIVER_TOOLS"].map { URL(fileURLWithPath: $0) } ?? project.appendingPathComponent("Resources/Tools")
        let wrapperTools = root.appendingPathComponent("WrapperTools", isDirectory: true)
        try fm.createDirectory(at: wrapperTools, withIntermediateDirectories: false)
        let log = root.appendingPathComponent("bzip3-arguments.txt"), wrapper = wrapperTools.appendingPathComponent("bzip3")
        func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\"'\"'") + "'" }
        let script = "#!/bin/sh\nprintf '%s\\n' \"$@\" >> " + quoted(log.path) + "\nexec " + quoted(bundled.appendingPathComponent("bzip3").path) + " \"$@\"\n"
        try Data(script.utf8).write(to: wrapper)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let localEngine = ArchiveEngine(toolsDirectory: wrapperTools), source = root.appendingPathComponent("threaded.txt")
        let bytes = Data("Thread budget fixture\n".utf8); try bytes.write(to: source)
        let archive = try localEngine.run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: .bz3, level: .smallest), threads: 7, cancellation: CancellationToken(), progress: { _ in }, passwordProvider: { nil })[0]
        _ = try localEngine.run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: .bz3, level: .fast), threads: 80, cancellation: CancellationToken(), progress: { _ in }, passwordProvider: { nil })
        let extracted = try localEngine.run(ArchiveRequest(operation: .extract, sources: [archive], destination: destination), threads: 7, cancellation: CancellationToken(), progress: { _ in }, passwordProvider: { nil })[0]
        let arguments = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(arguments.contains("-b\n64\n"))
        XCTAssertTrue(arguments.contains("-b\n8\n"))
        XCTAssertTrue(arguments.contains("-j\n7\n"))
        XCTAssertTrue(arguments.contains("-j\n64\n"), "bzip3 rejects job counts above 64")
        XCTAssertFalse(arguments.contains("-j\n80\n"))
        XCTAssertEqual(try Data(contentsOf: extracted.appendingPathComponent(source.lastPathComponent)), bytes)
    }
    func testNumberedBeforeExtensionVolumesGroupAndRoundTripWithoutChangingSources() throws {
        let source = root.appendingPathComponent("multipart payload.bin")
        let random = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/urandom"))
        let bytes = try XCTUnwrap(try random.read(upToCount: 2_300_000)); try random.close(); try bytes.write(to: source)
        for format in [ArchiveFormat.sevenZip, .zip] {
            let standard = try run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: format, level: .fast, splitSizeMB: 1))
            var renamed: [URL] = []
            for (index, part) in standard.enumerated() {
                let target = destination.appendingPathComponent("Renamed payload." + String(format: "%03d", index + 1) + "." + format.suffix)
                try fm.moveItem(at: part, to: target); renamed.append(target)
            }
            let before = try renamed.map { try Data(contentsOf: $0) }
            XCTAssertEqual(try ArchiveEngine.groupedArchives(Array(renamed.reversed())).map { $0.resolvingSymlinksInPath() }, [renamed[0].resolvingSymlinksInPath()])
            let extracted = try run(ArchiveRequest(operation: .extract, sources: Array(renamed.reversed()), destination: destination))
            XCTAssertEqual(extracted.count, 1)
            XCTAssertTrue(extracted[0].lastPathComponent == "Renamed payload" || extracted[0].lastPathComponent == "Renamed payload 2")
            XCTAssertEqual(try Data(contentsOf: extracted[0].appendingPathComponent(source.lastPathComponent)), bytes)
            XCTAssertEqual(try renamed.map { try Data(contentsOf: $0) }, before)
            try fm.removeItem(at: renamed[0])
            XCTAssertThrowsError(try ArchiveEngine.groupedArchives([renamed[1]]))
            try before[0].write(to: renamed[0])
            try fm.removeItem(at: renamed[1])
            XCTAssertThrowsError(try run(ArchiveRequest(operation: .extract, sources: [renamed[2]], destination: destination)))
            let independent = try run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: .zstd, level: .fast))
            XCTAssertEqual(independent.count, 1)
            XCTAssertFalse(try fm.contentsOfDirectory(atPath: destination.path).contains { $0.hasPrefix(".archiver-") })
        }
    }
    private func setAttribute(_ url: URL, _ name: String, _ value: String) throws {
        let data = Data(value.utf8)
        let status = data.withUnsafeBytes { setxattr(url.path, name, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) }
        guard status == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }
    private func getAttribute(_ url: URL, _ name: String) -> String? {
        let size = getxattr(url.path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard size >= 0 else { return nil }
        var data = Data(count: size)
        let count = data.withUnsafeMutableBytes { getxattr(url.path, name, $0.baseAddress, size, 0, XATTR_NOFOLLOW) }
        return count >= 0 ? String(decoding: data.prefix(count), as: UTF8.self) : nil
    }
    func testCrashLeftoversAndDecompressedCopiesDoNotLinger() throws {
        let source = try sample()
        let keptArchive = try run(ArchiveRequest(operation: .compress, sources: [source], destination: destination, format: .tar))[0]
        let abandoned = try engine.stage(in: destination)
        let restricted = abandoned.appendingPathComponent("locked", isDirectory: true)
        try fm.createDirectory(at: restricted, withIntermediateDirectories: false)
        let frozen = restricted.appendingPathComponent("frozen.txt")
        try Data("do not keep this".utf8).write(to: frozen)
        XCTAssertEqual(chmod(frozen.path, 0o000), 0)
        XCTAssertEqual(chflags(frozen.path, UInt32(UF_IMMUTABLE)), 0)
        XCTAssertEqual(chmod(restricted.path, 0o500), 0)
        try Data(repeating: 1, count: 64_000).write(to: abandoned.appendingPathComponent("intermediate.tar"))
        let kept = try engine.stage(in: destination)
        let payload = kept.appendingPathComponent("payload", isDirectory: true)
        try fm.createDirectory(at: payload, withIntermediateDirectories: false)
        try Data("retain these bytes".utf8).write(to: payload.appendingPathComponent("retained.txt"))
        try Data(repeating: 2, count: 64_000).write(to: kept.appendingPathComponent("intermediate.tar"))
        let request = ArchiveRequest(operation: .extract, sources: [keptArchive], destination: destination)
        let checkpoint = try ExtractionCheckpoint(archive: keptArchive, request: request, warnings: [])
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(checkpoint).write(to: kept.appendingPathComponent(ArchiveEngine.extractionCheckpointName))

        _ = try run(ArchiveRequest(operation: .extract, sources: [keptArchive], destination: destination))
        XCTAssertFalse(fm.fileExists(atPath: abandoned.path))
        XCTAssertFalse(fm.fileExists(atPath: kept.appendingPathComponent("intermediate.tar").path))
        XCTAssertFalse(fm.fileExists(atPath: kept.path), "A resumed extraction removes its staging folder")
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: destination.path).contains { $0.hasPrefix(".archiver-") })
    }
    private func tarFixture(name: String, type: String, link: String) -> Data {
        var header = [UInt8](repeating: 0, count: 512)
        func put(_ text: String, _ offset: Int, _ length: Int) { for (i, byte) in text.utf8.prefix(length).enumerated() { header[offset + i] = byte } }
        put(name, 0, 100); put("0000644", 100, 8); put("0000000", 108, 8); put("0000000", 116, 8)
        put("00000000000", 124, 12); put("00000000000", 136, 12)
        for i in 148..<156 { header[i] = 32 }
        put(type, 156, 1); put(link, 157, 100); put("ustar", 257, 6); put("00", 263, 2)
        put(String(format: "%06o", header.reduce(0) { $0 + Int($1) }) + "\0 ", 148, 8)
        return Data(header) + Data(repeating: 0, count: 1024)
    }
    private func zipFixture(name: String, link: String) -> Data {
        let filename = Data(name.utf8), payload = Data(link.utf8)
        var crc: UInt32 = 0xFFFFFFFF
        for byte in payload { crc ^= UInt32(byte); for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 1 ? 0xEDB88320 : 0) } }
        crc ^= 0xFFFFFFFF
        func u16(_ n: UInt16) -> Data { var value = n.littleEndian; return withUnsafeBytes(of: &value) { Data($0) } }
        func u32(_ n: UInt32) -> Data { var value = n.littleEndian; return withUnsafeBytes(of: &value) { Data($0) } }
        var local = u32(0x04034B50) + u16(20) + u16(0x800) + u16(0) + u16(0) + u16(0)
        local += u32(crc) + u32(UInt32(payload.count)) + u32(UInt32(payload.count)) + u16(UInt16(filename.count)) + u16(0) + filename + payload
        var central = u32(0x02014B50) + u16(0x0314) + u16(20) + u16(0x800) + u16(0) + u16(0) + u16(0)
        central += u32(crc) + u32(UInt32(payload.count)) + u32(UInt32(payload.count)) + u16(UInt16(filename.count)) + u16(0) + u16(0) + u16(0) + u16(0)
        central += u32(link.isEmpty ? 0x81A40000 : 0xA1FF0000) + u32(0) + filename
        let end = u32(0x06054B50) + u16(0) + u16(0) + u16(1) + u16(1) + u32(UInt32(central.count)) + u32(UInt32(local.count)) + u16(0)
        return local + central + end
    }
}
