import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ArchiverCore

enum JobState { case waiting, running, awaitingPassword, readyToResume, completed, failed, cancelled }

final class ArchiveJob: ObservableObject, Identifiable {
    let id = UUID()
    var request: ArchiveRequest
    let usedPassword: Bool
    @Published var state: JobState = .waiting
    @Published var phase = "Waiting"
    @Published var fraction: Double?
    @Published var completedBytes: Int64 = 0
    @Published var speed: Double = 0
    @Published var elapsed: TimeInterval = 0
    @Published var error: String?
    @Published var outputs: [URL] = []
    @Published var isTrashing = false
    @Published var warnings: [String] = []
    @Published var canExtractDamaged = false
    var started: Date?
    var threads = 0
    var unrestrictedThreads = false
    var cancellation = CancellationToken()
    var pendingExtraction: PendingExtraction?
    init(_ request: ArchiveRequest) { self.request = request; self.usedPassword = request.password != nil }
    var name: String { request.sources.count == 1 ? request.sources[0].lastPathComponent : "\(request.sources.count) items" }
    var operationLabel: String { request.operation == .extract ? "Extract" : "Compress · \(request.format.rawValue)" }
    var isFinished: Bool { state == .completed || state == .failed || state == .cancelled }
}

final class PasswordGate: Identifiable {
    let id = UUID()
    let jobID: UUID
    let name: String
    let operation: ArchiveOperation
    let isNested: Bool
    let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var answered = false
    private var value: String?
    init(job: ArchiveJob, nestedName: String? = nil) { jobID = job.id; name = nestedName ?? job.name; operation = job.request.operation; isNested = nestedName != nil }
    func finish(_ value: String?) {
        lock.lock()
        guard !answered else { lock.unlock(); return }
        answered = true; self.value = value
        lock.unlock(); semaphore.signal()
    }
    var response: String? { lock.lock(); defer { lock.unlock() }; return value }
    var isAnswered: Bool { lock.lock(); defer { lock.unlock() }; return answered }
}

struct CompressionSetup: Identifiable {
    let id = UUID()
    let sources: [URL]
}

struct ExtractionSetup: Identifiable {
    let id = UUID()
    let sources: [URL]
}

enum PresentedSheet: Identifiable {
    case compress(CompressionSetup), extract(ExtractionSetup), password(PasswordGate)
    var id: UUID { switch self { case .compress(let setup): return setup.id; case .extract(let setup): return setup.id; case .password(let gate): return gate.id } }
}

