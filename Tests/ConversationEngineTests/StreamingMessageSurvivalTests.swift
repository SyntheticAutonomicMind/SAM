// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import ConversationEngine
@testable import ConfigurationSystem

/// Regression tests for the streaming-message persistence race.
///
/// The debounced save used to filter "empty" messages and assign the filtered
/// array back through `conversation.messages`, which forwards to
/// `loadMessagesDirectly()` and replaces the live message list.
///
/// An assistant message is created empty and stays empty until the first text
/// delta. With the 500ms debounce, any host taking longer than that to emit its
/// first token had its in-flight message deleted mid-turn. Every later delta
/// then failed with "UPDATE_STREAMING message not found" and the turn rendered
/// nothing - the header still updated because generation was genuinely running.
///
/// Log evidence (2026-11-29, remote llama.cpp):
///   ADD_ASST: id=EAA5AE2B, streaming=true
///   SAVE_FILTER: Removing empty streaming message id=EAA5AE2B
///   UPDATE_STREAMING: id=EAA5AE2B, found=false   (repeats for every delta)
///
/// Pruning now happens at the serialization boundary and when a stream is known
/// to have finished, never against live state.
final class StreamingMessageSurvivalTests: XCTestCase {

    /// Longer than MessageBus's 500ms debounce.
    private let debounceIntervalNanoseconds: UInt64 = 800_000_000

    /// MessageBus holds `conversation` and `conversationManager` weakly and
    /// returns early from `saveMessages()` when either is gone. Keeping them in
    /// instance properties guarantees the debounced save actually runs; without
    /// this the tests pass vacuously.
    private var conversation: ConversationModel?
    private var conversationManager: ConversationManager?
    private var bus: ConversationMessageBus?

    // MARK: - Helpers

    @MainActor
    private func setupBus() -> ConversationMessageBus? {
        let manager = ConversationManager()
        let model = ConversationModel()
        model.initializeMessageBus(conversationManager: manager)
        guard let messageBus = model.messageBus else {
            XCTFail("initializeMessageBus did not create a message bus")
            return nil
        }
        conversation = model
        conversationManager = manager
        bus = messageBus
        return messageBus
    }

    // MARK: - The race itself

    /// The core regression: an empty in-flight message must survive a debounce
    /// cycle so that deltas arriving afterwards still have a target.
    @MainActor
    func testEmptyStreamingMessageSurvivesDebouncedSave() async {
        guard let bus = setupBus() else { return }

        let messageId = bus.addAssistantMessage(content: "", isStreaming: true)
        let beforeCount = bus.messages.count

        // Let the debounce fire. This is the window that used to delete the message.
        try? await Task.sleep(nanoseconds: debounceIntervalNanoseconds)

        let stored = bus.messages.first { $0.id == messageId }
        XCTAssertNotNil(
            stored,
            "In-flight streaming message was deleted by the persistence filter - the no-reply bug"
        )
        XCTAssertEqual(bus.messages.count, beforeCount)
        XCTAssertEqual(stored?.isStreaming, true)
    }

    /// End-to-end shape of the reported failure: create empty, cross the debounce
    /// boundary, then deliver the first real token.
    @MainActor
    func testFirstTokenAfterDebounceStillFindsItsMessage() async {
        guard let bus = setupBus() else { return }

        let messageId = bus.addAssistantMessage(content: "", isStreaming: true)

        // Slow first token: crosses the debounce window, as a large local model does.
        try? await Task.sleep(nanoseconds: debounceIntervalNanoseconds)

        bus.updateStreamingMessage(id: messageId, content: "Hey")

        let stored = bus.messages.first { $0.id == messageId }
        XCTAssertEqual(
            stored?.content,
            "Hey",
            "Delta delivered after the debounce was dropped - message no longer existed"
        )
    }

    /// Deltas must keep landing across several debounce cycles, not just one.
    @MainActor
    func testDeltasAccumulateAcrossMultipleDebounceCycles() async {
        guard let bus = setupBus() else { return }

        let messageId = bus.addAssistantMessage(content: "", isStreaming: true)

        var accumulated = ""
        for token in ["Hey", " there", "!"] {
            try? await Task.sleep(nanoseconds: debounceIntervalNanoseconds)
            accumulated += token
            bus.updateStreamingMessage(id: messageId, content: accumulated)
        }

        let stored = bus.messages.first { $0.id == messageId }
        XCTAssertEqual(stored?.content, "Hey there!", "Content must survive repeated saves")
    }

