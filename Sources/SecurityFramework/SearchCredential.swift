// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import Foundation

/// Keychain-backed credentials for the built-in HTTP search providers.
///
/// Google Programmable Search and Keenable keep their keys in the macOS
/// Keychain like every other SAM secret, and are configured in
/// Preferences > Web Search. Each one still reads its environment variable as a
/// fallback for setups made before the pane existed; a stored key wins when
/// both are present.
///
/// Reads are synchronous because a provider's `isAvailable` is a synchronous
/// property and must see a key the user has just typed into Preferences. The
/// result is cached in `SearchCredentialCache` so a search does not pay a
/// Keychain round trip per `isAvailable` check; the cache is updated (or
/// invalidated) whenever a key is written through `set(_:)`.
/// SerpAPI has its own storage in `CredentialStore.serpAPIKey()`.
public enum SearchCredential: String, CaseIterable, Sendable {
    case googleAPIKey = "google_search_api_key"
    case googleSearchEngineID = "google_search_engine_id"
    case keenableAPIKey = "keenable_search_api_key"

    /// Environment variable read as a fallback when nothing is stored.
    public var environmentVariable: String {
        switch self {
        case .googleAPIKey: return "GOOGLE_SEARCH_API_KEY"
        case .googleSearchEngineID: return "GOOGLE_SEARCH_ENGINE_ID"
        case .keenableAPIKey: return "KEENABLE_API_KEY"
        }
    }

    /// Human name for the Preferences pane.
    public var displayName: String {
        switch self {
        case .googleAPIKey: return "Google API Key"
        case .googleSearchEngineID: return "Google Search Engine ID"
        case .keenableAPIKey: return "Keenable API Key"
        }
    }

    /// The stored value, trimmed, or nil when nothing is stored.
    public func storedValue() -> String? {
        let account = rawValue
        if let cached = SearchCredentialCache.shared.cachedValue(for: account) {
            return cached
        }
        switch KeychainManager.shared.lookupSynchronously(for: account) {
        case .value(let raw):
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = trimmed.isEmpty ? nil : trimmed
            SearchCredentialCache.shared.store(value, for: account)
            return value
        case .notFound:
            SearchCredentialCache.shared.store(nil, for: account)
            return nil
        case .failed:
            /// A failed lookup is not cached; the next call retries the Keychain.
            return nil
        }
    }

    /// Store or delete the value. An empty or whitespace-only value clears it.
    public func set(_ value: String?) async throws {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        do {
            if trimmed.isEmpty {
                try await KeychainManager.shared.delete(for: rawValue)
            } else {
                try await KeychainManager.shared.store(secret: trimmed, for: rawValue)
            }
            SearchCredentialCache.shared.store(trimmed.isEmpty ? nil : trimmed, for: rawValue)
        } catch {
            /// Do not leave the cache asserting a value the Keychain rejected.
            SearchCredentialCache.shared.invalidate(rawValue)
            throw error
        }
    }

    /// Resolve the credential: an explicit value (tests) first, then the
    /// Keychain, then the environment variable. Never nil: missing is "".
    public static func resolve(
        _ override: String?,
        credential: SearchCredential,
        stored: (SearchCredential) -> String?,
        environment: [String: String]
    ) -> String {
        if let override {
            return override.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let value = stored(credential)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
            return value
        }
        return (environment[credential.environmentVariable] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Thread-safe cache for synchronously-read search credentials.
///
/// A provider's `isAvailable` is consulted several times per search, so hitting
/// the Keychain each time meant repeated `SecItemCopyMatching` calls on the
/// main actor. The cache mirrors the Keychain accounts for `SearchCredential`
/// (`google_search_api_key`, `google_search_engine_id`, `keenable_search_api_key`)
/// and the SerpAPI key (`serpapi_api_key`). Every write through
/// `SearchCredential.set(_:)` and `CredentialStore.setSerpAPIKey(_:)` updates
/// the entry for that account; migration and error paths invalidate it.
/// A failed lookup is never cached, so a transient Keychain error does not
/// hide a stored key until restart. AI-provider keys and the ALICE key are not
/// read through this cache.
final class SearchCredentialCache: @unchecked Sendable {
    static let shared = SearchCredentialCache()

    private enum Entry {
        case value(String)
        case absent
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    private init() {}

    /// The cached value for an account, wrapped so the caller can tell a
    /// cached "nothing stored" (`.some(nil)`) from "not cached" (`.none`).
    /// One lock acquisition, so a concurrent write cannot split the lookup.
    func cachedValue(for account: String) -> String?? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[account] else { return .none }
        switch entry {
        case .value(let value): return .some(value)
        case .absent: return .some(nil)
        }
    }

    /// Cache a lookup result. nil records that nothing is stored.
    func store(_ value: String?, for account: String) {
        lock.lock()
        defer { lock.unlock() }
        entries[account] = value.map(Entry.value) ?? .absent
    }

    /// Forget a cached value; the next read goes to the Keychain.
    func invalidate(_ account: String) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeValue(forKey: account)
    }
}
