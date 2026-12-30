// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import ConfigurationSystem

/// Regression guards for the SAM prompt revisions.
///
/// v29 rewrote the prompt as a consolidation (see SAMPromptComponents). These
/// tests pin the rules that survived the rewrite so a future simplification
/// cannot silently drop a load-bearing instruction:
///
/// - User Autonomy (v21): the user owns their time, attention and session boundaries.
/// - Scope Honesty (v22): the user-stated scope is the instruction.
/// - Tool-Backed Claims and Narration Without Action (v23/v25): no fabricated
///   tool results, no narrated tool calls. Now inside Tool Usage.
/// - Completion Criteria, Generation Loop Detection, Todo Integrity (v24/v25)
///   and the agent framing. Now inside Workflow Loop.
/// - Stop Means Stop (v25).
/// - Data Integrity + User Data Boundaries (v20) merged into Data Integrity.
///
/// Behavioral phrases are asserted by the owning component's content; presence
/// by title is asserted against the configuration literals.
final class SystemPromptConfigurationTests: XCTestCase {
    /// Hardcoded UUIDs match defaultConfigurations() in SystemPromptConfiguration.swift.
    private let samDefaultId = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let samMinimalId = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!

    private func samDefault() -> SystemPromptConfiguration? {
        SystemPromptConfiguration.defaultConfigurations().first { $0.id == samDefaultId }
    }

    private func samMinimal() -> SystemPromptConfiguration? {
        SystemPromptConfiguration.defaultConfigurations().first { $0.id == samMinimalId }
    }

    private func generatedPrompt(for config: SystemPromptConfiguration?, toolsEnabled: Bool = true, workflowModeEnabled: Bool = false) -> String {
        return config?.generateSystemPrompt(toolsEnabled: toolsEnabled, workflowModeEnabled: workflowModeEnabled) ?? ""
    }

    private func componentTitles(for config: SystemPromptConfiguration?) -> Set<String> {
        Set(config?.components.map { $0.title } ?? [])
    }

    private func componentContent(title: String, in config: SystemPromptConfiguration?) -> String {
        config?.components.first(where: { $0.title == title })?.content ?? ""
    }

    // MARK: - Version

    func testCurrentVersionIs29() {
        XCTAssertEqual(
            SystemPromptConfiguration.currentVersion,
            29,
            "Prompt system must be on version 29 after the consolidation: Tool Usage + Tool-Backed Claims + Narration Without Action merged; Workflow Loop + Completion Criteria + Generation Loop Detection + Todo Integrity + Execution Standards merged; User Data Boundaries folded into Data Integrity."
        )
    }

    // MARK: - Component presence

    func testSAMDefaultIncludesConsolidatedComponents() {
        let titles = componentTitles(for: samDefault())
        for title in [
            "Tool Usage",
            "Workflow Loop",
            "Data Integrity",
            "User Autonomy",
            "Scope Honesty",
            "Stop Means Stop",
            "Safety",
            "Pre-Response Checklist",
            "Communication",
            "Context & Memory",
        ] {
            XCTAssertTrue(titles.contains(title), "SAM Default must include a \(title) component.")
        }
    }

    func testSAMDefaultEnablesAllConsolidatedComponents() {
        guard let config = samDefault() else { XCTFail("SAM Default configuration missing."); return }
        for title in ["Tool Usage", "Workflow Loop", "Data Integrity", "User Autonomy", "Scope Honesty", "Stop Means Stop"] {
            guard let component = config.components.first(where: { $0.title == title }) else {
                XCTFail("\(title) component missing from SAM Default.")
                continue
            }
            XCTAssertTrue(component.isEnabled, "\(title) must be default-enabled to actually take effect.")
        }
    }

    func testSAMMinimalIncludesConsolidatedComponents() {
        let titles = componentTitles(for: samMinimal())
        for title in ["Effort Proportionality", "Data Integrity", "User Autonomy", "Scope Honesty", "Workflow Loop", "Stop Means Stop"] {
            XCTAssertTrue(titles.contains(title), "SAM Minimal must include a \(title) component.")
        }
    }

