import Foundation
import Darwin

public struct PendingExtraction {
    public let workDirectory: URL
    let checkpoint: ExtractionCheckpoint
    var payload: URL { workDirectory.appendingPathComponent("payload", isDirectory: true) }
}

public struct ExtractionFinalizationError: LocalizedError {
    public let pending: PendingExtraction
    let reason: String
    public var errorDescription: String? {
        reason + "\nExtracted files were kept at \(pending.workDirectory.path). Retry will finish cleanup without unpacking again."
    }
}

struct ExtractionCheckpoint: Codable {
    let archivePath: String
    let sourceIdentity: String
    let outputBaseName: String?
    let folderMode: ExtractionFolderMode
    let nested: Bool
    let damaged: Bool
    var warnings: [String]

    init(archive: URL, request: ArchiveRequest, warnings: [String]) throws {
        archivePath = archive.standardizedFileURL.path
        sourceIdentity = try Self.identity(archive)
        outputBaseName = request.outputBaseName; folderMode = request.extractionFolderMode
        nested = request.extractNestedArchives; damaged = request.keepDamagedFiles
        self.warnings = warnings
    }

    static func identity(_ archive: URL) throws -> String {
        var info = stat()
        guard stat(archive.path, &info) == 0 else { throw ArchiveEngineError.invalid("The original archive is missing: \(archive.lastPathComponent)") }
        return "\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
    }

    func matchesSource(_ archive: URL) throws -> Bool {
        let current = try Self.identity(archive).split(separator: ":")
        let saved = sourceIdentity.split(separator: ":")
        // Reading an archive can coincide with download/Finder metadata updates.
        // Keep the stored change time for diagnostics, but compare identity, size
        // and modification time, just as extraction's original cleanup does.
        return saved.count == current.count && saved.dropLast(2).elementsEqual(current.dropLast(2))
    }

    func matches(_ archive: URL, request: ArchiveRequest) throws -> Bool {
        guard archivePath == archive.standardizedFileURL.path else { return false }
        return try matchesSource(archive) &&
            outputBaseName == request.outputBaseName && folderMode == request.extractionFolderMode &&
            nested == request.extractNestedArchives && damaged == request.keepDamagedFiles
    }
}

extension ArchiveEngine {
    static let extractionCheckpointName = "extraction-ready.json"

