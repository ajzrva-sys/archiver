import AppKit
import XCTest
@testable import ArchiverApp

final class QueueWindowLayoutTests: XCTestCase {
    func testProgressWindowShrinksGrowsAndRestoresMainWindow() {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 620, height: 480), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let top = window.frame.maxY
        XCTAssertTrue(QueueWindowLayout(compact: true).apply(to: window))
        XCTAssertEqual(window.title, "Extracting")
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, NSSize(width: 440, height: 104))
        XCTAssertEqual(window.frame.maxY, top, accuracy: 0.01)
        XCTAssertTrue(QueueWindowLayout(compact: true, progressHeight: 302).apply(to: window))
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).height, 302)
        XCTAssertTrue(QueueWindowLayout(compact: true, progressHeight: 900).apply(to: window))
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).height, 440)
        XCTAssertTrue(QueueWindowLayout(compact: true, progressTitle: "Compressing").apply(to: window))
        XCTAssertEqual(window.title, "Compressing")
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, NSSize(width: 440, height: 104))
        XCTAssertTrue(QueueWindowLayout(compact: true, progressTitle: "Archiver").apply(to: window))
        XCTAssertEqual(window.title, "Archiver", "Mixed operations keep the same compact window")
        XCTAssertTrue(QueueWindowLayout(compact: false).apply(to: window))
        XCTAssertEqual(window.title, "Archiver")
        XCTAssertEqual(window.contentRect(forFrameRect: window.frame).size, NSSize(width: 620, height: 480))
        XCTAssertEqual(window.contentMinSize, NSSize(width: 540, height: 380))
    }
}
