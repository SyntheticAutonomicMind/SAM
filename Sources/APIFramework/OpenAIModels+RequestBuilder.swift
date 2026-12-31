// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtaries)

import Foundation
import ConfigurationSystem
import Logging
import Crypto

// MARK: - Deterministic JSON Serialization for Prompt Caching

/// Serializes a dictionary to JSON data with sorted keys for deterministic output.
/// This is critical for prompt caching: providers like Anthropic, OpenRouter, and OpenAI
/// compute cache keys from the request body. If keys are in different order each time,
/// the cache never hits. Sorted keys ensure byte-identical output across requests.
///
/// - Parameter dictionary: The dictionary to serialize
/// - Returns: JSON data with keys in sorted order
/// - Throws: JSONSerialization errors
private let requestBuilderLogger = Logger(label: "com.sam.api.requestbuilder")

public func deterministicJSONData(from dictionary: [String: Any]) throws -> Data {
    return try JSONSerialization.data(withJSONObject: dictionary, options: [.sortedKeys])
}

/// Serializes a dictionary to a JSON string with sorted keys for deterministic output.
/// Useful for debugging and logging cache-friendly requests.
///
/// - Parameter dictionary: The dictionary to serialize
/// - Returns: JSON string with keys in sorted order, or nil on failure
public func deterministicJSONString(from dictionary: [String: Any]) -> String? {
    guard let data = try? JSONSerialization.data(withJSONObject: dictionary, options: [.sortedKeys]) else {
        return nil
    }
    return String(data: data, encoding: .utf8)
}

// MARK: - OpenAIChatRequest Shared Request Builder

