// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

/// MLXProvider.swift SAM Created by AI Assistant on 2025.

import Foundation
import SwiftUI
import ConfigurationSystem
import Logging
import MLX
import Tokenizers
import MLXLLM
import MLXLMCommon
import MLXIntegration

private let providerLogger = Logging.Logger(label: "com.sam.mlx.MLXProvider")

/// Errors specific to the MLX provider.
public enum MLXError: LocalizedError {
    case invalidModelStructure(String)
    case modelNotLoaded
    case chatTemplateFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidModelStructure(let msg): return "Invalid MLX model structure: \(msg)"
        case .modelNotLoaded: return "MLX model is not loaded"
        case .chatTemplateFailed(let msg): return "MLX chat template failed: \(msg)"
        }
    }
}

/// Local AI provider using Apple's MLX framework for on-device inference with Apple Silicon optimization.
@MainActor
public class MLXProvider: AIProvider {
    public let identifier: String
    public let config: ProviderConfiguration

    private let mlxEngine: MLXEngine
    private let modelPath: String

    /// Track conversation ID to detect conversation switches.
    private var currentConversationId: String?

    /// KV CACHE: Per-conversation prompt caching Each conversation maintains its own KV cache that: 1.
    private var conversationCaches: [String: [KVCache]] = [:]
    private var conversationAccessTimes: [String: Date] = [:]
    private let maxCachedConversations = 10

    /// Track ongoing generation task for cancellation.
    private var activeGenerationTask: Task<Void, Never>?

    /// Model loading notifications (optional callback to EndpointManager).
    private var onModelLoadingStarted: ((String, String) -> Void)?
    private var onModelLoadingCompleted: ((String) -> Void)?

    public init(config: ProviderConfiguration, modelPath: String, onModelLoadingStarted: ((String, String) -> Void)? = nil, onModelLoadingCompleted: ((String) -> Void)? = nil) {
        self.identifier = config.providerId
        self.config = config
        self.modelPath = modelPath
        self.onModelLoadingStarted = onModelLoadingStarted
        self.onModelLoadingCompleted = onModelLoadingCompleted
        self.mlxEngine = MLXEngine(modelPath: modelPath)
        providerLogger.info("MLXProvider initialized for model: \(modelPath)")
    }

    // MARK: - Protocol Conformance

