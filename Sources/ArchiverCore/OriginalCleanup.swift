import Foundation
import Darwin

/// A pre-operation snapshot of the exact originals eligible for reversible cleanup.
public struct OriginalCleanupPlan {
    private let candidates: [Candidate]
    private let ignoreDirectoryChangeTime: Bool
    private let ignoreFileChangeTime: Bool
    private init(candidates: [Candidate], ignoreDirectoryChangeTime: Bool = false, ignoreFileChangeTime: Bool = false) { self.candidates = candidates; self.ignoreDirectoryChangeTime = ignoreDirectoryChangeTime; self.ignoreFileChangeTime = ignoreFileChangeTime }

    public static func capture(for request: ArchiveRequest) throws -> OriginalCleanupPlan {
        guard request.trashOriginals && !request.keepDamagedFiles else { return OriginalCleanupPlan(candidates: []) }
        var sources: [URL] = []
        if request.operation == .compress { sources = request.sources }
        else {
            for first in try ArchiveEngine.groupedArchives(request.sources) { sources += try multipartSet(first) }
        }
        var unique: [URL] = []
        var directories = Set<String>()
        for source in sources.map({ canonical($0) }).sorted(by: { $0.path.count < $1.path.count }) {
            guard source.isFileURL, source.path != "/", source.resolvingSymlinksInPath().path != "/" else {
                throw ArchiveEngineError.invalid("The filesystem root cannot be moved to Trash.")
            }
            if unique.contains(where: { $0.path == source.path }) || directories.contains(where: { contains(source.path, in: $0) }) { continue }
            let info = try Fingerprint.read(source)
            unique.append(source)
            if info.kind == S_IFDIR { directories.insert(source.path) }
        }
        return OriginalCleanupPlan(candidates: try unique.map { Candidate(url: $0, snapshot: try snapshot($0)) }, ignoreDirectoryChangeTime: request.operation == .compress && request.metadataPolicy == .cleanSharing, ignoreFileChangeTime: request.operation == .extract)
    }

    /// Call only after successful publication. Failures preserve the finished outputs.
    public func moveToTrash(protecting outputs: [URL], using trash: ((URL) throws -> URL)? = nil) -> [String] {
        let move = trash ?? Self.nativeTrash
        let protected = outputs.map { (Self.canonical($0).path, $0.resolvingSymlinksInPath().standardizedFileURL.path) }
        var warnings: [String] = []
        for candidate in candidates {
            let name = candidate.url.lastPathComponent
            let path = candidate.url.path, resolved = candidate.url.resolvingSymlinksInPath().path
            if path == "/" || resolved == "/" || protected.contains(where: { Self.contains($0.0, in: path) || Self.contains($0.1, in: resolved) }) {
                warnings.append("Kept \(name): it contains or is a finished output.")
                continue
            }
            do {
                let current = try Self.snapshot(candidate.url)
                if let difference = Self.firstDifference(from: candidate.snapshot, to: current, rootName: name, ignoreDirectoryChangeTime: ignoreDirectoryChangeTime, ignoreFileChangeTime: ignoreFileChangeTime) {
                    warnings.append("Kept \(name): the original changed during the operation (\(difference)).")
                    continue
                }
                _ = try move(candidate.url)
            } catch {
                warnings.append("Could not move \(name) to Trash: \(error.localizedDescription)")
            }
        }
        return warnings
    }

    private static func nativeTrash(_ url: URL) throws -> URL {
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        guard let result else { throw ArchiveEngineError.process("macOS did not return a Trash location.") }
        return result as URL
    }