final class ArchiveQueue: ObservableObject {
    @Published var jobs: [ArchiveJob] = []
    @Published var sheet: PresentedSheet?
    @Published var message: String? {
        didSet { if message == nil { maybeCloseCompletedRun() } }
    }
    @Published var extractionDestinationPath = UserDefaults.standard.string(forKey: "extractionDestination") {
        didSet { UserDefaults.standard.set(extractionDestinationPath, forKey: "extractionDestination") }
    }
    @Published var trashExtractionOriginals = UserDefaults.standard.bool(forKey: "trashExtractionOriginals") {
        didSet { UserDefaults.standard.set(trashExtractionOriginals, forKey: "trashExtractionOriginals") }
    }
    @Published var extractionFolderMode = ExtractionFolderMode(rawValue: UserDefaults.standard.string(forKey: "extractionFolderMode") ?? "") ?? .named {
        didSet { UserDefaults.standard.set(extractionFolderMode.rawValue, forKey: "extractionFolderMode") }
    }
    @Published var extractNestedArchives = UserDefaults.standard.bool(forKey: "extractNestedArchives") {
        didSet { UserDefaults.standard.set(extractNestedArchives, forKey: "extractNestedArchives") }
    }
    var extractionDestination: URL? { extractionDestinationPath.map { URL(fileURLWithPath: $0, isDirectory: true) } }
    @Published var maxConcurrent: Int = max(1, min(4, UserDefaults.standard.integer(forKey: "concurrentJobs") == 0 ? 2 : UserDefaults.standard.integer(forKey: "concurrentJobs"))) {
        didSet { UserDefaults.standard.set(maxConcurrent, forKey: "concurrentJobs"); schedule() }
    }
    @Published var useAllCores: Bool = UserDefaults.standard.object(forKey: "useAllCores") == nil ? true : UserDefaults.standard.bool(forKey: "useAllCores") {
        didSet { UserDefaults.standard.set(useAllCores, forKey: "useAllCores"); schedule() }
    }
    private var setups: [PresentedSheet] = []
    var passwords: [PasswordGate] = []
    var readyPasswords: [(gate: PasswordGate, value: String?)] = []
    private var closingSheet: PresentedSheet?
    private var timer: Timer?
    private let trashItem: ((URL) throws -> URL)?
    var quitWhenIdle = false
    var raiseWindow: (() -> Void)?
    var didFinishSuccessfully: (() -> Void)?
    private var autoCloseRunPending = false
    private var nativePanelsOpen = 0
    let cpuCount = max(1, ProcessInfo.processInfo.activeProcessorCount)
    var hasUnfinished: Bool { jobs.contains { !$0.isFinished } }
    var runningCount: Int { jobs.filter { $0.state == .running }.count }
    private var toolsDirectory: URL {
        let bundled = Bundle.main.resourceURL!.appendingPathComponent("Tools", isDirectory: true)
        #if DEBUG
        if !FileManager.default.fileExists(atPath: bundled.path) { return URL(fileURLWithPath: "/Volumes/projects/archiver/Resources/Tools", isDirectory: true) }
        #endif
        return bundled
    }
    init(trashItem: ((URL) throws -> URL)? = nil) {
        self.trashItem = trashItem
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            for job in self.jobs where !job.isFinished && job.started != nil { job.elapsed = Date().timeIntervalSince(job.started!) }
            self.objectWillChange.send()
        }
    }
    func chooseFiles(extract: Bool) {
        let panel = NSOpenPanel()
        panel.title = extract ? "Choose archives to extract" : "Choose files to compress"
        panel.prompt = extract ? "Extract" : "Choose"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = !extract
        panel.canChooseFiles = true
        beginNativePanel()
        panel.begin { [weak self] response in
            defer { self?.endNativePanel() }
            guard response == .OK else { return }
            if extract { self?.prepareExtraction(panel.urls) } else { self?.prepareCompression(panel.urls) }
        }
    }
    func chooseExtractionDestination() {
        let panel = NSOpenPanel(); panel.title = "Extract archives to"; panel.prompt = "Choose"
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        beginNativePanel()
        panel.begin { [weak self] response in
            defer { self?.endNativePanel() }
            if response == .OK { self?.extractionDestinationPath = panel.url?.path }
        }
    }
    func open(_ urls: [URL]) {
        var regular: [URL] = []
        for url in urls {
            if url.pathExtension.lowercased() == "archiverrequest" { ingestHandoff(url) }
            else { regular.append(url) }
        }
        let archives = regular.filter { ArchiveEngine.isArchive($0) }
        let others = regular.filter { !ArchiveEngine.isArchive($0) }
        if !archives.isEmpty { enqueueExtraction(archives) }
        if !others.isEmpty { prepareCompression(others) }
    }
    private func ingestHandoff(_ url: URL) {
        do {
            let fm = FileManager.default
            let inbox = ArchiveHandoff.inbox.standardizedFileURL
            guard url.isFileURL, url.standardizedFileURL.deletingLastPathComponent() == inbox,
                  url.resolvingSymlinksInPath() == url.standardizedFileURL else { throw HandoffError.invalid }
            let directoryAttributes = try fm.attributesOfItem(atPath: inbox.path)
            let attributes = try fm.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.size] as? NSNumber)?.intValue ?? Int.max <= 4_194_304,
                  (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o777) & 0o077 == 0,
                  (directoryAttributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  ((directoryAttributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o777) & 0o077 == 0 else { throw HandoffError.invalid }
            let request = try JSONDecoder().decode(ArchiveHandoff.self, from: Data(contentsOf: url))
            guard request.version == 1, !request.paths.isEmpty, request.paths.count <= 4096,
                  request.paths.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") }) else { throw HandoffError.invalid }
            let paths = request.paths.map { URL(fileURLWithPath: $0) }
            if request.operation == .extract { guard enqueueExtraction(paths) else { return } }
            else { prepareCompression(paths) }
            try fm.removeItem(at: url)
        } catch { message = "Couldn’t accept this Finder request. \(error.localizedDescription)" }
    }
    @discardableResult func enqueueExtraction(_ sources: [URL], destination: URL? = nil, useSavedDestination: Bool = true, folderMode: ExtractionFolderMode? = nil, nested: Bool? = nil, outputBaseName: String? = nil) -> Bool {
        guard !sources.isEmpty else { message = "Choose at least one supported archive."; return false }
        beginQueuedRun()
        var seen = Set<String>()
        var rejected = Set<String>()
        for source in sources {
            do {
                for archive in try ArchiveEngine.groupedArchives([source]) {
                    guard seen.insert(archive.standardizedFileURL.path).inserted else { continue }
                    jobs.append(ArchiveJob(ArchiveRequest(operation: .extract, sources: [archive], destination: useSavedDestination ? extractionDestination : destination, trashOriginals: trashExtractionOriginals, extractionFolderMode: folderMode ?? extractionFolderMode, extractNestedArchives: nested ?? extractNestedArchives, outputBaseName: outputBaseName)))
                }
            } catch {
                guard rejected.insert(source.standardizedFileURL.path).inserted else { continue }
                let job = ArchiveJob(ArchiveRequest(operation: .extract, sources: [source], destination: useSavedDestination ? extractionDestination : destination, trashOriginals: trashExtractionOriginals, extractionFolderMode: folderMode ?? extractionFolderMode, extractNestedArchives: nested ?? extractNestedArchives, outputBaseName: outputBaseName))
                job.state = .failed; job.phase = "Failed"; job.error = error.localizedDescription
                jobs.append(job)
            }
        }
        schedule(); maybeCloseCompletedRun(); return !seen.isEmpty || !rejected.isEmpty
    }
    func prepareCompression(_ sources: [URL]) {
        guard !sources.isEmpty else { return }
        setups.append(.compress(CompressionSetup(sources: Array(Set(sources)).sorted { $0.path < $1.path })))
        showNextSheet()
    }
    func prepareExtraction(_ sources: [URL]) {
        guard !sources.isEmpty else { return }
        setups.append(.extract(ExtractionSetup(sources: sources)))
        showNextSheet()
    }
    static func defaultCompressionName(_ sources: [URL]) -> String {
        guard let first = sources.first else { return "Archive" }
        if sources.count == 1 { return first.lastPathComponent }
        let parent = first.deletingLastPathComponent().standardizedFileURL
        return sources.allSatisfy { $0.deletingLastPathComponent().standardizedFileURL == parent } && !parent.lastPathComponent.isEmpty ? parent.lastPathComponent : "Archive"
    }
    static func validOutputName(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value != "." && value != ".." && !value.contains("/") && !value.contains("\\") && !value.contains(":") && !value.contains("\0")
    }
    static func compressionValidation(sources: [URL], each: Bool, format: ArchiveFormat) -> String? {
        guard let container = format.multiFileFormat else { return nil }
        guard each || sources.count == 1 else { return "\(format.rawValue) compresses one file at a time. Choose Each item separately, or use \(container.rawValue) for a combined archive." }
        guard sources.allSatisfy({ (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }) else {
            return "\(format.rawValue) supports regular files. Use \(container.rawValue) for folders."
        }
        return nil
    }
    func enqueueCompression(_ setup: CompressionSetup, each: Bool, format: ArchiveFormat, level: CompressionLevel, destination: URL?, password: String?, split: Int?, trashOriginals: Bool = false, encryptFilenames: Bool = true, testAfterCreation: Bool = true, metadataPolicy: ArchiveMetadataPolicy = .cleanSharing, outputBaseName: String? = nil, separatePrefix: String = "", separateSuffix: String = "") {
        if let error = Self.compressionValidation(sources: setup.sources, each: each, format: format) { message = error; return }
        let groups = each ? setup.sources.map { [$0] } : [setup.sources]
        let names = groups.map { sources in each && setup.sources.count > 1 ? separatePrefix + sources[0].lastPathComponent + separateSuffix : outputBaseName ?? Self.defaultCompressionName(sources) }
        guard !setup.sources.isEmpty, names.allSatisfy(Self.validOutputName) else { message = "Enter an archive name without path separators."; return }
        beginQueuedRun()
        for (sources, name) in zip(groups, names) {
            jobs.append(ArchiveJob(ArchiveRequest(operation: .compress, sources: sources, destination: destination, format: format, level: level, password: password, splitSizeMB: split, trashOriginals: trashOriginals, encryptFilenames: encryptFilenames, testAfterCreation: testAfterCreation || trashOriginals, metadataPolicy: metadataPolicy, outputBaseName: name)))
        }
        closeSheet(); schedule()
    }
    private func beginQueuedRun() {
        autoCloseRunPending = true
    }
    private func maybeCloseCompletedRun() {
        guard autoCloseRunPending, jobs.isEmpty, !quitWhenIdle, message == nil, nativePanelsOpen == 0,
              sheet == nil, closingSheet == nil, setups.isEmpty, passwords.isEmpty, readyPasswords.isEmpty else { return }
        autoCloseRunPending = false
        didFinishSuccessfully?()
    }
    func beginNativePanel() { nativePanelsOpen += 1 }
    func endNativePanel() { nativePanelsOpen -= 1; maybeCloseCompletedRun() }
    func cancelCompressionSetup() {
        closeSheet()
    }
    func showNextSheet() {
        guard sheet == nil, closingSheet == nil, !quitWhenIdle else { return }
        if !passwords.isEmpty { sheet = .password(passwords.removeFirst()) }
        else if !setups.isEmpty { sheet = setups.removeFirst() }
    }
    func closeSheet() {
        guard let sheet else { return }
        closingSheet = sheet; self.sheet = nil
    }
    func sheetDismissed() {
        if case .password(let gate) = closingSheet ?? sheet,
           !gate.isAnswered, let job = jobs.first(where: { $0.id == gate.jobID }), job.state == .awaitingPassword {
            cancel(job)
        }
        closingSheet = nil
        maybeCloseCompletedRun()
        DispatchQueue.main.async { self.showNextSheet() }
    }
    func answerPassword(_ gate: PasswordGate, value: String?) {
        guard let job = jobs.first(where: { $0.id == gate.jobID }), !job.cancellation.isCancelled else {
            gate.finish(nil); closeSheet(); return
        }
        guard value != nil || gate.isNested else { cancel(job); closeSheet(); return }
        job.state = .readyToResume; job.phase = "Waiting to resume…"
        readyPasswords.append((gate, value))
        closeSheet(); schedule()
    }
    func requestPassword(for job: ArchiveJob, nestedName: String? = nil) -> String? {
        let gate = PasswordGate(job: job, nestedName: nestedName)
        DispatchQueue.main.async {
            if job.cancellation.isCancelled { gate.finish(nil) }
            else {
                job.state = .awaitingPassword; job.phase = nestedName.map { "Password: \($0)" } ?? "Waiting for password"; job.speed = 0
                self.raiseWindow?()
                self.passwords.append(gate); self.showNextSheet(); self.schedule()
            }
        }
        while gate.semaphore.wait(timeout: .now() + 0.2) == .timedOut {
            if job.cancellation.isCancelled { gate.finish(nil); return nil }
        }
        return gate.response
    }
    func schedule() {
        guard !quitWhenIdle else { finishQuitIfReady(); return }
        while runningCount < maxConcurrent {
            let available = cpuCount - jobs.filter { $0.state == .running }.reduce(0) { $0 + $1.threads }
            if let resume = readyPasswords.first,
               let job = jobs.first(where: { $0.id == resume.gate.jobID }) {
                guard job.unrestrictedThreads || available >= job.threads else { break }
                readyPasswords.removeFirst()
                job.state = .running; job.phase = "Resuming…"
                resume.gate.finish(resume.value)
                continue
            }
            guard useAllCores || available > 0, let job = jobs.first(where: { $0.state == .waiting }) else { break }
            job.unrestrictedThreads = useAllCores
            job.threads = useAllCores ? cpuCount : min(available, max(1, cpuCount / maxConcurrent))
            job.state = .running; job.started = Date(); job.phase = "Preparing…"
            let engine = ArchiveEngine(toolsDirectory: toolsDirectory)
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    var request = job.request
                    if request.operation == .compress && job.usedPassword && request.password == nil {
                        guard let password = self.requestPassword(for: job), !password.isEmpty else {
                            job.cancellation.cancel()
                            throw NSError(domain: "Archiver", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cancelled"])
                        }
                        request.password = password
                    }
                    let cleanup = request.trashOriginals && !request.keepDamagedFiles ? try OriginalCleanupPlan.capture(for: request) : nil
                    let report: (EngineProgress) -> Void = { update in
                        DispatchQueue.main.async {
                            guard job.state == .running && !job.isTrashing else { return }
                            job.phase = update.phase; job.fraction = update.fraction
                            job.completedBytes = update.completedBytes; job.speed = update.bytesPerSecond
                        }
                    }
                    let result: ArchiveResult
                    if let pending = job.pendingExtraction {
                        result = try engine.resumeExtraction(pending, cancellation: job.cancellation, progress: report)
                    } else {
                        result = try engine.runResult(request, threads: job.threads, cancellation: job.cancellation, progress: report,
                                                      passwordProvider: { self.requestPassword(for: job) }, nestedPasswordProvider: { self.requestPassword(for: job, nestedName: $0) })
                    }
                    var commitCleanup = false
                    DispatchQueue.main.sync {
                        job.outputs = result.outputs
                        job.pendingExtraction = nil
                        if cleanup != nil && result.warnings.isEmpty && !job.cancellation.isCancelled {
                            job.isTrashing = true; job.phase = "Moving originals to Trash"; job.speed = 0
                            commitCleanup = true
                        }
                    }
                    let cleanupWarnings = commitCleanup ? cleanup!.moveToTrash(protecting: result.outputs, using: self.trashItem) : []
                    let warnings = result.warnings + cleanupWarnings
                    DispatchQueue.main.async {
                        job.isTrashing = false; job.warnings = warnings
                        job.state = job.cancellation.isCancelled ? .cancelled : .completed
                        job.phase = job.state == .completed ? (warnings.isEmpty ? "Complete" : (result.warnings.isEmpty ? "Complete · Trash incomplete" : "Complete · Check warnings")) : "Cancelled"
                        if job.state == .completed && request.keepDamagedFiles { job.phase = "Recovered · Damaged files" }
                        if job.state == .completed { job.fraction = 1 }
                        self.finished(job)
                    }
                } catch {
                    DispatchQueue.main.async {
                        job.state = job.cancellation.isCancelled ? .cancelled : .failed
                        job.phase = job.state == .cancelled ? "Cancelled" : "Failed"
                        if job.state == .failed { job.error = error.localizedDescription }
                        if let retained = error as? ExtractionFinalizationError { job.pendingExtraction = retained.pending }
                        if case ArchiveEngineError.checksum = error {
                            job.canExtractDamaged = job.request.operation == .extract && !job.request.keepDamagedFiles
                        }
                        self.finished(job)
                    }
                }
            }
        }
        objectWillChange.send()
    }
    func finished(_ job: ArchiveJob) {
        if job.state == .failed || !job.warnings.isEmpty { raiseWindow?() }
        job.request.password = nil
        job.elapsed = Date().timeIntervalSince(job.started ?? Date()); job.speed = 0
        passwords.filter { $0.jobID == job.id }.forEach { $0.finish(nil) }
        passwords.removeAll { $0.jobID == job.id }
        readyPasswords.filter { $0.gate.jobID == job.id }.forEach { $0.gate.finish(nil) }
        readyPasswords.removeAll { $0.gate.jobID == job.id }
        if case .password(let gate) = sheet, gate.jobID == job.id { gate.finish(nil); closeSheet() }
        if job.state == .cancelled || (job.state == .completed && job.warnings.isEmpty) { jobs.removeAll { $0.id == job.id } }
        objectWillChange.send(); schedule(); finishQuitIfReady(); maybeCloseCompletedRun()
    }
    func cancel(_ job: ArchiveJob) {
        guard !job.isFinished && !job.isTrashing else { return }
        job.cancellation.cancel()
        if job.state == .waiting { job.state = .cancelled; job.phase = "Cancelled"; job.request.password = nil }
        else { job.phase = "Cancelling…" }
        passwords.filter { $0.jobID == job.id }.forEach { $0.finish(nil) }
        passwords.removeAll { $0.jobID == job.id }
        readyPasswords.filter { $0.gate.jobID == job.id }.forEach { $0.gate.finish(nil) }
        readyPasswords.removeAll { $0.gate.jobID == job.id }
        if case .password(let gate) = sheet, gate.jobID == job.id { gate.finish(nil); closeSheet() }
        if job.state == .cancelled { jobs.removeAll { $0.id == job.id } }
        objectWillChange.send(); schedule(); maybeCloseCompletedRun()
    }
    func retry(_ job: ArchiveJob) {
        guard job.state == .failed || job.state == .cancelled else { return }
        beginQueuedRun()
        job.cancellation = CancellationToken(); job.state = .waiting; job.phase = "Waiting"
        job.error = nil; job.fraction = nil; job.elapsed = 0; job.completedBytes = 0; job.outputs = []; job.isTrashing = false; job.warnings = []; job.canExtractDamaged = false
        schedule()
    }
    func extractDamaged(_ job: ArchiveJob) {
        guard job.state == .failed, job.canExtractDamaged, job.request.operation == .extract else { return }
        job.request.keepDamagedFiles = true
        job.request.trashOriginals = false
        retry(job)
    }
    func dismiss(_ job: ArchiveJob) {
        guard job.isFinished else { return }
        jobs.removeAll { $0.id == job.id }
        maybeCloseCompletedRun()
    }
    func cancelAllAndQuit() {
        quitWhenIdle = true
        setups.removeAll()
        passwords.forEach { $0.finish(nil) }; passwords.removeAll()
        readyPasswords.forEach { $0.gate.finish(nil) }; readyPasswords.removeAll()
        if case .password(let gate) = closingSheet { gate.finish(nil) }
        if case .password(let gate) = sheet { gate.finish(nil) }
        closeSheet()
        for job in jobs where !job.isFinished { cancel(job) }
        finishQuitIfReady()
    }
    private func finishQuitIfReady() { if quitWhenIdle && !hasUnfinished { NSApp.reply(toApplicationShouldTerminate: true) } }
    func reveal(_ job: ArchiveJob) { NSWorkspace.shared.activateFileViewerSelecting(job.outputs.isEmpty ? (job.pendingExtraction.map { [$0.workDirectory] } ?? job.request.sources) : job.outputs) }
}

