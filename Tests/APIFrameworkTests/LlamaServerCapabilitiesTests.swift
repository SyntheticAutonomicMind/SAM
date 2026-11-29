// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import APIFramework

/// Capability parsing for llama.cpp servers.
///
/// Fixtures are captured verbatim from live servers on the development network
/// (2026-11-29) rather than written from the spec, because the whole problem was
/// that the spec and the builds disagree:
///
///   nimo     reports data[0].context_length = 262144
///   zaphod   reports data[0].meta.n_ctx     = 131072 and no context_length
///
/// Reading only context_length made zaphod fall back to a hardcoded 8192 - a 16x
/// error, reported as fact.
final class LlamaServerCapabilitiesTests: XCTestCase {

    // MARK: - Fixtures (captured from live servers)

    /// nimo: llama.cpp with context_length on the model entry.
    private let nimoModels = """
    {"object":"list","data":[{"id":"Qwen3.8 Flash Next","object":"model","created":1795971345,"owned_by":"gufo","context_length":262144,"architecture":{"input_modalities":["text"]}}]}
    """

    /// zaphod: no context_length anywhere. The number lives in meta.n_ctx, and
    /// the id is an absolute path on the server.
    private let zaphodModels = """
    {"models":[{"name":"/home/deck/llama-scripts/models/Qwen3.6-35B-A3B-UD-Q4_K_XL.gguf","model":"/home/deck/llama-scripts/models/Qwen3.6-35B-A3B-UD-Q4_K_XL.gguf","modified_at":"","size":"","digest":"","type":"model","description":"","tags":[""],"capabilities":["completion"],"parameters":"","details":{"parent_model":"","format":"gguf","family":"","families":[""],"parameter_size":"","quantization_level":""}}],"object":"list","data":[{"id":"/home/deck/llama-scripts/models/Qwen3.6-35B-A3B-UD-Q4_K_XL.gguf","aliases":["/home/deck/llama-scripts/models/Qwen3.6-35B-A3B-UD-Q4_K_XL.gguf"],"tags":[],"object":"model","architecture":{"input_modalities":["text"],"output_modalities":["text"]},"created":1795971384,"owned_by":"llamacpp","meta":{"vocab_type":2,"n_vocab":248320,"n_ctx":131072,"n_ctx_train":262144,"n_embd":2048,"n_params":35505251456,"size":22842671616,"ftype":"Q4_K - Medium"}}]}
    """

    private let nimoProps = """
    {"model":"Qwen3.8 Flash Next","model_alias":"Qwen3.8 Flash Next","template":"","model_info":{},"model_path":"/home/deck/llm-scripts/models/Qwen3.8-Flash-Next-UD-Q4_K_XL-00001-of-00004.gguf","build_info":"development (unknown)","total_slots":2,"default_generation_settings":{"n_ctx":262144,"params":{"temperature":1,"max_tokens":-1}}}
    """

    private let zaphodProps = """
    {"default_generation_settings":{"params":{"seed":42,"temperature":0.7},"n_ctx":131072},"model":"/home/deck/llama-scripts/models/Qwen3.6-35B-A3B-UD-Q4_K_XL.gguf","model_alias":"/home/deck/llama-scripts/models/Qwen3.6-35B-A3B-UD-Q4_K_XL.gguf"}
    """

    private func data(_ s: String) -> Data { Data(s.utf8) }

    // MARK: - /v1/models

    func testParsesContextLengthFromModelsResponse() {
        let entries = LlamaServerCapabilities.parseModelsResponse(data(nimoModels))
        let table = LlamaServerCapabilities.merge(models: entries, props: nil)

        XCTAssertEqual(table["Qwen3.8 Flash Next"], 262_144)
    }

    /// The regression: zaphod has no context_length, so the old parser fell
    /// through to a fabricated 8192.
    func testParsesMetaNctxWhenContextLengthAbsent() {
        let entries = LlamaServerCapabilities.parseModelsResponse(data(zaphodModels))
        let table = LlamaServerCapabilities.merge(models: entries, props: nil)

        XCTAssertNotNil(table, "zaphod's response must yield an entry")
        XCTAssertEqual(
            table["/home/deck/llama-scripts/models/Qwen3.6-35B-A3B-UD-Q4_K_XL.gguf"],
            131_072,
            "meta.n_ctx must be used when context_length is missing"
        )
    }

    /// n_ctx_train (262144) is bigger than the runtime window (131072). Budgeting
    /// against it would overflow the server on every long turn.
    func testUsesRuntimeContextNotTrainingContext() {
        let entries = LlamaServerCapabilities.parseModelsResponse(data(zaphodModels))
        let table = LlamaServerCapabilities.merge(models: entries, props: nil)

        for (_, value) in table {
            XCTAssertNotEqual(value, 262_144, "n_ctx_train must never be used")
            XCTAssertEqual(value, 131_072)
        }
    }

    /// Path-style server ids must also be reachable by basename.
    func testRegistersBasenameForPathStyleIds() {
        let entries = LlamaServerCapabilities.parseModelsResponse(data(zaphodModels))
        let table = LlamaServerCapabilities.merge(models: entries, props: nil)

        XCTAssertEqual(table["Qwen3.6-35B-A3B-UD-Q4_K_XL.gguf"], 131_072)
    }

    // MARK: - /props

