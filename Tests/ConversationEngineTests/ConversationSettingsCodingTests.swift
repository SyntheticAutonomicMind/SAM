// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import ConversationEngine

/// `ConversationSettings.contextWindowOverride` is the user's cap on the context
/// window (set when the Context slider is dragged). It is optional so that
/// conversations saved before it existed keep decoding unchanged.
final class ConversationSettingsCodingTests: XCTestCase {

    func testOverrideRoundTrips() throws {
        var settings = ConversationSettings()
        settings.contextWindowSize = 200_000
        settings.contextWindowOverride = 32_000

        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(ConversationSettings.self, from: data)

        XCTAssertEqual(decoded.contextWindowSize, 200_000)
        XCTAssertEqual(decoded.contextWindowOverride, 32_000)
    }

    /// A conversation saved before the field existed has no override.
    func testLegacyJSONDecodesWithoutOverride() throws {
        let legacy = """
        {
          "selectedModel": "openai/gpt-4o",
          "temperature": 0.7,
          "topP": 1.0,
          "contextWindowSize": 8192,
          "enableReasoning": true,
          "enableTools": true
        }
        """
        let decoded = try JSONDecoder().decode(ConversationSettings.self, from: Data(legacy.utf8))

        XCTAssertEqual(decoded.contextWindowSize, 8192)
        XCTAssertNil(decoded.contextWindowOverride, "an old conversation has no user cap - the model's window applies")
    }

    /// The display value and the user cap are separate: the discovered window
    /// must never look like a user preference once saved.
    func testDiscoveredWindowIsNotAnOverride() throws {
        var settings = ConversationSettings()
        settings.contextWindowSize = 200_000
        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(ConversationSettings.self, from: data)
        XCTAssertNil(decoded.contextWindowOverride)
    }

    /// Reasoning effort defaults to low: the higher levels are opt-in.
    func testThinkingEffortDefaultsToLow() {
        XCTAssertEqual(ConversationSettings().thinkingEffort, "low")
    }

    /// A conversation saved before thinkingEffort existed decodes to low.
    func testLegacyJSONDecodesThinkingEffortAsLow() throws {
        let legacy = """
        {
          "selectedModel": "openai/gpt-4o",
          "temperature": 0.7,
          "topP": 1.0,
          "contextWindowSize": 8192,
          "enableReasoning": true,
          "enableTools": true
        }
        """
        let decoded = try JSONDecoder().decode(ConversationSettings.self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.thinkingEffort, "low")
    }
}