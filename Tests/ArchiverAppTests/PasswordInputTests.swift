import AppKit
import SwiftUI
import XCTest
import ArchiverCore
@testable import ArchiverApp

final class PasswordInputTests: XCTestCase {
    func testCompressionPasswordFieldsCanBeClickedAndEdited() throws {
        let defaults = UserDefaults.standard
        let oldFormat = defaults.object(forKey: "compressionFormat")
        defer { defaults.set(oldFormat, forKey: "compressionFormat") }
        for format in [ArchiveFormat.tarZstd, .zip, .sevenZip] {
            defaults.set(format.rawValue, forKey: "compressionFormat")
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 510, height: 740), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: CompressionView(queue: ArchiveQueue(), setup: CompressionSetup(sources: [URL(fileURLWithPath: "/tmp/synthetic.txt")])))
            window.contentView = host
            window.orderBack(nil)
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            host.layoutSubtreeIfNeeded()
            func fields(_ view: NSView) -> [NSSecureTextField] {
                (view as? NSSecureTextField).map { [$0] } ?? view.subviews.flatMap(fields)
            }
            let inputs = fields(host)
            XCTAssertEqual(inputs.count, 2)
            for field in inputs {
                XCTAssertGreaterThanOrEqual(field.bounds.width, 160, "The empty password control needs a usable click and editing area")
                XCTAssertGreaterThanOrEqual(field.bounds.height, 22, "The password control needs a visible input box")
            }
            let password = try XCTUnwrap(inputs.first)
            let confirmation = try XCTUnwrap(inputs.last)
            if !format.supportsPassword {
                XCTAssertFalse(password.isEnabled)
                XCTAssertFalse(confirmation.isEnabled)
                defaults.set(ArchiveFormat.sevenZip.rawValue, forKey: "compressionFormat")
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                XCTAssertEqual(defaults.string(forKey: "compressionFormat"), ArchiveFormat.sevenZip.rawValue)
            }
            XCTAssertTrue(password.isEnabled)
            XCTAssertFalse(confirmation.isEnabled)
            func clickAndType(_ field: NSSecureTextField, text: String) throws {
                let point = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: nil)
                // Native text controls track until mouse-up, so queue it before dispatching mouse-down.
                NSApp.postEvent(try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0)), atStart: true)
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
                let editor = try XCTUnwrap(field.currentEditor() as? NSTextView, "Clicking the password box must start editing")
                for character in text {
                    editor.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                    XCTAssertTrue(field.currentEditor() === editor, "Validation updates must preserve keyboard focus")
                }
            }
            try clickAndType(password, text: "synthetic-password")
            XCTAssertEqual(password.stringValue, "synthetic-password")
            XCTAssertTrue(confirmation.isEnabled, "Entering a password enables confirmation")
            try clickAndType(confirmation, text: "synthetic-password")
            XCTAssertEqual(confirmation.stringValue, password.stringValue)
        }
    }
}
