import Foundation
import Darwin

extension ArchiveEngine {
    func executePipeline(producer: URL, producerArguments: [String], consumer: URL, consumerArguments: [String], cwd: URL, cancellation: CancellationToken, phase: String, progress: @escaping (EngineProgress) -> Void, output: URL?, monitor: URL? = nil, environmentOverrides: [String: String] = [:]) throws {
        try check(cancellation)
        let first = Process(), second = Process(), stream = Pipe(), firstErrors = Pipe(), secondErrors = Pipe(), unusedInput = Pipe()
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"; environment["LC_ALL"] = "en_US.UTF-8"
        // User shell compressor options must not override the captured job options.
        for key in ["GZIP", "PIGZ", "BZIP2", "BZIP"] { environment.removeValue(forKey: key) }
        for (key, value) in environmentOverrides { environment[key] = value }
        for process in [first, second] { process.currentDirectoryURL = cwd; process.environment = environment }
        first.executableURL = producer; first.arguments = producerArguments
        second.executableURL = consumer; second.arguments = consumerArguments
        first.standardInput = FileHandle.nullDevice; first.standardOutput = stream
        first.standardError = firstErrors; second.standardInput = stream; second.standardError = secondErrors
        var target: FileHandle?
        if let output {
            let fd = open(output.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw ArchiveEngineError.process("Could not create staged archive: \(String(cString: strerror(errno)))") }
            target = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        second.standardOutput = target ?? FileHandle.nullDevice
        defer { try? target?.close() }
        let diagnostics = ProcessOutput(limit: 1024 * 1024, phase: phase, progress: progress, password: nil, input: unusedInput.fileHandleForWriting)
        firstErrors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData; if !data.isEmpty { diagnostics.consume(data, stream: 0) }
        }
        secondErrors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData; if !data.isEmpty { diagnostics.consume(data, stream: 1) }
        }
        defer {
            firstErrors.fileHandleForReading.readabilityHandler = nil
            secondErrors.fileHandleForReading.readabilityHandler = nil
        }
        do {
            try second.run()
            try first.run()
        } catch {
            if second.isRunning { second.terminate() }
            try? stream.fileHandleForReading.close(); try? stream.fileHandleForWriting.close()
            let deadline = Date().addingTimeInterval(0.5)
            while second.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
            if second.isRunning { kill(second.processIdentifier, SIGKILL) }
            if second.processIdentifier > 0 { second.waitUntilExit() }
            throw ArchiveEngineError.process("Could not start archive pipeline: \(error.localizedDescription)")
        }
        try? stream.fileHandleForReading.close(); try? stream.fileHandleForWriting.close()
        var stoppingAt: Date?, sampledAt = Date(), sampledBytes: Int64 = 0
        while first.isRunning || second.isRunning {
            let failed = (!first.isRunning && first.terminationStatus != 0) || (!second.isRunning && second.terminationStatus != 0)
            if cancellation.isCancelled || failed {
                if stoppingAt == nil {
                    stoppingAt = Date()
                    for process in [first, second] where process.isRunning { process.terminate() }
                } else if Date().timeIntervalSince(stoppingAt!) > 0.5 {
                    for process in [first, second] where process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
            if let monitor, Date().timeIntervalSince(sampledAt) >= 0.5 {
                let now = Date(), bytes = max(sampledBytes, measureBytes(monitor))
                diagnostics.updateBytes(bytes, rate: Double(bytes - sampledBytes) / now.timeIntervalSince(sampledAt))
                sampledAt = now; sampledBytes = bytes
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        first.waitUntilExit(); second.waitUntilExit()
        firstErrors.fileHandleForReading.readabilityHandler = nil; secondErrors.fileHandleForReading.readabilityHandler = nil
        diagnostics.consume(firstErrors.fileHandleForReading.readDataToEndOfFile(), stream: 0)
        diagnostics.consume(secondErrors.fileHandleForReading.readDataToEndOfFile(), stream: 1)
        try check(cancellation)
        guard first.terminationStatus == 0 && second.terminationStatus == 0 else {
            let details = diagnostics.text.split(whereSeparator: \.isNewline).suffix(8).joined(separator: "\n")
            throw ArchiveEngineError.process("Archive pipeline failed (\(producer.lastPathComponent): \(first.terminationStatus), \(consumer.lastPathComponent): \(second.terminationStatus))." + (details.isEmpty ? "" : "\n" + details))
        }
    }

    /// Run a tool that writes the archive bytes to stdout, and store them in a new file without following a link.
    func streamToolOutput(_ executable: URL, _ arguments: [String], to output: URL, cwd: URL, cancellation: CancellationToken, phase: String, progress: @escaping (EngineProgress) -> Void) throws {
        try executePipeline(producer: executable, producerArguments: arguments, consumer: URL(fileURLWithPath: "/bin/cat"), consumerArguments: [], cwd: cwd, cancellation: cancellation, phase: phase, progress: progress, output: output, monitor: output)
    }
}
