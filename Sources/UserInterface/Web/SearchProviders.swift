// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import Foundation
import Logging
import SecurityFramework

// MARK: - SerpAPI Search Provider

/// Web search through SerpAPI (https://serpapi.com) - the recommended paid
/// provider, and the replacement path for the Google Custom Search JSON API
/// that shuts down on 1 January 2027.
///
/// Registered first in WebResearchService, so `web_search` and `research` use it
/// whenever SerpAPI is enabled in Preferences and a key is stored in the
/// Keychain. Off otherwise. Uses the Google engine for web results, Google News
/// for news and Google Images for images.
///
/// `safeSearch` maps to Google's `safe`, `language` to `hl`, and
/// `dateRestriction` / `timeRange` to `tbs=qdr:...`.
final class SerpAPIWebSearchProvider: SearchProvider, @unchecked Sendable {
    public let name = "SerpAPI"

    private let logger = Logger(label: "com.sam.web.SerpAPISearch")
    private let service = SerpAPIService()
    private let isAvailableOverride: Bool?
    private let storedKey: @Sendable () -> String?

    /// Enabled in Preferences (`serpAPIEnabled`) and a key is in the Keychain.
    public var isAvailable: Bool {
        if let isAvailableOverride { return isAvailableOverride }
        guard service.isEnabled() else { return false }
        let key = (storedKey() ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !key.isEmpty
    }

    /// - Parameters:
    ///   - enabled: replaces the Preferences toggle and key check (tests).
    ///   - storedKey: Keychain lookup for the SerpAPI key; injectable for tests.
    public init(
        enabled: Bool? = nil,
        storedKey: @escaping @Sendable () -> String? = { CredentialStore.storedSerpAPIKeySynchronously() }
    ) {
        self.isAvailableOverride = enabled
        self.storedKey = storedKey
    }

    public func search(query: String, options: SearchOptions) async throws -> [SearchResult] {
        logger.debug("Performing SerpAPI Google search for: '\(query)'")
        let result = try await perform(query: query, engine: .google,
                                       numResults: options.maxResults,
                                       parameters: Self.parameters(for: options))
        let results = Self.searchResults(from: result, searchEngine: name)
        logger.debug("SerpAPI search returned \(results.count) results for: '\(query)'")
        return results
    }

    public func searchNews(query: String, options: NewsSearchOptions) async throws -> [NewsResult] {
        logger.debug("Performing SerpAPI Google News search for: '\(query)'")
        let result = try await perform(query: query, engine: .googleNews,
                                       numResults: options.maxResults,
                                       parameters: ["tbs": Self.recency(for: options.timeRange)])
        return Self.newsResults(from: result)
    }

    public func searchImages(query: String, options: ImageSearchOptions) async throws -> [ImageResult] {
        logger.debug("Performing SerpAPI Google Images search for: '\(query)'")
        let result = try await perform(query: query, engine: .googleImages,
                                       numResults: options.maxResults,
                                       parameters: ["safe": options.safeSearch == .off ? "off" : "active"])
        return Self.imageResults(from: result)
    }

    private func perform(
        query: String,
        engine: SerpAPIService.SearchEngine,
        numResults: Int,
        parameters: [String: String]
    ) async throws -> SerpAPISearchResult {
        guard isAvailable else {
            throw WebResearchError.invalidConfiguration("SerpAPI not enabled (enable it in Preferences > SerpAPI and add your API key)")
        }
        do {
            return try await service.search(query: query, engine: engine,
                                            numResults: numResults, parameters: parameters)
        } catch let error as SerpAPIError {
            throw WebResearchError.invalidConfiguration(error.errorDescription ?? "SerpAPI request failed")
        }
    }

    // MARK: - Option mapping (static for testing)

    static func parameters(for options: SearchOptions) -> [String: String] {
        var parameters = ["safe": options.safeSearch == .off ? "off" : "active",
                          "hl": options.language.rawValue]
        if let restriction = options.dateRestriction {
            parameters["tbs"] = tbs(for: restriction)
        }
        return parameters
    }

    /// Google's "results within the last ..." filter.
    static func tbs(for restriction: DateRestriction) -> String {
        switch restriction {
        case .lastDay: return "qdr:d"
        case .lastWeek: return "qdr:w"
        case .lastMonth: return "qdr:m"
        case .lastYear: return "qdr:y"
        }
    }

    static func recency(for timeRange: TimeRange) -> String {
        switch timeRange {
        case .lastHour: return "qdr:h"
        case .last24Hours: return "qdr:d"
        case .last7Days: return "qdr:w"
        case .lastMonth: return "qdr:m"
        case .lastYear: return "qdr:y"
        }
    }

    // MARK: - Result mapping (static for testing)

    static func searchResults(from result: SerpAPISearchResult, searchEngine: String) -> [SearchResult] {
        result.items.compactMap { item in
            guard let url = webURL(item.link) else { return nil }
            return SearchResult(
                title: item.title.isEmpty ? item.link : item.title,
                url: url,
                snippet: item.snippet ?? "",
                relevanceScore: 1.0,
                searchEngine: searchEngine
            )
        }
    }

    static func newsResults(from result: SerpAPISearchResult, now: Date = Date()) -> [NewsResult] {
        result.items.compactMap { item in
            guard let url = webURL(item.link) else { return nil }
            return NewsResult(
                title: item.title.isEmpty ? item.link : item.title,
                url: url,
                summary: item.snippet,
                source: item.source,
                publishedAt: item.date.flatMap(parseNewsDate) ?? now,
                imageURL: item.thumbnailURL.flatMap(webURL),
                relevanceScore: 1.0
            )
        }
    }

    static func imageResults(from result: SerpAPISearchResult) -> [ImageResult] {
        result.items.compactMap { item in
            guard let imageURL = item.imageURL.flatMap(webURL),
                  let sourceURL = webURL(item.link) else { return nil }
            return ImageResult(
                title: item.title,
                imageURL: imageURL,
                thumbnailURL: item.thumbnailURL.flatMap(webURL) ?? imageURL,
                sourceURL: sourceURL,
                width: item.width ?? 0,
                height: item.height ?? 0
            )
        }
    }

    private static func webURL(_ text: String) -> URL? {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    /// Google News returns `iso_date` when it has one and a localised `date`
    /// such as `12/18/2026, 09:30 AM` otherwise; an unreadable value falls back
    /// to `now` in the caller, like the other providers.
    static func parseNewsDate(_ text: String) -> Date? {
        if let date = ISO8601DateFormatter().date(from: text) { return date }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "M/d/yyyy, h:mm a"
        if let date = formatter.date(from: text) { return date }
        /// The engine sometimes appends a relative phrase: "12/18/2026, 09:30 AM, 2 hours ago".
        let head = text.components(separatedBy: ", ").prefix(2).joined(separator: ", ")
        return formatter.date(from: head)
    }
}

// MARK: - Google Search Provider

/// Google Custom Search API implementation Requires API key and Custom Search Engine ID configuration.
///
/// Google closed the Custom Search JSON API to new customers and existing customers
/// have until 1 January 2027 to transition
/// (https://developers.google.com/custom-search/v1/overview). SerpAPI is the
/// recommended replacement, Bing is the other keyed option, and DuckDuckGo,
/// Keenable and WebRouter cover keyless search. This provider stays until the
/// endpoint stops answering.
final class GoogleSearchProvider: SearchProvider, @unchecked Sendable {
    public let name = "Google"

    private let logger = Logger(label: "com.sam.web.GoogleSearch")
    private let apiKeyOverride: String?
    private let searchEngineIDOverride: String?
    private let environment: [String: String]
    private let storedCredential: @Sendable (SearchCredential) -> String?
    private let baseURL = "https://www.googleapis.com/customsearch/v1"

    /// Resolved on each call, so a key stored in Preferences takes effect
    /// without restarting SAM. Explicit value (tests) > Keychain > environment.
    private var apiKey: String {
        SearchCredential.resolve(apiKeyOverride, credential: .googleAPIKey,
                                 stored: storedCredential, environment: environment)
    }
    private var searchEngineId: String {
        SearchCredential.resolve(searchEngineIDOverride, credential: .googleSearchEngineID,
                                 stored: storedCredential, environment: environment)
    }

    /// Use ephemeral URLSession to prevent keychain prompts.
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30.0
        config.timeoutIntervalForResource = 60.0
        config.urlCredentialStorage = nil
        return URLSession(configuration: config)
    }()

    public var isAvailable: Bool {
        return !apiKey.isEmpty && !searchEngineId.isEmpty
    }

    /// - Parameters:
    ///   - apiKey: explicit key (tests); nil reads the Keychain, then `GOOGLE_SEARCH_API_KEY`.
    ///   - searchEngineID: explicit Programmable Search engine ID; nil reads the Keychain, then `GOOGLE_SEARCH_ENGINE_ID`.
    ///   - environment: fallback source for the environment variables; injectable for tests.
    ///   - storedCredential: Keychain lookup; injectable so tests do not depend on the login keychain.
    public init(
        apiKey: String? = nil,
        searchEngineID: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        storedCredential: @escaping @Sendable (SearchCredential) -> String? = { $0.storedValue() }
    ) {
        self.apiKeyOverride = apiKey
        self.searchEngineIDOverride = searchEngineID
        self.environment = environment
        self.storedCredential = storedCredential

        if !isAvailable {
            logger.warning("Google Search not available - missing API credentials")
        } else {
            logger.warning("Google Custom Search JSON API shuts down on 1 January 2027 - move to SerpAPI (Preferences > SerpAPI) or Bing before then")
        }
    }

    public func search(query: String, options: SearchOptions) async throws -> [SearchResult] {
        guard isAvailable else {
            throw WebResearchError.invalidConfiguration("Google Search API credentials not configured")
        }

        logger.debug("Performing Google search for: '\(query)'")

        let url = try buildSearchURL(query: query, options: options)
        let response = try await performHTTPRequest(url: url)
        let results = try parseGoogleResults(response, searchEngine: name)

        logger.debug("Google search returned \(results.count) results for: '\(query)'")
        return results
    }

    public func searchNews(query: String, options: NewsSearchOptions) async throws -> [NewsResult] {
        guard isAvailable else {
            throw WebResearchError.invalidConfiguration("Google Search API credentials not configured")
        }

        logger.debug("Performing Google news search for: '\(query)'")

        /// Use Google News site restriction for news-specific results.
        let newsQuery = "site:news.google.com OR site:reuters.com OR site:bbc.com \(query)"
        let searchOptions = SearchOptions(
            maxResults: options.maxResults,
            dateRestriction: convertTimeRangeToDateRestriction(options.timeRange),
            language: options.language,
            safeSearch: .moderate
        )

        let searchResults = try await search(query: newsQuery, options: searchOptions)
        return convertSearchResultsToNews(searchResults)
    }

    public func searchImages(query: String, options: ImageSearchOptions) async throws -> [ImageResult] {
        guard isAvailable else {
            throw WebResearchError.invalidConfiguration("Google Search API credentials not configured")
        }

        logger.debug("Performing Google image search for: '\(query)'")

        let url = try buildImageSearchURL(query: query, options: options)
        let response = try await performHTTPRequest(url: url)
        let results = try parseGoogleImageResults(response)

        logger.debug("Google image search returned \(results.count) results for: '\(query)'")
        return results
    }

    // MARK: - Helper Methods

    private func buildSearchURL(query: String, options: SearchOptions) throws -> URL {
        guard var components = URLComponents(string: baseURL) else {
            throw WebResearchError.invalidConfiguration("Invalid baseURL: \(baseURL)")
        }

        var queryItems = [
            URLQueryItem(name: "key", value: apiKey),
            URLQueryItem(name: "cx", value: searchEngineId),
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "num", value: String(min(options.maxResults, 10))),
            URLQueryItem(name: "safe", value: options.safeSearch.rawValue),
            URLQueryItem(name: "lr", value: "lang_\(options.language.rawValue)")
        ]

        if let dateRestriction = options.dateRestriction {
            queryItems.append(URLQueryItem(name: "dateRestrict", value: dateRestriction.rawValue))
        }

        components.queryItems = queryItems
        guard let url = components.url else {
            throw WebResearchError.invalidConfiguration("Invalid URL components for search")
        }
        return url
    }

