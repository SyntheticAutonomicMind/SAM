// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import ConfigurationSystem

/// Pin the structural properties of the SAM component library.
///
/// v29: the prompt was consolidated from 21 components / 45,852 characters
/// (~11.5k tokens) to 14 components / ~20.5k characters. Seven components
/// restated the same tool/narration/completion rules; they are now two
/// components (Tool Usage, Workflow Loop), and User Data Boundaries folded
/// into Data Integrity.
///
/// These tests verify that:
/// - Every function on `SAMPromptComponents` returns non-empty content with a heading.
/// - The wiring literal in `defaultConfigurations()` references every component.
/// - SAM Minimal reuses the same atomic rule titles as SAM Default so the
///   rule-coverage claim is testable.
/// - No component content is duplicated in the rendered prompt, and the prompt
///   stays under a character ratchet that was lowered with the v29 consolidation.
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
        ("User Autonomy", SAMPromptComponents.userAutonomy()),
        ("Scope Honesty", SAMPromptComponents.scopeHonesty()),
        ("Stop Means Stop", SAMPromptComponents.stopMeansStop()),
        ("Pre-Response Checklist", SAMPromptComponents.preResponseChecklist()),
        ("Communication", SAMPromptComponents.communication()),
        ("Context & Memory", SAMPromptComponents.contextMemory()),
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

    /// Every component must include its title as a heading. The
    /// model uses these headings to skip to relevant sections in long
    /// prompts. Pin them so a future rewrite cannot accidentally drop the
    /// heading.
    func testAllComponentsIncludeTheirHeading() {
        let expectedHeadings: [String: String] = [
            "Workflow Loop": "Workflow Loop",
            "Workflow Mode": "WORKFLOW MODE",
        ]
        for (title, content) in componentTitles {
            let heading = expectedHeadings[title] ?? title
            let hasH2 = content.contains("## \(heading)")
            let hasH3 = content.contains("### \(heading)")
            XCTAssertTrue(
                hasH2 || hasH3,
                "\(title) content does not contain a `## \(heading)` or `### \(heading)` heading. The headings are how the model navigates long prompts."
            )
        }
    }

    /// The wiring literal in `defaultConfigurations()` must reference every
    /// component produced here. If you add a new function to
    /// `SAMPromptComponents`, add it to the literal. If you remove one,
    /// remove it from the literal. This test catches both directions of
    /// drift before they ship.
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

    /// `Dynamic Iterations` was removed in v27 because it referenced a tool
    /// (`increase_max_iterations`) that does not exist. Pin its absence so
    /// a future regression cannot silently re-add a component that promises
    /// a tool the model cannot call.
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

    /// v29 merged the v25-v28 rule components. Pin their absence as separate
    /// components so they do not creep back as duplicate blocks - each rule
    /// has one home now (Tool Usage or Workflow Loop or Data Integrity).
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
        ]
        let titles = Set(samDefault.components.map { $0.title })
        for title in mergedAway {
            XCTAssertFalse(
                titles.contains(title),
                "\(title) is merged into Tool Usage / Workflow Loop / Data Integrity in v29. Do not re-add it as a standalone component - that is how the v28 prompt grew 21 components restating the same rules."
            )
        }
    }

    /// SAM Minimal must reuse the same atomic rule titles as SAM Default.
    /// This is what makes it possible to verify "Minimal covers everything
    /// Default covers" in a test - same titles, different content.
    func testSAMMinimalCoversSameRulesAsDefault() {
        let samDefault = SystemPromptConfiguration.defaultConfigurations().first(where: { $0.id == UUID(uuidString: "00000000-0000-0000-0000-000000000001") })
        let samMinimal = SystemPromptConfiguration.defaultConfigurations().first(where: { $0.id == UUID(uuidString: "00000000-0000-0000-0000-000000000004") })
        guard let defaultConfig = samDefault, let minimalConfig = samMinimal else {
            XCTFail("SAM Default and/or SAM Minimal configuration missing.")
            return
        }

        let defaultTitles = Set(defaultConfig.components.map { $0.title })
        let minimalTitles = Set(minimalConfig.components.map { $0.title })

        // Atomic rules that must be in both. SAM Minimal is allowed to skip
        // the long-form routing/tool-selection/communication/context sections
        // (those are not in the SAM Minimal compact set).
        let sharedTitles = [
            "Effort Proportionality",
            "Data Integrity",
            "User Autonomy",
            "Scope Honesty",
            "Workflow Loop",
            "Stop Means Stop",
        ]
        for title in sharedTitles {
            XCTAssertTrue(
                defaultTitles.contains(title),
                "SAM Default should include \(title)."
            )
            XCTAssertTrue(
                minimalTitles.contains(title),
                "SAM Minimal should include \(title). If you intentionally dropped it, update this test and document the reason."
            )
        }
    }

    /// v28: the "SAM-Specific Patterns" slot re-rendered
    /// `workflowLoopPrinciples()` a second time, duplicating ~900 tokens and
    /// reading to the model as emphasis on the same instruction. Pin that no
    /// component content appears twice in the generated SAM Default prompt.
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

    /// v29: the same rule must not be restated inside one prompt either.
    /// Spot-check the phrases that were duplicated in v28: "a verified lookup
    /// must BE a verified lookup" and the "I'll search..." abandonment line.
    /// Each should appear once (the cross-reference in another component is
    /// allowed to point at the owning section, not restate the rule).
    func testRulePhrasesAreStatedOnce() {
        guard let samDefault = SystemPromptConfiguration.defaultConfigurations().first(where: { $0.id == UUID(uuidString: "00000000-0000-0000-0000-000000000001") }) else {
            XCTFail("SAM Default configuration missing.")
            return
        }
        let prompt = samDefault.generateSystemPrompt()
        for phrase in [
            "a verified lookup must BE a verified lookup",
            "Recent-session history is irrelevant",
            "Format inertia is not a tool call",
            "Generation Loop Detection",
            "Todo Integrity",
            "stall, not an answer",
        ] {
            let count = prompt.components(separatedBy: phrase).count - 1
            XCTAssertEqual(
                count, 1,
                "\"\(phrase)\" appears \(count) times in the SAM Default prompt; it must appear once. v29 gave each rule a single home."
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
        let checklist = SAMPromptComponents.preResponseChecklist()
        let proportionality = SAMPromptComponents.effortProportionality()
        let combined = toolUsage + checklist + SAMPromptComponents.coreIdentity()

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
            proportionality.contains("## Effort Proportionality"),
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
    /// v28 rendered at ~40.8k characters (~10.2k tokens). v29 consolidated the
    /// 21 components to 14 and cut the prompt to ~20.5k characters (~5.1k
    /// tokens) - a 55% reduction. The ratchet is set just above the v29 size
    /// so any silent re-inflation fails here before it ships.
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
            prompt.count, 22_000,
            "SAM Default system prompt is \(prompt.count) characters. Ratchet is 22,000. If this growth is intentional, raise the ratchet with a reason in the commit message."
        )
    }

    /// Component-count ratchet: v29 collapsed the rule set into 14 components.
    func testSAMDefaultComponentCountStaysSmall() {
        guard let samDefault = SystemPromptConfiguration.defaultConfigurations().first(where: { $0.id == UUID(uuidString: "00000000-0000-0000-0000-000000000001") }) else {
            XCTFail("SAM Default configuration missing.")
            return
        }
        XCTAssertLessThanOrEqual(
            samDefault.components.count, 14,
            "SAM Default has \(samDefault.components.count) components; v29 consolidated to 14. Add a rule to an existing component before adding a new component."
        )
    }
}