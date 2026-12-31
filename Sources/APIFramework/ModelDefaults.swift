// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import Foundation

/// The single source of truth for "what size is this model" when nobody can say.
///
/// Five separate places used to answer this with their own tables and their own
/// model-name substring matching:
///
///   TokenCounter.getContextSize          36 literals, 8192 floor
///   TokenCounter.getMaxOutputTokens      20 literals, 16384 floor
///   ContextBudget.defaultMaxOutputTokens another output table
///   EndpointManager.getDefaultContextWindow  another context table
///   ProviderType.defaultMaxOutputTokens  per-provider output table
///
/// They disagreed, and callers consulted different ones from different code
/// paths, so the header, the trim budget, and the outbound request could each
/// run on a different number. Substring matching also meant
/// `"RemoteLlamaProvider".contains("LlamaProvider")` classified a remote server
/// as a local model, which is how a 262k context server got reported as 4k.
///
/// This enum replaces all five. Anything needing a capability number asks
/// `ModelCapabilityResolver`, which falls back here only when the provider
/// genuinely cannot answer, and labels the result as assumed.
///
/// Values are deliberately conservative: over-estimating a context window sends
/// oversized requests and the provider returns a 400. Under-estimating only
/// trims more history than strictly necessary.
public enum ModelDefaults {

    // MARK: - Global fallbacks

    /// Assumed context window when nothing else can say. 64k is large enough to
    /// be useful for modern models and small enough to stay under the real limit
    /// of nearly everything in circulation.
    public static let globalContextWindow: Int = 65_536

    /// Assumed output cap when nothing else can say.
    public static let globalMaxOutputTokens: Int = 16_384

    /// Smallest context window we will ever budget against. Below this a
    /// conversation cannot hold a system prompt plus one exchange.
    public static let minimumContextWindow: Int = 1_000

    /// Smallest output reservation we will ever make.
    public static let minimumMaxOutputTokens: Int = 512

    /// The smallest `max_tokens` a request may ask for.
    ///
    /// Matches the minimum of the Max Tokens slider in the chat panel. The request
    /// layer used to floor every request at 4096 (2048 in the shared builder), so a
    /// user who deliberately chose a shorter response had the setting silently
    /// raised back up.
    public static let minimumRequestedOutputTokens: Int = 1_024

    // MARK: - Family table

    /// One row per model family: context window and output cap together, so the
    /// two can never drift apart the way the old split tables did.
    public struct Family: Sendable {
        /// Substrings matched case-insensitively against the model name.
        let patterns: [String]
        public let contextWindow: Int?
        public let maxOutputTokens: Int?

        init(_ patterns: [String], contextWindow: Int?, maxOutputTokens: Int?) {
            self.patterns = patterns
            self.contextWindow = contextWindow
            self.maxOutputTokens = maxOutputTokens
        }
    }

    /// Ordered most-specific first. Matching stops at the first hit, so a
    /// specific variant must precede its family (claude-sonnet-4.5 before
    /// claude-sonnet-4 before claude).
    ///
    /// Only families whose real size is worth pinning appear here. Anything
    /// absent falls through to `globalContextWindow`, which is honest; the old
    /// tables invented per-family numbers for models nobody was running.
    public static let families: [Family] = [
        // Claude: Anthropic's published limits, kept conservative where the
        // advertised number has historically produced 400s.
        Family(["claude-sonnet-4.5", "claude-sonnet-4-5", "sonnet-4.5"],
               contextWindow: 200_000, maxOutputTokens: 8_192),
        Family(["claude-haiku-4.5", "claude-haiku-4-5", "haiku-4.5"],
               contextWindow: 200_000, maxOutputTokens: 8_192),
        Family(["claude-opus-4.1", "claude-opus-4-1", "opus-4.1"],
               contextWindow: 80_000, maxOutputTokens: 8_192),
        // claude-3.5-sonnet is 90k, not the advertised 200k: the full window
        // returns 400s through several proxies.
        Family(["claude-3.5-sonnet", "claude-3-5-sonnet"],
               contextWindow: 90_000, maxOutputTokens: 8_192),
        Family(["claude-3.5-haiku", "claude-3-5-haiku"],
               contextWindow: 200_000, maxOutputTokens: 8_192),
        Family(["claude-3-opus", "claude-3-sonnet", "claude-3-haiku"],
               contextWindow: 200_000, maxOutputTokens: 4_096),
        Family(["claude-2"], contextWindow: 100_000, maxOutputTokens: 4_096),
        Family(["claude"], contextWindow: 200_000, maxOutputTokens: 8_192),

        // OpenAI
        Family(["gpt-4.1"], contextWindow: 1_000_000, maxOutputTokens: 32_768),
        Family(["gpt-4o"], contextWindow: 128_000, maxOutputTokens: 16_384),
        Family(["gpt-4-turbo", "gpt-4-1106", "gpt-4-0125"],
               contextWindow: 128_000, maxOutputTokens: 4_096),
        Family(["gpt-4"], contextWindow: 8_192, maxOutputTokens: 8_192),
        Family(["gpt-3.5-turbo-16k"], contextWindow: 16_385, maxOutputTokens: 4_096),
        Family(["gpt-3.5-turbo"], contextWindow: 4_096, maxOutputTokens: 4_096),

        // Gemini
        Family(["gemini-2.5-pro"], contextWindow: 1_000_000, maxOutputTokens: 8_192),
        Family(["gemini-2.5-flash"], contextWindow: 1_000_000, maxOutputTokens: 16_384),
        Family(["gemini-2.0-flash"], contextWindow: 1_000_000, maxOutputTokens: 8_192),
        Family(["gemini-1.5-pro"], contextWindow: 2_000_000, maxOutputTokens: 8_192),
        Family(["gemini-1.5-flash"], contextWindow: 1_000_000, maxOutputTokens: 8_192),
        Family(["gemini"], contextWindow: 32_768, maxOutputTokens: 8_192),

        // DeepSeek
        Family(["deepseek"], contextWindow: 128_000, maxOutputTokens: 8_192),

        // xAI
        Family(["grok"], contextWindow: 131_072, maxOutputTokens: 8_192),

        // MiniMax
        Family(["minimax-m3"], contextWindow: 1_000_000, maxOutputTokens: 131_072),
        Family(["minimax"], contextWindow: 204_800, maxOutputTokens: 8_192),
    ]

