// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import Foundation
import ConversationEngine
import ConfigurationSystem
import MCPFramework
import Logging
import SecurityFramework
extension Notification.Name {
    /// Posted when providers/endpoints are reloaded and available models may have changed.
    public static let endpointManagerDidReloadProviders = Notification.Name("com.sam.endpointmanager.providersReloaded")

    /// Posted when local models are scanned and new models are available.
    public static let endpointManagerDidUpdateModels = Notification.Name("com.sam.endpointmanager.modelsUpdated")

    /// Posted when a provider hits rate limit and is waiting to retry.
    public static let providerRateLimitHit = Notification.Name("com.sam.provider.rateLimitHit")
    
    /// Posted when rate limit retry is complete and request is being retried.
    public static let providerRateLimitRetrying = Notification.Name("com.sam.provider.rateLimitRetrying")
}

/// Comprehensive endpoint manager for multi-provider AI integrations Handles routing requests to different AI providers (OpenAI, GitHub Copilot, DeepSeek, custom) with fallback chains, load balancing, and response normalization to OpenAI format.
@MainActor
public class EndpointManager: ObservableObject {
    private let logger = Logging.Logger(label: "com.sam.endpointmanager")

    /// Provider instances.
    private var providers: [String: AIProvider] = [:]
    private var providerConfigs: [String: ProviderConfiguration] = [:]

    /// Load balancing and fallback.
    private var loadBalancer: LoadBalancer = RoundRobinLoadBalancer()
    private var fallbackChains: [String: [String]] = [:]

    /// A capability table plus when it was learned.
    private struct CachedCapabilities {
        let table: [String: Int]
        let fetchedAt: Date
    }

    /// Remote llama.cpp context sizes, keyed by provider identifier.
    ///
    /// Several llama.cpp servers can be configured at once with different
    /// context windows. Keying by model name alone let whichever server was
    /// queried first answer for all of them.
    private var remoteLlamaCapabilityCache: [String: CachedCapabilities] = [:]
    private let remoteLlamaCacheValidityDuration: TimeInterval = 3600  // 1 hour

    /// GitHub Copilot model metadata lookup cache (category + vendor)
    /// Cache expires after 10 minutes
    private var metadataCache: [String: (result: (category: String?, vendor: String?)?, timestamp: Date)] = [:]
    private let metadataCacheExpiration: TimeInterval = 600  /// 10 minutes

    /// Dependencies.
    private let conversationManager: ConversationManager

    public init(conversationManager: ConversationManager) {
        self.conversationManager = conversationManager
        loadProviderConfigurations()
        logger.debug("DEBUG: loadProviderConfigurations completed")
        logger.debug("EndpointManager initialized (providers will be set up after credential store is ready)")

        /// Prefetch GitHub Copilot model metadata so it's available when user opens model picker
        prefetchGitHubCopilotMetadata()

    }

    /// Asynchronously initialize the endpoint manager — sets up provider instances
    /// after the credential store is ready. Must be called after CredentialStore
    /// has completed its migration so that API keys are available in Keychain.
    public func initialize() async {
        await setupProviders()
        logger.debug("EndpointManager fully initialized with \(self.providers.count) providers")
    }

    // MARK: - Public Interface

    /// Get model capabilities (context sizes) from GitHub Copilot API Returns dictionary of modelId -> max_input_tokens.
    public func getGitHubCopilotModelCapabilities() async throws -> [String: Int]? {
        guard let githubProvider = providers.values.first(where: { $0.config.providerType == .githubCopilot }) as? GitHubCopilotProvider else {
            return nil
        }

        return try await githubProvider.fetchModelCapabilities()
    }
    
    /// Check if GitHub Copilot provider has authentication configured
    /// Returns true if device flow token or manual API key is available
    public func hasGitHubCopilotAuthentication() async -> Bool {
        guard let githubProvider = providers.values.first(where: { $0.config.providerType == .githubCopilot }) as? GitHubCopilotProvider else {
            return false
        }
        
        return await githubProvider.hasAuthentication()
    }
    
    /// Clear the GitHub Copilot capabilities cache to force a fresh fetch
    public func clearGitHubCopilotCapabilitiesCache() async throws {
        guard let githubProvider = providers.values.first(where: { $0.config.providerType == .githubCopilot }) as? GitHubCopilotProvider else {
            return
        }
        
        await githubProvider.clearCapabilitiesCache()
    }
    
    /// Get model capabilities (context sizes) from Gemini API Returns dictionary of modelId -> inputTokenLimit.
    public func getGeminiModelCapabilities() async throws -> [String: Int]? {
        guard let geminiProvider = providers.values.first(where: { $0.config.providerType == .gemini }) as? GeminiProvider else {
            return nil
        }

        return try await geminiProvider.fetchModelCapabilities()
    }

    /// Get comprehensive model capabilities for API exposure
    /// Returns contextWindow, maxCompletionTokens, maxRequestTokens, category, and vendor for a given model
    /// This enables clients like CLIO to right-size their API requests
    public func getModelCapabilityData(for modelId: String) async -> (contextWindow: Int?, maxCompletionTokens: Int?, maxRequestTokens: Int?, category: String?, vendor: String?) {
        // Normalize model ID (remove provider prefix if present)
        let normalizedId = modelId.contains("/") ? String(modelId.split(separator: "/").last ?? "") : modelId

        // Try to get capabilities from various sources
        var contextWindow: Int? = nil
        var maxCompletionTokens: Int? = nil
        var category: String? = nil
        var vendor: String? = nil

        // 1. Check GitHub Copilot models
        if modelId.hasPrefix("github_copilot/") {
            if let capabilities = try? await getGitHubCopilotModelCapabilities() {
                contextWindow = capabilities[normalizedId] ?? capabilities[modelId]
            }
            // Get category/vendor for GitHub Copilot models
            if let info = getGitHubCopilotModelMetadata(modelId: normalizedId) ?? getGitHubCopilotModelMetadata(modelId: modelId) {
                category = info.category
                vendor = info.vendor
            }
        }
        // 2. Check Gemini models
        if modelId.hasPrefix("gemini/") {
            if let capabilities = try? await getGeminiModelCapabilities() {
                contextWindow = capabilities[normalizedId] ?? capabilities[modelId]
            }
        }

        // 2b. Check OpenRouter models — OpenRouter's /v1/models returns context_length
        // (not context_window). Without this branch, OpenRouter model IDs fall through
        // to getDefaultContextWindow, which doesn't recognize them, resulting in nil
        // context (displayed as 2048). Ported from CLIO commit 9b525cf.
        if contextWindow == nil, modelId.hasPrefix("openrouter/") {
            if let provider = getFirstProvider(ofType: OpenRouterProvider.self) {
                let capabilities = try? await provider.fetchModelCapabilities()
                contextWindow = capabilities?[normalizedId] ?? capabilities?[modelId]
            }
        }

        // CRITICAL FIX: Handle remote_llama/ models — fetch context sizes from the server.
        // Previously these models fell through to getDefaultContextWindow which
        // didn't recognize the prefix, resulting in nil context (displayed as 2048).
        // Now we call fetchModelCapabilities on the RemoteLlamaProvider to get the
        // server's actual configured context_length (e.g., 65k).
        if contextWindow == nil, modelId.hasPrefix("remote_llama/") {
            contextWindow = await getRemoteLlamaContextSize(for: modelId)
        }

        // 4. Apply known defaults for popular models
        if contextWindow == nil {
            contextWindow = getDefaultContextWindow(for: modelId)
        }

        // Calculate maxCompletionTokens (typically reserve for output)
        if let context = contextWindow {
            // Reserve 25% for output, 75% for input (reasonable default)
            maxCompletionTokens = context / 4
        }

        // Calculate maxRequestTokens (input limit)
        let maxRequestTokens: Int? = if let context = contextWindow, let completion = maxCompletionTokens {
            context - completion
        } else {
            nil
        }

        return (contextWindow, maxCompletionTokens, maxRequestTokens, category, vendor)
    }
    
