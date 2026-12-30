// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import Foundation

// MARK: - ContextCapabilities

/// Model capabilities resolved from model config + API responses.
/// Used by `TokenCounter.resolveCapabilities` and `MessageValidator`.
///
/// Ported from CLIO's Defaults.pm / TokenEstimator.pm capability model.
public struct ContextCapabilities: Sendable {
    /// The model's true context window (tokens).
    public let contextWindow: Int

    /// The model's actual max output tokens. Falls back to
    /// `ContextBudget.defaultMaxOutputTokens` when the model reports
    /// no output cap (e.g. local llama.cpp).
    public let maxOutputTokens: Int

    /// Whether the model supports function/tool calling.
    public let supportsTools: Bool

    public init(contextWindow: Int, maxOutputTokens: Int? = nil, supportsTools: Bool = true) {
        self.contextWindow = max(contextWindow, 1000)
        self.maxOutputTokens = max(maxOutputTokens ?? ContextBudget.defaultMaxOutputTokens, 512)
        self.supportsTools = supportsTools
    }

    /// Compute the prompt budget: the maximum tokens the conversation
    /// (messages + tool definitions) may consume before trimming.
    ///
    /// ```
    /// budget = context_window - output_reserve - estimation_buffer
    /// ```
    ///
    /// When `hasTools` is true AND the model supports tools, the output
    /// reserve is capped at `ContextBudget.defaultToolOutputReserve` (8192)
    /// -- an agentic tool-calling turn produces a short response (tool_call
    /// JSON + brief text, well under 8K tokens). Reserving the model's full
    /// `maxOutputTokens` (often 32K+) wastes prompt budget on every tool call.
    ///
    /// The estimation buffer covers token-estimation error (char/token
    /// heuristic), per-message overhead (role framing, separators), and
    /// provider-specific formatting tokens (JSON structure of tool_calls,
    /// response priming).
    public func computePromptBudget(hasTools: Bool = false) -> Int {
        let outputReserve: Int
        if hasTools && supportsTools {
            outputReserve = min(maxOutputTokens, ContextBudget.defaultToolOutputReserve)
        } else {
            outputReserve = maxOutputTokens
        }

        // Never reserve more than 25% of the window (min 2048): at 8K the
        // full reserve consumes the entire context.
        let cappedReserve = min(outputReserve, max(2048, Int(Double(contextWindow) * 0.25)))

        let estBuffer = ContextBudget.outputEstimationBuffer(contextWindow: contextWindow)
        var budget = contextWindow - cappedReserve - estBuffer
        // Auto-compact ceiling: trim at 75% of the window even when the
        // reserve math would allow more (128K+ windows currently reach 82-89%).
        budget = min(budget, Int(Double(contextWindow) * ContextBudget.autoCompactPct))
        if budget < 1000 { budget = 1000 }
        return budget
    }
}

// MARK: - TrimConfig

/// Configuration for `MessageValidator.validateAndTruncate`.
///
/// Ported from CLIO's `validate_and_truncate` %args hash. Carries the
/// resolved model capabilities, tool definitions, learned char/token ratio,
/// and optional drift-aware trim threshold from the caller so MessageValidator
/// can compute the correct budget walk ceiling.
public struct TrimConfig: Sendable {
    /// Resolved model capabilities (context window, max output tokens, tools support).
    public let caps: ContextCapabilities

    /// Tools array (for the tool-calling output-reserve optimization).
    public let tools: [OpenAITool]?

    /// Pre-computed token count for tool definitions sent in this request.
    public let toolTokens: Int

    /// Learned characters-per-token ratio (from API feedback).
    /// Clamped to [1.5, 4.0] by MessageValidator.
    public let tokenRatio: Double

    /// Optional caller override for the trim threshold in tokens.
    /// When non-nil, replaces `computePromptBudget()` as the walk ceiling
    /// (e.g. drift-aware threshold from the last API response).
    /// When nil, MessageValidator computes the budget from `caps`.
    public let trimThreshold: Int?