    // MARK: - Lookup

    /// The first family row matching `model`, or nil.
    ///
    /// Provider prefixes are stripped first so `openrouter/claude-sonnet-4.5`
    /// matches the same row as the bare model id.
    public static func family(forModel model: String) -> Family? {
        let name = bareModelName(model).lowercased()
        guard !name.isEmpty else { return nil }
        return families.first { family in
            family.patterns.contains { name.contains($0) }
        }
    }

    /// Assumed context window for a known family, nil if the family is unknown.
    public static func contextWindow(forModel model: String) -> Int? {
        family(forModel: model)?.contextWindow
    }

    /// Assumed output cap for a known family, nil if the family is unknown.
    public static func maxOutputTokens(forModel model: String) -> Int? {
        family(forModel: model)?.maxOutputTokens
    }

    // MARK: - Sampling recommendations

    /// The sampling setup a model family publishes for its own recommended use.
    public struct SamplingDefaults: Sendable, Equatable {
        public let temperature: Double
        public let topP: Double
        public let topK: Int?
        public let minP: Double?

        public init(temperature: Double, topP: Double, topK: Int? = nil, minP: Double? = nil) {
            self.temperature = temperature
            self.topP = topP
            self.topK = topK
            self.minP = minP
        }
    }

    /// A model family's sampling defaults, which differ between thinking and
    /// non-thinking modes for hybrid-reasoning models.
    public struct SamplingFamily: Sendable {
        let patterns: [String]
        public let thinking: SamplingDefaults
        public let nonThinking: SamplingDefaults

        init(_ patterns: [String], thinking: SamplingDefaults, nonThinking: SamplingDefaults) {
            self.patterns = patterns
            self.thinking = thinking
            self.nonThinking = nonThinking
        }
    }

    /// Families that publish recommended sampling parameters.
    ///
    /// Qwen's published recommendations (Qwen docs / HuggingFace / the
    /// inference-engine guides): thinking mode temperature 1.0, top_p 0.95,
    /// top_k 20, min_p 0.0; non-thinking temperature 0.7, top_p 0.8, top_k 20.
    /// Lowering the temperature in thinking mode degrades reasoning quality.
    public static let samplingFamilies: [SamplingFamily] = [
        SamplingFamily(
            ["qwen"],
            thinking: SamplingDefaults(temperature: 1.0, topP: 0.95, topK: 20, minP: 0.0),
            nonThinking: SamplingDefaults(temperature: 0.7, topP: 0.8, topK: 20, minP: 0.0)
        )
    ]

    /// Recommended sampling defaults for `model` in its current mode, or nil
    /// when the family has not published any.
    public static func samplingDefaults(forModel model: String, thinking: Bool) -> SamplingDefaults? {
        let name = bareModelName(model).lowercased()
        guard !name.isEmpty else { return nil }
        guard let family = samplingFamilies.first(where: { family in
            family.patterns.contains { name.contains($0) }
        }) else { return nil }
        return thinking ? family.thinking : family.nonThinking
    }

    /// Model id with any provider prefix removed.
    ///
    /// `github_copilot/gpt-4.1` -> `gpt-4.1`. Handles both the underscore and
    /// hyphen spellings used across provider identifiers.
    public static func bareModelName(_ model: String) -> String {
        guard let slash = model.lastIndex(of: "/") else { return model }
        let suffix = model[model.index(after: slash)...]
        return suffix.isEmpty ? model : String(suffix)
    }
}