extension OpenAIChatRequest {
    /// Builds a fully-serialized OpenAI-compatible request dictionary with proper tool support.
    /// All OpenAI-compatible providers (OpenAI, Ollama, OpenRouter, DeepSeek, ZAI, etc.) should
    /// use this instead of manually constructing request bodies to ensure consistent tool calling.
    ///
    /// Handles:
    /// - Tool definitions from `self.tools`
    /// - Full message serialization including `tool_calls` and `tool_call_id`
    /// - Content trimming for trailing whitespace (prevents API rejection)
    /// - Tool result preview filtering (UI-only messages excluded)
    /// - Deterministic key ordering for cacheability
    /// - Cache control annotations for prompt caching
    ///
    /// - Parameters:
    ///   - modelOverride: Override the model name (e.g., strip provider prefix). Uses `self.model` if nil.
    ///   - maxTokensOverride: Override max tokens. Uses request/config values if nil.
    ///   - temperatureOverride: Override temperature. Uses request/config values if nil.
    ///   - streamEnabled: Whether to enable streaming. Default false.
    ///   - extraFields: Additional fields to merge into the request body (e.g., ZAI's "thinking").
    ///   - cacheControl: Whether to add cache_control annotation on the first system
    ///     message for prompt caching. Only the system message is annotated (not the
    ///     last user/assistant message) to preserve cache stability turn-to-turn.
    ///   - thinking: Thinking/reasoning configuration for extended thinking models.
    /// - Returns: Dictionary ready for JSONSerialization.
    public func buildOpenAICompatibleRequestBody(
        modelOverride: String? = nil,
        maxTokensOverride: Int? = nil,
        temperatureOverride: Double? = nil,
        streamEnabled: Bool = false,
        extraFields: [String: Any]? = nil,
        cacheControl: Bool = false,
        thinking: ThinkingConfig? = nil,
        provider: ProviderConfiguration? = nil
    ) -> [String: Any] {
        let modelForAPI: String
        if let override = modelOverride {
            modelForAPI = override
        } else if let provider {
            modelForAPI = ModelRouting.apiModelName(
                for: model,
                providerType: provider.providerType,
                providerId: provider.providerId,
                configuredModels: provider.models
            )
        } else {
            // No provider to ask: send the id as-is rather than guessing.
            // Taking the last path component destroyed vendor ids
            // (`nvidia/nemotron-3-ultra-550b-a55b:free` -> the bare name) and
            // local server file paths. Every call site passes `provider:`.
            modelForAPI = model
        }

        var requestBody: [String: Any] = [
            "model": modelForAPI,
            "messages": serializeMessages(cacheControl: cacheControl),
            "max_tokens": max(maxTokensOverride ?? maxTokens ?? 4096, ModelDefaults.minimumRequestedOutputTokens),
            "temperature": temperatureOverride ?? temperature ?? 0.7,
            "stream": streamEnabled
        ]

        /// The OpenAI "user" field pins a request to a llama-server slot for
        /// prompt-cache reuse (same user -> same slot -> cache hit). Other
        /// providers (OpenAI, Anthropic, etc.) either use it for abuse
        /// detection or ignore it, so the field is always safe to send.
        ///
        /// Default to conversationId when user is not explicitly set, so
        /// the same conversation always lands on the same slot even if
        /// callers forget to populate the dedicated field.
        if let user = user ?? conversationId {
            requestBody["user"] = user
        }

        // Add tools if present
        if let tools = tools, !tools.isEmpty {
            var serializedTools = tools.map { tool in
                let parameters: Any
                if let parametersData = tool.function.parametersJson.data(using: .utf8),
                   let parsedParameters = try? JSONSerialization.jsonObject(with: parametersData) {
                    parameters = parsedParameters
                } else {
                    parameters = [:]
                }

                var toolDict: [String: Any] = [
                    "type": tool.type,
                    "function": [
                        "name": tool.function.name,
                        "description": tool.function.description,
                        "parameters": parameters
                    ]
                ]

                // Note: cache_control is intentionally NOT added to tool definitions.
                // Adding it only to the last tool causes non-deterministic placement
                // (if tool order changes, the annotation moves, breaking cache).
                // The system-prompt cache_control breakpoint is sufficient for
                // prompt caching on Anthropic/OpenRouter.

                return toolDict
            }

            requestBody["tools"] = serializedTools

            /// TOOLS_SIG: sha256[:8] over the serialized tools array.
            ///
            /// llama.cpp-based servers fingerprint the tools list (Splash logs
            /// it as "tools 12·abcd1234") and the prompt cache is keyed on it
            /// too. When that fingerprint changes between requests of one turn
            /// the cached prefix is lost and every iteration re-prefills. This
            /// line makes it possible to tell whether our bytes are changing
            /// or whether the server is fingerprinting something else.
            if let toolsData = try? JSONSerialization.data(withJSONObject: serializedTools, options: [.sortedKeys]) {
                let digest = SHA256.hash(data: toolsData).map { String(format: "%02x", $0) }.joined().prefix(8)
                requestBuilderLogger.debug("TOOLS_SIG: \(serializedTools.count)·\(digest) (\(toolsData.count) bytes)")
            }
        }

        // Add top_p if specified
        if let topP = topP {
            requestBody["top_p"] = topP
        }

        /// top_k / min_p: llama.cpp (and the OpenAI-compatible servers built
        /// on it) read these from the request body. Other providers ignore
        /// unknown fields, so sending them when set is safe.
        if let topK = topK, topK > 0 {
            requestBody["top_k"] = topK
        }
        if let minP = minP, minP >= 0 {
            requestBody["min_p"] = minP
        }

        // Add thinking/reasoning configuration for providers that support it
        if let thinkingConfig = thinking ?? samConfig?.thinking {
            // Anthropic-style: thinking object with type and budget_tokens
            if let mode = thinkingConfig.mode {
                var thinkingDict: [String: Any] = ["type": mode]
                if let budget = thinkingConfig.budgetTokens {
                    thinkingDict["budget_tokens"] = budget
                }
                requestBody["thinking"] = thinkingDict
            }
            // OpenRouter/Responses API-style: reasoning object with effort
            if let effort = thinkingConfig.effort {
                requestBody["reasoning"] = ["effort": effort]
            }

            /// llama.cpp-style servers (and Splash) read the top-level
            /// `reasoning_effort` (values: none/minimal/low/medium/high/
            /// xhigh/max; "off" is "none"), not the `reasoning` object. Without
            /// it the server falls back to its own default effort - which was
            /// showing up as "effort absent" and silently running a thinking
            /// model at its default depth while the UI said otherwise.
            let llamaLike = provider.map {
                $0.providerType == .remoteLlama || $0.providerType == .custom
            } ?? false
            if llamaLike {
                if thinkingConfig.mode == "disabled" {
                    requestBody["reasoning_effort"] = "none"
                } else if let effort = thinkingConfig.effort {
                    requestBody["reasoning_effort"] = effort
                }
            }
        }

        // Merge any extra provider-specific fields
        if let extra = extraFields {
            for (key, value) in extra {
                requestBody[key] = value
            }
        }

        return requestBody
    }

