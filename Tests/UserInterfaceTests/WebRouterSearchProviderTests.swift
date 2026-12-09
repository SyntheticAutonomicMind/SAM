// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import UserInterface

/// Tests for the opt-in WebRouter search provider. No network: the CLI is
/// replaced by a small script that prints a canned response.
final class WebRouterSearchProviderTests: XCTestCase {

    private let sample = """
    {"provider": "example", "query": "swift", "results": [
      {"url": "https://www.example.com/a", "title": "A", "description": "First", "score": 0.9,
       "published_date": "2026-12-01T10:00:00Z"},
      {"url": "https://example.org/b", "title": "", "description": "Second"},
      {"url": "not a url", "title": "Dropped"}
    ]}
    """

    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("webrouter-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    /// Writes an executable script standing in for the `webrouter` CLI.
    private func fakeCLI(_ body: String) throws -> String {
        let url = scratch.appendingPathComponent("webrouter")
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    // MARK: - Availability

    func testUnavailableWithoutPath() {
        XCTAssertFalse(WebRouterSearchProvider(environment: [:]).isAvailable)
    }

    func testUnavailableWhenPathIsNotExecutable() throws {
        let path = scratch.appendingPathComponent("plain").path
        try "".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertFalse(WebRouterSearchProvider(environment: ["WEBROUTER_PATH": path]).isAvailable)
    }

    func testSearchThrowsWhenUnavailable() async {
        do {
            _ = try await WebRouterSearchProvider(environment: [:]).search(query: "q", options: SearchOptions())
            XCTFail("Expected an error")
        } catch {}
    }

    // MARK: - Arguments

    func testSearchArgumentsWithoutRecency() {
        XCTAssertEqual(
            WebRouterSearchProvider.searchArguments(query: "swift actors", maxResults: 5, recency: nil),
            ["search", "swift actors", "--max-results", "5"]
        )
    }

    func testSearchArgumentsClampMaxResultsAndAddRecency() {
        XCTAssertEqual(
            WebRouterSearchProvider.searchArguments(query: "q", maxResults: 0, recency: "week"),
            ["search", "q", "--max-results", "1", "--recency", "week"]
        )
    }

    func testRecencyMapping() {
        XCTAssertEqual(WebRouterSearchProvider.recency(for: DateRestriction.lastDay), "day")
        XCTAssertEqual(WebRouterSearchProvider.recency(for: DateRestriction.lastYear), "year")
        XCTAssertEqual(WebRouterSearchProvider.recency(for: TimeRange.lastHour), "day")
        XCTAssertEqual(WebRouterSearchProvider.recency(for: TimeRange.last7Days), "week")
        XCTAssertEqual(WebRouterSearchProvider.recency(for: TimeRange.lastMonth), "month")
    }

    // MARK: - Parsing

    func testParseResultsMapsFieldsAndSkipsBadURLs() throws {
        let results = try WebRouterSearchProvider.parseResults(Data(sample.utf8), searchEngine: "WebRouter")
        XCTAssertEqual(results.map(\.url.absoluteString), ["https://www.example.com/a", "https://example.org/b"])
        XCTAssertEqual(results[0].title, "A")
        XCTAssertEqual(results[0].snippet, "First")
        XCTAssertEqual(results[0].relevanceScore, 0.9)
        XCTAssertEqual(results[0].searchEngine, "WebRouter")
        XCTAssertEqual(results[1].relevanceScore, 1.0)
    }

    func testParseNewsResultsReadsDateAndSource() throws {
        let results = try WebRouterSearchProvider.parseNewsResults(Data(sample.utf8))
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].source, "example.com")
        XCTAssertEqual(results[0].publishedAt, ISO8601DateFormatter().date(from: "2026-12-01T10:00:00Z"))
    }

    func testParseRejectsUnexpectedOutput() {
        XCTAssertThrowsError(try WebRouterSearchProvider.parseResults(Data("oops".utf8), searchEngine: "WebRouter"))
    }

    // MARK: - Process

    func testSearchRunsCLIWithArguments() async throws {
        let log = scratch.appendingPathComponent("args").path
        let json = sample.replacingOccurrences(of: "\n", with: " ")
        let path = try fakeCLI("printf '%s\\n' \"$@\" > '\(log)'\ncat <<'EOF'\n\(json)\nEOF")
        let provider = WebRouterSearchProvider(environment: ["WEBROUTER_PATH": path])

        let results = try await provider.search(
            query: "swift", options: SearchOptions(maxResults: 3, dateRestriction: .lastMonth))

        XCTAssertEqual(results.count, 2)
        let args = try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(args, ["search", "swift", "--max-results", "3", "--recency", "month"])
    }

    func testSearchThrowsOnNonZeroExit() async throws {
        let path = try fakeCLI("echo 'no backend answered' >&2\nexit 1")
        let provider = WebRouterSearchProvider(environment: ["WEBROUTER_PATH": path])
        do {
            _ = try await provider.search(query: "q", options: SearchOptions())
            XCTFail("Expected an error")
        } catch {
            XCTAssertTrue("\(error)".contains("no backend answered"))
        }
    }

    func testSearchTimesOut() async throws {
        let path = try fakeCLI("exec sleep 5")
        let provider = WebRouterSearchProvider(environment: ["WEBROUTER_PATH": path], timeout: 0.5)
        do {
            _ = try await provider.search(query: "q", options: SearchOptions())
            XCTFail("Expected an error")
        } catch {}
    }

    func testImageSearchReturnsEmpty() async throws {
        let path = try fakeCLI("exit 1")
        let provider = WebRouterSearchProvider(environment: ["WEBROUTER_PATH": path])
        let images = try await provider.searchImages(query: "q", options: ImageSearchOptions())
        XCTAssertTrue(images.isEmpty)
    }
}
