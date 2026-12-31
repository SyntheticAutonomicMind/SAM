// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import ConversationEngine
@testable import ConfigurationSystem

/// The rules behind the per-message Delete / Edit / Regenerate actions.
final class MessageActionPlanTests: XCTestCase {

    private func user(_ content: String) -> EnhancedMessage {
        EnhancedMessage(content: content, isFromUser: true)
    }

    private func assistant(_ content: String) -> EnhancedMessage {
        EnhancedMessage(type: .assistant, content: content, isFromUser: false)
    }

    private func tool(_ content: String) -> EnhancedMessage {
        EnhancedMessage(
            type: .toolExecution,
            content: content,
            isFromUser: false,
            toolName: "weather_operations",
            toolStatus: .success,
            isToolMessage: true
        )
    }

    private var turn: [EnhancedMessage] {
        [
            user("first question"),
            assistant("first answer"),
            user("second question"),
            assistant("about to call a tool"),
            tool("tool output"),
            assistant("second answer"),
            user("third question")
        ]
    }

    // MARK: - Delete

    func testDeleteAssistantRemovesOnlyThatMessage() {
        let messages = turn
        let target = messages[1]
        let ids = MessageActionPlan.idsToRemoveOnDelete(messageId: target.id, in: messages)
        XCTAssertEqual(ids, [target.id])
    }

    func testDeleteUserRemovesItsResponseUpToTheNextUserMessage() {
        let messages = turn
        let target = messages[2]  // "second question"
        let ids = MessageActionPlan.idsToRemoveOnDelete(messageId: target.id, in: messages)
        XCTAssertEqual(ids, [
            messages[2].id,  // the user message itself
            messages[3].id,  // assistant with tool call
            messages[4].id,  // tool result
            messages[5].id   // final answer
        ])
        XCTAssertFalse(ids.contains(messages[6].id), "the next user turn must survive")
        XCTAssertFalse(ids.contains(messages[0].id))
    }

    func testDeleteLastUserMessageRemovesNoFollowingMessages() {
        let messages = turn
        let target = messages[6]  // last user message
        let ids = MessageActionPlan.idsToRemoveOnDelete(messageId: target.id, in: messages)
        XCTAssertEqual(ids, [target.id])
    }

    func testDeleteUnknownMessageReturnsEmpty() {
        XCTAssertTrue(MessageActionPlan.idsToRemoveOnDelete(messageId: UUID(), in: turn).isEmpty)
    }

    // MARK: - Edit

    func testEditUserDropsEverythingAfterIt() {
        let messages = turn
        let target = messages[2]
        let ids = MessageActionPlan.idsToRemoveOnEdit(userMessageId: target.id, in: messages)
        XCTAssertEqual(ids, [messages[3].id, messages[4].id, messages[5].id, messages[6].id])
        XCTAssertFalse(ids.contains(messages[2].id), "the edited message itself stays")
        XCTAssertFalse(ids.contains(messages[0].id))
        XCTAssertFalse(ids.contains(messages[1].id))
    }

    func testEditLastUserMessageDropsNothing() {
        let messages = turn
        let ids = MessageActionPlan.idsToRemoveOnEdit(userMessageId: messages[6].id, in: messages)
        XCTAssertTrue(ids.isEmpty)
    }

    // MARK: - Regenerate

    func testRegenerateUsesTheUserMessageBehindTheReply() {
        let messages = turn
        let plan = MessageActionPlan.idsToRemoveOnRegenerate(assistantMessageId: messages[5].id, in: messages)
        XCTAssertEqual(plan?.prompt, "second question")
        XCTAssertEqual(plan?.removed, [messages[5].id, messages[6].id])
    }

    func testRegenerateFirstReplyRemovesTheWholeTail() {
        let messages = turn
        let plan = MessageActionPlan.idsToRemoveOnRegenerate(assistantMessageId: messages[1].id, in: messages)
        XCTAssertEqual(plan?.prompt, "first question")
        XCTAssertEqual(plan?.removed, messages[1...].map(\.id))
    }

    func testRegenerateWithNoUserMessageBeforeItReturnsNil() {
        let messages = [assistant("orphan answer"), user("q")]
        XCTAssertNil(MessageActionPlan.idsToRemoveOnRegenerate(assistantMessageId: messages[0].id, in: messages))
    }
}