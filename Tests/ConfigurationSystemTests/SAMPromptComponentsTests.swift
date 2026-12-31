// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import ConfigurationSystem

/// Pin the structural properties of the SAM component library.
///
/// v30: the prompt is the minimal rewrite - 7 components / ~3.3k characters
/// (v29 was 14 components / 18.8k). The per-tool operations and parameter
/// detail live in the tool schemas; the prompt carries one line per behaviour
/// that has gone wrong in production.
///
/// These tests verify that:
/// - Every function on `SAMPromptComponents` returns non-empty content with a heading.
/// - The wiring literal in `defaultConfigurations()` references every component.
/// - SAM Minimal is gone (SAM Default is the minimal prompt).
/// - No component content is duplicated in the rendered prompt.
/// - The rules are stated once, and the prompt stays under its character ratchet.
final class SAMPromptComponentsTests: XCTestCase {

    /// Whitelist of all public functions on `SAMPromptComponents`. If you
    /// add a new component, add it here AND in the literal in
    /// `defaultConfigurations()`. The wiring test below fails if either
    /// side drifts.
    private let componentTitles: [(name: String, value: String)] = [
        ("Current Date Context", SAMPromptComponents.currentDateContext()),
        ("Core Identity", SAMPromptComponents.coreIdentity()),
        ("Effort Proportionality", SAMPromptComponents.effortProportionality()),
        ("Tool Usage", SAMPromptComponents.toolUsage()),
        ("Workflow Loop", SAMPromptComponents.workflowLoop()),
        ("Safety", SAMPromptComponents.safety()),
        ("Data Integrity", SAMPromptComponents.dataIntegrity()),
        ("Workflow Mode", SAMPromptComponents.workflowMode()),
    ]

    /// Every component must return non-empty content. Empty content would
    /// produce an empty `## Title` heading in the prompt, which both
    /// wastes tokens and breaks test assertions that look for the
    /// component's title.
    func testAllComponentsReturnNonEmptyContent() {
        for (title, content) in componentTitles {
            XCTAssertFalse(
                content.isEmpty,
                "\(title) returned empty content"
            )
        }
    }

    /// Every component must include its title as a heading. The model uses
    /// these headings to skip to relevant sections. Pin them so a future
    /// rewrite cannot accidentally drop the heading.
    func testAllComponentsIncludeTheirHeading() {
        let expectedHeadings: [String: String] = [
            "Workflow Mode": "WORKFLOW MODE",
        ]
        for (title, content) in componentTitles {
            let heading = expectedHeadings[title] ?? title
            let hasH2 = content.contains("## \(heading)")
            let hasH3 = content.contains("### \(heading)")
            XCTAssertTrue(
                hasH2 || hasH3,
                "\(title) content does not contain a `## \(heading)` or `### \(heading)` heading. The headings are how the model navigates the prompt."
            )
        }
    }

    /// The wiring literal in `defaultConfigurations()` must reference every
    /// component produced here. If you add a function to `SAMPromptComponents`,
    /// add it to the literal. If you remove one, remove it from the literal.
    func testDefaultConfigurationsWiresEveryComponent() {
        guard let samDefault = SystemPromptConfiguration.defaultConfigurations().first(where: { $0.id == UUID(uuidString: "00000000-0000-0000-0000-000000000001") }) else {
            XCTFail("SAM Default configuration missing.")
            return
        }

        let configuredTitles = Set(samDefault.components.map { $0.title })
        for (title, _) in componentTitles {
            // Workflow Mode is conditional (isEnabled=false in default). It is
            // still wired into the configuration literal, just disabled by
            // default. Verify it is present even when not enabled.
            XCTAssertTrue(
                configuredTitles.contains(title),
                "SAM Default configuration literal does not include \(title). Add it to defaultConfigurations() in SystemPromptConfiguration.swift."
            )
        }
    }

    /// v27: `Dynamic Iterations` referenced a tool that does not exist. Pin its
    /// absence so a future regression cannot silently re-add it.
    func testDynamicIterationsIsRemoved() {
        guard let samDefault = SystemPromptConfiguration.defaultConfigurations().first(where: { $0.id == UUID(uuidString: "00000000-0000-0000-0000-000000000001") }) else {
            XCTFail("SAM Default configuration missing.")
            return
        }
        XCTAssertFalse(
            samDefault.components.contains(where: { $0.title.contains("Dynamic Iterations") }),
            "Dynamic Iterations component must NOT be in the configuration. It referenced increase_max_iterations which is not a registered MCP tool."
        )
    }