    public func processChatCompletion(_ request: OpenAIChatRequest) async throws -> ServerOpenAIChatResponse {
        providerLogger.info("Processing MLX chat completion with model: \(request.model)")

        let requestConversationId = request.conversationId ?? request.sessionId ?? request.contextId
        let (model, tokenizer) = try await mlxEngine.loadModelIfNeeded(
            identifier: identifier,
            onModelLoadingStarted: onModelLoadingStarted,
            onModelLoadingCompleted: onModelLoadingCompleted
        )

        let modifiedRequest = LocalProviderCore.injectNothinkIfNeeded(request)
        let processedMessages = LocalProviderCore.processMessages(modifiedRequest.messages)

        let (systemPrompt, nonSystemMessages) = LocalProviderCore.extractSystemPrompt(from: processedMessages)
        let tools = LocalProviderCore.convertToolsToMLXSpec(modifiedRequest.tools)

        let prompt = try await mlxEngine.buildPrompt(
            model: model,
            tokenizer: tokenizer,
            messages: nonSystemMessages,
            systemPrompt: systemPrompt,
            tools: modifiedRequest.tools,
            toolsEnabled: request.samConfig?.mcpToolsEnabled ?? true
        )

        /// Per-provider MLX defaults (kvBits, kvGroupSize, maxKVSize, etc.) live in
        /// ProviderConfiguration.mlxConfig. Per-conversation sampling (temperature, topP)
        /// comes from the request (set by AgentOrchestrator from conversation.settings).
        /// When the request specifies a repetitionPenalty, it overrides the MLX preset.
        ///
        /// When the user has NOT pinned a custom preset ("auto"), the
        /// Single source of truth: ModelProfiler-derived MLXConfiguration
        /// (KV quantization, sampling defaults, context/max-tokens), with
        /// any "custom" preset overrides applied inside the accessor.
        /// LLM's heuristic: q8 KV below 32 GB, none above; smaller prefill
        /// for big models. Architecture-aware sampling (Qwen3 temp=1.0,
        /// no rep penalty) follows the same defaults as the llama.cpp
        /// provider for consistency.
        let mlxConfig = getGlobalMLXConfiguration(modelPath: modelPath)
        let temperature = Float(request.temperature ?? mlxConfig.temperature)
        let topP = Float(request.topP ?? mlxConfig.topP)
        let maxTokens = request.maxTokens ?? mlxConfig.maxTokens
        let repetitionPenalty: Float? = request.repetitionPenalty.map(Float.init)
            ?? mlxConfig.repetitionPenalty.map(Float.init)
        let repetitionContextSize = mlxConfig.repetitionContextSize
        let kvBits: Int? = mlxConfig.kvBits
        let kvGroupSize = mlxConfig.kvGroupSize
        let quantizedKVStart = mlxConfig.quantizedKVStart
        let maxKVSize: Int? = mlxConfig.maxKVSize
        let prefillStepSize = mlxConfig.prefillStepSize

        let events = mlxEngine.generateStream(
            model: model,
            tokenizer: tokenizer,
            messages: prompt.messages,
            tools: tools,
            cache: conversationCaches[requestConversationId ?? ""],
            maxTokens: maxTokens,
            temperature: temperature,
            topP: topP,
            repetitionPenalty: repetitionPenalty,
            repetitionContextSize: repetitionContextSize,
            kvBits: kvBits,
            kvGroupSize: kvGroupSize,
            quantizedKVStart: quantizedKVStart,
            maxKVSize: maxKVSize,
            prefillStepSize: prefillStepSize
        )

        var accumulated = ""
        var toolCalls: [OpenAIToolCall]?
        var promptTokens = 0
        var completionTokens = 0
        var finishReason: LocalProviderEvent.FinishReason = .stop

        for try await event in events {
            switch event {
            case .textDelta(let text):
                accumulated += text
            case .usage(let p, let c):
                promptTokens = p
                completionTokens = c
            case .finished(let reason):
                finishReason = reason
            }
        }

        let (cleanedContent, extractedToolCalls) = LocalProviderCore.parseToolCalls(from: accumulated)
        toolCalls = extractedToolCalls

        return LocalProviderCore.buildChatResponse(
            model: request.model,
            content: cleanedContent,
            toolCalls: toolCalls,
            promptTokens: promptTokens,
            completionTokens: completionTokens,
            finishReason: finishReason
        )
    }