    private func buildImageSearchURL(query: String, options: ImageSearchOptions) throws -> URL {
        guard var components = URLComponents(string: baseURL) else {
            throw WebResearchError.invalidConfiguration("Invalid baseURL: \(baseURL)")
        }

        var queryItems = [
            URLQueryItem(name: "key", value: apiKey),
            URLQueryItem(name: "cx", value: searchEngineId),
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "num", value: String(min(options.maxResults, 10))),
            URLQueryItem(name: "searchType", value: "image"),
            URLQueryItem(name: "safe", value: options.safeSearch.rawValue)
        ]

        if options.imageType != .any {
            queryItems.append(URLQueryItem(name: "imgType", value: options.imageType.rawValue))
        }

        if options.imageSize != .any {
            queryItems.append(URLQueryItem(name: "imgSize", value: options.imageSize.rawValue))
        }

        components.queryItems = queryItems
        guard let url = components.url else {
            throw WebResearchError.invalidConfiguration("Invalid URL components for image search")
        }
        return url
    }

    private func performHTTPRequest(url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue("SAM-Research/1.0", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30.0

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw WebResearchError.httpError(response)
        }

        guard 200...299 ~= httpResponse.statusCode else {
            logger.error("Google API error: \(httpResponse.statusCode)")
            throw WebResearchError.httpError(response)
        }

        return data
    }

    private func parseGoogleResults(_ data: Data, searchEngine: String) throws -> [SearchResult] {
        struct GoogleResponse: Codable {
            let items: [GoogleItem]?

            struct GoogleItem: Codable {
                let title: String
                let link: String
                let snippet: String
                let displayLink: String?
            }
        }

        let decoder = JSONDecoder()
        let response = try decoder.decode(GoogleResponse.self, from: data)

        return response.items?.compactMap { item in
            guard let url = URL(string: item.link) else { return nil }

            return SearchResult(
                title: item.title,
                url: url,
                snippet: item.snippet,
                relevanceScore: 1.0,
                searchEngine: searchEngine
            )
        } ?? []
    }

    private func parseGoogleImageResults(_ data: Data) throws -> [ImageResult] {
        struct GoogleImageResponse: Codable {
            let items: [GoogleImageItem]?

            struct GoogleImageItem: Codable {
                let title: String
                let link: String
                let image: ImageInfo

                struct ImageInfo: Codable {
                    let contextLink: String
                    let thumbnailLink: String
                    let width: Int
                    let height: Int
                    let byteSize: Int?
                }
            }
        }

        let decoder = JSONDecoder()
        let response = try decoder.decode(GoogleImageResponse.self, from: data)

        return response.items?.compactMap { item in
            guard let imageURL = URL(string: item.link),
                  let thumbnailURL = URL(string: item.image.thumbnailLink),
                  let sourceURL = URL(string: item.image.contextLink) else {
                return nil
            }

            return ImageResult(
                title: item.title,
                imageURL: imageURL,
                thumbnailURL: thumbnailURL,
                sourceURL: sourceURL,
                width: item.image.width,
                height: item.image.height,
                fileSize: item.image.byteSize
            )
        } ?? []
    }

    private func convertSearchResultsToNews(_ searchResults: [SearchResult]) -> [NewsResult] {
        return searchResults.map { result in
            NewsResult(
                title: result.title,
                url: result.url,
                summary: result.snippet,
                source: extractSourceFromURL(result.url),
                publishedAt: Date(),
                relevanceScore: result.relevanceScore
            )
        }
    }

    private func extractSourceFromURL(_ url: URL) -> String {
        return url.host?.replacingOccurrences(of: "www.", with: "") ?? "Unknown"
    }

    private func convertTimeRangeToDateRestriction(_ timeRange: TimeRange) -> DateRestriction? {
        switch timeRange {
        case .lastHour, .last24Hours: return .lastDay
        case .last7Days: return .lastWeek
        case .lastMonth: return .lastMonth
        case .lastYear: return .lastYear
        }
    }
}

