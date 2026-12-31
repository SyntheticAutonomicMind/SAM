// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import APIFramework
@testable import ConversationEngine
@testable import ConfigurationSystem

/// Prompt-prefix stability across tool-loop iterations.
///
/// The dynamic context must sit on the user's own message, not on the
/// ephemeral `<system-reminder>` continuation nudge that is appended at the
/// tail from iteration 2 on. When it moved there, the user message that was
/// sent in iteration 1 changed shape in iteration 2 and the provider's cached
/// prompt prefix was invalidated - every iteration re-prefilled the request.
@MainActor
final class PromptPrefixStabilityTests: XCTestCase {

    private var conversationManager: ConversationManager!
    private var orchestrator: AgentOrchestrator!

    override func setUp() async throws {
        conversationManager = ConversationManager()
        let endpointManager = EndpointManager(conversationManager: conversationManager)
        let sharedService = SharedConversationService(conversationManager: conversationManager)
        orchestrator = AgentOrchestrator(
            endpointManager: endpointManager,
            conversationService: sharedService,
            conversationManager: conversationManager
        )
    }

    override func tearDown() async throws {
        orchestrator = nil
        conversationManager = nil
    }

    private func reminder(_ text: String) -> OpenAIChatMessage {
        OpenAIChatMessage(role: "user", content: "<system-reminder>\n\(text)\n</system-reminder>")
    }

    func testDynamicContextTargetsUserMessageNotTailReminder() {
        var messages: [OpenAIChatMessage] = [
            OpenAIChatMessage(role: "system", content: "sys"),
            OpenAIChatMessage(role: "user", content: "what is the weather?"),
            OpenAIChatMessage(role: "assistant", content: nil as String?, toolCalls: nil),
            OpenAIChatMessage(role: "tool", content: "sunny", toolCallId: "tc1"),
            reminder("Continue working on the task.")
        ]

        orchestrator.injectDynamicContextIntoLastUserMessage(
            into: &messages,
            dynamicContext: "CONVERSATION_ID: abc",
            loggerPrefix: "test"
        )

        XCTAssertTrue(messages[1].content?.contains("CONVERSATION_ID: abc") ?? false,
                      "dynamic context must land on the user's own message")
        XCTAssertEqual(messages[4].content, "<system-reminder>\nContinue working on the task.\n</system-reminder>",
                       "the ephemeral tail reminder must not receive the dynamic context")
    }

    func testLastUserContentIndexSkipsReminders() {
        let messages: [OpenAIChatMessage] = [
            OpenAIChatMessage(role: "system", content: "sys"),
            OpenAIChatMessage(role: "user", content: "hello"),
            OpenAIChatMessage(role: "user", content: "<system-reminder>\nnudge\n</system-reminder>")
        ]
        XCTAssertEqual(orchestrator.lastUserContentIndex(in: messages), 1)
    }

    /// Degenerate case: only reminders present - fall back to the last user message.
    func testLastUserContentIndexFallsBackToReminder() {
        let messages: [OpenAIChatMessage] = [
            OpenAIChatMessage(role: "system", content: "sys"),
            OpenAIChatMessage(role: "user", content: "<system-reminder>\nnudge\n</system-reminder>")
        ]
        XCTAssertEqual(orchestrator.lastUserContentIndex(in: messages), 1)
    }

    /// A second iteration's rebuilt array must put the dynamic context on the
    /// same message content as the first iteration did.
    func testDynamicContextIsStableAcrossIterations() {
        let dynamic = "CONVERSATION_ID: abc"

        var iteration1: [OpenAIChatMessage] = [
            OpenAIChatMessage(role: "system", content: "sys"),
            OpenAIChatMessage(role: "user", content: "what is the weather?")
        ]
        orchestrator.injectDynamicContextIntoLastUserMessage(into: &iteration1, dynamicContext: dynamic, loggerPrefix: "test")

        var iteration2: [OpenAIChatMessage] = [
            OpenAIChatMessage(role: "system", content: "sys"),
            OpenAIChatMessage(role: "user", content: "what is the weather?"),
            OpenAIChatMessage(role: "assistant", content: nil as String?, toolCalls: nil),
            OpenAIChatMessage(role: "tool", content: "sunny", toolCallId: "tc1"),
            reminder("Continue working on the task.")
        ]
        orchestrator.injectDynamicContextIntoLastUserMessage(into: &iteration2, dynamicContext: dynamic, loggerPrefix: "test")

        XCTAssertEqual(iteration1[1].content, iteration2[1].content,
                       "the user message must be byte-identical across iterations")
    }
}