    public func processStreamingChatCompletion(_ request: OpenAIChatRequest) async throws -> AsyncThrowingStream<ServerOpenAIChatStreamChunk, Error> {
        providerLogger.debug("Processing streaming MLX chat completion")

        return AsyncThrowingStream { continuation in
            Task { [weak self] in
                guard let self = self else {
                    continuation.finish()
                    return
                }

                let streamTask = Task { [weak self] in
                    guard let self = self else { return }

                    do {
                        let requestConversationId = request.conversationId ?? request.sessionId ?? request.contextId
                        let (model, tokenizer) = try await self.mlxEngine.loadModelIfNeeded(
                            identifier: self.identifier,
                            onModelLoadingStarted: self.onModelLoadingStarted,
                            onModelLoadingCompleted: self.onModelLoadingCompleted
                        )

                        let modifiedRequest = LocalProviderCore.injectNothinkIfNeeded(request)
                        let processedMessages = LocalProviderCore.processMessages(modifiedRequest.messages)

                        let (systemPrompt, nonSystemMessages) = LocalProviderCore.extractSystemPrompt(from: processedMessages)
                        let tools = LocalProviderCore.convertToolsToMLXSpec(modifiedRequest.tools)

                        let prompt = try await self.mlxEngine.buildPrompt(
                            model: model,
                            tokenizer: tokenizer,
                            messages: nonSystemMessages,
                            systemPrompt: systemPrompt,
                            tools: modifiedRequest.tools,
                            toolsEnabled: request.samConfig?.mcpToolsEnabled ?? true
                        )

                        /// Single source of truth: ModelProfiler-derived MLXConfiguration
                        /// (KV quantization, sampling, context) from the accessor.
                        let mlxConfig = getGlobalMLXConfiguration(modelPath: modelPath)
                        let temperature = Float(request.temperature ?? mlxConfig.temperature)
                        let topP = Float(request.topP ?? mlxConfig.topP)
                        let maxTokens = request.maxTokens ?? mlxConfig.maxTokens
                        let repetitionPenalty: Float? = request.repetitionPenalty.map(Float.init)
                            ?? mlxConfig.repetitionPenalty.map(Float.init)
                        let repetitionContextSize = mlxConfig.repetitionContextSize
                        let kvBits: Int? = mlxConfig.kvBits
                        let kvGroupSize = mlxConfig.kvGroupSize
                        let quantizedKVStart = mlxConfig.quantizedKVStart
                        let maxKVSize: Int? = mlxConfig.maxKVSize
                        let prefillStepSize = mlxConfig.prefillStepSize

                        let events = self.mlxEngine.generateStream(
                            model: model,
                            tokenizer: tokenizer,
                            messages: prompt.messages,
                            tools: tools,
                            cache: self.conversationCaches[requestConversationId ?? ""],
                            maxTokens: maxTokens,
                            temperature: temperature,
                            topP: topP,
                            repetitionPenalty: repetitionPenalty,
                            repetitionContextSize: repetitionContextSize,
                            kvBits: kvBits,
                            kvGroupSize: kvGroupSize,
                            quantizedKVStart: quantizedKVStart,
                            maxKVSize: maxKVSize,
                            prefillStepSize: prefillStepSize
                        )

                        var accumulated = ""
                        var toolCalls: [OpenAIToolCall]?
                        var finishReason: LocalProviderEvent.FinishReason = .stop

                        for try await event in events {
                            if Task.isCancelled {
                                break
                            }
                            switch event {
                            case .textDelta(let text):
                                accumulated += text
                            case .usage:
                                break
                            case .finished(let reason):
                                finishReason = reason
                            }
                        }

                        let (cleanedContent, extractedToolCalls) = LocalProviderCore.parseToolCalls(from: accumulated)
                        toolCalls = extractedToolCalls

                        if !cleanedContent.isEmpty {
                            let contentChunk = LocalProviderCore.buildStreamChunk(
                                model: request.model,
                                content: cleanedContent,
                                toolCalls: nil,
                                finishReason: nil
                            )
                            continuation.yield(contentChunk)
                        }

                        let finalChunk = LocalProviderCore.buildStreamChunk(
                            model: request.model,
                            content: nil,
                            toolCalls: toolCalls,
                            finishReason: toolCalls != nil ? .toolCalls : finishReason
                        )
                        continuation.yield(finalChunk)

                        continuation.finish()
                    } catch {
                        providerLogger.error("MLX streaming error: \(error.localizedDescription)")
                        continuation.finish(throwing: error)
                    }
                }

                self.activeGenerationTask = streamTask
            }
        }
    }

    public func supportsModel(_ model: String) -> Bool {
        let modelName = (modelPath as NSString).lastPathComponent
        let registeredModelId = config.models.first ?? ""
        return model == modelName || model.contains(modelName) || model == registeredModelId || model.contains(registeredModelId)
    }

    /// Context size declared by the model's config.json.
    ///
    /// Was absent, so the protocol default returned an empty table and callers
    /// guessed. MLX models state their window as max_position_embeddings.
    /// Returns empty when the field is missing rather than inventing a number;
    /// getCapabilities logs the assumption when it has to make one.
    public func fetchModelCapabilities() async throws -> [String: Int] {
        let configPath = URL(fileURLWithPath: modelPath).appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: configPath),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let declared = json["max_position_embeddings"] as? Int,
              declared > 0 else {
            providerLogger.warning("CAPABILITIES: \(modelPath) declares no max_position_embeddings")
            return [:]
        }