// MARK: - Bing Search Provider

/// Microsoft Bing Web Search API implementation Requires Bing Search API subscription key.
final class BingSearchProvider: SearchProvider, @unchecked Sendable {
    public let name = "Bing"

    private let logger = Logger(label: "com.sam.web.BingSearch")
    private let apiKeyOverride: String?
    private let environment: [String: String]
    private let storedCredential: @Sendable (SearchCredential) -> String?
    private let baseURL = "https://api.bing.microsoft.com/v7.0"

    /// Resolved on each call, so a key stored in Preferences takes effect
    /// without restarting SAM. Explicit value (tests) > Keychain > environment.
    private var apiKey: String {
        SearchCredential.resolve(apiKeyOverride, credential: .bingAPIKey,
                                 stored: storedCredential, environment: environment)
    }

    /// Use ephemeral URLSession to prevent keychain prompts.
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30.0
        config.timeoutIntervalForResource = 60.0
        config.urlCredentialStorage = nil
        return URLSession(configuration: config)
    }()

    public var isAvailable: Bool {
        return !apiKey.isEmpty
    }

    /// - Parameters:
    ///   - apiKey: explicit key (tests); nil reads the Keychain, then `BING_SEARCH_API_KEY`.
    ///   - environment: fallback source for the environment variable; injectable for tests.
    ///   - storedCredential: Keychain lookup; injectable so tests do not depend on the login keychain.
    public init(
        apiKey: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        storedCredential: @escaping @Sendable (SearchCredential) -> String? = { $0.storedValue() }
    ) {
        self.apiKeyOverride = apiKey
        self.environment = environment
        self.storedCredential = storedCredential

        if !isAvailable {
            logger.warning("Bing Search not available - missing API key")
        }
    }

    public func search(query: String, options: SearchOptions) async throws -> [SearchResult] {
        guard isAvailable else {
            throw WebResearchError.invalidConfiguration("Bing Search API key not configured")
        }

        logger.debug("Performing Bing search for: '\(query)'")

        guard let url = URL(string: "\(baseURL)/search") else {
            throw WebResearchError.invalidConfiguration("Invalid Bing search URL")
        }
        let response = try await performBingRequest(url: url, query: query, options: options)
        let results = try parseBingResults(response, searchEngine: name)

        logger.debug("Bing search returned \(results.count) results for: '\(query)'")
        return results
    }

    public func searchNews(query: String, options: NewsSearchOptions) async throws -> [NewsResult] {
        guard isAvailable else {
            throw WebResearchError.invalidConfiguration("Bing Search API key not configured")
        }

        logger.debug("Performing Bing news search for: '\(query)'")

        guard let url = URL(string: "\(baseURL)/news/search") else {
            throw WebResearchError.invalidConfiguration("Invalid Bing news URL")
        }
        let response = try await performBingNewsRequest(url: url, query: query, options: options)
        let results = try parseBingNewsResults(response)

        logger.debug("Bing news search returned \(results.count) results for: '\(query)'")
        return results
    }

    public func searchImages(query: String, options: ImageSearchOptions) async throws -> [ImageResult] {
        guard isAvailable else {
            throw WebResearchError.invalidConfiguration("Bing Search API key not configured")
        }

        logger.debug("Performing Bing image search for: '\(query)'")

        guard let url = URL(string: "\(baseURL)/images/search") else {
            throw WebResearchError.invalidConfiguration("Invalid Bing image search URL")
        }
        let response = try await performBingImageRequest(url: url, query: query, options: options)
        let results = try parseBingImageResults(response)

        logger.debug("Bing image search returned \(results.count) results for: '\(query)'")
        return results
    }

    // MARK: - Helper Methods

    private func performBingRequest(url: URL, query: String, options: SearchOptions) async throws -> Data {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw WebResearchError.invalidConfiguration("Invalid URL components for Bing request")
        }

        var queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "count", value: String(options.maxResults)),
            URLQueryItem(name: "safeSearch", value: options.safeSearch.rawValue),
            URLQueryItem(name: "mkt", value: "\(options.language.rawValue)-US")
        ]

        if let dateRestriction = options.dateRestriction {
            queryItems.append(URLQueryItem(name: "freshness", value: convertDateRestrictionToBingFreshness(dateRestriction)))
        }

        components.queryItems = queryItems

        guard let requestURL = components.url else {
            throw WebResearchError.invalidConfiguration("Invalid URL from Bing query components")
        }
        var request = URLRequest(url: requestURL)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        request.setValue("SAM-Research/1.0", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30.0

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              200...299 ~= httpResponse.statusCode else {
            logger.error("Bing API error: \((response as? HTTPURLResponse)?.statusCode ?? -1)")
            throw WebResearchError.httpError(response)
        }

        return data
    }

    private func performBingNewsRequest(url: URL, query: String, options: NewsSearchOptions) async throws -> Data {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw WebResearchError.invalidConfiguration("Invalid URL components for Bing news request")
        }

        components.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "count", value: String(options.maxResults)),
            URLQueryItem(name: "mkt", value: "\(options.language.rawValue)-US"),
            URLQueryItem(name: "sortBy", value: options.sortBy.rawValue),
            URLQueryItem(name: "freshness", value: convertTimeRangeToBingFreshness(options.timeRange))
        ]

        guard let requestURL = components.url else {
            throw WebResearchError.invalidConfiguration("Invalid URL from Bing news query components")
        }
        var request = URLRequest(url: requestURL)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        request.setValue("SAM-Research/1.0", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30.0

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              200...299 ~= httpResponse.statusCode else {
            throw WebResearchError.httpError(response)
        }

        return data
    }

    private func performBingImageRequest(url: URL, query: String, options: ImageSearchOptions) async throws -> Data {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw WebResearchError.invalidConfiguration("Invalid URL components for Bing image request")
        }

        var queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "count", value: String(options.maxResults)),
            URLQueryItem(name: "safeSearch", value: options.safeSearch.rawValue)
        ]

        if options.imageType != .any {
            queryItems.append(URLQueryItem(name: "imageType", value: options.imageType.rawValue))
        }

        if options.imageSize != .any {
            queryItems.append(URLQueryItem(name: "size", value: options.imageSize.rawValue))
        }

        components.queryItems = queryItems

        guard let requestURL = components.url else {
            throw WebResearchError.invalidConfiguration("Invalid URL from Bing image query components")
        }
        var request = URLRequest(url: requestURL)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        request.setValue("SAM-Research/1.0", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30.0

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              200...299 ~= httpResponse.statusCode else {
            throw WebResearchError.httpError(response)
        }

        return data
    }

    private func parseBingResults(_ data: Data, searchEngine: String) throws -> [SearchResult] {
        struct BingResponse: Codable {
            let webPages: WebPages?

            struct WebPages: Codable {
                let value: [WebPage]

                struct WebPage: Codable {
                    let name: String
                    let url: String
                    let snippet: String
                    let displayUrl: String?
                }
            }
        }

        let decoder = JSONDecoder()
        let response = try decoder.decode(BingResponse.self, from: data)

        return response.webPages?.value.compactMap { page in
            guard let url = URL(string: page.url) else { return nil }

            return SearchResult(
                title: page.name,
                url: url,
                snippet: page.snippet,
                relevanceScore: 1.0,
                searchEngine: searchEngine
            )
        } ?? []
    }

    private func parseBingNewsResults(_ data: Data) throws -> [NewsResult] {
        struct BingNewsResponse: Codable {
            let value: [NewsArticle]

            struct NewsArticle: Codable {
                let name: String
                let url: String
                let description: String?
                let provider: [Provider]
                let datePublished: String?
                let image: Image?

                struct Provider: Codable {
                    let name: String
                }

                struct Image: Codable {
                    let thumbnail: Thumbnail?

                    struct Thumbnail: Codable {
                        let contentUrl: String
                    }
                }
            }
        }

        let decoder = JSONDecoder()
        let response = try decoder.decode(BingNewsResponse.self, from: data)

        let dateFormatter = ISO8601DateFormatter()

        return response.value.compactMap { article in
            guard let url = URL(string: article.url) else { return nil }

            let publishedAt: Date
            if let dateString = article.datePublished {
                publishedAt = dateFormatter.date(from: dateString) ?? Date()
            } else {
                publishedAt = Date()
            }

            let imageURL: URL?
            if let imageUrlString = article.image?.thumbnail?.contentUrl {
                imageURL = URL(string: imageUrlString)
            } else {
                imageURL = nil
            }

            return NewsResult(
                title: article.name,
                url: url,
                summary: article.description,
                source: article.provider.first?.name ?? "Unknown",
                publishedAt: publishedAt,
                imageURL: imageURL
            )
        }
    }

    private func parseBingImageResults(_ data: Data) throws -> [ImageResult] {
        struct BingImageResponse: Codable {
            let value: [Image]

            struct Image: Codable {
                let name: String
                let contentUrl: String
                let thumbnailUrl: String
                let hostPageUrl: String
                let width: Int
                let height: Int
                let contentSize: String?
                let encodingFormat: String?
            }
        }

        let decoder = JSONDecoder()
        let response = try decoder.decode(BingImageResponse.self, from: data)

        return response.value.compactMap { image in
            guard let imageURL = URL(string: image.contentUrl),
                  let thumbnailURL = URL(string: image.thumbnailUrl),
                  let sourceURL = URL(string: image.hostPageUrl) else {
                return nil
            }

            let fileSize: Int?
            if let sizeString = image.contentSize,
               let size = Int(sizeString.replacingOccurrences(of: " B", with: "")) {
                fileSize = size
            } else {
                fileSize = nil
            }

            return ImageResult(
                title: image.name,
                imageURL: imageURL,
                thumbnailURL: thumbnailURL,
                sourceURL: sourceURL,
                width: image.width,
                height: image.height,
                fileSize: fileSize,
                mimeType: image.encodingFormat
            )
        }
    }

    private func convertDateRestrictionToBingFreshness(_ restriction: DateRestriction) -> String {
        switch restriction {
        case .lastDay: return "Day"
        case .lastWeek: return "Week"
        case .lastMonth: return "Month"
        case .lastYear: return "Year"
        }
    }

    private func convertTimeRangeToBingFreshness(_ range: TimeRange) -> String {
        switch range {
        case .lastHour, .last24Hours: return "Day"
        case .last7Days: return "Week"
        case .lastMonth: return "Month"
        case .lastYear: return "Year"
        }
    }
}

