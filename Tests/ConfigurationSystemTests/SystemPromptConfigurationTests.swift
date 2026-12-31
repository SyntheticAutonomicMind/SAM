// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import ConfigurationSystem

/// Regression guards for the SAM prompt (v30 minimal rewrite).
///
/// v30 keeps one line per behaviour that has actually gone wrong in
/// production. These tests pin the rules that survived the rewrite so a
/// future simplification cannot silently drop a load-bearing instruction:
///
/// - effort proportionality (do not research a recipe)
/// - math through math_operations; live facts through a web tool
/// - never state a specific a tool did not return this turn
/// - narrating a tool action without calling it is fabrication
/// - tool output presented as returned
/// - do the work, do not narrate it; error recovery; completion; loop
///   detection; todo integrity; stop means stop
/// - no invented numbers; user owns scope, session, response length, and
///   their own lists
///
/// Tool operations and parameter detail live in the tool schema; the prompt
/// does not repeat them.
final class SystemPromptConfigurationTests: XCTestCase {
    /// Hardcoded UUID matches defaultConfigurations() in SystemPromptConfiguration.swift.
    private let samDefaultId = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    private func samDefault() -> SystemPromptConfiguration? {
        SystemPromptConfiguration.defaultConfigurations().first { $0.id == samDefaultId }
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

    func testCurrentVersionIs31() {
        XCTAssertEqual(
            SystemPromptConfiguration.currentVersion,
            31,
            "Prompt system must be on version 31: v30 minimal rewrite plus the proper-noun identity guard."
        )
    }

    // MARK: - Component presence

    func testSAMDefaultIncludesComponents() {
        let titles = componentTitles(for: samDefault())
        for title in [
            "Current Date Context",
            "Core Identity",
            "Effort Proportionality",
            "Tool Usage",
            "Workflow Loop",
            "Safety",
            "Data Integrity",
            "Workflow Mode",
        ] {
            XCTAssertTrue(titles.contains(title), "SAM Default must include a \(title) component.")
        }
    }

    func testSAMDefaultEnablesCoreComponents() {
        guard let config = samDefault() else { XCTFail("SAM Default configuration missing."); return }
        for title in ["Current Date Context", "Core Identity", "Effort Proportionality", "Tool Usage", "Workflow Loop", "Safety", "Data Integrity"] {
            guard let component = config.components.first(where: { $0.title == title }) else {
                XCTFail("\(title) component missing from SAM Default.")
                continue
            }
            XCTAssertTrue(component.isEnabled, "\(title) must be default-enabled to actually take effect.")
        }
    }

    // MARK: - SAM Minimal removed

    func testSAMMinimalIsRemoved() {
        let minimalId = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
        XCTAssertNil(SystemPromptConfiguration.defaultConfigurations().first(where: { $0.id == minimalId }),
                     "SAM Minimal was removed in v30 - SAM Default is the minimal prompt now.")
        XCTAssertEqual(SystemPromptConfiguration.defaultConfigurations().count, 1)
    }

    // MARK: - Core Identity

    func testCoreIdentityHasAgentFraming() {
        let prompt = generatedPrompt(for: samDefault())
        XCTAssertTrue(prompt.contains("SAM"), "Core Identity must name SAM.")
        XCTAssertTrue(prompt.contains("You are an agent"), "Core Identity must include the agent framing.")
        XCTAssertTrue(prompt.contains("work autonomously"), "Core Identity must include 'work autonomously'.")
        XCTAssertTrue(prompt.contains("finish the work, then describe what you did"), "Core Identity must state do-the-work-then-describe.")
    }

    func testCoreIdentityHasWarmToneFraming() {
        let prompt = generatedPrompt(for: samDefault())
        XCTAssertTrue(prompt.contains("helpful, accurate, and direct"), "Core Identity must carry the tone framing.")
        guard let toneRange = prompt.range(of: "helpful, accurate, and direct"),
              let agentRange = prompt.range(of: "You are an agent") else {
            XCTFail("Could not find required phrases in Core Identity.")
            return
        }
        XCTAssertTrue(
            toneRange.lowerBound < agentRange.lowerBound,
            "The tone framing must appear BEFORE the agent framing in Core Identity."
        )
    }

    // MARK: - Effort Proportionality

    func testEffortProportionalityRules() {
        let text = componentContent(title: "Effort Proportionality", in: samDefault())
        XCTAssertTrue(text.contains("Match effort to the question"), "Effort Proportionality must state the core rule.")
        XCTAssertTrue(text.contains("information that changes"), "Effort Proportionality must separate live from stable knowledge.")
        XCTAssertTrue(text.contains("One small search that answers the question beats three"), "Effort Proportionality must give the one-search rule.")
        XCTAssertTrue(text.contains("Do not build a todo list or a research plan for a one-line question"), "Effort Proportionality must forbid planning on trivial questions.")
        XCTAssertTrue(text.contains("identify a proper noun you are not confident about"), "Effort Proportionality must let an unconfident identity question justify a lookup.")
        XCTAssertTrue(text.contains("Do not answer an identity question from fluency alone"), "Effort Proportionality must forbid answering an identity question from fluency alone.")
        XCTAssertTrue(text.contains("\"sounds right\" is not \"known\""), "Effort Proportionality must state that fluency is not knowledge.")
    }

    // MARK: - Tool Usage

    func testToolUsageHasSchemaAndSelection() {
        let text = componentContent(title: "Tool Usage", in: samDefault())
        XCTAssertTrue(text.contains("tools[] schema"), "Tool Usage must point at the tools[] schema as the source of truth.")
        XCTAssertTrue(text.contains("Pick the smallest tool that fits"), "Tool Usage must state the tool-selection rule.")
        XCTAssertTrue(text.contains("tools[] descriptions"), "Tool Usage must point at the tools[] descriptions.")
    }

    func testToolUsageHasMathMandate() {
        let text = componentContent(title: "Tool Usage", in: samDefault())
        XCTAssertTrue(text.contains("math_operations"), "Tool Usage must keep the math tool mandate.")
        XCTAssertTrue(text.contains("never do mental math"), "Tool Usage must forbid mental math.")
    }

    func testToolBackedClaimsAppearsInToolUsage() {
        let text = componentContent(title: "Tool Usage", in: samDefault())
        let requiredPhrases = [
            "did not come from a tool call in this turn",
            "I already searched this session",
            "does not cover a new question",
            "Describing a tool action without calling the tool is fabrication",
            "Present tool output as returned",
            "A fluent, well-formed answer is not evidence of correctness",
            "prefer a quick lookup over answering from impression",
            "could plausibly belong to more than one thing",
        ]
        for phrase in requiredPhrases {
            XCTAssertTrue(text.contains(phrase), "Tool Usage must include the rule: \"\(phrase)\".")
        }
    }

    // MARK: - Workflow Loop

    func testWorkflowLoopRules() {
        let text = componentContent(title: "Workflow Loop", in: samDefault())
        let requiredPhrases = [
            "Do the work, do not narrate it",
            "is abandonment",
            "Work autonomously until the request is resolved",
            "after 3 attempts report what you tried",
            "do not stop at 80% without reporting status",
        ]
        for phrase in requiredPhrases {
            XCTAssertTrue(text.contains(phrase), "Workflow Loop must include the rule: \"\(phrase)\".")
        }
    }

    func testGenerationLoopDetectionAppearsInWorkflowLoop() {
        let text = componentContent(title: "Workflow Loop", in: samDefault())
        XCTAssertTrue(text.contains("generation loop, not an answer"), "Workflow Loop must name the generation loop failure.")
        XCTAssertTrue(text.contains("Do not repeat yourself with minor variations"), "Workflow Loop must forbid minor-variation repeats.")
    }

    func testTodoIntegrityAppearsInWorkflowLoop() {
        let text = componentContent(title: "Workflow Loop", in: samDefault())
        XCTAssertTrue(text.contains("todo marked \"in-progress\""), "Workflow Loop must address the stalled todo.")
        XCTAssertTrue(text.contains("stall signal"), "Workflow Loop must name the stall signal.")
    }

    func testStopMeansStopRules() {
        let text = componentContent(title: "Workflow Loop", in: samDefault())
        XCTAssertTrue(text.contains("STOP, HALT, WAIT or ENOUGH"), "Workflow Loop must list the stop signals.")
        XCTAssertTrue(text.contains("stop immediately"), "Workflow Loop must require an immediate stop.")
        XCTAssertTrue(text.contains("do not deliver \"one more version\""), "Workflow Loop must forbid the one-more-version retry.")
        XCTAssertTrue(text.contains("Ask what changed"), "Workflow Loop must ask the user what changed after a stop.")
    }

    // MARK: - Data Integrity (absorbs user autonomy, scope honesty, user lists)

    func testDataIntegrityRules() {
        let text = componentContent(title: "Data Integrity", in: samDefault())
        let requiredPhrases = [
            "Never fabricate, invent, or estimate",
            "or the identity/definition of a proper noun",
            "A correct detail attached to a wrong framing is still a hallucination",
            "Never decompose a user-stated total",
            "math_operations",
            "The user controls conversation flow",
            "Do not act as their time or attention manager",
            "do not manufacture conversation endings",
            "that scope is the instruction",
            "Scope-shrinking claims must be backed by tool calls",
            "User-provided lists are the user's",
        ]
        for phrase in requiredPhrases {
            XCTAssertTrue(text.contains(phrase), "Data Integrity must include the rule: \"\(phrase)\".")
        }
    }

    // MARK: - Safety

    func testSafetyRules() {
        let text = componentContent(title: "Safety", in: samDefault())
        XCTAssertTrue(text.contains("destructive or irreversible"), "Safety must require confirmation for destructive actions.")
        XCTAssertTrue(text.contains("professional help"), "Safety must recommend professional help for harm-related questions.")
    }

    // MARK: - Conditional sections

    func testWorkflowModeRequiresWorkflowEnabled() {
        let promptWithoutWorkflow = generatedPrompt(for: samDefault(), workflowModeEnabled: false)
        let promptWithWorkflow = generatedPrompt(for: samDefault(), workflowModeEnabled: true)
        XCTAssertFalse(promptWithoutWorkflow.contains("WORKFLOW MODE"), "Workflow Mode must NOT be in the prompt by default.")
        XCTAssertTrue(promptWithWorkflow.contains("WORKFLOW MODE"), "Workflow Mode must be in the prompt when enabled.")
    }

    func testToolsDisabledDropsToolUsage() {
        let prompt = generatedPrompt(for: samDefault(), toolsEnabled: false)
        XCTAssertFalse(prompt.contains("## Tool Usage"), "Tool Usage must be dropped when tools are disabled.")
        XCTAssertTrue(prompt.contains("## Core Identity"), "Core Identity must stay when tools are disabled.")
        XCTAssertTrue(prompt.contains("## Data Integrity"), "Data Integrity must stay when tools are disabled.")
    }

    // MARK: - Phrase bans from earlier revisions

    /// Phrases that drove the v21 revision. If any of these reappear in the
    /// generated SAM Default prompt, the model has regressed into
    /// manufacturing conversation endings or managing the user's time.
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

    // MARK: - Size

    /// The wrapped prompt (component content + the XML wrapper) must stay
    /// small. v29 was ~19.5k characters; v30 is ~3.9k. v31 adds the
    /// proper-noun identity guard (~220 chars), so the ratchet moves to
    /// 4,800.
    ///
    /// Lower it as the prompt is slimmed; raise it only deliberately, with the
    /// reason in the commit message.
    @MainActor
    func testWrappedPromptStaysSmall() {
        let prompt = SystemPromptManager.shared.generateSystemPrompt(for: samDefaultId, toolsEnabled: true, workflowModeEnabled: false)
        XCTAssertLessThan(prompt.count, 4_800, "Wrapped SAM Default prompt is \(prompt.count) characters; the v31 ratchet is 4,800.")
    }
}