    /// The full turn: empty start, deltas across debounce boundaries, then
    /// completion. This is what a slow remote host actually produces.
    @MainActor
    func testSlowTurnCompletesWithContent() async {
        guard let bus = setupBus() else { return }

        _ = bus.addUserMessage(content: "hi")
        let messageId = bus.addAssistantMessage(content: "", isStreaming: true)

        try? await Task.sleep(nanoseconds: debounceIntervalNanoseconds)
        bus.updateStreamingMessage(id: messageId, content: "Hello")
        try? await Task.sleep(nanoseconds: debounceIntervalNanoseconds)
        bus.updateStreamingMessage(id: messageId, content: "Hello there")
        bus.completeStreamingMessage(id: messageId)

        let stored = bus.messages.first { $0.id == messageId }
        XCTAssertEqual(stored?.content, "Hello there")
        XCTAssertEqual(stored?.isStreaming, false)
        XCTAssertEqual(bus.messages.count, 2, "Both turns must still be present")
    }

    /// User messages are never prunable, even when empty.
    @MainActor
    func testEmptyUserMessageSurvivesDebouncedSave() async {
        guard let bus = setupBus() else { return }

        let messageId = bus.addUserMessage(content: "")

        try? await Task.sleep(nanoseconds: debounceIntervalNanoseconds)

        XCTAssertNotNil(
            bus.messages.first { $0.id == messageId },
            "User messages must never be pruned"
        )
    }

    // MARK: - Dead artifact cleanup

    /// A stream that finishes with nothing in it is genuinely dead and should go.
    @MainActor
    func testCompletionRemovesEmptyArtifact() {
        guard let bus = setupBus() else { return }

        let messageId = bus.addAssistantMessage(content: "", isStreaming: true)
        bus.completeStreamingMessage(id: messageId)

        XCTAssertNil(
            bus.messages.first { $0.id == messageId },
            "A completed message with no content should be removed"
        )
    }

    /// A tool-call-only turn has empty content but real state; it must survive.
    @MainActor
    func testCompletionKeepsToolCallOnlyMessage() {
        guard let bus = setupBus() else { return }

        let messageId = bus.addAssistantMessage(content: "", isStreaming: true)
        bus.updateMessage(
            id: messageId,
            toolCalls: [
                ConfigurationSystem.SimpleToolCall(
                    id: "call_survive",
                    type: "function",
                    function: ConfigurationSystem.SimpleFunctionCall(
                        name: "file_operations",
                        arguments: "{\"operation\":\"read\"}"
                    )
                )
            ]
        )
        bus.completeStreamingMessage(id: messageId)

        let stored = bus.messages.first { $0.id == messageId }
        XCTAssertNotNil(stored, "An assistant turn carrying tool_calls must not be pruned")
        XCTAssertEqual(stored?.toolCalls?.first?.id, "call_survive")
    }

    // MARK: - Predicate

    /// The predicate is the single definition of "prunable". Both the serializer
    /// and the completion path consult it, so it needs direct coverage.
    @MainActor
    func testIsPrunableEmptyArtifact() {
        func message(
            content: String,
            isFromUser: Bool = false,
            isStreaming: Bool = false,
            toolCalls: [ConfigurationSystem.SimpleToolCall]? = nil
        ) -> ConfigurationSystem.EnhancedMessage {
            ConfigurationSystem.EnhancedMessage(
                content: content,
                isFromUser: isFromUser,
                toolCalls: toolCalls,
                isStreaming: isStreaming
            )
        }

        let toolCall = ConfigurationSystem.SimpleToolCall(
            id: "call_x",
            type: "function",
            function: ConfigurationSystem.SimpleFunctionCall(name: "t", arguments: "{}")
        )

        XCTAssertTrue(
            message(content: "").isPrunableEmptyArtifact,
            "Finished assistant message with no content is prunable"
        )
        XCTAssertTrue(
            message(content: "   \n  ").isPrunableEmptyArtifact,
            "Whitespace-only content counts as empty"
        )
        XCTAssertFalse(
            message(content: "", isStreaming: true).isPrunableEmptyArtifact,
            "In-flight messages are never prunable - this is the bug being fixed"
        )
        XCTAssertFalse(
            message(content: "", isFromUser: true).isPrunableEmptyArtifact,
            "User messages are never prunable"
        )
        XCTAssertFalse(
            message(content: "", toolCalls: [toolCall]).isPrunableEmptyArtifact,
            "Tool-call-only turns carry real state"
        )
        XCTAssertFalse(
            message(content: "hello").isPrunableEmptyArtifact,
            "Messages with content are never prunable"
        )
    }

    @MainActor
    func testHasPersistableContent() {
        let empty = ConfigurationSystem.EnhancedMessage(content: "", isFromUser: false)
        XCTAssertFalse(empty.hasPersistableContent)

        let withReasoning = ConfigurationSystem.EnhancedMessage(
            content: "",
            isFromUser: false,
            reasoningContent: "thinking about it"
        )
        XCTAssertTrue(withReasoning.hasPersistableContent)
    }
}
