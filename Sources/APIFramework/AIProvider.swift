// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import Foundation
import SwiftUI
import ConfigurationSystem

// MARK: - Model Capabilities

/// Represents the capabilities and parameters of a loaded model.
public struct ModelCapabilities {
    public let contextSize: Int
    public let maxTokens: Int
    public let supportsStreaming: Bool
    public let providerType: String
    public let modelName: String

    public init(
        contextSize: Int,
        maxTokens: Int,
        supportsStreaming: Bool,
        providerType: String,
        modelName: String
    ) {
        self.contextSize = contextSize
        self.maxTokens = maxTokens
        self.supportsStreaming = supportsStreaming
        self.providerType = providerType
        self.modelName = modelName
    }
}

/// Protocol defining the interface for all AI provider implementations.
@MainActor
public protocol AIProvider {
    /// Unique identifier for this provider instance.
    var identifier: String { get }

    /// Provider configuration.
    var config: ProviderConfiguration { get }

    /// Process a chat completion request and return OpenAI-compatible response.
    func processChatCompletion(_ request: OpenAIChatRequest) async throws -> ServerOpenAIChatResponse

    /// Process a streaming chat completion request.
    func processStreamingChatCompletion(_ request: OpenAIChatRequest) async throws -> AsyncThrowingStream<ServerOpenAIChatStreamChunk, Error>

    /// Get list of available models from this provider.
    func getAvailableModels() async throws -> ServerOpenAIModelsResponse

    /// Check if this provider supports a specific model.
    func supportsModel(_ model: String) -> Bool

    /// Validate provider configuration and authentication.
    func validateConfiguration() async throws -> Bool

    /// Load the model into memory and return its capabilities Only supported by local model providers (MLX, Llama) Remote providers should throw ProviderError.invalidRequest.
    func loadModel() async throws -> ModelCapabilities

    /// Check if the model is currently loaded in memory Always returns false for remote providers.
    func getLoadedStatus() async -> Bool

    /// Unload the model from memory No-op for remote providers.
    func unload() async

    /// Context window sizes this provider can report, keyed by model name.
    ///
    /// Required, with no default. A default returning an empty dictionary let
    /// seven of fifteen providers claim to have answered while saying nothing,
    /// and empty is indistinguishable downstream from "the server reported
    /// nothing" - so SAM silently budgeted against an assumed context size.
    ///
    /// Implementations must return what the provider actually states, and an
    /// empty dictionary when it states nothing. Inventing a number here is what
    /// produced a 262k server reporting 4k. `ModelDefaults` is the single place
    /// assumptions live, and they are applied by callers that log them.
    func fetchModelCapabilities() async throws -> [String: Int]

    /// Where this provider runs inference. See `ProviderDeployment`.
    var deployment: ProviderDeployment { get }
}

// MARK: - Provider classification

/// Where inference actually runs, and therefore where capability data comes from.
///
/// Classification used be `String(describing: type(of: provider))` combined with
/// `.contains("LlamaProvider")`. `RemoteLlamaProvider` contains `LlamaProvider`
/// as a substring, so every remote llama.cpp server was classified as a local
/// model. ChatWidget then skipped the server query entirely and fell through to
/// its "context unknown" default of 4096 - which is why a server hosting 262k of
/// context displayed 4k. EndpointManager fixed its own copy of that check and
/// documented why; the ChatWidget copy survived the fix.
///
/// An enum makes the substring mistake impossible to express.
public enum ProviderDeployment: String, Sendable, CaseIterable {
    /// GGUF model loaded in-process via llama.cpp.
    case localLlama
    /// MLX model loaded in-process.
    case localMLX
    /// OpenAI-compatible inference server on the network.
    case remoteServer
    /// Hosted API.
    case cloudAPI

    /// Inference runs on this machine, so capabilities come from model files
    /// rather than a network endpoint.
    public var isLocal: Bool {
        self == .localLlama || self == .localMLX
    }
}