private enum HandoffError: LocalizedError {
    case invalid
    var errorDescription: String? { "The request must be a private, valid request created by Archiver’s Finder action." }
}

struct QueueWindowLayout: Equatable {
    let compact: Bool
    var progressHeight: CGFloat = 104
    var progressTitle = "Extracting"
    var contentSize: NSSize { compact ? NSSize(width: 440, height: min(440, max(104, progressHeight))) : NSSize(width: 620, height: 480) }
    var minimumSize: NSSize { compact ? NSSize(width: 440, height: 104) : NSSize(width: 540, height: 380) }

    // Return false while a sheet is attached; its dismissal applies the latest layout.
    @discardableResult func apply(to window: NSWindow) -> Bool {
        guard window.attachedSheet == nil else { return false }
        window.title = compact ? progressTitle : "Archiver"
        window.contentMinSize = minimumSize
        window.contentMaxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let oldFrame = window.frame
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: contentSize))
        frame.origin = NSPoint(x: oldFrame.minX, y: oldFrame.maxY - frame.height)
        window.setFrame(frame, display: true)
        return true
    }
}

private struct ProgressContentHeight: PreferenceKey {
    static var defaultValue: CGFloat = 104
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct QueueView: View {
    @ObservedObject var queue: ArchiveQueue
    @State private var dropTarget = false
    @State private var progressHeight: CGFloat = 104
    var layoutChanged: ((QueueWindowLayout) -> Void)?
    private var compact: Bool { !queue.jobs.isEmpty }
    private var layout: QueueWindowLayout {
        let minimumRowsHeight = CGFloat(queue.jobs.count * 100 + max(0, queue.jobs.count - 1))
        let title = queue.jobs.allSatisfy { $0.request.operation == .compress } ? "Compressing"
            : queue.jobs.allSatisfy { $0.request.operation == .extract } ? "Extracting" : "Archiver"
        return QueueWindowLayout(compact: compact, progressHeight: compact ? max(progressHeight, minimumRowsHeight) : 104, progressTitle: title)
    }
    var body: some View {
        Group {
            if compact {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(queue.jobs) { job in
                            JobRow(job: job, compact: true, cancel: { queue.cancel(job) }, retry: { queue.retry(job) }, extractDamaged: { queue.extractDamaged(job) }, reveal: { queue.reveal(job) }, dismiss: { queue.dismiss(job) })
                            if job.id != queue.jobs.last?.id { Divider().padding(.horizontal, 16) }
                        }
                    }
                    .background(GeometryReader { geometry in Color.clear.preference(key: ProgressContentHeight.self, value: geometry.size.height) })
                }
                .onPreferenceChange(ProgressContentHeight.self) { progressHeight = ceil($0) }
            } else { fullQueue }
        }
        .frame(minWidth: layout.minimumSize.width, idealWidth: layout.contentSize.width, maxWidth: .infinity, minHeight: layout.minimumSize.height, idealHeight: layout.contentSize.height, maxHeight: .infinity)
        .onAppear { layoutChanged?(layout) }
        .onChange(of: layout) { layoutChanged?($0) }
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay { if dropTarget { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 3).padding(5).allowsHitTesting(false) } }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $dropTarget) { providers in
            let group = DispatchGroup(); let lock = NSLock(); var urls: [URL] = []
            for provider in providers {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                    if let url { lock.lock(); urls.append(url); lock.unlock() }; group.leave()
                }
            }
            group.notify(queue: .main) { queue.open(urls) }
            return !providers.isEmpty
        }
        .sheet(item: $queue.sheet, onDismiss: { queue.sheetDismissed() }) { sheet in
            switch sheet {
            case .compress(let setup): CompressionView(queue: queue, setup: setup)
            case .extract(let setup): ExtractionSetupView(queue: queue, setup: setup)
            case .password(let gate): PasswordView(queue: queue, gate: gate)
            }
        }
        .alert("Archiver", isPresented: Binding(get: { queue.message != nil }, set: { if !$0 { queue.message = nil } })) {
            Button("OK", role: .cancel) { queue.message = nil }
        } message: { Text(queue.message ?? "") }
    }
    private var fullQueue: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "archivebox.fill").font(.system(size: 25)).foregroundStyle(Color.accentColor).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Archiver").font(.title2.weight(.semibold))
                    Text(queue.hasUnfinished ? "\(queue.runningCount) running · \(queue.jobs.filter { !$0.isFinished && $0.state != .running }.count) waiting" : "Compress and extract, without quarantine.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    ForEach(1...4, id: \.self) { count in
                        Button { queue.maxConcurrent = count } label: {
                            if queue.maxConcurrent == count { Label("\(count) at a time", systemImage: "checkmark") }
                            else { Text("\(count) at a time") }
                        }
                    }
                    Divider()
                    Toggle("Use all cores per job", isOn: $queue.useAllCores)
                } label: { Label("\(queue.maxConcurrent) at a time", systemImage: "square.stack.3d.up") }
                .menuStyle(.borderlessButton).fixedSize().help("Maximum simultaneous operations")
            }.padding(20)
            Divider()
            if queue.jobs.isEmpty {
                VStack(spacing: 13) {
                    Image(systemName: "tray.and.arrow.down").font(.system(size: 42, weight: .light)).foregroundStyle(.secondary)
                    Text("Drop archives, files, or folders").font(.title3.weight(.medium))
                    Text("Archives extract right away. Files and folders open compression options.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 320)
                    HStack(spacing: 10) {
                        Button("Compress…") { queue.chooseFiles(extract: false) }.buttonStyle(.borderedProminent)
                        Button("Extract…") { queue.chooseFiles(extract: true) }
                    }.padding(.top, 4)
                    Text("7z · RAR · ZIP · TAR and more").font(.caption).foregroundStyle(.secondary).padding(.top, 4)
                }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(28)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(queue.jobs) { job in
                            JobRow(job: job, cancel: { queue.cancel(job) }, retry: { queue.retry(job) }, extractDamaged: { queue.extractDamaged(job) }, reveal: { queue.reveal(job) }, dismiss: { queue.dismiss(job) })
                            if job.id != queue.jobs.last?.id { Divider().padding(.leading, 58) }
                        }
                    }
                }
            }
            Divider()
            HStack(spacing: 10) {
                if !queue.jobs.isEmpty {
                    Button("Compress…") { queue.chooseFiles(extract: false) }
                    Button("Extract…") { queue.chooseFiles(extract: true) }
                }
                Menu {
                    Button("Beside the archives") { queue.extractionDestinationPath = nil }
                    Button("Choose Folder…") { queue.chooseExtractionDestination() }
                    Divider()
                    Picker("Layout", selection: $queue.extractionFolderMode) {
                        ForEach(ExtractionFolderMode.allCases, id: \.rawValue) { Text($0.rawValue).tag($0) }
                    }
                    Toggle("Extract archives within archives", isOn: $queue.extractNestedArchives)
                    Toggle("Move originals to Trash after extraction", isOn: $queue.trashExtractionOriginals)
                    if let destination = queue.extractionDestination {
                        Divider()
                        Text(destination.path)
                    }
                } label: {
                    Label("Extraction Options", systemImage: "folder")
                }.help("Choose the extraction destination and whether originals move to Trash").fixedSize()
                Spacer()
                if queue.jobs.isEmpty { Text(queue.trashExtractionOriginals ? "Extraction moves archives to Trash" : "Extraction keeps originals").font(.caption).foregroundStyle(.secondary) }
            }.padding(.horizontal, 20).padding(.vertical, 12)
        }
    }
}