    /// Assumed context window for a model the provider did not describe.
    ///
    /// A private table of name fragments whose numbers disagreed with the three
    /// others in the codebase (notably `remote_llama/` here returned 32_768 while
    /// TokenCounter returned 8192 for the same model). Replaced with a lookup into
    /// the shared `ModelDefaults` table so every caller assumes the same thing.
    private func getDefaultContextWindow(for modelId: String) -> Int? {
        ModelDefaults.contextWindow(forModel: modelId)
    }

    /// Get metadata for a specific GitHub Copilot model
    /// Returns (category, vendor) tuple or nil if not available
    /// Cached for 10 minutes to reduce log spam and provider calls
    public func getGitHubCopilotModelMetadata(modelId: String) -> (category: String?, vendor: String?)? {
        /// Check cache first
        if let cached = metadataCache[modelId] {
            /// Check if cache is still valid (within 10 minutes)
            if Date().timeIntervalSince(cached.timestamp) < metadataCacheExpiration {
                return cached.result
            }
        }

        /// Cache miss or expired - fetch from provider
        guard let githubProvider = providers.values.first(where: { $0.config.providerType == .githubCopilot }) as? GitHubCopilotProvider else {
            /// Cache the nil result to avoid repeated provider lookups
            metadataCache[modelId] = (result: nil, timestamp: Date())
            return nil
        }

        let result = githubProvider.getModelMetadata(modelId: modelId)

        /// Cache the result (whether nil or valid)
        metadataCache[modelId] = (result: result, timestamp: Date())

        return result
    }
    
    /// Get model category for a specific GitHub Copilot model
    /// Returns the model_picker_category (powerful/versatile/lightweight) or nil
    public func getGitHubCopilotModelCategory(modelId: String) -> String? {
        getGitHubCopilotModelMetadata(modelId: modelId)?.category
    }

    /// Get current quota information from GitHub Copilot provider
    /// Returns quota info for display in UI, or nil if not available
    public func getGitHubCopilotQuotaInfo() -> GitHubCopilotProvider.QuotaInfo? {
        guard let githubProvider = providers.values.first(where: { $0.config.providerType == .githubCopilot }) as? GitHubCopilotProvider else {
            return nil
        }
        return githubProvider.currentQuotaInfo
    }

    /// Prefetch GitHub Copilot model metadata in the background
    /// Called at startup and when providers are reloaded to ensure metadata is cached
    /// before the user opens the model picker
    public func prefetchGitHubCopilotMetadata() {
        Task {
            do {
                _ = try await getGitHubCopilotModelCapabilities()
                logger.debug("Successfully prefetched GitHub Copilot model metadata")
            } catch {
                logger.debug("GitHub Copilot metadata prefetch skipped: \(error.localizedDescription)")
            }
        }
    }

    /// Errors meaning "this endpoint just is not there right now": a server
    /// that is not running, or a saved configuration without a URL.
    private static func isExpectedUnavailability(_ error: Error) -> Bool {
        guard case let ProviderError.invalidConfiguration(message) = error else {
            if case let ProviderError.networkError(message) = error {
                return message.contains("Could not connect to the server")
                    || message.contains("Network is unreachable")
                    || message.contains("connection refused")
                    || message.localizedCaseInsensitiveContains("could not connect")
            }
            return false
        }
        return message.contains("requires a base URL")
    }

    // MARK: - Remote Llama Context Size

    /// Fetch and cache context sizes from the remote llama.cpp server.
    /// CRITICAL FIX: Previously, remoteLlama models had no way to get their context
    /// size — getAvailableModels dropped it, and getModelCapabilityData didn't handle
    /// the "remote_llama/" prefix. This method fetches from the server's /v1/models
    /// endpoint and caches the result for 1 hour.
    public func getRemoteLlamaContextSize(for modelId: String) async -> Int? {
        let baseModelName = modelId.split(separator: "/").last.map(String.init) ?? modelId

        // Resolve the provider that will actually serve this model. A single
        // process can hold several llama.cpp servers with different context
        // windows, so the cache is keyed by provider identifier - one shared
        // table let the first server queried answer for all of them.
        guard let provider = provider(forModel: modelId, requireUsableEndpoint: true) as? RemoteLlamaProvider
                ?? getFirstRemoteLlamaProvider() else {
            logger.debug("REMOTE_LLAMA_CONTEXT: No RemoteLlamaProvider found for '\(modelId)'")
            return nil
        }

        let cacheKey = provider.identifier

        if let cached = remoteLlamaCapabilityCache[cacheKey],
           Date().timeIntervalSince(cached.fetchedAt) < remoteLlamaCacheValidityDuration {
            if let cachedSize = LlamaServerCapabilities.lookup(baseModelName, in: cached.table) {
                logger.debug("REMOTE_LLAMA_CONTEXT: Cached \(cachedSize) tokens for '\(baseModelName)' from \(cacheKey)")
                return cachedSize
            }
        }

        do {
            let capabilities = try await provider.fetchModelCapabilities()
            remoteLlamaCapabilityCache[cacheKey] =
                CachedCapabilities(table: capabilities, fetchedAt: Date())

            logger.info("REMOTE_LLAMA_CONTEXT: Cached \(capabilities.count) keys from \(cacheKey)")

            if let ctx = LlamaServerCapabilities.lookup(baseModelName, in: capabilities) {
                logger.info("REMOTE_LLAMA_CONTEXT: '\(baseModelName)' -> \(ctx) tokens (from \(cacheKey))")
                return ctx
            }
            logger.warning("REMOTE_LLAMA_CONTEXT: '\(baseModelName)' not reported by \(cacheKey)")
            return nil
        } catch {
            logger.warning("REMOTE_LLAMA_CONTEXT: Failed to fetch capabilities from \(cacheKey): \(error)")
            return nil
        }
    }