    /// Whether the request includes tool definitions (for budget computation).
    public var hasTools: Bool { (tools?.isEmpty == false) }

    public init(
        caps: ContextCapabilities,
        tools: [OpenAITool]? = nil,
        toolTokens: Int = 0,
        tokenRatio: Double = ContextBudget.defaultCharsPerToken,
        trimThreshold: Int? = nil
    ) {
        self.caps = caps
        self.tools = tools
        self.toolTokens = toolTokens
        self.tokenRatio = max(ContextBudget.minLearnedRatio,
                              min(tokenRatio, ContextBudget.maxLearnedRatio))
        self.trimThreshold = trimThreshold
    }

    /// The effective budget that MessageValidator uses as the walk ceiling.
    /// If `trimThreshold` is provided, use it as a tightening override;
    /// otherwise compute.
    public var effectiveBudget: Int {
        var budget = caps.computePromptBudget(hasTools: hasTools) - toolTokens
        if budget < 1000 { budget = 1000 }
        if let t = trimThreshold, t > 0 {
            // A trim threshold is a tightening override, never a loosening one.
            return min(max(t, 1000), budget)
        }
        return budget
    }

    /// Compute the prompt budget from model capabilities (mirrors CLIO's
    /// compute_prompt_budget). Used by callers that want the budget without
    /// creating a full TrimConfig.
    public static func computePromptBudget(caps: ContextCapabilities, hasTools: Bool) -> Int {
        caps.computePromptBudget(hasTools: hasTools)
    }
}

// MARK: - DriftTracker

/// Thread-safe storage for learned token ratio and drift ratio.
/// Ported from CLIO's TokenEstimator.pm package state + Session::State drift save.
///
/// The learned ratio smooths char/token estimation (80% old / 20% new,
/// clamped [1.5, 4.0]) from API `usage.prompt_tokens` feedback.
/// The drift ratio = actual_tokens / estimated_tokens, updated from
/// server-reported token counts on 400 errors and on successful responses.
/// The drift-aware threshold tightens the proactive trim so it lands at
/// 75% *actual* tokens instead of 75% *estimated*.
public final class DriftTracker: @unchecked Sendable {
    public static let shared = DriftTracker()
    private let queue = DispatchQueue(label: "com.sam.DriftTracker")
    private var _learnedRatio: Double = ContextBudget.defaultCharsPerToken
    private var _driftRatio: Double?
    private var _driftLastUpdated: Date?
    private var _driftActualTokens: Int?
    private var _driftEstimatedTokens: Int?

    public var learnedRatio: Double {
        get { queue.sync { _learnedRatio } }
    }

    public var driftRatio: Double? {
        get { queue.sync { _driftRatio } }
    }

    public var driftLastUpdated: Date? {
        get { queue.sync { _driftLastUpdated } }
    }

    /// Learn the char/token ratio from a real API response.
    /// Called by the workflow loop after receiving `usage.prompt_tokens`.
    /// Weighted 80% old / 20% new, clamped to [1.5, 4.0].
    /// Also computes and stores the drift ratio.
    public func learnFromAPIResponse(
        totalChars: Int,
        actualPromptTokens: Int,
        estimatedPromptTokens: Int
    ) {
        guard totalChars > 0, actualPromptTokens > 0 else { return }

        queue.sync {
            let actualRatio = Double(totalChars) / Double(actualPromptTokens)
            let newRatio = (_learnedRatio * 0.8) + (actualRatio * 0.2)
            _learnedRatio = max(ContextBudget.minLearnedRatio,
                                min(newRatio, ContextBudget.maxLearnedRatio))

            // Drift = actual / estimated (how much the heuristic under/over-counts).
            let drift = Double(actualPromptTokens) / Double(max(estimatedPromptTokens, 1))
            _driftRatio = max(ContextBudget.minDriftRatio,
                              min(drift, ContextBudget.maxDriftRatio))
            _driftLastUpdated = Date()
            _driftActualTokens = actualPromptTokens
            _driftEstimatedTokens = estimatedPromptTokens
        }
    }