        let modelName = (modelPath as NSString).lastPathComponent
        var table: [String: Int] = [modelPath: declared, modelName: declared]
        if let registered = config.models.first {
            table[registered] = declared
        }
        providerLogger.info("CAPABILITIES: \(modelName) declares \(declared) tokens")
        return table
    }

    public func getAvailableModels() async throws -> ServerOpenAIModelsResponse {
        let modelId = config.models.first ?? (modelPath as NSString).lastPathComponent
        return ServerOpenAIModelsResponse(
            object: "list",
            data: [
                ServerOpenAIModel(
                    id: modelId,
                    object: "model",
                    created: Int(Date().timeIntervalSince1970),
                    ownedBy: "local"
                )
            ]
        )
    }

    public func validateConfiguration() async throws -> Bool {
        let configPath = URL(fileURLWithPath: modelPath).appendingPathComponent("config.json")
        guard FileManager.default.fileExists(atPath: configPath.path) else {
            throw MLXError.invalidModelStructure("Missing config.json at \(configPath.path)")
        }
        return true
    }

    // MARK: - Optimizer

    /// Layer ModelProfiler's model+RAM-aware KV quantization, maxKVSize,
    /// and prefill step size onto top of the user's RAM-profile defaults.
    /// Returns nil if profiling fails (e.g. MLX model dirs don't expose a
    /// GGUF header), in which case the caller falls back to `baseConfig`.
    ///
    // MARK: - Lifecycle

    public func cancelGeneration() async {
        providerLogger.info("CANCEL_GENERATION: Stopping MLX generation")
        if let task = activeGenerationTask {
            task.cancel()
            activeGenerationTask = nil
        }
    }

    public func unload() async {
        let taskToCancel = activeGenerationTask
        activeGenerationTask = nil
        currentConversationId = nil
        clearAllConversationCaches()
        if let task = taskToCancel {
            task.cancel()
        }
        await mlxEngine.unload()
        MLX.Memory.clearCache()
        let remaining = MLX.Memory.activeMemory
        providerLogger.info("MLX_MEMORY: After unload - active memory: \(remaining / 1024 / 1024)MB")
    }

    public func loadModel() async throws -> ModelCapabilities {
        providerLogger.info("LOAD_MODEL: Explicitly loading MLX model")
        let (model, _) = try await mlxEngine.loadModelIfNeeded(
            identifier: identifier,
            onModelLoadingStarted: onModelLoadingStarted,
            onModelLoadingCompleted: onModelLoadingCompleted
        )

        let configPath = URL(fileURLWithPath: modelPath).appendingPathComponent("config.json")
        guard FileManager.default.fileExists(atPath: configPath.path) else {
            throw MLXError.invalidModelStructure("Missing config.json")
        }
        let configData = try Data(contentsOf: configPath)
        guard let configJson = try JSONSerialization.jsonObject(with: configData) as? [String: Any] else {
            throw MLXError.invalidModelStructure("Invalid config.json format")
        }
        // config.json states the trained window. When it does not, assume the
        // shared default and say so, rather than inventing a number per provider.
        let contextSize: Int
        if let declared = configJson["max_position_embeddings"] as? Int, declared > 0 {
            contextSize = declared
        } else {
            contextSize = ModelDefaults.globalContextWindow
            providerLogger.warning("MLX CAPABILITIES: \(configPath.lastPathComponent) declares no max_position_embeddings; assuming \(contextSize) tokens")
        }
        let maxTokens = contextSize / 2
        let modelName = URL(fileURLWithPath: modelPath).lastPathComponent
        return ModelCapabilities(
            contextSize: contextSize,
            maxTokens: maxTokens,
            supportsStreaming: true,
            providerType: "MLX",
            modelName: modelName
        )
    }

    public func getLoadedStatus() async -> Bool {
        return await mlxEngine.isLoaded()
    }

    // MARK: - Cache management

    private func clearAllConversationCaches() {
        let count = conversationCaches.count
        conversationCaches.removeAll()
        conversationAccessTimes.removeAll()
        providerLogger.info("KV_CACHE_CLEAR: Cleared \(count) cached conversation states")
    }
}

