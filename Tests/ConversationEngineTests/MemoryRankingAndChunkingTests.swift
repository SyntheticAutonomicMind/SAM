// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import XCTest
@testable import ConversationEngine

/// Guards the retrieval-signal behavior that used to leave neither
/// auto-retrieval nor research synthesis with anything to work with:
/// chunks were large enough for boilerplate to drown the topic, and the
/// keyword boost was a Jaccard ratio over every word in the chunk, which
/// rounded to zero in practice.
final class MemoryRankingAndChunkingTests: XCTestCase {

    // MARK: - Chunk size

    func testTextChunksStayInsideTheEmbeddingWindow() async throws {
        let sentence = "Taco pie is made with ground beef, salsa, beans, and crushed tortilla chips. "
        let document = RAGDocument(
            title: "Taco Pie",
            content: String(repeating: sentence, count: 80),
            type: .text
        )

        let chunks = try await DocumentChunker().chunkDocument(document)

        XCTAssertGreaterThan(chunks.count, 1, "A 5k-char document must be split")
        for chunk in chunks {
            XCTAssertLessThanOrEqual(
                chunk.content.count,
                1200,
                "Chunks must stay close to the 800-char target so the sentence embedding is not diluted"
            )
        }
    }

    @MainActor
    func testPageBackedIngestionStaysInsideTheEmbeddingWindow() async throws {
        let sentence = "Preheat the oven to 350 degrees and press the crescent dough into the pan. "
        let pageText = String(repeating: sentence, count: 60)

        let manager = MemoryManager(testMode: true)
        try await manager.initialize()
        let rag = VectorRAGService(memoryManager: manager)
        try await rag.initialize()

        let conversationId = UUID()
        defer { try? manager.deleteConversationDatabase(conversationId: conversationId) }

        let result = try await rag.ingestDocument(
            RAGDocument(
                title: "Taco Pie",
                content: pageText,
                type: .pdf,
                conversationId: conversationId,
                pages: [PageContent(pageNumber: 1, text: pageText)]
            )
        )
        XCTAssertGreaterThan(result.chunksCreated, 1, "A multi-thousand-char page must be split")

        let stored = try await manager.getAllMemories(for: conversationId)
        XCTAssertFalse(stored.isEmpty)
        for memory in stored {
            XCTAssertLessThanOrEqual(
                memory.content.count,
                1200,
                "Page chunks must stay close to the 800-char target"
            )
        }
    }

    // MARK: - Ranking

    @MainActor
    func testTermOverlapRanksExactMatchAboveUnrelatedMemory() async throws {
        let manager = MemoryManager(testMode: true)
        try await manager.initialize()
        let conversationId = UUID()
        defer { try? manager.deleteConversationDatabase(conversationId: conversationId) }

        _ = try await manager.storeMemory(
            content: "bicycle derailleur maintenance and chain lubrication",
            conversationId: conversationId,
            contentType: .document
        )
        _ = try await manager.storeMemory(
            content: "sourdough starter feeding schedule and hydration ratio",
            conversationId: conversationId,
            contentType: .document
        )

        let results = try await manager.retrieveRelevantMemories(
            for: "sourdough starter feeding schedule",
            conversationId: conversationId,
            limit: 1,
            similarityThreshold: 0.0,
            contentTypes: [.document]
        )

        XCTAssertEqual(results.count, 1)
        XCTAssertTrue(
            results.first?.content.contains("sourdough") == true,
            "The memory that shares the query's content words must rank first"
        )
    }
}
