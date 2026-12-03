import Foundation
import Darwin

extension ArchiveEngine {
    /// Every expansion, including embedded archives, stays private until the outer result is ready.
    func extractArchive(_ archive: URL, destination: URL, request: ArchiveRequest, threads: Int,
                        cancellation: CancellationToken, progress: @escaping (EngineProgress) -> Void,
                        passwordProvider: @escaping () -> String?, nestedPasswordProvider: ((String) -> String?)?) throws -> ArchiveResult {
        let files = FileManager.default
        if let pending = try pendingExtraction(for: archive, destination: destination, request: request) {
            return try resumeExtraction(pending, cancellation: cancellation, progress: progress)
        }
        let work = try stage(in: destination).resolvingSymlinksInPath()
        var keepWork = false
        defer { if !keepWork { removeStagingDirectory(work) } }
        let lock = try holdStagingLock(work)
        defer { close(lock) }
        let payload = work.appendingPathComponent("payload", isDirectory: true)
        try files.createDirectory(at: payload, withIntermediateDirectories: false)
        var checkpoint = try ExtractionCheckpoint(archive: archive, request: request, warnings: [])
        try unpackArchive(archive, into: payload, work: work, password: request.password, threads: threads,
                          keepDamagedFiles: request.keepDamagedFiles,
                          cancellation: cancellation, progress: progress, passwordProvider: passwordProvider)
        let state = NestedExpansionState()
        if request.keepDamagedFiles {
            state.warnings.append("Damaged files were kept without passing checksum verification. They may be incomplete or unusable. Original archives were kept.")
        }
        if request.extractNestedArchives && !request.keepDamagedFiles {
            try expandEmbeddedArchives(in: payload, outerRoot: payload, work: work, depth: 0, request: request,
                                       threads: threads, cancellation: cancellation, progress: progress,
                                       passwordProvider: passwordProvider, nestedPasswordProvider: nestedPasswordProvider, state: state)
        }
        discardDecompressedInputs(in: work)
        checkpoint.warnings = state.warnings
        keepWork = true
        let pending = PendingExtraction(workDirectory: work, checkpoint: checkpoint)
        return try resumeExtraction(pending, cancellation: cancellation, progress: progress, lockHeld: true)
    }

