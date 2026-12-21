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

    /// Local model manager.
    private var localModelManager: LocalModelManager?

    /// Track currently active local model provider for lifecycle management.
    private var activeLocalProvider: (identifier: String, provider: Any)?

    /// Load balancing and fallback.
    private var loadBalancer: LoadBalancer = RoundRobinLoadBalancer()
    private var fallbackChains: [String: [String]] = [:]

    /// Model loading state tracking (for local models).
    @Published public var modelLoadingStatus: [String: ModelLoadingState] = [:]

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

    /// Simple boolean properties for UI reactivity (SwiftUI observes these better than dictionaries).
    @Published public var isAnyModelLoading: Bool = false
    @Published public var currentLoadingModelName: String?

    public enum ModelLoadingState: Equatable {
        case notLoaded
        case loading(modelName: String)
        case loaded
    }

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

        /// Listen for local model changes to enable hot reload
        NotificationCenter.default.addObserver(
            forName: .localModelsDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.logger.info("Hot reload: Local models changed, reloading provider configurations")
                await self.reloadProviderConfigurations()
            }
        }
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

        // 3. Check local models (MLX/GGUF)
        if isLocalModel(modelId) {
            contextWindow = await getLocalModelContextSize(modelName: modelId)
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

    /// Get max context size for a local model by reading its config files Returns context size in tokens, or nil if unable to determine.
    public func getLocalModelContextSize(modelName: String) async -> Int? {
        let modelsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/sam/models")

        /// Model name might be just "Qwen3-8B-MLX-8bit" or full path "lmstudio-community/Qwen3-8B-MLX-8bit"
        /// We need to search all provider directories for the model config.
        let fileManager = FileManager.default

        /// First, try the modelName as a full path (if it contains a provider prefix)
        if modelName.contains("/") {
            let modelDir = modelsDir.appendingPathComponent(modelName)
            let fullConfigPath = modelDir.appendingPathComponent("config.json")

            /// Try MLX config.json first
            if fileManager.fileExists(atPath: fullConfigPath.path) {
                if let contextSize = readMLXConfigContextSize(from: fullConfigPath, modelName: modelName) {
                    return contextSize
                }
            }

            /// Check if this is a GGUF model directory (contains .gguf files)
            if fileManager.fileExists(atPath: modelDir.path) {
                if let ggufContextSize = checkForGGUFModel(in: modelDir, modelName: modelName) {
                    return ggufContextSize
                }
            }
        }

        /// Search all provider directories for the model
        do {
            let providers = try fileManager.contentsOfDirectory(at: modelsDir, includingPropertiesForKeys: [.isDirectoryKey])
            for providerDir in providers {
                guard providerDir.hasDirectoryPath else { continue }
                /// Skip hidden directories
                guard !providerDir.lastPathComponent.hasPrefix(".") else { continue }

                /// Check if this provider has a model matching our modelName
                let strippedModelName = modelName.components(separatedBy: "/").last ?? modelName
                let modelDir = providerDir.appendingPathComponent(strippedModelName)
                let configPath = modelDir.appendingPathComponent("config.json")

                if fileManager.fileExists(atPath: configPath.path) {
                    if let contextSize = readMLXConfigContextSize(from: configPath, modelName: modelName) {
                        return contextSize
                    }
                }

                /// Check if it's a GGUF model
                if fileManager.fileExists(atPath: modelDir.path) {
                    if let ggufContextSize = checkForGGUFModel(in: modelDir, modelName: modelName) {
                        return ggufContextSize
                    }
                }

                /// Also check for subdirectories matching model name (case-insensitive)
                if let subDirs = try? fileManager.contentsOfDirectory(at: providerDir, includingPropertiesForKeys: [.isDirectoryKey]) {
                    for subDir in subDirs {
                        if subDir.lastPathComponent.lowercased() == strippedModelName.lowercased() {
                            let configPath = subDir.appendingPathComponent("config.json")
                            if fileManager.fileExists(atPath: configPath.path) {
                                if let contextSize = readMLXConfigContextSize(from: configPath, modelName: modelName) {
                                    return contextSize
                                }
                            }
                            /// Check for GGUF files in this subdirectory
                            if let ggufContextSize = checkForGGUFModel(in: subDir, modelName: modelName) {
                                return ggufContextSize
                            }
                        }
                    }
                }
            }
        } catch {
            logger.warning("LOCAL_MODEL_CONTEXT: Failed to enumerate model directories: \(error)")
        }

        /// Try GGUF model - check if file name ends in .gguf
        if modelName.lowercased().hasSuffix(".gguf") {
            let path = modelsDir.appendingPathComponent(modelName).path
            if let declared = ModelProfiler.readContextLength(at: path) {
                logger.info("LOCAL_MODEL_CONTEXT: GGUF \(modelName) declares \(declared) tokens")
                return declared
            }
            logger.warning("LOCAL_MODEL_CONTEXT: GGUF \(modelName) declares no context length")
            return nil
        }

        logger.warning("LOCAL_MODEL_CONTEXT: Unable to determine context size for \(modelName)")
        return nil
    }

    /// Context length declared by a GGUF file in a directory.
    ///
    /// Used to return 32768 for any directory containing a .gguf file, on the
    /// theory that "most modern models support 32k+". The file itself states the
    /// number, so read it: a 4k model no longer gets budgeted 8x what it has, and
    /// a 262k model no longer gets clipped to 32k. Sharded models store the
    /// window in the first shard (or the only one), so sorting by name and
    /// reading until one answers is correct and cheap - headers only, no load.
    private func checkForGGUFModel(in directory: URL, modelName: String) -> Int? {
        let fileManager = FileManager.default
        guard let contents = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return nil
        }

        let ggufFiles = contents
            .filter { $0.pathExtension.lowercased() == "gguf" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        for file in ggufFiles {
            if let declared = ModelProfiler.readContextLength(at: file.path) {
                logger.info("LOCAL_MODEL_CONTEXT: \(file.lastPathComponent) declares \(declared) tokens")
                return declared
            }
        }

        if !ggufFiles.isEmpty {
            logger.warning("LOCAL_MODEL_CONTEXT: \(ggufFiles.count) GGUF file(s) in \(directory.lastPathComponent), none declare a context length")
        }
        return nil
    }

    /// Resolve a local model name (provider-style identifier like
    /// `llama/lmstudio-community_Qwen3-8B-Instruct-GGUQ`) to its on-disk
    /// GGUF path or MLX directory, so callers can feed it to
    /// `ModelProfiler.profileModel` / `profileMLX`. Returns nil when the
    /// model isn't a local llama.cpp/MLX model or can't be located.
    ///
    /// Reuses the same directory scan as `getLocalModelContextSize`; kept
    /// separate so the context-size path doesn't need to change shape.
    public func getLocalModelPath(modelName: String) -> String? {
        let modelsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/sam/models")
        let fileManager = FileManager.default
        let stripped = modelName.components(separatedBy: "/").last ?? modelName

        // GGUF file path form: "llama/Qwen3-8B-Instruct-Q4_K_M.gguf".
        if modelName.lowercased().hasSuffix(".gguf") {
            let direct = modelsDir.appendingPathComponent(modelName).path
            if fileManager.fileExists(atPath: direct) { return direct }
        }

        // Directory form: search provider dirs, then subdirectories.
        let providerPrefixes: [String] = modelName.contains("/")
            ? [String(modelName.split(separator: "/", maxSplits: 1)[0])]
            : []

        let providers: [URL]
        if !providerPrefixes.isEmpty {
            providers = providerPrefixes.compactMap {
                modelsDir.appendingPathComponent($0, isDirectory: true)
            }.filter { fileManager.fileExists(atPath: $0.path) }
        } else {
            // Search all provider dirs.
            guard let entries = try? fileManager.contentsOfDirectory(
                at: modelsDir, includingPropertiesForKeys: [.isDirectoryKey]
            ) else { return nil }
            providers = entries.filter { $0.hasDirectoryPath }
                .filter { !fileManager.fileExists(atPath: $0.appendingPathComponent(stripped, isDirectory: true).path) == false }
        }

        for providerDir in providers {
            let modelDir = providerDir.appendingPathComponent(stripped)
            // Direct GGUF file.
            if fileManager.fileExists(atPath: modelDir.path),
               fileManager.fileExists(atPath: modelDir.path) && modelDir.pathExtension.lowercased() == "gguf" {
                return modelDir.lastPathComponent == stripped ? modelDir.path : nil
            }
            // Directory containing a GGUF or MLX config.
            if fileManager.fileExists(atPath: modelDir.path) {
                if let contents = try? fileManager.contentsOfDirectory(at: modelDir, includingPropertiesForKeys: nil),
                   contents.contains(where: { $0.pathExtension.lowercased() == "gguf" }) {
                    return contents.first { $0.pathExtension.lowercased() == "gguf" }!.path
                }
                if fileManager.fileExists(atPath: modelDir.appendingPathComponent("config.json").path) {
                    return modelDir.path  // MLX directory
                }
            }
            // Subdirectories (case-insensitive match).
            if let subDirs = try? fileManager.contentsOfDirectory(at: providerDir, includingPropertiesForKeys: nil) {
                for sub in subDirs where sub.lastPathComponent.lowercased() == stripped.lowercased() {
                    if fileManager.fileExists(atPath: sub.appendingPathComponent("config.json").path) {
                        return sub.path
                    }
                    if let ggufs = try? fileManager.contentsOfDirectory(at: sub, includingPropertiesForKeys: nil),
                       let gguf = ggufs.first(where: { $0.pathExtension.lowercased() == "gguf" }) {
                        return gguf.path
                    }
                }
            }
        }
        return nil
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

    /// Helper to read max_position_embeddings from MLX config.json
    private func readMLXConfigContextSize(from configPath: URL, modelName: String) -> Int? {
        do {
            let data = try Data(contentsOf: configPath)
            if let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let maxPos = json["max_position_embeddings"] as? Int {
                logger.debug("LOCAL_MODEL_CONTEXT: Read \(modelName) context size: \(maxPos) tokens from MLX config at \(configPath.path)")
                return maxPos
            }
        } catch {
            logger.warning("LOCAL_MODEL_CONTEXT: Failed to read MLX config for \(modelName): \(error)")
        }
        return nil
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

    /// Check if a model is a local model (MLX or GGUF) Returns true for local models, false for API-based models.
    /// CRITICAL FIX: Previously used `.contains("LlamaProvider")` which incorrectly matched
    /// `RemoteLlamaProvider` (a remote provider). Changed to exact type matching to
    /// distinguish local LlamaProvider from RemoteLlamaProvider.
    public func isLocalModel(_ modelId: String) -> Bool {
        deployment(forModel: modelId)?.isLocal ?? false
    }

    /// Load a local model into memory and return its capabilities.
    public func loadLocalModel(_ modelId: String) async throws -> ModelCapabilities {
        logger.info("ENDPOINT_MANAGER: Loading local model: \(modelId)")

        guard let provider = providers[modelId] else {
            logger.error("ENDPOINT_MANAGER: No provider found for modelId: \(modelId)")
            logger.debug("ENDPOINT_MANAGER: Available providers: \(providers.keys.joined(separator: ", "))")
            throw EndpointManagerError.noProviderAvailable(model: modelId)
        }

        logger.debug("ENDPOINT_MANAGER: Found provider: \(type(of: provider)) for model: \(modelId)")

        /// Update loading state.
        await MainActor.run {
            modelLoadingStatus[modelId] = .loading(modelName: modelId)
            isAnyModelLoading = true
            currentLoadingModelName = modelId
            objectWillChange.send()
        }

        do {
            let capabilities = try await provider.loadModel()

            /// Update state to loaded.
            await MainActor.run {
                modelLoadingStatus[modelId] = .loaded
                isAnyModelLoading = false
                currentLoadingModelName = nil
                objectWillChange.send()
            }

            logger.debug("ENDPOINT_MANAGER: Model loaded successfully: \(modelId)")
            return capabilities
        } catch {
            /// Reset state on error.
            await MainActor.run {
                modelLoadingStatus[modelId] = .notLoaded
                isAnyModelLoading = false
                currentLoadingModelName = nil
                objectWillChange.send()
            }

            logger.error("ENDPOINT_MANAGER: Failed to load model \(modelId): \(error)")
            throw error
        }
    }

    /// Eject (unload) a local model from memory.
    public func ejectLocalModel(_ modelId: String) async {
        logger.info("ENDPOINT_MANAGER: Ejecting local model: \(modelId)")

        guard let provider = providers[modelId] else {
            logger.warning("ENDPOINT_MANAGER: No provider found for model: \(modelId)")
            return
        }

        await provider.unload()
        await MainActor.run {
            modelLoadingStatus[modelId] = .notLoaded
            objectWillChange.send()
        }

        logger.info("ENDPOINT_MANAGER: Model ejected: \(modelId)")
    }

    /// Get the loading status of a model.
    public func getModelLoadingStatus(_ modelId: String) async -> Bool {
        guard let provider = providers[modelId] else {
            return false
        }

        return await provider.getLoadedStatus()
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

        for (_, provider) in providers {
            do {
                let providerModels = try await provider.getAvailableModels()

                /// For remote providers (OpenAI, etc.), prefix models with normalized provider name For local providers, they already return provider/model format.
                let providerType = provider.config.providerType
                let shouldPrefixModels = ![.localLlama, .localMLX].contains(providerType)

                if shouldPrefixModels {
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
                } else {
                    allModels.append(contentsOf: providerModels.data)
                }
            } catch {
                logger.warning("Failed to get models from \(provider.identifier): \(error)")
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

    private func setupProviders() async {
        logger.debug("Setting up AI providers")

        /// Ensure CredentialStore is ready before fetching API keys.
        await CredentialStore.shared.waitUntilReady()

        /// Use shared local model manager instance.
        localModelManager = LocalModelManager.shared

        /// Migrate existing models to type/provider/model structure.
        if localModelManager != nil {
            /// Models have already been migrated to provider/model structure by migrate_models.sh No need for runtime migration anymore.
        }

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

            /// For local llama, populate models from LocalModelManager.
            if providerType == .localLlama, let modelManager = localModelManager {
                config.models = modelManager.getAvailableModels()
                logger.debug("Found \(config.models.count) local GGUF models")
            }

            /// Only create provider if it has API key or doesn't require one.
            /// GitHub Copilot also accepts device flow tokens from CopilotTokenStore.
            let requiresKey = providerType.requiresApiKey
            let hasAuth = config.apiKey != nil ||
                (providerType == .githubCopilot && CopilotTokenStore.shared.isSignedIn)
            if !requiresKey || hasAuth {
                /// For local llama, create one provider per model using registry identifiers.
                if providerType == .localLlama {
                    if let modelManager = localModelManager {
                        let registryModels = modelManager.getAllRegistryModels()
                        /// Filter for GGUF files only (llama.cpp provider).
                        let ggufModels = registryModels.filter { $0.path.lowercased().hasSuffix(".gguf") }
                        if ggufModels.isEmpty {
                            logger.warning("Local llama provider enabled but no GGUF models found in registry at \(LocalModelManager.modelsDirectory.path)")
                        } else {
                            logger.debug("Found \(ggufModels.count) GGUF models for llama.cpp provider (filtered from \(registryModels.count) total)")
                            for model in ggufModels {
                                let providerIdentifier = model.identifier
                                /// Create provider-specific config with single model.
                                let providerSpecificConfig = ProviderConfiguration(
                                    providerId: providerIdentifier,
                                    providerType: .localLlama,
                                    isEnabled: config.isEnabled,
                                    baseURL: nil,
                                    models: [providerIdentifier],
                                    maxTokens: config.maxTokens,
                                    temperature: config.temperature,
                                    customHeaders: config.customHeaders,
                                    timeoutSeconds: config.timeoutSeconds,
                                    retryCount: config.retryCount
                                )
                                let provider = LlamaProvider(
                                    config: providerSpecificConfig,
                                    modelPath: model.path,
                                    onModelLoadingStarted: { @MainActor [weak self] providerId, modelName in
                                        self?.notifyModelLoadingStarted(providerId: providerId, modelName: modelName)
                                    },
                                    onModelLoadingCompleted: { @MainActor [weak self] providerId in
                                        self?.notifyModelLoadingCompleted(providerId: providerId)
                                    }
                                )
                                providers[providerIdentifier] = provider
                                logger.debug("Local GGUF model provider loaded: \(providerIdentifier) at \(model.path)")
                            }
                        }
                    } else {
                        logger.error("Local llama provider requested but LocalModelManager not initialized")
                    }
                /// For local MLX, create one provider per model using registry identifiers.
                } else if providerType == .localMLX {
                    if let modelManager = localModelManager {
                        let registryModels = modelManager.getAllRegistryModels()
                        /// Filter for SafeTensors files and diffusers directories (MLX provider).
                        let mlxModels = registryModels.filter {
                            $0.path.lowercased().hasSuffix(".safetensors") ||
                            $0.quantization == "diffusers"
                        }
                        if mlxModels.isEmpty {
                            logger.warning("Local MLX provider enabled but no SafeTensors or diffusers models found in registry at \(LocalModelManager.modelsDirectory.path)")
                        } else {
                            logger.debug("Found \(mlxModels.count) models for MLX provider (filtered from \(registryModels.count) total)")
                            for model in mlxModels {
                                let providerIdentifier = model.identifier
                                /// Create provider-specific config with single model.
                                let providerSpecificConfig = ProviderConfiguration(
                                    providerId: providerIdentifier,
                                    providerType: .localMLX,
                                    isEnabled: config.isEnabled,
                                    baseURL: nil,
                                    models: [providerIdentifier],
                                    maxTokens: config.maxTokens,
                                    temperature: config.temperature,
                                    customHeaders: config.customHeaders,
                                    timeoutSeconds: config.timeoutSeconds,
                                    retryCount: config.retryCount
                                )
                                /// For MLX models: Use parent directory (not individual file path)
                                /// For diffusers models: Path is already the directory
                                /// For safetensors files: Use parent directory containing all model files
                                let modelDirectory: String
                                if model.quantization == "diffusers" {
                                    /// Path is already the model directory
                                    modelDirectory = model.path
                                } else {
                                    /// For .safetensors files, get parent directory
                                    modelDirectory = URL(fileURLWithPath: model.path).deletingLastPathComponent().path
                                }
                                let provider = MLXProvider(
                                    config: providerSpecificConfig,
                                    modelPath: modelDirectory,
                                    onModelLoadingStarted: { @MainActor [weak self] providerId, modelName in
                                        self?.notifyModelLoadingStarted(providerId: providerId, modelName: modelName)
                                    },
                                    onModelLoadingCompleted: { @MainActor [weak self] providerId in
                                        self?.notifyModelLoadingCompleted(providerId: providerId)
                                    }
                                )
                                providers[providerIdentifier] = provider
                                logger.debug("Local model provider loaded: \(providerIdentifier) (\(model.quantization)) at \(modelDirectory)")
                            }
                        }
                    } else {
                        logger.error("Local MLX provider requested but LocalModelManager not initialized")
                    }
                } else {
                    providers[providerId] = createProvider(type: providerType, config: config)
                    logger.debug("Provider \(providerId) loaded with \(config.models.count) models (enabled: \(config.isEnabled))")
                }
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
                    let requiresKey = enrichedConfig.providerType.requiresApiKey
                    let hasAuth = enrichedConfig.apiKey != nil ||
                        (enrichedConfig.providerType == .githubCopilot && CopilotTokenStore.shared.isSignedIn)
                    if !requiresKey || hasAuth {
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

        case .localLlama:
            return ProviderConfiguration(
                providerId: "local-llama",
                providerType: .localLlama,
                isEnabled: true,
                baseURL: nil,
                models: []
            )

        case .localMLX:
            return ProviderConfiguration(
                providerId: "local-mlx",
                providerType: .localMLX,
                isEnabled: true,
                baseURL: nil,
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

        case .hopscotch:
            return ProviderConfiguration(
                providerId: "hopscotch",
                providerType: .hopscotch,
                isEnabled: false,
                baseURL: ProviderType.hopscotch.defaultBaseURL,
                models: ProviderType.hopscotch.defaultModels,
                maxTokens: ProviderType.hopscotch.defaultMaxOutputTokens,
                temperature: ProviderType.hopscotch.defaultTemperature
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

        case .localLlama:
            /// Local llama providers must specify model path - use addLocalModelProvider() instead.
            /// Don't crash - log error and skip this provider.
            logger.error("ENDPOINT_ERROR: local-llama provider '\(config.providerId)' in ConfiguredEndpoints is invalid")
            logger.error("ENDPOINT_ERROR: Local llama providers must be added via LocalModelManager.addLocalModelProvider()")
            logger.error("ENDPOINT_ERROR: Skipping this provider - please reconfigure through Preferences UI")
            return nil

        case .localMLX:
            /// Local MLX providers must specify model path - use addLocalModelProvider() instead.
            /// Don't crash - log error and skip this provider.
            logger.error("ENDPOINT_ERROR: local-mlx provider '\(config.providerId)' in ConfiguredEndpoints is invalid")
            logger.error("ENDPOINT_ERROR: Local MLX providers must be added via LocalModelManager.addLocalModelProvider()")
            logger.error("ENDPOINT_ERROR: Skipping this provider - please reconfigure through Preferences UI")
            return nil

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

        case .hopscotch:
            return HopscotchProvider(config: config)

        case .custom:
            return CustomProvider(config: config)
        }
    }
    // MARK: - Provider Selection

    private func selectProvider(for model: String, requestId: String) async throws -> AIProvider? {
        logger.debug("SELECT_PROVIDER: Searching for provider for model '\(model)' [req:\(requestId)]")

        /// Handle provider-prefixed models: "github_copilot/gpt-4" → provider="github_copilot", modelName="gpt-4" Local models use full path matching: "lmstudio-community_Qwen2.5-Coder-7B-Instruct-MLX-4bit".
        /// Only the leading segment is a hint (same rule as ModelRouting.split), so
        /// "hopscotch/z-ai/glm-5.3" → provider="hopscotch", modelName="z-ai/glm-5.3".
        let (providerHint, modelForMatching) = ModelRouting.split(model)
        if let providerHint {
            logger.debug("SELECT_PROVIDER: Detected provider hint '\(providerHint)' for model '\(modelForMatching)' [req:\(requestId)]")
        }

        /// If we have a provider hint, try to find that specific provider first.
        if let hint = providerHint, let provider = providers[hint] {
            if provider.config.isEnabled && provider.config.models.contains(modelForMatching) {
                logger.debug("Found provider '\(hint)' for model '\(modelForMatching)' via provider hint [req:\(requestId)]")

                /// Handle local model switching with proper unloading.
                if let llamaProvider = provider as? LlamaProvider {
                    logger.debug("PROVIDER_TYPE: LlamaProvider detected, calling handleLocalModelSwitch")
                    await handleLocalModelSwitch(to: provider.identifier, provider: llamaProvider)
                } else if let mlxProvider = provider as? MLXProvider {
                    logger.debug("PROVIDER_TYPE: MLXProvider detected, calling handleLocalModelSwitch")
                    await handleLocalModelSwitch(to: provider.identifier, provider: mlxProvider)
                } else {
                    logger.debug("PROVIDER_TYPE: Remote provider (\(type(of: provider)))")
                }

                return provider
            } else {
                logger.warning("Provider hint '\(hint)' found but doesn't support model '\(modelForMatching)' [req:\(requestId)]")
            }
        }

        /// A provider that lists the whole identifier wins next. Routers list
        /// vendor-prefixed IDs ("z-ai/glm-5.3") whose leading segment names the
        /// model's vendor, not a SAM provider, and the stripped name ("glm-5.3")
        /// can belong to a different provider. Sorted for a stable pick.
        if providerHint != nil {
            let fullMatch = providers.values
                .filter { $0.config.isEnabled && $0.config.models.contains(model) }
                .sorted { $0.identifier < $1.identifier }
                .first
            if let provider = fullMatch {
                logger.debug("Found provider \(provider.identifier) listing full model ID \(model) [req:\(requestId)]")

                /// Handle local model switching with proper unloading.
                if let llamaProvider = provider as? LlamaProvider {
                    await handleLocalModelSwitch(to: provider.identifier, provider: llamaProvider)
                } else if let mlxProvider = provider as? MLXProvider {
                    await handleLocalModelSwitch(to: provider.identifier, provider: mlxProvider)
                }

                return provider
            }
        }

        /// Check for direct model mapping (for models without provider prefix or when hint didn't work).
        for provider in providers.values {
            if provider.config.isEnabled && provider.config.models.contains(modelForMatching) {
                logger.debug("Found direct provider \(provider.identifier) for model \(modelForMatching) [req:\(requestId)]")

                /// Handle local model switching with proper unloading.
                if let llamaProvider = provider as? LlamaProvider {
                    logger.debug("PROVIDER_TYPE: LlamaProvider detected, calling handleLocalModelSwitch")
                    await handleLocalModelSwitch(to: provider.identifier, provider: llamaProvider)
                } else if let mlxProvider = provider as? MLXProvider {
                    logger.debug("PROVIDER_TYPE: MLXProvider detected, calling handleLocalModelSwitch")
                    await handleLocalModelSwitch(to: provider.identifier, provider: mlxProvider)
                } else {
                    logger.debug("PROVIDER_TYPE: Remote provider (\(type(of: provider)))")
                }

                return provider
            }
        }

        /// Check for pattern matching (e.g., "gpt-*" -> OpenAI).
        let matchedProviders = providers.values.filter { provider in
            provider.config.isEnabled && provider.supportsModel(model)
        }

        if matchedProviders.isEmpty {
            logger.warning("No provider found for model \(model) [req:\(requestId)]")
            return nil
        }

        /// Use load balancer for multiple matches.
        let selectedProvider = await loadBalancer.selectProvider(from: matchedProviders)
        logger.debug("Load balancer selected \(selectedProvider.identifier) for model \(model) [req:\(requestId)]")

        /// Handle local model switching with proper unloading.
        if let llamaProvider = selectedProvider as? LlamaProvider {
            await handleLocalModelSwitch(to: selectedProvider.identifier, provider: llamaProvider)
        } else if let mlxProvider = selectedProvider as? MLXProvider {
            await handleLocalModelSwitch(to: selectedProvider.identifier, provider: mlxProvider)
        }

        return selectedProvider
    }

    /// Handle switching between local models with proper resource cleanup CRITICAL: Prevents multiple models from being loaded simultaneously (causes swap usage).
    private func handleLocalModelSwitch(to newIdentifier: String, provider: LlamaProvider) async {
        /// Check if we're switching to a different local model.
        if let (activeId, activeProvider) = activeLocalProvider {
            if activeId != newIdentifier {
                logger.debug("MODEL_SWITCH: Unloading \(activeId) before loading \(newIdentifier)")
                if let llamaProv = activeProvider as? LlamaProvider {
                    await llamaProv.unload()
                } else if let mlxProv = activeProvider as? MLXProvider {
                    await mlxProv.unload()
                }
                activeLocalProvider = (newIdentifier, provider)
            } else {
                logger.debug("MODEL_SWITCH: Same model \(newIdentifier), no unload needed")
            }
        } else {
            logger.debug("MODEL_SWITCH: First local model load: \(newIdentifier)")
            activeLocalProvider = (newIdentifier, provider)
        }
    }

    /// Handle switching between MLX models with proper resource cleanup.
    private func handleLocalModelSwitch(to newIdentifier: String, provider: MLXProvider) async {
        /// Check if we're switching to a different local model.
        if let (activeId, activeProvider) = activeLocalProvider {
            if activeId != newIdentifier {
                logger.debug("MODEL_SWITCH: Unloading \(activeId) before loading \(newIdentifier)")
                if let llamaProv = activeProvider as? LlamaProvider {
                    await llamaProv.unload()
                } else if let mlxProv = activeProvider as? MLXProvider {
                    await mlxProv.unload()
                }
                activeLocalProvider = (newIdentifier, provider)
            } else {
                logger.debug("MODEL_SWITCH: Same model \(newIdentifier), no unload needed")
            }
        } else {
            logger.debug("MODEL_SWITCH: First local model load: \(newIdentifier)")
            activeLocalProvider = (newIdentifier, provider)
        }
    }

    /// Cancel ongoing generation for local models (called when user presses stop).
    public func cancelLocalModelGeneration() async {
        if let (identifier, provider) = activeLocalProvider {
            logger.debug("CANCEL_LOCAL_GENERATION: Cancelling generation for \(identifier)")
            if let llamaProv = provider as? LlamaProvider {
                await llamaProv.cancelGeneration()
            } else if let mlxProv = provider as? MLXProvider {
                await mlxProv.cancelGeneration()
            }
        }
    }

    /// Get the identifier of the currently active local model provider (if any).
    public func getActiveLocalModelIdentifier() -> String? {
        return activeLocalProvider?.identifier
    }

    /// Unload all local models (called on app cleanup or manual memory management).
    public func unloadAllLocalModels() async {
        logger.debug("UNLOAD_ALL_LOCAL: Unloading all local model providers")
        for (identifier, provider) in providers {
            if let llamaProvider = provider as? LlamaProvider {
                logger.debug("Unloading llama model: \(identifier)")
                await llamaProvider.unload()
            } else if let mlxProvider = provider as? MLXProvider {
                logger.debug("Unloading MLX model: \(identifier)")
                await mlxProvider.unload()
            }
        }
        activeLocalProvider = nil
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
    ///   Pass true when about to issue an HTTP request. Leave false for ownership
    ///   questions: local GGUF/MLX providers load from disk and report no base URL,
    ///   so requiring one would make them unresolvable.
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
    public func reloadProviderConfigurations() async {
        logger.debug("Reloading provider configurations...")

        /// No longer manually scanning for models here - the file system watcher in LocalModelManager handles this automatically.

        /// Clear metadata cache when providers are reloaded
        metadataCache.removeAll()
        remoteLlamaCapabilityCache.removeAll()
        logger.debug("Cleared GitHub Copilot metadata cache + remoteLlama capability cache (provider reload)")

        /// Clear ALL providers including local models - we'll recreate them from current registry
        /// This enables hot reload when new local models are downloaded
        providers.removeAll()
        logger.debug("Cleared all providers for rebuild")

        /// Load providers using default identifiers.
        for providerType in ProviderType.allCases {
            let providerId = providerType.defaultIdentifier

            /// For local models, always create providers if models exist on disk.
            /// Local models don't require saved configurations since they're auto-discovered.
            let isLocalModel = providerType == .localLlama || providerType == .localMLX
            
            /// Remote providers only: require saved configuration to be created.
            /// If a user deleted a remote provider, we should NOT recreate it with a default config.
            var config: ProviderConfiguration?
            if isLocalModel {
                config = loadProviderConfiguration(for: providerId) ?? createDefaultConfiguration(for: providerType)
            } else {
                config = loadProviderConfiguration(for: providerId)
            }
            
            /// If no config found, skip this provider entirely.
            guard var finalConfig = config else {
                logger.debug("Skipping provider \(providerId) - no saved configuration found")
                continue
            }

            /// Fetch API key from CredentialStore (Keychain) if not in config.
            if finalConfig.apiKey == nil {
                finalConfig.apiKey = await CredentialStore.shared.providerAPIKey(for: providerId)
            }

            /// For local llama, populate models from LocalModelManager.
            if providerType == .localLlama, let modelManager = localModelManager {
                finalConfig.models = modelManager.getAvailableModels()
                logger.debug("Found \(finalConfig.models.count) local GGUF models")
            }

            /// Only create provider if it has API key or doesn't require one.
            /// GitHub Copilot also accepts device flow tokens from CopilotTokenStore.
            let requiresKey = providerType.requiresApiKey
            let hasAuth = finalConfig.apiKey != nil ||
                (providerType == .githubCopilot && CopilotTokenStore.shared.isSignedIn)
            if !requiresKey || hasAuth {
                /// For local llama, create one provider per model using registry identifiers.
                if providerType == .localLlama {
                    if let modelManager = localModelManager {
                        let registryModels = modelManager.getAllRegistryModels()
                        /// Filter for GGUF files only (llama.cpp provider).
                        let ggufModels = registryModels.filter { $0.path.lowercased().hasSuffix(".gguf") }
                        logger.debug("Hot reload: Found \(ggufModels.count) GGUF models for llama.cpp provider")
                        for model in ggufModels {
                            let providerIdentifier = model.identifier
                            /// Create provider-specific config with single model.
                            let providerSpecificConfig = ProviderConfiguration(
                                providerId: providerIdentifier,
                                providerType: .localLlama,
                                isEnabled: finalConfig.isEnabled,
                                baseURL: nil,
                                models: [providerIdentifier],
                                maxTokens: finalConfig.maxTokens,
                                temperature: finalConfig.temperature,
                                customHeaders: finalConfig.customHeaders,
                                timeoutSeconds: finalConfig.timeoutSeconds,
                                retryCount: finalConfig.retryCount
                            )
                            let provider = LlamaProvider(
                                config: providerSpecificConfig,
                                modelPath: model.path,
                                onModelLoadingStarted: { @MainActor [weak self] providerId, modelName in
                                    self?.notifyModelLoadingStarted(providerId: providerId, modelName: modelName)
                                },
                                onModelLoadingCompleted: { @MainActor [weak self] providerId in
                                    self?.notifyModelLoadingCompleted(providerId: providerId)
                                }
                            )
                            providers[providerIdentifier] = provider
                            logger.debug("Hot reload: Created GGUF model provider: \(providerIdentifier)")
                        }
                    }
                /// For local MLX, create one provider per model using registry identifiers.
                } else if providerType == .localMLX {
                    if let modelManager = localModelManager {
                        let registryModels = modelManager.getAllRegistryModels()
                        /// Filter for SafeTensors files and diffusers directories (MLX provider).
                        let mlxModels = registryModels.filter {
                            $0.path.lowercased().hasSuffix(".safetensors") ||
                            $0.quantization == "diffusers"
                        }
                        logger.debug("Hot reload: Found \(mlxModels.count) SafeTensors/diffusers models for MLX provider")
                        for model in mlxModels {
                            let providerIdentifier = model.identifier
                            /// Create provider-specific config with single model.
                            let providerSpecificConfig = ProviderConfiguration(
                                providerId: providerIdentifier,
                                providerType: .localMLX,
                                isEnabled: finalConfig.isEnabled,
                                baseURL: nil,
                                models: [providerIdentifier],
                                maxTokens: finalConfig.maxTokens,
                                temperature: finalConfig.temperature,
                                customHeaders: finalConfig.customHeaders,
                                timeoutSeconds: finalConfig.timeoutSeconds,
                                retryCount: finalConfig.retryCount
                            )
                            /// For MLX models: Use parent directory (not individual file path)
                            /// For diffusers models: Path is already the directory
                            /// For safetensors files: Use parent directory containing all model files
                            let modelDirectory: String
                            if model.quantization == "diffusers" {
                                /// Path is already the model directory
                                modelDirectory = model.path
                            } else {
                                /// For .safetensors files, get parent directory
                                modelDirectory = URL(fileURLWithPath: model.path).deletingLastPathComponent().path
                            }
                            let provider = MLXProvider(
                                config: providerSpecificConfig,
                                modelPath: modelDirectory,
                                onModelLoadingStarted: { @MainActor [weak self] providerId, modelName in
                                    self?.notifyModelLoadingStarted(providerId: providerId, modelName: modelName)
                                },
                                onModelLoadingCompleted: { @MainActor [weak self] providerId in
                                    self?.notifyModelLoadingCompleted(providerId: providerId)
                                }
                            )
                            providers[providerIdentifier] = provider
                            logger.debug("Hot reload: Created MLX model provider: \(providerIdentifier)")
                        }
                    }
                } else {
                    providers[providerId] = createProvider(type: providerType, config: finalConfig)
                    providerConfigs[providerId] = finalConfig
                    logger.debug("Recreated provider \(providerId) with updated configuration")
                }
            }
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
                    providers[savedProviderId] = createProvider(type: enrichedConfig.providerType, config: enrichedConfig)
                    providerConfigs[savedProviderId] = enrichedConfig
                    logger.debug("Recreated custom provider \(savedProviderId) with updated configuration")
                }
            }
        }

        logger.debug("Provider reload complete. Active providers: \(self.providers.keys.sorted().joined(separator: ", "))")

        /// CRITICAL FIX: Post notification so ModelListManager refreshes its model list.
        /// Previously this notification was only posted by LocalModelManager (for local models),
        /// causing remote providers' models to never appear in the model chooser after being added.
        NotificationCenter.default.post(name: .endpointManagerDidUpdateModels, object: self)

        /// Prefetch GitHub Copilot billing data for the newly loaded providers
        prefetchGitHubCopilotMetadata()

        /// Post notification so UI components can update their model lists This enables hot-reloading without requiring SAM restart.
        NotificationCenter.default.post(name: .endpointManagerDidReloadProviders, object: self)
        logger.debug("Posted endpointManagerDidReloadProviders notification")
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

    // MARK: - Model Loading State Management

    /// Notify that a model is starting to load (call from provider before loading).
    @MainActor
    public func notifyModelLoadingStarted(providerId: String, modelName: String) {
        logger.debug("MODEL_LOADING_STARTED: \(modelName) (provider: \(providerId))")
        modelLoadingStatus[providerId] = .loading(modelName: modelName)
        /// Update simple boolean properties for UI reactivity.
        isAnyModelLoading = true
        currentLoadingModelName = modelName
        logger.debug("MODEL_LOADING: Set isAnyModelLoading=true, currentLoadingModelName=\(modelName)")

        /// Force SwiftUI update for dictionary change
        objectWillChange.send()
    }

    /// Notify that a model has finished loading (call from provider after loading).
    @MainActor
    public func notifyModelLoadingCompleted(providerId: String) {
        logger.debug("MODEL_LOADING_COMPLETED: provider \(providerId)")
        modelLoadingStatus[providerId] = .loaded
        /// Update simple boolean properties for UI reactivity.
        isAnyModelLoading = false
        currentLoadingModelName = nil
        logger.debug("MODEL_LOADING: Set isAnyModelLoading=false, currentLoadingModelName=nil")

        /// Force SwiftUI update for dictionary change
        objectWillChange.send()
    }

    /// Get current loading state for a provider.
    public func getModelLoadingState(providerId: String) -> ModelLoadingState {
        return modelLoadingStatus[providerId] ?? .notLoaded
    }

    /// Get the provider type (MLX, llama, etc.) for a given model identifier For local models, the model identifier IS the provider identifier Returns nil if model/provider not found.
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

    /// Unload all local models before app termination to prevent crashes.
    /// This ensures llama.cpp and MLX models release their Metal resources gracefully.
    public func cleanup() async {
        logger.info("CLEANUP: Starting provider cleanup for app termination")

        /// Unload all local providers that have model loading/unloading capability.
        for (identifier, provider) in providers {
            if let llamaProvider = provider as? LlamaProvider {
                logger.info("CLEANUP: Unloading llama model from provider: \(identifier)")
                await llamaProvider.unload()
            } else if let mlxProvider = provider as? MLXProvider {
                logger.info("CLEANUP: Unloading MLX model from provider: \(identifier)")
                await mlxProvider.unload()
            }
        }

        logger.info("CLEANUP: Provider cleanup complete")

        /// Free llama.cpp backend after all contexts are destroyed.
        /// Prevents ggml_metal_device_free crash on exit.
        LlamaContext.freeBackend()
        logger.info("CLEANUP: llama.cpp backend freed")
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
