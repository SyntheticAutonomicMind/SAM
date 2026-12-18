// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import Foundation

/// Keychain-backed credentials for the built-in HTTP search providers.
///
/// Google Programmable Search, Bing Web Search and Keenable keep their keys in
/// the macOS Keychain like every other SAM secret, and are configured in
/// Preferences > Web Search. Each one still reads its environment variable as a
/// fallback for setups made before the pane existed; a stored key wins when
/// both are present.
///
/// Reads are synchronous because a provider's `isAvailable` is a synchronous
/// property and must see a key the user has just typed into Preferences, so the
/// value is looked up on each call rather than cached when the provider is built.
/// SerpAPI has its own storage in `CredentialStore.serpAPIKey()`.
public enum SearchCredential: String, CaseIterable, Sendable {
    case googleAPIKey = "google_search_api_key"
    case googleSearchEngineID = "google_search_engine_id"
    case bingAPIKey = "bing_search_api_key"
    case keenableAPIKey = "keenable_search_api_key"

    /// Environment variable read as a fallback when nothing is stored.
    public var environmentVariable: String {
        switch self {
        case .googleAPIKey: return "GOOGLE_SEARCH_API_KEY"
        case .googleSearchEngineID: return "GOOGLE_SEARCH_ENGINE_ID"
        case .bingAPIKey: return "BING_SEARCH_API_KEY"
        case .keenableAPIKey: return "KEENABLE_API_KEY"
        }
    }

    /// Human name for the Preferences pane.
    public var displayName: String {
        switch self {
        case .googleAPIKey: return "Google API Key"
        case .googleSearchEngineID: return "Google Search Engine ID"
        case .bingAPIKey: return "Bing API Key"
        case .keenableAPIKey: return "Keenable API Key"
        }
    }

    /// The stored value, trimmed, or nil when nothing is stored.
    public func storedValue() -> String? {
        guard let value = KeychainManager.shared.retrieveSynchronously(for: rawValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    /// Store or delete the value. An empty or whitespace-only value clears it.
    public func set(_ value: String?) async throws {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            try? await KeychainManager.shared.delete(for: rawValue)
        } else {
            try await KeychainManager.shared.store(secret: trimmed, for: rawValue)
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
