// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import AppKit
import SwiftUI

/// Chat-surface colours.
///
/// macOS's own `windowBackgroundColor` in dark mode is #1E1E1E - a grey that
/// reads washed out next to the darker chat canvas people expect (Unsloth
/// Studio's dark background is #181818 with #272727 cards). The chat canvas
/// uses that darker tone in dark mode; light mode keeps the system colours.
enum SAMTheme {

    /// True when the app is currently rendering in dark mode.
    private static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private static func adaptive(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            isDark(appearance) ? dark : light
        }
    }

    /// The chat canvas behind the message list and composer.
    static let chatBackground: Color = Color(nsColor: adaptive(
        dark: NSColor(srgbRed: 0x18 / 255.0, green: 0x18 / 255.0, blue: 0x18 / 255.0, alpha: 1.0),
        light: .windowBackgroundColor
    ))

    /// Raised surfaces on the chat canvas: the sidebar, the header, the
    /// composer, the user bubble, tool cards.
    ///
    /// Dark: #272727 (Unsloth's card tone). Light: #F2F2F2 - `controlBackgroundColor`
    /// is white in light mode, which would be invisible on the white canvas.
    static let surface: Color = Color(nsColor: adaptive(
        dark: NSColor(srgbRed: 0x27 / 255.0, green: 0x27 / 255.0, blue: 0x27 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1.0)
    ))

    /// The same surface as an NSColor, for NSAttributedString attributes.
    static let surfaceColor: NSColor = adaptive(
        dark: NSColor(srgbRed: 0x27 / 255.0, green: 0x27 / 255.0, blue: 0x27 / 255.0, alpha: 1.0),
        light: NSColor(srgbRed: 0.95, green: 0.95, blue: 0.95, alpha: 1.0)
    )

    /// Hairline border between a surface and its surroundings.
    static let border: Color = Color(nsColor: adaptive(
        dark: NSColor(srgbRed: 0x3A / 255.0, green: 0x3A / 255.0, blue: 0x3A / 255.0, alpha: 1.0),
        light: .separatorColor
    ))

    /// Text on a surface, muted.
    static let mutedForeground: Color = Color(nsColor: adaptive(
        dark: NSColor(srgbRed: 0xB0 / 255.0, green: 0xB0 / 255.0, blue: 0xB0 / 255.0, alpha: 1.0),
        light: .secondaryLabelColor
    ))
}