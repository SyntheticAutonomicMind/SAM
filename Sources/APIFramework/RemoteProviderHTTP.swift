// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import Foundation
import Logging

/// Shared HTTP helpers for remote API providers.
///
/// Before this utility existed, every remote provider duplicated ~40 lines of
/// URLRequest creation, header setting, timeout configuration, response
/// handling, and error parsing. This struct centralizes that boilerplate so
/// providers only need to describe what's unique (URL construction, request
/// body, custom headers) and delegate the rest.
///
/// Typical usage:
/// ```swift
/// let requestBody = request.buildOpenAICompatibleRequestBody(cacheControl: true)
/// let urlRequest = try RemoteProviderHTTP.buildChatCompletionRequest(
///     baseURL: baseURL, apiKey: apiKey, requestBody: requestBody,
///     timeoutSeconds: config.timeoutSeconds
/// )
/// let response = try await RemoteProviderHTTP.executeChatCompletion(
///     urlRequest: urlRequest, providerName: "DeepSeek",
///     requestId: requestId, logger: logger
/// )
/// ```
public struct RemoteProviderHTTP {

    /// Minimum timeout enforced for all requests (5 minutes).
    /// Tool-enabled requests to 7B models need this headroom.
    public static let minimumTimeout: TimeInterval = 300