    /// Record a drift measurement from a 400 token_limit_exceeded response.
    /// `serverActualTokens` comes from the server's error object
    /// (n_prompt_tokens / prompt_tokens / etc).
    public func recordDrift(serverActualTokens: Int, estimatedTokens: Int) {
        guard serverActualTokens > 0, estimatedTokens > 0 else { return }
        queue.sync {
            let drift = Double(serverActualTokens) / Double(estimatedTokens)
            _driftRatio = max(ContextBudget.minDriftRatio,
                              min(drift, ContextBudget.maxDriftRatio))
            _driftLastUpdated = Date()
            _driftActualTokens = serverActualTokens
            _driftEstimatedTokens = estimatedTokens
        }
    }

    /// Compute the drift-aware trim threshold:
    /// `int(ctxWindow * 0.75 / max(1.0, drift))` but only tighten (never exceed raw 75%).
    /// Returns nil when there's no usable drift data.
    public func computeDriftAwareThreshold(contextWindow: Int) -> Int? {
        return queue.sync {
            guard let drift = _driftRatio,
                  let lastUpdated = _driftLastUpdated,
                  drift >= ContextBudget.driftAwareThreshold else {
                return nil
            }
            let age = Date().timeIntervalSince(lastUpdated)
            guard age < ContextBudget.driftMaxAgeSeconds else { return nil }

            let rawThreshold = Int(Double(contextWindow) * ContextBudget.proactiveTrimPct)
            if drift > 1.0 {
                // When actual tokens exceed estimates (drift > 1.0), we undercounted
                // tokens. Tighten the threshold: trim at 0.75 * ctx / drift so actual
                // usage stays at ~75% of the context window. Use min to pick the
                // more conservative (lower = more trimming) value.
                return min(rawThreshold, Int(Double(rawThreshold) / drift))
            }
            return rawThreshold
        }
    }

    public func reset() {
        queue.sync {
            _driftRatio = nil
            _driftLastUpdated = nil
            _driftActualTokens = nil
            _driftEstimatedTokens = nil
        }
    }
}

// MARK: - Context Budget Constants (ported from CLIO Defaults.pm + TokenEstimator.pm)

/// Centralized constants for context budget management.
/// Ported from CLIO::Core::Defaults and CLIO::Memory::TokenEstimator.
public enum ContextBudget {
    // MARK: Fallbacks

    /// Output reserve when no output limit is known.
    ///
    /// Defined once in `ModelDefaults` alongside the context-window assumption.
    /// There used to be a `defaultContextWindow` (128k) and a
    /// `defaultLocalContextWindow` (64k) here as well; nothing read them, and
    /// having a second set of global assumptions is how the header, the trim
    /// budget and the outbound request ended up disagreeing about the same model.
    public static let defaultMaxOutputTokens: Int = ModelDefaults.globalMaxOutputTokens

    // MARK: Output reservation

    /// Output reserve when tools are active. Tool-calling agent responses
    /// are short (tool_call JSON + brief text, well under 8K).
    public static let defaultToolOutputReserve: Int = 8_192

    // MARK: Estimation buffer (subtracted from budget)

    /// Constant part of the estimation buffer.
    public static let outputEstimationBufferConstant: Int = 8_192

    /// Proportional part (5% of context window).
    public static let outputEstimationBufferPct: Double = 0.05

    /// Cap on the proportional buffer.
    public static let outputEstimationBufferMax: Int = 51_200

