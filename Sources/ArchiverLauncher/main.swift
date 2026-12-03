import AppKit
import ArchiverCore
import Darwin

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("Archiver: " + message + "\n").utf8)); exit(1)
}
var arguments = Array(CommandLine.arguments.dropFirst())
guard let first = arguments.first, let operation = ArchiveOperation(rawValue: first) else {
    fail("Usage: archiver compress|extract -- <files or folders>")
}
arguments.removeFirst()
if arguments.first == "--" { arguments.removeFirst() }
guard !arguments.isEmpty, arguments.count <= 4096 else { fail("Select between 1 and 4096 items.") }
let urls = arguments.map { URL(fileURLWithPath: $0).standardizedFileURL }
for url in urls {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { fail("The selected item no longer exists: \(url.lastPathComponent)") }
}
let inbox = ArchiveHandoff.inbox
do {
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var info = stat()
    guard lstat(inbox.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { fail("The request inbox is not a private directory.") }
    guard chmod(inbox.path, 0o700) == 0 else { fail("Cannot secure the request inbox.") }
    let request = ArchiveHandoff(operation: operation, paths: urls.map(\.path))
    let data = try JSONEncoder().encode(request)
    guard data.count <= 4 * 1024 * 1024 else { fail("The selection is too large to send.") }
    let file = inbox.appendingPathComponent(UUID().uuidString + ".archiverrequest")
    let fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { fail("Cannot create a private request.") }
    var writeError = false
    data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
            let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
            if count < 0 { if errno == EINTR { continue }; writeError = true; break }
            if count == 0 { writeError = true; break }
            offset += count
        }
    }
    close(fd)
    if writeError { try? FileManager.default.removeItem(at: file); fail("Cannot save the request.") }
    // Resolve the enclosing app so this launcher works before and after installation.
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    var app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    if app.pathExtension != "app" { app = URL(fileURLWithPath: "/Applications/Archiver.app") }
    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    config.createsNewApplicationInstance = false
    var complete = false
    var error: Error?
    NSWorkspace.shared.open([file], withApplicationAt: app, configuration: config) { _, failure in
        error = failure; complete = true
    }
    let deadline = Date().addingTimeInterval(20)
    while !complete && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
    if let error { try? FileManager.default.removeItem(at: file); fail(error.localizedDescription) }
    guard complete else { fail("Timed out opening the app. Your request remains in the private inbox.") }
} catch { fail(error.localizedDescription) }
