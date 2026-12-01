// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import ConfigurationSystem

/// Pins where personality text lands in a composed system prompt.
///
/// The inline merge logic that used to live in
/// `AgentOrchestrator+RequestPrep` searched for the first `## ` in the prompt
/// and inserted there. In SAM Default that heading is `## Current Date
/// Context`, so every personality was injected at the very top of the prompt -
/// above `## Core Identity` and above every operating rule - while the comment
/// above it claimed it was being placed after Core Identity.
///
/// Prompts are built from `defaultConfigurations()` directly rather than
/// through `SystemPromptManager`, because the manager persists the selection
/// and a test should not rewrite the user's chosen system prompt.
final class PersonalityMergeTests: XCTestCase {

    private static let samDefaultId = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private static let samMinimalId = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!

    private static func samDefault() -> SystemPromptConfiguration? {
        SystemPromptConfiguration.defaultConfigurations().first { $0.id == samDefaultId }
    }

    private static func samMinimal() -> SystemPromptConfiguration? {
        SystemPromptConfiguration.defaultConfigurations().first { $0.id == samMinimalId }
    }

    /// Byte offsets of the markers that define personality placement.
    private func offsets(_ prompt: String) -> [String: Int] {
        let needles = [
            "## Core Identity",
            "PERSONALITY TRAITS",
            "## Effort Proportionality",
            "## Tool Usage",
            "## Current Date Context",
            "You are SAM, an AI assistant",
        ]
        var result: [String: Int] = [:]
        for needle in needles {
            if let range = prompt.range(of: needle) {
                result[needle] = prompt.distance(from: prompt.startIndex, to: range.lowerBound)
            }
        }
        return result
    }

    /// SAM Default: personality must sit after Core Identity and before the
    /// operating rules, not at the top of the prompt.
    @MainActor
    func testPersonalityLandsAfterCoreIdentityInSAMDefault() {
        let base = Self.samDefault()?.generateSystemPrompt(toolsEnabled: true) ?? ""
        XCTAssertFalse(base.isEmpty, "SAM Default prompt did not build.")

        let merged = PersonalityManager.shared.mergePersonalityIntoPrompt(
            basePrompt: base,
            personalityId: Personality.assistant.id
        )
        let at = offsets(merged)

        guard let identity = at["## Core Identity"],
              let personality = at["PERSONALITY TRAITS"],
              let toolUsage = at["## Tool Usage"] else {
            XCTFail("Expected Core Identity, personality text, and Tool Usage in the merged prompt.")
            return
        }
        XCTAssertGreaterThan(personality, identity, "Personality must come after Core Identity, not before it.")
        XCTAssertLessThan(personality, toolUsage, "Personality must come before the operating rules.")
    }

    /// SAM Minimal carries an identity line with no heading of its own. The
    /// personality must stay adjacent to that identity rather than trailing the
    /// whole prompt.
    @MainActor
    func testPersonalityStaysNearIdentityInSAMMinimal() {
        let base = Self.samMinimal()?.generateSystemPrompt(toolsEnabled: true) ?? ""
        XCTAssertFalse(base.isEmpty, "SAM Minimal prompt did not build.")

        let merged = PersonalityManager.shared.mergePersonalityIntoPrompt(
            basePrompt: base,
            personalityId: Personality.assistant.id
        )
        let at = offsets(merged)

        guard let identity = at["You are SAM, an AI assistant"],
              let personality = at["PERSONALITY TRAITS"],
              let tools = at["## Tool Usage"] else {
            XCTFail("Expected the Minimal identity line, personality text, and Tools section.")
            return
        }
        XCTAssertGreaterThan(personality, identity)
        XCTAssertLessThan(personality, tools)
    }

    /// The original defect injected the personality above the first section.
    /// It must now sit below it and below the effort budget, both of which are
    /// ahead of the tool mandates.
    @MainActor
    func testPersonalityDoesNotOutrankFirstSection() {
        let base = Self.samDefault()?.generateSystemPrompt(toolsEnabled: true) ?? ""
        let merged = PersonalityManager.shared.mergePersonalityIntoPrompt(
            basePrompt: base,
            personalityId: Personality.assistant.id
        )
        let at = offsets(merged)
        guard let personality = at["PERSONALITY TRAITS"],
              let budget = at["## Effort Proportionality"],
              let date = at["## Current Date Context"] else {
            XCTFail("Expected personality text, Effort Proportionality, and Current Date Context.")
            return
        }
        XCTAssertGreaterThan(personality, date, "Personality must not be injected above the first section - that was the original defect.")
        XCTAssertLessThan(personality, budget)
    }

    /// A prompt with no headings at all still receives the personality, appended.
    @MainActor
    func testPersonalityAppendedWhenNoHeadingsPresent() {
        let base = "Some instructions with no headings and no wrapper."
        let merged = PersonalityManager.shared.mergePersonalityIntoPrompt(
            basePrompt: base,
            personalityId: Personality.assistant.id
        )
        XCTAssertTrue(merged.hasPrefix(base))
        XCTAssertTrue(merged.contains("PERSONALITY TRAITS"))
    }

    /// An empty personality must not modify the prompt, or the byte-stable
    /// system prompt prefix changes for no reason.
    ///
    /// Exercised through both halves of the guard rather than by registering a
    /// throwaway personality: `addPersonality` persists to UserDefaults, and a
    /// test should not write to the user's real preferences.
    @MainActor
    func testEmptyPersonalityIsANoOp() {
        let blank = Personality(
            id: UUID(),
            name: "Blank",
            description: "",
            category: .general,
            selectedTraits: [:],
            customInstructions: "   "
        )
        XCTAssertTrue(blank.isEmpty)
        XCTAssertTrue(blank.generatePromptAdditions().isEmpty)

        let base = "## Core Identity\n\nbody\n\n## Tool Usage\n\nrules\n"
        XCTAssertEqual(
            PersonalityManager.shared.mergePersonalityIntoPrompt(basePrompt: base, personalityId: blank.id),
            base
        )
        XCTAssertEqual(
            PersonalityManager.shared.mergePersonalityIntoPrompt(basePrompt: base, personalityId: nil),
            base
        )
    }

    /// Placement must be deterministic - the same prompt and personality must
    /// produce the same bytes, or the KV-cache prefix is invalidated every turn.
    @MainActor
    func testPlacementIsDeterministic() {
        let base = Self.samDefault()?.generateSystemPrompt(toolsEnabled: true) ?? ""
        let first = PersonalityManager.shared.mergePersonalityIntoPrompt(basePrompt: base, personalityId: Personality.assistant.id)
        let second = PersonalityManager.shared.mergePersonalityIntoPrompt(basePrompt: base, personalityId: Personality.assistant.id)
        XCTAssertEqual(first, second)
    }
}