    /// Build a standard URLRequest for an OpenAI-compatible `/chat/completions`
    /// endpoint with Bearer token authentication.
    ///
    /// - Parameters:
    ///   - baseURL: The provider's base URL (e.g. `https://api.deepseek.com/v1`).
    ///   - endpointPath: The path after the base URL (defaults to `chat/completions`).
    ///   - apiKey: The API key. If provided, a `Bearer` authorization header is added.
    ///   - requestBody: The request body dictionary to serialize.
    ///   - customHeaders: Additional headers to set (provider-specific identification
    ///     headers like OpenRouter's `HTTP-Referer` / `X-Title`).
    ///   - timeoutSeconds: Configured timeout in seconds. A minimum of 300s is enforced.
    /// - Returns: A configured `URLRequest` ready for `URLSession`.
    /// - Throws: `ProviderError.networkError` if the body can't be serialized or the URL is invalid.
    public static func buildChatCompletionRequest(
        baseURL: String,
        endpointPath: String = "chat/completions",
        apiKey: String?,
        requestBody: [String: Any],
        customHeaders: [String: String]? = nil,
        timeoutSeconds: Int? = nil
    ) throws -> URLRequest {
        let path = endpointPath.hasPrefix("/") ? String(endpointPath.dropFirst()) : endpointPath
        guard let url = URL(string: "\(baseURL)/\(path)") else {
            throw ProviderError.invalidConfiguration("Invalid base URL: \(baseURL)")
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")

        if let apiKey = apiKey, !apiKey.isEmpty {
            urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        // Apply custom headers after defaults (can override).
        Self.applyCustomHeaders(customHeaders, to: &urlRequest)

        do {
            urlRequest.httpBody = try deterministicJSONData(from: requestBody)
        } catch {
            throw ProviderError.networkError("Failed to serialize request: \(error.localizedDescription)")
        }

        let configuredTimeout = TimeInterval(timeoutSeconds ?? Int(minimumTimeout))
        urlRequest.timeoutInterval = max(configuredTimeout, minimumTimeout)

        return urlRequest
    }

    /// Apply user-configured custom headers to a request.
    ///
    /// Providers that build their `URLRequest` by hand (instead of going through
    /// `buildChatCompletionRequest`) call this so `config.customHeaders` is
    /// honoured everywhere. Applied after the defaults, so a custom header can
    /// override e.g. `Authorization` or `Content-Type`.
    public static func applyCustomHeaders(_ headers: [String: String]?, to request: inout URLRequest) {
        guard let headers = headers else { return }
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
    }

    /// Execute a chat completion HTTP request and decode the response.
    ///
    /// This centralizes the response-handling pattern that was duplicated across
    /// 7 providers: checking the HTTP status, extracting error messages from
    /// response bodies (with JSON `error.message` parsing), and decoding to
    /// `ServerOpenAIChatResponse`.
    ///
    /// - Parameters:
    ///   - urlRequest: The configured URLRequest.
    ///   - providerName: Human-readable name for log messages.
    ///   - requestId: UUID prefix for request tracing.
    ///   - logger: Logger for diagnostics.
    /// - Returns: Decoded `ServerOpenAIChatResponse`.
    /// - Throws: `ProviderError` with appropriate error type based on status code.
    public static func executeChatCompletion(
        urlRequest: URLRequest,
        providerName: String,
        requestId: String,
        logger: Logger
    ) async throws -> ServerOpenAIChatResponse {
        do {
            let (data, response) = try await URLSession.shared.data(for: urlRequest)

            guard let httpResponse = response as? HTTPURLResponse else {
                throw ProviderError.networkError("Invalid response type")
            }

            logger.debug("\(providerName) API response [req:\(requestId.prefix(8))]: \(httpResponse.statusCode)")

            guard 200...299 ~= httpResponse.statusCode else {
                let (errorMessage, errorType) = extractError(from: data, status: httpResponse.statusCode, providerName: providerName)

                if let errorData = String(data: data, encoding: .utf8) {
                    logger.error("\(providerName) API error [req:\(requestId.prefix(8))]: \(errorData)")
                }

                throw errorType(errorMessage)
            }

            let decodedResponse = try JSONDecoder().decode(ServerOpenAIChatResponse.self, from: data)
            logger.debug("Successfully processed \(providerName) response [req:\(requestId.prefix(8))]")
            return decodedResponse

        } catch let error as ProviderError {
            throw error
        } catch {
            logger.error("\(providerName) API request failed [req:\(requestId.prefix(8))]: \(error)")
            throw ProviderError.networkError("Network error: \(error.localizedDescription)")
        }
    }

    /// Build a standard URLRequest for a `GET` request (used for `/models` endpoint).
    public static func buildGetRequest(
        urlString: String,
        apiKey: String?,
        timeoutInterval: TimeInterval = 30
    ) throws -> URLRequest {
        guard let url = URL(string: urlString) else {
            throw ProviderError.invalidConfiguration("Invalid URL: \(urlString)")
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "GET"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")

        if let apiKey = apiKey, !apiKey.isEmpty {
            urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        urlRequest.timeoutInterval = timeoutInterval
        return urlRequest
    }

    /// Parse an HTTP error response body to extract the error message and
    /// determine the appropriate `ProviderError` case.
    ///
    /// Many OpenAI-compatible APIs return errors in the format:
    /// `{"error": {"message": "...", "code": "rate_limit", "type": "..."}}`
    ///
    /// - Parameters:
    ///   - data: The raw response body data.
    ///   - status: The HTTP status code.
    ///   - providerName: For fallback error messages.
    /// - Returns: A tuple of (errorMessage, errorType) where `errorType` is a
    ///   closure that constructs the appropriate `ProviderError` from a message string.
    public static func extractError(
        from data: Data,
        status: Int,
        providerName: String
    ) -> (message: String, errorType: (String) -> ProviderError) {
        var errorMessage = "\(providerName) returned status \(status)"
        var errorType: (String) -> ProviderError = { ProviderError.networkError($0) }

        if let errorData = String(data: data, encoding: .utf8), !errorData.isEmpty {
            errorMessage = errorData.prefix(200).description
        }

        // Try to parse JSON error response for a useful message.
        if let errorJson = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let error = errorJson["error"] as? [String: Any],
           let message = error["message"] as? String {
            errorMessage = "\(providerName) error: \(message)"
        }

        // Map status codes to specific ProviderError cases.
        switch status {
        case 401:
            errorType = ProviderError.authenticationFailed
        case 429:
            errorType = ProviderError.rateLimitExceeded
        default:
            errorType = ProviderError.networkError
        }

        return (errorMessage, errorType)
    }

    // MARK: - SSE streaming

    /// Stream a chat completion over Server-Sent Events.
    ///
    /// The shared streaming path for OpenAI-compatible providers. Replaces the
    /// fallback in `AIProvider+Defaults` that called the non-streaming endpoint
    /// and replayed the finished answer word by word - the model's output was
    /// not streamed at all, and the caller waited for the whole completion
    /// before seeing anything.
    ///
    /// Reads `data: {...}` events until `[DONE]`, decodes each chunk into
    /// `ServerOpenAIChatStreamChunk` (with a lenient fallback for servers that
    /// omit some envelope fields), and surfaces reasoning deltas
    /// (`reasoning_content` / `reasoning`) as a single "thinking" tool chunk.
    /// If the server ignores `stream: true` and returns a whole JSON response,
    /// the body is decoded and replayed through `OpenAIStreamConverter`.
    ///
    /// - Parameters:
    ///   - urlRequest: A request built with `stream: true` in the body.
    ///   - providerName: For logs and error messages.
    ///   - requestId: UUID prefix for tracing.
    ///   - logger: Logger for diagnostics.
    public static func streamChatCompletion(
        urlRequest: URLRequest,
        providerName: String,
        requestId: String,
        logger: Logger
    ) -> AsyncThrowingStream<ServerOpenAIChatStreamChunk, Error> {
        AsyncThrowingStream { continuation in
            Task {
                do {
                    if Task.isCancelled {
                        continuation.finish()
                        return
                    }

                    let (bytes, response) = try await URLSession.shared.bytes(for: urlRequest)

                    guard let httpResponse = response as? HTTPURLResponse else {
                        continuation.finish(throwing: ProviderError.networkError("Invalid response type"))
                        return
                    }

                    logger.debug("\(providerName) streaming response [req:\(requestId.prefix(8))]: \(httpResponse.statusCode)")

                    guard 200...299 ~= httpResponse.statusCode else {
                        var errorBody = ""
                        for try await byte in bytes {
                            errorBody.append(Character(UnicodeScalar(byte)))
                            if errorBody.count > 2000 { break }
                        }
                        logger.error("\(providerName) streaming HTTP error [req:\(requestId.prefix(8))]: \(httpResponse.statusCode) - \(errorBody.prefix(500))")
                        continuation.finish(throwing: ProviderError.fromHTTPStatus(httpResponse.statusCode, body: errorBody, provider: providerName))
                        return
                    }

                    var sseBuffer = Data()
                    let eventTerminator = Data([0x0A, 0x0A])  // \n\n
                    var sawDataLine = false
                    var rawBody = Data()
                    var reasoningBuffer = ""
                    var reasoningFlushed = false

                    /// Emit the accumulated reasoning as a single thinking chunk.
                    func flushReasoning() {
                        guard !reasoningFlushed, !reasoningBuffer.isEmpty else { return }
                        reasoningFlushed = true
                        let chunk = ServerOpenAIChatStreamChunk(
                            id: requestId,
                            object: "chat.completion.chunk",
                            created: Int(Date().timeIntervalSince1970),
                            model: providerName,
                            choices: [OpenAIChatStreamChoice(index: 0, delta: OpenAIChatDelta(), finishReason: nil)],
                            isToolMessage: true,
                            toolName: "thinking",
                            toolIcon: "brain.head.profile",
                            toolStatus: "running",
                            toolDetails: [reasoningBuffer]
                        )
                        continuation.yield(chunk)
                    }

                    func handleEvent(_ eventData: Data) {
                        guard let eventText = String(data: eventData, encoding: .utf8) else { return }
                        for line in eventText.components(separatedBy: "\n") {
                            guard line.hasPrefix("data:") else { continue }
                            sawDataLine = true
                            let jsonString = line.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !jsonString.isEmpty else { continue }

                            if jsonString == "[DONE]" { continue }
                            guard let jsonData = jsonString.data(using: .utf8) else { continue }

                            /// Reasoning deltas: accumulate and emit once, ahead of
                            /// the first content chunk.
                            if jsonString.contains("reasoning") {
                                if let reasoning = reasoningText(in: jsonData) {
                                    reasoningBuffer += reasoning
                                }
                            }

                            let chunk: ServerOpenAIChatStreamChunk?
                            if let strict = try? JSONDecoder().decode(ServerOpenAIChatStreamChunk.self, from: jsonData) {
                                chunk = strict
                            } else {
                                chunk = lenientStreamChunk(from: jsonData, requestId: requestId, providerName: providerName)
                            }
                            guard let decoded = chunk else {
                                logger.debug("\(providerName) SSE: undecodable chunk: \(jsonString.prefix(120))")
                                continue
                            }

                            /// Skip a pure-reasoning chunk (no content, no tools, no finish reason).
                            if decoded.choices.allSatisfy({
                                ($0.delta.content ?? "").isEmpty
                                    && ($0.delta.toolCalls ?? []).isEmpty
                                    && ($0.delta.role ?? "").isEmpty
                                    && $0.finishReason == nil
                            }) && reasoningText(in: jsonData) != nil {
                                continue
                            }

                            flushReasoning()
                            continuation.yield(decoded)
                        }
                    }

                    for try await byte in bytes {
                        if Task.isCancelled {
                            continuation.finish()
                            return
                        }
                        sseBuffer.append(byte)
                        if !sawDataLine, rawBody.count < 1_000_000 { rawBody.append(byte) }

                        while let range = sseBuffer.range(of: eventTerminator) {
                            let eventData = Data(sseBuffer[sseBuffer.startIndex..<range.lowerBound])
                            sseBuffer = Data(sseBuffer[range.upperBound...])
                            handleEvent(eventData)
                        }
                    }

                    /// Trailing event without a final blank line.
                    if !sseBuffer.isEmpty {
                        handleEvent(Data(sseBuffer))
                    }
                    flushReasoning()

                    /// The server ignored stream:true and returned a single JSON
                    /// body. Decode it and replay through the converter so the
                    /// caller still gets chunks.
                    if !sawDataLine,
                       let decoded = try? JSONDecoder().decode(ServerOpenAIChatResponse.self, from: rawBody) {
                        logger.debug("\(providerName) SSE: server returned a non-stream response; replaying \(decoded.choices.count) choice(s)")
                        for chunk in OpenAIStreamConverter.convertToStreamChunks(decoded) {
                            continuation.yield(chunk)
                        }
                    }

                    continuation.finish()
                } catch let error as ProviderError {
                    continuation.finish(throwing: error)
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    logger.error("\(providerName) streaming failed [req:\(requestId.prefix(8))]: \(error)")
                    continuation.finish(throwing: ProviderError.networkError("Network error: \(error.localizedDescription)"))
                }
            }
        }
    }

    /// Reasoning text carried by an OpenAI-compatible stream chunk
    /// (`reasoning_content` for DeepSeek/llama.cpp, `reasoning` for OpenRouter).
    static func reasoningText(in data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let delta = choices.first?["delta"] as? [String: Any] else {
            return nil
        }
        if let text = delta["reasoning_content"] as? String, !text.isEmpty { return text }
        if let text = delta["reasoning"] as? String, !text.isEmpty { return text }
        return nil
    }

    /// Decode a stream chunk whose envelope fields may be missing or renamed.
    ///
    /// Some OpenAI-compatible servers emit chunks without `object`/`model`
    /// (or with a numeric `created`), which the strict Decodable rejects.
    static func lenientStreamChunk(
        from data: Data,
        requestId: String,
        providerName: String
    ) -> ServerOpenAIChatStreamChunk? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let choices = (json["choices"] as? [[String: Any]]) ?? []
        var decodedChoices: [OpenAIChatStreamChoice] = []
        for (index, choice) in choices.enumerated() {
            let choiceIndex = choice["index"] as? Int ?? index
            let finishReason = choice["finish_reason"] as? String
            let delta = choice["delta"] as? [String: Any] ?? [:]
            let content = delta["content"] as? String
            let role = delta["role"] as? String
            var toolCalls: [OpenAIToolCall]?
            if let rawToolCalls = delta["tool_calls"] as? [[String: Any]],
               let toolData = try? JSONSerialization.data(withJSONObject: rawToolCalls),
               let parsed = try? JSONDecoder().decode([OpenAIToolCall].self, from: toolData) {
                toolCalls = parsed
            }
            decodedChoices.append(OpenAIChatStreamChoice(
                index: choiceIndex,
                delta: OpenAIChatDelta(role: role, content: content, toolCalls: toolCalls),
                finishReason: finishReason
            ))
        }
        return ServerOpenAIChatStreamChunk(
            id: json["id"] as? String ?? requestId,
            object: json["object"] as? String ?? "chat.completion.chunk",
            created: json["created"] as? Int ?? Int(Date().timeIntervalSince1970),
            model: json["model"] as? String ?? providerName,
            choices: decodedChoices
        )
    }
}
