// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import XCTest
@testable import UserInterface

/// Tests for the SerpAPI search provider: option mapping and the
/// SerpAPI-result to SAM-result mapping.
final class SerpAPIWebSearchProviderTests: XCTestCase {

    private func serpResult(engine: SerpAPIService.SearchEngine, items: [SerpAPISearchResult.Item]) -> SerpAPISearchResult {
        SerpAPISearchResult(query: [:], engine: engine, items: items, rawJSON: [:])
    }

    // MARK: - Availability

    func testUnavailableWhenDisabled() async {
        let provider = SerpAPIWebSearchProvider(isEnabled: { false }, storedKey: { "key" })
        XCTAssertFalse(provider.isAvailable)
        do {
            _ = try await provider.search(query: "q", options: SearchOptions())
            XCTFail("expected invalidConfiguration")
        } catch WebResearchError.invalidConfiguration {
            // expected
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testUnavailableWithoutStoredKey() {
        XCTAssertFalse(SerpAPIWebSearchProvider(isEnabled: { true }, storedKey: { nil }).isAvailable)
        XCTAssertFalse(SerpAPIWebSearchProvider(isEnabled: { true }, storedKey: { "   " }).isAvailable)
    }

    func testAvailableWhenEnabledAndKeyStored() {
        XCTAssertTrue(SerpAPIWebSearchProvider(isEnabled: { true }, storedKey: { "key" }).isAvailable)
    }

    // MARK: - JSON parsing

    func testParseGoogleNewsResponse() throws {
        let data = Data("""
        {"news_results":[
          {"title":"A","link":"https://news.example.com/a","source":"Example News","snippet":"S","iso_date":"2026-12-18T09:30:00Z","thumbnail":"https://news.example.com/t.jpg"},
          {"title":"B","link":"https://news.example.com/b","source":{"name":"Object Source","icon":"x"},"date":"12/17/2026, 09:30 AM"},
          {"title":"C","link":"https://news.example.com/c"}
        ]}
        """.utf8)
        let items = try SerpAPIService().parseResponse(data: data, engine: .googleNews)
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items[0].source, "Example News")
        XCTAssertEqual(items[0].date, "2026-12-18T09:30:00Z")
        XCTAssertEqual(items[0].thumbnailURL, "https://news.example.com/t.jpg")
        XCTAssertEqual(items[1].source, "Object Source", "a source object falls back to its name")
        XCTAssertEqual(items[1].date, "12/17/2026, 09:30 AM")
        XCTAssertEqual(items[2].source, "Google News", "a missing source falls back to the engine name")
    }

    func testParseGoogleImagesResponse() throws {
        let data = Data("""
        {"images_results":[
          {"title":"Photo","link":"https://example.com/page","original":"https://example.com/full.jpg","thumbnail":"https://example.com/thumb.jpg","original_width":1200,"original_height":800},
          {"title":"No image","link":"https://example.com/page2"}
        ]}
        """.utf8)
        let items = try SerpAPIService().parseResponse(data: data, engine: .googleImages)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].imageURL, "https://example.com/full.jpg")
        XCTAssertEqual(items[0].thumbnailURL, "https://example.com/thumb.jpg")
        XCTAssertEqual(items[0].width, 1200)
        XCTAssertEqual(items[0].height, 800)
        XCTAssertNil(items[1].imageURL)
    }

    func testMarkdownRendersDateImageAndDimensions() {
        let result = serpResult(engine: .googleImages, items: [
            .init(title: "Photo", link: "https://example.com/page", source: "Google Images",
                  date: "2026-12-18", imageURL: "https://example.com/full.jpg",
                  thumbnailURL: "https://example.com/thumb.jpg", width: 1200, height: 800),
        ])
        let markdown = result.toMarkdown()
        XCTAssertTrue(markdown.contains("**Date:** 2026-12-18"))
        XCTAssertTrue(markdown.contains("**Image:** https://example.com/full.jpg"))
        XCTAssertTrue(markdown.contains("**Thumbnail:** https://example.com/thumb.jpg"))
        XCTAssertTrue(markdown.contains("**Dimensions:** 1200x800"))
    }

    // MARK: - Option mapping

    func testParametersMapOptions() {
        let defaults = SerpAPIWebSearchProvider.parameters(for: SearchOptions())
        XCTAssertEqual(defaults["safe"], "active")
        XCTAssertEqual(defaults["hl"], "en")
        XCTAssertNil(defaults["tbs"])

        let restricted = SerpAPIWebSearchProvider.parameters(
            for: SearchOptions(dateRestriction: .lastMonth, language: .french, safeSearch: .off))
        XCTAssertEqual(restricted["tbs"], "qdr:m")
        XCTAssertEqual(restricted["hl"], "fr")
        XCTAssertEqual(restricted["safe"], "off")
    }

    func testDateRestrictionMapping() {
        XCTAssertEqual(SerpAPIWebSearchProvider.tbs(for: .lastDay), "qdr:d")
        XCTAssertEqual(SerpAPIWebSearchProvider.tbs(for: .lastWeek), "qdr:w")
        XCTAssertEqual(SerpAPIWebSearchProvider.tbs(for: .lastMonth), "qdr:m")
        XCTAssertEqual(SerpAPIWebSearchProvider.tbs(for: .lastYear), "qdr:y")
    }

    func testTimeRangeRecencyMapping() {
        XCTAssertEqual(SerpAPIWebSearchProvider.recency(for: .lastHour), "qdr:h")
        XCTAssertEqual(SerpAPIWebSearchProvider.recency(for: .last24Hours), "qdr:d")
        XCTAssertEqual(SerpAPIWebSearchProvider.recency(for: .last7Days), "qdr:w")
        XCTAssertEqual(SerpAPIWebSearchProvider.recency(for: .lastMonth), "qdr:m")
        XCTAssertEqual(SerpAPIWebSearchProvider.recency(for: .lastYear), "qdr:y")
    }

    // MARK: - Result mapping

    func testSearchResultsMapItemsAndSkipBadURLs() {
        let result = serpResult(engine: .google, items: [
            .init(title: "Swift", link: "https://swift.org", snippet: "Language", source: "Google Search"),
            .init(title: "", link: "https://example.org/a", snippet: nil, source: "Google Search"),
            .init(title: "Bad", link: "not a url", source: "Google Search"),
            .init(title: "Local", link: "file:///etc/hosts", source: "Google Search"),
        ])
        let results = SerpAPIWebSearchProvider.searchResults(from: result, searchEngine: "SerpAPI")
        XCTAssertEqual(results.map(\.url.absoluteString), ["https://swift.org", "https://example.org/a"])
        XCTAssertEqual(results[0].title, "Swift")
        XCTAssertEqual(results[0].snippet, "Language")
        XCTAssertEqual(results[0].searchEngine, "SerpAPI")
        XCTAssertEqual(results[1].title, "https://example.org/a", "an empty title falls back to the URL")
        XCTAssertEqual(results[1].snippet, "")
    }

    func testNewsResultsReadDateAndSource() {
        let isoDate = "2026-12-18T09:30:00Z"
        let result = serpResult(engine: .googleNews, items: [
            .init(title: "Swift 6.2", link: "https://news.example.com/a", snippet: "S",
                  source: "Example News", date: isoDate, thumbnailURL: "https://news.example.com/thumb.jpg"),
            .init(title: "Local date", link: "https://news.example.com/b", source: "Example News",
                  date: "12/17/2026, 09:30 AM"),
            .init(title: "Undated", link: "https://news.example.com/c", source: "Unknown"),
        ])
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let news = SerpAPIWebSearchProvider.newsResults(from: result, now: now)
        XCTAssertEqual(news.count, 3)
        XCTAssertEqual(news[0].source, "Example News")
        XCTAssertEqual(news[0].publishedAt, ISO8601DateFormatter().date(from: isoDate))
        XCTAssertEqual(news[0].imageURL?.absoluteString, "https://news.example.com/thumb.jpg")
        XCTAssertNotEqual(news[1].publishedAt, now, "the localised date string is parsed")
        XCTAssertEqual(news[2].publishedAt, now, "an undated result falls back to now")
    }

    func testParseNewsDate() {
        XCTAssertEqual(SerpAPIWebSearchProvider.parseNewsDate("2026-12-18T09:30:00Z"),
                       ISO8601DateFormatter().date(from: "2026-12-18T09:30:00Z"))

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "M/d/yyyy, h:mm a"
        let expected = formatter.date(from: "12/18/2026, 9:30 AM")
        XCTAssertEqual(SerpAPIWebSearchProvider.parseNewsDate("12/18/2026, 9:30 AM"), expected)
        XCTAssertEqual(SerpAPIWebSearchProvider.parseNewsDate("12/18/2026, 9:30 AM, 2 hours ago"), expected)
        XCTAssertNil(SerpAPIWebSearchProvider.parseNewsDate("2 hours ago"))
    }

    func testImageResultsMapOriginalThumbnailAndSource() {
        let result = serpResult(engine: .googleImages, items: [
            .init(title: "Photo", link: "https://example.com/page", source: "Google Images",
                  imageURL: "https://example.com/full.jpg", thumbnailURL: "https://example.com/thumb.jpg",
                  width: 1200, height: 800),
            .init(title: "No image", link: "https://example.com/page2", source: "Google Images"),
        ])
        let images = SerpAPIWebSearchProvider.imageResults(from: result)
        XCTAssertEqual(images.count, 1)
        XCTAssertEqual(images[0].imageURL.absoluteString, "https://example.com/full.jpg")
        XCTAssertEqual(images[0].thumbnailURL.absoluteString, "https://example.com/thumb.jpg")
        XCTAssertEqual(images[0].sourceURL.absoluteString, "https://example.com/page")
        XCTAssertEqual(images[0].width, 1200)
        XCTAssertEqual(images[0].height, 800)
    }

    func testImageResultsUseOriginalWhenThumbnailMissing() {
        let result = serpResult(engine: .googleImages, items: [
            .init(title: "Photo", link: "https://example.com/page", source: "Google Images",
                  imageURL: "https://example.com/full.jpg", width: 100, height: 50),
        ])
        XCTAssertEqual(SerpAPIWebSearchProvider.imageResults(from: result)[0].thumbnailURL.absoluteString,
                       "https://example.com/full.jpg")
    }
}
