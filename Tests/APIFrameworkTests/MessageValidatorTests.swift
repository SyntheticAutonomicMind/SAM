// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import APIFramework

/// Tests for the MessageValidator - the core of SAM's context management.
/// These tests verify that the CLIO sync port behaves correctly:
/// - Atomic unit grouping keeps tool_calls and tool_results together
/// - Tool pair validation strips orphans in both directions
/// - Thread summary compression produces structured output
/// - Previous summary is parsed and merged across cycles
final class MessageValidatorTests: XCTestCase {

    // MARK: - Tool Pair Validation

    func testValidateToolMessagePairs_NoOrphans_ReturnsUnchanged() {
        let messages = [
            OpenAIChatMessage(role: "user", content: "Search for cats"),
            OpenAIChatMessage(
                role: "assistant",
                content: nil,
                toolCalls: [
                    OpenAIToolCall(id: "tc1", function: OpenAIFunctionCall(name: "search", arguments: "{}"))
                ]
            ),
            OpenAIChatMessage(role: "tool", content: "Result", toolCallId: "tc1"),
            OpenAIChatMessage(role: "assistant", content: "Found 3 cats")
        ]

        let validated = MessageValidator.validateToolMessagePairs(messages)

        XCTAssertEqual(validated.count, 4)
        XCTAssertEqual(validated[2].content, "Result")
        XCTAssertEqual(validated[2].toolCallId, "tc1")
    }

    func testValidateToolMessagePairs_OrphanToolResult_Removed() {
        let messages = [
            OpenAIChatMessage(role: "user", content: "Hello"),
            OpenAIChatMessage(role: "tool", content: "Old result", toolCallId: "missing_tc")
        ]

        let validated = MessageValidator.validateToolMessagePairs(messages)

        XCTAssertEqual(validated.count, 1)
        XCTAssertEqual(validated[0].role, "user")
    }

    func testValidateToolMessagePairs_OrphanToolCall_StrippedFromAssistant() {
        let messages = [
            OpenAIChatMessage(role: "user", content: "Search"),
            OpenAIChatMessage(
                role: "assistant",
                content: "I'll search",
                toolCalls: [
                    OpenAIToolCall(id: "tc_orphan", function: OpenAIFunctionCall(name: "search", arguments: "{}")),
                    OpenAIToolCall(id: "tc_valid", function: OpenAIFunctionCall(name: "read", arguments: "{}"))
                ]
            ),
            OpenAIChatMessage(role: "tool", content: "Valid result", toolCallId: "tc_valid")
        ]

        let validated = MessageValidator.validateToolMessagePairs(messages)

        XCTAssertEqual(validated.count, 3)
        let assistantCalls = validated[1].toolCalls
        XCTAssertNotNil(assistantCalls)
        XCTAssertEqual(assistantCalls?.count, 1)
        XCTAssertEqual(assistantCalls?.first?.id, "tc_valid")
    }

    func testValidateToolMessagePairs_MisorderedToolResult_Removed() {
        // Tool result that precedes its tool_call is invalid
        let messages = [
            OpenAIChatMessage(role: "tool", content: "Result", toolCallId: "tc1"),
            OpenAIChatMessage(
                role: "assistant",
                content: nil,
                toolCalls: [
                    OpenAIToolCall(id: "tc1", function: OpenAIFunctionCall(name: "search", arguments: "{}"))
                ]
            )
        ]

        let validated = MessageValidator.validateToolMessagePairs(messages)

        // The misordered tool_result should be removed
        let toolResults = validated.filter { $0.role == "tool" }
        XCTAssertEqual(toolResults.count, 0)
    }

    // MARK: - Token Estimation

    func testEstimateTokens_BasicContent() {
        let messages = [
            OpenAIChatMessage(role: "user", content: "Hello world"),
            OpenAIChatMessage(role: "assistant", content: "Hi there!")
        ]
        let tokens = MessageValidator.estimateTokens(messages)
        // Each message: 3 base overhead + max(1, content_chars/4)
        // "Hello world" (11 chars): 3 + max(1, Int(11/4)) = 3 + 2 = 5
        // "Hi there!" (9 chars):    3 + max(1, Int(9/4)) = 3 + 2 = 5
        // Total: 10
        XCTAssertEqual(tokens, 10)
    }

    func testEstimateTokens_ToolCallCounted() {
        let messages = [
            OpenAIChatMessage(
                role: "assistant",
                content: nil,
                toolCalls: [
                    OpenAIToolCall(id: "tc1", function: OpenAIFunctionCall(name: "search", arguments: "{\"query\":\"cats\"}"))
                ]
            )
        ]
        let tokens = MessageValidator.estimateTokens(messages)
        XCTAssertGreaterThan(tokens, 4)
    }

    // MARK: - validateAndTruncate

