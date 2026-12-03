import Foundation

// Compile with the frozen core beside this file. NEW_ENGINE enables the result API.
@main struct ParallelBenchmark {
    static func main() throws {
        guard CommandLine.arguments.count == 6 else {
            fputs("usage: benchmark corpus destination tools format receipt\n", stderr); exit(2)
        }
        let corpus = URL(fileURLWithPath: CommandLine.arguments[1])
        let destination = URL(fileURLWithPath: CommandLine.arguments[2])
        let tools = URL(fileURLWithPath: CommandLine.arguments[3])
        let format = CommandLine.arguments[4] == "gzip" ? ArchiveFormat.tarGzip : .tarBzip2
        let receipt = URL(fileURLWithPath: CommandLine.arguments[5])
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var testingStarted: Date?
        let start = Date()
        let request = ArchiveRequest(operation: .compress, sources: [corpus], destination: destination,
                                     format: format, level: .balanced, trashOriginals: false,
                                     testAfterCreation: true, metadataPolicy: .preserve)
        do {
            let engine = ArchiveEngine(toolsDirectory: tools)
            let progress: (EngineProgress) -> Void = { update in
                if update.phase.lowercased().contains("test"), testingStarted == nil { testingStarted = Date() }
            }
            #if NEW_ENGINE
            let result = try engine.runResult(request, threads: ProcessInfo.processInfo.activeProcessorCount,
                cancellation: CancellationToken(), progress: progress, passwordProvider: { nil })
            #else
            let result = try engine.run(request, threads: ProcessInfo.processInfo.activeProcessorCount,
                cancellation: CancellationToken(), progress: progress, passwordProvider: { nil })
            #endif
            let end = Date()
            #if NEW_ENGINE
            let outputs = result.outputs
            let warnings = result.warnings
            #else
            let outputs = result
            let warnings: [String] = []
            #endif
            let payload: [String: Any] = ["status": "passed", "format": format.rawValue,
                "corpus": corpus.path, "threads": ProcessInfo.processInfo.activeProcessorCount,
                "compression_seconds": (testingStarted ?? end).timeIntervalSince(start),
                "testing_seconds": testingStarted.map { end.timeIntervalSince($0) } ?? 0,
                "total_seconds": end.timeIntervalSince(start), "testing_present": testingStarted != nil,
                "outputs": outputs.map(\.path), "warnings": warnings,
                "entry_point": "ArchiveEngine.run used by app queue; GUI entry/performance unverified",
                "scope": "22 GB synthetic corpus; not representative of user archive contents"]
            try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]).write(to: receipt)
        } catch {
            let payload: [String: Any] = ["status": "failed", "format": format.rawValue,
                "corpus": corpus.path, "error": error.localizedDescription,
                "elapsed_seconds": Date().timeIntervalSince(start)]
            try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]).write(to: receipt)
            throw error
        }
    }
}