    private func unpackArchive(_ archive: URL, into output: URL, work: URL, password: String?, threads: Int,
                               keepDamagedFiles: Bool = false,
                               cancellation: CancellationToken, progress: @escaping (EngineProgress) -> Void,
                               passwordProvider: @escaping () -> String?) throws {
        let cache = PasswordCache(initial: password, provider: passwordProvider)
        var input = try normalizedMultipartInput(archive, work: work, cancellation: cancellation, progress: progress)
        let name = archive.lastPathComponent.lowercased()
        let tarZstd = name.hasSuffix(".tar.zst") || name.hasSuffix(".tar.zstd") || name.hasSuffix(".tzst")
        let standaloneZstd = !tarZstd && (name.hasSuffix(".zst") || name.hasSuffix(".zstd"))
        let tarBz3 = name.hasSuffix(".tar.bz3") || name.hasSuffix(".tbz3")
        let standaloneBz3 = !tarBz3 && name.hasSuffix(".bz3")
        if tarZstd {
            input = work.appendingPathComponent("intermediate.tar")
            _ = try execute(tool("zstd"), ["-d", "-T\(threads)", "-o", input.path, "--", archive.path], cwd: work,
                            cancellation: cancellation, phase: "Reading archive", progress: progress, password: nil, monitor: input)
        }
        if tarBz3 {
            input = work.appendingPathComponent("intermediate.tar")
            try streamToolOutput(tool("bzip3"), Self.bzip3Arguments(mode: "-d", level: nil, threads: threads) + ["--", archive.path], to: input, cwd: work, cancellation: cancellation, phase: "Reading archive", progress: progress)
        }
        if standaloneZstd {
            let stem = archive.deletingPathExtension().lastPathComponent
            let name = stem.isEmpty || stem == "." || stem == ".." ? "Extracted File" : stem
            let file = output.appendingPathComponent(name)
            _ = try execute(tool("zstd"), ["-d", "-T\(threads)", "-o", file.path, "--", archive.path], cwd: work,
                            cancellation: cancellation, phase: "Extracting", progress: progress, password: nil, monitor: file)
        } else if standaloneBz3 {
            let stem = archive.deletingPathExtension().lastPathComponent
            let name = stem.isEmpty || stem == "." || stem == ".." ? "Extracted File" : stem
            let file = output.appendingPathComponent(name)
            try streamToolOutput(tool("bzip3"), Self.bzip3Arguments(mode: "-d", level: nil, threads: threads) + ["--", archive.path], to: file, cwd: work, cancellation: cancellation, phase: "Extracting", progress: progress)
        } else {
            let tar = input.pathExtension.lowercased() == "tar" || [".tar.gz", ".tgz", ".tar.bz2", ".tbz2", ".tbz", ".tar.xz", ".txz", ".tar.lzma"].contains { input.lastPathComponent.lowercased().hasSuffix($0) }
            progress(EngineProgress(phase: "Checking archive"))
            _ = try retryArchivePassword(cache, cancellation: cancellation, progress: progress) {
                try execute(tool("7zz"), ["l", "-slt", "-sccUTF-8", "--", input.path], cwd: work,
                            cancellation: cancellation, phase: "Checking archive", progress: progress,
                            password: cache, listingValidator: ArchiveListingValidator(engine: self, preserveExternalSymbolicLinks: tar))
            }
            if tar {
                // bsdtar preserves link text, but its default secure-symlink checks reject
                // writes through directory links. Do not pass -P (which disables them).
                _ = try execute(URL(fileURLWithPath: "/usr/bin/tar"), ["-x", "--no-same-owner", "-f", input.path, "-C", output.path], cwd: work,
                                cancellation: cancellation, phase: "Extracting", progress: progress, password: nil, monitor: output)
            } else {
                do {
                    _ = try retryArchivePassword(cache, cancellation: cancellation, progress: progress, discardPartialOutput: {
                        try FileManager.default.removeItem(at: output)
                        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
                    }) {
                        try execute(tool("7zz"), ["x", "-mmt=\(threads)", "-bsp1", "-sccUTF-8", "-y", "-o" + output.path, "--", input.path], cwd: work,
                                    cancellation: cancellation, phase: "Extracting", progress: progress, password: cache, monitor: output)
                    }
                } catch ArchiveEngineError.checksum where keepDamagedFiles {
                    // 7-Zip retains the bytes it extracted on CRC failure. Other failures remain fatal.
                    guard !(try archiveDirectoryChildren(output)).isEmpty else {
                        throw ArchiveEngineError.process("No files could be recovered from this archive.")
                    }
                }
            }
        }
        try check(cancellation)
        discardDecompressedInputs(in: work)
    }

    private func retryArchivePassword<T>(_ cache: PasswordCache, cancellation: CancellationToken,
                                         progress: @escaping (EngineProgress) -> Void,
                                         discardPartialOutput: (() throws -> Void)? = nil,
                                         attempt: () throws -> T) throws -> T {
        while true {
            try check(cancellation)
            do { return try attempt() }
            catch is ArchivePasswordRejected {
                try check(cancellation)
                try discardPartialOutput?()
                cache.forget()
                progress(EngineProgress(phase: "Incorrect password · try again"))
            }
        }
    }