    /// The provider that owns `modelId`, for classification.
    ///
    /// Mirrors the resolution of `getProviderTypeForModel` exactly: local models
    /// are registered under their own identifier, so an exact dictionary hit comes
    /// first, then a scan of configured model lists. Unlike
    /// `provider(forModel:)` this deliberately ignores `isEnabled` - asking what
    /// kind of model something is should not depend on whether the user currently
    /// has it switched on.
    public func ownerProvider(forModel modelId: String) -> AIProvider? {
        if let provider = providers[modelId] {
            return provider
        }
        let stripped = ModelDefaults.bareModelName(modelId)
        for (providerId, config) in providerConfigs
        where config.models.contains(modelId) || config.models.contains(stripped) {
            if let provider = providers[providerId] {
                return provider
            }
        }
        return nil
    }

    /// Where the provider serving `modelId` runs inference.
    ///
    /// Prefer this over `getProviderTypeForModel`, which returns a type name as a
    /// string and invites substring matching.
    public func deployment(forModel modelId: String) -> ProviderDeployment? {
        ownerProvider(forModel: modelId)?.deployment
    }

    /// The retry count configured on the provider that owns `modelId`, if any.
    ///
    /// Used by the orchestrator to honour a per-provider `retryCount` instead of
    /// the global `RetryPolicy.default`.
    public func retryCount(forModel modelId: String) -> Int? {
        ownerProvider(forModel: modelId)?.config.retryCount
    }

    /// Process NON-STREAMING chat completion (INTERNAL USE ONLY) ERROR: WARNING: This is for internal tool processing only, NOT user-facing responses SAM uses streaming-first architecture - user responses should use processStreamingChatCompletion.
    public func processChatCompletion(_ request: OpenAIChatRequest) async throws -> ServerOpenAIChatResponse {
        let requestId = UUID().uuidString.prefix(8)
        logger.warning("ENDPOINT_MANAGER: NON-STREAMING request [req:\(requestId)] - internal use only for model: \(request.model)")
        logger.debug("ENDPOINT_MANAGER_DEBUG: Processing chat completion [req:\(requestId)] for model: \(request.model)")

        /// Debug: List all available providers and their models.
        logger.debug("ENDPOINT_MANAGER_DEBUG: Available providers: \(self.providers.keys.sorted().joined(separator: ", "))")
        for (id, provider) in self.providers where provider.config.isEnabled {
            logger.debug("ENDPOINT_MANAGER_DEBUG: Provider \(id) supports models: \(provider.config.models.joined(separator: ", "))")
        }

        guard let provider = try await selectProvider(for: request.model, requestId: String(requestId)) else {
            logger.debug("ENDPOINT_MANAGER_DEBUG: No provider available for model: \(request.model)")
            throw EndpointManagerError.noProviderAvailable(model: request.model)
        }

        logger.debug("ENDPOINT_MANAGER_DEBUG: Selected provider \(provider.identifier) (type: \(type(of: provider))) for model: \(request.model)")

        do {
            let response = try await provider.processChatCompletion(request)
            logger.debug("Successfully processed request [req:\(requestId)] via \(provider.identifier)")
            return response
        } catch let error as ProviderError where error.isAuthRecoverable {
            // Token was refreshed - retry once with same provider
            logger.info("Auth recovered for provider \(provider.identifier) [req:\(requestId)], retrying non-streaming request")
            return try await provider.processChatCompletion(request)
        } catch {
            logger.error("Provider \(provider.identifier) failed for request [req:\(requestId)]: \(error)")

            /// Try fallback providers.
            if let fallbackProvider = try await selectFallbackProvider(for: request.model, excluding: provider.identifier, requestId: String(requestId)) {
                logger.debug("Attempting fallback to \(fallbackProvider.identifier) for request [req:\(requestId)]")
                return try await fallbackProvider.processChatCompletion(request)
            }

            throw error
        }
    }

    /// Process streaming chat completion request with automatic provider routing ARCHITECTURAL DESIGN: This method implements the core streaming logic for SAM's provider architecture.
    public func processStreamingChatCompletion(_ request: OpenAIChatRequest) async throws -> AsyncThrowingStream<ServerOpenAIChatStreamChunk, Error> {
        let requestId = UUID().uuidString.prefix(8)
        logger.debug("Processing streaming chat completion [req:\(requestId)] with provider-level streaming")

        guard let provider = try await selectProvider(for: request.model, requestId: String(requestId)) else {
            throw EndpointManagerError.noProviderAvailable(model: request.model)
        }

        logger.debug("Selected provider \(provider.identifier) for streaming model: \(request.model)")

        do {
            return try await provider.processStreamingChatCompletion(request)
        } catch let error as ProviderError where error.isAuthRecoverable {
            // Token was refreshed - retry once with same provider
            logger.info("Auth recovered for provider \(provider.identifier) [req:\(requestId)], retrying streaming request")
            return try await provider.processStreamingChatCompletion(request)
        } catch {
            logger.error("Provider \(provider.identifier) failed for streaming request [req:\(requestId)]: \(error)")

            /// Try fallback providers for streaming.
            if let fallbackProvider = try await selectFallbackProvider(for: request.model, excluding: provider.identifier, requestId: String(requestId)) {
                logger.debug("Attempting streaming fallback to \(fallbackProvider.identifier) for request [req:\(requestId)]")
                return try await fallbackProvider.processStreamingChatCompletion(request)
            }

            throw error
        }
    }

