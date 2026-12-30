// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import Foundation
import ConfigurationSystem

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
        let trimmed = model.trimmingCharacters(in: .whitespaces)
        let (hint, modelName) = split(model)
        guard !modelName.isEmpty else { return nil }

        func usable(_ provider: ProviderRoutingFacts) -> Bool {
            guard provider.isEnabled else { return false }
            if requireUsableEndpoint && !provider.hasBaseURL { return false }
            // Aggregator catalogues list ids that carry a vendor segment
            // (`nvidia/nemotron-3-ultra-550b-a55b:free`). Matching only the
            // text after the first slash made every such model unresolvable.
            return provider.models.contains(modelName) || provider.models.contains(trimmed)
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
        let matches = providers
            .filter(usable)
            .sorted { $0.identifier < $1.identifier }
        return matches.first?.identifier
    }

    // MARK: - The model name on the wire

    /// A model id as the picker shows it.
    ///
    /// `EndpointManager.getAvailableModels` prefixes a bare catalogue id with
    /// the provider's normalized name (`openai` + `gpt-4o` -> `openai/gpt-4o`).
    /// Those are the only segments SAM itself adds, and therefore the only ones
    /// that may be removed again on the way out.
    public static func providerPrefixes(providerType: ProviderType, providerId: String? = nil) -> [String] {
        var prefixes = [providerType.normalizedProviderName, providerType.defaultIdentifier]
        if let providerId, !providerId.isEmpty {
            prefixes.append(providerId)
        }
        return prefixes
    }

    /// The model name to send to a provider.
    ///
    /// Aggregator catalogues (OpenRouter, Cheaper Inference, API Route, MartLLM)
    /// list ids that already carry a vendor segment -
    /// `nvidia/nemotron-3-ultra-550b-a55b:free` - and a local server may list a
    /// file path as its model id. The old rule took the last path component of
    /// every id, which turned those into names the server had never heard of
    /// (`nemotron-3-ultra-550b-a55b:free`, `llama-2-7b-chat.Q4_K_M.gguf`).
    ///
    /// Rules, in order:
    ///
    /// 1. An id the provider's own configuration lists verbatim is passed
    ///    through untouched - it came from the catalogue, so the catalogue
    ///    defines its spelling.
    /// 2. Otherwise the provider's own prefix is removed, if present.
    /// 3. Otherwise the id is passed through untouched.
    ///
    /// - Parameters:
    ///   - model: the id as the picker shows it
    ///   - providerType: the provider that will serve the request
    ///   - providerId: the configured instance id (may carry a timestamp)
    ///   - configuredModels: `ProviderConfiguration.models` for that provider
    public static func apiModelName(
        for model: String,
        providerType: ProviderType,
        providerId: String? = nil,
        configuredModels: [String] = []
    ) -> String {
        if configuredModels.contains(model) { return model }
        let lowered = model.lowercased()
        for prefix in providerPrefixes(providerType: providerType, providerId: providerId) where !prefix.isEmpty {
            let candidate = prefix.lowercased() + "/"
            if lowered.hasPrefix(candidate) {
                return String(model.dropFirst(candidate.count))
            }
        }
        return model
    }
}
