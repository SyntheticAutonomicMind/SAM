// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import Foundation
import Logging

/// Capability discovery shared by OpenAI-compatible providers.
///
/// `AIProvider.fetchModelCapabilities` has a default that returns an empty
/// dictionary. That default was load-bearing for six providers, and empty is
/// indistinguishable from "the server reported nothing" once it reaches
/// TokenCounter - which then quietly assumes a context size. Providers now opt
/// into a real query, or say explicitly that they have nothing.
public enum OpenAICompatibleCapabilities {

    /// Query `<baseURL>/models` for context sizes.
    ///
    /// - Parameters:
    ///   - log: logger belonging to the calling provider, so the message names
    ///     the provider that came up empty rather than a generic component.
    ///   - label: provider name for log lines.
    ///
    /// Returns whatever the endpoint reported, which may be empty. Never
    /// substitutes a guess. Failures are logged and returned as empty so a
    /// provider with an unusual `/models` shape cannot break a chat turn; the
    /// log says which provider and why.
    public static func fetch(
        baseURL: String?,
        apiKey: String?,
        label: String,
        log: Logger
    ) async -> [String: Int] {
        guard let baseURL, !baseURL.isEmpty else {
            log.warning("CAPABILITIES: \(label) has no base URL; cannot report context sizes")
            return [:]
        }

        var cleanBase = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        // Some saved configurations include the /v1 suffix, others do not.
        if cleanBase.hasSuffix("/v1") {
            cleanBase = String(cleanBase.dropLast(3))
        }
        guard let url = URL(string: "\(cleanBase)/v1/models") else {
            log.warning("CAPABILITIES: \(label) base URL produced no valid /v1/models URL")
            return [:]
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        // Runs on the interactive path; a dead host must fail fast.
        request.timeoutInterval = 10

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                log.warning("CAPABILITIES: \(label) returned a non-HTTP response")
                return [:]
            }
            guard 200...299 ~= http.statusCode else {
                log.warning("CAPABILITIES: \(label) /v1/models returned \(http.statusCode)")
                return [:]
            }

            let entries = LlamaServerCapabilities.parseModelsResponse(data)
            var table: [String: Int] = [:]
            for entry in entries {
                for key in entry.keys where !key.isEmpty {
                    table[key] = entry.contextWindow
                }
            }

            if table.isEmpty {
                log.warning("CAPABILITIES: \(label) /v1/models reported no context sizes; callers will assume")
            } else {
                log.info("CAPABILITIES: \(label) reported \(table.count) context sizes")
            }
            return table
        } catch {
            log.warning("CAPABILITIES: \(label) /v1/models failed: \(error.localizedDescription)")
            return [:]
        }
    }
}