private struct JobRow: View {
    @ObservedObject var job: ArchiveJob
    var compact = false
    let cancel: () -> Void
    let retry: () -> Void
    let extractDamaged: () -> Void
    let reveal: () -> Void
    let dismiss: () -> Void
    private var icon: String {
        switch job.state {
        case .completed: return job.warnings.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
        case .failed: return "exclamationmark.circle.fill"
        case .cancelled: return "xmark.circle"
        default: return job.request.operation == .extract ? "archivebox" : "doc.zipper"
        }
    }
    private var statusColor: Color { job.state == .failed ? .red : job.state == .completed ? (job.warnings.isEmpty ? .green : .orange) : .secondary }
    private var elapsed: String { let seconds = Int(job.elapsed); return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) : String(format: "%d:%02d", seconds / 60, seconds % 60) }
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if !compact { Image(systemName: icon).font(.system(size: 22)).foregroundStyle(statusColor).frame(width: 26).padding(.top, 3).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline) {
                    Text(job.name).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle).help(job.request.sources.map(\.path).joined(separator: "\n"))
                    Spacer(minLength: 8)
                    if !compact { Text(job.operationLabel).font(.caption).foregroundStyle(.secondary) }
                }
                if job.state == .running {
                    if let fraction = job.fraction { ProgressView(value: fraction).accessibilityLabel("\(job.name) progress") }
                    else { ProgressView().progressViewStyle(.linear).accessibilityLabel("\(job.name) progress") }
                }
                HStack(spacing: 8) {
                    Text(job.phase).foregroundStyle(statusColor).lineLimit(1)
                    Spacer(minLength: 0)
                    if !job.isFinished || job.state == .completed {
                        if job.completedBytes > 0 { Text(ByteCountFormatter.string(fromByteCount: job.completedBytes, countStyle: .file) + " written") }
                        if job.speed > 0 { Text(ByteCountFormatter.string(fromByteCount: Int64(job.speed), countStyle: .file) + "/s") }
                        Text(elapsed).monospacedDigit()
                    }
                }.font(.caption).foregroundStyle(.secondary)
                if let error = job.error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
                if job.canExtractDamaged {
                    Button("Extract anyway — keep damaged files", action: extractDamaged)
                        .buttonStyle(.bordered).controlSize(.small)
                    Text("Files may be damaged or incomplete. Original archives will be kept.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array(job.warnings.enumerated()), id: \.offset) { warning in
                    Text(warning.element).font(.caption).foregroundStyle(.primary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            Group {
                if !job.isFinished {
                    Button(action: cancel) { Image(systemName: "xmark.circle.fill") }.help(job.isTrashing ? "Finishing the move to Trash" : "Cancel \(job.name)").accessibilityLabel("Cancel \(job.name)").disabled(job.isTrashing)
                } else if job.state == .failed || job.state == .cancelled {
                    if !job.outputs.isEmpty { Button(action: reveal) { Image(systemName: "magnifyingglass") }.help("Show result in Finder").accessibilityLabel("Show \(job.name) in Finder") }
                    Button(action: retry) { Image(systemName: "arrow.clockwise") }.help("Retry \(job.name)").accessibilityLabel("Retry \(job.name)")
                } else {
                    Button(action: reveal) { Image(systemName: "magnifyingglass") }.help("Show result in Finder").accessibilityLabel("Show \(job.name) in Finder")
                }
                if job.isFinished { Button(action: dismiss) { Image(systemName: "xmark") }.help("Dismiss \(job.name)").accessibilityLabel("Dismiss \(job.name)") }
            }.buttonStyle(.borderless).font(.system(size: 15)).padding(.top, 2)
        }.padding(.horizontal, compact ? 16 : 20).padding(.vertical, compact ? 14 : 16)
            .frame(minHeight: compact ? 100 : 0)
    }
}

