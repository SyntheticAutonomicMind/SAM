// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import UserInterface
import SecurityFramework

/// Tests for the opt-in Keenable web search provider: availability needs both
/// the Preferences toggle and a key (Keychain or KEENABLE_API_KEY), and the
/// request/response mapping stays stable.
final class KeenableSearchProviderTests: XCTestCase {

    /// Keychain lookup stub so the tests do not depend on the login keychain.
    private func stored(_ key: String? = nil) -> @Sendable (SearchCredential) -> String? {
        { _ in key }
    }

    /// The Preferences toggle stub: on, so the key checks are what is being tested.
    private let enabled: @Sendable () -> Bool = { true }

    func testUnavailableWithoutKey() {
        XCTAssertFalse(KeenableSearchProvider(environment: [:], storedCredential: stored(), isEnabled: enabled).isAvailable)
        XCTAssertFalse(KeenableSearchProvider(environment: ["KEENABLE_API_KEY": "  \n"], storedCredential: stored(), isEnabled: enabled).isAvailable)
        XCTAssertFalse(KeenableSearchProvider(apiKey: "  \n", isEnabled: enabled).isAvailable)
    }

    func testUnavailableWhenToggleIsOffEvenWithAKey() {
        let off: @Sendable () -> Bool = { false }
        XCTAssertFalse(KeenableSearchProvider(environment: ["KEENABLE_API_KEY": "kn-test"],
                                              storedCredential: stored(), isEnabled: off).isAvailable)
        XCTAssertFalse(KeenableSearchProvider(environment: [:], storedCredential: stored("kn-stored"),
                                              isEnabled: off).isAvailable)
        /// Off is the default: no injected toggle, key present, still unavailable.
        XCTAssertFalse(KeenableSearchProvider(environment: ["KEENABLE_API_KEY": "kn-test"],
                                              storedCredential: stored("kn-stored")).isAvailable)
    }

    func testAvailableWithKey() {
        XCTAssertTrue(KeenableSearchProvider(environment: ["KEENABLE_API_KEY": "kn-test"], storedCredential: stored(), isEnabled: enabled).isAvailable)
    }

    func testStoredKeyIsUsedAndWinsOverEnvironment() {
        /// A key stored in Preferences (Keychain) makes the provider available
        /// with no environment variable at all.
        XCTAssertTrue(KeenableSearchProvider(environment: [:], storedCredential: stored("kn-stored"), isEnabled: enabled).isAvailable)
        /// Stored wins when both exist; an explicit override (tests) wins over both.
        XCTAssertTrue(KeenableSearchProvider(apiKey: "kn-explicit", environment: ["KEENABLE_API_KEY": "kn-env"],
                                             storedCredential: stored("kn-stored"), isEnabled: enabled).isAvailable)

        XCTAssertEqual(
            SearchCredential.resolve(nil, credential: .keenableAPIKey,
                                     stored: stored("kn-stored"), environment: ["KEENABLE_API_KEY": "kn-env"]),
            "kn-stored")
        XCTAssertEqual(
            SearchCredential.resolve(nil, credential: .keenableAPIKey,
                                     stored: stored(nil), environment: ["KEENABLE_API_KEY": "kn-env"]),
            "kn-env")
        XCTAssertEqual(
            SearchCredential.resolve("kn-explicit", credential: .keenableAPIKey,
                                     stored: stored("kn-stored"), environment: ["KEENABLE_API_KEY": "kn-env"]),
            "kn-explicit")
        XCTAssertEqual(
            SearchCredential.resolve(nil, credential: .keenableAPIKey, stored: stored(nil), environment: [:]),
            "")
    }

    func testSearchWithoutKeyThrowsBeforeAnyRequest() async {
        let provider = KeenableSearchProvider(environment: [:], storedCredential: stored(), isEnabled: enabled)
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
        XCTAssertEqual(json["snippet_max_length"] as? Int, KeenableSearchProvider.snippetMaxLength)
        XCTAssertEqual(json["disable_cards"] as? Bool, true)
        XCTAssertEqual(json["moderation"] as? String, "moderate", "defaults to the same .moderate level Google and Bing get")
    }

    func testModerationFollowsSafeSearch() throws {
        func moderation(_ level: SafeSearchLevel) throws -> Any? {
            let request = try KeenableSearchProvider.buildSearchRequest(
                query: "q", maxResults: 5, publishedAfter: nil, safeSearch: level, apiKey: "kn-test"
            )
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            return json["moderation"]
        }
        XCTAssertEqual(try moderation(.strict) as? String, "strict")
        XCTAssertEqual(try moderation(.moderate) as? String, "moderate")
        XCTAssertNil(try moderation(.off), "Keenable has no 'off' value; omitting the field means no moderation")
    }

