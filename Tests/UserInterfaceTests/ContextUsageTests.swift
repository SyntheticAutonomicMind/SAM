// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import UserInterface
@testable import ConfigurationSystem

/// Context usage estimation behind the ring next to the composer.
final class ContextUsageTests: XCTestCase {

    private func message(_ text: String) -> EnhancedMessage {
        EnhancedMessage(content: text, isFromUser: true)
    }

    func testTokensAreCharactersOverFour() {
        let usage = ContextUsage.from(messages: [message(String(repeating: "a", count: 400))], window: 8000)
        XCTAssertEqual(usage.tokens, 100)
        XCTAssertEqual(usage.window, 8000)
        XCTAssertEqual(usage.percent, 1)
    }

    func testFractionClampsAtOne() {
        let usage = ContextUsage.from(messages: [message(String(repeating: "a", count: 80000))], window: 1000)
        XCTAssertEqual(usage.fraction, 1.0)
        XCTAssertEqual(usage.percent, 100)
    }

    func testZeroWindowIsSafe() {
        let usage = ContextUsage.from(messages: [message("hello")], window: 0)
        XCTAssertEqual(usage.fraction, 0)
        XCTAssertEqual(usage.percent, 0)
    }

    func testFormatting() {
        XCTAssertEqual(ContextUsage.format(999), "999")
        XCTAssertEqual(ContextUsage.format(1500), "1.5k")
        XCTAssertEqual(ContextUsage.format(1_200_000), "1.2M")
    }

    func testEmptyConversationStillCountsOneToken() {
        let usage = ContextUsage.from(messages: [], window: 4096)
        XCTAssertEqual(usage.tokens, 1)
    }
}