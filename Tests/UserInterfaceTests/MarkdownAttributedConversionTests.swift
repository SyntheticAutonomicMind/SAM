// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
import SwiftUI
import AppKit
@testable import UserInterface

@MainActor
final class MarkdownAttributedConversionTests: XCTestCase {

    func testBoldMarkdownIsConvertedNotRaw() {
        let parser = MarkdownASTParser()
        let ast = parser.parse("Hello **world** and `code`.\n\nSecond paragraph.")
        let result = MarkdownAttributedRenderer(fontSizeScale: 1.0).render(ast)
        print("CONV_TEXT:", result.string.debugDescription)
        XCTAssertFalse(result.string.contains("**"), "bold markers must not survive")
        XCTAssertTrue(result.string.contains("world"))
    }

    func testHeadingAndBodySizes() {
        let ast = MarkdownASTParser().parse("# Big\n\nBody text")
        let result = MarkdownAttributedRenderer(fontSizeScale: 1.0).render(ast)
        let ns = result.string as NSString
        let headLoc = ns.range(of: "Big").location
        let bodyLoc = ns.range(of: "Body text").location
        let headFont = result.attribute(.font, at: headLoc, effectiveRange: nil) as? NSFont
        let bodyFont = result.attribute(.font, at: bodyLoc, effectiveRange: nil) as? NSFont
        print("HEAD_SIZE:", headFont?.pointSize ?? -1, "BODY_SIZE:", bodyFont?.pointSize ?? -1)
        XCTAssertEqual(headFont?.pointSize, 34)
        XCTAssertEqual(bodyFont?.pointSize, 17)
    }

    func testFontSizeScaleApplies() {
        let ast = MarkdownASTParser().parse("Body text")
        let result = MarkdownAttributedRenderer(fontSizeScale: 1.15).render(ast)
        let font = result.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertEqual(font?.pointSize ?? 0, 17 * 1.15, accuracy: 0.01)
    }

    func testCodeBlockSurvivesAndIsMonospaced() {
        let ast = MarkdownASTParser().parse("Before\n\n```swift\nfunc greet() {}\n```\n\nAfter")
        let result = MarkdownAttributedRenderer(fontSizeScale: 1.0).render(ast)
        print("CODE_TEXT:", result.string.debugDescription)
        XCTAssertTrue(result.string.contains("func greet()"))
        let loc = (result.string as NSString).range(of: "func greet").location
        let font = result.attribute(.font, at: loc, effectiveRange: nil) as? NSFont
        XCTAssertTrue(font?.isFixedPitch ?? false, "code must be monospaced")
        XCTAssertNotNil(result.attribute(.backgroundColor, at: loc, effectiveRange: nil), "code block has a background")
    }

    func testTableIsGridNotDropped() {
        let content = "| Item | Price |\n|---|---|\n| Widget | 9.99 |\n| Gadget | 24.99 |"
        let ast = MarkdownASTParser().parse(content)
        let result = MarkdownAttributedRenderer(fontSizeScale: 1.0).render(ast)
        print("TABLE_TEXT:", result.string.debugDescription)
        XCTAssertTrue(result.string.contains("Widget"))
        XCTAssertTrue(result.string.contains("9.99"))
        let loc = (result.string as NSString).range(of: "Widget").location
        let ps = result.attribute(.paragraphStyle, at: loc, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertFalse(ps?.textBlocks.isEmpty ?? true, "table cell must use a text block")
    }

    func testListItemsRenderedOnceEach() {
        let content = "- one\n- two\n\n1. first\n2. second"
        let ast = MarkdownASTParser().parse(content)
        let result = MarkdownAttributedRenderer(fontSizeScale: 1.0).render(ast)
        print("LIST_TEXT:", result.string.debugDescription)
        let count = result.string.components(separatedBy: "one").count - 1
        XCTAssertEqual(count, 1)
        XCTAssertFalse(result.string.contains("**"))
    }

    func testRealMessageConverts() {
        let content = (try? String(contentsOfFile: "/tmp/msg_content.txt", encoding: .utf8)) ?? ""
        XCTAssertFalse(content.isEmpty)
        let ast = MarkdownASTParser().parse(content)
        let attributed = MarkdownAttributedRenderer(fontSizeScale: 1.0).render(ast)
        print("REAL_TEXT:", attributed.string.debugDescription)
        XCTAssertFalse(attributed.string.contains("**"))
        XCTAssertFalse(attributed.string.contains("##"))
        XCTAssertTrue(attributed.string.contains("Widget"))
        XCTAssertTrue(attributed.string.contains("|------|") == false, "no ascii table separator")
    }

    func testCodeBlockHasCopyLinkAndSource() {
        let ast = MarkdownASTParser().parse("```swift\nlet x = 1\n```")
        let renderer = MarkdownAttributedRenderer(fontSizeScale: 1.0)
        let attr = renderer.render(ast)
        let text = attr.string as NSString
        let copyRange = text.range(of: "Copy")
        XCTAssertNotEqual(copyRange.location, NSNotFound, "code block header has a Copy link")
        let link = attr.attribute(.link, at: copyRange.location, effectiveRange: nil) as? URL
        XCTAssertEqual(link?.scheme, MarkdownAttributedRenderer.copyLinkScheme)
        let id = link?.pathComponents.last ?? ""
        XCTAssertEqual(renderer.codeBlockSources[id], "let x = 1")
    }

    func testCopyLinkSurvivesCache() {
        let content = "```python\nprint(1)\n```"
        let attr = MarkdownAttributedStringCache.shared.attributed(for: content, fontSizeScale: 1.0)
        let text = attr.string as NSString
        let copyRange = text.range(of: "Copy")
        let link = attr.attribute(.link, at: copyRange.location, effectiveRange: nil) as? URL
        let id = link?.pathComponents.last ?? ""
        XCTAssertEqual(MarkdownAttributedStringCache.shared.codeSource(for: id), "print(1)")
    }

    func testHostingViewShowsConvertedText() {
        let hosting = NSHostingView(rootView:
            SelectableMarkdownView(content: "Hello **bold** and *italic*\n\nSecond para", fontSizeScale: 1.0)
                .frame(width: 400)
        )
        hosting.layoutSubtreeIfNeeded()
        func findTextView(_ view: NSView) -> NSTextView? {
            if let tv = view as? NSTextView { return tv }
            for sub in view.subviews {
                if let found = findTextView(sub) { return found }
            }
            return nil
        }
        if let tv = findTextView(hosting) {
            print("HOSTING_TEXT:", tv.textStorage?.string.debugDescription ?? "nil")
            XCTAssertFalse(tv.textStorage?.string.contains("**") ?? true)
        } else {
            XCTFail("no NSTextView")
        }
    }
}