    private static func canonical(_ url: URL) -> URL {
        guard url.isFileURL else { return url }
        return url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).standardizedFileURL
    }
    private static func contains(_ path: String, in parent: String) -> Bool { path == parent || parent == "/" || path.hasPrefix(parent + "/") }

    private static func multipartSet(_ first: URL) throws -> [URL] {
        let name = first.lastPathComponent
        let escaped = NSRegularExpression.escapedPattern(for:)
        let pattern: String?
        if let range = name.range(of: #"\.part\d+\.rar$"#, options: [.regularExpression, .caseInsensitive]) {
            pattern = "^" + escaped(String(name[..<range.lowerBound])) + #"\.part\d+\.rar$"#
        } else if name.range(of: #"\.(7z|zip)\.\d{3,}$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            pattern = "^" + escaped(first.deletingPathExtension().lastPathComponent) + #"\.\d{3,}$"#
        } else if let range = name.range(of: #"\.\d{3,}\.(7z|zip)$"#, options: [.regularExpression, .caseInsensitive]) {
            pattern = "^" + escaped(String(name[..<range.lowerBound])) + #"\.\d{3,}\."# + escaped(first.pathExtension) + "$"
        } else if first.pathExtension.lowercased() == "rar" {
            pattern = "^" + escaped(first.deletingPathExtension().lastPathComponent) + #"\.(rar|r\d{2,})$"#
        } else if first.pathExtension.lowercased() == "zip" {
            pattern = "^" + escaped(first.deletingPathExtension().lastPathComponent) + #"\.(zip|z\d{2,})$"#
        } else { pattern = nil }
        guard let pattern else { return [first] }
        return try FileManager.default.contentsOfDirectory(at: first.deletingLastPathComponent(), includingPropertiesForKeys: nil).filter {
            $0.lastPathComponent.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }.sorted { $0.path < $1.path }
    }

    private static func snapshot(_ root: URL) throws -> [String: Fingerprint] {
        var result: [String: Fingerprint] = [:]
        func visit(_ url: URL, relative: String) throws {
            let before = try Fingerprint.read(url)
            result[relative] = before
            if before.kind == S_IFDIR {
                for child in try archiveDirectoryChildren(url) {
                    try visit(child, relative: relative.isEmpty ? child.lastPathComponent : relative + "/" + child.lastPathComponent)
                }
                guard try Fingerprint.read(url) == before else { throw ArchiveEngineError.invalid("The original folder changed while it was being checked: \(root.lastPathComponent)") }
            }
        }
        try visit(root, relative: "")
        return result
    }

    private static func firstDifference(from before: [String: Fingerprint], to after: [String: Fingerprint], rootName: String, ignoreDirectoryChangeTime: Bool, ignoreFileChangeTime: Bool) -> String? {
        // Report membership and individual files before their parent folder's timestamps.
        for path in Set(after.keys).subtracting(before.keys).sorted() {
            return "\(path.isEmpty ? rootName : path): item added"
        }
        for path in Set(before.keys).subtracting(after.keys).sorted() {
            return "\(path.isEmpty ? rootName : path): item removed"
        }
        let paths = before.keys.sorted {
            let leftIsDirectory = before[$0]?.kind == S_IFDIR
            let rightIsDirectory = before[$1]?.kind == S_IFDIR
            return leftIsDirectory != rightIsDirectory ? !leftIsDirectory : $0 < $1
        }
        for path in paths {
            guard let original = before[path], let current = after[path], original != current else { continue }
            var fields: [String] = []
            if original.device != current.device || original.inode != current.inode { fields.append("item replaced") }
            if original.kind != current.kind { fields.append("file type") }
            if original.size != current.size { fields.append("size") }
            if original.modifiedSeconds != current.modifiedSeconds || original.modifiedNanoseconds != current.modifiedNanoseconds { fields.append("modification time") }
            if original.mode != current.mode { fields.append("permissions") }
            if original.owner != current.owner || original.group != current.group { fields.append("ownership") }
            if original.flags != current.flags { fields.append("file flags") }
            let directoryMetadataExcluded = ignoreDirectoryChangeTime && original.kind == S_IFDIR && current.kind == S_IFDIR
            let fileChangeTimeExcluded = ignoreFileChangeTime && original.kind == S_IFREG && current.kind == S_IFREG
            if !directoryMetadataExcluded && !fileChangeTimeExcluded && (original.changedSeconds != current.changedSeconds || original.changedNanoseconds != current.changedNanoseconds) { fields.append("filesystem change time (content or metadata)") }
            if fields.isEmpty { continue }
            return "\(path.isEmpty ? rootName : path): \(fields.joined(separator: ", "))"
        }
        return nil
    }

    private struct Candidate { let url: URL; let snapshot: [String: Fingerprint] }
    private struct Fingerprint: Equatable {
        let device: Int64, inode: UInt64, kind: mode_t, mode: mode_t, size: Int64
        let modifiedSeconds: Int, modifiedNanoseconds: Int, changedSeconds: Int, changedNanoseconds: Int
        let owner: uid_t, group: gid_t, flags: UInt32
        static func read(_ url: URL) throws -> Fingerprint {
            var value = stat()
            guard lstat(url.path, &value) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path]) }
            return Fingerprint(device: Int64(value.st_dev), inode: UInt64(value.st_ino), kind: value.st_mode & mode_t(S_IFMT), mode: value.st_mode, size: Int64(value.st_size), modifiedSeconds: value.st_mtimespec.tv_sec, modifiedNanoseconds: value.st_mtimespec.tv_nsec, changedSeconds: value.st_ctimespec.tv_sec, changedNanoseconds: value.st_ctimespec.tv_nsec, owner: value.st_uid, group: value.st_gid, flags: value.st_flags)
        }
    }
}