    /// Compute the total estimation buffer: constant + min(context * pct, cap).
    public static func outputEstimationBuffer(contextWindow: Int) -> Int {
        let proportional = Int(Double(contextWindow) * outputEstimationBufferPct)
        let clamped = min(proportional, outputEstimationBufferMax)
        let total = outputEstimationBufferConstant + clamped
        // The 8192 constant is a full window at 8K and 25% at 32K. Never
        // let the buffer exceed 25% of the window (min 1024).
        return min(total, max(1024, Int(Double(contextWindow) * 0.25)))
    }

    // MARK: CSSS slot bounds (ported from CLIO's _compute_summary_cap)

    /// Maximum CSSS slot size: the cache-stable summary cap.
    /// Ported from CLIO's `_compute_summary_cap`: ~2.5% of the context window
    /// in tokens:
    ///   32K ctx  -> ~800 tokens
    ///   64K ctx  -> ~1,600 tokens
    ///   128K ctx -> ~3,200 tokens
    ///   256K ctx -> ~6,400 tokens
    ///   1M ctx   -> ~15,000 tokens (capped)
    /// Bounded to [1000, 15000] tokens (token equivalent of CLIO's
    /// [4000, 60000] char bounds at default 4.0 ratio).
    public static func csssMaxSlotTokens(contextWindow: Int) -> Int {
        let cap = Int(Double(contextWindow) * 0.025)
        return max(1000, min(cap, 15_000))
    }

    /// Minimum CSSS slot floor. The first trim creates a naturally small
    /// summary; without this floor, CSSS locks to that tiny size and
    /// starves all subsequent summaries. Always at least 1000 tokens and
    /// at most 1/4 of the max slot, so the floor scales with context size.
    public static func csssMinSlotTokens(contextWindow: Int) -> Int {
        let maxSlot = csssMaxSlotTokens(contextWindow: contextWindow)
        return max(1000, maxSlot / 4)
    }

    // MARK: Per-message overhead

    /// Per-message token overhead (role + delimiters).
    public static let tokensPerMessage: Int = 3

    /// Tool message extra overhead (name + tool_call_id fields).
    public static let toolMessageOverhead: Int = 8

    /// Tool call JSON structure overhead.
    public static let toolCallOverhead: Int = 10

    // MARK: Default char/token ratio

    /// Default characters per token (conservative for English text).
    public static let defaultCharsPerToken: Double = 4.0

    /// Learned ratio clamp bounds.
    /// Ported from CLIO's TokenEstimator (ratio clamped to [1.5, 5.0]).
    public static let minLearnedRatio: Double = 1.5
    public static let maxLearnedRatio: Double = 5.0

    // MARK: Drift-aware threshold

    /// Proactive trim threshold as a fraction of context window.
    public static let proactiveTrimPct: Double = 0.75

    /// Unsloth-style auto-compact ceiling: never budget more than this
    /// fraction of the context window. 25% headroom absorbs estimation
    /// error, tool schemas, and output.
    public static let autoCompactPct: Double = 0.75

    /// Drift ratio threshold above which we tighten the trim threshold.
    public static let driftAwareThreshold: Double = 1.2

    /// Maximum age (seconds) of a saved drift ratio before it's considered stale.
    public static let driftMaxAgeSeconds: TimeInterval = 3600

    /// Drift ratio clamp bounds.
    public static let minDriftRatio: Double = 1.0
    public static let maxDriftRatio: Double = 4.0

    // MARK: Reactive trim tiers (on 400 token_limit_exceeded)

    /// Tier 1: precise cut (60% of context window).
    public static let reactiveTier1Pct: Double = 0.60

    /// Tier 2: moderate cut (45% of context window).
    public static let reactiveTier2Pct: Double = 0.45

    // MARK: Model family max output tokens defaults

    /// Family output caps live in `ModelDefaults`, which pairs each family's
    /// context window and output cap on one row. This used to be a second table
    /// of name fragments here and a third in `TokenCounter`, all three
    /// disagreeing - so the trim budget and the outbound request could reserve
    /// different amounts of the same context window.
}
