// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
@testable import APIFramework
@testable import ConfigurationSystem
@testable import SecurityFramework

/// Provider-configuration lifecycle defects (adversarial audit of the API flow):
///
/// - (b) customHeaders was honoured by only CustomProvider and OpenRouterProvider;
///       retryCount was read nowhere.
/// - (c) any save/delete tore down every provider via reloadProviderConfigurations().
/// - (d) setupProviders() and reloadProviderConfigurations() disagreed about which
///       saved providers exist.
/// - (e) deleteProvider left the id in saved_provider_ids.
@MainActor
final class ProviderLifecycleTests: XCTestCase {

    private var endpointManager: EndpointManager!
    private var conversationManager: MockConversationManager!

    /// UserDefaults keys this suite touches, so teardown can restore them.
    private var savedDefaults: [String: Any] = [:]

    override func setUp() async throws {
        conversationManager = MockConversationManager()
        endpointManager = EndpointManager(conversationManager: conversationManager)

        savedDefaults = [:]
        for key in ["saved_provider_ids"] {
            savedDefaults[key] = UserDefaults.standard.array(forKey: key)
        }
        await CredentialStore.shared.initialize()
    }

    override func tearDown() async throws {
        for (key, value) in savedDefaults {
            if let value = value as? [String] {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        savedDefaults = [:]
        endpointManager = nil
        conversationManager = nil
    }

    // MARK: - (d) Creation predicate

    /// A provider that does not require an API key is always created.
    func testPredicateCreatesKeylessProviderWithoutKey() {
        let config = ProviderConfiguration(
            providerId: "remote-llama-test",
            providerType: .remoteLlama,
            isEnabled: true,
            apiKey: nil,
            baseURL: "http://localhost:9090/v1",
            models: ["test-model"]
        )
        XCTAssertTrue(EndpointManager.shouldCreateProvider(for: config))
    }

    /// A provider that requires a key is created when a key is present.
    func testPredicateCreatesKeyedProviderWithKey() {
        let config = ProviderConfiguration(
            providerId: "openai-test",
            providerType: .openai,
            isEnabled: true,
            apiKey: "sk-test",
            baseURL: "https://api.openai.com/v1",
            models: ["gpt-4o"]
        )
        XCTAssertTrue(EndpointManager.shouldCreateProvider(for: config))
    }

    /// A provider that requires a key is NOT created when no key is present.
    func testPredicateSkipsKeyedProviderWithoutKey() {
        let config = ProviderConfiguration(
            providerId: "openai-test",
            providerType: .openai,
            isEnabled: true,
            apiKey: nil,
            baseURL: "https://api.openai.com/v1",
            models: ["gpt-4o"]
        )
        XCTAssertFalse(EndpointManager.shouldCreateProvider(for: config))
    }

    /// An empty-string key counts as absent.
    func testPredicateTreatsEmptyKeyAsAbsent() {
        let config = ProviderConfiguration(
            providerId: "deepseek-test",
            providerType: .deepseek,
            isEnabled: true,
            apiKey: "",
            baseURL: "https://api.deepseek.com",
            models: ["deepseek-chat"]
        )
        XCTAssertFalse(EndpointManager.shouldCreateProvider(for: config))
    }

    // MARK: - (e) Saved-id removal

    /// removeProvider must drop the id from saved_provider_ids, not just the
    /// config and Keychain entry.
    func testRemoveProviderDropsSavedId() async throws {
        let id = "lifecycle-test-provider"
        UserDefaults.standard.set([id], forKey: "saved_provider_ids")

        let config = ProviderConfiguration(
            providerId: id,
            providerType: .custom,
            isEnabled: true,
            baseURL: "https://example.invalid/v1",
            models: ["test-model"]
        )
        await endpointManager.updateProviderConfiguration(config, for: id)

        /// The id is in the saved list after saving.
        XCTAssertTrue(UserDefaults.standard.stringArray(forKey: "saved_provider_ids")?.contains(id) ?? false)

        endpointManager.removeProvider(id: id)

        let remaining = UserDefaults.standard.stringArray(forKey: "saved_provider_ids") ?? []
        XCTAssertFalse(remaining.contains(id), "removeProvider must drop the id from saved_provider_ids")
    }

    /// removeProvider must also drop the provider instance and its config.
    func testRemoveProviderClearsInstanceAndConfig() async throws {
        let id = "lifecycle-test-provider-2"
        let config = ProviderConfiguration(
            providerId: id,
            providerType: .custom,
            isEnabled: true,
            baseURL: "https://example.invalid/v1",
            models: ["test-model"]
        )
        await endpointManager.updateProviderConfiguration(config, for: id)

        endpointManager.removeProvider(id: id)

        XCTAssertNil(endpointManager.getProvider(id: id))
        let models = try await endpointManager.getAvailableModels()
        XCTAssertFalse(models.data.contains { $0.id.hasPrefix("custom/\(id)") || $0.id == id })
    }

    // MARK: - (c) Targeted reload

    /// reloadProvider(id:) recreates only that provider, leaving others intact.
    func testReloadProviderIsTargeted() async throws {
        let id = "lifecycle-test-reload"
        let config = ProviderConfiguration(
            providerId: id,
            providerType: .custom,
            isEnabled: true,
            apiKey: "sk-test",
            baseURL: "https://example.invalid/v1",
            models: ["test-model"],
            timeoutSeconds: 123,
            retryCount: 7
        )
        await endpointManager.updateProviderConfiguration(config, for: id)

        /// Persist to UserDefaults the way the UI does (updateProviderConfiguration
        /// only updates the in-memory cache and Keychain).
        UserDefaults.standard.set([id], forKey: "saved_provider_ids")
        var withoutKey = config
        withoutKey.apiKey = nil
        UserDefaults.standard.set(try? JSONEncoder().encode(withoutKey), forKey: "provider_config_\(id)")

        /// Reload the single provider.
        await endpointManager.reloadProvider(id: id)

        /// The provider still exists after a targeted reload, with the saved
        /// configuration (timeout/retry survive the round trip).
        let reloaded = endpointManager.getProvider(id: id)
        XCTAssertNotNil(reloaded)
        XCTAssertEqual(reloaded?.config.timeoutSeconds, 123)
        XCTAssertEqual(reloaded?.config.retryCount, 7)
    }

    /// reloadProvider(id:) for an unknown id is a no-op, not a crash.
    func testReloadUnknownProviderIsNoOp() async {
        await endpointManager.reloadProvider(id: "does-not-exist")
        XCTAssertNil(endpointManager.getProvider(id: "does-not-exist"))
    }

    /// Clearing a provider's API key must take effect now: reloadProvider drops
    /// the instance rather than leaving the previous one (and its deleted key)
    /// live until the next launch.
    func testReloadProviderRemovesInstanceWhenKeyCleared() async throws {
        let id = "lifecycle-test-key-cleared"
        let config = ProviderConfiguration(
            providerId: id,
            providerType: .custom,
            isEnabled: true,
            apiKey: "sk-test",
            baseURL: "https://example.invalid/v1",
            models: ["keyed-model"]
        )
        await endpointManager.updateProviderConfiguration(config, for: id)
        UserDefaults.standard.set([id], forKey: "saved_provider_ids")
        var withoutKey = config
        withoutKey.apiKey = nil
        UserDefaults.standard.set(try? JSONEncoder().encode(withoutKey), forKey: "provider_config_\(id)")

        /// Precondition: a keyed provider with the key in the Keychain exists.
        await endpointManager.reloadProvider(id: id)
        XCTAssertNotNil(endpointManager.getProvider(id: id))

        /// The UI clears the key in the Keychain and saves the keyless config.
        try? await CredentialStore.shared.deleteProviderAPIKey(for: id)
        await endpointManager.reloadProvider(id: id)

        XCTAssertNil(endpointManager.getProvider(id: id),
                     "clearing the API key must drop the instance now, not at next launch")
    }

    /// ModelListManager - the model picker's source of truth - listens for
    /// endpointManagerDidUpdateModels. The targeted save/delete paths must post
    /// it, or the picker stays stale until the next full reload.
    func testTargetedPathsPostModelListNotification() async throws {
        let id = "lifecycle-test-notify"
        let config = ProviderConfiguration(
            providerId: id,
            providerType: .custom,
            isEnabled: true,
            baseURL: "https://example.invalid/v1",
            models: ["notify-model"]
        )
        UserDefaults.standard.set([id], forKey: "saved_provider_ids")
        UserDefaults.standard.set(try? JSONEncoder().encode(config), forKey: "provider_config_\(id)")

        let reloadNotification = expectation(forNotification: .endpointManagerDidUpdateModels, object: nil)
        await endpointManager.reloadProvider(id: id)
        await fulfillment(of: [reloadNotification], timeout: 2)

        let removeNotification = expectation(forNotification: .endpointManagerDidUpdateModels, object: nil)
        endpointManager.removeProvider(id: id)
        await fulfillment(of: [removeNotification], timeout: 2)
    }

    // MARK: - (b) retryCount wiring

    /// The retry policy honours a provider's configured retryCount.
    func testRetryPolicyHonoursProviderRetryCount() async throws {
        let id = "lifecycle-test-retry"
        let config = ProviderConfiguration(
            providerId: id,
            providerType: .custom,
            isEnabled: true,
            apiKey: "sk-test",
            baseURL: "https://example.invalid/v1",
            models: ["retry-model"],
            retryCount: 5
        )
        await endpointManager.updateProviderConfiguration(config, for: id)

        /// updateProviderConfiguration only recreates providers whose type maps to
        /// a default identifier; custom ids are registered via reloadProvider.
        UserDefaults.standard.set([id], forKey: "saved_provider_ids")
        var withoutKey = config
        withoutKey.apiKey = nil
        UserDefaults.standard.set(try? JSONEncoder().encode(withoutKey), forKey: "provider_config_\(id)")
        await endpointManager.reloadProvider(id: id)

        XCTAssertEqual(endpointManager.retryCount(forModel: "retry-model"), 5)
        XCTAssertNil(endpointManager.retryCount(forModel: "unknown-model"))
    }
}

// MARK: - (b) customHeaders threading

/// Custom headers must reach the wire for every provider, not just Custom and
/// OpenRouter. These tests exercise the shared HTTP builder and the manual
/// request paths that build their own URLRequest.
final class CustomHeadersThreadingTests: XCTestCase {

    /// The shared builder applies custom headers.
    func testBuildChatCompletionRequestAppliesCustomHeaders() throws {
        let request = try RemoteProviderHTTP.buildChatCompletionRequest(
            baseURL: "https://example.invalid/v1",
            apiKey: "sk-test",
            requestBody: ["model": "test"],
            customHeaders: ["X-Custom": "value", "Authorization": "Bearer override"]
        )
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Custom"), "value")
        /// Custom headers are applied after defaults, so they can override.
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer override")
    }

    /// The shared builder without custom headers keeps the default Authorization.
    func testBuildChatCompletionRequestWithoutCustomHeaders() throws {
        let request = try RemoteProviderHTTP.buildChatCompletionRequest(
            baseURL: "https://example.invalid/v1",
            apiKey: "sk-test",
            requestBody: ["model": "test"]
        )
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Custom"))
    }

    /// applyCustomHeaders is the shared helper manual request paths use.
    func testApplyCustomHeadersOverridesDefaults() {
        var request = URLRequest(url: URL(string: "https://example.invalid")!)
        request.setValue("default", forHTTPHeaderField: "X-Test")
        request.setValue("Bearer default", forHTTPHeaderField: "Authorization")

        RemoteProviderHTTP.applyCustomHeaders(["X-Test": "custom", "Authorization": "Bearer custom"], to: &request)

        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Test"), "custom")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer custom")
    }

    /// applyCustomHeaders with nil headers is a no-op.
    func testApplyCustomHeadersNilIsNoOp() {
        var request = URLRequest(url: URL(string: "https://example.invalid")!)
        request.setValue("default", forHTTPHeaderField: "X-Test")

        RemoteProviderHTTP.applyCustomHeaders(nil, to: &request)

        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Test"), "default")
    }
}