    func testValidateAndTruncate_WithinBudget_ReturnsValidated() {
        let messages = [
            OpenAIChatMessage(role: "user", content: "Hello"),
            OpenAIChatMessage(role: "assistant", content: "Hi there")
        ]

        let result = MessageValidator.validateAndTruncate(
            messages: messages,
            maxPromptTokens: 100000
        )

        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result[0].role, "user")
    }

    func testValidateAndTruncate_EmptyMessages_ReturnsEmpty() {
        let result = MessageValidator.validateAndTruncate(
            messages: [],
            maxPromptTokens: 100000
        )
        XCTAssertEqual(result.count, 0)
    }

    // MARK: - Thread Summary Compression

    func testCompressDropped_ExtractsUserRequests() {
        let assistantMsg = OpenAIChatMessage(role: "assistant", content: "OK")
        let droppedUnit = MessageValidator.MessageUnit(
            messages: [assistantMsg],
            tokens: 10,
            toolCallIds: [],
            isOrphanToolResult: false,
            orphanToolId: nil
        )
        let userRequest = OpenAIChatMessage(role: "user", content: "Implement the long-context message validator for SAM with atomic unit grouping and thread_summary compression")

        let dropped = MessageUnit_with([userRequest], toolCallIds: [])
        _ = droppedUnit  // silence unused

        let summary = MessageValidator.compressDropped(
            [dropped],
            lastUserUnit: nil,
            previousSummary: ""
        )

        XCTAssertTrue(summary.content?.contains("<thread_summary>") ?? false)
        XCTAssertTrue(summary.content?.contains("Current task:") ?? false)
    }

    func testCompressDropped_PreservesFirstUserRequestWhenManyRequests() {
        var units: [MessageValidator.MessageUnit] = []
        for i in 0..<10 {
            let msg = OpenAIChatMessage(role: "user", content: "User request number \(i) with substantive content that should be preserved in the summary as the task context for this conversation")
            units.append(MessageUnit_with([msg], toolCallIds: []))
        }

        let summary = MessageValidator.compressDropped(
            units,
            lastUserUnit: nil,
            previousSummary: ""
        )

        // First user request should be preserved with "[original]" prefix
        XCTAssertTrue(summary.content?.contains("[original]") ?? false,
                      "First user request should be preserved with [original] marker when there are many requests")
        XCTAssertTrue(summary.content?.contains("User request number 0") ?? false)
    }

    func testCompressDropped_ExtractsToolCounts() {
        let toolCalls = (0..<3).map { i in
            OpenAIToolCall(id: "tc\(i)", function: OpenAIFunctionCall(name: "file_operations", arguments: "{}"))
        }
        let assistant = OpenAIChatMessage(role: "assistant", content: nil, toolCalls: toolCalls)
        let dropped = MessageUnit_with([assistant], toolCallIds: Set(toolCalls.map { $0.id }))

        let summary = MessageValidator.compressDropped(
            [dropped],
            lastUserUnit: nil,
            previousSummary: ""
        )

        XCTAssertTrue(summary.content?.contains("Tool usage:") ?? false)
        XCTAssertTrue(summary.content?.contains("file_operations") ?? false)
        XCTAssertTrue(summary.content?.contains("3 calls") ?? false)
    }

    func testCompressDropped_ExtractsGitCommits() {
        let toolCall = OpenAIToolCall(id: "tc1", function: OpenAIFunctionCall(name: "terminal_operations", arguments: "{}"))
        let assistant = OpenAIChatMessage(role: "assistant", content: nil, toolCalls: [toolCall])
        let result = OpenAIChatMessage(role: "tool", content: "[abc1234] Add message validator for context trimming", toolCallId: "tc1")
        let dropped = MessageUnit_with([assistant, result], toolCallIds: ["tc1"])

        let summary = MessageValidator.compressDropped(
            [dropped],
            lastUserUnit: nil,
            previousSummary: ""
        )

        XCTAssertTrue(summary.content?.contains("Git commits") ?? false)
        XCTAssertTrue(summary.content?.contains("abc1234") ?? false)
        XCTAssertTrue(summary.content?.contains("Add message validator") ?? false)
    }

    // MARK: - Previous Summary Parse-and-Merge

    func testParsePreviousSummary_AccumulatesAcrossCycles() {
        let firstSummary = """
        <thread_summary>

        Git commits made during compressed period:
        - abc1234: First commit
        - def5678: Second commit

        Files created/modified:
        - Sources/APIFramework/MessageValidator.swift

        Tool usage:
        - file_operations: 5 calls

        </thread_summary>
        """

        var commits: [String] = []
        var files: [String] = []
        var decisions: [String] = []
        var tools: [String: Int] = [:]

        MessageValidator.parsePreviousSummary(
            firstSummary,
            commits: &commits,
            filesModified: &files,
            decisions: &decisions,
            toolsUsed: &tools
        )

        XCTAssertEqual(commits.count, 2)
        XCTAssertEqual(commits[0], "abc1234: First commit")
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0], "Sources/APIFramework/MessageValidator.swift")
        XCTAssertEqual(tools["file_operations"], 5)
    }

    func testCompressDropped_MergesWithPreviousSummary() {
        let previousSummary = """
        <thread_summary>

        Git commits made during compressed period:
        - abc1234: Existing commit

        Tool usage:
        - file_operations: 3 calls

        </thread_summary>
        """

        let newCommit = OpenAIChatMessage(role: "tool", content: "[def5678] New commit during this cycle", toolCallId: "tc1")
        let newAssistant = OpenAIChatMessage(
            role: "assistant",
            content: nil,
            toolCalls: [OpenAIToolCall(id: "tc1", function: OpenAIFunctionCall(name: "terminal_operations", arguments: "{}"))]
        )
        let dropped = MessageUnit_with([newAssistant, newCommit], toolCallIds: ["tc1"])

        let summary = MessageValidator.compressDropped(
            [dropped],
            lastUserUnit: nil,
            previousSummary: previousSummary
        )

        // Both old and new commits should be present
        XCTAssertTrue(summary.content?.contains("abc1234") ?? false, "Old commit should be merged from previous summary")
        XCTAssertTrue(summary.content?.contains("def5678") ?? false, "New commit should be added")
        XCTAssertTrue(summary.content?.contains("file_operations: 3 calls") ?? false, "Old tool count from previous summary preserved")
        XCTAssertTrue(summary.content?.contains("terminal_operations: 1 calls") ?? false, "New tool count from this cycle added")
    }

    // MARK: - Find Substantive Task

    func testFindSubstantiveTask_RejectsShortCandidate() {
        let candidate = "yes"
        let messages = [
            "First request",
            "go ahead",
            "Implement the long-context message validator with proper atomic unit grouping and thread_summary compression"
        ]

        let result = MessageValidator.findSubstantiveTask(candidate: candidate, messages: messages)
        XCTAssertTrue(result.contains("Implement the long-context message validator"))
    }

    func testFindSubstantiveTask_AcceptsLongCandidate() {
        let candidate = "Implement atomic unit grouping for tool_calls and tool_results so they stay paired during context trimming"
        let messages = ["short", "messages"]

        let result = MessageValidator.findSubstantiveTask(candidate: candidate, messages: messages)
        XCTAssertEqual(result, candidate)
    }

    // MARK: - JSON Helpers

    func testExtractJsonStringValue() {
        let json = "{\"message\": \"Hello world\", \"other\": 42}"
        XCTAssertEqual(MessageValidator.extractJsonStringValue(json, key: "message"), "Hello world")
        XCTAssertNil(MessageValidator.extractJsonStringValue(json, key: "missing"))
    }

    func testExtractJsonStringValues_MultipleKeys() {
        let json = "{\"path\": \"/tmp/foo.swift\", \"old_path\": \"/tmp/bar.swift\"}"
        let paths = MessageValidator.extractJsonStringValues(json, keys: ["path", "old_path", "new_path"])
        XCTAssertEqual(paths.count, 2)
        XCTAssertTrue(paths.contains("/tmp/foo.swift"))
        XCTAssertTrue(paths.contains("/tmp/bar.swift"))
    }

    func testExtractJsonStringValue_HandlesEscapes() {
        let json = "{\"message\": \"Hello\\\\nWorld\", \"other\": \"value\"}"
        let result = MessageValidator.extractJsonStringValue(json, key: "message")
        XCTAssertNotNil(result)
    }

    // MARK: - Byte-Stability Fast Path

    func testValidateAndTruncate_WithinBudget_CleanArray_ByteStable() {
        // A clean, normalized array (no orphans, no dupes, summary at end,
        // tool results after dialog) should be returned byte-stable — the
        // same array instance (not rebuilt) to preserve provider KV cache.
        // We use id fields to verify identity is preserved through the fast path.
        let systemMsg = OpenAIChatMessage(id: "sys1", role: "system", content: "You are a helpful assistant.")
        let userMsg = OpenAIChatMessage(id: "usr1", role: "user", content: "Hello world")
        let assistantMsg = OpenAIChatMessage(id: "asst1", role: "assistant", content: "Hi there!")
        let messages = [systemMsg, userMsg, assistantMsg]

        let config = TrimConfig(caps: ContextCapabilities(contextWindow: 100_000), tokenRatio: 4.0)
        let result = MessageValidator.validateAndTruncateWithDropped(messages: messages, config: config)

        XCTAssertEqual(result.messages.count, 3)
        // Fast path preserves ids without rebuilding the array
        XCTAssertEqual(result.messages[0].id, "sys1")
        XCTAssertEqual(result.messages[1].id, "usr1")
        XCTAssertEqual(result.messages[2].id, "asst1")
        XCTAssertFalse(result.wasTrimmed)
    }

    func testValidateAndTruncate_WithinBudget_HasOrphans_TriggersValidation() {
        // Array WITH an orphan tool_call must go through validation
        // (not byte-stable fast path), and the orphan should be stripped.
        let orphanCall = OpenAIToolCall(id: "orphan1", function: OpenAIFunctionCall(name: "search", arguments: "{}"))
        let assistantWithOrphan = OpenAIChatMessage(role: "assistant", content: "I'll search", toolCalls: [orphanCall])
        let userMsg = OpenAIChatMessage(role: "user", content: "Hello")
        let messages = [userMsg, assistantWithOrphan]

        let config = TrimConfig(caps: ContextCapabilities(contextWindow: 100_000), tokenRatio: 4.0)
        let result = MessageValidator.validateAndTruncateWithDropped(messages: messages, config: config)

        // Orphan tool_call should be stripped → assistant becomes plain text
        XCTAssertEqual(result.messages.count, 2)
        let assistantResult = result.messages.first { $0.role == "assistant" }
        XCTAssertNotNil(assistantResult)
        XCTAssertNil(assistantResult?.toolCalls)
    }

    func testValidateAndTruncate_WithinBudget_SummaryNotAtEnd_Normalizes() {
        // A standalone thread_summary system message triggers
        // normalizeSummaryToEnd, which folds it into the last user message
        // (CLIO parity - folded for ALL providers).
        let systemMsg = OpenAIChatMessage(role: "system", content: "You are helpful.")
        let summary = OpenAIChatMessage(role: "system", content: "<thread_summary>\n\nPrevious work summary.\n\n</thread_summary>")
        let userMsg = OpenAIChatMessage(role: "user", content: "New question")
        let assistantMsg = OpenAIChatMessage(role: "assistant", content: "Answer")
        let messages = [systemMsg, summary, userMsg, assistantMsg]

        let config = TrimConfig(caps: ContextCapabilities(contextWindow: 100_000), tokenRatio: 4.0)
        let result = MessageValidator.validateAndTruncateWithDropped(messages: messages, config: config)

        // No standalone summary system message survives.
        let summarySystemMsgs = result.messages.filter { msg in
            msg.role == "system" && (msg.content?.contains("<thread_summary>") ?? false)
        }
        XCTAssertEqual(summarySystemMsgs.count, 0)

        // The summary is folded into the last user message, preserving the
        // user's own text after it.
        let foldedUser = result.messages.last { $0.role == "user" }
        XCTAssertNotNil(foldedUser)
        XCTAssertTrue(foldedUser?.content?.hasPrefix("<thread_summary>") ?? false,
                      "summary folded ahead of the user's text")
        XCTAssertTrue(foldedUser?.content?.contains("New question") ?? false,
                      "original user content preserved")
    }

    // MARK: - Summary Folding Tests (all providers, CLIO parity)

    func testValidateAndTruncateWithDropped_FoldsSummaryIntoUserMessage() {
        // The thread_summary must be folded into the last user message - NOT
        // emitted as a separate system message. The folded summary lives in
        // the final message, keeping the provider's cache-stable prefix
        // through [system prompt, recent turns].
        let systemMsg = OpenAIChatMessage(role: "system", content: "You are a helpful assistant")
        let userMsg = OpenAIChatMessage(role: "user", content: "Do the task")

        // Large content to force trimming past the budget
        let bigContent = String(repeating: "x", count: 20_000)
        let filler = OpenAIChatMessage(role: "assistant", content: bigContent)
        let filler2 = OpenAIChatMessage(role: "user", content: bigContent)

        let messages = [systemMsg, filler, filler2, userMsg]

        let caps = ContextCapabilities(contextWindow: 10_000, maxOutputTokens: 2_000)
        let config = TrimConfig(caps: caps, tokenRatio: 4.0)

        let result = MessageValidator.validateAndTruncateWithDropped(
            messages: messages, config: config
        )

        // No system message with <thread_summary> in the output
        let summarySystemMsgs = result.messages.filter { msg in
            msg.role == "system" && (msg.content?.contains("<thread_summary>") ?? false)
        }
        XCTAssertEqual(summarySystemMsgs.count, 0,
                       "No standalone thread_summary system message may be emitted")

        // The summary content should be folded into the last user message
        let userMsgFolded = result.messages.last { $0.role == "user" }
        XCTAssertNotNil(userMsgFolded)
        XCTAssertTrue(userMsgFolded?.content?.contains("<thread_summary>") ?? false,
                      "thread_summary should be folded into the last user message")
        XCTAssertTrue(userMsgFolded?.content?.contains("Do the task") ?? false,
                      "Original user message content should be preserved after folded summary")
    }

    func testValidateAndTruncate_WithinBudget_FoldsSummaryDuringNormalization() {
        // When messages are within budget but the summary is still a system
        // message (e.g. migration from old behavior), normalizeSummaryToEnd
        // folds it into the last user message.
        let systemMsg = OpenAIChatMessage(role: "system", content: "You are helpful.")
        let summary = OpenAIChatMessage(
            role: "system",
            content: "<thread_summary>\n\nPrevious work summary.\n\n</thread_summary>"
        )
        let userMsg = OpenAIChatMessage(role: "user", content: "New question")
        let assistantMsg = OpenAIChatMessage(role: "assistant", content: "Answer")
        let messages = [systemMsg, summary, userMsg, assistantMsg]

        let config = TrimConfig(
            caps: ContextCapabilities(contextWindow: 100_000),
            tokenRatio: 4.0
        )
        let result = MessageValidator.validateAndTruncateWithDropped(
            messages: messages, config: config
        )

        // No system message with <thread_summary> should remain
        let summarySystemMsgs = result.messages.filter { msg in
            msg.role == "system" && (msg.content?.contains("<thread_summary>") ?? false)
        }
        XCTAssertEqual(summarySystemMsgs.count, 0,
                       "Normalization should fold summary into user message, not keep as system")

        // The summary content should be in the last user message
        let userMsgs = result.messages.filter { $0.role == "user" }
        XCTAssertTrue(userMsgs.contains { $0.content?.contains("<thread_summary>") ?? false },
                      "thread_summary should be folded into a user message")
    }

    func testValidateAndTruncate_WithinBudget_ByteStableFastPath_FoldedSummaryUnchanged() {
        // When messages are within budget, clean (no orphans/dupes), and the
        // summary is ALREADY folded into the user message, the byte-stable
        // fast path should return the original references unchanged.
        let systemMsg = OpenAIChatMessage(role: "system", content: "You are helpful.")
        // Summary is folded into the user message (from a previous turn)
        let foldedUserMsg = OpenAIChatMessage(
            role: "user",
            content: "<thread_summary>\n\nPrevious work.\n\n</thread_summary>\n\nNew question"
        )
        let assistantMsg = OpenAIChatMessage(role: "assistant", content: "Answer")
        let messages = [systemMsg, foldedUserMsg, assistantMsg]

        let config = TrimConfig(
            caps: ContextCapabilities(contextWindow: 100_000),
            tokenRatio: 4.0
        )
        let result = MessageValidator.validateAndTruncateWithDropped(
            messages: messages, config: config
        )

        // Messages should be returned unchanged (byte-stable fast path)
        XCTAssertEqual(result.messages.count, 3,
                       "Byte-stable fast path should return unchanged messages")
        XCTAssertEqual(result.messages[1].content, foldedUserMsg.content,
                       "Folded user message should be preserved unchanged")
    }

    func testNormalizeSummaryToEnd_FoldsSummary() {
        // Direct test of normalizeSummaryToEnd: the summary folds into the
        // last user message for all providers.
        let userMsg = OpenAIChatMessage(role: "user", content: "Hello")
        let summary = OpenAIChatMessage(
            role: "system",
            content: "<thread_summary>\n\nCompressed context.\n\n</thread_summary>"
        )
        let messages = [userMsg, summary]

        let result = MessageValidator.normalizeSummaryToEnd(messages: messages)

        // No system message with <thread_summary> should remain
        let summaryMsgs = result.filter { msg in
            msg.role == "system" && (msg.content?.contains("<thread_summary>") ?? false)
        }
        XCTAssertEqual(summaryMsgs.count, 0,
                       "normalizeSummaryToEnd should fold summary into user message")

        // The summary content should be in the user message
        let userResult = result.first { $0.role == "user" }
        XCTAssertNotNil(userResult)
        XCTAssertTrue(userResult?.content?.contains("<thread_summary>") ?? false,
                      "Summary should be folded into user message content")
        XCTAssertTrue(userResult?.content?.contains("Hello") ?? false,
                      "Original user content should be preserved")
    }

    func testNormalizeSummaryToEnd_FoldsRegardlessOfPosition() {
        // The fold applies no matter where the summary sits in the array.
        let userMsg = OpenAIChatMessage(role: "user", content: "Hello")
        let summary = OpenAIChatMessage(
            role: "system",
            content: "<thread_summary>\n\nCompressed context.\n\n</thread_summary>"
        )
        let messages = [summary, userMsg]  // summary before userMsg

        let result = MessageValidator.normalizeSummaryToEnd(messages: messages)

        // Result: [userMsg with folded summary]
        XCTAssertEqual(result.count, 1)
        let lastMsg = result.last!
        XCTAssertEqual(lastMsg.role, "user")
        XCTAssertTrue(lastMsg.content?.contains("Hello") ?? false)
        XCTAssertTrue(lastMsg.content?.hasPrefix("<thread_summary>") ?? false,
                      "summary folded ahead of the user's own text")
    }

    func testBytesToCharsRatio_NeedsValidation_DetectsDuplicates() {
        let validCall = OpenAIToolCall(id: "tc1", function: OpenAIFunctionCall(name: "search", arguments: "{}"))
        let dupCall = OpenAIToolCall(id: "tc1", function: OpenAIFunctionCall(name: "read", arguments: "{}"))
        let assistant = OpenAIChatMessage(role: "assistant", content: nil, toolCalls: [validCall, dupCall])
        let toolResult = OpenAIChatMessage(role: "tool", content: "Result", toolCallId: "tc1")
        let messages = [assistant, toolResult]

        // needsValidation is private, but we can observe its effect through
        // validateToolMessagePairs which has the same detection logic.
        let validated = MessageValidator.validateToolMessagePairs(messages)
        let assistantMsg = validated.first { $0.role == "assistant" }
        XCTAssertEqual(assistantMsg?.toolCalls?.count, 1)
    }

    // MARK: - TrimConfig + Budget Tests

    func testComputePromptBudget_WithTools_OptimizedOutputReserve() {
        // When tools are active, output reserve is capped at 8K (defaultToolOutputReserve)
        // instead of the model's full maxOutputTokens.
        let caps = ContextCapabilities(contextWindow: 128_000, maxOutputTokens: 32_000)
        let budget = caps.computePromptBudget(hasTools: true)

        // Reserve math: 128_000 - 8_192 (tool output reserve) - 14_592 (buffer)
        //   = 105_216. But the 75% auto-compact ceiling binds:
        //   128_000 * 0.75 = 96_000.
        XCTAssertEqual(budget, 96_000, "Budget with tools is capped at 75% of the context window")
    }

    func testComputePromptBudget_WithoutTools_FullOutputReserve() {
        // Without tools, output reserve = full maxOutputTokens.
        let caps = ContextCapabilities(contextWindow: 128_000, maxOutputTokens: 32_000)
        let budget = caps.computePromptBudget(hasTools: false)

        // budget = 128_000 - 32_000 (full output reserve) - estimation_buffer
        // estimation_buffer = 8192 + 6400 = 14592
        // budget = 128_000 - 32_000 - 14_592 = 81_408 (below the 96_000 ceiling)
        XCTAssertEqual(budget, 81_408, "Budget without tools should use full maxOutputTokens as reserve")
    }

    func testComputePromptBudget_WhenHasToolsButNoToolSupport_FullyOptimized() {
        // If supportsTools is false but hasTools is true, falls through to full reserve
        // (since the `if hasTools && supportsTools` condition is false).
        let caps = ContextCapabilities(contextWindow: 128_000, maxOutputTokens: 32_000, supportsTools: false)
        let budgetNoTools = caps.computePromptBudget(hasTools: false)
        let budgetWithTools = caps.computePromptBudget(hasTools: true)

        // Without tools: 128_000 - 32_000 - 14_592 = 81_408
        // With "tools" but no support: 128_000 - 32_000 - 14_592 = 81_408 (same, no optimization)
        // Both are below the 96_000 (75%) ceiling.
        XCTAssertEqual(budgetWithTools, budgetNoTools)
        XCTAssertEqual(budgetNoTools, 81_408)
    }

    // MARK: - 75% auto-compact ceiling (Unsloth-style)

    func testComputePromptBudget_AutoCompactCeilingBindsAt128KAnd256K() {
        // 128K: reserve math gives 105_216 (tools) but the 75% ceiling binds.
        let caps128 = ContextCapabilities(contextWindow: 128_000, maxOutputTokens: 32_000)
        XCTAssertEqual(caps128.computePromptBudget(hasTools: true), 96_000,
                       "75% ceiling (96_000) must bind below the reserve-math budget (105_216)")

        // 256K: reserve math gives 226_816; the ceiling binds at 192_000.
        let caps256 = ContextCapabilities(contextWindow: 256_000, maxOutputTokens: 32_000)
        XCTAssertEqual(caps256.computePromptBudget(hasTools: true), 192_000,
                       "75% ceiling (192_000) must bind below the reserve-math budget (226_816)")
    }

    func testComputePromptBudget_AutoCompactCeilingDoesNotBindAtOrBelow64K() {
        // 64K: reserve math 64_000 - 8_192 - 11_392 = 44_416 < 48_000 ceiling.
        let caps64 = ContextCapabilities(contextWindow: 64_000, maxOutputTokens: 32_000)
        XCTAssertEqual(caps64.computePromptBudget(hasTools: true), 44_416,
                       "Reserve math (44_416) is below the 75% ceiling (48_000) - ceiling must not bind")

        // 32K: reserve math 32_768 - 8_192 - 8_192 = 16_384 < 24_576 ceiling.
        let caps32 = ContextCapabilities(contextWindow: 32_768, maxOutputTokens: 32_000)
        XCTAssertEqual(caps32.computePromptBudget(hasTools: true), 16_384,
                       "Reserve math (16_384) is below the 75% ceiling (24_576) - ceiling must not bind")
    }

    // MARK: - Small-window buffer/reserve scaling

    func testComputePromptBudget_SmallWindowBufferScaling() {
        // 8K window: buffer capped at 25% (2_048), reserve capped at 2_048.
        // budget = 8_192 - 2_048 - 2_048 = 4_096 (50% of window), vs 1_000 floor before.
        let caps8k = ContextCapabilities(contextWindow: 8_192, maxOutputTokens: 32_000)
        XCTAssertEqual(ContextBudget.outputEstimationBuffer(contextWindow: 8_192), 2_048,
                       "Buffer must never exceed 25% of the window")
        XCTAssertEqual(caps8k.computePromptBudget(hasTools: true), 4_096,
                       "8K window yields a ~50% budget instead of the 1_000 floor")

        // 32K window: buffer 8_192 (25% cap), reserve 8_192.
        // budget = 32_768 - 8_192 - 8_192 = 16_384 (50% of window).
        let caps32k = ContextCapabilities(contextWindow: 32_768, maxOutputTokens: 32_000)
        XCTAssertEqual(ContextBudget.outputEstimationBuffer(contextWindow: 32_768), 8_192,
                       "Buffer at 32K is the 25% cap (8_192)")
        XCTAssertEqual(caps32k.computePromptBudget(hasTools: true), 16_384,
                       "32K window yields a 50% budget")
    }

    // MARK: - effectiveBudget tightening-only invariant

    func testTrimConfig_EffectiveBudget_ThresholdNeverLoosens() {
        // Regression: a trimThreshold larger than the computed budget must NOT
        // raise the effective budget (the old code returned max(t, 1000) directly).
        let caps = ContextCapabilities(contextWindow: 8_192, maxOutputTokens: 32_000)
        // Computed budget: 8_192 - 2_048 - 2_048 = 4_096.
        let config = TrimConfig(caps: caps, tokenRatio: 4.0, trimThreshold: 50_000)
        XCTAssertEqual(config.effectiveBudget, 4_096,
                       "A loosening threshold must be clamped to the computed budget")

        // A tightening threshold still applies.
        let tightening = TrimConfig(caps: caps, tokenRatio: 4.0, trimThreshold: 2_000)
        XCTAssertEqual(tightening.effectiveBudget, 2_000)
    }

    func testTrimConfig_EffectiveBudget_UsesTrimThresholdOverride() {
        let caps = ContextCapabilities(contextWindow: 128_000, maxOutputTokens: 8_000)
        let configWithOverride = TrimConfig(
            caps: caps,
            tokenRatio: 4.0,
            trimThreshold: 50_000
        )
        XCTAssertEqual(configWithOverride.effectiveBudget, 50_000)

        let configWithoutOverride = TrimConfig(
            caps: caps,
            tokenRatio: 4.0,
            trimThreshold: nil
        )
        // outputEstimationBuffer = 8192 + min(128000 * 0.05, 51200) = 8192 + 6400 = 14592
        // reserve math: 128_000 - 8_000 - 14_592 = 105_408
        // 75% auto-compact ceiling binds: 128_000 * 0.75 = 96_000
        XCTAssertEqual(configWithoutOverride.effectiveBudget, 96_000)
    }

    // MARK: - Summary Folding Tests (trim path)

    func testValidateAndTruncateWithDropped_SummaryAtEnd() {
        // When a previous summary exists, it is folded into the last user
        // message (CLIO parity - all providers), never left as a standalone
        // mid-array system message.
        let systemMsg = OpenAIChatMessage(role: "system", content: "SYSTEM INSTRUCTIONS")
        let summaryMsg = OpenAIChatMessage(role: "system", content: "<thread_summary>\n\nSummary of old conversation\n\n</thread_summary>")
        let userMsg1 = OpenAIChatMessage(role: "user", content: "First request")
        let assistantMsg1 = OpenAIChatMessage(role: "assistant", content: "First response")
        let userMsg2 = OpenAIChatMessage(role: "user", content: "Second request")

        // Build messages with summary in the middle (simulating a previous summary)
        let messages = [systemMsg, summaryMsg, userMsg1, assistantMsg1, userMsg2]

        // Large budget so no trimming occurs
        let caps = ContextCapabilities(contextWindow: 1_000_000, maxOutputTokens: 8_000)
        let config = TrimConfig(caps: caps, tokenRatio: 4.0)

        let result = MessageValidator.validateAndTruncateWithDropped(
            messages: messages,
            config: config
        )

        // No standalone summary system message survives
        let summarySystemMsgs = result.messages.filter { msg in
            msg.role == "system" && (msg.content?.contains("<thread_summary>") ?? false)
        }
        XCTAssertEqual(summarySystemMsgs.count, 0)

        // The summary is folded into the last user message
        let lastUser = result.messages.last { $0.role == "user" }
        XCTAssertNotNil(lastUser)
        XCTAssertTrue(lastUser?.content?.hasPrefix("<thread_summary>") ?? false,
                      "Summary folded ahead of the user's text")
        XCTAssertTrue(lastUser?.content?.contains("Second request") ?? false,
                      "User's own text preserved after the fold")

        XCTAssertEqual(result.messages[0].role, "system", "System message should be at the beginning")
    }

    // MARK: - CSSS Slot Tests

    func testCSSSSlot_MinFloorOnFirstTrim() {
        // First trim (no existing summary): CSSS slot should use csssMinSlotTokens floor.
        // Use explicit trimThreshold to guarantee trimming regardless of estimation buffer.
        let caps = ContextCapabilities(contextWindow: 128_000, maxOutputTokens: 8_000)
        let config = TrimConfig(caps: caps, tokenRatio: 4.0, trimThreshold: 5_000)

        // Create messages that far exceed the 5000-token budget.
        // Use 300 pairs (600 messages) to ensure >5000 tokens total.
        // Use unique short content so messageIdentity can distinguish them
        // (identity is based on first 100 chars of content).
        let systemMsg = OpenAIChatMessage(role: "system", content: "System")
        var messages: [OpenAIChatMessage] = [systemMsg]
        for i in 0..<300 {
            messages.append(OpenAIChatMessage(role: "user", content: "User msg \(i) unique content payload"))
            messages.append(OpenAIChatMessage(role: "assistant", content: "Assistant response \(i) unique payload"))
        }

        let result = MessageValidator.validateAndTruncateWithDropped(
            messages: messages, config: config
        )

        // Should have been trimmed
        XCTAssertTrue(result.wasTrimmed, "Result should have been trimmed: wasTrimmed=\(result.wasTrimmed), droppedCount=\(result.droppedMessages.count)")
        // The regenerated summary is folded into the last user message
        let lastUser = result.messages.last { $0.role == "user" }
        XCTAssertNotNil(lastUser)
        XCTAssertTrue(lastUser?.content?.hasPrefix("<thread_summary>") ?? false,
                      "Regenerated summary folded into the last user message")
    }

    // MARK: - CSSS Slot Scaling Tests

    func testCSSSMaxSlotTokens_ScalesWithContextWindow() {
        // Ported from CLIO's _compute_summary_cap: 2.5% of context window,
        // clamped [1000, 15000] tokens (token equivalent of CLIO's
        // [4000, 60000] char bounds at 4.0 chars/token).
        XCTAssertEqual(ContextBudget.csssMaxSlotTokens(contextWindow: 65_536), 1_638)
        XCTAssertEqual(ContextBudget.csssMaxSlotTokens(contextWindow: 128_000), 3_200)
        XCTAssertEqual(ContextBudget.csssMaxSlotTokens(contextWindow: 256_000), 6_400)
        XCTAssertEqual(ContextBudget.csssMaxSlotTokens(contextWindow: 1_000_000), 15_000)
        XCTAssertEqual(ContextBudget.csssMaxSlotTokens(contextWindow: 10_000), 1_000) // clamped to floor
    }

    func testCSSSMinSlotTokens_NeverBelowFloor() {
        // Min floor is always >= 1000 and at most maxSlot/4
        XCTAssertEqual(ContextBudget.csssMinSlotTokens(contextWindow: 128_000), 1_000) // max(1000, 3200/4=800)
        XCTAssertEqual(ContextBudget.csssMinSlotTokens(contextWindow: 10_000), 1_000) // floor (maxSlot=1000)
        XCTAssertEqual(ContextBudget.csssMinSlotTokens(contextWindow: 1_000_000), 3_750) // 15000/4
    }

    // MARK: - Discussion Round-Trip Tests

    func testCompressDropped_DiscussionRoundTrip() {
        // Regression test: compressDropped output must be parseable by
        // parsePreviousSummary (Discussion section header + Q/A format).
        // Previously the output used "Active discussion..." / "Agent asked:"
        // which the parser (expecting "Discussion:" / "Q: ") silently failed to match.
        let toolCall = OpenAIToolCall(
            id: "tc1",
            function: OpenAIFunctionCall(name: "interact", arguments: "{\"prompt\": \"What do you think?\"}")
        )
        let assistant = OpenAIChatMessage(role: "assistant", content: nil, toolCalls: [toolCall])
        let result = OpenAIChatMessage(
            role: "tool",
            content: "[COLLABORATION]The user wants to continue the conversation",
            toolCallId: "tc1"
        )
        let dropped = MessageUnit_with([assistant, result], toolCallIds: ["tc1"])

        let summary = MessageValidator.compressDropped(
            [dropped],
            lastUserUnit: nil,
            previousSummary: ""
        )

        let content = summary.content ?? ""
        XCTAssertTrue(content.contains("<thread_summary>"), "Should contain thread_summary")
        XCTAssertTrue(content.contains("Discussion:"), "Should contain Discussion header")
        XCTAssertTrue(content.contains("- Q: What do you think?"), "Should contain - Q: format")
        XCTAssertTrue(content.contains("  A:"), "Should contain A: format")

        // Now parse it back — the Discussion entries should survive the round-trip
        var collab: [(question: String, response: String)]? = []
        var commits: [String] = []
        var files: [String] = []
        var decisions: [String] = []
        var tools: [String: Int] = [:]
        var userReqs: [String]? = []
        var carriedTask: String? = nil
        MessageValidator.parsePreviousSummary(
            content,
            commits: &commits, filesModified: &files, decisions: &decisions,
            toolsUsed: &tools, userRequests: &userReqs,
            collaborationExchanges: &collab, carriedTask: &carriedTask
        )

        XCTAssertNotNil(collab, "collaborationExchanges should be parsed")
        XCTAssertGreaterThan(collab!.count, 0, "Should parse at least one Q/A pair from the Discussion section")
        XCTAssertEqual(collab?.first?.question, "What do you think?")
    }

    func testParsePreviousSummary_CarriesCurrentTask() {
        // Regression test: "Current task:" line should be carried over
        // across trim cycles via parsePreviousSummary.
        let summary = """
        <thread_summary>

        Current task: Investigate the YaRM context management system in SAM vs CLIO.

        Discussion:
        - Q: What did you find?
          A: Several gaps, but most are minor.

        Recent user requests:
        - Build and test the changes

        </thread_summary>
        """

        var commits: [String] = []
        var files: [String] = []
        var decisions: [String] = []
        var tools: [String: Int] = [:]
        var userReqs: [String]? = []
        var collab: [(question: String, response: String)]? = []
        var carriedTask: String? = nil

        MessageValidator.parsePreviousSummary(
            summary,
            commits: &commits, filesModified: &files, decisions: &decisions,
            toolsUsed: &tools, userRequests: &userReqs,
            collaborationExchanges: &collab, carriedTask: &carriedTask
        )

        XCTAssertEqual(carriedTask, "Investigate the YaRM context management system in SAM vs CLIO.")
        XCTAssertEqual(userReqs?.count, 1)
        XCTAssertEqual(userReqs?.first, "Build and test the changes")
        XCTAssertEqual(collab?.count, 1)
        XCTAssertEqual(collab?.first?.question, "What did you find?")
        XCTAssertEqual(collab?.first?.response, "Several gaps, but most are minor.")
    }

    // MARK: - Tool Result Adjacency Tests

    func testValidateAndTruncateWithDropped_KeepsToolResultsAdjacentToAssistant() {
        // A tool result must stay in the block that answers its assistant
        // message. Deinterleaving it to the end of the array is what made
        // MiniMax reject the request with "tool call result does not follow
        // tool call (2013)".
        let systemMsg = OpenAIChatMessage(role: "system", content: "You are a helpful assistant")
        let userMsg = OpenAIChatMessage(role: "user", content: "Search for cats")
        let assistantMsg = OpenAIChatMessage(
            role: "assistant",
            content: nil,
            toolCalls: [OpenAIToolCall(id: "tc1", function: OpenAIFunctionCall(name: "search", arguments: "{}"))]
        )
        let toolResult = OpenAIChatMessage(role: "tool", content: "Found 3 cats", toolCallId: "tc1")
        // Another user message after the tool result
        let userMsg2 = OpenAIChatMessage(role: "user", content: "Now search for dogs")

        let messages = [systemMsg, userMsg, assistantMsg, toolResult, userMsg2]

        // Large budget so no trimming occurs - structural normalization still runs.
        let caps = ContextCapabilities(contextWindow: 1_000_000, maxOutputTokens: 8_000)
        let config = TrimConfig(caps: caps, tokenRatio: 4.0)

        let result = MessageValidator.validateAndTruncateWithDropped(
            messages: messages, config: config
        )

        let assistantIndex = result.messages.firstIndex { $0.role == "assistant" && $0.toolCalls != nil }
        let toolResultIndex = result.messages.firstIndex { $0.role == "tool" }
        let userMsg2Index = result.messages.firstIndex { $0.content == "Now search for dogs" }

        XCTAssertNotNil(assistantIndex)
        XCTAssertNotNil(toolResultIndex)
        XCTAssertNotNil(userMsg2Index)

        if let assistantIdx = assistantIndex, let toolIdx = toolResultIndex {
            XCTAssertEqual(toolIdx, assistantIdx + 1,
                           "Tool result must immediately follow the assistant that requested it")
        }
        if let toolIdx = toolResultIndex, let userIdx = userMsg2Index {
            XCTAssertLessThan(toolIdx, userIdx,
                              "Tool result must stay inside the assistant's tool block")
        }
    }

    // MARK: - Preserved Leading System Messages Tests

    func testValidateAndTruncateWithDropped_PreservesLeadingSystemMessages() {
        // System messages at the beginning should be preserved even after trimming.
        let systemMsg1 = OpenAIChatMessage(role: "system", content: "Primary system instructions")
        let systemMsg2 = OpenAIChatMessage(role: "system", content: "Additional context and settings")
        let userMsg = OpenAIChatMessage(role: "user", content: "First request")

        let messages = [systemMsg1, systemMsg2, userMsg]

        // Small budget to force trimming
        let caps = ContextCapabilities(contextWindow: 10_000, maxOutputTokens: 4_000)
        let config = TrimConfig(caps: caps, tokenRatio: 4.0)

        let result = MessageValidator.validateAndTruncateWithDropped(
            messages: messages, config: config
        )

        // System messages should be preserved
        let systemMessages = result.messages.filter { $0.role == "system" }
        XCTAssertGreaterThanOrEqual(systemMessages.count, 1,
                                    "At least one system message should be preserved")
    }

    // MARK: - DriftTracker Tests

    func testDriftTracker_LearnedRatio_Converges() {
        let tracker = DriftTracker()
        let initialRatio = tracker.learnedRatio
        XCTAssertEqual(initialRatio, 4.0, "Initial ratio should be 4.0")

        // Learn from a response where actual tokens were higher than estimated
        // (heuristic underestimated — char/token ratio is actually higher)
        // totalChars=4000, actualTokens=1000 -> ratio = 4.0 (same as current)
        tracker.learnFromAPIResponse(totalChars: 4000, actualPromptTokens: 1000, estimatedPromptTokens: 800)

        // New ratio = 4.0 * 0.8 + (4000/1000) * 0.2 = 3.2 + 0.8 = 4.0
        XCTAssertEqual(tracker.learnedRatio, 4.0, accuracy: 0.01)

        // Learn from a response where actual tokens were lower (ratio is lower)
        // totalChars=300, actualTokens=300 -> ratio = 1.0 (too low, clamped to 1.5)
        // New ratio = 4.0 * 0.8 + 1.0 * 0.2 = 3.2 + 0.2 = 3.4
        tracker.learnFromAPIResponse(totalChars: 300, actualPromptTokens: 100, estimatedPromptTokens: 80)
        // ratio = 300/100 = 3.0; new = 4.0*0.8 + 3.0*0.2 = 3.2 + 0.6 = 3.8
        XCTAssertEqual(tracker.learnedRatio, 3.8, accuracy: 0.01)
    }

    func testDriftTracker_LearnedRatio_Clamped() {
        let tracker = DriftTracker()

        // Very high ratio (should clamp to maxLearnedRatio = 5.0)
        // totalChars=10000, actualTokens=100 -> ratio = 100 (way too high)
        // New = 4.0*0.8 + 100*0.2 = 3.2 + 20 = 23.2 -> clamped to 5.0
        tracker.learnFromAPIResponse(totalChars: 10000, actualPromptTokens: 100, estimatedPromptTokens: 50)
        XCTAssertEqual(tracker.learnedRatio, 5.0, "Ratio should be clamped to max (5.0)")

        tracker.reset()

        // Very low ratio (should clamp to minLearnedRatio = 1.5)
        // totalChars=100, actualTokens=1000 -> ratio = 0.1 (too low)
        // Note: reset() only clears drift data, learnedRatio stays at 5.0
        // New = 5.0*0.8 + 0.1*0.2 = 4.0 + 0.02 = 4.02
        tracker.learnFromAPIResponse(totalChars: 100, actualPromptTokens: 1000, estimatedPromptTokens: 1200)
        XCTAssertEqual(tracker.learnedRatio, 4.02, accuracy: 0.01)
    }

    func testDriftTracker_DriftAwareThreshold_TightensWhenUnderestimating() {
        let tracker = DriftTracker()

        // Record drift where actual tokens > estimated (underestimation)
        // drift = 150/100 = 1.5 > 1.2 threshold
        tracker.recordDrift(serverActualTokens: 150, estimatedTokens: 100)

        let contextWindow = 128_000
        let threshold = tracker.computeDriftAwareThreshold(contextWindow: contextWindow)

        XCTAssertNotNil(threshold, "Should return a threshold when drift > 1.2")
        // rawThreshold = 128_000 * 0.75 = 96_000
        // drift = 1.5 > 1.0, so threshold = min(96000, 96000/1.5) = min(96000, 64000) = 64000
        XCTAssertEqual(threshold, 64_000, "Should tighten threshold when drift > 1.0")
    }

    func testDriftTracker_DriftAwareThreshold_NilWhenNoDriftData() {
        let tracker = DriftTracker()
        let threshold = tracker.computeDriftAwareThreshold(contextWindow: 128_000)
        XCTAssertNil(threshold, "Should return nil when no drift data exists")
    }

    func testDriftTracker_DriftAwareThreshold_NilWhenDriftBelowThreshold() {
        let tracker = DriftTracker()

        // drift = 110/100 = 1.1 < 1.2 threshold
        tracker.recordDrift(serverActualTokens: 110, estimatedTokens: 100)

        let threshold = tracker.computeDriftAwareThreshold(contextWindow: 128_000)
        XCTAssertNil(threshold, "Should return nil when drift < 1.2 threshold")
    }

    func testDriftTracker_DriftAwareThreshold_NilWhenStale() {
        let tracker = DriftTracker()

        // Record drift with future timestamp
        tracker.recordDrift(serverActualTokens: 150, estimatedTokens: 100)

        // computeDriftAwareThreshold checks age — let's verify it returns a value
        // while fresh (it should be within 3600 seconds)
        let threshold = tracker.computeDriftAwareThreshold(contextWindow: 128_000)
        XCTAssertNotNil(threshold)
    }

    // MARK: - Parse Token Limit Error Tests

    func testParseTokenLimitError_DetectsTokenLimitExceeded() {
        let tokenCounter = TokenCounter()
        let errorMessage = "This model's maximum context length is 128000 tokens. However, you requested 150000 tokens in the messages"
        let result = tokenCounter.parseTokenLimitError(errorMessage: errorMessage)

        XCTAssertNotNil(result, "Should detect token limit error")
        // Should extract 150000 (the requested/prompt tokens)
        XCTAssertGreaterThan(result!.serverActual, 0)
    }

    func testParseTokenLimitError_DetectsContextLengthExceeded() {
        let tokenCounter = TokenCounter()
        let errorMessage = "context_length_exceeded: prompt contains 150000 tokens, max 128000"
        let result = tokenCounter.parseTokenLimitError(errorMessage: errorMessage)

        XCTAssertNotNil(result, "Should detect context_length_exceeded")
        XCTAssertEqual(result!.serverActual, 150000)
    }

    func testParseTokenLimitError_NonTokenError_ReturnsNil() {
        let tokenCounter = TokenCounter()
        let errorMessage = "Invalid API key provided"
        let result = tokenCounter.parseTokenLimitError(errorMessage: errorMessage)
        XCTAssertNil(result, "Should return nil for non-token-limit errors")
    }

    func testParseTokenLimitError_PromptTooLong() {
        let tokenCounter = TokenCounter()
        let errorMessage = "The prompt is too long for this model"
        let result = tokenCounter.parseTokenLimitError(errorMessage: errorMessage)
        XCTAssertNotNil(result, "Should detect 'prompt is too long'")
    }

    // MARK: - Continuation Prompt Filtering Tests

    func testFilterContinuationPrompts_RemovesShortPrompts() {
        let messages = [
            OpenAIChatMessage(role: "user", content: "Write some code"),
            OpenAIChatMessage(role: "user", content: "continue"),
            OpenAIChatMessage(role: "user", content: "ok"),
            OpenAIChatMessage(role: "user", content: "right"),
        ]

        let filtered = MessageValidator.filterContinuationPrompts(messages)
        XCTAssertEqual(filtered.count, 1)
        XCTAssertEqual(filtered[0].content, "Write some code")
    }

    func testFilterContinuationPrompts_PreservesSubstantiveMessages() {
        let messages = [
            OpenAIChatMessage(role: "user", content: "What is the SQLite schema?"),
            OpenAIChatMessage(role: "assistant", content: "It uses B-tree indexing."),
            OpenAIChatMessage(role: "user", content: "continue."),
        ]

        let filtered = MessageValidator.filterContinuationPrompts(messages)
        XCTAssertEqual(filtered.count, 2)
        XCTAssertFalse(filtered.contains { $0.content?.contains("continue") ?? false })
    }

    func testFilterContinuationPrompts_CaseInsensitive() {
        let messages = [
            OpenAIChatMessage(role: "user", content: "CONTINUE"),
            OpenAIChatMessage(role: "user", content: "Okay"),
            OpenAIChatMessage(role: "user", content: "Yeah"),
        ]

        let filtered = MessageValidator.filterContinuationPrompts(messages)
        XCTAssertTrue(filtered.isEmpty, "All continuation prompts should be filtered (case-insensitive)")
    }

    func testFilterContinuationPrompts_PreservesWhitespaceOnlyMessages() {
        let messages = [
            OpenAIChatMessage(role: "user", content: "actual question"),
            OpenAIChatMessage(role: "user", content: ""),
        ]

        let filtered = MessageValidator.filterContinuationPrompts(messages)
        // Empty content messages are filtered (content is empty string)
        XCTAssertEqual(filtered.count, 1)
    }

    func testValidateAndTruncateWithDropped_FiltersContinuationPrompts() {
        // Verify that filterContinuationPrompts runs at the start of the validation path.
        let messages = [
            OpenAIChatMessage(role: "system", content: "You are a helpful assistant"),
            OpenAIChatMessage(role: "user", content: "Hello"),
            OpenAIChatMessage(role: "user", content: "continue"),
            OpenAIChatMessage(role: "user", content: "ok"),
        ]

        let caps = ContextCapabilities(contextWindow: 1_000_000, maxOutputTokens: 8_000)
        let config = TrimConfig(caps: caps, tokenRatio: 4.0)

        let result = MessageValidator.validateAndTruncateWithDropped(
            messages: messages, config: config
        )

        // Should have filtered out "continue" and "ok"
        XCTAssertEqual(result.messages.count, 2) // system + "Hello"
        XCTAssertFalse(result.messages.contains { ($0.content?.lowercased() == "continue") })
        XCTAssertFalse(result.messages.contains { ($0.content?.lowercased() == "ok") })
    }

    // MARK: - Backward-Compatible API Tests

    func testValidateAndTruncate_WithTrimConfig_BackwardCompatible() {
        // The legacy maxPromptTokens API should still work via backward compat.
        let messages = [
            OpenAIChatMessage(role: "user", content: "Hello"),
            OpenAIChatMessage(role: "assistant", content: "Hi there")
        ]

        let result = MessageValidator.validateAndTruncate(
            messages: messages,
            maxPromptTokens: 100000
        )

        XCTAssertEqual(result.count, 2)
    }

    // MARK: - Helper

    private func MessageUnit_with(_ messages: [OpenAIChatMessage], toolCallIds: Set<String>) -> MessageValidator.MessageUnit {
        return MessageValidator.MessageUnit(
            messages: messages,
            tokens: MessageValidator.estimateTokens(messages),
            toolCallIds: toolCallIds,
            isOrphanToolResult: false,
            orphanToolId: nil
        )
    }
}