// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import SwiftUI
import AppKit

/// Read-only, fully selectable markdown text rendered by a single NSTextView.
///
/// SwiftUI's `.textSelection(.enabled)` only selects within one `Text`, so the
/// block-based SwiftUI renderer (paragraph per Text, heading per Text, ...)
/// could only ever select a single paragraph at a time. An NSTextView backed
/// by the converted attributed string gives native, continuous selection over
/// the whole message (and standard ⌘A / ⌘C behaviour).
///
/// Used for completed messages. Streaming messages keep the SwiftUI renderer
/// (they change on every line, and an NSTextView re-laid-out per line is not
/// cheaper than the SwiftUI diff).
struct SelectableMarkdownView: NSViewRepresentable {
    let content: String
    let fontSizeScale: Double
    /// Body alignment: user messages hug the right edge of their row.
    var textAlignment: NSTextAlignment = .left

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var lastContent: String?
        var lastScale: Double?
        var lastAlignment: NSTextAlignment = .left

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            let url: URL?
            if let u = link as? URL {
                url = u
            } else if let string = link as? String {
                url = URL(string: string)
            } else {
                url = nil
            }

            /// Code block "Copy" link: sam-copy://copy/<id> -> look up the
            /// rendered source and copy it to the pasteboard.
            if let url, url.scheme == MarkdownAttributedRenderer.copyLinkScheme {
                let id = url.pathComponents.last ?? ""
                if let source = MarkdownAttributedStringCache.shared.codeSource(for: id) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(source, forType: .string)
                }
                return true
            }

            if let url {
                NSWorkspace.shared.open(url)
                return true
            }
            return false
        }
    }

    func makeNSView(context: Context) -> NSTextView {
        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.linkTextAttributes = [.foregroundColor: NSColor.linkColor]
        textView.delegate = context.coordinator
        return textView
    }

    func updateNSView(_ textView: NSTextView, context: Context) {
        if context.coordinator.lastContent == content,
           context.coordinator.lastScale == fontSizeScale,
           context.coordinator.lastAlignment == textAlignment {
            return
        }
        let attributed = MarkdownAttributedStringCache.shared.attributed(
            for: content,
            fontSizeScale: fontSizeScale,
            alignment: textAlignment
        )
        textView.textStorage?.setAttributedString(attributed)
        context.coordinator.lastContent = content
        context.coordinator.lastScale = fontSizeScale
        context.coordinator.lastAlignment = textAlignment
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 1, width.isFinite else { return nil }
        let height = MarkdownAttributedStringCache.shared.height(
            for: content,
            fontSizeScale: fontSizeScale,
            width: width,
            alignment: textAlignment
        )
        return CGSize(width: width, height: height)
    }
}

/// Converts markdown to an NSAttributedString once per (content, scale) and
/// caches both the string and its measured height per width.
///
/// A completed message's view body is re-evaluated whenever its parent
/// re-renders (every streaming chunk of a later message); re-parsing the
/// markdown each time would put an O(message) parse on every frame.
@MainActor
final class MarkdownAttributedStringCache {
    static let shared = MarkdownAttributedStringCache()

    private struct Entry {
        let key: String
        let attributed: NSAttributedString
        var heights: [Int: CGFloat]
    }

    private var entries: [Entry] = []
    private let maxEntries = 60

    private func key(for content: String, fontSizeScale: Double, alignment: NSTextAlignment) -> String {
        "\(content.count)|\(fontSizeScale)|\(alignment.rawValue)|\(content.hashValue)"
    }

    private func entryIndex(for key: String) -> Int? {
        entries.firstIndex { $0.key == key }
    }

    /// Code block sources by the id in their "Copy" link.
    private var codeSources: [String: String] = [:]

    func codeSource(for id: String) -> String? {
        codeSources[id]
    }

    func attributed(for content: String, fontSizeScale: Double, alignment: NSTextAlignment = .left) -> NSAttributedString {
        let cacheKey = key(for: content, fontSizeScale: fontSizeScale, alignment: alignment)
        if let index = entryIndex(for: cacheKey) {
            return entries[index].attributed
        }

        let parser = MarkdownASTParser()
        let ast = parser.parse(content)
        /// On-screen renderer: same sizes/spacing as the SwiftUI block renderer
        /// that drew the message while it streamed, scaled by fontSizeScale.
        let renderer = MarkdownAttributedRenderer(fontSizeScale: fontSizeScale, textAlignment: alignment)
        let result = renderer.render(ast)
        for (id, source) in renderer.codeBlockSources {
            codeSources[id] = source
        }

        entries.append(Entry(key: cacheKey, attributed: result, heights: [:]))
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
        return result
    }

    func height(for content: String, fontSizeScale: Double, width: CGFloat, alignment: NSTextAlignment = .left) -> CGFloat {
        let cacheKey = key(for: content, fontSizeScale: fontSizeScale, alignment: alignment)
        let attributed = attributed(for: content, fontSizeScale: fontSizeScale, alignment: alignment)
        if let index = entryIndex(for: cacheKey), let cached = entries[index].heights[Int(width.rounded())] {
            return cached
        }

        let storage = NSTextStorage(attributedString: attributed)
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        let layoutManager = NSLayoutManager()
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        let measured = max(ceil(used.height) + 6, 1)

        if let index = entryIndex(for: cacheKey) {
            entries[index].heights[Int(width.rounded())] = measured
        }
        return measured
    }
}