    /// v29 merged the rule components; v30 merged the rest.
    ///
    /// v29: Tool-Backed Claims + Narration Without Action -> Tool Usage;
    /// Completion Criteria + Generation Loop Detection + Todo Integrity +
    /// Execution Standards -> Workflow Loop; User Data Boundaries -> Data
    /// Integrity.
    ///
    /// v30: User Autonomy + Scope Honesty + Stop Means Stop -> the surviving
    /// sections; Pre-Response Checklist, Communication and Context & Memory
    /// removed (the tool schema and listing carry their content).
    ///
    /// Pin their absence as separate components so they do not creep back.
    func testMergedComponentsAreNotStandalone() {
        guard let samDefault = SystemPromptConfiguration.defaultConfigurations().first(where: { $0.id == UUID(uuidString: "00000000-0000-0000-0000-000000000001") }) else {
            XCTFail("SAM Default configuration missing.")
            return
        }
        let mergedAway = [
            "Tool-Backed Claims",
            "Narration Without Action",
            "Completion Criteria",
            "Generation Loop Detection",
            "Todo Integrity",
            "Execution Standards",
            "Operational Modes",
            "User Data Boundaries",
            "Workflow Loop Principles",
            "User Autonomy",
            "Scope Honesty",
            "Stop Means Stop",
            "Pre-Response Checklist",
            "Communication",
            "Context & Memory",
        ]
        let titles = Set(samDefault.components.map { $0.title })
        for title in mergedAway {
            XCTAssertFalse(
                titles.contains(title),
                "\(title) was merged into a surviving component in v29/v30. Do not re-add it as a standalone component - that is how the prompt grew back."
            )
        }
    }

    /// v30: SAM Minimal is gone. SAM Default is the minimal prompt now.
    func testSAMMinimalIsRemoved() {
        let configs = SystemPromptConfiguration.defaultConfigurations()
        let minimalId = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
        XCTAssertNil(configs.first(where: { $0.id == minimalId }), "SAM Minimal (00000000-0000-0000-0000-000000000004) was removed in v30 - the default prompt is the minimal prompt now.")
        XCTAssertFalse(configs.contains(where: { $0.name == "SAM Minimal" }), "SAM Minimal was removed in v30.")
        XCTAssertEqual(configs.count, 1, "SAM Default should be the only built-in configuration.")
    }

    /// No component content appears twice in the generated SAM Default prompt.
    func testNoComponentContentIsDuplicatedInSAMDefault() {
        guard let samDefault = SystemPromptConfiguration.defaultConfigurations().first(where: { $0.id == UUID(uuidString: "00000000-0000-0000-0000-000000000001") }) else {
            XCTFail("SAM Default configuration missing.")
            return
        }
        let bodies = samDefault.components.filter { $0.isEnabled }.map { $0.content }
        var seen: [String: Int] = [:]
        for body in bodies { seen[body, default: 0] += 1 }
        let duplicates = seen.filter { $0.value > 1 }
        XCTAssertTrue(
            duplicates.isEmpty,
            "SAM Default contains duplicated component content (\(duplicates.count) duplicated block(s)). Each rule should be stated once."
        )
    }

    /// The same rule must not be restated inside the prompt either.
    func testRulePhrasesAreStatedOnce() {
        guard let samDefault = SystemPromptConfiguration.defaultConfigurations().first(where: { $0.id == UUID(uuidString: "00000000-0000-0000-0000-000000000001") }) else {
            XCTFail("SAM Default configuration missing.")
            return
        }
        let prompt = samDefault.generateSystemPrompt()
        for phrase in [
            "did not come from a tool call in this turn",
            "I already searched this session",
            "Describing a tool action without calling the tool is fabrication",
            "generation loop",
            "stall signal",
            "STOP, HALT, WAIT or ENOUGH",
            "is not evidence of correctness",
            "identity/definition of a proper noun",
        ] {
            let count = prompt.components(separatedBy: phrase).count - 1
            XCTAssertEqual(
                count, 1,
                "\"\(phrase)\" appears \(count) times in the SAM Default prompt; it must appear once. v30 gives each rule a single home."
            )
        }
    }

