// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import XCTest
@testable import MCPFramework
import Foundation

/// Regression tests for tool parameters that end up in `prefix(_:)`,
/// closed ranges, or date arithmetic.
///
/// `Collection.prefix(_:)` traps on a negative count and `0..<n` traps
/// when `n` is negative. Tool parameters are untrusted input, so every
/// such value is clamped at the tool boundary.
final class UntrustedLimitBoundsTests: XCTestCase {

    private func makeContext() -> MCPExecutionContext {
        MCPExecutionContext(
            conversationId: UUID(),
            userId: "test",
            metadata: [:],
            toolCallId: "call-1",
            isExternalAPICall: false,
            isUserInitiated: true,
            workingDirectory: "/private/tmp",
            iterationController: nil,
            effectiveScopeId: nil
        )
    }

    // MARK: - memory_operations

    @MainActor
    func testMemorySearchNegativeLimitIsClamped() async throws {
        let manager = RecordingMemoryManager()
        let tool = MemoryOperationsTool()
        tool.setMemoryManager(manager)

        let result = await tool.execute(
            parameters: [
                "operation": "search_memory",
                "query": "anything",
                "limit": -5
            ],
            context: makeContext()
        )

        XCTAssertTrue(result.success, "search_memory with a negative limit must not crash")
        XCTAssertEqual(manager.lastSearchLimit, 0, "Negative limit is clamped to zero before slicing")
    }

    func testMemorySearchDefaultLimitRemainsTen() async throws {
        let manager = RecordingMemoryManager()
        let tool = MemoryOperationsTool()
        tool.setMemoryManager(manager)

        let result = await tool.execute(
            parameters: [
                "operation": "search_memory",
                "query": "anything"
            ],
            context: makeContext()
        )

        XCTAssertTrue(result.success)
        XCTAssertEqual(manager.lastSearchLimit, 10)
    }

    // MARK: - spotlight

    func testSpotlightNegativeMaxResultsIsClamped() {
        XCTAssertEqual(SpotlightTool.clampMaxResults(-1), 0)
        XCTAssertEqual(SpotlightTool.clampMaxResults(Int.min), 0)
        XCTAssertEqual(SpotlightTool.clampMaxResults(0), 0)
        XCTAssertEqual(SpotlightTool.clampMaxResults(5), 5)
        XCTAssertEqual(SpotlightTool.clampMaxResults(nil), 25)
    }
}

// MARK: - Test Doubles

private final class RecordingMemoryManager: MemoryManagerProtocol, @unchecked Sendable {
    /// Written once by `searchMemories` and read once after the awaited
    /// call in a single-threaded test, so no lock is needed.
    nonisolated(unsafe) private(set) var lastSearchLimit: Int?

    func searchMemories(
        query: String,
        limit: Int,
        similarityThreshold: Double?,
        conversationId: UUID?
    ) async throws -> [MemoryEntry] {
        lastSearchLimit = limit
        return []
    }

    @MainActor
    func storeMemory(
        content: String,
        contentType: MemoryContentType,
        context: String,
        conversationId: String?,
        tags: [String]
    ) async throws -> UUID {
        UUID()
    }

    func getMemoryStatistics() async throws -> MemoryStatistics {
        StubMemoryStatistics()
    }

    func getConversationMemories(conversationId: String, limit: Int) async throws -> [MemoryEntry] {
        []
    }

    func getRecentMemories(limit: Int) async throws -> [MemoryEntry] {
        []
    }
}

private struct StubMemoryStatistics: MemoryStatistics {
    let totalMemories = 0
    let interactionCount = 0
    let factCount = 0
    let preferenceCount = 0
    let taskCount = 0
    let documentCount = 0
    let recentMemories = 0
    let averageImportance = 0.0
}