    func testModerationOmittedForURLQuery() throws {
        /// Keenable returns 400 when moderation is sent with a query that is a URL
        /// it fetches as-is.
        func moderation(_ query: String) throws -> Any? {
            let request = try KeenableSearchProvider.buildSearchRequest(
                query: query, maxResults: 5, publishedAfter: nil, safeSearch: .moderate, apiKey: "kn-test"
            )
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            return json["moderation"]
        }
        XCTAssertNil(try moderation("https://example.com/article"), "URL queries are fetched, not moderated")
        XCTAssertNil(try moderation("  http://example.com  "))
        XCTAssertEqual(try moderation("example.com syntax") as? String, "moderate",
                       "a bare host is still an ordinary query")
    }

    func testIsURLQuery() {
        XCTAssertTrue(KeenableSearchProvider.isURLQuery("https://example.com/path?q=1"))
        XCTAssertTrue(KeenableSearchProvider.isURLQuery("http://example.com"))
        XCTAssertFalse(KeenableSearchProvider.isURLQuery("https://"))
        XCTAssertFalse(KeenableSearchProvider.isURLQuery("swift concurrency"))
        XCTAssertFalse(KeenableSearchProvider.isURLQuery("what is https://example.com"))
    }

    func testErrorSummary() {
        let data = Data("""
        {"error":"Rate limit exceeded","type":"rate_limit_error","code":"rate_limit_per_second",
         "message":"Too many requests: wait 1s.","retryable":true,"retry_after_seconds":1}
        """.utf8)
        XCTAssertEqual(
            KeenableSearchProvider.errorSummary(from: data),
            "rate_limit_per_second: Too many requests: wait 1s."
        )
        XCTAssertEqual(KeenableSearchProvider.errorSummary(from: Data("not json".utf8)), "")
        XCTAssertEqual(KeenableSearchProvider.errorSummary(from: Data("{}".utf8)), "")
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
          {"title":"Bad URL","url":"not a url"},
          {"title":"Script","url":"javascript:alert(1)"},
          {"title":"Local","url":"file:///etc/hosts"}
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

    func testParseNewsResultsUsesPublishedAt() throws {
        let data = Data("""
        {"results":[
          {"title":"Swift 6.2 Released","url":"https://www.swift.org/blog/swift-6.2-released","snippet":"S","published_at":"2025-09-15T10:00:00Z"},
          {"title":"Fractional","url":"https://www.swift.org/blog/fractional","snippet":"F","published_at":"2025-09-16T10:00:00.500Z"},
          {"title":"No date","url":"https://example.org/b","snippet":"T"}
        ]}
        """.utf8)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let news = try KeenableSearchProvider.parseNewsResults(data, now: now)
        XCTAssertEqual(news.count, 3)
        XCTAssertEqual(news[0].source, "swift.org")
        XCTAssertEqual(news[0].summary, "S")
        XCTAssertEqual(news[0].publishedAt, ISO8601DateFormatter().date(from: "2025-09-15T10:00:00Z"))
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        XCTAssertEqual(news[1].publishedAt, fractional.date(from: "2025-09-16T10:00:00.500Z"))
        XCTAssertEqual(news[2].publishedAt, now, "falls back to now when the date is unknown, like the Google provider")
    }

    func testNewsTimeRangeMapsToPublishedAfter() throws {
        XCTAssertEqual(KeenableSearchProvider.dateRestriction(for: .lastHour), .lastDay)
        XCTAssertEqual(KeenableSearchProvider.dateRestriction(for: .last24Hours), .lastDay)
        XCTAssertEqual(KeenableSearchProvider.dateRestriction(for: .last7Days), .lastWeek)
        XCTAssertEqual(KeenableSearchProvider.dateRestriction(for: .lastMonth), .lastMonth)
        XCTAssertEqual(KeenableSearchProvider.dateRestriction(for: .lastYear), .lastYear)

        /// The news path builds a SearchOptions with that restriction and sends it
        /// through the same request builder as a web search.
        let request = try KeenableSearchProvider.buildSearchRequest(
            query: "q", maxResults: 5,
            publishedAfter: KeenableSearchProvider.publishedAfter(
                for: KeenableSearchProvider.dateRestriction(for: .last7Days)),
            apiKey: "kn-test"
        )
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(json["published_after"] as? String, "7d")
    }

    func testSearchNewsWithoutKeyThrowsBeforeAnyRequest() async {
        let provider = KeenableSearchProvider(environment: [:], storedCredential: stored(), isEnabled: enabled)
        do {
            _ = try await provider.searchNews(query: "swift", options: NewsSearchOptions())
            XCTFail("expected invalidConfiguration")
        } catch WebResearchError.invalidConfiguration {
            // expected
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testParseResultsWithoutResultsKey() throws {
        let results = try KeenableSearchProvider.parseResults(Data("{}".utf8), searchEngine: "Keenable")
        XCTAssertTrue(results.isEmpty)
    }
}