    /// v28: SAM Default previously mandated a web call as the FIRST action for
    /// "ANY question about real-world information", listed `recipes` as a
    /// trigger, and closed with "Depth over speed". That combination made the
    /// model research trivial questions for minutes. Pin the removals and the
    /// presence of the counterweight.
    func testResearchMandateIsProportional() {
        let toolUsage = SAMPromptComponents.toolUsage()
        let effort = SAMPromptComponents.effortProportionality()
        let combined = toolUsage + effort + SAMPromptComponents.coreIdentity()

        XCTAssertFalse(
            combined.contains("Your FIRST action must be a web_operations tool call"),
            "The unconditional research-first mandate must stay removed - it caused minutes of research on simple questions."
        )
        XCTAssertFalse(
            toolUsage.contains("Depth over speed"),
            "'Depth over speed' must stay removed; it explicitly told the model to prefer thoroughness over the user's time."
        )
        XCTAssertFalse(
            toolUsage.contains("comparisons, recipes, products"),
            "`recipes` must not be listed as a trigger for mandatory web research."
        )
        XCTAssertTrue(
            effort.contains("## Effort Proportionality"),
            "Effort Proportionality must exist as the counterweight to the tool-mandating rules."
        )
    }

    /// Ordering matters: the effort budget has to be read before the rules that
    /// mandate tool calls, otherwise the model triages after it has already
    /// committed to researching.
    func testEffortProportionalityPrecedesToolUsage() {
        guard let samDefault = SystemPromptConfiguration.defaultConfigurations().first(where: { $0.id == UUID(uuidString: "00000000-0000-0000-0000-000000000001") }) else {
            XCTFail("SAM Default configuration missing.")
            return
        }
        let prompt = samDefault.generateSystemPrompt()
        guard let budgetIndex = prompt.range(of: "## Effort Proportionality"),
              let toolIndex = prompt.range(of: "## Tool Usage") else {
            XCTFail("Expected both Effort Proportionality and Tool Usage sections in the prompt.")
            return
        }
        XCTAssertTrue(
            budgetIndex.lowerBound < toolIndex.lowerBound,
            "Effort Proportionality must appear before Tool Usage so the model reads its effort budget before any tool mandate."
        )
    }

    /// Prompt size ratchet.
    ///
    /// v29 rendered at ~18.8k characters (~4.7k tokens). v30 is the minimal
    /// rewrite: 7 components / ~3.3k characters (~0.8k tokens). v31 adds the
    /// proper-noun identity guard (~580 chars across Effort Proportionality,
    /// Tool Usage and Data Integrity), so the ratchet moves from 4,000 to
    /// 4,600.
    ///
    /// Lower it as the prompt is slimmed; raise it only deliberately, with the
    /// reason in the commit message.
    func testSAMDefaultPromptStaysUnderCharacterBudget() {
        guard let samDefault = SystemPromptConfiguration.defaultConfigurations().first(where: { $0.id == UUID(uuidString: "00000000-0000-0000-0000-000000000001") }) else {
            XCTFail("SAM Default configuration missing.")
            return
        }
        let prompt = samDefault.generateSystemPrompt()
        XCTAssertLessThan(
            prompt.count, 4_600,
            "SAM Default system prompt is \(prompt.count) characters. Ratchet is 4,600. If this growth is intentional, raise the ratchet with a reason in the commit message."
        )
    }

    /// Component-count ratchet: v30 collapsed the rule set into 7 components
    /// plus the conditional Workflow Mode.
    func testSAMDefaultComponentCountStaysSmall() {
        guard let samDefault = SystemPromptConfiguration.defaultConfigurations().first(where: { $0.id == UUID(uuidString: "00000000-0000-0000-0000-000000000001") }) else {
            XCTFail("SAM Default configuration missing.")
            return
        }
        XCTAssertLessThanOrEqual(
            samDefault.components.count, 8,
            "SAM Default has \(samDefault.components.count) components; v30 consolidated to 8 (7 + conditional Workflow Mode). Add a rule to an existing component before adding a new component."
        )
    }
}