struct CompressionView: View {
    @ObservedObject var queue: ArchiveQueue
    let setup: CompressionSetup
    @AppStorage("compressEach") private var each = false
    @AppStorage("compressionFormat") private var formatValue = ArchiveFormat.zip.rawValue
    @AppStorage("compressionLevel") private var levelValue = CompressionLevel.balanced.rawValue
    @AppStorage("trashCompressionOriginals") private var trashOriginals = false
    @AppStorage("encryptFilenames") private var encryptFilenames = true
    @AppStorage("compressionDestination") private var destinationPath: String?
    @AppStorage("testAfterCreation") private var testAfterCreation = true
    @AppStorage("compressionMetadataPolicy") private var metadataValue = ArchiveMetadataPolicy.cleanSharing.rawValue
    @AppStorage("separateArchivePrefix") private var separatePrefix = ""
    @AppStorage("separateArchiveSuffix") private var separateSuffix = ""
    @State private var outputName: String
    @State private var password = ""
    @State private var confirmation = ""
    @State private var splitEnabled = false
    @State private var splitSize = "100"
    private var format: ArchiveFormat { ArchiveFormat(rawValue: formatValue) ?? .zip }
    private var level: CompressionLevel { CompressionLevel(rawValue: levelValue) ?? .balanced }
    private var destination: URL? { destinationPath.map { URL(fileURLWithPath: $0, isDirectory: true) } }
    private var formatValidation: String? { ArchiveQueue.compressionValidation(sources: setup.sources, each: each, format: format) }
    private var invalidPassword: Bool { format.supportsPassword && password != confirmation }
    private var invalidSplit: Bool { format.supportsSplit && splitEnabled && (Int(splitSize).map { $0 <= 0 || $0 > 2_000_000 } ?? true) }
    private var invalidName: Bool { each && setup.sources.count > 1 ? setup.sources.contains { !ArchiveQueue.validOutputName(separatePrefix + $0.lastPathComponent + separateSuffix) } : !ArchiveQueue.validOutputName(outputName) }
    init(queue: ArchiveQueue, setup: CompressionSetup) {
        self.queue = queue; self.setup = setup
        _outputName = State(initialValue: ArchiveQueue.defaultCompressionName(setup.sources))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "doc.zipper").font(.system(size: 28)).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Compress \(setup.sources.count == 1 ? setup.sources[0].lastPathComponent : "\(setup.sources.count) items")").font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    Text("Choose how to package your files.").font(.callout).foregroundStyle(.secondary)
                }
            }
            Form {
                Picker("Archive mode", selection: $each) { Text("One combined archive").tag(false); Text("Each item separately").tag(true) }
                    .pickerStyle(.segmented)
                if each && setup.sources.count > 1 {
                    TextField("Name prefix (optional)", text: $separatePrefix)
                    TextField("Name suffix (optional)", text: $separateSuffix)
                } else { TextField("Archive name", text: $outputName) }
                Text("The format extension is added automatically.").font(.caption).foregroundStyle(.secondary)
                if invalidName { Text("Enter a name without path separators.").font(.caption).foregroundStyle(.red) }
                Picker("Format", selection: $formatValue) { ForEach(ArchiveFormat.allCases, id: \.rawValue) { Text($0.rawValue).tag($0.rawValue) } }
                Picker("Compression", selection: $levelValue) { ForEach(CompressionLevel.allCases, id: \.rawValue) { Text($0.rawValue).tag($0.rawValue) } }.disabled(format == .tar)
                if let formatValidation { Text(formatValidation).font(.caption).foregroundStyle(.red) }
                else if let container = format.multiFileFormat { Text("Creates one .\(format.suffix) file per source file. Use \(container.rawValue) for folders or a combined archive.").font(.caption).foregroundStyle(.secondary) }
                HStack {
                    Text("Save to")
                    Spacer()
                    Text(destination?.lastPathComponent ?? "Beside the originals").foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(destination?.path ?? "Each archive is saved beside its source files.")
                    Button("Choose…") { chooseDestination() }
                    if destination != nil { Button { destinationPath = nil } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.borderless).help("Save beside originals").accessibilityLabel("Reset destination for \(setup.sources.count == 1 ? setup.sources[0].lastPathComponent : "\(setup.sources.count) items") to beside originals") }
                }
                Divider().padding(.vertical, 4)
                SecureField("Password (optional)", text: $password).textFieldStyle(.roundedBorder).disabled(!format.supportsPassword)
                SecureField("Confirm password", text: $confirmation).textFieldStyle(.roundedBorder).disabled(!format.supportsPassword || password.isEmpty)
                if invalidPassword { Text("Passwords must match.").font(.caption).foregroundStyle(.red) }
                if !format.supportsPassword {
                    HStack {
                        Text("\(format.rawValue) doesn’t support passwords.").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Use 7z") { formatValue = ArchiveFormat.sevenZip.rawValue }
                    }
                }
                Toggle("Encrypt filenames", isOn: $encryptFilenames).disabled(format != .sevenZip || password.isEmpty)
                if format == .zip { Text("ZIP filenames remain visible. Choose 7z with a password to hide filenames.").font(.caption).foregroundStyle(.secondary) }
                else if format != .sevenZip { Text("Choose 7z and enter a password to encrypt filenames.").font(.caption).foregroundStyle(.secondary) }
                else if password.isEmpty { Text("Enter a password to enable filename encryption.").font(.caption).foregroundStyle(.secondary) }
                HStack {
                    Toggle("Split into parts", isOn: $splitEnabled).disabled(!format.supportsSplit)
                    Spacer()
                    TextField("Size", text: $splitSize).frame(width: 75).multilineTextAlignment(.trailing).disabled(!format.supportsSplit || !splitEnabled)
                    Text("MB").foregroundStyle(.secondary)
                }
                if invalidSplit { Text("Enter a whole number from 1 to 2,000,000 MB.").font(.caption).foregroundStyle(.red) }
                Picker("Metadata", selection: $metadataValue) { ForEach(ArchiveMetadataPolicy.allCases, id: \.rawValue) { Text($0.rawValue).tag($0.rawValue) } }
                Text("Clean sharing omits Mac metadata and sidecar files. Originals are unchanged.").font(.caption).foregroundStyle(.secondary)
                Toggle("Test archive after compression", isOn: Binding(get: { testAfterCreation || trashOriginals }, set: { testAfterCreation = $0 })).disabled(trashOriginals)
                if trashOriginals { Text("Archive testing is required before moving originals to Trash.").font(.caption).foregroundStyle(.secondary) }
                Toggle("Move originals to Trash after compression", isOn: $trashOriginals)
            }.formStyle(.grouped).frame(maxHeight: 560)
            HStack {
                Text(each ? "\(setup.sources.count) separate archive\(setup.sources.count == 1 ? "" : "s")" : "One archive containing all selected items").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { queue.cancelCompressionSetup() }.keyboardShortcut(.cancelAction)
                Button("Compress") { queue.enqueueCompression(setup, each: each, format: format, level: level, destination: destination, password: format.supportsPassword && !password.isEmpty ? password : nil, split: format.supportsSplit && splitEnabled ? Int(splitSize) : nil, trashOriginals: trashOriginals, encryptFilenames: encryptFilenames, testAfterCreation: testAfterCreation, metadataPolicy: ArchiveMetadataPolicy(rawValue: metadataValue) ?? .cleanSharing, outputBaseName: outputName, separatePrefix: separatePrefix, separateSuffix: separateSuffix) }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(invalidPassword || invalidSplit || invalidName || formatValidation != nil)
            }
        }.padding(22).frame(width: 510)
    }
    private func chooseDestination() {
        let panel = NSOpenPanel(); panel.title = "Save archives to"; panel.prompt = "Choose"
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        queue.beginNativePanel()
        panel.begin {
            defer { queue.endNativePanel() }
            if $0 == .OK { destinationPath = panel.url?.path }
        }
    }
}