/// Adapter that conforms an MLX model + tokenizer to the engine protocol.
///
/// The engine owns model loading/unloading and the prompt building for Apple's
/// chat-template pipeline. Per-conversation KV cache management stays in the
/// provider; the engine is conversation-agnostic. Marked @MainActor because
/// MLX's ModelContext/Tokenizer types are MainActor-isolated.
@MainActor
public final class MLXEngine {
    private let modelPath: String
    private nonisolated(unsafe) var cachedModel: (model: any LanguageModel, tokenizer: Tokenizers.Tokenizer)?
    private nonisolated(unsafe) var cachedModelPath: String?

    public init(modelPath: String) {
        self.modelPath = modelPath
    }

    public func isLoaded() -> Bool {
        return cachedModel != nil
    }

    /// Load the model+tokenizer, using the cache when path matches.
    /// The callbacks fire only on the first load (cache miss).
    public func loadModelIfNeeded(
        identifier: String,
        onModelLoadingStarted: ((String, String) -> Void)?,
        onModelLoadingCompleted: ((String) -> Void)?
    ) async throws -> (model: any LanguageModel, tokenizer: Tokenizers.Tokenizer) {
        if let cached = cachedModel, cachedModelPath == modelPath {
            return cached
        }

        let modelName = URL(fileURLWithPath: modelPath).lastPathComponent
        onModelLoadingStarted?(identifier, modelName)
        providerLogger.info("MODEL_LOADING: Starting to load \(modelName)")

        let modelURL = URL(fileURLWithPath: modelPath)
        let (baseModel, tokenizer) = try await AppleMLXAdapter().loadModel(from: modelURL)

        cachedModel = (baseModel, tokenizer)
        cachedModelPath = modelPath

        onModelLoadingCompleted?(identifier)
        providerLogger.info("MODEL_LOADING: Completed loading \(modelName)")
        return (baseModel, tokenizer)
    }

    /// Release the cached model and clear adapter caches.
    public func unload() {
        cachedModel = nil
        cachedModelPath = nil
    }

    /// Build the chat-template messages list and the rendered prompt.
    ///
    /// Returns the full messages list (including system prompt and tool
    /// guidance) and a short summary of the rendered prompt. The provider
    /// passes the messages list to MLXLMCommon.generate; the summary is for
    /// logging only.
    public func buildPrompt(
        model: any LanguageModel,
        tokenizer: Tokenizers.Tokenizer,
        messages: [OpenAIChatMessage],
        systemPrompt: String,
        tools: [OpenAITool]?,
        toolsEnabled: Bool
    ) async throws -> (messages: [Message], prompt: String) {
        var chatMessages: [Message] = []

        let effectiveSystemPrompt: String
        if !systemPrompt.isEmpty {
            effectiveSystemPrompt = systemPrompt
        } else if let tools = tools, !tools.isEmpty, toolsEnabled {
            effectiveSystemPrompt = SystemPromptManager.shared.generateSystemPrompt(toolsEnabled: true)
        } else {
            effectiveSystemPrompt = SystemPromptManager.shared.generateSystemPrompt(toolsEnabled: false)
        }

        if !effectiveSystemPrompt.isEmpty {
            var systemMessage: Message = [:]
            systemMessage["role"] = "system"
            systemMessage["content"] = effectiveSystemPrompt
            chatMessages.append(systemMessage)
        }

        if let tools = tools, !tools.isEmpty {
            let toolGuidance = LocalProviderCore.buildToolInstructions(tools)
            if !toolGuidance.isEmpty {
                let existing = chatMessages.firstIndex(where: { ($0["role"] as? String) == "system" })
                if let idx = existing {
                    let prev = (chatMessages[idx]["content"] as? String) ?? ""
                    chatMessages[idx]["content"] = prev + "\n\n" + toolGuidance
                } else {
                    var sysMsg: Message = [:]
                    sysMsg["role"] = "system"
                    sysMsg["content"] = toolGuidance
                    chatMessages.insert(sysMsg, at: 0)
                }
            }
        }

        for msg in messages {
            var mlxMessage: Message = [:]
            mlxMessage["role"] = msg.role
            mlxMessage["content"] = msg.content
            if let toolCallId = msg.toolCallId {
                mlxMessage["tool_call_id"] = toolCallId
            }
            if let toolCalls = msg.toolCalls {
                mlxMessage["tool_calls"] = toolCalls.map { toolCall in
                    return [
                        "id": toolCall.id,
                        "type": toolCall.type,
                        "function": [
                            "name": toolCall.function.name,
                            "arguments": toolCall.function.arguments
                        ]
                    ] as [String: any Sendable]
                }
            }
            chatMessages.append(mlxMessage)
        }

        let prompt = try tokenizer.applyChatTemplate(
            messages: chatMessages,
            chatTemplate: nil,
            addGenerationPrompt: true,
            truncation: false,
            maxLength: nil,
            tools: nil,
            additionalContext: ["add_generation_prompt": true]
        )

        return (chatMessages, "\(prompt.count) tokens")
    }