    /// Get list of available models from all providers.
    public func getAvailableModels() async throws -> ServerOpenAIModelsResponse {
        var allModels: [ServerOpenAIModel] = []

        /// Sorted so the list is the same on every launch. The `providers`
        /// dictionary has no order, and downstream dedupe keeps the first entry,
        /// so an arbitrary iteration order picked which provider a duplicated
        /// model name belonged to.
        for provider in providers.values.sorted(by: { $0.identifier < $1.identifier }) {
            do {
                let providerModels = try await provider.getAvailableModels()

                /// Prefix a bare catalogue id with the provider's normalized name.
                /// An id that already carries a segment (`vendor/model` from an
                /// aggregator, or a file path from a local server) is left alone -
                /// the provider listed it that way.
                let providerType = provider.config.providerType
                let normalizedProviderName = providerType.normalizedProviderName
                let prefixedModels = providerModels.data.map { model -> ServerOpenAIModel in
                    /// Only prefix if not already prefixed.
                    let newId = model.id.contains("/") ? model.id : "\(normalizedProviderName)/\(model.id)"
                    // CRITICAL FIX: Pass through contextWindow and other capability fields
                    // that were previously dropped when creating the prefixed model.
                    return ServerOpenAIModel(
                        id: newId,
                        object: model.object,
                        created: model.created,
                        ownedBy: model.ownedBy,
                        contextWindow: model.contextWindow,
                        maxCompletionTokens: model.maxCompletionTokens,
                        maxRequestTokens: model.maxRequestTokens,
                        category: model.category,
                        vendor: model.vendor
                    )
                }
                allModels.append(contentsOf: prefixedModels)
            } catch {
                /// A local server that is not running, or a provider saved
                /// without a base URL, is an expected startup condition - not
                /// something to warn about on every launch. Anything else
                /// (auth failures and so on) stays a warning.
                if Self.isExpectedUnavailability(error) {
                    logger.debug("Provider \(provider.identifier) not listing models right now: \(error)")
                } else {
                    logger.warning("Failed to get models from \(provider.identifier): \(error)")
                }
                /// Continue with other providers.
            }
        }

        logger.info("Retrieved \(allModels.count) total models from \(self.providers.count) providers")

        return ServerOpenAIModelsResponse(
            object: "list",
            data: allModels.sorted { $0.id < $1.id }
        )
    }

    /// Update provider configuration and reload if necessary.
    public func updateProviderConfiguration(_ config: ProviderConfiguration, for providerId: String) async {
        logger.debug("Updating configuration for provider: \(providerId)")

        providerConfigs[providerId] = config
        await saveProviderConfiguration(config, for: providerId)

        /// Recreate provider with new configuration.
        if let providerType = getProviderType(for: providerId) {
            providers[providerId] = createProvider(type: providerType, config: config)
            logger.debug("Recreated provider \(providerId) with updated configuration")
        }
    }

    // MARK: - Provider Management

    /// Whether a saved configuration is eligible to be instantiated as a provider.
    ///
    /// Single source of truth shared by `setupProviders()` and
    /// `reloadProviderConfigurations()`. The two paths used to disagree: launch
    /// gated saved providers on authentication, while a reload created every
    /// saved id unconditionally, so providers appeared after the first save
    /// that had never been present at launch.
    ///
    /// A provider is created iff it does not require a key, or a key is present,
    /// or (GitHub Copilot only) the user is signed in via the device flow.
    public static func shouldCreateProvider(for config: ProviderConfiguration) -> Bool {
        let providerType = config.providerType
        guard providerType.requiresApiKey else { return true }
        if let apiKey = config.apiKey, !apiKey.isEmpty { return true }
        return providerType == .githubCopilot && CopilotTokenStore.shared.isSignedIn
    }

    private func setupProviders() async {
        logger.debug("Setting up AI providers")

        /// Ensure CredentialStore is ready before fetching API keys.
        await CredentialStore.shared.waitUntilReady()

        /// Load providers from configuration or create defaults.
        logger.debug("Loading providers with default configurations")
        for providerType in ProviderType.allCases {
            let providerId = providerType.defaultIdentifier
            logger.debug("Setting up provider: \(providerId)")

            /// Load saved configuration or create default.
            var config = loadProviderConfiguration(for: providerId) ?? createDefaultConfiguration(for: providerType)

            /// Fetch API key from CredentialStore (Keychain).
            /// After credential migration, apiKey is no longer stored in UserDefaults JSON.
            if config.apiKey == nil {
                config.apiKey = await CredentialStore.shared.providerAPIKey(for: providerId)
            }

            /// Only create provider if it passes the shared authentication predicate.
            if Self.shouldCreateProvider(for: config) {
                providers[providerId] = createProvider(type: providerType, config: config)
                logger.debug("Provider \(providerId) loaded with \(config.models.count) models (enabled: \(config.isEnabled))")
            } else {
                logger.debug("Provider \(providerId) not loaded - requires API key")
            }
        }

        // Also check saved_provider_ids for any user-created provider IDs (may have timestamps)
        if let savedProviderIds = UserDefaults.standard.stringArray(forKey: "saved_provider_ids") {
            for savedProviderId in savedProviderIds {
                // Skip if we already loaded this provider
                if providers[savedProviderId] != nil {
                    continue
                }

                // Try to load configuration for this custom ID
                if let config = loadProviderConfiguration(for: savedProviderId) {
                    // Fetch API key from CredentialStore (Keychain) if not in config
                    var enrichedConfig = config
                    if enrichedConfig.apiKey == nil {
                        enrichedConfig.apiKey = await CredentialStore.shared.providerAPIKey(for: savedProviderId)
                    }
                    if Self.shouldCreateProvider(for: enrichedConfig) {
                        providers[savedProviderId] = createProvider(type: enrichedConfig.providerType, config: enrichedConfig)
                        providerConfigs[savedProviderId] = enrichedConfig
                        logger.debug("Loaded saved provider \(savedProviderId) with \(enrichedConfig.models.count) models")
                    } else {
                        logger.debug("Saved provider \(savedProviderId) not loaded - requires API key")
                    }
                }
            }
        }

        logger.debug("Setup complete. Active providers: \(self.providers.keys.sorted().joined(separator: ", "))")
    }

