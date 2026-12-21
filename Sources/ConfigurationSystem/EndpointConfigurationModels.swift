// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import Foundation
import SwiftUI

// MARK: - Provider Configuration Models

/// Configuration for AI provider instances.
public struct ProviderConfiguration: Codable, Identifiable {
    public var id: String { providerId }
    public let providerId: String
    public let providerType: ProviderType
    public var isEnabled: Bool
    public var apiKey: String?
    public var baseURL: String?
    public var models: [String]
    public var maxTokens: Int?
    public var temperature: Double?
    public var customHeaders: [String: String]?
    public var timeoutSeconds: Int?
    public var retryCount: Int?

    /// MLX-specific configuration.
    public var mlxConfig: MLXConfiguration?

    private enum CodingKeys: String, CodingKey {
        case providerId
        case providerType
        case isEnabled
        case apiKey
        case baseURL
        case models
        case maxTokens
        case temperature
        case customHeaders
        case timeoutSeconds
        case retryCount
        case mlxConfig
    }

    public init(
        providerId: String,
        providerType: ProviderType,
        isEnabled: Bool = true,
        apiKey: String? = nil,
        baseURL: String? = nil,
        models: [String] = [],
        maxTokens: Int? = nil,
        temperature: Double? = nil,
        customHeaders: [String: String]? = nil,
        timeoutSeconds: Int? = 300,
        retryCount: Int? = 2,
        mlxConfig: MLXConfiguration? = nil
    ) {
        self.providerId = providerId
        self.providerType = providerType
        self.isEnabled = isEnabled
        self.apiKey = apiKey
        self.baseURL = baseURL
        self.models = models
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.customHeaders = customHeaders
        self.timeoutSeconds = timeoutSeconds ?? 300
        self.retryCount = retryCount ?? 2
        self.mlxConfig = mlxConfig
    }
}

/// MLX-specific configuration for local model optimization.
public struct MLXConfiguration: Codable, Equatable {
    /// Number of bits for KV cache quantization (nil = no quantization, 4 or 8 recommended for memory savings).
    public var kvBits: Int?

    /// Group size for KV cache quantization (default: 64).
    public var kvGroupSize: Int

    /// Step to begin using quantized KV cache (default: 0).
    public var quantizedKVStart: Int

    /// Maximum size of KV cache before rotation (nil = unlimited).
    public var maxKVSize: Int?

    /// Top-P sampling threshold (default: 0.95, matching LMStudio).
    public var topP: Double

    /// Temperature for sampling (default: 0.8, matching LMStudio).
    public var temperature: Double

    /// Repetition penalty factor (nil = disabled, 1.1 recommended).
    public var repetitionPenalty: Double?

    /// Number of tokens to consider for repetition penalty (default: 20).
    public var repetitionContextSize: Int

    /// Context window length.
    public var contextLength: Int

    /// Maximum tokens to generate per response.
    public var maxTokens: Int

    /// Prompt prefill step size (larger = faster prefill, more memory). Default: 512.
    public var prefillStepSize: Int

    public init(
        kvBits: Int? = nil,
        kvGroupSize: Int = 64,
        quantizedKVStart: Int = 0,
        maxKVSize: Int? = nil,
        topP: Double = 0.95,
        temperature: Double = 0.8,
        repetitionPenalty: Double? = 1.1,
        repetitionContextSize: Int = 20,
        contextLength: Int = 8192,
        maxTokens: Int = 2048,
        prefillStepSize: Int = 512
    ) {
        self.kvBits = kvBits
        self.kvGroupSize = kvGroupSize
        self.quantizedKVStart = quantizedKVStart
        self.maxKVSize = maxKVSize
        self.topP = topP
        self.temperature = temperature
        self.repetitionPenalty = repetitionPenalty
        self.repetitionContextSize = repetitionContextSize
        self.contextLength = contextLength
        self.maxTokens = maxTokens
        self.prefillStepSize = prefillStepSize
    }

