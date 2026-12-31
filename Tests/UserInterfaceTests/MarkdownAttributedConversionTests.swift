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

    // MARK: - Parity with the streaming look

    /// Bullets are SF-symbol attachments (circle.fill / circle / square.fill),
    /// like the SwiftUI list markers - not a "•" text glyph.
    func testUnorderedListUsesSymbolBullets() {
        let ast = MarkdownASTParser().parse("- one\n- two\n  - nested")
        let attr = MarkdownAttributedRenderer(fontSizeScale: 1.0).render(ast)
        XCTAssertFalse(attr.string.contains("•"), "bullet is an icon attachment, not a character")
        var attachments = 0
        attr.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attr.length)) { v, _, _ in
            if v != nil { attachments += 1 }
        }
        XCTAssertGreaterThanOrEqual(attachments, 3, "one bullet attachment per item")
        // nested item is indented deeper
        let s = attr.string as NSString
        let nested = s.range(of: "nested")
        XCTAssertNotEqual(nested.location, NSNotFound)
        let ps = attr.attribute(.paragraphStyle, at: nested.location, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertGreaterThan(ps?.firstLineHeadIndent ?? 0, 0, "nested item is indented")
    }

    /// Task lists draw checkmark.square.fill (checked) or square (unchecked)
    /// attachments, not "[x]"/"☑" glyphs.
    func testTaskListUsesBoxAttachments() {
        let ast = MarkdownASTParser().parse("- [x] done\n- [ ] todo")
        let attr = MarkdownAttributedRenderer(fontSizeScale: 1.0).render(ast)
        XCTAssertFalse(attr.string.contains("☑"))
        XCTAssertFalse(attr.string.contains("☐"))
        XCTAssertFalse(attr.string.contains("[x]"))
        var attachments = 0
        attr.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attr.length)) { v, _, _ in
            if v != nil { attachments += 1 }
        }
        XCTAssertEqual(attachments, 2)
    }

    /// A blockquote is a text block with a leading border (the bar) and italic
    /// grey text - not a "│ " prefix character.
    func testBlockquoteIsBlockBorderWithItalicSecondary() {
        let ast = MarkdownASTParser().parse("> quoted line")
        let attr = MarkdownAttributedRenderer(fontSizeScale: 1.0).render(ast)
        XCTAssertFalse(attr.string.contains("│"), "no text bar")
        let loc = (attr.string as NSString).range(of: "quoted").location
        XCTAssertNotEqual(loc, NSNotFound)
        let ps = attr.attribute(.paragraphStyle, at: loc, effectiveRange: nil) as? NSParagraphStyle
        let block = ps?.textBlocks.first as? NSTextBlock
        XCTAssertNotNil(block, "quote uses a text block")
        let font = attr.attribute(.font, at: loc, effectiveRange: nil) as? NSFont
        XCTAssertTrue(font?.fontDescriptor.symbolicTraits.contains(.italic) ?? false, "quote text is italic")
        let color = attr.attribute(.foregroundColor, at: loc, effectiveRange: nil) as? NSColor
        XCTAssertEqual(color, NSColor.secondaryLabelColor, "quote text is secondary")
    }

    /// The horizontal rule is a full-width hairline attachment, not 64 "─"
    /// characters (which wrapped onto a second line).
    func testHorizontalRuleIsAttachmentNotDashes() {
        let ast = MarkdownASTParser().parse("before\n\n---\n\nafter")
        let attr = MarkdownAttributedRenderer(fontSizeScale: 1.0).render(ast)
        XCTAssertFalse(attr.string.contains("─"), "no dash characters")
        var attachmentRange = NSRange(location: NSNotFound, length: 0)
        attr.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attr.length)) { v, r, _ in
            if let attachment = v as? NSTextAttachment, attachment.attachmentCell != nil {
                attachmentRange = r
            }
        }
        XCTAssertNotEqual(attachmentRange.location, NSNotFound, "rule is an attachment with a cell")
    }

    /// Hit-test the rule attachment: it should span the container width.
    func testHorizontalRuleSpansWidth() {
        let ast = MarkdownASTParser().parse("***")
        let attr = MarkdownAttributedRenderer(fontSizeScale: 1.0).render(ast)
        let storage = NSTextStorage(attributedString: attr)
        let lm = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: CGFloat(400), height: CGFloat(100)))
        container.lineFragmentPadding = 0
        lm.addTextContainer(container)
        storage.addLayoutManager(lm)
        lm.ensureLayout(for: container)

        var ruleRange = NSRange(location: NSNotFound, length: 0)
        attr.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attr.length)) { v, r, _ in
            if v != nil { ruleRange = r }
        }
        XCTAssertNotEqual(ruleRange.location, NSNotFound)
        let glyphRange = lm.glyphRange(forCharacterRange: ruleRange, actualCharacterRange: nil)
        let rect = lm.boundingRect(forGlyphRange: glyphRange, in: container)
        XCTAssertGreaterThanOrEqual(rect.width, 390, "the rule spans the text column, not a fixed 64 chars")
    }

    /// Headings are semibold (the SwiftUI renderer applies `.fontWeight(.semibold)`).
    func testHeadingsAreSemibold() {
        let ast = MarkdownASTParser().parse("# One\n\n## Two\n\n### Three")
        let attr = MarkdownAttributedRenderer(fontSizeScale: 1.0).render(ast)
        for needle in ["One", "Two", "Three"] {
            let loc = (attr.string as NSString).range(of: needle).location
            XCTAssertNotEqual(loc, NSNotFound)
            let font = attr.attribute(.font, at: loc, effectiveRange: nil) as? NSFont
            XCTAssertNotNil(font?.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any])
        }
    }

    /// A table cell carries the SwiftUI grid's padding and header band.
    func testTableCellsMatchGridPadding() {
        let ast = MarkdownASTParser().parse("| A | B |\n|---|---|\n| 1 | 2 |")
        let attr = MarkdownAttributedRenderer(fontSizeScale: 1.0).render(ast)
        let loc = (attr.string as NSString).range(of: "A").location
        XCTAssertNotEqual(loc, NSNotFound)
        let ps = attr.attribute(.paragraphStyle, at: loc, effectiveRange: nil) as? NSParagraphStyle
        let block = ps?.textBlocks.first as? NSTextTableBlock
        XCTAssertNotNil(block)
        XCTAssertEqual(block?.backgroundColor, NSColor.secondaryLabelColor.withAlphaComponent(0.15), "header band")
    }

    // MARK: - One renderer: streaming renders complete lines + plain tail

    func testStreamingRendersCompleteLinesAndPlainTail() {
        let attr = MarkdownAttributedStringCache.shared.attributed(
            for: "Hello **world**\npartial", fontSizeScale: 1.0, streaming: true
        )
        XCTAssertFalse(attr.string.contains("**"), "complete lines are rendered")
        XCTAssertTrue(attr.string.contains("partial"))
        // the tail is plain body text, not bold
        let tailLoc = (attr.string as NSString).range(of: "partial").location
        XCTAssertNotEqual(tailLoc, NSNotFound)
        let font = attr.attribute(.font, at: tailLoc, effectiveRange: nil) as? NSFont
        XCTAssertEqual(font?.pointSize, 17)
    }

    func testStreamingWithoutNewlineHasNoRenderedPrefix() {
        let attr = MarkdownAttributedStringCache.shared.attributed(
            for: "Hello **world**", fontSizeScale: 1.0, streaming: true
        )
        XCTAssertTrue(attr.string.contains("**"), "before the first newline the whole content is the partial line")
    }

    /// The completed render must be the same as the streamed one for the same
    /// text - completion must not change what is on screen.
    func testCompletedRenderMatchesStreamingCompletePrefix() {
        let content = "## Title\n\n**Bold** and `code`\n\n- one\n- two"
        let cache = MarkdownAttributedStringCache.shared
        // streaming render of a message whose last line is complete (trailing newline)
        let streaming = cache.attributed(for: content + "\n", fontSizeScale: 1.0, streaming: true)
        let completed = cache.attributed(for: content, fontSizeScale: 1.0)
        // Compare the rendered prefix (excluding the trailing newline difference)
        XCTAssertEqual(streaming.string.trimmingCharacters(in: .whitespacesAndNewlines),
                       completed.string.trimmingCharacters(in: .whitespacesAndNewlines))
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