    /// Fetch model capabilities from GitHub Copilot /models API and update TokenCounter This provides accurate context sizes for all GitHub Copilot models.
    private func fetchGitHubCopilotModelCapabilities() async {
        logger.debug("Fetching model capabilities from GitHub Copilot API")

        /// Find GitHub Copilot provider.
        guard let githubProvider = providers.values.first(where: { $0.config.providerType == .githubCopilot }) as? GitHubCopilotProvider else {
            logger.warning("GitHub Copilot provider not available - skipping model capabilities fetch")
            return
        }

        do {
            let capabilities = try await githubProvider.fetchModelCapabilities()

            /// Get tokenCounter from AgentOrchestrator We need to pass this to AgentOrchestrator's tokenCounter.
            logger.debug("Fetched capabilities for \(capabilities.count) models from GitHub Copilot API")

            /// Log API-provided context sizes (especially important discrepancies).
            for (modelId, contextSize) in capabilities.sorted(by: { $0.key < $1.key }) {
                logger.debug("  Model '\(modelId)': \(contextSize) tokens (from API)")

                /// Highlight important discrepancies.
                if modelId.contains("claude-3.5") && contextSize != 200000 {
                    logger.warning("  claude-3.5-sonnet: API reports \(contextSize) tokens (not hardcoded 200k!)")
                }
            }

            /// Note: TokenCounter instance is in AgentOrchestrator We'll need to update AgentOrchestrator to call this.

        } catch {
            logger.error("Failed to fetch GitHub Copilot model capabilities: \(error)")
            logger.warning("Falling back to hardcoded context sizes")
        }
    }

    private func createDefaultConfiguration(for providerType: ProviderType) -> ProviderConfiguration {
        logger.debug("Creating default configuration for \(providerType.defaultIdentifier)")

        switch providerType {
        case .githubCopilot:
            return ProviderConfiguration(
                providerId: "github-copilot",
                providerType: .githubCopilot,
                isEnabled: false,
                baseURL: nil,  // Resolved dynamically from user profile at request time
                models: []
            )

        case .openai:
            return ProviderConfiguration(
                providerId: "openai",
                providerType: .openai,
                isEnabled: false,
                baseURL: "https://api.openai.com/v1",
                models: []
            )

        case .deepseek:
            return ProviderConfiguration(
                providerId: "deepseek",
                providerType: .deepseek,
                isEnabled: false,
                baseURL: "https://api.deepseek.com/v1",
                models: []
            )

        case .gemini:
            return ProviderConfiguration(
                providerId: "gemini",
                providerType: .gemini,
                isEnabled: false,
                baseURL: "https://generativelanguage.googleapis.com/v1beta",
                models: []
            )

        case .minimax:
            return ProviderConfiguration(
                providerId: "minimax",
                providerType: .minimax,
                isEnabled: false,
                baseURL: "https://api.minimax.io/v1",
                models: ["MiniMax-M3", "MiniMax-M2.7", "MiniMax-M2.7-highspeed", "MiniMax-M2.5", "MiniMax-M2.5-highspeed", "MiniMax-M2.1", "MiniMax-M2.1-highspeed"],
                maxTokens: 131072,
                temperature: 0.7
            )

        case .openrouter:
            return ProviderConfiguration(
                providerId: "openrouter",
                providerType: .openrouter,
                isEnabled: false,
                baseURL: "https://openrouter.ai/api/v1",
                models: []
            )

        case .remoteLlama:
            return ProviderConfiguration(
                providerId: "remote-llama",
                providerType: .remoteLlama,
                isEnabled: false,
                baseURL: nil,
                models: [],
                // CRITICAL FIX: Set provider-type-specific maxTokens default (was nil -> 2048 in UI)
                maxTokens: ProviderType.remoteLlama.defaultMaxOutputTokens,
                temperature: ProviderType.remoteLlama.defaultTemperature
            )

        case .ollamaCloud:
            return ProviderConfiguration(
                providerId: "ollama-cloud",
                providerType: .ollamaCloud,
                isEnabled: false,
                baseURL: "https://ollama.com/v1",
                models: ["gemma4:31b", "llama3.1:70b", "qwen2.5:72b"],
                maxTokens: 131072,
                temperature: 0.7
            )

        case .zai:
            return ProviderConfiguration(
                providerId: "zai",
                providerType: .zai,
                isEnabled: false,
                baseURL: "https://api.z.ai/api/paas/v4",
                models: ["glm-5.1", "glm-4.9"],
                maxTokens: 131072,
                temperature: 1.0
            )

        case .zaiCoding:
            return ProviderConfiguration(
                providerId: "zai-coding",
                providerType: .zaiCoding,
                isEnabled: false,
                baseURL: "https://api.z.ai/api/coding/paas/v4",
                models: ["glm-5.1", "glm-4.9"],
                maxTokens: 131072,
                temperature: 1.0
            )

        case .cheaperInference:
            return ProviderConfiguration(
                providerId: "cheaper-inference",
                providerType: .cheaperInference,
                isEnabled: false,
                baseURL: "https://api.cheaperinference.com/v1",
                models: ProviderType.cheaperInference.defaultModels,
                maxTokens: ProviderType.cheaperInference.defaultMaxOutputTokens,
                temperature: ProviderType.cheaperInference.defaultTemperature
            )

        case .apiRoute:
            return ProviderConfiguration(
                providerId: ProviderType.apiRoute.defaultIdentifier,
                providerType: .apiRoute,
                isEnabled: false,
                baseURL: ProviderType.apiRoute.defaultBaseURL,
                models: ProviderType.apiRoute.defaultModels,
                maxTokens: ProviderType.apiRoute.defaultMaxOutputTokens,
                temperature: ProviderType.apiRoute.defaultTemperature
            )

        case .martLLM:
            return ProviderConfiguration(
                providerId: ProviderType.martLLM.defaultIdentifier,
                providerType: .martLLM,
                isEnabled: false,
                baseURL: ProviderType.martLLM.defaultBaseURL,
                models: ProviderType.martLLM.defaultModels,
                maxTokens: ProviderType.martLLM.defaultMaxOutputTokens,
                temperature: ProviderType.martLLM.defaultTemperature
            )

        case .custom:
            return ProviderConfiguration(
                providerId: "custom",
                providerType: .custom,
                isEnabled: false,
                baseURL: nil,
                models: []
            )
        }
    }

    private func createProvider(type: ProviderType, config: ProviderConfiguration) -> AIProvider? {
        switch type {
        case .openai:
            return OpenAIProvider(config: config)

        case .githubCopilot:
            return GitHubCopilotProvider(config: config)

        case .deepseek:
            return DeepSeekProvider(config: config)

        case .gemini:
            return GeminiProvider(config: config)

        case .minimax:
            return MiniMaxProvider(config: config)

        case .openrouter:
            return OpenRouterProvider(config: config)

        case .remoteLlama:
            return RemoteLlamaProvider(config: config)

        case .ollamaCloud:
            return OllamaCloudProvider(config: config)

        case .zai:
            return ZAIProvider(config: config)

        case .zaiCoding:
            return ZAIProvider(config: config)

        case .cheaperInference:
            return CheaperInferenceProvider(config: config)

        case .apiRoute:
            return ApiRouteProvider(config: config)
        case .martLLM:
            return MartLLMProvider(config: config)

        case .custom:
            return CustomProvider(config: config)
        }
    }
    // MARK: - Provider Selection

