// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import XCTest
@testable import MCPFramework
import Foundation

/// Regression tests for pagination bounds in MCP tools.
///
/// A tool parameter is untrusted input. Any offset/limit that reaches an
/// Array slice unvalidated can produce an invalid range (negative or
/// inverted) and trap the process with SIGTRAP. These tests pin the
/// clamping behaviour so the crash cannot come back.
final class PaginationBoundsTests: XCTestCase {

    var testDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        /// Use /private/tmp directly so paths returned by FileManager's
        /// enumerator match the root path used by FileSearchTool.
        testDirectory = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("PaginationBoundsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: testDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let testDirectory {
            try? FileManager.default.removeItem(at: testDirectory)
        }
        try super.tearDownWithError()
    }

    private func makeContext() -> MCPExecutionContext {
        return MCPExecutionContext(
            conversationId: UUID(),
            userId: "test",
            metadata: [:],
            toolCallId: "call-1",
            isExternalAPICall: false,
            isUserInitiated: true,
            workingDirectory: testDirectory.path,
            iterationController: nil,
            effectiveScopeId: nil
        )
    }

    private func writeFile(named name: String, lines: Int) throws -> URL {
        let url = testDirectory.appendingPathComponent(name)
        let content = (1...max(1, lines)).map { "line \($0)" }.joined(separator: "\n")
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func decodeJSON(_ content: String) throws -> [String: Any] {
        let data = try XCTUnwrap(content.data(using: .utf8))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - read_file

    func testReadFileOffsetPastEndReturnsEmptyResult() async throws {
        let file = try writeFile(named: "short.txt", lines: 5)

        let tool = ReadFileTool()
        let result = await tool.execute(
            parameters: ["filePath": file.path, "offset": 999, "limit": 100],
            context: makeContext()
        )

        XCTAssertTrue(result.success, "read_file with an offset past EOF must not crash")
        let json = try decodeJSON(result.output.content)
        XCTAssertEqual(json["returnedLines"] as? Int, 0)
        XCTAssertEqual(json["content"] as? String, "")
        XCTAssertEqual(json["totalLines"] as? Int, 5)
    }

    func testReadFileExtremeLimitDoesNotOverflow() async throws {
        let file = try writeFile(named: "five.txt", lines: 5)

        let tool = ReadFileTool()
        let result = await tool.execute(
            parameters: ["filePath": file.path, "offset": 1, "limit": Int.max],
            context: makeContext()
        )

        XCTAssertTrue(result.success)
        let json = try decodeJSON(result.output.content)
        XCTAssertEqual(json["returnedLines"] as? Int, 5)
    }

    func testReadFileNegativeOffsetTreatedAsStart() async throws {
        let file = try writeFile(named: "neg.txt", lines: 3)

        let tool = ReadFileTool()
        let result = await tool.execute(
            parameters: ["filePath": file.path, "offset": Int.min, "limit": 10],
            context: makeContext()
        )

        XCTAssertTrue(result.success)
        let json = try decodeJSON(result.output.content)
        XCTAssertEqual(json["returnedLines"] as? Int, 3)
    }

    // MARK: - file_search

    func testFileSearchNegativeOffsetDoesNotCrash() async throws {
        _ = try writeFile(named: "a.txt", lines: 1)
        _ = try writeFile(named: "b.txt", lines: 1)
        _ = try writeFile(named: "c.txt", lines: 1)

        let tool = FileSearchTool()
        let result = await tool.execute(
            parameters: ["query": "*.txt", "rootPath": testDirectory.path, "offset": -5, "limit": 10],
            context: makeContext()
        )

        XCTAssertTrue(result.success, "file_search with a negative offset must not crash")
        let json = try decodeJSON(result.output.content)
        XCTAssertEqual(json["totalCount"] as? Int, 3)
        XCTAssertEqual(json["count"] as? Int, 3, "Negative offset clamps to the start of the list")
    }

    func testFileSearchNegativeLimitReturnsNoFiles() async throws {
        _ = try writeFile(named: "a.txt", lines: 1)
        _ = try writeFile(named: "b.txt", lines: 1)

        let tool = FileSearchTool()
        let result = await tool.execute(
            parameters: ["query": "*.txt", "rootPath": testDirectory.path, "offset": 0, "limit": -10],
            context: makeContext()
        )

        XCTAssertTrue(result.success)
        let json = try decodeJSON(result.output.content)
        XCTAssertEqual(json["count"] as? Int, 0)
    }

    // MARK: - list_dir

    func testListDirExtremeOffsetDoesNotOverflow() async throws {
        _ = try writeFile(named: "a.txt", lines: 1)
        _ = try writeFile(named: "b.txt", lines: 1)

        let tool = ListDirTool()
        let result = await tool.execute(
            parameters: ["path": testDirectory.path, "offset": Int.max, "limit": 100],
            context: makeContext()
        )

        XCTAssertTrue(result.success, "list_dir with an extreme offset must not overflow")
        let json = try decodeJSON(result.output.content)
        XCTAssertEqual(json["count"] as? Int, 0)
        XCTAssertEqual(json["hasMore"] as? Bool, false)
    }
}
