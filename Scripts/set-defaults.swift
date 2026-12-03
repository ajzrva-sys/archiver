#!/usr/bin/env swift
import AppKit
import UniformTypeIdentifiers
import Darwin

let appID = "local.archiver"
let appURL = URL(fileURLWithPath: "/Applications/Archiver.app")
guard Bundle(url: appURL)?.bundleIdentifier == appID else {
    fputs("Install Archiver before setting default applications.\n", stderr); exit(1)
}
let application = NSApplication.shared
application.setActivationPolicy(.prohibited)
let extensions = ["zip", "7z", "rar", "tar"]
func setNext(_ index: Int) {
    guard index < extensions.count else { exit(0) }
    let ext = extensions[index]
    guard let type = UTType(filenameExtension: ext) else {
        fputs("Could not resolve archive type: \(ext)\n", stderr); exit(1)
    }
    NSWorkspace.shared.setDefaultApplication(at: appURL, toOpen: type) { error in
        if let error {
            fputs("Could not set \(ext) default: \(error.localizedDescription)\n", stderr); exit(1)
        }
        let actual = NSWorkspace.shared.urlForApplication(toOpen: type)
        guard actual?.standardizedFileURL == appURL else {
            fputs("Default verification failed for \(ext): \(actual?.path ?? "none")\n", stderr); exit(1)
        }
        print("\(ext): \(type.identifier) → \(appID)")
        DispatchQueue.main.async { setNext(index + 1) }
    }
}
DispatchQueue.main.async { setNext(0) }
DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
    fputs("macOS has not completed the default-app change. Check for a system confirmation.\n", stderr); exit(2)
}
application.run()