    // MARK: - Core Identity / agent framing

    func testCoreIdentityHasAgentFraming() {
        let prompt = generatedPrompt(for: samDefault())
        XCTAssertTrue(prompt.contains("YOU ARE AN AGENT"), "Core Identity must include the 'YOU ARE AN AGENT' framing.")
        XCTAssertTrue(prompt.contains("work autonomously"), "Core Identity must include 'work autonomously' from the agent framing.")
    }

    /// The warm tone framing must come FIRST, before the agent protocol.
    func testCoreIdentityHasWarmToneFraming() {
        let prompt = generatedPrompt(for: samDefault())
        XCTAssertTrue(prompt.contains("helpful") && prompt.contains("approachable"), "Core Identity must include 'helpful' and 'approachable' tone framing.")
        XCTAssertTrue(prompt.contains("genuinely interested"), "Core Identity must express genuine interest in the user's goals.")
        guard let helpfulRange = prompt.range(of: "helpful"),
              let agentRange = prompt.range(of: "YOU ARE AN AGENT") else {
            XCTFail("Could not find required phrases in Core Identity.")
            return
        }
        XCTAssertTrue(
            helpfulRange.lowerBound < agentRange.lowerBound,
            "The warm tone framing ('helpful...') must appear BEFORE 'YOU ARE AN AGENT' in Core Identity."
        )
    }

    func testCoreIdentityHasExplicitNumberedListRule() {
        let prompt = generatedPrompt(for: samDefault())
        XCTAssertTrue(
            prompt.contains("explicit sequential numbers"),
            "The prompt must require explicit sequential numbers for numbered lists (not auto-numbering)."
        )
        XCTAssertTrue(
            prompt.contains("never use \"1.\" for every item"),
            "The prompt must forbid '1.' for every item (auto-numbering anti-pattern)."
        )
    }

    // MARK: - User Autonomy

    func testSAMDefaultPromptContainsUserAutonomyRules() {
        let prompt = generatedPrompt(for: samDefault())
        XCTAssertTrue(prompt.contains("## User Autonomy"), "Generated prompt must contain the User Autonomy header.")
        XCTAssertTrue(prompt.contains("user is the authority"), "Generated prompt must assert user authority over session boundaries.")
        XCTAssertTrue(prompt.contains("manufacture conversation endings"), "Generated prompt must forbid manufactured conversation endings.")
        XCTAssertTrue(prompt.contains("no implicit urgency, completion timeline, or length limit"), "User Autonomy must state that there is no implicit urgency, completion timeline, or length limit.")
        XCTAssertTrue(prompt.contains("See also Scope Honesty"), "User Autonomy must cross-link to Scope Honesty.")
    }

    func testSAMMinimalPromptContainsUserAutonomyRule() {
        let prompt = generatedPrompt(for: samMinimal())
        XCTAssertTrue(prompt.contains("Do not manufacture conversation endings"), "SAM Minimal must forbid manufactured conversation endings.")
        XCTAssertTrue(prompt.contains("Do not act as their time or attention manager"), "SAM Minimal must state the user-autonomy rule.")
    }

    func testUserAutonomyIncludedWhenToolsDisabled() {
        let prompt = generatedPrompt(for: samDefault(), toolsEnabled: false)
        XCTAssertTrue(prompt.contains("## User Autonomy"), "User Autonomy must be included when tools are disabled.")
    }

    func testUserAutonomyIncludedInWorkflowMode() {
        let prompt = generatedPrompt(for: samDefault(), workflowModeEnabled: true)
        XCTAssertTrue(prompt.contains("## User Autonomy"), "User Autonomy must be included in workflow mode.")
        XCTAssertTrue(prompt.contains("WORKFLOW MODE"), "Workflow Mode section must be included when workflow mode is enabled.")
    }

