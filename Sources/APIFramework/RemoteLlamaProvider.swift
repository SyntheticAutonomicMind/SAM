// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import Foundation
import ConfigurationSystem
import Logging

private let logger = Logger(label: "com.sam.api.remoteLlama")

/// Provider for remote llama.cpp server instances (OpenAI-compatible API).
///
/// Connects to llama.cpp server, text-generation-inference, vLLM, LM Studio,
/// and other OpenAI-compatible inference servers running on remote hardware.
///
/// Key features:
/// - OpenAI-compatible chat completions API
/// - Streaming support via SSE
/// - Tool calling (for models that support it)
/// - Deterministic serialization for prompt caching
/// - Configurable base URL and API key
public class RemoteLlamaProvider: AIProvider {
    public let identifier: String
    public let config: ProviderConfiguration

    private let requestId: String

    public init(config: ProviderConfiguration) {
        self.identifier = config.providerId
        self.config = config
        self.requestId = UUID().uuidString.prefix(8).lowercased()
        logger.info("RemoteLlamaProvider initialized for \(config.providerId)")
    }

    // MARK: - AIProvider Protocol

    public func processChatCompletion(_ request: OpenAIChatRequest) async throws -> ServerOpenAIChatResponse {
        guard let baseURL = config.baseURL else {
            throw ProviderError.invalidConfiguration("Remote llama.cpp server requires a base URL (e.g., http://192.168.1.100:8080)")
        }

        let endpoint = buildEndpointURL(baseURL: baseURL, path: "chat/completions")
        guard let url = URL(string: endpoint) else {
            throw ProviderError.invalidConfiguration("Invalid base URL: \(baseURL)")
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        addAuthHeader(to: &urlRequest)
        RemoteProviderHTTP.applyCustomHeaders(config.customHeaders, to: &urlRequest)

        // Build request using shared builder with deterministic serialization and cache_control
        let requestBody = request.buildOpenAICompatibleRequestBody(cacheControl: true, provider: config)

        do {
            urlRequest.httpBody = try deterministicJSONData(from: requestBody)
        } catch {
            throw ProviderError.networkError("Failed to serialize request: \(error.localizedDescription)")
        }

        let configuredTimeout = TimeInterval(config.timeoutSeconds ?? 300)
        urlRequest.timeoutInterval = max(configuredTimeout, 300)

        logger.debug("Sending request to remote llama.cpp server [req:\(requestId)]")

        do {
            let (data, response) = try await URLSession.shared.data(for: urlRequest)

            guard let httpResponse = response as? HTTPURLResponse else {
                throw ProviderError.networkError("Invalid response type")
            }

            logger.debug("Remote llama.cpp response [req:\(requestId)]: \(httpResponse.statusCode)")

            guard 200...299 ~= httpResponse.statusCode else {
                if let errorData = String(data: data, encoding: .utf8) {
                    logger.error("Remote llama.cpp error [req:\(requestId)]: \(errorData)")
                }
                throw ProviderError.networkError("Remote llama.cpp server returned status \(httpResponse.statusCode)")
            }

            let serverResponse = try JSONDecoder().decode(ServerOpenAIChatResponse.self, from: data)
            logger.debug("Successfully processed remote llama.cpp response [req:\(requestId)]")

            return serverResponse

        } catch let error as ProviderError {
            throw error
        } catch {
            logger.error("Remote llama.cpp request failed [req:\(requestId)]: \(error)")
            throw ProviderError.networkError("Network error: \(error.localizedDescription)")
        }
    }

    public func processStreamingChatCompletion(_ request: OpenAIChatRequest) async throws -> AsyncThrowingStream<ServerOpenAIChatStreamChunk, Error> {
        guard let baseURL = config.baseURL else {
            throw ProviderError.invalidConfiguration("Remote llama.cpp server requires a base URL")
        }

        let endpoint = buildEndpointURL(baseURL: baseURL, path: "chat/completions")
        guard let url = URL(string: endpoint) else {
            throw ProviderError.invalidConfiguration("Invalid base URL: \(baseURL)")
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        addAuthHeader(to: &urlRequest)
        RemoteProviderHTTP.applyCustomHeaders(config.customHeaders, to: &urlRequest)

        // Build request with streaming enabled, deterministic serialization, and cache_control
        let requestBody = request.buildOpenAICompatibleRequestBody(streamEnabled: true, cacheControl: true, provider: config)

        do {
            urlRequest.httpBody = try deterministicJSONData(from: requestBody)
        } catch {
            throw ProviderError.networkError("Failed to serialize request: \(error.localizedDescription)")
        }

        let configuredTimeout = TimeInterval(config.timeoutSeconds ?? 300)
        urlRequest.timeoutInterval = max(configuredTimeout, 300)

        logger.debug("Sending streaming request to remote llama.cpp server [req:\(requestId)]")

        return AsyncThrowingStream { continuation in
            Task {
                do {
                    let (bytes, response) = try await URLSession.shared.bytes(for: urlRequest)

                    guard let httpResponse = response as? HTTPURLResponse else {
                        continuation.finish(throwing: ProviderError.networkError("Invalid response type"))
                        return
                    }

                    guard 200...299 ~= httpResponse.statusCode else {
                        continuation.finish(throwing: ProviderError.networkError("Remote llama.cpp server returned status \(httpResponse.statusCode)"))
                        return
                    }

                    var buffer = ""
                    for try await line in bytes.lines {
                        guard line.hasPrefix("data: ") else { continue }
                        let dataString = String(line.dropFirst(6))

                        if dataString == "[DONE]" {
                            break
                        }

                        buffer += dataString
                        guard let jsonData = buffer.data(using: .utf8) else { continue }

                        if let chunk = try? JSONDecoder().decode(ServerOpenAIChatStreamChunk.self, from: jsonData) {
                            buffer = ""
                            continuation.yield(chunk)
                        } else {
                            // Decode failed - clear buffer to avoid unbounded growth
                            // from a malformed/non-JSON chunk that will never decode.
                            buffer = ""
                        }
                    }

                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    // MARK: - URL Helpers

    /// Build a fully-qualified URL for the llama.cpp OpenAI-compatible API.
    /// CRITICAL FIX: Handles baseURL that may or may not include a /v1 suffix.
    /// Previously: "\(baseURL)/v1/models" would produce "http://host/v1/v1/models"
    /// when baseURL already included "/v1". Now properly normalizes.
    private func buildEndpointURL(baseURL: String, path: String) -> String {
        let cleanBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        if cleanBase.hasSuffix("/v1") {
            return "\(cleanBase)/\(path)"
        }
        return "\(cleanBase)/v1/\(path)"
    }

    public func getAvailableModels() async throws -> ServerOpenAIModelsResponse {
        guard let baseURL = config.baseURL else {
            throw ProviderError.invalidConfiguration("Remote llama.cpp server requires a base URL (e.g., http://192.168.1.100:8080)")
        }

        let data: Data
        do {
            data = try await fetchJSON(path: "models", baseURL: baseURL)
        } catch let error as ProviderError {
            throw error
        } catch {
            throw ProviderError.networkError("Failed to fetch models: \(error.localizedDescription)")
        }

        // llama.cpp reports the context size under several different keys
        // depending on build. Parse them all through the shared reader so this
        // path and fetchModelCapabilities() cannot drift apart.
        let entries = LlamaServerCapabilities.parseModelsResponse(data)
        var contextLengths: [String: Int] = [:]
        for entry in entries {
            for key in entry.keys {
                contextLengths[key] = entry.contextWindow
            }
        }

        // Decode using ServerOpenAIModelsResponse
        let modelsResponse = try JSONDecoder().decode(ServerOpenAIModelsResponse.self, from: data)

        // Re-inject context_length into the decoded models (CodingKey mismatch fix).
        let enrichedModels = modelsResponse.data.map { model -> ServerOpenAIModel in
            if let ctxLen = LlamaServerCapabilities.lookup(model.id, in: contextLengths) {
                return ServerOpenAIModel(
                    id: model.id,
                    object: model.object,
                    created: model.created,
                    ownedBy: model.ownedBy,
                    contextWindow: ctxLen,
                    maxCompletionTokens: model.maxCompletionTokens,
                    maxRequestTokens: model.maxRequestTokens,
                    category: model.category,
                    vendor: model.vendor
                )
            }
            return model
        }

        return ServerOpenAIModelsResponse(
            object: modelsResponse.object,
            data: enrichedModels
        )
    }

    // MARK: - Model Capabilities Fetching

    /// Context sizes reported by the server, keyed for lookup.
    ///
    /// Queries both `/v1/models` and `/props` because llama.cpp builds disagree
    /// about where the number lives: some publish `context_length` on the model
    /// entry, others only `meta.n_ctx`. `/props` reports `n_ctx` on every build
    /// observed and describes the model actually loaded, so it wins on conflict.
    ///
    /// Never fabricates a value. A server that reports nothing produces an empty
    /// table, and the caller decides what to assume and labels it as assumed -
    /// the old code returned 8192 for servers configured with 131072.
    public func fetchModelCapabilities() async throws -> [String: Int] {
        guard let baseURL = config.baseURL else {
            throw ProviderError.invalidConfiguration("Remote llama.cpp server requires a base URL")
        }

        let modelsEntries = (try? await fetchJSON(path: "models", baseURL: baseURL))
            .map { LlamaServerCapabilities.parseModelsResponse($0) } ?? []

        let propsEntry = (try? await fetchRootJSON(path: "props", baseURL: baseURL))
            .flatMap { LlamaServerCapabilities.parsePropsResponse($0) }

        guard !modelsEntries.isEmpty || propsEntry != nil else {
            throw ProviderError.responseNormalizationFailed(
                "llama.cpp server at \(baseURL) reported no context sizes"
            )
        }

        let capabilities = LlamaServerCapabilities.merge(models: modelsEntries, props: propsEntry)
        logger.info("Remote llama.cpp [\(requestId)] learned \(capabilities.count) context-size keys from \(baseURL)")
        return capabilities
    }

    /// GET a path under the OpenAI-compatible `/v1` prefix.
    private func fetchJSON(path: String, baseURL: String) async throws -> Data {
        let endpoint = buildEndpointURL(baseURL: baseURL, path: path)
        guard let url = URL(string: endpoint) else {
            throw ProviderError.invalidConfiguration("Invalid base URL: \(baseURL)")
        }
        return try await performGET(url: url)
    }

    /// GET a path at the server root. llama.cpp exposes `/props` and `/health`
    /// outside `/v1`, so the version prefix must not be applied here.
    private func fetchRootJSON(path: String, baseURL: String) async throws -> Data {
        var cleanBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        if cleanBase.hasSuffix("/v1") {
            cleanBase = String(cleanBase.dropLast(3))
        }
        guard let url = URL(string: "\(cleanBase)/\(path)") else {
            throw ProviderError.invalidConfiguration("Invalid base URL: \(baseURL)")
        }
        return try await performGET(url: url)
    }

    private func performGET(url: URL) async throws -> Data {
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "GET"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        addAuthHeader(to: &urlRequest)
        // Capability lookups happen on the interactive path. A slow or offline
        // host must fail fast rather than stall a turn behind the request timeout.
        urlRequest.timeoutInterval = 10

        let (data, response) = try await URLSession.shared.data(for: urlRequest)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ProviderError.networkError("Invalid response type")
        }
        guard 200...299 ~= httpResponse.statusCode else {
            throw ProviderError.networkError("Status \(httpResponse.statusCode) from \(url.path)")
        }
        return data
    }

    public func supportsModel(_ model: String) -> Bool {
        // Check configured models first, then accept any model if no models configured
        if config.models.isEmpty {
            return true
        }
        return config.models.contains(model) || model.hasPrefix("remote_llama/")
    }

    public func validateConfiguration() async throws -> Bool {
        guard config.baseURL != nil else {
            throw ProviderError.invalidConfiguration("Base URL is required for remote llama.cpp server")
        }

        return true
    }

    public func getLoadedStatus() async -> Bool {
        // Remote servers are always "loaded" - they manage their own models
        return true
    }

    // MARK: - Authentication

    /// Attach a bearer token when one is configured.
    ///
    /// Unauthenticated llama-server endpoints are the common case, so the header
    /// is added only when the user supplied a key.
    private func addAuthHeader(to request: inout URLRequest) {
        guard let apiKey = config.apiKey, !apiKey.isEmpty else { return }
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
    }
}