    /// Optimized configuration for memory-constrained systems (8GB RAM). Uses q8 KV cache quantization for quality with good memory savings.
    public static var memoryOptimized: MLXConfiguration {
        MLXConfiguration(
            kvBits: 8,
            kvGroupSize: 64,
            quantizedKVStart: 0,
            maxKVSize: 4096,
            topP: 0.95,
            temperature: 0.8,
            repetitionPenalty: 1.1,
            repetitionContextSize: 64,
            contextLength: 4096,
            maxTokens: 1024
        )
    }

    /// Balanced configuration for systems with adequate RAM (16GB-24GB). Uses q8 KV cache quantization.
    public static var balanced: MLXConfiguration {
        MLXConfiguration(
            kvBits: 8,
            kvGroupSize: 64,
            quantizedKVStart: 0,
            maxKVSize: nil,
            topP: 0.95,
            temperature: 0.8,
            repetitionPenalty: 1.1,
            repetitionContextSize: 128,
            contextLength: 16384,
            maxTokens: 4096
        )
    }

    /// High quality configuration for systems with ample RAM (32GB+). No KV cache quantization for maximum quality.
    public static var highQuality: MLXConfiguration {
        MLXConfiguration(
            kvBits: nil,
            kvGroupSize: 64,
            quantizedKVStart: 0,
            maxKVSize: nil,
            topP: 0.95,
            temperature: 0.8,
            repetitionPenalty: 1.1,
            repetitionContextSize: 256,
            contextLength: 32768,
            maxTokens: 8192
        )
    }
}

/// Supported AI provider types.
public enum ProviderType: String, CaseIterable, Codable {
    case openai = "openai"
    case githubCopilot = "github-copilot"
    case deepseek = "deepseek"
    case gemini = "gemini"
    case minimax = "minimax"
    case openrouter = "openrouter"
    case localLlama = "local-llama"
    case localMLX = "local-mlx"
    case remoteLlama = "remote-llama"
    case ollamaCloud = "ollama-cloud"
    case zai = "zai"
    case zaiCoding = "zai-coding"
    case cheaperInference = "cheaper-inference"
    case apiRoute = "api-route"
    /// MartLLM (formerly UberLLM). The raw value stays "uberllm": it is the stored
    /// provider id (UserDefaults config key, Keychain item, `uberllm/...` model ids
    /// in saved conversations), so setups made before the rename keep working.
    case martLLM = "uberllm"
    case hopscotch = "hopscotch"
    case custom = "custom"

    /// The pre-rename case name, kept so code written against it still compiles.
    @available(*, deprecated, renamed: "martLLM")
    public static var uberLLM: ProviderType { .martLLM }

    public var displayName: String {
        switch self {
        case .openai: return "OpenAI"
        case .githubCopilot: return "GitHub Copilot"
        case .deepseek: return "DeepSeek"
        case .gemini: return "Google Gemini"
        case .minimax: return "MiniMax"
        case .openrouter: return "OpenRouter"
        case .localLlama: return "Local Models (llama.cpp)"
        case .localMLX: return "Local Models (MLX)"
        case .remoteLlama: return "Remote llama.cpp"
        case .ollamaCloud: return "Ollama Cloud"
        case .zai: return "Z.AI (Chat)"
        case .zaiCoding: return "Z.AI (Coding)"
        case .cheaperInference: return "Cheaper Inference"
        case .apiRoute: return "API Route"
        case .martLLM: return "MartLLM"
        case .hopscotch: return "Hopscotch"
        case .custom: return "Custom"
        }
    }

    public var defaultIdentifier: String {
        return rawValue
    }

