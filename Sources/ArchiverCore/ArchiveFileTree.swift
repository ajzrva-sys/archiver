import Foundation
import Darwin

/// Foundation omits AppleDouble entries on macOS. Archive validation must see every entry.
func archiveDirectoryChildren(_ directory: URL) throws -> [URL] {
    let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: directory.path]) }
    guard let stream = fdopendir(fd) else { let error = errno; close(fd); throw NSError(domain: NSPOSIXErrorDomain, code: Int(error)) }
    defer { closedir(stream) }
    var result: [URL] = []
    while true {
        errno = 0
        guard let entry = readdir(stream) else {
            if errno != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            break
        }
        let name = withUnsafePointer(to: &entry.pointee.d_name) { value in
            value.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
        }
        if name != "." && name != ".." { result.append(directory.appendingPathComponent(name)) }
    }
    return result
}

func archiveTreeEntries(_ root: URL, cancellation: CancellationToken) throws -> [URL] {
    var directories = [root], result: [URL] = []
    while let directory = directories.popLast() {
        try checkTreeCancellation(cancellation)
        for child in try archiveDirectoryChildren(directory) {
            try checkTreeCancellation(cancellation)
            var info = stat()
            guard lstat(child.path, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: child.path]) }
            result.append(child)
            if info.st_mode & mode_t(S_IFMT) == S_IFDIR { directories.append(child) }
        }
    }
    return result
}

private func checkTreeCancellation(_ cancellation: CancellationToken) throws {
    if cancellation.isCancelled { throw ArchiveEngineError.cancelled }
}