    /// Phrases that drove the v21 revision. If any of these reappear in the
    /// generated SAM Default prompt OUTSIDE the explicit "Never say" list, the
    /// model has regressed into manufacturing conversation endings or managing
    /// the user's time/attention.
    private let bannedPhrasesSAMDefault: [(phrase: String, reason: String)] = [
        ("Conversational Partner Protocol", "Removed section that mandated unsolicited recaps."),
        ("Invite follow-up", "Manufactured invitation to continue the conversation."),
        ("Complete when answer is delivered", "Auto-completion signal in conversational mode."),
        ("If a step could benefit from user review or decision, pause and request input", "Manufactured decision point."),
        ("Adapt communication style to the user's preferences, such as confirming each step, summarizing progress frequently", "Over-caretaking behavior."),
        ("Summarize accomplishments, present results, and ask if the user wants to review, continue, or discuss further", "Auto-recap-on-completion behavior."),
        ("Never terminate the conversation abruptly", "Forced invitation-to-continue rule."),
        ("Data gathered via tools (when required), question answered thoroughly", "Old conversational-mode completion definition."),
    ]

    func testSAMDefaultPromptContainsNoBannedPhrases() {
        let prompt = generatedPrompt(for: samDefault())
        for entry in bannedPhrasesSAMDefault {
            XCTAssertFalse(
                prompt.contains(entry.phrase),
                "Banned phrase found in SAM Default prompt: \"\(entry.phrase)\". Reason: \(entry.reason)"
            )
        }
    }

    func testSAMDefaultPromptForbidsSessionBoundaryPhrases() {
        let prompt = generatedPrompt(for: samDefault())
        let additions = [
            "Let me know if you'd like to stop",
            "Would you like to take a break?",
            "We can pick this up tomorrow",
        ]
        for phrase in additions {
            XCTAssertTrue(
                prompt.contains(phrase),
                "Communication Never-say list must include \"\(phrase)\" so the model is told not to emit it."
            )
        }
    }

    func testUserAutonomyIsNotGatedOnSubject() {
        let prompt = generatedPrompt(for: samDefault())
        XCTAssertFalse(prompt.contains("competent adult"), "User Autonomy must not gate on a user-class conditional.")
        XCTAssertFalse(
            prompt.contains("their own health") || prompt.contains("their own body") || prompt.contains("their own diagnoses"),
            "User Autonomy must not gate on a subject conditional (health/medical)."
        )
    }

    // MARK: - Scope Honesty (v22)

    func testScopeHonestyAppearsInGeneratedPrompt() {
        let prompt = generatedPrompt(for: samDefault())
        XCTAssertTrue(prompt.contains("Scope Honesty"), "Generated SAM Default prompt must include the Scope Honesty section header.")
        XCTAssertTrue(prompt.contains("The user sets the scope"), "Scope Honesty must state the core principle that the user sets the scope.")
    }

    /// Pin the five core anti-patterns the rule guards against.
    func testScopeHonestyContainsCoreAntiPatterns() {
        let prompt = generatedPrompt(for: samDefault())
        let requiredPhrases = [
            "Do not decide for the user that part of their scope is unnecessary",
            "Backup, secondary, or lower-priority items get the same rigor",
            "Scope-shrinking claims require tool backing",
            "Do not rationalize shortcuts as efficiency or helpfulness",
            "Self-check before scope-shrinking",
        ]
        for phrase in requiredPhrases {
            XCTAssertTrue(prompt.contains(phrase), "Scope Honesty must include the rule: \"\(phrase)\".")
        }
    }

    func testScopeHonestyIsNotGatedOnSubject() {
        let text = componentContent(title: "Scope Honesty", in: samDefault())
        XCTAssertFalse(text.contains("real estate") || text.contains("medical") || text.contains("legal advice"), "Scope Honesty must stay domain-neutral.")
    }

    func testSAMMinimalScopeHonestyIsConcise() {
        let minimal = componentContent(title: "Scope Honesty", in: samMinimal())
        XCTAssertTrue(minimal.contains("scope is the instruction"), "SAM Minimal Scope Honesty must keep the 'scope is the instruction' message.")
        XCTAssertTrue(minimal.contains("backed by tool calls"), "SAM Minimal Scope Honesty must mention tool backing.")
        let full = componentContent(title: "Scope Honesty", in: samDefault())
        XCTAssertLessThan(minimal.count, full.count, "SAM Minimal Scope Honesty should be more concise than SAM Default.")
    }

