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
      {"url": "not a url", "title": "Dropped"},
      {"url": "file:///etc/hosts", "title": "Not a web link"}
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

    /// The provider's environment for a fake CLI: its path plus a PATH for the script's own commands.
    private func environment(_ path: String) -> [String: String] {
        return ["WEBROUTER_PATH": path, "PATH": "/usr/bin:/bin"]
    }

    /// The Preferences toggle stub: on, so the path checks are what is tested.
    private let enabled: @Sendable () -> Bool = { true }

    /// Provider wired for tests: toggle on, path from `WEBROUTER_PATH` in `environment`.
    private func provider(_ environment: [String: String], timeout: TimeInterval = 60.0) -> WebRouterSearchProvider {
        WebRouterSearchProvider(environment: environment, timeout: timeout, isEnabled: enabled)
    }

    /// The message of a `WebResearchError.invalidData`, or a failure if the error is anything else.
    private func invalidDataMessage(_ error: Error, file: StaticString = #filePath, line: UInt = #line) -> String {
        guard case WebResearchError.invalidData(let message) = error else {
            XCTFail("Expected invalidData, got \(error)", file: file, line: line)
            return ""
        }
        return message
    }

    // MARK: - Availability

    func testUnavailableWithoutPath() {
        XCTAssertFalse(provider([:]).isAvailable)
    }

    func testUnavailableWhenPathIsNotExecutable() throws {
        let path = scratch.appendingPathComponent("plain").path
        try "".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertFalse(provider(environment(path)).isAvailable)
    }

    func testUnavailableWhenPathIsADirectory() throws {
        /// Directories have the execute bit set, so isExecutableFile alone would
        /// accept one and fail at spawn time.
        let dir = scratch.appendingPathComponent("a-directory")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        XCTAssertFalse(provider(environment(dir.path)).isAvailable)
    }

    func testUnavailableWhenToggleIsOff() throws {
        let path = try fakeCLI("echo '{}'")
        let off: @Sendable () -> Bool = { false }
        XCTAssertFalse(WebRouterSearchProvider(environment: environment(path), isEnabled: off).isAvailable)
        /// Off is the default: no injected toggle, executable present, still unavailable.
        XCTAssertFalse(WebRouterSearchProvider(environment: environment(path)).isAvailable)
    }

    func testStoredPathWinsOverEnvironment() throws {
        let path = try fakeCLI("echo '{}'")
        /// A path in Preferences takes precedence over WEBROUTER_PATH.
        let fromStored = WebRouterSearchProvider(environment: [:], storedPath: { path }, isEnabled: enabled)
        XCTAssertTrue(fromStored.isAvailable)
        let storedWins = WebRouterSearchProvider(environment: ["WEBROUTER_PATH": "/nonexistent"],
                                                 storedPath: { path }, isEnabled: enabled)
        XCTAssertTrue(storedWins.isAvailable)
        /// An empty stored value falls back to the environment variable.
        let fromEnvironment = WebRouterSearchProvider(environment: environment(path), storedPath: { "" }, isEnabled: enabled)
        XCTAssertTrue(fromEnvironment.isAvailable)
    }

    func testSearchThrowsWhenUnavailable() async {
        do {
            _ = try await provider([:]).search(query: "q", options: SearchOptions())
            XCTFail("Expected an error")
        } catch WebResearchError.invalidConfiguration {
        } catch {
            XCTFail("Expected invalidConfiguration, got \(error)")
        }
    }

    // MARK: - Arguments

    func testSearchArgumentsWithoutRecency() {
        XCTAssertEqual(
            WebRouterSearchProvider.searchArguments(query: "swift actors", maxResults: 5, recency: nil),
            ["search", "--max-results", "5", "--no-data-apis", "--", "swift actors"]
        )
    }

    func testSearchArgumentsKeepDashLeadingQueryAfterTerminator() {
        XCTAssertEqual(
            WebRouterSearchProvider.searchArguments(query: "-webkit-", maxResults: 5, recency: nil),
            ["search", "--max-results", "5", "--no-data-apis", "--", "-webkit-"]
        )
    }

    func testSearchArgumentsClampMaxResultsAndAddRecency() {
        XCTAssertEqual(
            WebRouterSearchProvider.searchArguments(query: "q", maxResults: 0, recency: "week"),
            ["search", "--max-results", "1", "--no-data-apis", "--recency", "week", "--", "q"]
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
        XCTAssertEqual(results[1].title, "https://example.org/b")
        XCTAssertEqual(results[1].relevanceScore, 0.5)
    }

    func testParseResultsScoresUnscoredResultsByRank() throws {
        let json = #"{"results": [{"url": "https://a.example/"}, {"url": "https://b.example/"}, {"url": "https://c.example/"}, {"url": "https://d.example/"}]}"#
        let results = try WebRouterSearchProvider.parseResults(Data(json.utf8), searchEngine: "WebRouter")
        XCTAssertEqual(results.map(\.relevanceScore), [1.0, 0.75, 0.5, 0.25])
    }

    func testParseNewsResultsReadsDateAndSource() throws {
        let results = try WebRouterSearchProvider.parseNewsResults(Data(sample.utf8))
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].source, "example.com")
        XCTAssertEqual(results[0].publishedAt, ISO8601DateFormatter().date(from: "2026-12-01T10:00:00Z"))
        XCTAssertLessThan(abs(results[1].publishedAt.timeIntervalSinceNow), 60)
    }

    func testParseNewsResultsReadsRFC1123Date() throws {
        let json = #"{"results": [{"url": "https://example.com/n", "title": "N", "published_date": "Thu, 12 Dec 2024 00:00:00 GMT"}]}"#
        let results = try WebRouterSearchProvider.parseNewsResults(Data(json.utf8))
        XCTAssertEqual(results.first?.publishedAt, ISO8601DateFormatter().date(from: "2024-12-12T00:00:00Z"))
    }

    func testChildEnvironmentKeepsOnlyForwardedVariables() {
        let child = WebRouterSearchProvider.childEnvironment(from: [
            "PATH": "/usr/bin", "TAVILY_API_KEY": "t", "WEBROUTER_PATH": "/x",
            "OPENAI_API_KEY": "o", "GITHUB_TOKEN": "g", "DEEPSEEK_API_KEY": "d",
            "WEB_ROUTER_REMOTE_ROUTER_API_KEY": "r"
        ])
        XCTAssertEqual(child, ["PATH": "/usr/bin", "TAVILY_API_KEY": "t", "WEBROUTER_PATH": "/x"])
    }

    func testParseRejectsUnexpectedOutput() {
        XCTAssertThrowsError(try WebRouterSearchProvider.parseResults(Data("oops".utf8), searchEngine: "WebRouter"))
    }

    // MARK: - Process

    func testSearchRunsCLIWithArguments() async throws {
        let log = scratch.appendingPathComponent("args").path
        let json = sample.replacingOccurrences(of: "\n", with: " ")
        let path = try fakeCLI("printf '%s\\n' \"$@\" > '\(log)'\ncat <<'EOF'\n\(json)\nEOF")
        let provider = provider(environment(path))

        let results = try await provider.search(
            query: "swift", options: SearchOptions(maxResults: 3, dateRestriction: .lastMonth))

        XCTAssertEqual(results.count, 2)
        let args = try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(args, ["search", "--max-results", "3", "--no-data-apis", "--recency", "month", "--", "swift"])
    }

    func testSearchThrowsOnNonZeroExit() async throws {
        let path = try fakeCLI("echo 'no backend answered' >&2\nexit 1")
        let provider = provider(environment(path))
        do {
            _ = try await provider.search(query: "q", options: SearchOptions())
            XCTFail("Expected an error")
        } catch {
            XCTAssertTrue(invalidDataMessage(error).contains("no backend answered"))
        }
    }

    func testSearchDrainsLargeStderr() async throws {
        /// More stderr than a pipe buffer holds, written before stdout: the CLI must not stall on it.
        let json = sample.replacingOccurrences(of: "\n", with: " ")
        let path = try fakeCLI("head -c 300000 /dev/zero | tr '\\0' x >&2\ncat <<'EOF'\n\(json)\nEOF")
        let provider = provider(environment(path), timeout: 10)
        let results = try await provider.search(query: "q", options: SearchOptions())
        XCTAssertEqual(results.count, 2)
    }

    func testSearchTimesOut() async throws {
        let path = try fakeCLI("exec sleep 5")
        let provider = provider(environment(path), timeout: 0.5)
        do {
            _ = try await provider.search(query: "q", options: SearchOptions())
            XCTFail("Expected an error")
        } catch {
            XCTAssertTrue(invalidDataMessage(error).contains("timed out"))
        }
    }

    func testTimeoutKillsACLIThatIgnoresSIGTERM() async throws {
        let path = try fakeCLI("trap '' TERM\nexec sleep 30")
        let provider = provider(environment(path), timeout: 0.5)
        let started = Date()
        do {
            _ = try await provider.search(query: "q", options: SearchOptions())
            XCTFail("Expected an error")
        } catch {
            XCTAssertTrue(invalidDataMessage(error).contains("timed out"))
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    func testSuccessfulExitIsNotReportedAsTimeout() async throws {
        /// The timer fires while the CLI is still shutting down: it traps SIGTERM,
        /// sleeps past the timeout, then prints its JSON and exits 0. The exit
        /// status must win over the timeout flag - the run succeeded.
        /// Timing: timeout 0.5s, child exits at ~1s, SIGKILL grace is 2s after
        /// the SIGTERM, so the child exits about 1.5s before it would be killed.
        let json = sample.replacingOccurrences(of: "\n", with: " ")
        let path = try fakeCLI("trap '' TERM\nsleep 1\ncat <<'EOF'\n\(json)\nEOF")
        let provider = provider(environment(path), timeout: 0.5)
        let results = try await provider.search(query: "q", options: SearchOptions())
        XCTAssertEqual(results.count, 2)
    }

    func testCancellingTheTaskStopsTheCLI() async throws {
        let path = try fakeCLI("exec sleep 5")
        let provider = provider(environment(path), timeout: 30)
        let started = Date()
        let task = Task { try await provider.search(query: "q", options: SearchOptions()).count }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    func testImageSearchReturnsEmpty() async throws {
        let path = try fakeCLI("exit 1")
        let provider = provider(environment(path))
        let images = try await provider.searchImages(query: "q", options: ImageSearchOptions())
        XCTAssertTrue(images.isEmpty)
    }
}
