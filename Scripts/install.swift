#!/usr/bin/env swift
import Foundation

let fm = FileManager.default
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let source = root.appendingPathComponent("dist/Archiver.app")
let application = URL(fileURLWithPath: "/Applications/Archiver.app")
let support = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Archiver")
let services = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Services")
let backup = support.appendingPathComponent("Backups/" + ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-") + "-" + UUID().uuidString.prefix(8))
let oldNames = ["Compress to TAR.ZST.workflow", "Compress Each to TAR.ZST.workflow", "Extract Archives (All Cores).workflow"]
let newNames = ["Compress….workflow", "Extract Archives.workflow"]
var installedApp = false
var changedServices = false
var existing: [String] = []
var hadApp = false
let servicePreferences = UserDefaults(suiteName: "pbs")!
let originalStatus = servicePreferences.dictionary(forKey: "NSServicesStatus") ?? [:]
var changedPreferences = false

func run(_ executable: String, _ args: [String]) throws {
    let process = Process(); process.executableURL = URL(fileURLWithPath: executable); process.arguments = args
    try process.run(); process.waitUntilExit()
    if process.terminationStatus != 0 { throw NSError(domain: "Install", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "Installation check failed: " + URL(fileURLWithPath: executable).lastPathComponent]) }
}
func writePlist(_ value: Any, _ url: URL) throws {
    let data = try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
    try data.write(to: url)
}
do {
    guard fm.fileExists(atPath: source.path) else { throw NSError(domain: "Install", code: 1, userInfo: [NSLocalizedDescriptionKey: "Build dist/Archiver.app first."]) }
    try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", source.path])
    try fm.createDirectory(at: backup, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try fm.createDirectory(at: services, withIntermediateDirectories: true)
    try writePlist(originalStatus, backup.appendingPathComponent("NSServicesStatus.plist"))
    for name in oldNames + newNames where fm.fileExists(atPath: services.appendingPathComponent(name).path) {
        try fm.copyItem(at: services.appendingPathComponent(name), to: backup.appendingPathComponent(name)); existing.append(name)
    }
    hadApp = fm.fileExists(atPath: application.path)
    if hadApp { try fm.copyItem(at: application, to: backup.appendingPathComponent("Archiver.app")) }
    let stage = backup.appendingPathComponent("Prepared")
    try fm.createDirectory(at: stage, withIntermediateDirectories: true)
    let templateData = try Data(contentsOf: root.appendingPathComponent("Resources/QuickActionTemplate.wflow"))
    for (name, operation) in [("Compress…", "compress"), ("Extract Archives", "extract")] {
        let contents = stage.appendingPathComponent(name + ".workflow/Contents")
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        var workflow = try PropertyListSerialization.propertyList(from: templateData, format: nil) as! [String: Any]
        var actions = workflow["actions"] as! [[String: Any]]
        var action = actions[0]["action"] as! [String: Any]
        var parameters = action["ActionParameters"] as! [String: Any]
        parameters["COMMAND_STRING"] = "exec \"/Applications/Archiver.app/Contents/Helpers/archiver\" " + operation + " -- \"$@\""
        action["ActionParameters"] = parameters
        action["UUID"] = UUID().uuidString
        actions[0]["action"] = action; workflow["actions"] = actions
        try writePlist(workflow, contents.appendingPathComponent("document.wflow"))
        let info: [String: Any] = ["NSServices": [[
            "NSMenuItem": ["default": name], "NSMessage": "runWorkflowAsService",
            "NSIconName": "NSActionTemplate", "NSRequiredContext": ["NSApplicationIdentifier": "com.apple.finder"],
            "NSSendFileTypes": ["public.item"]
        ]]]
        try writePlist(info, contents.appendingPathComponent("Info.plist"))
    }
    let stagedApp = application.deletingLastPathComponent().appendingPathComponent(".Archiver-" + UUID().uuidString + ".app")
    try run("/usr/bin/ditto", [source.path, stagedApp.path])
    installedApp = true
    if hadApp { try fm.removeItem(at: application) }
    try fm.moveItem(at: stagedApp, to: application)
    changedServices = true
    for name in oldNames + newNames where fm.fileExists(atPath: services.appendingPathComponent(name).path) { try fm.removeItem(at: services.appendingPathComponent(name)) }
    for name in newNames { try fm.copyItem(at: stage.appendingPathComponent(name), to: services.appendingPathComponent(name)) }
    var status = originalStatus
    for name in oldNames + newNames {
        status.removeValue(forKey: "(null) - " + String(name.dropLast(9)) + " - runWorkflowAsService")
    }
    for name in ["Compress…", "Extract Archives"] {
        status["(null) - " + name + " - runWorkflowAsService"] = [
            "enabled_context_menu": true, "enabled_services_menu": true,
            "presentation_modes": ["ContextMenu": true, "FinderPreview": true, "ServicesMenu": true, "TouchBar": false]
        ]
    }
    servicePreferences.set(status, forKey: "NSServicesStatus"); servicePreferences.synchronize(); changedPreferences = true
    try run("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister", ["-f", application.path])
    try run("/System/Library/CoreServices/pbs", ["-update"])
    try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", application.path])
    print("Installed: " + application.path)
    print("Workflow and previous app backup: " + backup.path)
} catch {
    if changedPreferences { servicePreferences.set(originalStatus, forKey: "NSServicesStatus"); servicePreferences.synchronize() }
    if changedServices {
        for name in oldNames + newNames { try? fm.removeItem(at: services.appendingPathComponent(name)) }
        for name in existing { try? fm.copyItem(at: backup.appendingPathComponent(name), to: services.appendingPathComponent(name)) }
    }
    if installedApp { try? fm.removeItem(at: application); if hadApp { try? fm.copyItem(at: backup.appendingPathComponent("Archiver.app"), to: application) } }
    FileHandle.standardError.write(Data(("Install failed: " + error.localizedDescription + "\nBackup: " + backup.path + "\n").utf8)); exit(1)
}