    /// Drop decompressed copies and staging folders that no running job still owns.
    /// A saved extraction keeps its payload. Crash leftovers, and the unpacked tar, do not.
    func reclaimStagingDirectories(in destination: URL) {
        guard let entries = try? fm.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil) else { return }
        for work in entries where work.lastPathComponent.hasPrefix(".archiver-") {
            var info = stat()
            guard lstat(work.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { continue }
            let userFlags = UInt32(UF_IMMUTABLE | UF_APPEND)
            if info.st_flags & userFlags != 0 { _ = lchflags(work.path, info.st_flags & ~userFlags) }
            if info.st_mode & 0o200 == 0 { _ = lchmod(work.path, (info.st_mode | 0o700) & 0o7777) }
            let lockPath = work.appendingPathComponent("finalization.lock")
            let fd = open(lockPath.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if fd < 0 { continue }
            let available = flock(fd, LOCK_EX | LOCK_NB) == 0
            if !available { close(fd); continue }
            let receipt = work.appendingPathComponent(Self.extractionCheckpointName)
            let resumable = lstat(receipt.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid() && info.st_size <= 8 * 1024 * 1024
                && (try? Data(contentsOf: receipt)).flatMap { try? JSONDecoder().decode(ExtractionCheckpoint.self, from: $0) } != nil
                && lstat(work.appendingPathComponent("payload").path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            discardDecompressedInputs(in: work)
            _ = flock(fd, LOCK_UN)
            close(fd)
            if !resumable { removeStagingDirectory(work) }
        }
    }

    func discardDecompressedInputs(in work: URL) {
        for name in ["intermediate.tar", "input-volumes"] {
            removeStagingDirectory(work.appendingPathComponent(name))
        }
    }

    /// Delete a staging tree even when extracted modes or flags refuse a plain remove.
    /// Symlinks are removed as links and are not followed.
    func removeStagingDirectory(_ root: URL) {
        var info = stat()
        guard lstat(root.path, &info) == 0 else { return }
        makeStagingDeletable(root)
        try? fm.removeItem(at: root)
    }

    private func makeStagingDeletable(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return }
        let userFlags = UInt32(UF_IMMUTABLE | UF_APPEND)
        if info.st_flags & userFlags != 0 { _ = lchflags(url.path, info.st_flags & ~userFlags) }
        let kind = info.st_mode & mode_t(S_IFMT)
        if kind == S_IFDIR {
            if info.st_mode & 0o700 != 0o700 { _ = lchmod(url.path, (info.st_mode | 0o700) & 0o7777) }
            if let children = try? archiveDirectoryChildren(url) {
                for child in children { makeStagingDeletable(child) }
            }
        } else if kind != S_IFLNK && info.st_mode & S_IWUSR == 0 {
            _ = lchmod(url.path, (info.st_mode | S_IWUSR) & 0o7777)
        }
    }

    func holdStagingLock(_ work: URL) throws -> Int32 {
        let fd = open(work.appendingPathComponent("finalization.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ArchiveEngineError.process("Could not protect the extraction workspace.") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw ArchiveEngineError.process("This extraction workspace is already in use.")
        }
        return fd
    }

    func pendingExtraction(for archive: URL, destination: URL, request: ArchiveRequest) throws -> PendingExtraction? {
        for work in try fm.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) where work.lastPathComponent.hasPrefix(".archiver-") {
            var info = stat()
            guard lstat(work.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { continue }
            let receipt = work.appendingPathComponent(Self.extractionCheckpointName)
            guard lstat(receipt.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_size <= 8 * 1024 * 1024,
                  let data = try? Data(contentsOf: receipt), let checkpoint = try? JSONDecoder().decode(ExtractionCheckpoint.self, from: data),
                  try checkpoint.matches(archive, request: request) else { continue }
            let pending = PendingExtraction(workDirectory: work, checkpoint: checkpoint)
            guard lstat(pending.payload.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
            let lock = open(work.appendingPathComponent("finalization.lock").path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            if lock >= 0 {
                let available = flock(lock, LOCK_EX | LOCK_NB) == 0
                if available { _ = flock(lock, LOCK_UN) }
                close(lock)
                if !available { continue }
            }
            return pending
        }
        return nil
    }

    /// Retrying this phase never invokes an archive tool or removes the retained payload on failure.
    public func resumeExtraction(_ pending: PendingExtraction, cancellation: CancellationToken,
                                 progress: @escaping (EngineProgress) -> Void, lockHeld: Bool = false) throws -> ArchiveResult {
        do {
            try check(cancellation)
            let archive = URL(fileURLWithPath: pending.checkpoint.archivePath)
            let lockPath = pending.workDirectory.appendingPathComponent("finalization.lock")
            let fd = lockHeld ? -1 : open(lockPath.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if !lockHeld {
                guard fd >= 0 else { throw ArchiveEngineError.process("Could not open the retained extraction for cleanup.") }
                guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                    close(fd)
                    throw ArchiveEngineError.process("This extraction is already finishing in another job.")
                }
            }
            defer { if fd >= 0 { _ = flock(fd, LOCK_UN); close(fd) } }
            // Save only local state, never passwords. A failed save also leaves the payload intact.
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(pending.checkpoint).write(to: pending.workDirectory.appendingPathComponent(Self.extractionCheckpointName), options: .atomic)
            guard try pending.checkpoint.matchesSource(archive) else {
                throw ArchiveEngineError.invalid("The original archive changed after unpacking. The extracted files were retained.")
            }
            progress(EngineProgress(phase: "Removing quarantine"))
            try validateAndScrub(pending.payload, cancellation: cancellation)
            let checkpoint = pending.checkpoint
            let name = checkpoint.damaged ? (checkpoint.outputBaseName ?? Self.archiveStem(archive.lastPathComponent)) + " (Damaged)" : checkpoint.outputBaseName
            let output = try publishExtraction(pending.payload, archive: archive, destination: pending.workDirectory.deletingLastPathComponent(), preferredName: name,
                                               mode: checkpoint.damaged ? .named : checkpoint.folderMode, cancellation: cancellation)
            removeStagingDirectory(pending.workDirectory)
            progress(EngineProgress(phase: "Completed", fraction: 1, completedBytes: measureBytes(output)))
            return ArchiveResult(outputs: [output], warnings: checkpoint.warnings)
        } catch {
            throw ExtractionFinalizationError(pending: pending, reason: error.localizedDescription)
        }
    }
}
