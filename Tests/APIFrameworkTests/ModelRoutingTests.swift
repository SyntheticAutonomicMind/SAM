// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import APIFramework

/// Provider resolution for a model identifier.
///
/// Fixtures mirror the real configuration seen in ~/SAM.log (2026-11-29):
///
///   remote-llama                 enabled: false, 0 models, no base URL
///   remote-llama-1787420124      enabled: true,  1 model,  http://nimo:9090/v1
///
/// The placeholder and the real server are both RemoteLlamaProvider instances, so
/// "give me the first one" resolved to the placeholder roughly half the time and
/// every capability fetch died with invalidConfiguration("requires a base URL").
final class ModelRoutingTests: XCTestCase {

    private let placeholder = ProviderRoutingFacts(
        identifier: "remote-llama",
        isEnabled: false,
        models: [],
        hasBaseURL: false
    )

    private let nimo = ProviderRoutingFacts(
        identifier: "remote-llama-1787420124",
        isEnabled: true,
        models: ["Qwen3.8 Flash Next"],
        hasBaseURL: true
    )

    private let zaphod = ProviderRoutingFacts(
        identifier: "remote-llama-1787396827",
        isEnabled: true,
        models: ["Qwen3.6-35B-A3B"],
        hasBaseURL: true
    )

    // MARK: - Splitting

    func testSplitHintAndModel() {
        XCTAssertEqual(ModelRouting.split("remote_llama/Qwen3.8 Flash Next").hint, "remote_llama")
        XCTAssertEqual(ModelRouting.split("remote_llama/Qwen3.8 Flash Next").modelName, "Qwen3.8 Flash Next")
    }

    func testSplitWithoutHint() {
        let parts = ModelRouting.split("gpt-4.1")
        XCTAssertNil(parts.hint)
        XCTAssertEqual(parts.modelName, "gpt-4.1")
    }

    /// Vendor model ids legitimately contain slashes; only the leading segment is a hint.
    func testSplitKeepsInnerSlashesInModelName() {
        let parts = ModelRouting.split("ollama/llama3.2:3b")
        XCTAssertEqual(parts.hint, "ollama")
        XCTAssertEqual(parts.modelName, "llama3.2:3b")
    }

    // MARK: - The reported failure

    /// An underscore hint must find a hyphenated provider identifier. This lookup
    /// missed on every request in the captured log.
    func testUnderscoreHintResolvesToHyphenatedIdentifier() {
        let resolved = ModelRouting.resolveProvider(
            forModel: "remote_llama/Qwen3.8 Flash Next",
            providers: [placeholder, nimo]
        )
        XCTAssertEqual(resolved, "remote-llama-1787420124")
    }

    /// The placeholder must never win, regardless of dictionary order.
    func testUnconfiguredPlaceholderNeverWins() {
        let resolved = ModelRouting.resolveProvider(
            forModel: "remote_llama/Qwen3.8 Flash Next",
            providers: [placeholder, nimo]
        )
        XCTAssertEqual(resolved, "remote-llama-1787420124")
    }

    func testPlaceholderSkippedWhenListedFirst() {
        let resolved = ModelRouting.resolveProvider(
            forModel: "remote_llama/Qwen3.8 Flash Next",
            providers: [nimo, placeholder]
        )
        XCTAssertEqual(resolved, "remote-llama-1787420124")
    }