    private func selectProvider(for model: String, requestId: String) async throws -> AIProvider? {
        logger.debug("SELECT_PROVIDER: Searching for provider for model '\(model)' [req:\(requestId)]")

        /// Configured-model resolution goes through ModelRouting, the same path the
        /// capability lookups use. This function used to carry a second, older
        /// implementation that disagreed with it: it split only when the id held
        /// exactly one slash (so vendor ids lost their vendor), looked the hint up
        /// by exact identifier (underscore hints never matched hyphenated ids), and
        /// fell back to iterating the unordered `providers` dictionary, so the same
        /// model could land on a different provider from one launch to the next.
        let facts = providers.values.map {
            ProviderRoutingFacts(
                identifier: $0.identifier,
                isEnabled: $0.config.isEnabled,
                models: $0.config.models,
                hasBaseURL: $0.config.baseURL.map { !$0.isEmpty } ?? false
            )
        }

        if let identifier = ModelRouting.resolveProvider(forModel: model, providers: facts),
           let provider = providers[identifier] {
            logger.debug("SELECT_PROVIDER: resolved '\(model)' to '\(identifier)' [req:\(requestId)]")
            return provider
        }

        /// Pattern match (e.g. "gpt-*" -> OpenAI, "copilot-*" -> Copilot, "glm*" ->
        /// Z.AI) for providers that accept ids outside their configured list.
        /// Sorted so a tie does not depend on dictionary order.
        let matchedProviders = providers.values
            .filter { provider in provider.config.isEnabled && provider.supportsModel(model) }
            .sorted { $0.identifier < $1.identifier }

        if matchedProviders.isEmpty {
            logger.warning("No provider found for model \(model) [req:\(requestId)]")
            return nil
        }

        /// Use load balancer for multiple matches.
        let selectedProvider = await loadBalancer.selectProvider(from: matchedProviders)
        logger.debug("Load balancer selected \(selectedProvider.identifier) for model \(model) [req:\(requestId)]")
        return selectedProvider
    }

    private func selectFallbackProvider(for model: String, excluding excludedProviderId: String, requestId: String) async throws -> AIProvider? {
        /// Check fallback chain configuration.
        if let fallbackIds = fallbackChains[model] ?? fallbackChains["*"] {
            for fallbackId in fallbackIds {
                if fallbackId != excludedProviderId,
                   let fallbackProvider = providers[fallbackId],
                   fallbackProvider.config.isEnabled && fallbackProvider.supportsModel(model) {
                    logger.debug("Using fallback provider \(fallbackId) for model \(model) [req:\(requestId)]")
                    return fallbackProvider
                }
            }
        }

        /// If no specific fallback chain, try any other suitable provider.
        for provider in providers.values {
            if provider.identifier != excludedProviderId &&
               provider.config.isEnabled &&
               provider.supportsModel(model) {
                logger.debug("Using general fallback provider \(provider.identifier) for model \(model) [req:\(requestId)]")
                return provider
            }
        }

        return nil
    }

    // MARK: - Configuration Management

    private func loadProviderConfigurations() {
        logger.debug("Loading provider configurations from UserDefaults")

        for providerType in ProviderType.allCases {
            let providerId = providerType.defaultIdentifier
            if let config = loadProviderConfiguration(for: providerId) {
                providerConfigs[providerId] = config
                logger.debug("Loaded configuration for \(providerId)")
            }
        }

        /// Load fallback chains.
        if let fallbackData = UserDefaults.standard.data(forKey: "providerFallbackChains"),
           let chains = try? JSONDecoder().decode([String: [String]].self, from: fallbackData) {
            fallbackChains = chains
            logger.debug("Loaded fallback chains for \(chains.count) models/patterns")
        }
    }

    private func loadProviderConfiguration(for providerId: String) -> ProviderConfiguration? {
        let key = "provider_config_\(providerId)"
        logger.debug("Looking for UserDefaults key: \(key)")

        guard let data = UserDefaults.standard.data(forKey: key) else {
            logger.debug("No data found in UserDefaults for key: \(key)")
            return nil
        }

        guard let config = try? JSONDecoder().decode(ProviderConfiguration.self, from: data) else {
            logger.error("Failed to decode config data for key: \(key)")
            return nil
        }

        logger.debug("Successfully loaded config for \(providerId): \(config.models.count) models")
        return config
    }

    private func saveProviderConfiguration(_ config: ProviderConfiguration, for providerId: String) async {
        let key = "provider_config_\(providerId)"

        /// Save API key to Keychain via CredentialStore.
        if let apiKey = config.apiKey, !apiKey.isEmpty {
            try? await CredentialStore.shared.setProviderAPIKey(apiKey, for: providerId)
        } else {
            try? await CredentialStore.shared.deleteProviderAPIKey(for: providerId)
        }

        /// Save config to UserDefaults WITHOUT the API key (secrets must not live in plaintext).
        var configWithoutKey = config
        configWithoutKey.apiKey = nil
        if let data = try? JSONEncoder().encode(configWithoutKey) {
            UserDefaults.standard.set(data, forKey: key)
            logger.debug("Saved configuration for provider \(providerId) (apiKey stored in Keychain)")
        } else {
            logger.error("Failed to encode configuration for provider \(providerId)")
        }
    }

    /// Get provider instance by ID Used for dynamic model capability fetching.
    public func getProvider(id: String) -> AIProvider? {
        return providers[id]
    }

    /// Get the first provider of a specific type (e.g., OpenAIProvider, OpenRouterProvider).
    public func getFirstProvider<T: AIProvider>(ofType type: T.Type) -> T? {
        return providers.values.first(where: { $0 is T }) as? T
    }