    /// Stream a completion, yielding engine-agnostic events.
    ///
    /// Bridges Apple's MLXLMCommon.generate AsyncSequence to the
    /// `LocalProviderEvent` protocol. The AppleMLXAdapter already handles
    /// the thinking-tag state machine; this method's only job is to convert
    /// the per-token chunks into events.
    public func generateStream(
        model: any LanguageModel,
        tokenizer: Tokenizers.Tokenizer,
        messages: [Message],
        tools: [ToolSpec]?,
        cache: [KVCache]?,
        maxTokens: Int,
        temperature: Float,
        topP: Float,
        repetitionPenalty: Float? = nil,
        repetitionContextSize: Int = 20,
        kvBits: Int? = nil,
        kvGroupSize: Int = 64,
        quantizedKVStart: Int = 0,
        maxKVSize: Int? = nil,
        prefillStepSize: Int = 512
    ) -> AsyncThrowingStream<LocalProviderEvent, Error> {
        return AsyncThrowingStream { continuation in
            Task { @MainActor in
                do {
                    let inputTokens = try tokenizer.applyChatTemplate(
                        messages: messages,
                        chatTemplate: nil,
                        addGenerationPrompt: true,
                        truncation: false,
                        maxLength: nil,
                        tools: nil,
                        additionalContext: ["add_generation_prompt": true]
                    )

                    let input = LMInput(tokens: MLXArray(inputTokens))
                    let modelConfig = ModelConfiguration(id: "mlx-local")
                    let context = ModelContext(
                        configuration: modelConfig,
                        model: model,
                        processor: StandInUserInputProcessor(),
                        tokenizer: TokenizerBridge(tokenizer)
                    )

                    let parameters = GenerateParameters(
                        maxTokens: maxTokens,
                        maxKVSize: maxKVSize,
                        kvBits: kvBits,
                        kvGroupSize: kvGroupSize,
                        quantizedKVStart: quantizedKVStart,
                        temperature: temperature,
                        topP: topP,
                        repetitionPenalty: repetitionPenalty,
                        repetitionContextSize: repetitionContextSize,
                        prefill: .init(stepSize: prefillStepSize, chunking: .remainder)
                    )

                    var completionChars = 0
                    for await item in try MLXLMCommon.generate(
                        input: input,
                        cache: cache,
                        parameters: parameters,
                        context: context
                    ) {
                        if Task.isCancelled {
                            continuation.yield(.finished(reason: .cancelled))
                            break
                        }
                        if let chunk = item.chunk {
                            completionChars += chunk.count
                            continuation.yield(.textDelta(String(chunk)))
                        }
                    }

                    let promptTokensEstimate = messages.reduce(0) { $0 + ((($1["content"] as? String) ?? "").count / 4) }
                    let completionTokensEstimate = completionChars / 4
                    continuation.yield(.usage(
                        promptTokens: promptTokensEstimate,
                        completionTokens: completionTokensEstimate
                    ))
                    continuation.yield(.finished(reason: .stop))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }
}
