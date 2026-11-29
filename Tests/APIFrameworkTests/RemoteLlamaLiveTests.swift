// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import XCTest
import ConfigurationSystem
@testable import APIFramework

/// End-to-end capability discovery against live llama.cpp servers.
///
/// Unit tests cover the parser with captured payloads. This covers the parts
/// that only break in the field: the `/props` path living outside `/v1`, the
/// merge order, and lookup against a model id that arrives as
/// `remote_llama/<display name>`.
///
/// Skips rather than fails when the hosts are unreachable, so CI without the
/// lab still passes. Override with the SAM_TEST_LLAMA_HOSTS environment
/// variable (comma-separated).
/// Hosts to probe when SAM_TEST_LLAMA_HOSTS is unset.
private let defaultLiveHosts = ["http://nimo:9090", "http://zaphod:9090", "http://trillian:9090"]

/// Reachable llama.cpp servers, discovered without touching test state so the
/// helper stays free of actor isolation.
private func reachableLiveHosts() async -> [String] {
    let configured = ProcessInfo.processInfo.environment["SAM_TEST_LLAMA_HOSTS"]
    let hosts = configured.map { $0.split(separator: ",").map(String.init) } ?? defaultLiveHosts

    return await withTaskGroup(of: String?.self) { group in
        for host in hosts {
            group.addTask {
                guard let url = URL(string: "\(host)/health") else { return nil }
                var request = URLRequest(url: url)
                request.timeoutInterval = 5
                guard let (_, response) = try? await URLSession.shared.data(for: request),
                      let http = response as? HTTPURLResponse,
                      200...299 ~= http.statusCode else {
                    return nil
                }
                return host
            }
        }
        var live: [String] = []
        for await host in group {
            if let host { live.append(host) }
        }
        return live.sorted()
    }
}

final class RemoteLlamaLiveTests: XCTestCase {

    /// The bug: a server hosting 262k reported 4k, and a server hosting 131k
    /// reported 8192. Both must now report their own number.
    @MainActor
    func testLiveServersReportTheirRealContextSize() async throws {
        let hosts = await reachableLiveHosts()
        guard !hosts.isEmpty else {
            throw XCTSkip("no llama.cpp hosts reachable (tried \(defaultLiveHosts.joined(separator: ", ")))")
        }

        for host in hosts {
            let provider = RemoteLlamaProvider(
                config: ProviderConfiguration(
                    providerId: "live-test",
                    providerType: .remoteLlama,
                    baseURL: "\(host)/v1"
                )
            )

            let capabilities: [String: Int]
            do {
                capabilities = try await provider.fetchModelCapabilities()
            } catch {
                XCTFail("\(host) should report capabilities: \(error)")
                continue
            }

            XCTAssertFalse(capabilities.isEmpty, "\(host) reported no context sizes")

            for (key, value) in capabilities {
                XCTAssertGreaterThan(value, 0, "\(host) reported a non-positive window for \(key)")
                // The old fabricated values. If one shows up for a real server,
                // the parser fell through to a default again.
                XCTAssertNotEqual(value, 4096, "\(host): 4096 suggests a fallback, not a measurement")
            }
            print("LIVE \(host): \(capabilities.count) keys, sample=\(capabilities.prefix(2).map { "\($0.key)=\($0.value)" }.joined(separator: ", "))")
        }
    }

    /// A model id as the UI sends it must resolve against what the server said.
    @MainActor
    func testLiveLookupAcceptsProviderPrefixedId() async throws {
        let hosts = await reachableLiveHosts()
        guard let host = hosts.first else {
            throw XCTSkip("no llama.cpp host reachable")
        }

        let provider = RemoteLlamaProvider(
            config: ProviderConfiguration(
                providerId: "live-test",
                providerType: .remoteLlama,
                isEnabled: true,
                baseURL: "\(host)/v1",
                models: [],
                maxTokens: 4096,
                temperature: 0.7
            )
        )

        let models = try await provider.getAvailableModels()
        guard let served = models.data.first?.id else {
            throw XCTSkip("\(host) lists no models")
        }

        let capabilities = try await provider.fetchModelCapabilities()

        // Exactly the shape ChatWidget/TokenCounter use.
        let prefixed = "remote_llama/\(served)"
        let resolved = LlamaServerCapabilities.lookup(
            ModelDefaults.bareModelName(prefixed),
            in: capabilities
        )
        XCTAssertNotNil(
            resolved,
            "\(host): '\(prefixed)' must resolve among \(capabilities.keys.prefix(5))"
        )
    }
}
