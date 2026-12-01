// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import XCTest
@testable import ConversationEngine

/// Covers the content-type scoping added to memory retrieval. Document/RAG
/// search used to scan every chat message in a conversation and discard them
/// after scoring, which dominated research turns on large conversations.
final class MemoryManagerContentFilterTests: XCTestCase {

    @MainActor
    private func makeManager() async throws -> MemoryManager {
        let manager = MemoryManager(testMode: true)
        try await manager.initialize()
        return manager
    }

    @MainActor
    func testContentTypeFilterExcludesMessages() async throws {
        let manager = try await makeManager()
        let conversationId = UUID()
        defer { try? manager.deleteConversationDatabase(conversationId: conversationId) }

        _ = try await manager.storeMemory(
            content: "cabbage and hamburger recipe for tonight dinner",
            conversationId: conversationId,
            contentType: .message
        )
        _ = try await manager.storeMemory(
            content: "cabbage and hamburger recipe for tonight dinner instructions and steps",
            conversationId: conversationId,
            contentType: .document,
            tags: ["rag", "document"]
        )

        let all = try await manager.retrieveRelevantMemories(
            for: "cabbage hamburger recipe",
            conversationId: conversationId,
            limit: 10,
            similarityThreshold: 0.0
        )
        XCTAssertEqual(all.count, 2, "Unfiltered retrieval should see both memories")

        let documentsOnly = try await manager.retrieveRelevantMemories(
            for: "cabbage hamburger recipe",
            conversationId: conversationId,
            limit: 10,
            similarityThreshold: 0.0,
            contentTypes: [.document]
        )
        XCTAssertEqual(documentsOnly.count, 1, "Filtered retrieval should exclude the chat message")
        XCTAssertEqual(documentsOnly.first?.contentType, .document)
        XCTAssertTrue(documentsOnly.first?.content.contains("instructions") == true)
    }

    @MainActor
    func testAccessCountIncrementedOnlyForReturnedMatches() async throws {
        let manager = try await makeManager()
        let conversationId = UUID()
        defer { try? manager.deleteConversationDatabase(conversationId: conversationId) }

        _ = try await manager.storeMemory(
            content: "sourdough starter feeding schedule exact match",
            conversationId: conversationId,
            contentType: .document
        )
        _ = try await manager.storeMemory(
            content: "unrelated note about bicycle maintenance",
            conversationId: conversationId,
            contentType: .document
        )

        let limited = try await manager.retrieveRelevantMemories(
            for: "sourdough starter feeding",
            conversationId: conversationId,
            limit: 1,
            similarityThreshold: 0.0
        )
        XCTAssertEqual(limited.count, 1)
        XCTAssertEqual(limited.first?.accessCount, 1)

        let stored = try await manager.getAllMemories(for: conversationId)
        let sourdough = stored.first { $0.content.contains("sourdough") }
        let bicycle = stored.first { $0.content.contains("bicycle") }
        XCTAssertEqual(sourdough?.accessCount, 1, "Returned memory should record one access")
        XCTAssertEqual(bicycle?.accessCount, 0, "Unreturned memory must not record an access")
    }
}
