// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import APIFramework
@testable import ConfigurationSystem

/// Parsing helpers behind `RemoteProviderHTTP.streamChatCompletion`, the shared
/// SSE path used by the OpenAI-compatible providers.
final class SSEStreamParsingTests: XCTestCase {

    /// A standard chunk decodes with the strict Decodable.
    func testStrictChunkDecodes() throws {
        let json = """
        {"id":"c1","object":"chat.completion.chunk","created":1,"model":"m",
         "choices":[{"index":0,"delta":{"content":"hi"},"finish_reason":null}]}
        """
        let chunk = try JSONDecoder().decode(ServerOpenAIChatStreamChunk.self, from: Data(json.utf8))
        XCTAssertEqual(chunk.choices.first?.delta.content, "hi")
    }

    /// A server that omits object/model (or sends created as a string) still
    /// yields a usable chunk via the lenient path.
    func testLenientChunkFillsEnvelope() throws {
        let json = """
        {"choices":[{"index":0,"delta":{"content":"hi"},"finish_reason":"stop"}]}
        """
        let chunk = try XCTUnwrap(
            RemoteProviderHTTP.lenientStreamChunk(from: Data(json.utf8), requestId: "req", providerName: "Test")
        )
        XCTAssertEqual(chunk.choices.first?.delta.content, "hi")
        XCTAssertEqual(chunk.choices.first?.finishReason, "stop")
        XCTAssertEqual(chunk.object, "chat.completion.chunk")
        XCTAssertEqual(chunk.model, "Test")
        XCTAssertEqual(chunk.id, "req")
    }

    /// Tool call deltas survive the lenient decode.
    func testLenientChunkDecodesToolCalls() throws {
        let json = """
        {"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"tc1","type":"function","function":{"name":"grep","arguments":"{\\"pattern\\":\\"x\\"}"}}]}}]}
        """
        let chunk = try XCTUnwrap(
            RemoteProviderHTTP.lenientStreamChunk(from: Data(json.utf8), requestId: "req", providerName: "Test")
        )
        let calls = chunk.choices.first?.delta.toolCalls
        XCTAssertEqual(calls?.count, 1)
        XCTAssertEqual(calls?.first?.function.name, "grep")
    }

    /// DeepSeek-style reasoning_content is detected for turning into a thinking chunk.
    func testReasoningContentDetected() {
        let json = """
        {"choices":[{"index":0,"delta":{"reasoning_content":"thinking..."}}]}
        """
        XCTAssertEqual(RemoteProviderHTTP.reasoningText(in: Data(json.utf8)), "thinking...")
    }

    /// OpenRouter-style reasoning field is detected too.
    func testReasoningAliasDetected() {
        let json = """
        {"choices":[{"index":0,"delta":{"reasoning":"thinking..."}}]}
        """
        XCTAssertEqual(RemoteProviderHTTP.reasoningText(in: Data(json.utf8)), "thinking...")
    }

    func testNoReasoningReturnsNil() {
        let json = """
        {"choices":[{"index":0,"delta":{"content":"hi"}}]}
        """
        XCTAssertNil(RemoteProviderHTTP.reasoningText(in: Data(json.utf8)))
    }
}