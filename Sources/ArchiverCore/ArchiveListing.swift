import Foundation

/// Inspect every entry without retaining the archive's entire technical listing.
final class ArchiveListingValidator {
    private let engine: ArchiveEngine
    private let preserveExternalSymbolicLinks: Bool
    private var pending = Data()
    private var foundEntries = false
    private var path: String?
    private var symbolicLink: String?
    private var hardLink: String?

    init(engine: ArchiveEngine, preserveExternalSymbolicLinks: Bool = false) {
        self.engine = engine
        self.preserveExternalSymbolicLinks = preserveExternalSymbolicLinks
    }

    func consume(_ data: Data) throws {
        var start = data.startIndex
        for index in data.indices where data[index] == 10 {
            try append(data[start..<index])
            try consumeLine()
            start = data.index(after: index)
        }
        try append(data[start...])
    }

    func finish() throws {
        if !pending.isEmpty { try consumeLine() }
        guard foundEntries else { throw ArchiveEngineError.invalid("The archive contents could not be inspected.") }
        try finishEntry()
    }

    private func append(_ data: Data.SubSequence) throws {
        // Bound individual fields, rather than the number of files in an archive.
        guard pending.count + data.count <= 1024 * 1024 else {
            throw ArchiveEngineError.process("An archive listing entry is too long to inspect safely.")
        }
        pending.append(data)
    }

    private func consumeLine() throws {
        if pending.last == 13 { pending.removeLast() }
        let line = String(decoding: pending, as: UTF8.self)
        pending.removeAll(keepingCapacity: true)
        if !foundEntries {
            if line == "----------" { foundEntries = true }
            return
        }
        if line.isEmpty { try finishEntry(); return }
        guard let separator = line.range(of: " = ") else { return }
        let key = line[..<separator.lowerBound], value = String(line[separator.upperBound...])
        switch key {
        case "Path": try engine.validateRelative(value); path = value
        case "Symbolic Link": symbolicLink = value
        case "Hard Link": hardLink = value
        default: break
        }
    }

    private func finishEntry() throws {
        if let path {
            if !preserveExternalSymbolicLinks, let symbolicLink, !symbolicLink.isEmpty { try engine.validateLink(symbolicLink, path: path) }
            if let hardLink, !hardLink.isEmpty { try engine.validateRelative(hardLink) }
        }
        path = nil; symbolicLink = nil; hardLink = nil
    }
}