// MARK: - DuckDuckGo Search Provider

/// DuckDuckGo Instant Answer API implementation Privacy-focused search with no API key required.
final class DuckDuckGoSearchProvider: SearchProvider, @unchecked Sendable {
    public let name = "DuckDuckGo"
    public let isAvailable = true

    private let logger = Logger(label: "com.sam.web.DuckDuckGoSearch")
    private let baseURL = "https://api.duckduckgo.com"

    /// Use ephemeral URLSession to prevent keychain prompts.
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30.0
        config.timeoutIntervalForResource = 60.0
        config.urlCredentialStorage = nil
        return URLSession(configuration: config)
    }()

    public func search(query: String, options: SearchOptions) async throws -> [SearchResult] {
        logger.debug("Performing DuckDuckGo web scraping search for: '\(query)'")

        /// Use DuckDuckGo HTML search page scraping for actual web results.
        let searchURL = "https://html.duckduckgo.com/html/"

        guard var components = URLComponents(string: searchURL) else {
            throw WebResearchError.invalidConfiguration("Invalid DuckDuckGo search URL")
        }
        components.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "s", value: "0")
        ]

        guard let requestURL = components.url else {
            throw WebResearchError.invalidConfiguration("Invalid URL from DuckDuckGo query components")
        }
        var request = URLRequest(url: requestURL)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30.0

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              200...299 ~= httpResponse.statusCode else {
            throw WebResearchError.httpError(response)
        }

        guard let html = String(data: data, encoding: .utf8) else {
            throw WebResearchError.invalidData("Unable to decode HTML response")
        }

        let results = try parseHTMLResults(html, searchEngine: name, maxResults: options.maxResults)
        logger.debug("DuckDuckGo web scraping returned \(results.count) results for: '\(query)'")

        return results
    }

    public func searchNews(query: String, options: NewsSearchOptions) async throws -> [NewsResult] {
        /// DuckDuckGo doesn't have a dedicated news API Fall back to regular search with news-related query modification.
        logger.debug("Performing DuckDuckGo news search for: '\(query)'")

        let newsQuery = "\(query) news"
        let searchOptions = SearchOptions(
            maxResults: options.maxResults,
            language: options.language,
            safeSearch: .moderate
        )

        let searchResults = try await search(query: newsQuery, options: searchOptions)
        return convertSearchResultsToNews(searchResults)
    }

    public func searchImages(query: String, options: ImageSearchOptions) async throws -> [ImageResult] {
        /// DuckDuckGo doesn't provide direct image search API access This is a placeholder implementation.
        logger.debug("DuckDuckGo image search not supported via public API")
        return []
    }

    // MARK: - Helper Methods

    private func parseDuckDuckGoResults(_ data: Data, searchEngine: String) throws -> [SearchResult] {
        struct DDGResponse: Codable {
            let Abstract: String?
            let AbstractURL: String?
            let AbstractSource: String?
            let RelatedTopics: [RelatedTopic]?
            let Results: [Result]?

            struct RelatedTopic: Codable {
                let Text: String?
                let FirstURL: String?
            }

            struct Result: Codable {
                let Text: String?
                let FirstURL: String?
            }
        }

        let decoder = JSONDecoder()
        let response = try decoder.decode(DDGResponse.self, from: data)

        var results: [SearchResult] = []

        /// Add abstract result if available.
        if let abstract = response.Abstract,
           !abstract.isEmpty,
           let urlString = response.AbstractURL,
           let url = URL(string: urlString) {

            results.append(SearchResult(
                title: response.AbstractSource ?? "DuckDuckGo Abstract",
                url: url,
                snippet: abstract,
                relevanceScore: 1.0,
                searchEngine: searchEngine
            ))
        }

        /// Add related topics.
        if let relatedTopics = response.RelatedTopics {
            for topic in relatedTopics {
                if let text = topic.Text,
                   let urlString = topic.FirstURL,
                   let url = URL(string: urlString) {

                    let title = extractTitleFromText(text)
                    let snippet = extractSnippetFromText(text)

                    results.append(SearchResult(
                        title: title,
                        url: url,
                        snippet: snippet,
                        relevanceScore: 0.8,
                        searchEngine: searchEngine
                    ))
                }
            }
        }

        /// Add direct results.
        if let directResults = response.Results {
            for result in directResults {
                if let text = result.Text,
                   let urlString = result.FirstURL,
                   let url = URL(string: urlString) {

                    let title = extractTitleFromText(text)
                    let snippet = extractSnippetFromText(text)

                    results.append(SearchResult(
                        title: title,
                        url: url,
                        snippet: snippet,
                        relevanceScore: 0.9,
                        searchEngine: searchEngine
                    ))
                }
            }
        }

        return results
    }

    private func extractTitleFromText(_ text: String) -> String {
        /// DuckDuckGo format often has title at beginning before " - ".
        if let separatorRange = text.range(of: " - ") {
            return String(text[..<separatorRange.lowerBound])
        }

        /// Fallback: use first 60 characters.
        return String(text.prefix(60))
    }

    private func extractSnippetFromText(_ text: String) -> String {
        /// Remove HTML tags and clean up text.
        let cleanText = text
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        /// Return up to 200 characters.
        return String(cleanText.prefix(200))
    }

    private func convertSearchResultsToNews(_ searchResults: [SearchResult]) -> [NewsResult] {
        return searchResults.map { result in
            NewsResult(
                title: result.title,
                url: result.url,
                summary: result.snippet,
                source: extractSourceFromURL(result.url),
                publishedAt: Date(),
                relevanceScore: result.relevanceScore
            )
        }
    }

    private func extractSourceFromURL(_ url: URL) -> String {
        return url.host?.replacingOccurrences(of: "www.", with: "") ?? "Unknown"
    }
}

