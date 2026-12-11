// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import UserInterface

/// Tests for the opt-in Keenable web search provider: availability is driven
/// only by KEENABLE_API_KEY, and the request/response mapping stays stable.
final class KeenableSearchProviderTests: XCTestCase {

    func testUnavailableWithoutKey() {
        XCTAssertFalse(KeenableSearchProvider(environment: [:]).isAvailable)
        XCTAssertFalse(KeenableSearchProvider(environment: ["KEENABLE_API_KEY": "  \n"]).isAvailable)
    }

    func testAvailableWithKey() {
        XCTAssertTrue(KeenableSearchProvider(environment: ["KEENABLE_API_KEY": "kn-test"]).isAvailable)
    }

    func testSearchWithoutKeyThrowsBeforeAnyRequest() async {
        let provider = KeenableSearchProvider(environment: [:])
        do {
            _ = try await provider.search(query: "swift", options: SearchOptions())
            XCTFail("expected invalidConfiguration")
        } catch WebResearchError.invalidConfiguration {
            // expected
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testBuildSearchRequest() throws {
        let request = try KeenableSearchProvider.buildSearchRequest(
            query: "swift concurrency", maxResults: 200, publishedAfter: "7d", apiKey: "kn-test"
        )
        XCTAssertEqual(request.url?.absoluteString, "https://api.keenable.ai/v1/search")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-API-Key"), "kn-test")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")

        let body = try XCTUnwrap(request.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["query"] as? String, "swift concurrency")
        XCTAssertEqual(json["max_results"] as? Int, 50, "max_results is clamped to the API limit")
        XCTAssertEqual(json["published_after"] as? String, "7d")
    }

    func testBuildSearchRequestOmitsPublishedAfterWhenUnrestricted() throws {
        let request = try KeenableSearchProvider.buildSearchRequest(
            query: "q", maxResults: 0, publishedAfter: nil, apiKey: "kn-test"
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertNil(json["published_after"])
        XCTAssertEqual(json["max_results"] as? Int, 1)
    }

    func testPublishedAfterMapping() {
        XCTAssertEqual(KeenableSearchProvider.publishedAfter(for: .lastDay), "1d")
        XCTAssertEqual(KeenableSearchProvider.publishedAfter(for: .lastWeek), "7d")
        XCTAssertEqual(KeenableSearchProvider.publishedAfter(for: .lastMonth), "1mo")
        XCTAssertEqual(KeenableSearchProvider.publishedAfter(for: .lastYear), "365d")
    }

    func testParseResults() throws {
        let data = Data("""
        {"query":"q","mode":"pro","results":[
          {"title":"Concurrency","url":"https://docs.swift.org/concurrency","description":"","snippet":"Swift has built-in support"},
          {"title":"","url":"https://example.org/a","description":"Fallback description"},
          {"title":"No URL"},
          {"title":"Bad URL","url":"not a url"}
        ]}
        """.utf8)
        let results = try KeenableSearchProvider.parseResults(data, searchEngine: "Keenable")
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].title, "Concurrency")
        XCTAssertEqual(results[0].url.absoluteString, "https://docs.swift.org/concurrency")
        XCTAssertEqual(results[0].snippet, "Swift has built-in support")
        XCTAssertEqual(results[0].searchEngine, "Keenable")
        XCTAssertEqual(results[1].title, "https://example.org/a", "empty title falls back to the URL")
        XCTAssertEqual(results[1].snippet, "Fallback description")
    }

    func testParseResultsWithoutResultsKey() throws {
        let results = try KeenableSearchProvider.parseResults(Data("{}".utf8), searchEngine: "Keenable")
        XCTAssertTrue(results.isEmpty)
    }
}