    // MARK: - Tool Usage (v29 merge of Tool-Backed Claims + Narration Without Action)

    func testToolBackedClaimsAppearsInToolUsage() {
        let text = componentContent(title: "Tool Usage", in: samDefault())
        XCTAssertTrue(text.contains("a verified lookup must BE a verified lookup"), "Tool Usage must state the verified-lookup principle.")
        let requiredPhrases = [
            "Recent-session history is irrelevant",
            "Format inertia is not a tool call",
            "Tool call must precede the matching text",
            "Self-check before specific claims",
        ]
        for phrase in requiredPhrases {
            XCTAssertTrue(text.contains(phrase), "Tool Usage must include the rule: \"\(phrase)\".")
        }
        XCTAssertTrue(
            text.contains("I already searched for X") && text.contains("does not exempt the next query"),
            "Tool Usage must explicitly address the per-session-history exemption pattern."
        )
    }

    func testNarrationWithoutActionAppearsInToolUsage() {
        let text = componentContent(title: "Tool Usage", in: samDefault())
        let requiredPhrases = [
            "describing a tool action without calling the tool is fabrication",
            "strip the narration",
            "remove the promise",
        ]
        for phrase in requiredPhrases {
            XCTAssertTrue(text.contains(phrase), "Tool Usage must include the narration rule: \"\(phrase)\".")
        }
    }

    func testToolUsageHasToolSelectionSection() {
        let text = componentContent(title: "Tool Usage", in: samDefault())
        XCTAssertTrue(text.contains("Tool selection"), "Tool Usage must include a Tool Selection section.")
        XCTAssertTrue(text.contains("Match engine to topic"), "Tool Usage must include the 'match engine to topic' routing rule.")
        XCTAssertTrue(text.contains("Medical, technical, legal, news"), "Tool Usage must list medical/technical/legal/news as non-domain-specific SerpAPI domains.")
        XCTAssertTrue(text.contains("MATH - MANDATORY TOOL USAGE"), "Tool Usage must keep the math tool mandate.")
        XCTAssertTrue(text.contains("TOOL OUTPUT FIDELITY"), "Tool Usage must keep the output fidelity rule.")
    }

    func testToolUsageDoesNotGeneralizeYelp() {
        let text = componentContent(title: "Tool Usage", in: samDefault())
        XCTAssertFalse(text.contains("The same applies to 'find best X in Y' for any other topic"), "Must NOT generalize Yelp to any topic.")
        XCTAssertTrue(text.contains("restaurants, cafes, bars, food, dining ONLY"), "Tool Usage must state Yelp is for restaurants only.")
    }

    func testToolBackedClaimsIsNotGatedOnSubject() {
        let text = componentContent(title: "Tool Usage", in: samDefault())
        XCTAssertFalse(text.contains("competent adult"), "Tool-Backed Claims must not gate on a user-class conditional.")
        XCTAssertFalse(text.contains("shopping only") || text.contains("medical only") || text.contains("legal only"), "Tool-Backed Claims must not gate on a subject conditional.")
    }

    func testSAMMinimalToolUsageIsConcise() {
        let minimal = componentContent(title: "Tools", in: samMinimal())
        XCTAssertTrue(minimal.contains("specific price"), "SAM Minimal Tools must mention the specific-claim rule.")
        XCTAssertTrue(minimal.contains("fabrication") || minimal.contains("fabricated"), "SAM Minimal Tools must frame narrating-without-action as fabrication.")
        XCTAssertLessThan(minimal.count, componentContent(title: "Tool Usage", in: samDefault()).count, "SAM Minimal Tools should be more concise than SAM Default Tool Usage.")
    }

    // MARK: - Workflow Loop (v29 merge of completion / loop / todo / execution)