    /// An enabled provider with no base URL still cannot serve a request. The
    /// real placeholder is disabled, but a half-configured provider (saved with a
    /// model list, URL cleared later) reaches this state.
    ///
    /// The identifier sorts ahead of nimo's so the flag is what decides, not
    /// ordering.
    func testEnabledProviderWithoutURLSkippedWhenEndpointRequired() {
        let halfConfigured = ProviderRoutingFacts(
            identifier: "remote-llama-000-no-url",
            isEnabled: true,
            models: ["Qwen3.8 Flash Next"],
            hasBaseURL: false
        )

        XCTAssertEqual(
            ModelRouting.resolveProvider(
                forModel: "remote_llama/Qwen3.8 Flash Next",
                providers: [halfConfigured, nimo],
                requireUsableEndpoint: true
            ),
            "remote-llama-1787420124",
            "a provider that cannot be reached must not be chosen to serve a request"
        )

        // Without the flag, ownership reporting still names it: local providers
        // legitimately have no base URL.
        XCTAssertEqual(
            ModelRouting.resolveProvider(
                forModel: "remote_llama/Qwen3.8 Flash Next",
                providers: [halfConfigured, nimo]
            ),
            "remote-llama-000-no-url"
        )
    }

    // MARK: - Multiple servers

    /// Each server answers for its own models; the hint alone must not
    /// cross-wire two llama.cpp hosts.
    func testEachServerAnswersForItsOwnModels() {
        let providers = [placeholder, nimo, zaphod]

        XCTAssertEqual(
            ModelRouting.resolveProvider(forModel: "remote_llama/Qwen3.8 Flash Next", providers: providers),
            "remote-llama-1787420124"
        )
        XCTAssertEqual(
            ModelRouting.resolveProvider(forModel: "remote_llama/Qwen3.6-35B-A3B", providers: providers),
            "remote-llama-1787396827"
        )
    }

    /// When several enabled providers could serve the same model, the choice must
    /// be deterministic rather than dictionary order.
    func testResolutionIsStableAcrossInputOrders() {
        let shared = ProviderRoutingFacts(identifier: "b-provider", isEnabled: true, models: ["dup"])
        let other = ProviderRoutingFacts(identifier: "a-provider", isEnabled: true, models: ["dup"])

        let first = ModelRouting.resolveProvider(forModel: "dup", providers: [shared, other])
        let second = ModelRouting.resolveProvider(forModel: "dup", providers: [other, shared])

        XCTAssertEqual(first, "a-provider")
        XCTAssertEqual(first, second)
    }

    // MARK: - Exclusions

    func testDisabledProviderNeverSelected() {
        let disabled = ProviderRoutingFacts(
            identifier: "off", isEnabled: false, models: ["some-model"]
        )
        XCTAssertNil(ModelRouting.resolveProvider(forModel: "some-model", providers: [disabled]))
    }

    func testProviderWithoutModelNeverSelected() {
        XCTAssertNil(
            ModelRouting.resolveProvider(
                forModel: "remote_llama/not-hosted",
                providers: [placeholder, nimo]
            )
        )
    }

    func testEmptyProviderListResolvesToNil() {
        XCTAssertNil(ModelRouting.resolveProvider(forModel: "gpt-4.1", providers: []))
    }

    /// An empty model name after the hint is not a model.
    func testTrailingSlashResolvesToNil() {
        XCTAssertNil(ModelRouting.resolveProvider(forModel: "remote_llama/", providers: [nimo]))
    }

    // MARK: - Exact hint beats family matching

    func testExactIdentifierPreferredOverFamilyPrefix() {
        let exact = ProviderRoutingFacts(
            identifier: "remote-llama", isEnabled: true, models: ["m"]
        )
        let instance = ProviderRoutingFacts(
            identifier: "remote-llama-999", isEnabled: true, models: ["m"]
        )
        let resolved = ModelRouting.resolveProvider(
            forModel: "remote-llama/m",
            providers: [instance, exact]
        )
        XCTAssertEqual(resolved, "remote-llama", "exact identifier must beat a prefix match")
    }

    // MARK: - Aggregator catalogues (vendor ids)

