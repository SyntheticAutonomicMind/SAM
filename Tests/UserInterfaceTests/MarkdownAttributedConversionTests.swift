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
        let ps = result.attribute(.paragraphStyle, at: loc, effectiveRange: nil) as? NSParagraphStyle
        let block = ps?.textBlocks.first as? NSTextTableBlock
        XCTAssertNotNil(block, "code block body is a table cell")
        XCTAssertNotNil(block?.backgroundColor, "code block has a background")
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

    /// The header carries a copy control: an attachment icon with a
    /// sam-copy:// link, not a word in the text.
    func testCodeBlockHasCopyIconLinkAndSource() {
        let ast = MarkdownASTParser().parse("```swift\nlet x = 1\n```")
        let renderer = MarkdownAttributedRenderer(fontSizeScale: 1.0)
        let attr = renderer.render(ast)

        var linkRange: NSRange?
        var attachmentRange: NSRange?
        attr.enumerateAttributes(in: NSRange(location: 0, length: attr.length)) { attrs, range, _ in
            if let url = attrs[.link] as? URL, url.scheme == MarkdownAttributedRenderer.copyLinkScheme {
                linkRange = range
                if attrs[.attachment] != nil { attachmentRange = range }
            }
        }
        XCTAssertNotNil(linkRange, "code block header has a copy link")
        XCTAssertNotNil(attachmentRange, "the copy control is an icon attachment")
        XCTAssertFalse(attr.string.contains("Copy"), "no copy word in the text")
        guard let linkRange else { return }
        let link = attr.attribute(.link, at: linkRange.location, effectiveRange: nil) as? URL
        let id = link?.pathComponents.last ?? ""
        XCTAssertEqual(renderer.codeBlockSources[id], "let x = 1")
    }

    func testCopyLinkSurvivesCache() {
        let content = "```python\nprint(1)\n```"
        let attr = MarkdownAttributedStringCache.shared.attributed(for: content, fontSizeScale: 1.0)
        var link: URL?
        attr.enumerateAttributes(in: NSRange(location: 0, length: attr.length)) { attrs, _, stop in
            if let url = attrs[.link] as? URL, url.scheme == MarkdownAttributedRenderer.copyLinkScheme {
                link = url
                stop.pointee = true
            }
        }
        let id = link?.pathComponents.last ?? ""
        XCTAssertEqual(MarkdownAttributedStringCache.shared.codeSource(for: id), "print(1)")
    }

    /// The header band is a table row: language left, copy icon right, no
    /// placeholder spaces between them.
    func testCodeBlockHeaderLayout() {
        let ast = MarkdownASTParser().parse("```swift\nlet x = 1\n```")
        let attr = MarkdownAttributedRenderer(fontSizeScale: 1.0).render(ast)
        let text = attr.string as NSString
        let languageRange = text.range(of: "SWIFT")
        XCTAssertNotEqual(languageRange.location, NSNotFound)
        let languagePS = attr.attribute(.paragraphStyle, at: languageRange.location, effectiveRange: nil) as? NSParagraphStyle
        let languageBlock = languagePS?.textBlocks.first as? NSTextTableBlock
        XCTAssertEqual(languageBlock?.startingColumn, 0, "language sits in the left column")
        XCTAssertFalse(attr.string.contains("SWIFT  "), "no padding spaces after the language")
        XCTAssertTrue(attr.string.contains("SWIFT\n"), "header ends right after the language text")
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
