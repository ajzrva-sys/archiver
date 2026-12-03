import Foundation
import Darwin

public final class CancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    public init() {}
    public func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}

public enum ArchiveEngineError: LocalizedError {
    case cancelled, invalid(String), process(String), checksum(String), unsafe(String)
    public var errorDescription: String? {
        switch self {
        case .cancelled: return "The operation was canceled."
        case .invalid(let message), .process(let message), .checksum(let message): return message
        case .unsafe(let path): return "The archive contains an unsafe path or link: \(path)"
        }
    }
}

public final class ArchiveEngine {
    let toolsDirectory: URL
    let fm = FileManager.default
    public init(toolsDirectory: URL) { self.toolsDirectory = toolsDirectory }

    public static func isArchive(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return [".7z", ".rar", ".zip", ".zipx", ".tar", ".gz", ".gzip", ".tgz", ".bz2", ".bz3", ".tbz", ".tbz2", ".tbz3", ".xz", ".txz", ".zst", ".zstd", ".tzst", ".lzma", ".cab", ".arj", ".lzh", ".lha", ".cpio", ".xar", ".iso", ".dmg"].contains { name.hasSuffix($0) }
            || name.range(of: #"\.(7z|zip)\.\d{3,}$|\.[rz]\d{2,}$"#, options: .regularExpression) != nil
    }

    public static func groupedArchives(_ inputs: [URL]) throws -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []
        let fm = FileManager.default
        for input in inputs {
            let url = input.standardizedFileURL
            guard fm.fileExists(atPath: url.path) else { throw ArchiveEngineError.invalid("The input file is missing: \(url.lastPathComponent)") }
            let parent = url.deletingLastPathComponent()
            let siblings = try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
            let name = url.lastPathComponent
            var first = url
            func numbered(_ pattern: String, minimum: Int, canonical: String?) throws -> URL {
                let expression = try NSRegularExpression(pattern: pattern, options: .caseInsensitive)
                var parts: [Int: URL] = [:]
                for sibling in siblings {
                    let n = sibling.lastPathComponent
                    if let match = expression.firstMatch(in: n, range: NSRange(n.startIndex..., in: n)), let range = Range(match.range(at: 1), in: n), let index = Int(n[range]) {
                        guard parts[index] == nil else { throw ArchiveEngineError.invalid("Duplicate archive volume: \(n)") }
                        parts[index] = sibling
                    }
                }
                for (offset, index) in parts.keys.sorted().enumerated() where index != minimum + offset {
                    throw ArchiveEngineError.invalid("An archive volume is missing near \(name) (part \(minimum + offset)).")
                }
                if let canonical {
                    guard let match = siblings.first(where: { $0.lastPathComponent.caseInsensitiveCompare(canonical) == .orderedSame }) else { throw ArchiveEngineError.invalid("The first archive volume is missing: \(canonical)") }
                    return match
                }
                guard let match = parts[minimum] else { throw ArchiveEngineError.invalid("The first archive volume is missing near \(name).") }
                return match
            }
            if let range = name.range(of: #"\.part\d+\.rar$"#, options: [.regularExpression, .caseInsensitive]) {
                let prefix = String(name[..<range.lowerBound])
                first = try numbered("^" + NSRegularExpression.escapedPattern(for: prefix) + #"\.part(\d+)\.rar$"#, minimum: 1, canonical: nil)
            } else if let range = name.range(of: #"\.\d{3,}\.(7z|zip)$"#, options: [.regularExpression, .caseInsensitive]) {
                let prefix = String(name[..<range.lowerBound])
                first = try numbered("^" + NSRegularExpression.escapedPattern(for: prefix) + #"\.(\d{3,})\."# + NSRegularExpression.escapedPattern(for: url.pathExtension) + "$", minimum: 1, canonical: nil)
            } else if let range = name.range(of: #"\.(7z|zip)\.\d{3,}$"#, options: [.regularExpression, .caseInsensitive]) {
                let prefix = String(name[..<range.lowerBound]) + String(name[range]).split(separator: ".").first.map { "." + $0 }!
                first = try numbered("^" + NSRegularExpression.escapedPattern(for: prefix) + #"\.(\d{3,})$"#, minimum: 1, canonical: nil)
            } else if let range = name.range(of: #"\.[rz]\d{2,}$"#, options: [.regularExpression, .caseInsensitive]) {
                let prefix = String(name[..<range.lowerBound])
                let isRAR = name[range].lowercased().hasPrefix(".r")
                first = try numbered("^" + NSRegularExpression.escapedPattern(for: prefix) + (isRAR ? #"\.r(\d{2,})$"# : #"\.z(\d{2,})$"#), minimum: isRAR ? 0 : 1, canonical: prefix + (isRAR ? ".rar" : ".zip"))
            } else if url.pathExtension.lowercased() == "rar" || url.pathExtension.lowercased() == "zip" {
                let prefix = url.deletingPathExtension().lastPathComponent
                let rar = url.pathExtension.lowercased() == "rar"
                let pattern = "^" + NSRegularExpression.escapedPattern(for: prefix) + (rar ? #"\.r(\d{2,})$"# : #"\.z(\d{2,})$"#)
                if siblings.contains(where: { $0.lastPathComponent.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }) {
                    first = try numbered(pattern, minimum: rar ? 0 : 1, canonical: name)
                }
            }
            if seen.insert(first.standardizedFileURL.path).inserted { result.append(first) }
        }
        return result
    }

    public func run(_ request: ArchiveRequest, threads: Int, cancellation: CancellationToken, progress: @escaping (EngineProgress) -> Void, passwordProvider: @escaping () -> String?) throws -> [URL] {
        try runResult(request, threads: threads, cancellation: cancellation, progress: progress, passwordProvider: passwordProvider).outputs
    }

    public func runResult(_ request: ArchiveRequest, threads: Int, cancellation: CancellationToken, progress: @escaping (EngineProgress) -> Void, passwordProvider: @escaping () -> String?, nestedPasswordProvider: ((String) -> String?)? = nil) throws -> ArchiveResult {
        try check(cancellation)
        if let name = request.outputBaseName {
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\"), !name.contains("\0") else {
                throw ArchiveEngineError.invalid("Enter an output name without path separators.")
            }
        }
        guard !request.sources.isEmpty else { throw ArchiveEngineError.invalid("Choose at least one file or folder.") }
        let destination = (request.destination ?? request.sources[0].deletingLastPathComponent()).standardizedFileURL
        var directory: ObjCBool = false
        guard fm.fileExists(atPath: destination.path, isDirectory: &directory), directory.boolValue else { throw ArchiveEngineError.invalid("The destination folder does not exist.") }
        reclaimStagingDirectories(in: destination)
        if let password = request.password, password.contains("\n") || password.contains("\r") { throw ArchiveEngineError.invalid("Passwords cannot contain line breaks.") }
        if request.operation == .compress {
            if let container = request.format.multiFileFormat {
                guard request.sources.count == 1 else { throw ArchiveEngineError.invalid("\(request.format.rawValue) compresses one file at a time. Choose \(container.rawValue) for a folder or multiple files together.") }
                var info = stat()
                guard lstat(request.sources[0].path, &info) == 0, info.st_mode & mode_t(S_IFMT) == S_IFREG else {
                    throw ArchiveEngineError.invalid("\(request.format.rawValue) compresses one regular file at a time. Choose \(container.rawValue) for folders.")
                }
            }
            if request.password != nil && (!request.format.supportsPassword || request.password!.isEmpty) { throw ArchiveEngineError.invalid("Choose ZIP or 7z and a nonempty password for encryption.") }
            if request.format == .zip, let password = request.password, !password.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value < 0x7F }) {
                throw ArchiveEngineError.invalid("ZIP passwords must use printable ASCII characters. Choose 7z for a Unicode password.")
            }
            if let split = request.splitSizeMB, split <= 0 || !request.format.supportsSplit { throw ArchiveEngineError.invalid("Split volumes are supported for ZIP and 7z; choose a size greater than zero.") }
            return ArchiveResult(outputs: try compress(request, destination: destination, threads: max(1, threads), cancellation: cancellation, progress: progress, passwordProvider: passwordProvider))
        }
        var result = ArchiveResult(outputs: [])
        for archive in try Self.groupedArchives(request.sources) {
            try check(cancellation)
            let extracted = try extractArchive(archive, destination: destination, request: request, threads: max(1, threads), cancellation: cancellation, progress: progress, passwordProvider: passwordProvider, nestedPasswordProvider: nestedPasswordProvider)
            result.outputs += extracted.outputs; result.warnings += extracted.warnings
        }
        return result
    }

    func stage(in destination: URL) throws -> URL {
        let url = destination.appendingPathComponent(".archiver-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }

    private func compress(_ request: ArchiveRequest, destination: URL, threads: Int, cancellation: CancellationToken, progress: @escaping (EngineProgress) -> Void, passwordProvider: @escaping () -> String?) throws -> [URL] {
        let work = try stage(in: destination)
        defer { removeStagingDirectory(work) }
        let lock = try holdStagingLock(work)
        defer { close(lock) }
        let sources = request.sources.map { $0.standardizedFileURL }.filter { request.metadataPolicy != .cleanSharing || !Self.isSharingJunk($0.lastPathComponent) }
        guard !sources.isEmpty else { throw ArchiveEngineError.invalid("The selection contains only files excluded by Clean sharing.") }
        for source in sources {
            guard fm.fileExists(atPath: source.path) || (try? fm.destinationOfSymbolicLink(atPath: source.path)) != nil else { throw ArchiveEngineError.invalid("The input is missing: \(source.lastPathComponent)") }
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: source.path, isDirectory: &isDirectory), isDirectory.boolValue, Self.isInside(destination, root: source) {
                throw ArchiveEngineError.invalid("Choose a destination outside the folder being compressed.")
            }
        }
        var parent = sources[0].deletingLastPathComponent()
        while !sources.allSatisfy({ Self.isInside($0, root: parent) }) {
            let next = parent.deletingLastPathComponent()
            guard next.path != parent.path else { break }
            parent = next
        }
        let relative = sources.map { String($0.path.dropFirst(parent.path == "/" ? 1 : parent.path.count + 1)) }
        let output = work.appendingPathComponent("output." + request.format.suffix)
        let cache = PasswordCache(initial: request.password, provider: passwordProvider)
        let level: Int = request.level == .fast ? 1 : (request.level == .smallest ? 9 : 5)
        progress(EngineProgress(phase: "Compressing", fraction: 0))
        if request.format == .zip || request.format == .sevenZip {
            var args = ["a", "-t" + (request.format == .zip ? "zip" : "7z"), "-mx\(level)", "-mmt=\(threads)", "-snl", "-snh", "-sse", "-spd", "-bsp1", "-sccUTF-8"]
            if request.metadataPolicy == .cleanSharing { args += try sharingExclusions(sources, work: work, cancellation: cancellation) }
            if request.password != nil { args += ["-p", request.format == .zip ? "-mem=AES256" : "-mhe=" + (request.encryptFilenames ? "on" : "off")] }
            if let split = request.splitSizeMB { args += ["-v\(split)m"] }
            args += ["--", output.path] + relative
            _ = try execute(tool("7zz"), args, cwd: parent, cancellation: cancellation, phase: "Compressing", progress: progress, password: cache, monitor: work)
        } else if request.format == .zstd {
            _ = try execute(tool("zstd"), ["-\(request.level == .smallest ? 19 : (request.level == .fast ? 1 : 3))", "-T\(threads)", "-o", output.path, "--", sources[0].path], cwd: parent, cancellation: cancellation, phase: "Compressing", progress: progress, password: nil, monitor: output)
        } else if request.format == .bz3 {
            try streamToolOutput(tool("bzip3"), Self.bzip3Arguments(mode: "-e", level: request.level, threads: threads) + ["--", sources[0].path], to: output, cwd: parent, cancellation: cancellation, phase: "Compressing", progress: progress)
        } else {
            let streamed = request.format == .tarGzip || request.format == .tarBzip2 || request.format == .tarBz3
            let tarOutput = request.format == .tarZstd ? work.appendingPathComponent("intermediate.tar") : output
            var args = ["-c", "-f", streamed ? "-" : tarOutput.path]
            if request.metadataPolicy == .cleanSharing { args += ["--no-mac-metadata", "--no-xattrs", "--exclude", ".DS_Store", "--exclude", "__MACOSX", "--exclude", "._*"] }
            if request.format == .tarXz { args += ["-J", "--options", "xz:compression-level=\(level),xz:threads=\(threads)"] }
            args += ["--"] + relative
            let environment = request.metadataPolicy == .cleanSharing ? ["COPYFILE_DISABLE": "1"] : [:]
            if request.format == .tarBz3 {
                try executePipeline(producer: URL(fileURLWithPath: "/usr/bin/tar"), producerArguments: args, consumer: tool("bzip3"), consumerArguments: Self.bzip3Arguments(mode: "-e", level: request.level, threads: threads), cwd: parent, cancellation: cancellation, phase: "Compressing", progress: progress, output: output, monitor: output, environmentOverrides: environment)
            } else if streamed {
                let compressor = request.format == .tarGzip ? "pigz" : "pbzip2"
                let compressorArgs = request.format == .tarGzip ? ["-c", "-n", "-p", "\(threads)", "-\(level)"] : ["-c", "-p\(threads)", "-\(level)"]
                try executePipeline(producer: URL(fileURLWithPath: "/usr/bin/tar"), producerArguments: args, consumer: tool(compressor), consumerArguments: compressorArgs, cwd: parent, cancellation: cancellation, phase: "Compressing", progress: progress, output: output, monitor: output, environmentOverrides: environment)
            } else {
                _ = try execute(URL(fileURLWithPath: "/usr/bin/tar"), args, cwd: parent, cancellation: cancellation, phase: "Compressing", progress: progress, password: nil, monitor: tarOutput, environmentOverrides: environment)
            }
            if request.format == .tarZstd {
                _ = try execute(tool("zstd"), ["-\(request.level == .smallest ? 19 : (request.level == .fast ? 1 : 3))", "-T\(threads)", "-o", output.path, "--", tarOutput.path], cwd: work, cancellation: cancellation, phase: "Compressing", progress: progress, password: nil, monitor: output)
            }
        }
        try check(cancellation)
        let files = try fm.contentsOfDirectory(at: work, includingPropertiesForKeys: nil).filter { $0.lastPathComponent == output.lastPathComponent || $0.lastPathComponent.hasPrefix(output.lastPathComponent + ".") }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !files.isEmpty else { throw ArchiveEngineError.process("The archive engine did not produce an archive.") }
        if request.testAfterCreation || request.trashOriginals {
            try testCreatedArchive(files[0], format: request.format, threads: threads, cache: cache, cwd: work, cancellation: cancellation, progress: progress)
        }
        try check(cancellation)
        let sharedParent = sources.allSatisfy { $0.deletingLastPathComponent() == sources[0].deletingLastPathComponent() }
        let sourceName = sources.count == 1 ? sources[0].lastPathComponent : (sharedParent ? sources[0].deletingLastPathComponent().lastPathComponent : "Archive")
        let base = request.outputBaseName ?? (sourceName.isEmpty ? "Archive" : sourceName)
        let published = try publish(files, outputPrefix: output.lastPathComponent, desiredPrefix: base + "." + request.format.suffix, destination: destination, cancellation: cancellation)
        progress(EngineProgress(phase: "Completed", fraction: 1, completedBytes: published.reduce(0) { $0 + measureBytes($1) }))
        return published
    }

    static func archiveStem(_ name: String) -> String {
        var stem = name
        if let range = stem.range(of: #"\.part\d+\.rar$|\.rar$|\.(7z|zip)\.\d{3,}$|\.\d{3,}\.(7z|zip)$|\.tar\.(gz|bz2|bz3|xz|zstd?|lzma)$|\.(7z|zip|zipx|tar|tgz|tbz2?|tbz3|txz|tzst|gz|bz2|bz3|xz|zstd?|lzma|cab|arj|lzh|lha|cpio|xar|iso|dmg)$"#, options: [.regularExpression, .caseInsensitive]) { stem.removeSubrange(range) }
        return stem.isEmpty || stem == "." || stem == ".." ? "Extracted Archive" : stem
    }

    func normalizedMultipartInput(_ archive: URL, work: URL, cancellation: CancellationToken, progress: @escaping (EngineProgress) -> Void) throws -> URL {
        let name = archive.lastPathComponent
        guard let range = name.range(of: #"\.\d{3,}\.(7z|zip)$"#, options: [.regularExpression, .caseInsensitive]) else { return archive }
        progress(EngineProgress(phase: "Preparing multipart archive"))
        let prefix = String(name[..<range.lowerBound]), suffix = archive.pathExtension.lowercased()
        let expression = try NSRegularExpression(pattern: "^" + NSRegularExpression.escapedPattern(for: prefix) + #"\.(\d{3,})\."# + NSRegularExpression.escapedPattern(for: suffix) + "$", options: .caseInsensitive)
        let aliases = work.appendingPathComponent("input-volumes", isDirectory: true)
        try fm.createDirectory(at: aliases, withIntermediateDirectories: false)
        var parts: [(Int, URL)] = []
        for source in try fm.contentsOfDirectory(at: archive.deletingLastPathComponent(), includingPropertiesForKeys: nil) {
            let candidate = source.lastPathComponent
            if let match = expression.firstMatch(in: candidate, range: NSRange(candidate.startIndex..., in: candidate)), let digits = Range(match.range(at: 1), in: candidate), let index = Int(candidate[digits]) { parts.append((index, source)) }
        }
        parts.sort { $0.0 < $1.0 }
        guard !parts.isEmpty else { throw ArchiveEngineError.invalid("The archive volumes are missing: \(name)") }
        for (offset, part) in parts.enumerated() {
            try check(cancellation)
            guard part.0 == offset + 1 else { throw ArchiveEngineError.invalid("An archive volume is missing near \(name) (part \(offset + 1)).") }
            let alias = aliases.appendingPathComponent("archive." + suffix + "." + String(format: "%03d", part.0))
            try fm.createSymbolicLink(at: alias, withDestinationURL: part.1.resolvingSymlinksInPath())
        }
        return aliases.appendingPathComponent("archive." + suffix + ".001")
    }

    static func isInside(_ url: URL, root: URL) -> Bool {
        let path = url.standardizedFileURL.path, base = root.standardizedFileURL.path
        return path == base || base == "/" || path.hasPrefix(base + "/")
    }

    func validateListing(_ listing: String) throws {
        let validator = ArchiveListingValidator(engine: self)
        try validator.consume(Data(listing.utf8))
        try validator.finish()
    }

    func validateRelative(_ path: String) throws {
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        guard !normalized.hasPrefix("/"), normalized.range(of: #"^[A-Za-z]:"#, options: .regularExpression) == nil, !normalized.split(separator: "/").contains("..") else { throw ArchiveEngineError.unsafe(path) }
    }

    func validateLink(_ target: String, path: String) throws {
        guard !target.hasPrefix("/"), !target.hasPrefix("\\"), target.range(of: #"^[A-Za-z]:"#, options: .regularExpression) == nil else { throw ArchiveEngineError.unsafe(path) }
        let root = URL(fileURLWithPath: "/archive-root", isDirectory: true)
        let link = root.appendingPathComponent(path).deletingLastPathComponent().appendingPathComponent(target).standardizedFileURL
        guard Self.isInside(link, root: root) else { throw ArchiveEngineError.unsafe(path) }
    }

    func validateAndScrub(_ root: URL, cancellation: CancellationToken) throws {
        let items = [root] + (try archiveTreeEntries(root, cancellation: cancellation))
        for url in items {
            try check(cancellation)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw ArchiveEngineError.process("Could not inspect extracted file: \(url.lastPathComponent)") }
            let kind = info.st_mode & mode_t(S_IFMT)
            guard kind == S_IFREG || kind == S_IFDIR || kind == S_IFLNK else { throw ArchiveEngineError.unsafe(url.lastPathComponent) }
            if kind == S_IFLNK {
                let base = root.resolvingSymlinksInPath().standardizedFileURL.path
                let entry = url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).standardizedFileURL.path
                guard entry.hasPrefix(base + "/") else { throw ArchiveEngineError.unsafe(url.lastPathComponent) }
                // Scrub the link itself, including dangling and external links, never its target.
            }
            errno = 0
            let present = getxattr(url.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW)
            if present < 0 && errno == ENOATTR { continue }
            guard present >= 0 else { throw ArchiveEngineError.process("Could not inspect quarantine on \(url.lastPathComponent): \(String(cString: strerror(errno)))") }
            let mode = info.st_mode & 0o7777
            let needsWrite = kind != S_IFLNK && mode & S_IWUSR == 0
            if needsWrite, lchmod(url.path, mode | S_IWUSR) != 0 {
                throw ArchiveEngineError.process("Could not temporarily enable quarantine cleanup on \(url.lastPathComponent): \(String(cString: strerror(errno)))")
            }
            var failure: Error?
            do {
                let result = removexattr(url.path, "com.apple.quarantine", XATTR_NOFOLLOW)
                if result != 0 && errno != ENOATTR { throw ArchiveEngineError.process("Could not remove quarantine from \(url.lastPathComponent): \(String(cString: strerror(errno)))") }
                errno = 0
                let remaining = getxattr(url.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW)
                guard remaining < 0 && errno == ENOATTR else { throw ArchiveEngineError.process("Quarantine verification failed for \(url.lastPathComponent).") }
            } catch { failure = error }
            if needsWrite, lchmod(url.path, mode) != 0 {
                throw ArchiveEngineError.process("Could not restore permissions on \(url.lastPathComponent): \(String(cString: strerror(errno)))")
            }
            if let failure { throw failure }
        }
    }

    func publish(_ files: [URL], outputPrefix: String, desiredPrefix: String, destination: URL, cancellation: CancellationToken) throws -> [URL] {
        for number in 1...10000 {
            try check(cancellation)
            let prefix: String
            if number == 1 { prefix = desiredPrefix }
            else {
                let suffix = outputPrefix.hasPrefix("output.") ? String(outputPrefix.dropFirst("output".count)) : ""
                prefix = String(desiredPrefix.dropLast(suffix.count)) + " \(number)" + suffix
            }
            let targets = files.map { destination.appendingPathComponent(prefix + String($0.lastPathComponent.dropFirst(outputPrefix.count))) }
            var moved: [(URL, URL)] = []
            var retry = false
            do {
                for (source, target) in zip(files, targets) {
                    try check(cancellation)
                    guard renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
                        if errno == EEXIST { retry = true; break }
                        throw ArchiveEngineError.process("Could not publish \(target.lastPathComponent): \(String(cString: strerror(errno)))")
                    }
                    moved.append((source, target))
                }
            } catch {
                for (source, target) in moved.reversed() { _ = renamex_np(target.path, source.path, UInt32(RENAME_EXCL)) }
                throw error
            }
            if retry {
                for (source, target) in moved.reversed() {
                    guard renamex_np(target.path, source.path, UInt32(RENAME_EXCL)) == 0 else { throw ArchiveEngineError.process("Could not roll back a conflicting output. Your extracted data remains at \(target.path).") }
                }
            } else { return targets }
        }
        throw ArchiveEngineError.invalid("There are too many files with the same name in the destination.")
    }

    static func isSharingJunk(_ name: String) -> Bool { name == ".DS_Store" || name == "__MACOSX" || name.hasPrefix("._") }

    private func sharingExclusions(_ sources: [URL], work: URL, cancellation: CancellationToken) throws -> [String] {
        // -spd protects literal source names. Exclude actual sidecar names literally too.
        var names: Set<String> = [".DS_Store", "__MACOSX"]
        for source in sources {
            var info = stat()
            guard lstat(source.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == S_IFDIR else { continue }
            for child in try archiveTreeEntries(source, cancellation: cancellation) {
                if Self.isSharingJunk(child.lastPathComponent) { names.insert(child.lastPathComponent) }
            }
        }
        let lines = names.filter { !$0.contains("\n") && !$0.contains("\r") }.sorted()
        let list = work.appendingPathComponent("excluded-metadata.txt")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: list)
        return ["-scsUTF-8", "-xr@" + list.path] + names.filter { $0.contains("\n") || $0.contains("\r") }.sorted().map { "-xr!" + $0 }
    }

    /// bzip3 reads the block size from the archive when decoding. `-b` is mebibytes and only affects compression ratio.
    /// Job counts above 64 are rejected by bzip3.
    static func bzip3Arguments(mode: String, level: CompressionLevel?, threads: Int) -> [String] {
        var arguments = [mode]
        if mode != "-t" { arguments.append("-c") }
        if mode == "-e" {
            let block = level == .fast ? 8 : (level == .smallest ? 64 : 16)
            arguments += ["-b", String(block)]
        }
        arguments += ["-j", String(min(64, max(1, threads)))]
        return arguments
    }

    func tool(_ name: String) throws -> URL {
        let url = toolsDirectory.appendingPathComponent(name)
        guard fm.isExecutableFile(atPath: url.path) else { throw ArchiveEngineError.invalid("The bundled \(name) archive engine is missing. Reinstall the app.") }
        return url
    }
    func check(_ cancellation: CancellationToken) throws { if cancellation.isCancelled { throw ArchiveEngineError.cancelled } }

    func measureBytes(_ url: URL) -> Int64 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return 0 }
        if info.st_mode & mode_t(S_IFMT) == S_IFREG { return Int64(info.st_size) }
        guard info.st_mode & mode_t(S_IFMT) == S_IFDIR else { return 0 }
        let deadline = Date().addingTimeInterval(0.05)
        var count: Int64 = 0
        if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
            while let child = enumerator.nextObject() as? URL {
                if Date() >= deadline { break }
                if let values = try? child.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), values.isRegularFile == true { count += Int64(values.fileSize ?? 0) }
            }
        }
        return count
    }

    func execute(_ executable: URL, _ arguments: [String], cwd: URL, cancellation: CancellationToken, phase: String, progress: @escaping (EngineProgress) -> Void, password: PasswordCache?, monitor: URL? = nil, captureLimit: Int = 1024 * 1024, environmentOverrides: [String: String] = [:], discardOutput: Bool = false, listingValidator: ArchiveListingValidator? = nil) throws -> String {
        try check(cancellation)
        let process = Process()
        process.executableURL = executable; process.arguments = arguments; process.currentDirectoryURL = cwd
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["LC_ALL"] = "en_US.UTF-8"
        for (key, value) in environmentOverrides { environment[key] = value }
        process.environment = environment
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.standardInput = input; process.standardOutput = discardOutput ? FileHandle.nullDevice : output; process.standardError = errors
        let state = ProcessOutput(limit: captureLimit, phase: phase, progress: progress, password: password, input: input.fileHandleForWriting, listingValidator: listingValidator)
        do { try process.run() } catch {
            throw ArchiveEngineError.process("Could not start \(executable.lastPathComponent): \(error.localizedDescription)")
        }
        let readers = DispatchGroup()
        func drain(_ handle: FileHandle, stream: Int) {
            readers.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { readers.leave() }
                while true {
                    let data = handle.availableData
                    if data.isEmpty { break }
                    state.consume(data, stream: stream)
                }
            }
        }
        if !discardOutput { drain(output.fileHandleForReading, stream: 0) }
        drain(errors.fileHandleForReading, stream: 1)
        var terminatedAt: Date?
        var sampledAt = Date(), sampledBytes: Int64 = 0
        while process.isRunning {
            if cancellation.isCancelled || state.declined || state.listingError != nil {
                if terminatedAt == nil { process.terminate(); terminatedAt = Date(); try? input.fileHandleForWriting.close() }
                else if Date().timeIntervalSince(terminatedAt!) > 0.5 { kill(process.processIdentifier, SIGKILL) }
            }
            if let monitor, Date().timeIntervalSince(sampledAt) >= 0.5 {
                let now = Date(), bytes = max(sampledBytes, measureBytes(monitor))
                state.updateBytes(bytes, rate: Double(bytes - sampledBytes) / now.timeIntervalSince(sampledAt))
                sampledAt = now; sampledBytes = bytes
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        process.waitUntilExit()
        // Join both consumers before classifying errors; a final password diagnostic may arrive with EOF.
        readers.wait()
        try? input.fileHandleForWriting.close()
        if cancellation.isCancelled || state.declined { throw ArchiveEngineError.cancelled }
        if let error = state.listingError { throw error }
        if state.overflowed { throw ArchiveEngineError.process("The archive engine produced too much diagnostic output.") }
        guard process.terminationStatus == 0 else {
            if state.suppliedPassword && state.rejectedPassword { throw ArchivePasswordRejected() }
            if executable.lastPathComponent == "7zz", arguments.first == "x", process.terminationStatus == 2,
               Self.isChecksumFailure(state.errorText) {
                throw ArchiveEngineError.checksum("Checksum verification failed. The archive contains damaged data.")
            }
            let details = state.text.split(whereSeparator: \.isNewline).suffix(8).joined(separator: "\n")
            throw ArchiveEngineError.process(details.isEmpty ? "The archive engine failed (\(process.terminationStatus))." : details)
        }
        try listingValidator?.finish()
        if let monitor {
            let bytes = max(sampledBytes, measureBytes(monitor)), elapsed = max(0.001, Date().timeIntervalSince(sampledAt))
            state.updateBytes(bytes, rate: Double(bytes - sampledBytes) / elapsed)
        }
        return state.text
    }

    static func isChecksumFailure(_ text: String) -> Bool {
        let lines = text.lowercased().split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let errors = lines.filter { $0.hasPrefix("error:") }
        return !errors.isEmpty && !lines.contains("errors:") && errors.allSatisfy { $0.hasPrefix("error: crc failed :") }
    }

    static func isPasswordFailure(_ text: String) -> Bool {
        text.components(separatedBy: .newlines).contains { line in
            let line = line.trimmingCharacters(in: .whitespaces).lowercased()
            return line.hasPrefix("error: wrong password")
                || line.hasPrefix("error: data error in encrypted file. wrong password?")
                || line.hasPrefix("error: crc failed in encrypted file. wrong password?")
                || line.hasPrefix("error: checksum error in encrypted file. wrong password?")
                || line == "cannot open encrypted archive. wrong password?"
                || line == "can not open encrypted archive. wrong password?"
                || (line.hasPrefix("error:") && (line.hasSuffix(": cannot open encrypted archive. wrong password?") || line.hasSuffix(": can not open encrypted archive. wrong password?")))
        }
    }
}

struct ArchivePasswordRejected: LocalizedError {
    var errorDescription: String? { "The password was not accepted. Try again." }
}

final class PasswordCache {
    private let lock = NSLock()
    private var value: String?
    private let provider: () -> String?
    init(initial: String?, provider: @escaping () -> String?) { value = initial; self.provider = provider }
    func forget() { lock.lock(); value = nil; lock.unlock() }
    func password() -> String? {
        lock.lock(); let existing = value; lock.unlock()
        if let existing { return existing }
        let next = provider()
        guard let next, !next.contains("\n"), !next.contains("\r") else { return nil }
        lock.lock(); value = next; lock.unlock()
        return next
    }
}

final class ProcessOutput {
    private let lock = NSLock()
    private var captured = Data()
    private var capturedErrors = Data()
    private var buffers = ["", ""]
    private var asked = false
    private var wasDeclined = false
    private var didSupplyPassword = false
    private var didRejectPassword = false
    private var didOverflow = false
    private var validationError: Error?
    private let listingValidator: ArchiveListingValidator?
    private var completedBytes: Int64 = 0
    private var bytesPerSecond: Double = 0
    private var fraction: Double?
    private let limit: Int
    private let phase: String
    private let progress: (EngineProgress) -> Void
    private let password: PasswordCache?
    private let input: FileHandle
    init(limit: Int, phase: String, progress: @escaping (EngineProgress) -> Void, password: PasswordCache?, input: FileHandle, listingValidator: ArchiveListingValidator? = nil) {
        self.limit = limit; self.phase = phase; self.progress = progress; self.password = password; self.input = input
        self.listingValidator = listingValidator
    }
    var declined: Bool { lock.lock(); defer { lock.unlock() }; return wasDeclined }
    var suppliedPassword: Bool { lock.lock(); defer { lock.unlock() }; return didSupplyPassword }
    var rejectedPassword: Bool { lock.lock(); defer { lock.unlock() }; return didRejectPassword }
    var overflowed: Bool { lock.lock(); defer { lock.unlock() }; return didOverflow }
    var listingError: Error? { lock.lock(); defer { lock.unlock() }; return validationError }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: captured, as: UTF8.self) }
    var errorText: String { lock.lock(); defer { lock.unlock() }; return String(decoding: capturedErrors, as: UTF8.self) }
    func updateBytes(_ bytes: Int64, rate: Double) {
        lock.lock(); completedBytes = bytes; bytesPerSecond = rate
        let value = EngineProgress(phase: phase, fraction: fraction, completedBytes: bytes, bytesPerSecond: rate)
        lock.unlock(); progress(value)
    }
    func consume(_ data: Data, stream: Int) {
        guard !data.isEmpty else { return }
        let chunk = String(decoding: data, as: UTF8.self)
        lock.lock()
        if stream == 0, validationError == nil {
            do { try listingValidator?.consume(data) }
            catch { validationError = error }
        }
        if stream == 1 {
            if capturedErrors.count + data.count <= limit { capturedErrors.append(data) }
            else { didOverflow = true }
        }
        if captured.count + data.count <= limit { captured.append(data) }
        else if limit > 1024 * 1024 { didOverflow = true }
        else { captured.append(data); if captured.count > limit { captured.removeFirst(captured.count - limit) } }
        buffers[stream] += chunk
        let prompt = !asked && buffers[stream].contains("Enter password")
        if prompt { asked = true }
        let scan = buffers[stream]
        // Diagnose each stream separately so stdout's terminal progress cannot splice stderr error lines.
        if ArchiveEngine.isPasswordFailure(scan) { didRejectPassword = true }
        buffers[stream] = String(scan.suffix(512))
        lock.unlock()
        if let expression = try? NSRegularExpression(pattern: #"(?:^|\s)(\d{1,3})%"#), let match = expression.matches(in: scan, range: NSRange(scan.startIndex..., in: scan)).last, let range = Range(match.range(at: 1), in: scan), let percent = Double(scan[range]), percent <= 100 {
            lock.lock(); fraction = percent / 100
            let value = EngineProgress(phase: phase, fraction: fraction, completedBytes: completedBytes, bytesPerSecond: bytesPerSecond)
            lock.unlock(); progress(value)
        }
        if prompt {
            if let secret = password?.password() {
                lock.lock(); didSupplyPassword = true; lock.unlock()
                try? input.write(contentsOf: Data((secret + "\n").utf8)); try? input.close()
            }
            else { lock.lock(); wasDeclined = true; lock.unlock(); try? input.close() }
        }
    }
}
