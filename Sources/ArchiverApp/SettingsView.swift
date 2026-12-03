import AppKit
import SwiftUI
import ArchiverCore

struct SettingsView: View {
    @ObservedObject var queue: ArchiveQueue
    let makeDefault: () -> Void
    @AppStorage("compressEach") private var each = false
    @AppStorage("compressionFormat") private var formatValue = ArchiveFormat.zip.rawValue
    @AppStorage("compressionLevel") private var levelValue = CompressionLevel.balanced.rawValue
    @AppStorage("compressionDestination") private var compressionDestinationPath: String?
    @AppStorage("trashCompressionOriginals") private var trashCompressionOriginals = false
    @AppStorage("encryptFilenames") private var encryptFilenames = true
    @AppStorage("testAfterCreation") private var testAfterCreation = true
    @AppStorage("compressionMetadataPolicy") private var metadataValue = ArchiveMetadataPolicy.cleanSharing.rawValue
    @AppStorage("separateArchivePrefix") private var separatePrefix = ""
    @AppStorage("separateArchiveSuffix") private var separateSuffix = ""

    private var format: ArchiveFormat { ArchiveFormat(rawValue: formatValue) ?? .zip }

    var body: some View {
        TabView {
            Form {
                Section("Queue") {
                    Picker("Simultaneous jobs", selection: $queue.maxConcurrent) {
                        ForEach(1...4, id: \.self) { Text("\($0)").tag($0) }
                    }
                    Toggle("Use all cores per job", isOn: $queue.useAllCores)
                    Text("Turn off to share available cores between jobs. Some archive formats extract on a single core.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Finder") {
                    Button("Make Default Archive App…", action: makeDefault)
                    Text("Open ZIP, 7z, RAR, and TAR archives with Archiver.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .tabItem { Label("General", systemImage: "gearshape") }

            Form {
                Section("Compression defaults") {
                    Picker("Archive mode", selection: $each) {
                        Text("One combined archive").tag(false)
                        Text("Each item separately").tag(true)
                    }
                    Picker("Format", selection: $formatValue) {
                        ForEach(ArchiveFormat.allCases, id: \.rawValue) { Text($0.rawValue).tag($0.rawValue) }
                    }
                    Picker("Compression", selection: $levelValue) {
                        ForEach(CompressionLevel.allCases, id: \.rawValue) { Text($0.rawValue).tag($0.rawValue) }
                    }.disabled(format == .tar)
                    SettingsDestinationRow(queue: queue, path: $compressionDestinationPath, besideLabel: "Beside the originals", panelTitle: "Save archives to")
                    TextField("Separate archive prefix", text: $separatePrefix)
                    TextField("Separate archive suffix", text: $separateSuffix)
                    Picker("Metadata", selection: $metadataValue) {
                        ForEach(ArchiveMetadataPolicy.allCases, id: \.rawValue) { Text($0.rawValue).tag($0.rawValue) }
                    }
                    Text("Clean sharing omits Mac metadata and sidecar files without changing originals.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Test archive after compression", isOn: Binding(get: { testAfterCreation || trashCompressionOriginals }, set: { testAfterCreation = $0 })).disabled(trashCompressionOriginals)
                }
                Section {
                    Toggle("Encrypt filenames", isOn: $encryptFilenames).disabled(format != .sevenZip)
                    Text("Applies to password-protected 7z archives. ZIP filenames remain visible. Enter passwords when starting compression.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Move originals to Trash after compression", isOn: $trashCompressionOriginals)
                }
            }
            .tabItem { Label("Compression", systemImage: "doc.zipper") }

            Form {
                Section("Extraction defaults") {
                    SettingsDestinationRow(queue: queue, path: $queue.extractionDestinationPath, besideLabel: "Beside the archives", panelTitle: "Extract archives to")
                    Picker("Layout", selection: $queue.extractionFolderMode) {
                        ForEach(ExtractionFolderMode.allCases, id: \.rawValue) { Text($0.rawValue).tag($0) }
                    }
                    Text("Smart layout avoids an extra folder when the archive contains one item.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Extract archives within archives", isOn: $queue.extractNestedArchives)
                    Toggle("Move originals to Trash after extraction", isOn: $queue.trashExtractionOriginals)
                    Text("Originals move to Trash only after extraction succeeds. All parts of a multipart archive are included.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .tabItem { Label("Extraction", systemImage: "archivebox") }
        }
        .formStyle(.grouped)
        .padding(20)
        .frame(width: 580, height: 590)
    }
}

private struct SettingsDestinationRow: View {
    let queue: ArchiveQueue
    @Binding var path: String?
    let besideLabel: String
    let panelTitle: String

    var body: some View {
        LabeledContent("Save to") {
            HStack {
                Text(path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? besideLabel)
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .help(path ?? besideLabel)
                Button("Choose…", action: chooseFolder)
                if path != nil {
                    Button { path = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).help(besideLabel)
                        .accessibilityLabel("Save \(besideLabel.lowercased())")
                }
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = panelTitle; panel.prompt = "Choose"
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        queue.beginNativePanel()
        panel.begin {
            defer { queue.endNativePanel() }
            if $0 == .OK { path = panel.url?.path }
        }
    }
}