// MARK: - Keenable Search Provider

/// Keenable web search API (https://docs.keenable.ai/api-reference/search).
/// Opt-in: only available when a key is stored in Preferences > Web Search (or
/// `KEENABLE_API_KEY` is set), so the default provider chain is unchanged for
/// everyone else. Keenable logs the query and results with or without a key on
/// its default data policy (https://docs.keenable.ai/data-privacy).
///
/// `SearchOptions.language` is not sent: Keenable's request schema has no language
/// parameter. `dateRestriction` maps to `published_after`, which is a hard filter
/// (pages with no known publish date are left out), the same way Google's
/// `dateRestrict` and Bing's `freshness` narrow a search.
final class KeenableSearchProvider: SearchProvider, @unchecked Sendable {
    public let name = "Keenable"

    static let searchURL = URL(string: "https://api.keenable.ai/v1/search")!
    /// The API accepts 1 to 50 results per search.
    static let maxResultsLimit = 50
    /// Snippets run to several thousand characters without a cap (the API
    /// accepts 180-10000), and they go straight into the model's context.
    static let snippetMaxLength = 500

    private let logger = Logger(label: "com.sam.web.KeenableSearch")
    private let apiKeyOverride: String?
    private let environment: [String: String]
    private let storedCredential: @Sendable (SearchCredential) -> String?

    /// Resolved on each call, so a key stored in Preferences takes effect
    /// without restarting SAM. Explicit value (tests) > Keychain > environment.
    private var apiKey: String {
        SearchCredential.resolve(apiKeyOverride, credential: .keenableAPIKey,
                                 stored: storedCredential, environment: environment)
    }