    /// Normalized provider name for user-facing model identifiers (lowercase, underscores) e.g., "GitHub Copilot" → "github_copilot".
    public var normalizedProviderName: String {
        switch self {
        case .openai: return "openai"
        case .githubCopilot: return "github_copilot"
        case .deepseek: return "deepseek"
        case .gemini: return "gemini"
        case .minimax: return "minimax"
        case .openrouter: return "openrouter"
        case .localLlama: return "llama"
        case .localMLX: return "mlx"
        case .remoteLlama: return "remote_llama"
        case .ollamaCloud: return "ollama_cloud"
        case .zai: return "zai"
        case .zaiCoding: return "zai_coding"
        case .cheaperInference: return "cheaper_inference"
        case .apiRoute: return "api_route"
        case .martLLM: return "uberllm"  // = the stored provider id, so `uberllm/...` hints keep routing
        case .hopscotch: return "hopscotch"
        case .custom: return "custom"
        }
    }

    public var requiresApiKey: Bool {
        switch self {
        case .localLlama, .localMLX, .remoteLlama: return false
        case .openai, .githubCopilot, .deepseek, .gemini, .minimax, .openrouter, .ollamaCloud, .zai, .zaiCoding, .cheaperInference, .apiRoute, .martLLM, .hopscotch, .custom: return true
        }
    }

    /// Whether an API key is accepted but not mandatory.
    ///
    /// `llama-server` only enforces `Authorization` when started with `--api-key`,
    /// so a self-hosted endpoint is reachable with no credentials at all. Requiring
    /// a key here previously meant such an endpoint could never be registered.
    /// Providers in this group still send the key when the user supplies one.
    public var supportsOptionalApiKey: Bool {
        switch self {
        case .remoteLlama: return true
        default: return false
        }
    }

    /// Whether the configuration UI should offer an API key field.
    public var showsApiKeyField: Bool {
        return requiresApiKey || supportsOptionalApiKey
    }

    public var defaultBaseURL: String? {
        switch self {
        case .openai: return "https://api.openai.com/v1"
        case .githubCopilot: return "https://api.githubcopilot.com"
        case .deepseek: return "https://api.deepseek.com/v1"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta"
        case .minimax: return "https://api.minimax.io/v1"
        case .openrouter: return "https://openrouter.ai/api/v1"
        case .ollamaCloud: return "https://ollama.com/v1"
        case .zai: return "https://api.z.ai/api/paas/v4"
        case .zaiCoding: return "https://api.z.ai/api/coding/paas/v4"
        case .cheaperInference: return "https://api.cheaperinference.com/v1"
        case .apiRoute: return "https://global.api-route.com/v1"
        case .martLLM: return "https://api.martllm.com/v1"
        case .hopscotch: return "https://api.hopscotchlabs.ai/v1"
        case .localLlama, .localMLX, .remoteLlama, .custom: return nil
        }
    }

    /// The "owned_by" string used in `ServerOpenAIModel` responses.
    /// Derived from the provider type so `getAvailableModels` can be a
    /// protocol-extension default instead of being copy-pasted by every provider.
    public var modelOwner: String {
        switch self {
        case .openai: return "openai"
        case .githubCopilot: return "github-copilot"
        case .deepseek: return "deepseek"
        case .gemini: return "google"
        case .minimax: return "minimax"
        case .openrouter: return "openrouter"
        case .localLlama: return "llama"
        case .localMLX: return "mlx"
        case .remoteLlama: return "remote-llama"
        case .ollamaCloud: return "ollama"
        case .zai, .zaiCoding: return "zai"
        case .cheaperInference: return "cheaper-inference"
        case .apiRoute: return "api-route"
        case .martLLM: return "martllm"
        case .hopscotch: return "hopscotch"
        case .custom: return "custom"
        }
    }