    /// Get the first RemoteLlamaProvider that can actually answer a request.
    ///
    /// EndpointManager keeps a built-in `remote-llama` placeholder whose base URL
    /// is nil until the user configures one. Dictionary order decides which
    /// instance "first" meant, so this routinely returned the placeholder, whose
    /// every call throws invalidConfiguration("...requires a base URL"). Capability
    /// fetching failed with that error while the very next line routed the chat to
    /// the real provider, which is why the header showed a context size that came
    /// from nowhere.
    ///
    /// Dictionaries are unordered, so candidates are sorted by identifier to keep
    /// the choice stable across launches.
    public func getFirstRemoteLlamaProvider() -> RemoteLlamaProvider? {
        remoteLlamaProviders().first
    }

    /// Every configured RemoteLlamaProvider, most likely to serve first.
    private func remoteLlamaProviders() -> [RemoteLlamaProvider] {
        providers.values
            .compactMap { $0 as? RemoteLlamaProvider }
            .filter { provider in
                guard let baseURL = provider.config.baseURL, !baseURL.isEmpty else {
                    return false
                }
                return provider.config.isEnabled
            }
            .sorted { $0.identifier < $1.identifier }
    }

    /// The provider that will actually serve `model`, without its side effects.
    ///
    /// Mirrors the resolution order of `selectProvider(for:requestId:)` minus local
    /// model loading. Capability lookups must ask the same provider the chat will
    /// use: `selectProvider` is private and mutating, and type-based lookups pick
    /// arbitrary instances out of an unordered dictionary.
    ///
    /// Handles the `provider_hint/model` form used across the codebase. Hints are
    /// normalised because they are generated with underscores (`remote_llama`)
    /// while provider identifiers use hyphens (`remote-llama-1787420124`), which
    /// is why hint lookups silently missed and fell through to model matching.
    ///
    /// - Parameter requireUsableEndpoint: exclude providers with no base URL.
    ///   Pass true when about to issue an HTTP request.
    public func provider(forModel model: String, requireUsableEndpoint: Bool = false) -> AIProvider? {
        let facts = providers.values.map {
            ProviderRoutingFacts(
                identifier: $0.identifier,
                isEnabled: $0.config.isEnabled,
                models: $0.config.models,
                hasBaseURL: $0.config.baseURL.map { !$0.isEmpty } ?? false
            )
        }
        guard let chosen = ModelRouting.resolveProvider(
            forModel: model,
            providers: facts,
            requireUsableEndpoint: requireUsableEndpoint
        ) else {
            return nil
        }
        return providers[chosen]
    }

    private func getProviderType(for providerId: String) -> ProviderType? {
        return ProviderType.allCases.first { $0.defaultIdentifier == providerId }
    }

    /// Reload provider configurations from UserDefaults Call this when provider configurations are updated from the preferences CRITICAL PATTERN: This method ensures consistency between API server and UI components.
    ///
    /// Tears down every provider and rebuilds from saved configurations. Prefer
    /// the targeted `reloadProvider(id:)` / `removeProvider(id:)` when only one
    /// provider changed - this path replaces all provider instances, which
    /// cancels in-flight requests that hold the old ones and rereads every
    /// credential.
    public func reloadProviderConfigurations() async {
        logger.debug("Reloading provider configurations...")

        /// Clear metadata cache when providers are reloaded
        metadataCache.removeAll()
        remoteLlamaCapabilityCache.removeAll()
        logger.debug("Cleared GitHub Copilot metadata cache + remoteLlama capability cache (provider reload)")

        /// Clear ALL providers - we'll recreate them from the saved configurations.
        providers.removeAll()
        logger.debug("Cleared all providers for rebuild")

        /// Load providers using default identifiers.
        for providerType in ProviderType.allCases {
            let providerId = providerType.defaultIdentifier

            /// A provider deleted in Preferences must not be recreated from a default.
            guard var finalConfig = loadProviderConfiguration(for: providerId) else {
                logger.debug("Skipping provider \(providerId) - no saved configuration found")
                continue
            }

            /// Fetch API key from CredentialStore (Keychain) if not in config.
            if finalConfig.apiKey == nil {
                finalConfig.apiKey = await CredentialStore.shared.providerAPIKey(for: providerId)
            }

            /// Same predicate as launch, so a reload can never create a provider
            /// that setupProviders() would have skipped (or vice versa).
            guard Self.shouldCreateProvider(for: finalConfig) else {
                logger.debug("Skipping provider \(providerId) - requires API key")
                continue
            }

            providers[providerId] = createProvider(type: providerType, config: finalConfig)
            providerConfigs[providerId] = finalConfig
            logger.debug("Recreated provider \(providerId) with updated configuration")
        }

        /// Also check saved_provider_ids for any custom provider IDs.
        if let savedProviderIds = UserDefaults.standard.stringArray(forKey: "saved_provider_ids") {
            for savedProviderId in savedProviderIds {
                /// Skip if we already loaded this provider.
                if providers[savedProviderId] != nil {
                    continue
                }

                /// Try to load configuration for this custom ID.
                if let config = loadProviderConfiguration(for: savedProviderId) {
                    // Fetch API key from CredentialStore (Keychain) if not in config
                    var enrichedConfig = config
                    if enrichedConfig.apiKey == nil {
                        enrichedConfig.apiKey = await CredentialStore.shared.providerAPIKey(for: savedProviderId)
                    }
                    guard Self.shouldCreateProvider(for: enrichedConfig) else {
                        logger.debug("Skipping saved provider \(savedProviderId) - requires API key")
                        continue
                    }
                    providers[savedProviderId] = createProvider(type: enrichedConfig.providerType, config: enrichedConfig)
                    providerConfigs[savedProviderId] = enrichedConfig
                    logger.debug("Recreated custom provider \(savedProviderId) with updated configuration")
                }
            }
        }

        logger.debug("Provider reload complete. Active providers: \(self.providers.keys.sorted().joined(separator: ", "))")

        /// Post notification so ModelListManager refreshes its model list.
        NotificationCenter.default.post(name: .endpointManagerDidUpdateModels, object: self)

        /// Prefetch GitHub Copilot billing data for the newly loaded providers
        prefetchGitHubCopilotMetadata()

        /// Post notification so UI components can update their model lists This enables hot-reloading without requiring SAM restart.
        NotificationCenter.default.post(name: .endpointManagerDidReloadProviders, object: self)
        logger.debug("Posted endpointManagerDidReloadProviders notification")
    }

