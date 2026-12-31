// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import Foundation
import ConfigurationSystem

/// Which messages a message action removes.
///
/// Pure functions over the message list so the rules can be tested without the
/// chat view: deleting a user message takes the reply with it (an answer with
/// no question is an orphan turn), editing a user message drops everything
/// after it (those replies answered the old text), and regenerating a reply
/// drops the reply and anything after it.
public enum MessageActionPlan {

    /// Message ids to remove when `messageId` is deleted.
    ///
    /// A user message removes itself plus the messages that follow it up to the
    /// next user message (its response, its tool cards, thinking rows).
    /// Any other message removes only itself.
    public static func idsToRemoveOnDelete(
        messageId: UUID,
        in messages: [EnhancedMessage]
    ) -> [UUID] {
        guard let index = messages.firstIndex(where: { $0.id == messageId }) else { return [] }
        if messages[index].isFromUser {
            var end = index + 1
            while end < messages.count && !messages[end].isFromUser {
                end += 1
            }
            return messages[index..<end].map(\.id)
        }
        return [messageId]
    }

    /// Message ids to remove when a user message is edited: everything after
    /// it. An empty result means the message is the last one (nothing to drop).
    public static func idsToRemoveOnEdit(
        userMessageId: UUID,
        in messages: [EnhancedMessage]
    ) -> [UUID] {
        guard let index = messages.firstIndex(where: { $0.id == userMessageId }) else { return [] }
        return messages[(index + 1)...].map(\.id)
    }

    /// Message ids to remove when an assistant reply is regenerated: the reply
    /// and everything after it. Returns nil when there is no user message
    /// before the reply (nothing to regenerate from).
    public static func idsToRemoveOnRegenerate(
        assistantMessageId: UUID,
        in messages: [EnhancedMessage]
    ) -> (removed: [UUID], prompt: String)? {
        guard let index = messages.firstIndex(where: { $0.id == assistantMessageId }) else { return nil }
        guard let userIndex = messages[..<index].lastIndex(where: { $0.isFromUser }) else { return nil }
        return (messages[index...].map(\.id), messages[userIndex].content)
    }
}