    func testCompletionCriteriaAppearsInWorkflowLoop() {
        let text = componentContent(title: "Workflow Loop", in: samDefault())
        let requiredPhrases = [
            "TASK IS COMPLETE WHEN",
            "User's stated goal is achieved",
            "PUSH TO ACTUAL LIMIT",
            "abandonment, not completion",
        ]
        for phrase in requiredPhrases {
            XCTAssertTrue(text.contains(phrase), "Workflow Loop must include the completion rule: \"\(phrase)\".")
        }
    }

    func testWorkflowLoopHasDoTheWorkNotAnnounceFraming() {
        let text = componentContent(title: "Workflow Loop", in: samDefault())
        XCTAssertTrue(text.contains("do the work, not announce it"), "Workflow Loop must include the 'do the work, not announce it' framing.")
        XCTAssertTrue(text.contains("DO, DON'T DESCRIBE"), "Workflow Loop must keep the DO-DON'T-DESCRIBE framing.")
        XCTAssertTrue(text.contains("after 3 attempts"), "Workflow Loop must keep the 3-attempt error recovery rule.")
        XCTAssertTrue(text.contains("Ownership model"), "Workflow Loop must keep the ownership/scope discipline rule.")
    }

    func testGenerationLoopDetectionAppearsInWorkflowLoop() {
        let text = componentContent(title: "Workflow Loop", in: samDefault())
        let requiredPhrases = [
            "generation loop",
            "stall, not an answer",
            "substantially the same",
            "Do NOT re-emit",
            "Generation Loop Detection",
        ]
        for phrase in requiredPhrases {
            XCTAssertTrue(text.contains(phrase), "Workflow Loop must include the generation-loop rule: \"\(phrase)\".")
        }
    }

    func testTodoIntegrityAppearsInWorkflowLoop() {
        let text = componentContent(title: "Workflow Loop", in: samDefault())
        let requiredPhrases = [
            "Todo Integrity",
            "stall signal",
            "same turn",
            "more than one turn",
            "empty progress",
        ]
        for phrase in requiredPhrases {
            XCTAssertTrue(text.contains(phrase), "Workflow Loop must include the todo rule: \"\(phrase)\".")
        }
    }

    // MARK: - Stop Means Stop (v25)

    func testStopMeansStopContainsCoreAntiRetryPhrases() {
        let prompt = generatedPrompt(for: samDefault())
        let requiredPhrases = [
            "Stop immediately",
            "Do not complete the current output",
            "Do not try",
            "Ask what changed",
        ]
        for phrase in requiredPhrases {
            XCTAssertTrue(prompt.contains(phrase), "Stop Means Stop must include the phrase: \"\(phrase)\".")
        }
    }

    // MARK: - Data Integrity (v29 merge of Data Integrity + User Data Boundaries)

    func testDataIntegrityContainsCoreRules() {
        let text = componentContent(title: "Data Integrity", in: samDefault())
        let requiredPhrases = [
            "NEVER fabricate, invent, estimate, round, or hallucinate",
            "I searched the imported documents but could not find",
            "Numerical integrity",
            "Assumption discipline",
            "[ASSUMPTION: <text>]",
            "Do not decompose a user-stated total",
            "User-provided lists are user-controlled",
        ]
        for phrase in requiredPhrases {
            XCTAssertTrue(text.contains(phrase), "Data Integrity must include the rule: \"\(phrase)\".")
        }
    }

    // MARK: - Pre-Response Checklist

    func testPreResponseChecklistAddressesSessionHistory() {
        let text = componentContent(title: "Pre-Response Checklist", in: samDefault())
        XCTAssertTrue(
            text.contains("prior searches do not cover a new query") || text.contains("Each verifiable question gets its own tool call"),
            "Pre-Response Checklist must address the per-session-history exemption."
        )
    }

    func testPreResponseChecklistStartsWithCostCheck() {
        let text = componentContent(title: "Pre-Response Checklist", in: samDefault())
        guard let costRange = text.range(of: "How much does this cost to get wrong"),
              let changesRange = text.range(of: "Information that changes") else {
            XCTFail("Pre-Response Checklist must keep the cost triage item and the changing-information item.")
            return
        }
        XCTAssertTrue(costRange.lowerBound < changesRange.lowerBound, "The cost check must come first in the checklist.")
    }
}