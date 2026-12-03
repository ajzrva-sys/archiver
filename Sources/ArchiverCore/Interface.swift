import Foundation

public enum ArchiveOperation: String, Codable { case compress, extract }
public enum ArchiveFormat: String, Codable, CaseIterable {
    case zip = "ZIP", sevenZip = "7z", tar = "TAR", tarGzip = "TAR.GZ", tarBzip2 = "TAR.BZ2", tarBz3 = "TAR.BZ3", tarXz = "TAR.XZ", tarZstd = "TAR.ZST", bz3 = "BZ3", zstd = "ZSTD"
    public var suffix: String { switch self { case .sevenZip: return "7z"; case .zstd: return "zst"; default: return rawValue.lowercased() } }
    public var supportsPassword: Bool { self == .zip || self == .sevenZip }
    public var supportsSplit: Bool { supportsPassword }
    /// Set for codecs that store one regular file. The value is the format that can store folders and combined selections.
    public var multiFileFormat: ArchiveFormat? {
        switch self {
        case .bz3: return .tarBz3
        case .zstd: return .tarZstd
        default: return nil
        }
    }
}
public enum CompressionLevel: String, Codable, CaseIterable { case fast = "Fast", balanced = "Balanced", smallest = "Smallest" }
public enum ArchiveMetadataPolicy: String, Codable, CaseIterable { case cleanSharing = "Clean sharing", preserve = "Preserve metadata" }
public enum ExtractionFolderMode: String, Codable, CaseIterable { case named = "Named folder", smart = "Smart layout" }
public struct ArchiveResult {
    public var outputs: [URL]
    public var warnings: [String]
    public init(outputs: [URL], warnings: [String] = []) { self.outputs = outputs; self.warnings = warnings }
}
public struct ArchiveRequest {
    public var operation: ArchiveOperation
    public var sources: [URL]
    public var destination: URL?
    public var format: ArchiveFormat
    public var level: CompressionLevel
    public var password: String?
    public var splitSizeMB: Int?
    public var trashOriginals: Bool
    public var encryptFilenames: Bool
    public var testAfterCreation: Bool
    public var metadataPolicy: ArchiveMetadataPolicy
    public var extractionFolderMode: ExtractionFolderMode
    public var extractNestedArchives: Bool
    public var outputBaseName: String?
    /// Explicit recovery for a previously reported checksum failure; never a saved default.
    public var keepDamagedFiles = false
    public init(operation: ArchiveOperation, sources: [URL], destination: URL? = nil, format: ArchiveFormat = .zip, level: CompressionLevel = .balanced, password: String? = nil, splitSizeMB: Int? = nil, trashOriginals: Bool = false, encryptFilenames: Bool = true, testAfterCreation: Bool = true, metadataPolicy: ArchiveMetadataPolicy = .cleanSharing, extractionFolderMode: ExtractionFolderMode = .named, extractNestedArchives: Bool = false, outputBaseName: String? = nil) {
        self.operation = operation; self.sources = sources; self.destination = destination; self.format = format; self.level = level; self.password = password; self.splitSizeMB = splitSizeMB; self.trashOriginals = trashOriginals; self.encryptFilenames = encryptFilenames
        self.testAfterCreation = testAfterCreation; self.metadataPolicy = metadataPolicy; self.extractionFolderMode = extractionFolderMode; self.extractNestedArchives = extractNestedArchives; self.outputBaseName = outputBaseName
    }
}
public struct EngineProgress {
    public var phase: String
    public var fraction: Double?
    public var completedBytes: Int64
    public var bytesPerSecond: Double
    public init(phase: String, fraction: Double? = nil, completedBytes: Int64 = 0, bytesPerSecond: Double = 0) {
        self.phase = phase; self.fraction = fraction; self.completedBytes = completedBytes; self.bytesPerSecond = bytesPerSecond
    }
}
public struct ArchiveHandoff: Codable {
    public var version: Int = 1
    public var operation: ArchiveOperation
    public var paths: [String]
    public init(operation: ArchiveOperation, paths: [String]) { self.operation = operation; self.paths = paths }
    public static var inbox: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Archiver/Inbox", isDirectory: true) }
}
