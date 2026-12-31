// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
import AppKit
import SwiftUI
@testable import UserInterface

/// The chat palette: darker canvas in dark mode (Unsloth's #181818), system
/// colours in light mode, and surfaces that stay visible against the canvas.
final class SAMThemeTests: XCTestCase {

    private func rgb(_ color: NSColor, _ appearance: NSAppearance) -> (Int, Int, Int) {
        var out: (Int, Int, Int) = (0, 0, 0)
        appearance.performAsCurrentDrawingAppearance {
            let c = color.usingColorSpace(.sRGB) ?? color
            out = (Int((c.redComponent * 255).rounded()),
                   Int((c.greenComponent * 255).rounded()),
                   Int((c.blueComponent * 255).rounded()))
        }
        return out
    }

    private let dark = NSAppearance(named: .darkAqua)!
    private let light = NSAppearance(named: .aqua)!

    func testChatBackgroundIsDarkerInDarkMode() {
        let d = rgb(NSColor(SAMTheme.chatBackground), dark)
        XCTAssertEqual(d.0, 0x18)
        XCTAssertEqual(d.1, 0x18)
        XCTAssertEqual(d.2, 0x18)
        // Darker than macOS's own dark window background (#1E1E1E).
        let system = rgb(.windowBackgroundColor, dark)
        XCTAssertLessThan(d.0, system.0, "chat canvas must be darker than the system window background")
    }

    func testChatBackgroundIsWindowColourInLightMode() {
        let l = rgb(NSColor(SAMTheme.chatBackground), light)
        XCTAssertEqual(l.0, 255)
        XCTAssertEqual(l.1, 255)
        XCTAssertEqual(l.2, 255)
    }

    func testSurfaceDiffersFromCanvasInBothModes() {
        let darkCanvas = rgb(NSColor(SAMTheme.chatBackground), dark)
        let darkSurface = rgb(NSColor(SAMTheme.surface), dark)
        XCTAssertEqual(darkSurface.0, 0x27)
        XCTAssertNotEqual(darkSurface.0, darkCanvas.0)
        XCTAssertGreaterThan(darkSurface.0, darkCanvas.0, "surface is a tone up from the canvas")

        let lightCanvas = rgb(NSColor(SAMTheme.chatBackground), light)
        let lightSurface = rgb(NSColor(SAMTheme.surface), light)
        XCTAssertNotEqual(lightSurface.0, lightCanvas.0, "light surface must not be white-on-white")
        XCTAssertLessThan(lightSurface.0, lightCanvas.0)
    }

    func testNSColorSurfaceMatchesSwiftUISurface() {
        XCTAssertEqual(rgb(SAMTheme.surfaceColor, dark).0, 0x27)
        XCTAssertEqual(rgb(SAMTheme.surfaceColor, light).0, rgb(NSColor(SAMTheme.surface), light).0)
    }
}