    /// Serializes messages into the OpenAI-compatible format, preserving tool_calls and tool_call_id.
    /// Filters out tool result preview messages (UI-only with [TOOL_RESULT_STORED]/[TOOL_RESULT_PREVIEW] markers).
    ///
    /// - Parameter cacheControl: When true, adds cache_control annotation on the first
    ///   system message for prompt caching (Anthropic, OpenRouter). Only the system
    ///   message is annotated — not the last user/assistant message — to preserve
    ///   cache stability across turns.
    /// - Returns: Array of message dictionaries with deterministic key ordering.
    public func serializeMessages(cacheControl: Bool = false) -> [[String: Any]] {
        let filteredMessages = messages.filter { message in
            // Filter out tool result preview messages (UI-only)
            if let content = message.content {
                return !content.contains("[TOOL_RESULT_STORED]") && !content.contains("[TOOL_RESULT_PREVIEW]")
            }
            return true
        }

        // Find index for cache_control placement:
        // - System prompt (first system message) gets cache_control
        // NOTE: We deliberately do NOT place cache_control on the last user/assistant
        // message. That message changes every turn (it's the new user input or the
        // latest assistant response), so the cache_control annotation would move
        // between messages. The message that previously held cache_control would
        // lose the key, changing its JSON bytes and breaking the provider's prefix
        // match. This was the root cause of the 4k-only cache hit rate (only the
        // system prompt was cached). Keeping cache_control on the first system
        // message only provides a stable breakpoint that doesn't shift turn-to-turn.
        let firstSystemIndex = filteredMessages.firstIndex(where: { $0.role == "system" })

        return filteredMessages.enumerated().map { (index, message) in
            // Build with deterministic key ordering for cacheability
            var messageDict: [String: Any] = [:]
            messageDict["role"] = message.role

            // Include content if present (can be null for assistant messages with tool_calls)
            if let content = message.content {
                let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedContent.isEmpty {
                    messageDict["content"] = trimmedContent
                } else {
                    messageDict["content"] = NSNull()
                }
            } else {
                messageDict["content"] = NSNull()
            }

            // Include tool_calls for assistant messages
            if let toolCalls = message.toolCalls, !toolCalls.isEmpty {
                messageDict["tool_calls"] = toolCalls.map { toolCall in
                    return [
                        "id": toolCall.id,
                        "type": toolCall.type,
                        "function": [
                            "name": toolCall.function.name,
                            "arguments": toolCall.function.arguments
                        ]
                    ]
                }
            }

            // Include tool_call_id for tool result messages
            if let toolCallId = message.toolCallId {
                messageDict["tool_call_id"] = toolCallId
            }

            // Include reasoning_content for providers that use it (llama.cpp)
            if let reasoningContent = message.reasoningContent {
                messageDict["reasoning_content"] = reasoningContent
            }

            // Add cache_control annotation for prompt caching
            if cacheControl {
                // Only add cache_control to the first system message.
                // The last-user/assistant message was previously also annotated,
                // but that broke cache stability (see comment above).
                if index == firstSystemIndex {
                    messageDict["cache_control"] = ["type": "ephemeral"]
                }
            }

            // Include cache_control from message itself (for Anthropic-style per-message caching)
            if let msgCacheControl = message.cacheControl {
                messageDict["cache_control"] = ["type": msgCacheControl.type]
            }

            return messageDict
        }
    }
}