/// Default implementation for the classification member.
///
/// Deliberately does NOT default `fetchModelCapabilities`. It used to return an
/// empty dictionary here, which is what let providers quietly opt out of
/// reporting context sizes.
public extension AIProvider {
    /// Deployment derived from the concrete type by exact match.
    ///
    /// One switch, so a provider cannot be misclassified by name similarity.
    /// Override only when a class is subclassed with a different deployment.
    var deployment: ProviderDeployment {
        switch self {
        case is LlamaProvider:
            return .localLlama
        case is MLXProvider:
            return .localMLX
        case is RemoteLlamaProvider:
            return .remoteServer
        default:
            return .cloudAPI
        }
    }
}

// MARK: - Load Balancing

/// Protocol for load balancing strategies.
@MainActor
public protocol LoadBalancer {
    func selectProvider(from providers: [AIProvider]) async -> AIProvider
}

/// Round-robin load balancing implementation.
public class RoundRobinLoadBalancer: LoadBalancer {
    private var currentIndex: Int = 0

    public init() {}

    public func selectProvider(from providers: [AIProvider]) async -> AIProvider {
        defer {
            currentIndex = (currentIndex + 1) % providers.count
        }
        return providers[currentIndex]
    }
}

/// Weighted round-robin load balancing Distributes requests across providers based on assigned weights.
public class WeightedLoadBalancer: LoadBalancer {
   private var weights: [String: Int] = [:]
   private var currentWeights: [String: Int] = [:]

   public init(weights: [String: Int] = [:]) {
       self.weights = weights
   }

   public func selectProvider(from providers: [AIProvider]) async -> AIProvider {
        // Weighted round-robin: track effective weights, select highest, decrement.
        // When all weights are depleted, reset to original weights.
        if currentWeights.isEmpty {
            for provider in providers {
                currentWeights[provider.identifier] = weights[provider.identifier] ?? 1
            }
        }
        
        // Find provider with highest current weight
        var bestProvider = providers[0]
        var bestWeight = currentWeights[bestProvider.identifier] ?? 0
        for provider in providers {
            let w = currentWeights[provider.identifier] ?? 0
            if w > bestWeight {
                bestWeight = w
                bestProvider = provider
            }
        }
        
        // Decrement selected provider's weight
        currentWeights[bestProvider.identifier] = bestWeight - 1
        
        // Check if all weights are zero, reset if so
        if currentWeights.values.allSatisfy({ $0 <= 0 }) {
            currentWeights.removeAll()
        }
        
        return bestProvider
   }
}

// MARK: - Provider Response Normalization

/// Utility for converting different provider response formats to OpenAI format.
public struct ResponseNormalizer {

    /// Normalize provider-specific response to OpenAI format.
    public static func normalizeResponse(
        providerResponse: Any,
        providerType: ProviderType,
        requestModel: String,
        requestId: String
    ) throws -> ServerOpenAIChatResponse {

        switch providerType {
        case .openai, .localLlama, .localMLX, .remoteLlama, .gemini, .openrouter, .minimax, .ollamaCloud, .zai, .zaiCoding, .cheaperInference, .apiRoute, .martLLM, .hopscotch:
            /// Already in OpenAI format or uses OpenAI format.
            if let openAIResponse = providerResponse as? ServerOpenAIChatResponse {
                return openAIResponse
            }

        case .githubCopilot:
            return try normalizeGitHubCopilotResponse(providerResponse, requestModel: requestModel, requestId: requestId)

        case .deepseek:
            return try normalizeDeepSeekResponse(providerResponse, requestModel: requestModel, requestId: requestId)

        case .custom:
            return try normalizeCustomResponse(providerResponse, requestModel: requestModel, requestId: requestId)
        }

        throw ProviderError.responseNormalizationFailed("Unsupported response format from \(providerType)")
    }

    // MARK: - Provider-Specific Normalization