    private func expandEmbeddedArchives(in root: URL, outerRoot: URL, work: URL, depth: Int, request: ArchiveRequest,
                                        threads: Int, cancellation: CancellationToken, progress: @escaping (EngineProgress) -> Void,
                                        passwordProvider: @escaping () -> String?, nestedPasswordProvider: ((String) -> String?)?,
                                        state: NestedExpansionState, contextPrefix: String = "") throws {
        // Take a snapshot before expanding anything, so new outputs are visited only by their own recursion.
        let archives = try embeddedArchiveCandidates(root, cancellation: cancellation)
        var handled = Set<String>()
        for candidate in archives {
            try check(cancellation)
            let selection: Result<URL, Error> = Result {
                guard let first = try Self.groupedArchives([candidate]).first else {
                    throw ArchiveEngineError.invalid("The archive volumes are missing: \(candidate.lastPathComponent)")
                }
                return first
            }
            guard handled.insert(embeddedSetKey(candidate, canonicalFirst: try? selection.get())).inserted else { continue }
            let relative = contextPrefix + String(candidate.path.dropFirst(outerRoot.path.count + 1))
            guard depth < 16 else {
                if !state.depthWarning { state.warnings.append("Nested extraction stopped at 16 levels. Remaining archives were kept."); state.depthWarning = true }
                continue
            }
            guard state.count < 1000 else {
                if !state.countWarning { state.warnings.append("Nested extraction stopped after 1,000 archive sets. Remaining archives were kept."); state.countWarning = true }
                continue
            }
            state.count += 1
            var childWork: URL?
            do {
                let archive = try selection.get()
                let temporary = try stage(in: work)
                childWork = temporary
                let payload = temporary.appendingPathComponent("payload", isDirectory: true)
                try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false)
                let childProgress: (EngineProgress) -> Void = { event in
                    var event = event
                    event.phase = "\(event.phase) · \(relative)"
                    progress(event)
                }
                childProgress(EngineProgress(phase: "Extracting nested archive"))
                let provider: () -> String? = { nestedPasswordProvider?(relative) ?? (nestedPasswordProvider == nil ? passwordProvider() : nil) }
                try unpackArchive(archive, into: payload, work: temporary, password: nil, threads: threads,
                                  cancellation: cancellation, progress: childProgress, passwordProvider: provider)
                try expandEmbeddedArchives(in: payload, outerRoot: payload, work: work, depth: depth + 1, request: request,
                                           threads: threads, cancellation: cancellation, progress: progress,
                                           passwordProvider: passwordProvider, nestedPasswordProvider: nestedPasswordProvider, state: state, contextPrefix: relative + "/")
                try validateAndScrub(payload, cancellation: cancellation)
                _ = try publishExtraction(payload, archive: archive, destination: archive.deletingLastPathComponent(), preferredName: nil,
                                          mode: request.extractionFolderMode, cancellation: cancellation)
                removeStagingDirectory(temporary)
            } catch {
                if let childWork { removeStagingDirectory(childWork) }
                try check(cancellation)
                let reason: String
                if case ArchiveEngineError.cancelled = error { reason = "password entry was skipped" }
                else { reason = error.localizedDescription }
                state.warnings.append("Kept \(relative): nested extraction did not finish (\(reason)).")
            }
        }
    }

    private func embeddedArchiveCandidates(_ root: URL, cancellation: CancellationToken) throws -> [URL] {
        var result: [URL] = []
        for child in try archiveTreeEntries(root, cancellation: cancellation) {
            try check(cancellation)
            var info = stat()
            guard lstat(child.path, &info) == 0 else { throw ArchiveEngineError.process("Could not inspect an extracted entry: \(child.lastPathComponent)") }
            let kind = info.st_mode & mode_t(S_IFMT)
            if kind == S_IFREG && Self.isArchive(child) { result.append(child.resolvingSymlinksInPath()) }
        }
        return result.sorted { $0.path < $1.path }
    }

    func embeddedSetKey(_ url: URL, canonicalFirst: URL? = nil) -> String {
        if let canonicalFirst { return "archive:" + canonicalFirst.standardizedFileURL.path }
        var name = url.lastPathComponent
        if let range = name.range(of: #"\.part\d+\.rar$"#, options: [.regularExpression, .caseInsensitive]) { name.replaceSubrange(range, with: ".part*.rar") }
        else if let range = name.range(of: #"\.(7z|zip)\.\d{3,}$"#, options: [.regularExpression, .caseInsensitive]) {
            let extensionName = String(name[range]).lowercased().split(separator: ".")[0]
            name.replaceSubrange(range, with: "." + extensionName + ".volumes")
        } else if let range = name.range(of: #"\.\d{3,}\.(7z|zip)$"#, options: [.regularExpression, .caseInsensitive]) {
            name.replaceSubrange(range, with: ".prefix-volumes." + url.pathExtension.lowercased())
        } else if let range = name.range(of: #"\.[rz]\d{2,}$"#, options: [.regularExpression, .caseInsensitive]) {
            let suffix = name[range].lowercased().hasPrefix(".r") ? ".rar" : ".zip"
            name.replaceSubrange(range, with: suffix)
        }
        return "missing:" + url.deletingLastPathComponent().path + "/" + name
    }

    func publishExtraction(_ payload: URL, archive: URL, destination: URL, preferredName: String?,
                                    mode: ExtractionFolderMode, cancellation: CancellationToken) throws -> URL {
        var selected = payload
        var desired = preferredName ?? Self.archiveStem(archive.lastPathComponent)
        if mode == .smart {
            let children = try archiveDirectoryChildren(payload)
            if children.count == 1, try canPromoteExtraction(children[0], cancellation: cancellation) {
                selected = children[0]
                desired = selected.lastPathComponent
            }
        }
        // Reuse same-named folders instead of adding another wrapper. Each promotion must
        // preserve relative links and every entry, including hidden files.
        while true {
            try check(cancellation)
            var info = stat()
            guard lstat(selected.path, &info) == 0 else { throw ArchiveEngineError.process("The extracted output is missing.") }
            guard info.st_mode & mode_t(S_IFMT) == S_IFDIR else { break }
            let children = try archiveDirectoryChildren(selected)
            guard children.count == 1, children[0].lastPathComponent == desired else { break }
            guard lstat(children[0].path, &info) == 0 else { throw ArchiveEngineError.process("The extracted folder is missing.") }
            guard info.st_mode & mode_t(S_IFMT) == S_IFDIR,
                  try canPromoteExtraction(children[0], cancellation: cancellation) else { break }
            selected = children[0]
        }
        // Publish's output.<suffix> convention inserts collision numbers before a file extension.
        var info = stat()
        guard lstat(selected.path, &info) == 0 else { throw ArchiveEngineError.process("The extracted output is missing.") }
        if info.st_mode & mode_t(S_IFMT) == S_IFREG {
            let suffix = selected.pathExtension
            let alias = payload.deletingLastPathComponent().appendingPathComponent(suffix.isEmpty ? "output" : "output." + suffix)
            try FileManager.default.moveItem(at: selected, to: alias)
            selected = alias
        }
        return try publish([selected], outputPrefix: selected.lastPathComponent, desiredPrefix: desired, destination: destination, cancellation: cancellation)[0]
    }

    private func canPromoteExtraction(_ candidate: URL, cancellation: CancellationToken) throws -> Bool {
        var info = stat()
        guard lstat(candidate.path, &info) == 0 else { throw ArchiveEngineError.process("Could not inspect extracted output.") }
        let kind = info.st_mode & mode_t(S_IFMT)
        if kind == S_IFLNK { return false }
        if kind == S_IFREG { return true }
        guard kind == S_IFDIR else { return false }
        for child in try archiveTreeEntries(candidate, cancellation: cancellation) {
            try check(cancellation)
            guard lstat(child.path, &info) == 0 else { throw ArchiveEngineError.process("Could not inspect extracted output.") }
            if info.st_mode & mode_t(S_IFMT) == S_IFLNK {
                let target = try FileManager.default.destinationOfSymbolicLink(atPath: child.path)
                // Absolute link text stays valid when this folder is unwrapped. A relative
                // link that leaves the folder would point somewhere else after that move.
                if target.hasPrefix("/") || target.hasPrefix("\\") || target.range(of: #"^[A-Za-z]:"#, options: .regularExpression) != nil { continue }
                let relative = String(child.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(child.lastPathComponent).path.dropFirst(candidate.resolvingSymlinksInPath().path.count + 1))
                do { try validateLink(target, path: relative) }
                catch ArchiveEngineError.unsafe { return false }
            }
        }
        return true
    }
}

private final class NestedExpansionState {
    var count = 0
    var warnings: [String] = []
    var depthWarning = false
    var countWarning = false
}
