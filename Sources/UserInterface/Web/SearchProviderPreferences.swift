// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import Foundation

/// UserDefaults keys for the optional web search providers.
///
/// Every optional provider has an explicit on/off toggle that defaults to off,
/// so a provider never runs just because a credential happens to exist. The
/// toggles and the WebRouter executable path live in Preferences > Web Search.
public enum SearchProviderPreferences {
    /// SerpAPI toggle; the key predates this enum and is shared with
    /// `SerpAPIService.serpAPIEnabledDefaultsKey`.
    public static let serpAPIEnabledKey = SerpAPIService.serpAPIEnabledDefaultsKey
    public static let keenableEnabledKey = "keenableSearchEnabled"
    public static let webRouterEnabledKey = "webRouterSearchEnabled"

    /// Path to the `webrouter` executable. A path, not a secret, so it is kept
    /// in UserDefaults rather than the Keychain. `WEBROUTER_PATH` is read as a
    /// fallback when nothing is stored.
    public static let webRouterPathKey = "webRouterPath"

    public static var isSerpAPIEnabled: Bool {
        UserDefaults.standard.bool(forKey: serpAPIEnabledKey)
    }

    public static var isKeenableEnabled: Bool {
        UserDefaults.standard.bool(forKey: keenableEnabledKey)
    }

    public static var isWebRouterEnabled: Bool {
        UserDefaults.standard.bool(forKey: webRouterEnabledKey)
    }

    /// The stored WebRouter path, trimmed, or nil when nothing is stored.
    public static func storedWebRouterPath() -> String? {
        let path = (UserDefaults.standard.string(forKey: webRouterPathKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }
}
