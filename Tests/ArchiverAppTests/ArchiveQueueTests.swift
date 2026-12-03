import XCTest
import ArchiverCore
@testable import ArchiverApp

final class ArchiveQueueTests: XCTestCase {
    private var directory: URL!
    private var defaults: [String: Any] = [:]
    private let keys = ["concurrentJobs", "extractionDestination", "useAllCores", "trashExtractionOriginals", "trashCompressionOriginals", "encryptFilenames", "extractionFolderMode", "extractNestedArchives"]
    override func setUpWithError() throws {
        XCTAssertTrue(Thread.isMainThread)
        for key in keys {
            defaults[key] = UserDefaults.standard.object(forKey: key)
            UserDefaults.standard.removeObject(forKey: key)
        }
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("archiver-queue-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }
    override func tearDownWithError() throws {
        for key in keys { UserDefaults.standard.set(defaults[key], forKey: key) }
        try FileManager.default.removeItem(at: directory)
    }
    @discardableResult private func waitUntil(_ predicate: () -> Bool, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        let satisfied = predicate()
        XCTAssertTrue(satisfied, "Timed out waiting for a queue transition")
        return satisfied
    }
    private func fakeJob(_ name: String, state: JobState, threads: Int = 1) -> ArchiveJob {
        let job = ArchiveJob(ArchiveRequest(operation: .extract, sources: [directory.appendingPathComponent(name)]))
        job.state = state; job.threads = threads; job.started = Date()
        return job
    }
    private func source() throws -> URL {
        let url = directory.appendingPathComponent("payload.txt")
        try Data("queue fixture\n".utf8).write(to: url)
        return url
    }
    func testPasswordWaitsReleaseSlotsAndResumeWithinOriginalBudget() throws {
        let queue = ArchiveQueue(); queue.useAllCores = false; queue.maxConcurrent = 2
        let a = fakeJob("encrypted-a.zip", state: .running, threads: max(1, queue.cpuCount / 2))
        let b = fakeJob("encrypted-b.zip", state: .running, threads: max(1, queue.cpuCount / 2))
        queue.jobs = [a, b]
        let lock = NSLock(); var returned = Set<UUID>()
        for job in [a, b] {
            DispatchQueue.global().async {
                _ = queue.requestPassword(for: job)
                lock.lock(); returned.insert(job.id); lock.unlock()
            }
        }
        func didReturn(_ job: ArchiveJob) -> Bool { lock.lock(); defer { lock.unlock() }; return returned.contains(job.id) }
        guard waitUntil({ a.state == .awaitingPassword && b.state == .awaitingPassword }) else { return }
        XCTAssertEqual(queue.runningCount, 0); XCTAssertTrue(queue.hasUnfinished)
        let plain = ArchiveJob(ArchiveRequest(operation: .compress, sources: [try source()], destination: directory, format: .tar))
        queue.jobs.append(plain); queue.schedule()
        guard waitUntil({ plain.isFinished }) else { return }
        XCTAssertEqual(plain.state, .completed, plain.error ?? "")
        XCTAssertFalse(plain.outputs.isEmpty)
        guard case .password(let gate) = queue.sheet, let resumed = queue.jobs.first(where: { $0.id == gate.jobID }) else { return XCTFail("Missing password sheet") }
        let originalThreads = resumed.threads
        let blocker = fakeJob("blocker.zip", state: .running, threads: queue.cpuCount)
        queue.jobs.append(blocker); queue.maxConcurrent = 1
        queue.answerPassword(gate, value: "secret")
        XCTAssertEqual(resumed.state, .readyToResume); XCTAssertFalse(didReturn(resumed))
        queue.sheetDismissed()
        XCTAssertEqual(resumed.state, .readyToResume); XCTAssertFalse(didReturn(resumed))
        blocker.state = .completed; queue.schedule()
        guard waitUntil({ didReturn(resumed) }) else { return }
        XCTAssertEqual(resumed.state, .running); XCTAssertEqual(resumed.threads, originalThreads)
        resumed.state = .completed; queue.finished(resumed)
        let other = resumed.id == a.id ? b : a
        queue.cancel(other)
        guard waitUntil({ didReturn(other) }) else { return }
        other.state = .cancelled; queue.finished(other)
        XCTAssertFalse(queue.hasUnfinished)
    }
    func testAnsweredPasswordSheetDismissalDoesNotCancelImmediateReprompt() {
        let queue = ArchiveQueue()
        let job = fakeJob("encrypted.zip", state: .awaitingPassword)
        queue.jobs = [job]
        let first = PasswordGate(job: job)
        queue.sheet = .password(first)
        queue.answerPassword(first, value: "wrong synthetic password")
        XCTAssertTrue(first.isAnswered)
        let next = PasswordGate(job: job)
        job.state = .awaitingPassword
        queue.passwords.append(next)
        queue.showNextSheet()
        XCTAssertNil(queue.sheet, "The fresh prompt waits for the answered sheet to close")
        queue.sheetDismissed()
        guard waitUntil({ if case .password(let gate) = queue.sheet { return gate.id == next.id }; return false }) else { return }
        XCTAssertFalse(job.cancellation.isCancelled)
        XCTAssertEqual(job.state, .awaitingPassword)
        queue.cancel(job); job.state = .cancelled; queue.finished(job)
    }
    func testAllCoresDefaultAllowsMultipleJobsAndPreservesCapturedMode() throws {
        let queue = ArchiveQueue(); queue.maxConcurrent = 2
        XCTAssertTrue(queue.useAllCores)
        let input = try source()
        let first = ArchiveJob(ArchiveRequest(operation: .compress, sources: [input], destination: directory, format: .tar))
        queue.jobs = [first]; queue.schedule()
        XCTAssertEqual(first.state, .running); XCTAssertEqual(first.threads, queue.cpuCount); XCTAssertTrue(first.unrestrictedThreads)
        let second = ArchiveJob(ArchiveRequest(operation: .compress, sources: [input], destination: directory, format: .tar))
        queue.jobs.append(second); queue.schedule()
        XCTAssertEqual(queue.runningCount, 2); XCTAssertEqual(second.threads, queue.cpuCount); XCTAssertTrue(second.unrestrictedThreads)
        queue.useAllCores = false
        XCTAssertTrue(first.unrestrictedThreads); XCTAssertTrue(second.unrestrictedThreads)
        guard waitUntil({ !queue.hasUnfinished }) else { return }
        XCTAssertEqual(first.state, .completed, first.error ?? ""); XCTAssertEqual(second.state, .completed, second.error ?? "")
        XCTAssertNotEqual(first.outputs, second.outputs)
        let blocker = fakeJob("blocker.zip", state: .running, threads: queue.cpuCount)
        let resumed = fakeJob("resume.zip", state: .readyToResume, threads: queue.cpuCount)
        resumed.unrestrictedThreads = true
        let gate = PasswordGate(job: resumed)
        queue.jobs = [blocker, resumed]; queue.readyPasswords = [(gate, "secret")]; queue.schedule()
        XCTAssertEqual(resumed.state, .running); XCTAssertEqual(queue.runningCount, 2)
        XCTAssertEqual(gate.semaphore.wait(timeout: .now() + 1), .success)
        blocker.state = .completed; resumed.state = .completed
    }
    func testSingleFileCodecSelectionRequiresRegularFilesAndOnePerArchive() throws {
        let first = try source(), second = directory.appendingPathComponent("other.txt")
        try Data("other".utf8).write(to: second)
        let queue = ArchiveQueue()
        for format in [ArchiveFormat.zstd, .bz3] {
            XCTAssertNil(ArchiveQueue.compressionValidation(sources: [first], each: false, format: format))
            XCTAssertNil(ArchiveQueue.compressionValidation(sources: [first, second], each: true, format: format))
            XCTAssertNotNil(ArchiveQueue.compressionValidation(sources: [first, second], each: false, format: format))
            XCTAssertNotNil(ArchiveQueue.compressionValidation(sources: [directory], each: true, format: format))
            queue.enqueueCompression(CompressionSetup(sources: [first, second]), each: false, format: format, level: .balanced, destination: directory, password: nil, split: nil)
            XCTAssertTrue(queue.jobs.isEmpty); XCTAssertNotNil(queue.message)
            queue.message = nil
            queue.enqueueCompression(CompressionSetup(sources: [first, second]), each: true, format: format, level: .balanced, destination: directory, password: nil, split: nil)
            let jobs = queue.jobs
            guard waitUntil({ !queue.hasUnfinished }, timeout: 30) else { return }
            XCTAssertTrue(queue.jobs.isEmpty)
            XCTAssertEqual(jobs.count, 2)
            XCTAssertTrue(jobs.allSatisfy { $0.state == .completed }, jobs.compactMap(\.error).joined(separator: "; "))
            XCTAssertTrue(jobs.flatMap(\.outputs).allSatisfy { $0.pathExtension == format.suffix })
        }
    }
    func testCancelAndQuitUnblockAwaitingAndDeferredPasswordGates() {
        let queue = ArchiveQueue()
        let deferred = fakeJob("deferred.zip", state: .readyToResume)
        let deferredGate = PasswordGate(job: deferred)
        queue.jobs = [deferred]; queue.readyPasswords = [(deferredGate, "secret")]
        queue.cancel(deferred)
        XCTAssertEqual(deferredGate.semaphore.wait(timeout: .now() + 1), .success)
        XCTAssertNil(deferredGate.response); XCTAssertTrue(deferred.cancellation.isCancelled)
        let awaiting = fakeJob("awaiting.zip", state: .awaitingPassword)
        let ready = fakeJob("ready.zip", state: .readyToResume)
        let waitingGate = PasswordGate(job: awaiting), readyGate = PasswordGate(job: ready)
        queue.jobs = [awaiting, ready]; queue.passwords = [waitingGate]; queue.readyPasswords = [(readyGate, "secret")]
        queue.cancelAllAndQuit()
        XCTAssertEqual(waitingGate.semaphore.wait(timeout: .now() + 1), .success)
        XCTAssertEqual(readyGate.semaphore.wait(timeout: .now() + 1), .success)
        XCTAssertNil(waitingGate.response); XCTAssertNil(readyGate.response)
        XCTAssertTrue(awaiting.cancellation.isCancelled); XCTAssertTrue(ready.cancellation.isCancelled)
    }
    func testTrashIsOffByDefaultAndRequestOptionsAreCaptured() throws {
        let input = try source()
        var trashCalls = 0
        let queue = ArchiveQueue(trashItem: { url in trashCalls += 1; return url })
        XCTAssertFalse(queue.trashExtractionOriginals)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: "trashCompressionOriginals"))
        queue.enqueueCompression(CompressionSetup(sources: [input]), each: false, format: .tar, level: .balanced, destination: directory, password: nil, split: nil)
        let completed = try XCTUnwrap(queue.jobs.first)
        guard waitUntil({ !queue.hasUnfinished }) else { return }
        XCTAssertTrue(queue.jobs.isEmpty)
        XCTAssertEqual(completed.state, .completed, completed.error ?? "")
        XCTAssertFalse(completed.request.trashOriginals); XCTAssertTrue(completed.request.encryptFilenames)
        XCTAssertTrue(FileManager.default.fileExists(atPath: input.path)); XCTAssertEqual(trashCalls, 0)
        queue.maxConcurrent = 1
        let blocker = fakeJob("blocker.zip", state: .running, threads: queue.cpuCount)
        queue.jobs.append(blocker)
        queue.enqueueCompression(CompressionSetup(sources: [input]), each: false, format: .sevenZip, level: .balanced, destination: directory, password: "secret", split: nil, trashOriginals: true, encryptFilenames: false)
        let captured = try XCTUnwrap(queue.jobs.last)
        XCTAssertEqual(captured.state, .waiting); XCTAssertTrue(captured.request.trashOriginals); XCTAssertFalse(captured.request.encryptFilenames)
        queue.cancel(captured); blocker.state = .completed
        XCTAssertTrue(FileManager.default.fileExists(atPath: input.path)); XCTAssertEqual(trashCalls, 0)
    }
    func testSuccessfulCompressionAndExtractionTrashOnlyCapturedInputs() throws {
        let input = try source()
        let keep = directory.appendingPathComponent("keep.txt"); try Data("keep".utf8).write(to: keep)
        let trash = directory.appendingPathComponent("FakeTrash"); try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
        var moved: [URL] = []
        let queue = ArchiveQueue(trashItem: { url in
            let result = trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: result); moved.append(url); return result
        })
        queue.enqueueCompression(CompressionSetup(sources: [input]), each: false, format: .tar, level: .balanced, destination: directory, password: nil, split: nil, trashOriginals: true)
        let compressed = try XCTUnwrap(queue.jobs.first)
        guard waitUntil({ !queue.hasUnfinished }) else { return }
        XCTAssertTrue(queue.jobs.isEmpty)
        XCTAssertEqual(compressed.state, .completed, compressed.error ?? ""); XCTAssertTrue(compressed.warnings.isEmpty)
        let archive = try XCTUnwrap(compressed.outputs.first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: input.path)); XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
        queue.trashExtractionOriginals = true
        XCTAssertTrue(queue.enqueueExtraction([archive]))
        queue.trashExtractionOriginals = false
        let extracted = try XCTUnwrap(queue.jobs.last)
        XCTAssertTrue(extracted.request.trashOriginals)
        guard waitUntil({ !queue.hasUnfinished }) else { return }
        XCTAssertEqual(extracted.state, .completed, extracted.error ?? ""); XCTAssertTrue(extracted.warnings.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
        let result = try XCTUnwrap(extracted.outputs.first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.appendingPathComponent(input.lastPathComponent).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keep.path))
        XCTAssertEqual(moved, [input, archive])
    }
    func testChecksumFailureOffersExplicitRecoveryAndNeverTrashesArchives() throws {
        let input = try source()
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let engine = ArchiveEngine(toolsDirectory: project.appendingPathComponent("Resources/Tools"))
        let archive = try XCTUnwrap(engine.run(ArchiveRequest(operation: .compress, sources: [input], destination: directory), threads: 1, cancellation: CancellationToken(), progress: { _ in }, passwordProvider: { nil }).first)
        var bytes = try Data(contentsOf: archive)
        let central = try XCTUnwrap(bytes.range(of: Data([0x50, 0x4b, 0x01, 0x02])))
        bytes[14] ^= 1
        bytes[central.lowerBound + 16] ^= 1 // Keep both headers consistent while changing the expected CRC.
        try bytes.write(to: archive)
        var moves = 0
        let queue = ArchiveQueue(trashItem: { url in moves += 1; return url })
        queue.trashExtractionOriginals = true
        XCTAssertTrue(queue.enqueueExtraction([archive]))
        let job = try XCTUnwrap(queue.jobs.first)
        guard waitUntil({ !queue.hasUnfinished }) else { return }
        XCTAssertEqual(job.state, .failed)
        XCTAssertTrue(job.canExtractDamaged)
        XCTAssertEqual(moves, 0)
        queue.extractDamaged(job)
        guard waitUntil({ !queue.hasUnfinished }) else { return }
        XCTAssertEqual(job.state, .completed, job.error ?? "")
        XCTAssertEqual(job.phase, "Recovered · Damaged files")
        XCTAssertFalse(job.canExtractDamaged)
        XCTAssertTrue(job.request.keepDamagedFiles)
        XCTAssertFalse(job.request.trashOriginals)
        XCTAssertTrue(queue.trashExtractionOriginals, "Recovery must not change the saved default")
        XCTAssertFalse(job.warnings.isEmpty)
        XCTAssertEqual(moves, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))
        let output = try XCTUnwrap(job.outputs.first)
        XCTAssertTrue(output.lastPathComponent.hasSuffix(" (Damaged)"))
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent(input.lastPathComponent)), try Data(contentsOf: input))
        XCTAssertTrue(queue.jobs.contains { $0.id == job.id }, "Damaged results remain visible")
    }
    func testFailedAndCancelledJobsNeverTrashOriginals() throws {
        let input = try source()
        let corrupt = directory.appendingPathComponent("corrupt.zip"); try Data("not a zip".utf8).write(to: corrupt)
        var trashCalls = 0
        let queue = ArchiveQueue(trashItem: { url in trashCalls += 1; return url })
        queue.trashExtractionOriginals = true
        XCTAssertTrue(queue.enqueueExtraction([corrupt]))
        guard waitUntil({ !queue.hasUnfinished }) else { return }
        XCTAssertEqual(queue.jobs[0].state, .failed); XCTAssertTrue(FileManager.default.fileExists(atPath: corrupt.path))
        queue.maxConcurrent = 1
        let blocker = fakeJob("blocker.zip", state: .running, threads: queue.cpuCount); queue.jobs.append(blocker)
        queue.enqueueCompression(CompressionSetup(sources: [input]), each: false, format: .tar, level: .balanced, destination: directory, password: nil, split: nil, trashOriginals: true)
        let cancelled = try XCTUnwrap(queue.jobs.last); queue.cancel(cancelled); blocker.state = .completed
        XCTAssertEqual(cancelled.state, .cancelled); XCTAssertTrue(FileManager.default.fileExists(atPath: input.path))
        let missing = ArchiveJob(ArchiveRequest(operation: .compress, sources: [directory.appendingPathComponent("missing.txt")], destination: directory, format: .tar, trashOriginals: true))
        queue.jobs.append(missing); queue.schedule()
        guard waitUntil({ missing.isFinished }) else { return }
        XCTAssertEqual(missing.state, .failed); XCTAssertTrue(missing.outputs.isEmpty); XCTAssertEqual(trashCalls, 0)
    }
    func testTrashFailureWarnsWithoutFailingArchiveAndRejectsLateCancel() throws {
        let input = try source()
        let release = DispatchSemaphore(value: 0)
        let queue = ArchiveQueue(trashItem: { _ in
            _ = release.wait(timeout: .now() + 5)
            throw NSError(domain: "FixtureTrash", code: 1, userInfo: [NSLocalizedDescriptionKey: "Fixture Trash is unavailable"])
        })
        queue.enqueueCompression(CompressionSetup(sources: [input]), each: false, format: .tar, level: .balanced, destination: directory, password: nil, split: nil, trashOriginals: true)
        let job = try XCTUnwrap(queue.jobs.first)
        guard waitUntil({ job.isTrashing }) else { release.signal(); return }
        XCTAssertEqual(job.phase, "Moving originals to Trash"); XCTAssertTrue(queue.hasUnfinished); XCTAssertEqual(job.state, .running)
        queue.cancel(job)
        XCTAssertFalse(job.cancellation.isCancelled)
        release.signal()
        guard waitUntil({ job.isFinished }) else { return }
        XCTAssertEqual(job.state, .completed); XCTAssertNil(job.error); XCTAssertFalse(job.warnings.isEmpty)
        XCTAssertEqual(job.phase, "Complete · Trash incomplete"); XCTAssertFalse(job.isTrashing)
        XCTAssertTrue(FileManager.default.fileExists(atPath: input.path))
        XCTAssertTrue(job.outputs.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        queue.retry(job)
        XCTAssertEqual(queue.jobs.count, 1); XCTAssertEqual(job.state, .completed)
    }
    func testAutoCloseRunsOnceAfterEntireBatchAndTrashFinishAndSheetDismisses() throws {
        let first = try source(), second = directory.appendingPathComponent("second.txt")
        try Data("second".utf8).write(to: second)
        let trash = directory.appendingPathComponent("FakeTrash"); try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
        let release = DispatchSemaphore(value: 0)
        let queue = ArchiveQueue(trashItem: { url in
            guard release.wait(timeout: .now() + 5) == .success else { throw NSError(domain: "FixtureTrash", code: 2) }
            let result = trash.appendingPathComponent(UUID().uuidString + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: result); return result
        })
        var closes = 0; queue.didFinishSuccessfully = { closes += 1 }
        queue.sheetDismissed()
        XCTAssertEqual(closes, 0, "Opening an empty app must not close its window")
        let setup = CompressionSetup(sources: [first, second])
        queue.sheet = .compress(setup)
        queue.enqueueCompression(setup, each: true, format: .tar, level: .balanced, destination: directory, password: nil, split: nil, trashOriginals: true)
        guard waitUntil({ queue.jobs.count == 2 && queue.jobs.allSatisfy(\.isTrashing) }) else { release.signal(); release.signal(); return }
        XCTAssertEqual(closes, 0)
        release.signal()
        guard waitUntil({ queue.jobs.count == 1 }) else { release.signal(); return }
        XCTAssertEqual(closes, 0, "One finished job must not close a still-running batch")
        release.signal()
        guard waitUntil({ !queue.hasUnfinished }) else { return }
        XCTAssertTrue(queue.jobs.isEmpty)
        XCTAssertEqual(closes, 0, "A compression sheet still dismissing must keep the window open")
        queue.sheetDismissed()
        XCTAssertEqual(closes, 1)
        queue.sheetDismissed()
        XCTAssertEqual(closes, 1, "The completed run must close the window only once")
    }
    func testAutoQuitKeepsUnresolvedProblemsUntilDismissed() throws {
        let input = try source()
        let corrupt = directory.appendingPathComponent("corrupt.zip"); try Data("not an archive".utf8).write(to: corrupt)
        let queue = ArchiveQueue(trashItem: { _ in throw NSError(domain: "FixtureTrash", code: 1) })
        var closes = 0; queue.didFinishSuccessfully = { closes += 1 }
        XCTAssertTrue(queue.enqueueExtraction([corrupt]))
        guard waitUntil({ !queue.hasUnfinished }) else { return }
        XCTAssertEqual(queue.jobs[0].state, .failed); XCTAssertEqual(closes, 0)
        queue.maxConcurrent = 1
        let blocker = fakeJob("blocker.zip", state: .running, threads: queue.cpuCount); queue.jobs.append(blocker)
        queue.enqueueCompression(CompressionSetup(sources: [input]), each: false, format: .tar, level: .balanced, destination: directory, password: nil, split: nil)
        let cancelled = try XCTUnwrap(queue.jobs.last); queue.cancel(cancelled)
        blocker.state = .completed; queue.finished(blocker)
        XCTAssertEqual(cancelled.state, .cancelled); XCTAssertEqual(closes, 0)
        queue.enqueueCompression(CompressionSetup(sources: [input]), each: false, format: .tar, level: .balanced, destination: directory, password: nil, split: nil, trashOriginals: true)
        guard waitUntil({ !queue.hasUnfinished }) else { return }
        XCTAssertFalse(try XCTUnwrap(queue.jobs.last).warnings.isEmpty); XCTAssertEqual(closes, 0)
        queue.message = "Fixture pending notice"
        queue.enqueueCompression(CompressionSetup(sources: [input]), each: false, format: .tar, level: .balanced, destination: directory, password: nil, split: nil)
        guard waitUntil({ !queue.hasUnfinished }) else { return }
        XCTAssertEqual(queue.jobs.count, 2, "Only previous failure and warning remain"); XCTAssertEqual(closes, 0, "A pending alert must keep a completed run open")
        queue.message = nil
        XCTAssertEqual(closes, 0, "A later success must not discard unresolved failure or warning rows")
        queue.dismiss(queue.jobs[0])
        XCTAssertEqual(closes, 0)
        queue.dismiss(queue.jobs[0])
        XCTAssertEqual(closes, 1, "Dismissing the last problem finishes the run")
        queue.message = nil
        XCTAssertEqual(closes, 1, "Repeated alert dismissal must not close the run twice")
    }
    func testAutoQuitWaitsForRunningCancellationThenFinishesOnce() throws {
        let input = try source()
        let queue = ArchiveQueue(); queue.maxConcurrent = 1
        let running = fakeJob("synthetic-running.zip", state: .running, threads: queue.cpuCount)
        queue.jobs.append(running)
        var quits = 0; queue.didFinishSuccessfully = { quits += 1 }
        queue.enqueueCompression(CompressionSetup(sources: [input]), each: false, format: .tar, level: .fast, destination: directory, password: nil, split: nil)
        let waiting = try XCTUnwrap(queue.jobs.last)
        queue.cancel(waiting)
        XCTAssertEqual(quits, 0, "The other worker is still running")
        queue.cancel(running)
        XCTAssertEqual(quits, 0, "Cancellation must finish before quitting")
        running.state = .cancelled
        queue.finished(running)
        XCTAssertTrue(queue.jobs.isEmpty)
        XCTAssertEqual(quits, 1)
        queue.sheetDismissed()
        XCTAssertEqual(quits, 1)
    }
    func testAutoQuitWaitsForNativePanelsAndAnySetupTheyOpen() throws {
        let input = try source()
        let queue = ArchiveQueue()
        var quits = 0; queue.didFinishSuccessfully = { quits += 1 }
        queue.beginNativePanel()
        queue.beginNativePanel()
        queue.enqueueCompression(CompressionSetup(sources: [input]), each: false, format: .tar, level: .fast, destination: directory, password: nil, split: nil)
        guard waitUntil({ !queue.hasUnfinished }) else { return }
        XCTAssertEqual(quits, 0)
        queue.endNativePanel()
        XCTAssertEqual(quits, 0, "Another native panel remains open")
        queue.prepareCompression([input])
        queue.endNativePanel()
        XCTAssertEqual(quits, 0, "The file selection opened a setup sheet")
        queue.cancelCompressionSetup()
        XCTAssertEqual(quits, 0, "Wait for the sheet to finish dismissing")
        queue.sheetDismissed()
        XCTAssertEqual(quits, 1)
    }
    func testInvalidInputAndMissingVolumeDoNotBlockValidExtraction() throws {
        let input = try source()
        let outputs = try ArchiveEngine(toolsDirectory: URL(fileURLWithPath: "/Volumes/projects/archiver/Resources/Tools")).run(ArchiveRequest(operation: .compress, sources: [input], destination: directory, format: .tar), threads: 1, cancellation: CancellationToken(), progress: { _ in }, passwordProvider: { nil })
        let archive = try XCTUnwrap(outputs.first)
        let queue = ArchiveQueue(); queue.maxConcurrent = 1
        XCTAssertTrue(queue.enqueueExtraction([directory.appendingPathComponent("missing.zip"), archive, archive]))
        guard waitUntil({ !queue.hasUnfinished }) else { return }
        XCTAssertEqual(queue.jobs.count, 1)
        XCTAssertEqual(queue.jobs.filter { $0.state == .failed }.count, 1)
        let first = directory.appendingPathComponent("broken.7z.001")
        try Data().write(to: first)
        try Data().write(to: directory.appendingPathComponent("broken.7z.003"))
        XCTAssertTrue(queue.enqueueExtraction([first, archive]))
        guard waitUntil({ !queue.hasUnfinished }) else { return }
        XCTAssertEqual(queue.jobs.count, 2)
        XCTAssertTrue(queue.jobs.allSatisfy { $0.state == .failed })
        queue.jobs.forEach { queue.dismiss($0) }
        XCTAssertTrue(queue.jobs.isEmpty)
    }
    func testNewPreferencesAndNamesAreCapturedBeforeWorkStarts() throws {
        let input = try source()
        let queue = ArchiveQueue(); queue.maxConcurrent = 1
        XCTAssertEqual(queue.extractionFolderMode, .named); XCTAssertFalse(queue.extractNestedArchives)
        let blocker = fakeJob("blocker.zip", state: .running, threads: queue.cpuCount)
        queue.jobs = [blocker]
        queue.enqueueCompression(CompressionSetup(sources: [input]), each: false, format: .tar, level: .balanced, destination: directory, password: nil, split: nil, trashOriginals: true, testAfterCreation: false, metadataPolicy: .preserve, outputBaseName: "Custom")
        let compression = try XCTUnwrap(queue.jobs.last)
        XCTAssertTrue(compression.request.testAfterCreation, "Trash requires testing even if a caller disables it")
        XCTAssertEqual(compression.request.metadataPolicy, .preserve); XCTAssertEqual(compression.request.outputBaseName, "Custom")
        let archive = directory.appendingPathComponent("captured.zip"); try Data("synthetic".utf8).write(to: archive)
        queue.extractNestedArchives = true; queue.extractionFolderMode = .smart
        XCTAssertTrue(queue.enqueueExtraction([archive]))
        let extraction = try XCTUnwrap(queue.jobs.last)
        queue.extractNestedArchives = false; queue.extractionFolderMode = .named
        XCTAssertTrue(extraction.request.extractNestedArchives); XCTAssertEqual(extraction.request.extractionFolderMode, .smart)
        queue.cancel(compression); queue.cancel(extraction); blocker.state = .completed; queue.finished(blocker)
        XCTAssertTrue(queue.jobs.isEmpty)
        queue.enqueueCompression(CompressionSetup(sources: [input]), each: false, format: .tar, level: .balanced, destination: directory, password: nil, split: nil, outputBaseName: "../escape")
        XCTAssertTrue(queue.jobs.isEmpty); XCTAssertNotNil(queue.message)
        XCTAssertEqual(ArchiveQueue.defaultCompressionName([input]), "payload.txt")
        XCTAssertEqual(ArchiveQueue.defaultCompressionName([input, directory.appendingPathComponent("other")]), directory.lastPathComponent)
        XCTAssertEqual(ArchiveQueue.defaultCompressionName([input, directory.deletingLastPathComponent().appendingPathComponent("other")]), "Archive")
        for bad in ["", " ", ".", "..", "../escape", "bad:name"] { XCTAssertFalse(ArchiveQueue.validOutputName(bad)) }
    }
    func testNestedSkipReleasesSlotAndDoesNotCancelOuterJob() {
        let queue = ArchiveQueue(); queue.maxConcurrent = 1
        let job = fakeJob("outer.zip", state: .running, threads: queue.cpuCount)
        queue.jobs = [job]
        let done = expectation(description: "Nested password gate returned")
        DispatchQueue.global().async {
            XCTAssertNil(queue.requestPassword(for: job, nestedName: "folder/secret.7z"))
            done.fulfill()
        }
        guard waitUntil({ job.state == .awaitingPassword }) else { return }
        XCTAssertEqual(queue.runningCount, 0)
        guard case .password(let gate) = queue.sheet else { return XCTFail("Missing nested password prompt") }
        XCTAssertTrue(gate.isNested); XCTAssertEqual(gate.name, "folder/secret.7z")
        queue.answerPassword(gate, value: nil)
        wait(for: [done], timeout: 2)
        XCTAssertFalse(job.cancellation.isCancelled); XCTAssertEqual(job.state, .running)
        queue.sheetDismissed()
        job.state = .completed; job.warnings = ["Skipped folder/secret.7z"]
        queue.finished(job)
        XCTAssertEqual(queue.jobs.count, 1)
        queue.dismiss(job); XCTAssertTrue(queue.jobs.isEmpty)
    }
    func testNestedWarningsKeepOriginalAndRemainDismissible() throws {
        let payload = directory.appendingPathComponent("outer-payload")
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false)
        try Data("valid outer content".utf8).write(to: payload.appendingPathComponent("ordinary.txt"))
        try Data("corrupt synthetic nested archive".utf8).write(to: payload.appendingPathComponent("broken.zip"))
        let engine = ArchiveEngine(toolsDirectory: URL(fileURLWithPath: "/Volumes/projects/archiver/Resources/Tools"))
        let archive = try XCTUnwrap(engine.run(ArchiveRequest(operation: .compress, sources: [payload], destination: directory, format: .tar), threads: 1, cancellation: CancellationToken(), progress: { _ in }, passwordProvider: { nil }).first)
        var trashCalls = 0, closes = 0
        let queue = ArchiveQueue(trashItem: { url in trashCalls += 1; return url })
        queue.didFinishSuccessfully = { closes += 1 }
        queue.trashExtractionOriginals = true; queue.extractNestedArchives = true
        XCTAssertTrue(queue.enqueueExtraction([archive]))
        let job = try XCTUnwrap(queue.jobs.first)
        guard waitUntil({ !queue.hasUnfinished }) else { return }
        XCTAssertEqual(job.state, .completed, job.error ?? "")
        XCTAssertFalse(job.warnings.isEmpty); XCTAssertEqual(trashCalls, 0); XCTAssertEqual(closes, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path)); XCTAssertFalse(job.outputs.isEmpty)
        XCTAssertEqual(queue.jobs.count, 1)
        queue.dismiss(job); XCTAssertTrue(queue.jobs.isEmpty)
    }
    func testManualExtractionPreparesSetupWhileImmediateRequestsQueue() throws {
        let archive = directory.appendingPathComponent("synthetic.zip"); try Data("synthetic".utf8).write(to: archive)
        let queue = ArchiveQueue()
        queue.prepareExtraction([archive])
        guard case .extract(let setup) = queue.sheet else { return XCTFail("Manual extraction must show its options") }
        XCTAssertEqual(setup.sources, [archive]); XCTAssertTrue(queue.jobs.isEmpty)
        queue.cancelCompressionSetup(); queue.sheetDismissed()
        let blocker = fakeJob("blocker.zip", state: .running, threads: queue.cpuCount)
        queue.maxConcurrent = 1; queue.jobs = [blocker]
        queue.open([archive]); queue.open([archive])
        XCTAssertEqual(queue.jobs.count, 3, "Repeated Open With/Finder requests append jobs")
        for job in queue.jobs where job.state == .waiting { queue.cancel(job) }
        blocker.state = .completed; queue.finished(blocker)
        XCTAssertTrue(queue.jobs.isEmpty)
    }
}
