//
//  ComposerSendUITests.swift
//
//  C2: AX fill + Return must publish a draft and submit. SwiftUI TextEditor
//  did neither — send stayed disabled after set-value.
//

import AppKit
import XCTest
@testable import VibeCoderApp

@MainActor
final class ComposerSendUITests: XCTestCase {

    func testAXSetValuePublishesDraft() {
        var draft = ""
        let tv = ComposerNSTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 36))
        tv.onDraftChange = { draft = $0 }
        tv.setAccessibilityValue("Patch hello.swift via apply_patch")
        XCTAssertEqual(tv.string, "Patch hello.swift via apply_patch")
        XCTAssertEqual(draft, "Patch hello.swift via apply_patch")
        XCTAssertTrue(
            ComposerSendGate.sendEnabled(hasDraft: !draft.isEmpty, hasModel: true, isRunning: false)
        )
    }

    func testInsertNewlineSubmitsAndDoesNotInsertNewline() {
        var submitted: String?
        let tv = ComposerNSTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 36))
        tv.string = "hello from composer"
        tv.onSubmit = { submitted = $0 }
        tv.insertNewline(nil)
        XCTAssertEqual(submitted, "hello from composer")
        XCTAssertEqual(tv.string, "hello from composer")
        XCTAssertFalse(tv.string.contains("\n"))
    }

    func testEmptyReturnDoesNotSubmit() {
        var submitted: String?
        let tv = ComposerNSTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 36))
        tv.onSubmit = { submitted = $0 }
        tv.insertNewline(nil)
        XCTAssertEqual(submitted, "")
        XCTAssertTrue(tv.string.isEmpty)
    }

    func testAccessibilityIdentifierAndRole() {
        let tv = ComposerNSTextView(frame: .zero)
        XCTAssertEqual(tv.accessibilityIdentifier(), "composer-input")
        XCTAssertEqual(tv.accessibilityRole(), .textArea)
        XCTAssertEqual(tv.accessibilityLabel(), "Message")
    }

    func testComposerUsesAppKitFieldNotSwiftUITextEditor() throws {
        let src = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Views/Chat/InputBarViewV2.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(src.contains("ComposerTextView("), src)
        XCTAssertFalse(
            src.contains("TextEditor(text:"),
            "C2 regression: TextEditor swallows Return and AX set-value"
        )
        XCTAssertTrue(src.contains("handleComposerReturn"), src)
        XCTAssertTrue(src.contains("accessibilityIdentifier(\"composer-send\")"), src)
    }
}