    func testParsesPropsResponse() {
        let nimo = LlamaServerCapabilities.parsePropsResponse(data(nimoProps))
        XCTAssertEqual(nimo?.contextWindow, 262_144)
        XCTAssertTrue(nimo?.keys.contains("Qwen3.8 Flash Next") ?? false)

        let zaphod = LlamaServerCapabilities.parsePropsResponse(data(zaphodProps))
        XCTAssertEqual(zaphod?.contextWindow, 131_072)
    }

    func testPropsRejectedWithoutContext() {
        let props = """
        {"model":"thing","default_generation_settings":{"params":{"temperature":1}}}
        """
        XCTAssertNil(LlamaServerCapabilities.parsePropsResponse(data(props)))
    }

    /// /props describes the model as loaded, so it should win over a catalog entry.
    func testPropsWinsOnConflict() {
        let models = LlamaServerCapabilities.parseModelsResponse(data(nimoModels))
        let props = LlamaServerCapabilities.parsePropsResponse(data(nimoProps))

        XCTAssertNotNil(props, "fixture must parse")
        let mutated = LlamaServerCapabilities.Entry(
            contextWindow: 99_999,
            keys: props?.keys ?? []
        )

        let table = LlamaServerCapabilities.merge(models: models, props: mutated)
        XCTAssertEqual(table["Qwen3.8 Flash Next"], 99_999)
    }

    // MARK: - No fabrication

    /// A server that reports nothing must yield nothing. The previous behaviour
    /// was `?? 8192`, which presented a guess as a measurement.
    func testNoContextReportedYieldsNoEntries() {
        let bare = """
        {"object":"list","data":[{"id":"some-model","object":"model","created":1,"owned_by":"x"}]}
        """
        let entries = LlamaServerCapabilities.parseModelsResponse(data(bare))
        XCTAssertTrue(entries.isEmpty, "Absent context must not become a fabricated number")
    }

    /// Zero and negative are "unset" in llama.cpp, not real sizes.
    func testZeroAndNegativeContextsRejected() {
        let zero = """
        {"data":[{"id":"m","context_length":0}]}
        """
        XCTAssertTrue(LlamaServerCapabilities.parseModelsResponse(data(zero)).isEmpty)

        let negative = """
        {"data":[{"id":"m","context_length":-1}]}
        """
        XCTAssertTrue(LlamaServerCapabilities.parseModelsResponse(data(negative)).isEmpty)
    }

    func testUnparseablePayloadYieldsNothing() {
        XCTAssertTrue(LlamaServerCapabilities.parseModelsResponse(data("not json")).isEmpty)
        XCTAssertNil(LlamaServerCapabilities.parsePropsResponse(data("")))
    }

    // MARK: - Value coercion

    /// Some builds serialize numbers as strings or doubles.
    func testCoercesStringAndDoubleContexts() {
        let asString = """
        {"data":[{"id":"m","context_length":"65536"}]}
        """
        XCTAssertEqual(LlamaServerCapabilities.parseModelsResponse(data(asString)).first?.contextWindow, 65_536)

        let asDouble = """
        {"data":[{"id":"m","meta":{"n_ctx":32768.0}}]}
        """
        XCTAssertEqual(LlamaServerCapabilities.parseModelsResponse(data(asDouble)).first?.contextWindow, 32_768)
    }

    // MARK: - Lookup

    func testLookupAcceptsProviderPrefix() {
        let table = ["Qwen3.8 Flash Next": 262_144]
        XCTAssertEqual(
            LlamaServerCapabilities.lookup("remote_llama/Qwen3.8 Flash Next", in: table),
            262_144
        )
    }

    func testLookupIsCaseInsensitive() {
        let table = ["Qwen3.8 Flash Next": 262_144]
        XCTAssertEqual(LlamaServerCapabilities.lookup("qwen3.8 flash next", in: table), 262_144)
    }

    /// The user configures a short name; the server reports a path.
    func testLookupMatchesShortNameAgainstPathId() {
        let table = ["/home/deck/models/Qwen3.6-35B-A3B-UD-Q4_K_XL.gguf": 131_072]
        XCTAssertEqual(LlamaServerCapabilities.lookup("Qwen3.6-35B", in: table), 131_072)
    }

    func testLookupReturnsNilForUnknownModel() {
        let table = ["Qwen3.8 Flash Next": 262_144]
        XCTAssertNil(LlamaServerCapabilities.lookup("llama-3.1-8b", in: table))
        XCTAssertNil(LlamaServerCapabilities.lookup("anything", in: [:]))
    }

    // MARK: - End-to-end against both server shapes

    func testEndToEndBothServerShapes() {
        // nimo shape
        var models = LlamaServerCapabilities.parseModelsResponse(data(nimoModels))
        var props = LlamaServerCapabilities.parsePropsResponse(data(nimoProps))
        var table = LlamaServerCapabilities.merge(models: models, props: props)
        XCTAssertEqual(LlamaServerCapabilities.lookup("remote_llama/Qwen3.8 Flash Next", in: table), 262_144)

        // zaphod shape
        models = LlamaServerCapabilities.parseModelsResponse(data(zaphodModels))
        props = LlamaServerCapabilities.parsePropsResponse(data(zaphodProps))
        table = LlamaServerCapabilities.merge(models: models, props: props)
        let zaphodLookup = LlamaServerCapabilities.lookup(
            "remote_llama/Qwen3.6-35B-A3B-UD-Q4_K_XL.gguf",
            in: table
        )
        XCTAssertEqual(zaphodLookup, 131_072, "zaphod must resolve to its real 128k window")
    }
}