    /// Use ephemeral URLSession to prevent keychain prompts.
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30.0
        config.timeoutIntervalForResource = 60.0
        config.urlCredentialStorage = nil
        return URLSession(configuration: config)
    }()

    public var isAvailable: Bool {
        return !apiKey.isEmpty
    }

    /// - Parameters:
    ///   - apiKey: explicit key (tests); nil reads the Keychain, then `KEENABLE_API_KEY`.
    ///   - environment: fallback source for the environment variable; injectable for tests.
    ///   - storedCredential: Keychain lookup; injectable so tests do not depend on the login keychain.
    public init(
        apiKey: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        storedCredential: @escaping @Sendable (SearchCredential) -> String? = { $0.storedValue() }
    ) {
        self.apiKeyOverride = apiKey
        self.environment = environment
        self.storedCredential = storedCredential
    }

    public func search(query: String, options: SearchOptions) async throws -> [SearchResult] {
        guard isAvailable else {
            throw WebResearchError.invalidConfiguration("Keenable API key not configured (set it in Preferences > Web Search, or KEENABLE_API_KEY)")
        }

        logger.debug("Performing Keenable search for: '\(query)'")

        let data = try await performSearch(query: query, options: options)
        let results = try Self.parseResults(data, searchEngine: name)
        logger.debug("Keenable search returned \(results.count) results for: '\(query)'")
        return results
    }

    private func performSearch(query: String, options: SearchOptions) async throws -> Data {
        guard isAvailable else {
            throw WebResearchError.invalidConfiguration("Keenable API key not configured (set it in Preferences > Web Search, or KEENABLE_API_KEY)")
        }
        let request = try Self.buildSearchRequest(
            query: query,
            maxResults: options.maxResults,
            publishedAfter: options.dateRestriction.map(Self.publishedAfter(for:)),
            safeSearch: options.safeSearch,
            apiKey: apiKey
        )
        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw WebResearchError.httpError(response)
        }
        guard 200...299 ~= httpResponse.statusCode else {
            /// A 402 (out of credits) or 429 (rate limited) carries a structured body
            /// (code, message, retry_after_seconds). Log it, or a paying user whose
            /// balance runs out sees Keenable silently stop contributing with only a
            /// bare status number (WebResearchService catches and moves on).
            let summary = Self.errorSummary(from: data)
            logger.error("Keenable API error: \(httpResponse.statusCode)\(summary.isEmpty ? "" : " - \(summary)")")
            throw WebResearchError.httpError(response)
        }
        return data
    }

    public func searchNews(query: String, options: NewsSearchOptions) async throws -> [NewsResult] {
        /// Same approach as Google: a date-restricted web search mapped into news results.
        let searchOptions = SearchOptions(
            maxResults: options.maxResults,
            dateRestriction: Self.dateRestriction(for: options.timeRange),
            language: options.language
        )
        let data = try await performSearch(query: query, options: searchOptions)
        return try Self.parseNewsResults(data)
    }

    public func searchImages(query: String, options: ImageSearchOptions) async throws -> [ImageResult] {
        /// Keenable has no image search; return nothing like DuckDuckGo does.
        logger.debug("Keenable image search not supported")
        return []
    }

    // MARK: - Request / Response (static for testing)

    static func buildSearchRequest(
        query: String,
        maxResults: Int,
        publishedAfter: String?,
        safeSearch: SafeSearchLevel = .moderate,
        apiKey: String
    ) throws -> URLRequest {
        var body: [String: Any] = [
            "query": query,
            "max_results": min(max(maxResults, 1), maxResultsLimit),
            "snippet_max_length": snippetMaxLength,
            /// Cards (cards.keenable.ai URLs) expire after one day, and research
            /// results are stored, so ask for ordinary web pages instead.
            "disable_cards": true
        ]
        if let publishedAfter {
            /// Hard filter: pages with no known publish date are left out. The
            /// research depths set lastMonth/lastYear here, so undated documentation
            /// pages are dropped; that is why Keenable sits after the other providers.
            body["published_after"] = publishedAfter
        }
        /// Google and Bing filter by SearchOptions.safeSearch; do the same here.
        /// Keenable has no "off" value: leaving the field out means no moderation.
        /// The vendor also rejects moderation with a 400 when `query` is a URL that
        /// is fetched as-is, so leave it out for URL-shaped queries.
        if let moderation = moderation(for: safeSearch), !isURLQuery(query) {
            body["moderation"] = moderation
        }

        var request = URLRequest(url: searchURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        request.setValue("SAM", forHTTPHeaderField: "X-Keenable-Title")
        request.setValue("SAM-Research/1.0", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30.0
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    /// Relative durations accepted by `published_after` (e.g. `7d`, `1mo`).
    static func publishedAfter(for restriction: DateRestriction) -> String {
        switch restriction {
        case .lastDay: return "1d"
        case .lastWeek: return "7d"
        case .lastMonth: return "1mo"
        case .lastYear: return "365d"
        }
    }

    static func moderation(for level: SafeSearchLevel) -> String? {
        switch level {
        case .off: return nil
        case .moderate: return "moderate"
        case .strict: return "strict"
        }
    }

    /// A query that is a bare http(s) URL is fetched by Keenable instead of searched,
    /// and `moderation` is rejected with a 400 for that case.
    static func isURLQuery(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return false }
        return url.host != nil
    }

    /// One-line summary of Keenable's structured error body
    /// (https://docs.keenable.ai/errors) for the log, empty when the body is not JSON.
    static func errorSummary(from data: Data) -> String {
        struct KeenableErrorBody: Decodable {
            let code: String?
            let message: String?
        }
        guard let body = try? JSONDecoder().decode(KeenableErrorBody.self, from: data) else { return "" }
        return [body.code, body.message]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ": ")
    }

    static func dateRestriction(for timeRange: TimeRange) -> DateRestriction {
        switch timeRange {
        case .lastHour, .last24Hours: return .lastDay
        case .last7Days: return .lastWeek
        case .lastMonth: return .lastMonth
        case .lastYear: return .lastYear
        }
    }

    private struct ParsedItem {
        let title: String
        let url: URL
        let snippet: String
        let publishedAt: Date?
    }

    private static func decodeItems(_ data: Data) throws -> [ParsedItem] {
        struct KeenableResponse: Decodable {
            let results: [KeenableItem]?

            struct KeenableItem: Decodable {
                let title: String?
                let url: String?
                let snippet: String?
                let description: String?
                let published_at: String?
            }
        }

        let response = try JSONDecoder().decode(KeenableResponse.self, from: data)
        let dateParser = ISO8601DateFormatter()
        /// The vendor currently sends whole seconds; accept fractional seconds too.
        let fractionalParser = ISO8601DateFormatter()
        fractionalParser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return (response.results ?? []).compactMap { item in
            guard let link = item.url, let url = URL(string: link),
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
            let snippet = [item.snippet, item.description]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? ""
            let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            return ParsedItem(
                title: (title?.isEmpty == false ? title : nil) ?? link,
                url: url,
                snippet: snippet,
                publishedAt: item.published_at.flatMap { dateParser.date(from: $0) ?? fractionalParser.date(from: $0) }
            )
        }
    }

    static func parseResults(_ data: Data, searchEngine: String) throws -> [SearchResult] {
        return try decodeItems(data).map { item in
            SearchResult(
                title: item.title,
                url: item.url,
                snippet: item.snippet,
                relevanceScore: 1.0,
                searchEngine: searchEngine
            )
        }
    }

    /// News results use the page's `published_at` when Keenable knows it, and
    /// fall back to the current time (what the Google provider always uses).
    static func parseNewsResults(_ data: Data, now: Date = Date()) throws -> [NewsResult] {
        return try decodeItems(data).map { item in
            NewsResult(
                title: item.title,
                url: item.url,
                summary: item.snippet,
                source: item.url.host?.replacingOccurrences(of: "www.", with: "") ?? "Unknown",
                publishedAt: item.publishedAt ?? now,
                relevanceScore: 1.0
            )
        }
    }
}

// MARK: - Rate Limiting

/// Rate limiter to respect website resources and API limits.
public class RateLimiter {
    private var lastRequests: [String: Date] = [:]
    private let minimumInterval: TimeInterval
    private let queue = DispatchQueue(label: "com.sam.web.ratelimiter", attributes: .concurrent)

    public init(minimumInterval: TimeInterval = 1.0) {
        self.minimumInterval = minimumInterval
    }

    public func canMakeRequest(to host: String) -> Bool {
        var canRequest = false
        var shouldUpdate = false

        /// First check if we can make the request (read-only operation).
        queue.sync {
            let now = Date()

            if let lastRequest = lastRequests[host] {
                let timeSinceLastRequest = now.timeIntervalSince(lastRequest)
                canRequest = timeSinceLastRequest >= minimumInterval
                shouldUpdate = canRequest
            } else {
                canRequest = true
                shouldUpdate = true
            }
        }

        /// If we can request, update the timestamp with a barrier (write operation).
        if shouldUpdate {
            queue.async(flags: .barrier) { [weak self] in
                self?.lastRequests[host] = Date()
            }
        }

        return canRequest
    }