private struct PasswordView: View {
    @ObservedObject var queue: ArchiveQueue
    let gate: PasswordGate
    @State private var password = ""
    @FocusState private var focused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Password required", systemImage: "lock.fill").font(.title3.weight(.semibold))
            Text(gate.operation == .compress ? "Enter the password again to retry compression of \(gate.name)." : "Enter the password for \(gate.name). If a previous password was incorrect, try again.").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            SecureField("Password", text: $password).focused($focused).onSubmit(submit)
            HStack {
                Spacer()
                Button(gate.isNested ? "Cancel Job" : "Cancel") { if let job = queue.jobs.first(where: { $0.id == gate.jobID }) { queue.cancel(job) }; queue.closeSheet() }.keyboardShortcut(.cancelAction)
                if gate.isNested { Button("Skip Archive") { queue.answerPassword(gate, value: nil) } }
                Button(gate.operation == .compress ? "Compress" : "Extract", action: submit).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(gate.operation == .compress && password.isEmpty)
            }
        }.padding(24).frame(width: 400).interactiveDismissDisabled().onAppear { focused = true }
    }
    private func submit() { queue.answerPassword(gate, value: password) }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    let queue = ArchiveQueue()
    var window: NSWindow?
    private var settingDefaults = false
    private var pendingLayout: QueueWindowLayout?
    private var appliedLayout: QueueWindowLayout?
    private var sheetObserver: NSObjectProtocol?
    private func updateWindowLayout(_ layout: QueueWindowLayout) {
        pendingLayout = layout
        guard let window, layout != appliedLayout, layout.apply(to: window) else { return }
        appliedLayout = layout
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 480), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Archiver"; window.contentMinSize = NSSize(width: 540, height: 380)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: QueueView(queue: queue, layoutChanged: { [weak self] in self?.updateWindowLayout($0) }))
        window.center(); self.window = window
        sheetObserver = NotificationCenter.default.addObserver(forName: NSWindow.didEndSheetNotification, object: window, queue: .main) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, let layout = self.pendingLayout else { return }
                self.appliedLayout = nil // A wider sheet can expand its parent without changing the layout.
                self.updateWindowLayout(layout)
            }
        }
        queue.raiseWindow = { [weak self] in self?.showWindow() }
        queue.didFinishSuccessfully = { NSApp.terminate(nil) }
        showWindow()
        let paths = CommandLine.arguments.dropFirst().filter { $0.hasPrefix("/") }
        if !paths.isEmpty { queue.open(paths.map { URL(fileURLWithPath: $0) }) }
        if CommandLine.arguments.contains("--make-default") { DispatchQueue.main.async { self.makeDefaultArchiveApp() } }
    }
    func application(_ application: NSApplication, open urls: [URL]) { queue.open(urls); showWindow() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showWindow(); return true }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !queue.hasUnfinished }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard queue.hasUnfinished else { return .terminateNow }
        if queue.quitWhenIdle { return .terminateLater }
        let alert = NSAlert(); alert.messageText = "Archive operations are still running"
        alert.informativeText = "Keep Archiver running, or cancel the remaining operations and quit. Any move to Trash already in progress will finish before Archiver quits."
        alert.addButton(withTitle: "Keep Running"); alert.addButton(withTitle: "Cancel Jobs and Quit")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        DispatchQueue.main.async { self.queue.cancelAllAndQuit() }
        return .terminateLater
    }
    func makeDefaultArchiveApp() {
        showWindow()
        guard !settingDefaults else { return }
        guard let appID = Bundle.main.bundleIdentifier, Bundle.main.bundleURL.pathExtension == "app" else {
            queue.message = "Install and open Archiver.app before making it the default archive app."; return
        }
        settingDefaults = true
        let extensions = ["zip", "7z", "rar", "tar"]
        func isDefault(_ type: UTType) -> Bool {
            NSWorkspace.shared.urlForApplication(toOpen: type).flatMap { Bundle(url: $0)?.bundleIdentifier } == appID
        }
        func next(_ index: Int) {
            guard index < extensions.count else {
                self.settingDefaults = false
                let verified = extensions.allSatisfy { UTType(filenameExtension: $0).map(isDefault) == true }
                self.queue.message = verified ? "Archiver is now the default app for ZIP, 7z, RAR, and TAR archives." : "macOS hasn’t confirmed every archive default. Try Make Default Archive App again."
                return
            }
            let ext = extensions[index]
            guard let type = UTType(filenameExtension: ext) else {
                self.settingDefaults = false; self.queue.message = "Couldn’t resolve the \(ext.uppercased()) archive type."; return
            }
            if isDefault(type) { next(index + 1); return }
            NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpen: type) { error in
                DispatchQueue.main.async {
                    if let error { self.settingDefaults = false; self.queue.message = "Couldn’t make Archiver the default for \(ext.uppercased()): \(error.localizedDescription)"; return }
                    guard isDefault(type) else { self.settingDefaults = false; self.queue.message = "macOS hasn’t confirmed Archiver as the default for \(ext.uppercased()). Complete the system confirmation and try again."; return }
                    next(index + 1)
                }
            }
        }
        next(0)
    }
    func showWindow() { window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
}

@main
struct ArchiverApplication: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene {
        Settings { SettingsView(queue: delegate.queue, makeDefault: delegate.makeDefaultArchiveApp) }
            // The queue window is managed by AppDelegate. Settings opens only on request.
            .defaultLaunchBehavior(.suppressed)
            .restorationBehavior(.disabled)
            .commands {
                CommandGroup(replacing: .newItem) {
                    Button("Compress…") { delegate.showWindow(); delegate.queue.chooseFiles(extract: false) }.keyboardShortcut("n")
                    Button("Extract…") { delegate.showWindow(); delegate.queue.chooseFiles(extract: true) }.keyboardShortcut("o")
                    Divider()
                    Button("Make Default Archive App…") { delegate.makeDefaultArchiveApp() }
                }
                CommandGroup(after: .windowArrangement) { Button("Show Archiver") { delegate.showWindow() }.keyboardShortcut("0") }
            }
    }
}