    /// OpenRouter's catalogue lists ids that carry a vendor segment
    /// (`nvidia/nemotron-3-ultra-550b-a55b:free`). Matching only the text after
    /// the first slash made every such model unresolvable.
    func testVendorQualifiedModelResolvesToTheProviderThatListsIt() {
        let openrouter = ProviderRoutingFacts(
            identifier: "openrouter-1790955231",
            isEnabled: true,
            models: ["nvidia/nemotron-3-ultra-550b-a55b:free", "anthropic/claude-sonnet-4.5"],
            hasBaseURL: true
        )

        XCTAssertEqual(
            ModelRouting.resolveProvider(
                forModel: "nvidia/nemotron-3-ultra-550b-a55b:free",
                providers: [nimo, openrouter]
            ),
            "openrouter-1790955231"
        )
    }

    /// When the vendor happens to share a name with a configured provider, the
    /// hint still wins for that provider's own bare id.
    func testVendorNameThatMatchesAnotherProviderStillResolvesByHint() {
        let openai = ProviderRoutingFacts(
            identifier: "openai", isEnabled: true, models: ["gpt-4o", "gpt-4.1"]
        )
        let openrouter = ProviderRoutingFacts(
            identifier: "openrouter-1", isEnabled: true,
            models: ["openai/gpt-4o", "openai/gpt-4.1"]
        )

        XCTAssertEqual(
            ModelRouting.resolveProvider(
                forModel: "openai/gpt-4o",
                providers: [openrouter, openai]
            ),
            "openai",
            "the hint names a configured provider that lists the bare id"
        )
        XCTAssertEqual(
            ModelRouting.resolveProvider(
                forModel: "openai/gpt-4o",
                providers: [openrouter],
                requireUsableEndpoint: true
            ),
            "openrouter-1",
            "the full id is what the aggregator lists"
        )
    }

    // MARK: - apiModelName (the id on the wire)

    func testApiModelNameKeepsVendorSegment() {
        XCTAssertEqual(
            ModelRouting.apiModelName(
                for: "nvidia/nemotron-3-ultra-550b-a55b:free",
                providerType: .openrouter,
                providerId: "openrouter-1790955231",
                configuredModels: ["nvidia/nemotron-3-ultra-550b-a55b:free"]
            ),
            "nvidia/nemotron-3-ultra-550b-a55b:free"
        )
    }

    func testApiModelNameStripsOwnPrefixOnly() {
        XCTAssertEqual(
            ModelRouting.apiModelName(
                for: "openai/gpt-4o",
                providerType: .openai,
                providerId: "openai",
                configuredModels: ["gpt-4o"]
            ),
            "gpt-4o"
        )
        XCTAssertEqual(
            ModelRouting.apiModelName(
                for: "github_copilot/gpt-4.1",
                providerType: .githubCopilot,
                providerId: "github-copilot",
                configuredModels: ["gpt-4.1"]
            ),
            "gpt-4.1"
        )
        XCTAssertEqual(
            ModelRouting.apiModelName(
                for: "remote_llama/Qwen3.8 Flash Next",
                providerType: .remoteLlama,
                providerId: "remote-llama-1787420124",
                configuredModels: ["Qwen3.8 Flash Next"]
            ),
            "Qwen3.8 Flash Next"
        )
    }

    /// A model id that is a file path (LM Studio and llama-server list those)
    /// must not be reduced to its last component.
    func testApiModelNameKeepsFilePathModelIds() {
        XCTAssertEqual(
            ModelRouting.apiModelName(
                for: "/home/deck/llama.cpp/models/llama-2-7b-chat.Q4_K_M.gguf",
                providerType: .custom,
                providerId: "2s",
                configuredModels: ["/home/deck/llama.cpp/models/llama-2-7b-chat.Q4_K_M.gguf"]
            ),
            "/home/deck/llama.cpp/models/llama-2-7b-chat.Q4_K_M.gguf"
        )
    }

    /// Any id the provider's own configuration lists verbatim wins over stripping,
    /// even if it looks like a provider prefix.
    func testConfiguredIdIsNeverEdited() {
        XCTAssertEqual(
            ModelRouting.apiModelName(
                for: "custom/foo",
                providerType: .custom,
                providerId: "custom",
                configuredModels: ["custom/foo"]
            ),
            "custom/foo"
        )
    }
}
