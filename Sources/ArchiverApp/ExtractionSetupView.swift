import AppKit
import ArchiverCore
import SwiftUI

struct ExtractionSetupView: View {
    @ObservedObject var queue: ArchiveQueue
    let setup: ExtractionSetup
    @State private var destinationPath: String?
    @State private var folderMode: ExtractionFolderMode
    @State private var nested: Bool
    @State private var outputName = ""
    private var singleSet: Bool { ((try? ArchiveEngine.groupedArchives(setup.sources))?.count ?? setup.sources.count) == 1 }
    private var usesCustomName: Bool { singleSet && folderMode == .named && !outputName.isEmpty }
    private var invalidName: Bool { usesCustomName && !ArchiveQueue.validOutputName(outputName) }

    init(queue: ArchiveQueue, setup: ExtractionSetup) {
        self.queue = queue; self.setup = setup
        _destinationPath = State(initialValue: queue.extractionDestinationPath)
        _folderMode = State(initialValue: queue.extractionFolderMode)
        _nested = State(initialValue: queue.extractNestedArchives)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label("Extract archives", systemImage: "archivebox").font(.title3.weight(.semibold))
            Form {
                LabeledContent("Save to") {
                    HStack {
                        Text(destinationPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Beside the archives")
                            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(destinationPath ?? "Beside the archives")
                        Button("Choose…", action: chooseDestination)
                        if destinationPath != nil {
                            Button { destinationPath = nil } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.borderless).help("Save beside archives").accessibilityLabel("Save beside archives")
                        }
                    }
                }
                Picker("Layout", selection: $folderMode) {
                    ForEach(ExtractionFolderMode.allCases, id: \.rawValue) { Text($0.rawValue).tag($0) }
                }
                Text("Smart layout avoids an extra folder when the archive contains one item.")
                    .font(.caption).foregroundStyle(.secondary)
                if singleSet && folderMode == .named {
                    TextField("Folder name (archive name by default)", text: $outputName)
                    if invalidName { Text("Enter a name without path separators.").font(.caption).foregroundStyle(.red) }
                }
                Toggle("Extract archives within archives", isOn: $nested)
                Text("Embedded archives are kept. A skipped or incomplete embedded archive keeps the original out of Trash.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Move originals to Trash after extraction", isOn: $queue.trashExtractionOriginals)
            }.formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { queue.cancelCompressionSetup() }.keyboardShortcut(.cancelAction)
                Button("Extract") {
                    queue.extractionDestinationPath = destinationPath
                    queue.extractionFolderMode = folderMode
                    queue.extractNestedArchives = nested
                    _ = queue.enqueueExtraction(setup.sources, destination: destinationPath.map { URL(fileURLWithPath: $0, isDirectory: true) }, useSavedDestination: false, folderMode: folderMode, nested: nested, outputBaseName: usesCustomName ? outputName : nil)
                    queue.closeSheet()
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(invalidName)
            }
        }.padding(22).frame(width: 510)
    }

    private func chooseDestination() {
        let panel = NSOpenPanel(); panel.title = "Extract archives to"; panel.prompt = "Choose"
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
        queue.beginNativePanel()
        panel.begin {
            defer { queue.endNativePanel() }
            if $0 == .OK { destinationPath = panel.url?.path }
        }
    }
}
