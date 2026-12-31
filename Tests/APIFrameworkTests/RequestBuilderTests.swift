// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import APIFramework
@testable import ConfigurationSystem

/// Wire-shape (#7 audit): the request builder is the last place settings can be
/// silently rewritten before they reach a provider.
final class RequestBuilderTests: XCTestCase {

    private func makeRequest(maxTokens: Int? = nil, model: String = "openai/gpt-4o") -> OpenAIChatRequest {
        OpenAIChatRequest(
            model: model,
            messages: [OpenAIChatMessage(role: "user", content: "hi")],
            maxTokens: maxTokens,
            samConfig: nil
        )
    }

    private func provider(type: ProviderType, id: String, models: [String]) -> ProviderConfiguration {
        ProviderConfiguration(
            providerId: id,
            providerType: type,
            isEnabled: true,
            baseURL: "https://example.invalid/v1",
            models: models
        )
    }

    // MARK: - max_tokens floor

    /// The Max Tokens slider's minimum is 1024. A request must not raise the
    /// user's chosen value back up (it used to floor at 2048 here and 4096 in
    /// buildBaseRequest).
    func testChosenMaxTokensIsNotRaised() {
        let body = makeRequest(maxTokens: 1024).buildOpenAICompatibleRequestBody(streamEnabled: false)
        XCTAssertEqual(body["max_tokens"] as? Int, 1024)
    }

    func testAbsentMaxTokensFallsBackToDefault() {
        let body = makeRequest(maxTokens: nil).buildOpenAICompatibleRequestBody(streamEnabled: false)
        XCTAssertEqual(body["max_tokens"] as? Int, 4096)
    }

    // MARK: - user / conversation slot pinning

    /// The builder documents `user` as the thing that pins a request to a
    /// llama-server slot, defaulting to the conversation id. Nothing set
    /// conversationId, so no request ever carried it.
    func testConversationIdBecomesUser() {
        let request = OpenAIChatRequest(
            model: "remote_llama/Qwen3.8 Flash Next",
            messages: [OpenAIChatMessage(role: "user", content: "hi")],
            conversationId: "7D1E4A0C-0000-0000-0000-000000000001"
        )
        let body = request.buildOpenAICompatibleRequestBody(streamEnabled: false)
        XCTAssertEqual(body["user"] as? String, "7D1E4A0C-0000-0000-0000-000000000001")
    }

    func testExplicitUserWinsOverConversationId() {
        let request = OpenAIChatRequest(
            model: "remote_llama/m",
            messages: [OpenAIChatMessage(role: "user", content: "hi")],
            user: "custom-user",
            conversationId: "conv-id"
        )
        let body = request.buildOpenAICompatibleRequestBody(streamEnabled: false)
        XCTAssertEqual(body["user"] as? String, "custom-user")
    }

    // MARK: - model name

    func testBuilderUsesProviderAwareModelName() {
        let vendorID = "nvidia/nemotron-3-ultra-550b-a55b:free"
        let openrouter = provider(type: .openrouter, id: "openrouter-1", models: [vendorID])
        let request = OpenAIChatRequest(
            model: vendorID,
            messages: [OpenAIChatMessage(role: "user", content: "hi")]
        )
        let body = request.buildOpenAICompatibleRequestBody(streamEnabled: false, provider: openrouter)
        XCTAssertEqual(
            body["model"] as? String, vendorID,
            "an aggregator id the catalogue lists verbatim goes on the wire untouched"
        )
    }

    func testBuilderStripsOwnProviderPrefix() {
        let openai = provider(type: .openai, id: "openai", models: ["gpt-4o"])
        let request = OpenAIChatRequest(
            model: "openai/gpt-4o",
            messages: [OpenAIChatMessage(role: "user", content: "hi")]
        )
        let body = request.buildOpenAICompatibleRequestBody(streamEnabled: false, provider: openai)
        XCTAssertEqual(body["model"] as? String, "gpt-4o")
    }

    // MARK: - Sampling fields (top_k / min_p)

    func testBuilderEmitsTopKAndMinP() {
        let provider = self.provider(type: .openai, id: "openai", models: ["gpt-4o"])
        let request = OpenAIChatRequest(
            model: "openai/gpt-4o",
            messages: [OpenAIChatMessage(role: "user", content: "hi")],
            temperature: 1.0,
            topP: 0.95,
            topK: 20,
            minP: 0.05
        )
        let body = request.buildOpenAICompatibleRequestBody(streamEnabled: false, provider: provider)
        XCTAssertEqual(body["temperature"] as? Double, 1.0)
        XCTAssertEqual(body["top_p"] as? Double, 0.95)
        XCTAssertEqual(body["top_k"] as? Int, 20)
        XCTAssertEqual(body["min_p"] as? Double, 0.05)
    }

    func testBuilderOmitsUnsetSampling() {
        let provider = self.provider(type: .openai, id: "openai", models: ["gpt-4o"])
        let request = OpenAIChatRequest(
            model: "openai/gpt-4o",
            messages: [OpenAIChatMessage(role: "user", content: "hi")]
        )
        let body = request.buildOpenAICompatibleRequestBody(streamEnabled: false, provider: provider)
        XCTAssertNil(body["top_k"], "top_k must not be sent when unset")
        XCTAssertNil(body["min_p"], "min_p must not be sent when unset")
    }

    func testBuilderWithoutProviderSendsModelAsIs() {
        let request = OpenAIChatRequest(
            model: "vendor/model",
            messages: [OpenAIChatMessage(role: "user", content: "hi")]
        )
        let body = request.buildOpenAICompatibleRequestBody(streamEnabled: false)
        XCTAssertEqual(
            body["model"] as? String, "vendor/model",
            "no provider to ask means no guessing: do not take the last path component"
        )
    }
}