    /// Recreate a single provider from its saved configuration.
    ///
    /// Targeted replacement for `reloadProviderConfigurations()` after saving
    /// one provider: only that provider's instance is swapped, leaving every
    /// other provider (and its in-flight requests) untouched.
    ///
    /// - Parameter id: The provider identifier to reload.
    public func reloadProvider(id: String) async {
        logger.debug("Reloading single provider: \(id)")

        guard var config = loadProviderConfiguration(for: id) else {
            logger.warning("No saved configuration for provider \(id); leaving existing instance in place")
            return
        }

        /// Fetch API key from CredentialStore (Keychain) if not in config.
        if config.apiKey == nil {
            config.apiKey = await CredentialStore.shared.providerAPIKey(for: id)
        }

        guard Self.shouldCreateProvider(for: config) else {
            /// The provider is no longer eligible (e.g. the user cleared its API
            /// key or signed out of Copilot). Drop the existing instance so the
            /// change takes effect now: this function used to return early and
            /// leave the previous instance - and its deleted key - live until the
            /// next launch.
            logger.warning("Provider \(id) not created - requires API key; removing existing instance")
            providers.removeValue(forKey: id)
            providerConfigs.removeValue(forKey: id)
            postModelListChanged()
            return
        }

        providerConfigs[id] = config
        providers[id] = createProvider(type: config.providerType, config: config)
        logger.debug("Reloaded provider \(id) with \(config.models.count) models")

        postModelListChanged()
    }

    /// Remove a single provider by identifier.
    ///
    /// Targeted replacement for `reloadProviderConfigurations()` after deleting
    /// one provider. Also drops the id from `saved_provider_ids` so the next
    /// launch does not try to recreate it.
    ///
    /// - Parameter id: The provider identifier to remove.
    public func removeProvider(id: String) {
        logger.debug("Removing provider: \(id)")

        providers.removeValue(forKey: id)
        providerConfigs.removeValue(forKey: id)

        /// Drop the id from the saved-id list (UserDefaults array).
        var savedIds = UserDefaults.standard.stringArray(forKey: "saved_provider_ids") ?? []
        if savedIds.contains(id) {
            savedIds.removeAll { $0 == id }
            UserDefaults.standard.set(savedIds, forKey: "saved_provider_ids")
            logger.debug("Removed \(id) from saved_provider_ids")
        }

        logger.debug("Provider \(id) removed")

        postModelListChanged()
    }

    /// Notify observers after a single provider changed.
    ///
    /// `ModelListManager` - the model picker's source of truth - listens for
    /// `endpointManagerDidUpdateModels`; the full reload posts both this and
    /// `endpointManagerDidReloadProviders`. The targeted paths used to post only
    /// the latter (which has no observers), so the picker stayed stale until the
    /// next full reload.
    private func postModelListChanged() {
        NotificationCenter.default.post(name: .endpointManagerDidUpdateModels, object: self)
        NotificationCenter.default.post(name: .endpointManagerDidReloadProviders, object: self)
    }
}

// MARK: - Errors

enum EndpointManagerError: LocalizedError {
    case noProviderAvailable(model: String)
    case providerConfigurationError(String)
    case providerAuthenticationError(String)

    var errorDescription: String? {
        switch self {
        case .noProviderAvailable(let model):
            return "No provider available for model: \(model)"

        case .providerConfigurationError(let message):
            return "Provider configuration error: \(message)"

        case .providerAuthenticationError(let message):
            return "Provider authentication error: \(message)"
        }
    }
}

// MARK: - Protocol Conformance

extension EndpointManager: ConversationEngine.AIProviderProtocol {
    public func processStreamingChatCompletion(_ messages: [ConversationEngine.ChatMessage], model: String, temperature: Double, sessionId: String?) async throws -> AsyncThrowingStream<ConversationEngine.ChatResponseChunk, Error> {
        /// Convert ConversationEngine.ChatMessage to OpenAIChatMessage.
        let openAIMessages = messages.map { message in
            OpenAIChatMessage(role: message.role, content: message.content)
        }

        /// Create OpenAI request.
        let request = OpenAIChatRequest(
            model: model,
            messages: openAIMessages,
            temperature: temperature,
            maxTokens: nil,
            stream: true,
            tools: nil,
            samConfig: nil,
            contextId: sessionId,
            enableMemory: true,
            sessionId: sessionId
        )

        /// Call the existing streaming method.
        let openAIStream = try await processStreamingChatCompletion(request)

        /// Convert OpenAI stream to ConversationEngine format.
        return AsyncThrowingStream<ConversationEngine.ChatResponseChunk, Error> { continuation in
            Task {
                do {
                    for try await chunk in openAIStream {
                        if let content = chunk.choices.first?.delta.content {
                            let responseChunk = ConversationEngine.ChatResponseChunk(content: content)
                            continuation.yield(responseChunk)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    /// Get the provider type name for a given model identifier. Returns nil when no provider owns it.
    public func getProviderTypeForModel(_ modelId: String) -> String? {
        /// Strip provider prefix (e.g., "github_copilot/gpt-4.1" -> "gpt-4.1") This prevents "No provider found" warnings for prefixed model IDs.
        let modelWithoutPrefix = modelId.components(separatedBy: "/").last ?? modelId

        /// For local models, modelId == providerId, so check directly.
        if let provider = providers[modelId] {
            return String(describing: type(of: provider))
        }

        /// For remote models, check which provider has this model in its config Try both original modelId and stripped version.
        for (providerId, config) in providerConfigs {
            if config.models.contains(modelId) || config.models.contains(modelWithoutPrefix) {
                if let provider = providers[providerId] {
                    return String(describing: type(of: provider))
                }
            }
        }

        /// Only log warning if we couldn't find the model even after stripping prefix.
        /// Suppress for empty string or known placeholder models (sam-assistant, sam-default)
        /// to avoid noise at startup when no model has been selected yet.
        if modelId == modelWithoutPrefix, !modelId.isEmpty,
           modelId != "sam-assistant", modelId != "sam-default" {
            logger.warning("No provider found for model: \(modelId)")
        }
        return nil
    }

    // MARK: - App Termination Cleanup

    /// Provider cleanup at app termination. Kept as a no-op seam: the in-process
    /// llama.cpp and MLX engines this used to unload are gone, and no remote
    /// provider needs teardown.
    public func cleanup() async {
        logger.debug("CLEANUP: no local engines to unload")
    }
}

// MARK: - Protocol Conformance

extension EndpointManager: EndpointManagerProtocol {
    public func getEndpointInfo() -> [[String: Any]] {
        return providerConfigs.map { (providerId, config) in
            [
                "providerId": providerId,
                "isEnabled": config.isEnabled,
                "models": config.models,
                "hasProvider": providers[providerId] != nil
            ]
        }
    }
}
