// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import Foundation

/// Facts about a configured provider, enough to decide who serves a model.
///
/// Exists so routing can be reasoned about and tested without constructing live
/// providers, which need keychain access and a full app environment.
public struct ProviderRoutingFacts: Sendable, Equatable {
    public let identifier: String
    public let isEnabled: Bool
    public let models: [String]
    /// Whether the provider has a usable base URL. Meaningful for remote
    /// providers; local providers load from disk and leave this true.
    public let hasBaseURL: Bool

    public init(identifier: String, isEnabled: Bool, models: [String], hasBaseURL: Bool = true) {
        self.identifier = identifier
        self.isEnabled = isEnabled
        self.models = models
        self.hasBaseURL = hasBaseURL
    }
}

/// Which provider serves a model.
///
/// Model identifiers arrive as `provider_hint/model` (for example
/// `remote_llama/Qwen3.8 Flash Next`). Two defects lived in this resolution:
///
/// 1. Hints are generated with underscores (`remote_llama`) while provider
///    identifiers use hyphens (`remote-llama-1787420124`), so the exact
///    `providers[hint]` lookup never matched and every hint fell through to
///    model-name matching.
///
/// 2. Fallbacks picked "the first matching provider" out of an unordered
///    dictionary. EndpointManager keeps an unconfigured `remote-llama`
///    placeholder alongside the user's real servers, so the placeholder won
///    often - and its every call throws invalidConfiguration.
///
/// Resolution is therefore explicit about candidates and sorts them, so the
/// answer is the same on every launch.
public enum ModelRouting {

    /// Split `hint/model` into its parts. A model name may itself contain
    /// slashes (`vendor/model:quant`), so only the leading segment is a hint.
    public static func split(_ model: String) -> (hint: String?, modelName: String) {
        let trimmed = model.trimmingCharacters(in: .whitespaces)
        guard let slash = trimmed.firstIndex(of: "/") else {
            return (nil, trimmed)
        }
        let hint = String(trimmed[..<slash])
        let name = String(trimmed[trimmed.index(after: slash)...])
        guard !hint.isEmpty, !name.isEmpty else {
            return (nil, trimmed)
        }
        return (hint, name)
    }

    /// Identifier spellings a hint could refer to, most specific first.
    static func hintCandidates(_ hint: String) -> [String] {
        [hint, hint.replacingOccurrences(of: "_", with: "-")]
    }

    /// Resolve the provider identifier for `model`.
    ///
    /// - Parameters:
    ///   - model: possibly `hint/model`
    ///   - providers: the configured providers, in any order
    ///   - requireUsableEndpoint: drop candidates that cannot serve a request
    ///     because they have no base URL. Set this when the caller intends to
    ///     call the provider over HTTP. Local providers (GGUF/MLX) load from disk
    ///     and report no base URL, so they are excluded - callers that also accept
    ///     local providers must pass false. A typed ProviderKind will make this
    ///     precise rather than positional.
    public static func resolveProvider(
        forModel model: String,
        providers: [ProviderRoutingFacts],
        requireUsableEndpoint: Bool = false
    ) -> String? {
        let (hint, modelName) = split(model)
        guard !modelName.isEmpty else { return nil }

        func usable(_ provider: ProviderRoutingFacts) -> Bool {
            guard provider.isEnabled else { return false }
            if requireUsableEndpoint && !provider.hasBaseURL { return false }
            return provider.models.contains(modelName)
        }

        if let hint {
            let candidates = hintCandidates(hint)

            // Exact identifier match.
            for candidate in candidates {
                if let provider = providers.first(where: { $0.identifier == candidate }),
                   usable(provider) {
                    return provider.identifier
                }
            }

            // The hint often names a provider family rather than an instance:
            // "remote-llama" for "remote-llama-1787420124".
            let familyMatches = providers
                .filter { provider in
                    usable(provider)
                        && candidates.contains { provider.identifier.hasPrefix($0) }
                }
                .sorted { $0.identifier < $1.identifier }
            if let familyMatch = familyMatches.first {
                return familyMatch.identifier
            }
        }

        // Direct model mapping. Sorted because dictionaries are unordered and an
        // arbitrary pick here is what sent capability queries to a placeholder.
        //
        // A provider that lists the whole identifier wins first: routers list
        // vendor-prefixed IDs (`z-ai/glm-5.3`), where the leading segment names the
        // model's vendor, not a SAM provider, and the stripped name (`glm-5.3`)
        // can belong to a different provider.
        let fullModel = model.trimmingCharacters(in: .whitespaces)
        if hint != nil {
            let fullMatches = providers
                .filter { provider in
                    provider.isEnabled
                        && (!requireUsableEndpoint || provider.hasBaseURL)
                        && provider.models.contains(fullModel)
                }
                .sorted { $0.identifier < $1.identifier }
            if let fullMatch = fullMatches.first {
                return fullMatch.identifier
            }
        }

        let matches = providers
            .filter(usable)
            .sorted { $0.identifier < $1.identifier }
        return matches.first?.identifier
    }
}