    /// Normalize GitHub Copilot Chat responses to OpenAI format GitHub Copilot may use extended response fields not in the OpenAI spec.
   private static func normalizeGitHubCopilotResponse(_ response: Any, requestModel: String, requestId: String) throws -> ServerOpenAIChatResponse {
        // If response is already in OpenAI format, pass it through
        if let openAIResponse = response as? ServerOpenAIChatResponse {
            return openAIResponse
        }
        // Fallback: return a properly structured response indicating normalization is needed
        throw ProviderError.responseNormalizationFailed("GitHub Copilot response format not recognized - expected OpenAI-compatible format")
   }

    /// Normalize DeepSeek API responses to OpenAI format DeepSeek uses an OpenAI-compatible API but may have minor differences.
   private static func normalizeDeepSeekResponse(_ response: Any, requestModel: String, requestId: String) throws -> ServerOpenAIChatResponse {
        // DeepSeek uses OpenAI-compatible API - pass through if already in correct format
       if let openAIResponse = response as? ServerOpenAIChatResponse {
           return openAIResponse
       }

        throw ProviderError.responseNormalizationFailed("DeepSeek response format not recognized - expected OpenAI-compatible format")
   }

    /// Normalize custom provider responses to OpenAI format Users can configure arbitrary API endpoints as custom providers.
   private static func normalizeCustomResponse(_ response: Any, requestModel: String, requestId: String) throws -> ServerOpenAIChatResponse {
        // Custom providers should return OpenAI-compatible format
        if let openAIResponse = response as? ServerOpenAIChatResponse {
            return openAIResponse
        }
        throw ProviderError.responseNormalizationFailed("Custom provider response format not recognized - configure provider to use OpenAI-compatible format")
   }
}

// MARK: - Provider Errors

public enum ProviderError: LocalizedError {
    case authenticationFailed(String)
    case authRecoverable(String)  // Token was refreshed, caller should retry
    case invalidConfiguration(String)
    case networkError(String)
    case modelNotSupported(String)
    case responseNormalizationFailed(String)
    case rateLimitExceeded(String)
    case quotaExceeded(String)
    case invalidRequest(String)

    public var errorDescription: String? {
        switch self {
        case .authenticationFailed(let message):
            return "Authentication failed: \(message)"

        case .authRecoverable(let message):
            return "Authentication recovered: \(message)"

        case .invalidConfiguration(let message):
            return "Invalid configuration: \(message)"

        case .networkError(let message):
            return "Network error: \(message)"

        case .modelNotSupported(let message):
            return "Model not supported: \(message)"

        case .responseNormalizationFailed(let message):
            return "Response normalization failed: \(message)"

        case .rateLimitExceeded(let message):
            return "Rate limit exceeded: \(message)"

        case .quotaExceeded(let message):
            return "Quota exceeded: \(message)"

        case .invalidRequest(let message):
            return "Invalid request: \(message)"
        }
    }
    
    /// Whether this error indicates the token was refreshed and a retry should succeed
    public var isAuthRecoverable: Bool {
        if case .authRecoverable = self { return true }
        return false
    }

    /// Whether this error is a malformed request the provider refused to process.
    /// Retrying the same request unchanged just burns quota.
    public var isInvalidRequest: Bool {
        if case .invalidRequest = self { return true }
        return false
    }

    /// Classify an HTTP failure into the matching case.
    ///
    /// 429 is a rate limit and is retryable, other 4xx are malformed requests
    /// (retrying them unchanged just burns quota), and 5xx plus transport
    /// failures are transient network problems. The provider's response body is
    /// carried along so the actual reason stays visible instead of being
    /// flattened into "status 400".
    public static func fromHTTPStatus(_ statusCode: Int, body: String, provider: String) -> ProviderError {
        let detail = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = detail.isEmpty ? "" : ": \(detail.prefix(300))"
        switch statusCode {
        case 429:
            return .rateLimitExceeded("\(provider) rate limited (status \(statusCode))\(suffix)")
        case 400...499:
            return .invalidRequest("\(provider) rejected the request (status \(statusCode))\(suffix)")
        default:
            return .networkError("\(provider) returned status \(statusCode)\(suffix)")
        }
    }
}
