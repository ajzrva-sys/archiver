import Foundation

extension ArchiveEngine {
    func testCreatedArchive(_ archive: URL, format: ArchiveFormat, threads: Int, cache: PasswordCache, cwd: URL, cancellation: CancellationToken, progress: @escaping (EngineProgress) -> Void) throws {
        progress(EngineProgress(phase: "Testing archive"))
        let tar = URL(fileURLWithPath: "/usr/bin/tar")
        let readTar = ["-x", "-O", "--ignore-zeros", "-f", "-"]
        switch format {
        case .zip, .sevenZip:
            _ = try execute(tool("7zz"), ["t", "-bsp1", "-sccUTF-8", "--", archive.path], cwd: cwd, cancellation: cancellation, phase: "Testing archive", progress: progress, password: cache)
        case .zstd:
            _ = try execute(tool("zstd"), ["-t", "--", archive.path], cwd: cwd, cancellation: cancellation, phase: "Testing archive", progress: progress, password: nil)
        case .bz3:
            _ = try execute(tool("bzip3"), Self.bzip3Arguments(mode: "-t", level: nil, threads: threads) + ["--", archive.path], cwd: cwd, cancellation: cancellation, phase: "Testing archive", progress: progress, password: nil)
        case .tar:
            _ = try execute(tar, ["-x", "-O", "--ignore-zeros", "-f", archive.path], cwd: cwd, cancellation: cancellation, phase: "Testing archive", progress: progress, password: nil, discardOutput: true)
        case .tarGzip, .tarBzip2, .tarXz, .tarZstd, .tarBz3:
            let decoder: URL
            let arguments: [String]
            switch format {
            case .tarGzip: decoder = try tool("pigz"); arguments = ["-d", "-c", "-p", "\(threads)", "--", archive.path]
            case .tarBzip2: decoder = try tool("pbzip2"); arguments = ["-d", "-c", "-p\(threads)", "--", archive.path]
            case .tarXz: decoder = try tool("7zz"); arguments = ["x", "-so", "-txz", "--", archive.path]
            case .tarBz3: decoder = try tool("bzip3"); arguments = Self.bzip3Arguments(mode: "-d", level: nil, threads: threads) + ["--", archive.path]
            default: decoder = try tool("zstd"); arguments = ["-d", "-c", "--", archive.path]
            }
            try executePipeline(producer: decoder, producerArguments: arguments, consumer: tar, consumerArguments: readTar, cwd: cwd, cancellation: cancellation, phase: "Testing archive", progress: progress, output: nil)
        }
    }
}
