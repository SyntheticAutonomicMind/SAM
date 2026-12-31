// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import AppKit
import Foundation
import ConfigurationSystem

/// Renders a markdown AST to an NSAttributedString styled for the chat window.
///
/// This is the on-screen counterpart of `MarkdownViewRenderer` (the SwiftUI
/// block renderer used while a message streams). Completed messages render in
/// a single `NSTextView` (see `SelectableMarkdownView`) so a drag can select
/// across blocks; the string it shows has to match what the streaming renderer
/// looked like - body 17pt scaled, the same heading steps, rounded code blocks
/// with their language label, lists with hanging indents, and a real grid for
/// tables.
///
/// (`MarkdownASTToNSAttributedString` is the PDF/export variant: 12pt, ASCII
/// tables - fine for a document, not for the chat column.)
@MainActor
final class MarkdownAttributedRenderer {

    /// Body point size (FontManager.body is 17 at scale 1.0).
    private static let bodySize: CGFloat = 17
    /// Code point size (FontManager.monospacedBody is 13 at scale 1.0).
    private static let codeSize: CGFloat = 13

    let fontSizeScale: Double

    /// Paragraph alignment for the message body. User messages right-align
    /// (the row is trailing-aligned and the bubble hugs the right edge).
    let textAlignment: NSTextAlignment

    /// Code blocks rendered, keyed by the id used in their "Copy" link.
    /// `SelectableMarkdownView` resolves the link back to this source.
    private(set) var codeBlockSources: [String: String] = [:]

    /// URL scheme used by the "Copy" link in a code block header. The host
    /// (`SelectableMarkdownView.Coordinator`) intercepts it.
    static let copyLinkScheme = "sam-copy"

    init(fontSizeScale: Double, textAlignment: NSTextAlignment = .left) {
        self.fontSizeScale = fontSizeScale
        self.textAlignment = textAlignment
    }

    private var scale: CGFloat { CGFloat(fontSizeScale) }

    private func bodyFont(_ weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.systemFont(ofSize: Self.bodySize * scale, weight: weight)
    }