    public var defaultModels: [String] {
        switch self {
        case .openai:
            return ["gpt-4", "gpt-4-turbo", "gpt-3.5-turbo"]
        case .githubCopilot:
            return ["copilot-chat"]

        case .deepseek:
            return ["deepseek-chat", "deepseek-coder"]

        case .gemini:
            return []

        case .minimax:
            return ["MiniMax-M3", "MiniMax-M2.7", "MiniMax-M2.7-highspeed", "MiniMax-M2.5", "MiniMax-M2.5-highspeed", "MiniMax-M2.1", "MiniMax-M2.1-highspeed", "M2-her"]

        case .openrouter:
            return []

        case .localLlama:
            return []
        case .localMLX:
            return []
        case .remoteLlama:
            return []
        case .ollamaCloud:
            return ["gemma4:31b", "llama3.1:70b", "qwen2.5:72b"]
        case .zai:
            return ["glm-5.1", "glm-4.9"]
        case .zaiCoding:
            return ["glm-5.1", "glm-4.9"]
        case .cheaperInference:
            return ["gpt-5.4-mini", "gpt-5.4", "claude-sonnet-5", "deepseek-v4-flash", "glm-5.3"]
        case .apiRoute:
            return []
        case .martLLM:
            return ["gpt-5.4-mini", "gpt-5.4", "claude-sonnet-5", "deepseek-v4.1-flash", "glm-5.3"]
        case .hopscotch:
            return ["z-ai/glm-5.3", "z-ai/glm-5.3-flash", "google-aistudio/gemini-4-neon"]
        case .custom:
            return []
        }
    }

    /// Default max output tokens (max generation length) for this provider type.
    /// CRITICAL FIX: Previously the ProviderConfigurationSheet hard-coded "2048"
    /// for all provider types, which was wrong for most providers. These values
    /// are based on each model family's typical output token limits.
    public var defaultMaxOutputTokens: Int {
        switch self {
        case .openai: return 8192      // GPT-4 family
        case .githubCopilot: return 8192  // Supports GPT-4, Claude, etc.
        case .deepseek: return 8192    // DeepSeek-Chat
        case .gemini: return 8192      // Gemini 1.5
        case .minimax: return 131072   // MiniMax M3 supports long output
        case .openrouter: return 8192  // Varies by model, reasonable default
        case .localLlama: return 32768 // Local models can produce long output
        case .localMLX: return 32768   // Local models can produce long output
        case .remoteLlama: return 32768 // Remote llama.cpp can produce long output
        case .ollamaCloud: return 8192
        case .zai: return 8192
        case .zaiCoding: return 8192
        case .cheaperInference: return 8192  // Varies by model, reasonable default
        case .apiRoute: return 8192
        case .martLLM: return 8192  // Varies by model, reasonable default
        case .hopscotch: return 8192  // Varies by model, reasonable default
        case .custom: return 4096      // Conservative default for unknown providers
        }
    }

    /// Default temperature for this provider type.
    public var defaultTemperature: Double {
        switch self {
        case .openai: return 0.7
        case .githubCopilot: return 0.2   // More deterministic for coding tasks
        case .deepseek: return 0.7
        case .gemini: return 0.7
        case .minimax: return 0.7
        case .openrouter: return 0.7
        case .localLlama: return 0.7
        case .localMLX: return 0.8       // MLX uses 0.8 per its balanced config
        case .remoteLlama: return 0.7
        case .ollamaCloud: return 0.7
        case .zai: return 1.0            // Z.AI recommended temp
        case .zaiCoding: return 1.0
        case .cheaperInference: return 0.7
        case .apiRoute: return 0.7
        case .martLLM: return 0.7
        case .hopscotch: return 0.7
        case .custom: return 0.7
        }
    }

    /// Default timeout in seconds for this provider type.
    public var defaultTimeoutSeconds: Int {
        switch self {
        case .localLlama, .localMLX: return 300  // Local models can be slow
        case .remoteLlama: return 300            // Remote servers may be slow
        case .openai, .githubCopilot, .deepseek, .gemini, .minimax, .openrouter: return 30
        case .ollamaCloud: return 60
        case .zai, .zaiCoding: return 30
        case .cheaperInference: return 60
        case .apiRoute: return 60
        case .martLLM: return 60
        case .hopscotch: return 60
        case .custom: return 30
        }
    }