    public func waitForNextAllowedRequest(to host: String) async {
        while !canMakeRequest(to: host) {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

// MARK: - Helper Methods
extension DuckDuckGoSearchProvider {

    private func parseHTMLResults(_ html: String, searchEngine: String, maxResults: Int) throws -> [SearchResult] {
        var results: [SearchResult] = []

        /// Parse DuckDuckGo HTML search results using basic string parsing.
        let lines = html.components(separatedBy: .newlines)

        var i = 0
        while i < lines.count && results.count < maxResults {
            let line = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)

            /// Look for result links - DuckDuckGo uses specific patterns.
            if line.contains("result__a") && line.contains("href=") {
                if let url = extractURLFromHref(line),
                   let title = extractTitleFromResultLine(line) {

                    /// Look for snippet in following lines.
                    let snippet = extractSnippetFromFollowingLines(lines, startingAt: i)

                    results.append(SearchResult(
                        title: title,
                        url: url,
                        snippet: snippet,
                        relevanceScore: Double(maxResults - results.count) / Double(maxResults),
                        searchEngine: searchEngine
                    ))
                }
            }
            i += 1
        }

        return results
    }

    private func extractURLFromHref(_ line: String) -> URL? {
        /// Extract URL from href="/url?q=..." pattern.
        guard let hrefStart = line.range(of: "href=\"")?.upperBound,
              let hrefEnd = line[hrefStart...].range(of: "\"")?.lowerBound else {
            return nil
        }

        var hrefValue = String(line[hrefStart..<hrefEnd])

        /// Handle protocol-relative URLs (//example.com).
        if hrefValue.hasPrefix("//") {
            hrefValue = "https:" + hrefValue
        }

        /// Handle DuckDuckGo redirect URLs.
        if hrefValue.contains("uddg=") {
            /// Parse the actual URL from DuckDuckGo's redirect parameter Format: //duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com&...
            guard let urlStart = hrefValue.range(of: "uddg=")?.upperBound else { return nil }
            let remainder = String(hrefValue[urlStart...])
            /// Extract just the encoded URL (stop at & if present).
            let encodedURL: String
            if let ampIndex = remainder.firstIndex(of: "&") {
                encodedURL = String(remainder[..<ampIndex])
            } else {
                encodedURL = remainder
            }
            guard let decodedURL = encodedURL.removingPercentEncoding else { return nil }
            return URL(string: decodedURL)
        }

        return URL(string: hrefValue)
    }

    private func extractTitleFromResultLine(_ line: String) -> String? {
        /// Extract title from the link text.
        guard let titleStart = line.range(of: ">")?.upperBound,
              let titleEnd = line[titleStart...].range(of: "</a>")?.lowerBound else {
            return nil
        }

        let title = String(line[titleStart..<titleEnd])
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return title.isEmpty ? nil : title
    }

    private func extractSnippetFromFollowingLines(_ lines: [String], startingAt index: Int) -> String {
        /// Look for snippet in the next few lines.
        let maxLookAhead = 5
        var snippet = ""

        for i in (index + 1)..<min(index + maxLookAhead, lines.count) {
            let line = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)

            if line.contains("result__snippet") || line.contains("description") {
                /// Extract text content.
                let cleanLine = line
                    .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                if !cleanLine.isEmpty && cleanLine.count > 20 {
                    snippet = String(cleanLine.prefix(200))
                    break
                }
            }
        }

        return snippet.isEmpty ? "No description available" : snippet
    }
}

// MARK: - WebRouter Search Provider

/// Web search through the WebRouter CLI (https://github.com/Nimbleway/webrouter).
///
/// Off unless `WEBROUTER_PATH` names a `webrouter` executable. With no keys the CLI tries several keyless
/// search API tiers in turn; a backend key already in the environment (for example `BRAVE_SEARCH_API_KEY` or
/// `TAVILY_API_KEY`) is used first. The query goes to whichever search API answers, under that API's terms.
///
/// `SearchOptions.safeSearch` and `.language` are not forwarded: the CLI has no safe-search option, and a language
/// filter would skip the keyless tiers that cannot apply one. The CLI gets only the environment variables in
/// `forwardedVariables` (plus `WEBROUTER_*`), so other keys SAM holds are not passed on.
final class WebRouterSearchProvider: SearchProvider, @unchecked Sendable {
    public let name = "WebRouter"

    private let logger = Logger(label: "com.sam.web.WebRouterSearch")
    private let executablePath: String
    private let environment: [String: String]
    private let timeout: TimeInterval