    private func codeFont(_ weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: Self.codeSize * scale, weight: weight)
    }

    /// Heading sizes, matching FontManager: largeTitle 34, title 28, title2 24,
    /// title3 20, headline 17, subheadline 15.
    private func headingFont(level: Int) -> NSFont {
        switch level {
        case 1: return NSFont.systemFont(ofSize: 34 * scale, weight: .bold)
        case 2: return NSFont.systemFont(ofSize: 28 * scale, weight: .bold)
        case 3: return NSFont.systemFont(ofSize: 24 * scale, weight: .bold)
        case 4: return NSFont.systemFont(ofSize: 20 * scale, weight: .semibold)
        case 5: return NSFont.systemFont(ofSize: 17 * scale, weight: .semibold)
        default: return NSFont.systemFont(ofSize: 15 * scale, weight: .medium)
        }
    }

    private func headingSpacing(level: Int) -> CGFloat {
        switch level {
        case 1: return 8
        case 2: return 6
        case 3: return 5
        default: return 4
        }
    }

    // MARK: - Style state for inline nodes

    private struct InlineStyle {
        var bold = false
        var italic = false
        var strikethrough = false
        var inlineCode = false
        var link: URL?
        var color: NSColor?
    }

    // MARK: - Entry point

    func render(_ node: MarkdownASTNode) -> NSAttributedString {
        let out = NSMutableAttributedString()
        append(node, to: out, indent: 0, quoteDepth: 0)
        return out
    }

    // MARK: - Blocks

    /// Appends a block node. Every block ends with a blank line separator so
    /// paragraphs keep the SwiftUI renderer's 12pt-ish block rhythm.
    private func append(
        _ node: MarkdownASTNode,
        to out: NSMutableAttributedString,
        indent: CGFloat,
        quoteDepth: Int
    ) {
        switch node {
        case .document(let children):
            for child in children {
                append(child, to: out, indent: indent, quoteDepth: quoteDepth)
            }

        case .heading(let level, let children):
            let style = InlineStyle(color: NSColor.labelColor)
            let text = inlineAttributed(children, style: style, fontOverride: headingFont(level: level))
            let ps = baseParagraph(spacingAfter: headingSpacing(level: level), indent: indent, quoteDepth: quoteDepth)
            out.append(prefixed(text, paragraph: ps, quoteDepth: quoteDepth))
            appendSeparator(to: out, size: headingSpacing(level: level) + 2)

        case .paragraph(let children):
            let style = InlineStyle(color: NSColor.labelColor)
            let text = inlineAttributed(children, style: style)
            let ps = baseParagraph(spacingAfter: 0, indent: indent, quoteDepth: quoteDepth)
            out.append(prefixed(text, paragraph: ps, quoteDepth: quoteDepth))
            appendSeparator(to: out, size: 10)

        case .blockquote(let depth, let children):
            /// Nested blockquotes recurse; the bar is drawn per paragraph in
            /// `prefixed(_:paragraph:quoteDepth:)`.
            for child in children {
                append(child, to: out, indent: indent, quoteDepth: quoteDepth + max(1, depth))
            }

        case .codeBlock(let language, let code):
            appendCodeBlock(language: language, code: code, to: out, indent: indent)

        case .list(let type, let items):
            appendList(type: type, items: items, to: out, indent: indent, quoteDepth: quoteDepth)

        case .table(let headers, let alignments, let rows):
            appendTable(headers: headers, alignments: alignments, rows: rows, to: out)
            appendSeparator(to: out, size: 10)

        case .horizontalRule:
            let ps = baseParagraph(spacingAfter: 8, indent: indent, quoteDepth: quoteDepth)
            let line = NSAttributedString(
                string: String(repeating: "─", count: 64) + "\n",
                attributes: [
                    .font: bodyFont(),
                    .foregroundColor: NSColor.tertiaryLabelColor,
                    .paragraphStyle: ps
                ]
            )
            out.append(line)
            appendSeparator(to: out, size: 6)

        case .image(let altText, let url):
            let ps = baseParagraph(spacingAfter: 0, indent: indent, quoteDepth: quoteDepth)
            var attrs: [NSAttributedString.Key: Any] = [
                .font: bodyFont(),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: ps
            ]
            if let link = URL(string: url) {
                attrs[.link] = link
                attrs[.foregroundColor] = NSColor.linkColor
            }
            out.append(NSAttributedString(string: "[Image: \(altText.isEmpty ? url : altText)]\n", attributes: attrs))
            appendSeparator(to: out, size: 10)

        default:
            /// Inline node in block position - render it as a paragraph.
            let style = InlineStyle(color: NSColor.labelColor)
            let text = inlineAttributed([node], style: style)
            let ps = baseParagraph(spacingAfter: 0, indent: indent, quoteDepth: quoteDepth)
            out.append(prefixed(text, paragraph: ps, quoteDepth: quoteDepth))
            appendSeparator(to: out, size: 10)
        }
    }

    private func appendSeparator(to out: NSMutableAttributedString, size: CGFloat) {
        guard out.length > 0 else { return }
        let ps = NSMutableParagraphStyle()
        ps.paragraphSpacing = 0
        ps.minimumLineHeight = max(size, 2)
        ps.maximumLineHeight = max(size, 2)
        out.append(NSAttributedString(string: "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 2),
            .paragraphStyle: ps
        ]))
    }

    // MARK: - Paragraph style

    private func baseParagraph(spacingAfter: CGFloat, indent: CGFloat, quoteDepth: Int) -> NSMutableParagraphStyle {
        let ps = NSMutableParagraphStyle()
        ps.alignment = textAlignment
        ps.paragraphSpacing = spacingAfter
        ps.lineSpacing = 4
        let quoteIndent = CGFloat(quoteDepth) * 16
        ps.firstLineHeadIndent = indent + quoteIndent
        ps.headIndent = indent + quoteIndent
        return ps
    }

    /// Prefixes every line with the blockquote bar when inside a quote.
    private func prefixed(_ text: NSAttributedString, paragraph: NSParagraphStyle, quoteDepth: Int) -> NSAttributedString {
        guard quoteDepth > 0 else {
            let result = NSMutableAttributedString(attributedString: text)
            result.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: result.length))
            return result
        }
        let bar = String(repeating: "│ ", count: quoteDepth)
        let result = NSMutableAttributedString()
        result.append(NSAttributedString(string: bar, attributes: [
            .font: bodyFont(),
            .foregroundColor: NSColor.systemBlue.withAlphaComponent(0.7),
            .paragraphStyle: paragraph
        ]))
        result.append(text)
        result.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: result.length))
        return result
    }

    // MARK: - Code block

    private func appendCodeBlock(language: String?, code: String, to out: NSMutableAttributedString, indent: CGFloat) {
        let ps = NSMutableParagraphStyle()
        ps.lineSpacing = 2
        ps.paragraphSpacing = 0
        ps.firstLineHeadIndent = indent + 8
        ps.headIndent = indent + 8
        ps.tailIndent = -8
        ps.defaultTabInterval = 32

        /// A "Copy" link in the block header. In a read-only NSTextView the
        /// click comes through NSTextViewDelegate.textView(_:clickedOnLink:at:),
        /// which routes sam-copy:// back here to copy the source.
        let copyId = UUID().uuidString
        codeBlockSources[copyId] = code

        let header = NSMutableAttributedString()
        if let language, !language.isEmpty {
            header.append(NSAttributedString(
                string: language.uppercased(),
                attributes: [
                    .font: NSFont.systemFont(ofSize: max(10 * scale, 8), weight: .medium),
                    .foregroundColor: NSColor.secondaryLabelColor,
                    .backgroundColor: NSColor.secondaryLabelColor.withAlphaComponent(0.1),
                    .paragraphStyle: ps
                ]
            ))
        }
        header.append(NSAttributedString(
            string: "  Copy",
            attributes: [
                .font: NSFont.systemFont(ofSize: max(10 * scale, 8), weight: .medium),
                .foregroundColor: NSColor.linkColor,
                .link: URL(string: "\(Self.copyLinkScheme)://copy/\(copyId)") as Any,
                .paragraphStyle: ps
            ]
        ))
        header.append(NSAttributedString(string: "\n"))
        out.append(header)

        let body = NSMutableAttributedString(
            string: code.hasSuffix("\n") ? code : code + "\n",
            attributes: [
                .font: codeFont(),
                .foregroundColor: NSColor.labelColor,
                .backgroundColor: NSColor.controlBackgroundColor,
                .paragraphStyle: ps
            ]
        )
        let full = NSRange(location: 0, length: body.length)
        body.addAttribute(.paragraphStyle, value: ps, range: full)
        out.append(body)
        appendSeparator(to: out, size: 10)
    }

    // MARK: - Lists

    private func appendList(
        type: MarkdownASTNode.ListType,
        items: [MarkdownASTNode.ListItemNode],
        to out: NSMutableAttributedString,
        indent: CGFloat,
        quoteDepth: Int
    ) {
        for (index, item) in items.enumerated() {
            let itemIndent = indent + CGFloat(item.indentLevel) * 24
            let marker: String
            switch type {
            case .unordered: marker = "•\t"
            case .ordered: marker = "\(item.number ?? (index + 1)).\t"
            case .task: marker = (item.isChecked ?? false) ? "☑\t" : "☐\t"
            }

            /// One paragraph per list item: marker + inline content of its
            /// children (a list item's children are usually a single paragraph).
            let ps = NSMutableParagraphStyle()
            ps.alignment = textAlignment
            ps.lineSpacing = 4
            ps.paragraphSpacing = 4
            ps.firstLineHeadIndent = itemIndent
            ps.headIndent = itemIndent + 22
            let quoteIndent = CGFloat(quoteDepth) * 16
            ps.firstLineHeadIndent += quoteIndent
            ps.headIndent += quoteIndent
            ps.tabStops = [NSTextTab(textAlignment: .left, location: itemIndent + quoteIndent + 22, options: [:])]

            let line = NSMutableAttributedString()
            if quoteDepth > 0 {
                line.append(NSAttributedString(string: String(repeating: "│ ", count: quoteDepth), attributes: [
                    .font: bodyFont(),
                    .foregroundColor: NSColor.systemBlue.withAlphaComponent(0.7),
                    .paragraphStyle: ps
                ]))
            }
            line.append(NSAttributedString(string: marker, attributes: [
                .font: bodyFont(),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: ps
            ]))
            /// Nested lists are emitted AFTER this item's own line - not while
            /// walking the children (that put the sub-bullets above the parent
            /// item's text).
            var nestedLists: [(MarkdownASTNode.ListType, [MarkdownASTNode.ListItemNode])] = []
            for child in item.children {
                switch child {
                case .paragraph(let inlineChildren):
                    line.append(inlineAttributed(inlineChildren, style: InlineStyle(color: NSColor.labelColor)))
                case .list(let nestedType, let nestedItems):
                    nestedLists.append((nestedType, nestedItems))
                default:
                    line.append(inlineAttributed([child], style: InlineStyle(color: NSColor.labelColor)))
                }
            }
            /// Trim the trailing newline a child paragraph may add.
            if line.length > 0, line.string.hasSuffix("\n") {
                line.deleteCharacters(in: NSRange(location: line.length - 1, length: 1))
            }
            line.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: ps, .font: bodyFont()]))
            line.addAttribute(.paragraphStyle, value: ps, range: NSRange(location: 0, length: line.length))
            out.append(line)
            for (nestedType, nestedItems) in nestedLists {
                appendList(type: nestedType, items: nestedItems, to: out, indent: itemIndent + 22, quoteDepth: quoteDepth)
            }
        }
        appendSeparator(to: out, size: 10)
    }

    // MARK: - Tables

    private enum CellAlignment { case left, center, right }

    private func alignment(_ index: Int, _ alignments: [MarkdownASTNode.TableAlignment]) -> CellAlignment {
        guard index < alignments.count else { return .left }
        switch alignments[index] {
        case .left: return .left
        case .center: return .center
        case .right: return .right
        }
    }

    /// A real grid: NSTextTable with a bold header row and alternating row
    /// shading, matching the SwiftUI Grid renderer.
    private func appendTable(
        headers: [String],
        alignments: [MarkdownASTNode.TableAlignment],
        rows: [[String]],
        to out: NSMutableAttributedString
    ) {
        let columns = max(headers.count, rows.map(\.count).max() ?? 0)
        guard columns > 0 else { return }

        let table = NSTextTable()
        table.numberOfColumns = columns
        table.layoutAlgorithm = .automaticLayoutAlgorithm
        table.collapsesBorders = true
        table.hidesEmptyCells = false

        let cellPad: CGFloat = 6
        let borderWidth: CGFloat = 0.5

        func cellBlock(row: Int, col: Int) -> NSTextTableBlock {
            let block = NSTextTableBlock(
                table: table,
                startingRow: row,
                rowSpan: 1,
                startingColumn: col,
                columnSpan: 1
            )
            block.setWidth(cellPad, type: .absoluteValueType, for: .padding)
            block.setWidth(borderWidth, type: .absoluteValueType, for: .border)
            block.setWidth(0.2, type: .absoluteValueType, for: .border, edge: .minY)
            block.setWidth(0.2, type: .absoluteValueType, for: .border, edge: .maxY)
            block.setWidth(0.2, type: .absoluteValueType, for: .border, edge: .minX)
            block.setWidth(0.2, type: .absoluteValueType, for: .border, edge: .maxX)
            block.verticalAlignment = .top
            return block
        }

        func appendRow(_ cells: [String], isHeader: Bool, rowIndex: Int) {
            for col in 0..<columns {
                let text = col < cells.count ? cells[col] : ""
                let block = cellBlock(row: rowIndex, col: col)
                if isHeader {
                    block.backgroundColor = NSColor.secondaryLabelColor.withAlphaComponent(0.15)
                } else if rowIndex % 2 == 1 {
                    block.backgroundColor = NSColor.secondaryLabelColor.withAlphaComponent(0.05)
                }

                let ps = NSMutableParagraphStyle()
                ps.textBlocks = [block]
                switch alignment(col, alignments) {
                case .left: ps.alignment = .left
                case .center: ps.alignment = .center
                case .right: ps.alignment = .right
                }

                /// Cell content supports inline markdown.
                let style = InlineStyle(
                    bold: isHeader,
                    color: NSColor.labelColor
                )
                let parsed = parseInlineMarkdown(text)
                let cellText = inlineAttributed(parsed, style: style)
                let mutable = NSMutableAttributedString(attributedString: cellText)
                if mutable.length == 0 {
                    mutable.append(NSAttributedString(string: " ", attributes: [.font: bodyFont()]))
                }
                mutable.append(NSAttributedString(string: "\n", attributes: [.font: bodyFont()]))
                mutable.addAttribute(.paragraphStyle, value: ps, range: NSRange(location: 0, length: mutable.length))
                out.append(mutable)
            }
        }

        appendRow(headers, isHeader: true, rowIndex: 0)
        for (i, row) in rows.enumerated() {
            appendRow(row, isHeader: false, rowIndex: i + 1)
        }
        out.append(NSAttributedString(string: "\n"))
    }

    /// Table cells arrive as plain strings from the parser; run the inline
    /// parser on them so `**bold**`, `` `code` `` and links inside a cell
    /// still style.
    private func parseInlineMarkdown(_ text: String) -> [MarkdownASTNode] {
        let parser = MarkdownInlineParser()
        return parser.parse(text)
    }

    // MARK: - Inline

    private func inlineAttributed(
        _ nodes: [MarkdownASTNode],
        style: InlineStyle,
        fontOverride: NSFont? = nil
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for node in nodes {
            result.append(inlineAttributed(node, style: style, fontOverride: fontOverride))
        }
        return result
    }

    private func inlineAttributed(
        _ node: MarkdownASTNode,
        style: InlineStyle,
        fontOverride: NSFont? = nil
    ) -> NSAttributedString {
        switch node {
        case .text(let text):
            return styled(text, style: style, fontOverride: fontOverride)

        case .strong(let children):
            var nested = style
            nested.bold = true
            return inlineAttributed(children, style: nested, fontOverride: fontOverride)

        case .emphasis(let children):
            var nested = style
            nested.italic = true
            return inlineAttributed(children, style: nested, fontOverride: fontOverride)

        case .strikethrough(let children):
            var nested = style
            nested.strikethrough = true
            return inlineAttributed(children, style: nested, fontOverride: fontOverride)

        case .inlineCode(let code):
            var nested = style
            nested.inlineCode = true
            return styled(code, style: nested, fontOverride: fontOverride)

        case .link(let text, let url):
            var nested = style
            nested.link = URL(string: url)
            return inlineAttributed([.text(text.isEmpty ? url : text)], style: nested, fontOverride: fontOverride)

        case .softBreak:
            return styled(" ", style: style, fontOverride: fontOverride)

        case .hardBreak:
            return styled("\n", style: style, fontOverride: fontOverride)

        case .image(let altText, let url):
            return styled("[Image: \(altText.isEmpty ? url : altText)]", style: style, fontOverride: fontOverride)

        default:
            /// Nested block inside an inline context - render its plain text.
            let sub = NSMutableAttributedString()
            if case .paragraph(let children) = node {
                return inlineAttributed(children, style: style, fontOverride: fontOverride)
            }
            sub.append(inlineAttributed([node], style: style, fontOverride: fontOverride))
            return sub
        }
    }

    /// Builds a styled run for plain text under the current inline style.
    private func styled(_ text: String, style: InlineStyle, fontOverride: NSFont? = nil) -> NSAttributedString {
        var attrs: [NSAttributedString.Key: Any] = [:]

        if style.inlineCode && fontOverride == nil {
            attrs[.font] = codeFont()
            attrs[.backgroundColor] = NSColor.controlBackgroundColor
        } else {
            let base = fontOverride ?? bodyFont(style.bold ? .bold : .regular)
            var font = base
            if style.italic {
                let traits = base.fontDescriptor.symbolicTraits.union(.italic)
                let descriptor = base.fontDescriptor.withSymbolicTraits(traits)
                if let italicFont = NSFont(descriptor: descriptor, size: base.pointSize) {
                    font = italicFont
                }
            }
            if style.bold && fontOverride != nil {
                /// ADJUST: headings already bold by size; force the weight.
                font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
            }
            attrs[.font] = font
        }

        attrs[.foregroundColor] = style.link != nil ? NSColor.linkColor : (style.color ?? NSColor.labelColor)
        if style.strikethrough {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        if let link = style.link {
            attrs[.link] = link
        }
        return NSAttributedString(string: text, attributes: attrs)
    }
}