    /// Default retry count for this provider type.
    public var defaultRetryCount: Int {
        switch self {
        case .localLlama, .localMLX: return 3  // Local models may need retries
        case .remoteLlama: return 3            // Remote servers may be flaky
        case .openai, .githubCopilot, .deepseek, .gemini, .minimax, .openrouter: return 2
        case .ollamaCloud: return 3
        case .zai, .zaiCoding: return 2
        case .cheaperInference: return 3
        case .apiRoute: return 3
        case .martLLM: return 3
        case .hopscotch: return 3
        case .custom: return 2
        }
    }

    public var icon: String {
        switch self {
        case .openai:
            return "cpu"
        case .githubCopilot:
            return "arrow.triangle.branch"
        case .deepseek:
            return "d.circle.fill"

        case .gemini:
            return "g.circle.fill"

        case .minimax:
            return "m.circle.fill"

        case .openrouter:
            return "arrow.triangle.merge"

        case .localLlama:
            return "laptopcomputer"
        case .localMLX:
            return "flame"
        case .remoteLlama:
            return "server.rack"
        case .ollamaCloud:
            return "cloud"
        case .zai:
            return "z.circle.fill"
        case .zaiCoding:
            return "z.circle.fill"
        case .cheaperInference:
            return "c.circle.fill"
        case .apiRoute:
            return "arrow.triangle.swap"
        case .martLLM:
            return "m.square.fill"
        case .hopscotch:
            return "h.circle.fill"
        case .custom:
            return "network"
        }
    }

    public var iconColor: Color {
        switch self {
        case .openai:
            return .green
        case .githubCopilot:
            return .purple

        case .deepseek:
            return .red

        case .gemini:
            return .blue

        case .minimax:
            return .mint

        case .openrouter:
            return .teal

        case .localLlama:
            return .cyan

        case .localMLX:
            return .orange
        case .remoteLlama:
            return .indigo
        case .ollamaCloud:
            return .gray
        case .zai:
            return .yellow
        case .zaiCoding:
            return .yellow
        case .cheaperInference:
            return .pink
        case .apiRoute:
            return .blue
        case .martLLM:
            return .brown
        case .hopscotch:
            return .orange

        case .custom:
            return .secondary
        }
    }
}

// MARK: - Server Configuration

public struct ServerConfiguration: Codable {
    public let port: Int
    public let enableSSL: Bool
    public let logLevel: String

    public init(port: Int = 8080, enableSSL: Bool = false, logLevel: String = "info") {
        self.port = port
        self.enableSSL = enableSSL
        self.logLevel = logLevel
    }
}

// MARK: - User Configuration

/// General user preferences and identity information.
public struct UserConfiguration: Codable {
    /// User's name for git commits (optional, uses system git config if not set).
    public let userName: String?
    /// User's email for git commits (optional, uses system git config if not set).
    public let userEmail: String?

    public init(userName: String? = nil, userEmail: String? = nil) {
        self.userName = userName
        self.userEmail = userEmail
    }

    /// Default configuration with placeholder values.
    public static var `default`: UserConfiguration {
        UserConfiguration(
            userName: nil,
            userEmail: nil
        )
    }
}

// MARK: - Provider Defaults

public struct ProviderDefaults: Codable {
    public let baseURL: String?
    public let maxTokens: Int?
    public let temperature: Double?
    public let timeoutSeconds: Int?
    public let retryCount: Int?

    public init(baseURL: String? = nil,
               maxTokens: Int? = nil,
               temperature: Double? = nil,
               timeoutSeconds: Int? = nil,
               retryCount: Int? = nil) {
        self.baseURL = baseURL
        self.maxTokens = maxTokens
        self.temperature = temperature
        self.timeoutSeconds = timeoutSeconds
        self.retryCount = retryCount
    }
}