    public var isAvailable: Bool {
        guard !executablePath.isEmpty else { return false }
        /// Directories have the execute bit set, so isExecutableFile alone would
        /// accept a directory path and fail at spawn time instead.
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: executablePath, isDirectory: &isDirectory),
              !isDirectory.boolValue else { return false }
        return FileManager.default.isExecutableFile(atPath: executablePath)
    }

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        timeout: TimeInterval = 60.0
    ) {
        /// Load from environment variables (no Keychain to avoid password prompts).
        self.executablePath = environment["WEBROUTER_PATH"] ?? ""
        self.environment = environment
        self.timeout = timeout

        if !isAvailable {
            logger.debug("WebRouter search not available - WEBROUTER_PATH is not set to an executable")
        }
    }

    public func search(query: String, options: SearchOptions) async throws -> [SearchResult] {
        guard isAvailable else {
            throw WebResearchError.invalidConfiguration("WebRouter not configured (set WEBROUTER_PATH)")
        }

        logger.debug("Performing WebRouter search for: '\(query)'")

        let arguments = Self.searchArguments(
            query: query,
            maxResults: options.maxResults,
            recency: options.dateRestriction.map(Self.recency(for:))
        )
        let output = try await runCLI(arguments: arguments)
        let results = try Self.parseResults(output, searchEngine: name)

        logger.debug("WebRouter search returned \(results.count) results for: '\(query)'")
        return results
    }

    public func searchNews(query: String, options: NewsSearchOptions) async throws -> [NewsResult] {
        guard isAvailable else {
            throw WebResearchError.invalidConfiguration("WebRouter not configured (set WEBROUTER_PATH)")
        }

        logger.debug("Performing WebRouter news search for: '\(query)'")

        let arguments = Self.searchArguments(
            query: query,
            maxResults: options.maxResults,
            recency: Self.recency(for: options.timeRange)
        )
        let output = try await runCLI(arguments: arguments)
        return try Self.parseNewsResults(output)
    }

    public func searchImages(query: String, options: ImageSearchOptions) async throws -> [ImageResult] {
        /// WebRouter returns web results only; image search stays with the other providers.
        return []
    }

    // MARK: - Arguments

    /// The query goes last, after `--`, so a query that starts with a dash (such as `-webkit-`) is not read as a flag.
    /// `--no-data-apis` skips the CLI's local listing of matching data-API endpoints, which SAM does not use.
    static func searchArguments(query: String, maxResults: Int, recency: String?) -> [String] {
        var arguments = ["search", "--max-results", String(max(1, maxResults)), "--no-data-apis"]
        if let recency = recency {
            arguments += ["--recency", recency]
        }
        return arguments + ["--", query]
    }

    static func recency(for restriction: DateRestriction) -> String {
        switch restriction {
        case .lastDay: return "day"
        case .lastWeek: return "week"
        case .lastMonth: return "month"
        case .lastYear: return "year"
        }
    }

    static func recency(for timeRange: TimeRange) -> String {
        switch timeRange {
        case .lastHour, .last24Hours: return "day"
        case .last7Days: return "week"
        case .lastMonth: return "month"
        case .lastYear: return "year"
        }
    }

    // MARK: - Parsing

    private struct CLIResponse: Decodable {
        let results: [CLIResult]
    }

    private struct CLIResult: Decodable {
        let url: String
        let title: String?
        let description: String?
        let score: Double?
        let publishedDate: String?

        enum CodingKeys: String, CodingKey {
            case url, title, description, score
            case publishedDate = "published_date"
        }
    }

    private static func decode(_ data: Data) throws -> [CLIResult] {
        do {
            return try JSONDecoder().decode(CLIResponse.self, from: data).results
        } catch {
            throw WebResearchError.invalidData("Unexpected WebRouter output: \(error.localizedDescription)")
        }
    }

    static func parseResults(_ data: Data, searchEngine: String) throws -> [SearchResult] {
        return try webResults(data).map { item, url, score in
            SearchResult(
                title: nonEmpty(item.title) ?? url.absoluteString,
                url: url,
                snippet: nonEmpty(item.description) ?? "",
                relevanceScore: score,
                searchEngine: searchEngine
            )
        }
    }

    /// A result with no date keeps the `Date()` fallback the other providers use.
    static func parseNewsResults(_ data: Data) throws -> [NewsResult] {
        return try webResults(data).map { item, url, score in
            NewsResult(
                title: nonEmpty(item.title) ?? url.absoluteString,
                url: url,
                summary: nonEmpty(item.description),
                source: url.host?.replacingOccurrences(of: "www.", with: "") ?? "Unknown",
                publishedAt: item.publishedDate.flatMap(parseDate) ?? Date(),
                relevanceScore: score
            )
        }
    }

    /// Results with a web link, each with the backend's score or, since keyless backends send none, a score
    /// from its rank (1.0 down to 1/n), the way DuckDuckGoSearchProvider grades its results.
    private static func webResults(_ data: Data) throws -> [(CLIResult, URL, Double)] {
        let kept = try decode(data).compactMap { item in webURL(item.url).map { (item, $0) } }
        return kept.enumerated().map { index, pair in
            (pair.0, pair.1, pair.0.score ?? Double(kept.count - index) / Double(kept.count))
        }
    }

    /// The CLI sends missing text as an empty string, so treat that as absent.
    private static func nonEmpty(_ text: String?) -> String? {
        guard let text = text, !text.isEmpty else { return nil }
        return text
    }

    /// Only http and https links are kept; anything else in the output is dropped.
    private static func webURL(_ text: String) -> URL? {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return nil }
        return scheme == "http" || scheme == "https" ? url : nil
    }

    private static func parseDate(_ text: String) -> Date? {
        let full = ISO8601DateFormatter()
        if let date = full.date(from: text) { return date }
        let dateOnly = ISO8601DateFormatter()
        dateOnly.formatOptions = [.withFullDate]
        if let date = dateOnly.date(from: String(text.prefix(10))) { return date }
        let rfc1123 = DateFormatter()
        rfc1123.locale = Locale(identifier: "en_US_POSIX")
        rfc1123.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return rfc1123.date(from: text)
    }

    // MARK: - Process

    /// Environment variables the CLI may see: system basics, proxy and certificate settings, WebRouter's own
    /// settings, and keys for WebRouter search backends whose credential SAM does not use itself. Keys SAM's own
    /// model providers may read (such as `DEEPSEEK_API_KEY`) and general model proxy keys (`LITELLM_PROXY_API_KEY`)
    /// are left out, so a web search never bills them.
    static let forwardedVariables: Set<String> = [
        // System basics
        "PATH", "HOME", "TMPDIR", "LANG", "LC_ALL",
        // Proxy and certificate settings
        "SSL_CERT_FILE", "REQUESTS_CA_BUNDLE",
        "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy",
        // WebRouter search backend keys
        "NIMBLE_API_KEY", "TAVILY_API_KEY", "YOU_API_KEY", "BRAVE_SEARCH_API_KEY", "EXA_API_KEY",
        "PARALLEL_API_KEY", "LINKUP_API_KEY", "KEENABLE_API_KEY", "SELTZ_API_KEY", "WEBIQ_API_KEY",
        "OCTEN_API_KEY", "KEIROLABS_API_KEY", "VALYU_API_KEY", "CONTEXT_DEV_API_KEY",
        "FIRECRAWL_API_KEY", "SPECSTREAM_API_KEY", "PERPLEXITY_API_KEY"
    ]

    static func childEnvironment(from environment: [String: String]) -> [String: String] {
        return environment.filter { key, _ in
            forwardedVariables.contains(key) || key.hasPrefix("WEBROUTER_")
        }
    }

    private func runCLI(arguments: [String]) async throws -> Data {
        try Task.checkCancellation()
        let run = CLIRun(
            executablePath: executablePath,
            arguments: arguments,
            environment: Self.childEnvironment(from: environment)
        )
        let deadline = timeout
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try run.execute(timeout: deadline) })
                }
            }
        } onCancel: {
            run.cancel()
        }
    }
}

/// One `webrouter` process. Each search starts its own, so `terminate()` only ever stops that call's CLI.
/// `webrouter search` runs as a single process; a CLI that left a child holding stderr open would delay the
/// timeout error until that child exits.
private final class CLIRun: @unchecked Sendable {
    private let process = Process()
    private let stdout = Pipe()
    private let stderr = Pipe()
    private let lock = NSLock()
    private var cancelled = false
    private var timedOut = false

    init(executablePath: String, arguments: [String], environment: [String: String]) {
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.environment = environment
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice
    }

    /// Seconds a CLI gets to exit after SIGTERM before it is killed.
    static let killGrace: TimeInterval = 2

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        if process.isRunning { stop() }
    }

    private func expire() {
        lock.lock()
        defer { lock.unlock() }
        guard process.isRunning else { return }
        timedOut = true
        stop()
    }

    /// Sends SIGTERM, then SIGKILL if the CLI is still running after `killGrace`. Call with `lock` held.
    private func stop() {
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.killGrace) { [self] in
            lock.lock()
            defer { lock.unlock() }
            if process.isRunning { kill(pid, SIGKILL) }
        }
    }

    /// Runs the CLI to completion and returns its stdout. Blocks the calling thread.
    func execute(timeout: TimeInterval) throws -> Data {
        lock.lock()
        if cancelled {
            lock.unlock()
            throw CancellationError()
        }
        do {
            try process.run()
        } catch {
            lock.unlock()
            throw WebResearchError.invalidConfiguration("Could not start WebRouter: \(error.localizedDescription)")
        }
        /// A cancel that arrived while the process was starting found nothing running to stop.
        if cancelled { stop() }
        lock.unlock()

        let timer = DispatchWorkItem { [self] in expire() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        defer { timer.cancel() }

        /// Drain stderr on another thread while reading stdout, so neither pipe can fill and stall the CLI.
        let errors = DataBox()
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { [stderr] in
            errors.data = stderr.fileHandleForReading.readDataToEndOfFile()
        }
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()

        lock.lock()
        let wasCancelled = cancelled
        let didTimeOut = timedOut
        lock.unlock()

        if wasCancelled { throw CancellationError() }
        /// Check the exit status before the timeout flag: the timer can fire while a
        /// child that has already written its output is exiting normally, and a
        /// successful run should not be reported as a timeout.
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            if didTimeOut {
                throw WebResearchError.invalidData("WebRouter search timed out after \(String(format: "%g", timeout))s")
            }
            let message = String(data: errors.data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw WebResearchError.invalidData(
                "WebRouter search failed (status \(process.terminationStatus)): \(message.prefix(300))")
        }
        return output
    }
}

/// Holds stderr read on another thread; `DispatchGroup.wait()` orders the write before the read.
private final class DataBox: @unchecked Sendable {
    var data = Data()
}
