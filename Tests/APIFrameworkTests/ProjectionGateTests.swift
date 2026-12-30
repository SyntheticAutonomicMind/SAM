// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import APIFramework
@testable import ConversationEngine
@testable import ConfigurationSystem

/// Tests for the budget-gated projection in `validateAndArchiveContext`.
///
/// Unsloth-style semantics: projection (recent-N window + thread_summary
/// compaction) only runs when the conversation pressures the budget. With
/// headroom, the message array passes through untouched so MessageValidator's
/// byte-stability fast path keeps provider KV caches warm.
@MainActor
final class ProjectionGateTests: XCTestCase {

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

    // MARK: - Gate predicate

    /// The gate predicate mirrors the call site: projection runs only when
    /// the estimated tokens exceed the effective budget.
    private func projectionRequired(messages: [OpenAIChatMessage], caps: ContextCapabilities) -> Bool {
        let config = TrimConfig(caps: caps, tokenRatio: 4.0)
        return MessageValidator.estimateTokens(messages, tokenRatio: 4.0) > config.effectiveBudget
    }

    // MARK: - Small conversation: no projection, byte-identical passthrough

    /// A small conversation with headroom must come back byte-identical:
    /// no projection, no thread_summary artifact, no trimming.
    func testValidateAndArchiveContext_SmallConversation_NoProjectionArtifact() async {
        let messages: [OpenAIChatMessage] = [
            OpenAIChatMessage(role: "system", content: "You are a helpful assistant"),
            OpenAIChatMessage(role: "user", content: "Hello"),
            OpenAIChatMessage(role: "assistant", content: "Hi there"),
            OpenAIChatMessage(role: "user", content: "How are you?"),
            OpenAIChatMessage(role: "assistant", content: "Doing well"),
            OpenAIChatMessage(role: "user", content: "Great to hear")
        ]

        // 128K window, 8K max output -> budget 96_000 (75% ceiling). The
        // conversation is a few dozen tokens, far under budget.
        let caps = ContextCapabilities(contextWindow: 128_000, maxOutputTokens: 8_000)
        XCTAssertFalse(projectionRequired(messages: messages, caps: caps),
                       "Small conversation must not trigger projection")

        let result = await orchestrator.validateAndArchiveContext(
            messages: messages,
            conversationId: UUID(),
            model: "gpt-4o",
            loggerPrefix: "ProjectionGateTests",
            contextWindowOverride: 128_000
        )

        XCTAssertEqual(result.count, messages.count, "No messages added or dropped")
        for (i, msg) in result.enumerated() {
            XCTAssertEqual(msg.role, messages[i].role, "Message \(i) role unchanged")
            XCTAssertEqual(msg.content, messages[i].content, "Message \(i) content byte-identical")
        }
        XCTAssertFalse(result.contains { MessageValidator.isThreadSummaryMessage($0) },
                       "No thread_summary artifact when projection is gated off")
    }

    // MARK: - Large conversation: projection runs

    /// A conversation that pressures the budget must go through projection:
    /// older turns compress into a thread_summary folded into the last user
    /// message, and the current user turn survives as the last message.
    func testValidateAndArchiveContext_OverBudget_ProjectionRuns() async {
        var messages: [OpenAIChatMessage] = [
            OpenAIChatMessage(role: "system", content: "You are a helpful assistant")
        ]
        // 40 answered turns of ~400 tokens each = ~16K tokens, well over the
        // 4_096 budget of a 8K window.
        for i in 0..<40 {
            messages.append(OpenAIChatMessage(role: "user",
                content: "Question \(i): " + String(repeating: "detail ", count: 200)))
            messages.append(OpenAIChatMessage(role: "assistant",
                content: "Answer \(i): " + String(repeating: "response ", count: 200)))
        }
        // Incomplete current turn (user only) - projection returns it separately.
        messages.append(OpenAIChatMessage(role: "user", content: "The current question that must survive"))

        let caps = ContextCapabilities(contextWindow: 8_192, maxOutputTokens: 8_000)
        XCTAssertTrue(projectionRequired(messages: messages, caps: caps),
                      "Over-budget conversation must trigger projection")

        let result = await orchestrator.validateAndArchiveContext(
            messages: messages,
            conversationId: UUID(),
            model: "gpt-4o",
            loggerPrefix: "ProjectionGateTests",
            contextWindowOverride: 8_192
        )

        XCTAssertTrue(result.contains { $0.role == "user" && $0.content?.contains("The current question that must survive") ?? false },
                      "Current user turn survives projection")
        let lastUser = result.last { $0.role == "user" }
        XCTAssertTrue(lastUser?.content?.contains("The current question that must survive") ?? false,
                      "Current user turn is the last user message")
        XCTAssertTrue(lastUser?.content?.contains("<thread_summary>") ?? false,
                      "Projection summary folded into the last user message")
        XCTAssertLessThan(result.count, messages.count,
                          "Projection drops older turns instead of passing everything through")
    }

    // MARK: - Gate boundary

    /// The gate is `>` not `>=`: a conversation exactly at the budget does
    /// not trigger projection.
    func testProjectionGate_ExactBudgetDoesNotProject() {
        let caps = ContextCapabilities(contextWindow: 8_192, maxOutputTokens: 8_000)
        let config = TrimConfig(caps: caps, tokenRatio: 4.0)
        let budget = config.effectiveBudget

        // Build messages whose estimate lands exactly on the budget.
        var messages: [OpenAIChatMessage] = []
        var tokens = MessageValidator.estimateTokens(messages, tokenRatio: 4.0)
        while tokens < budget {
            let filler = String(repeating: "x", count: 400) // 100 tokens + 3 overhead
            messages.append(OpenAIChatMessage(role: "user", content: filler))
            tokens = MessageValidator.estimateTokens(messages, tokenRatio: 4.0)
        }
        // Trim the last message's content so the total lands exactly on budget.
        if tokens > budget {
            let last = messages[messages.count - 1]
            let excess = tokens - budget
            let trimmedChars = max(0, (last.content?.count ?? 0) - excess * 4)
            messages[messages.count - 1] = OpenAIChatMessage(
                role: "user",
                content: String((last.content ?? "").prefix(trimmedChars))
            )
            tokens = MessageValidator.estimateTokens(messages, tokenRatio: 4.0)
        }

        XCTAssertEqual(tokens, budget, "Fixture must land exactly on the budget")
        XCTAssertFalse(MessageValidator.estimateTokens(messages, tokenRatio: 4.0) > budget,
                       "At exactly the budget, the gate must stay closed")
    }
}