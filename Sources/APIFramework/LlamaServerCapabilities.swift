// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import Foundation

/// Parsing for the capability metadata llama.cpp servers expose.
///
/// llama-server builds disagree about where the context size lives, and the
/// differences are not version-ordered - they depend on how the server was
/// built and which endpoints it enables. Observed on the local network:
///
///   nimo     /v1/models -> data[0].context_length = 262144
///   zaphod   /v1/models -> data[0].meta.n_ctx     = 131072   (no context_length)
///   trillian /v1/models -> data[0].meta.n_ctx     = 131072   (no context_length)
///
/// Reading only `context_length` made zaphod and trillian fall through to a
/// fabricated 8192 - a 16x error, silently. `/props` reports `n_ctx` on all
/// three builds, so it is the reliable source for the model actually loaded.
///
/// Two further traps:
///
/// - `meta.n_ctx` is the runtime context (what requests must fit).
///   `meta.n_ctx_train` is what the model was trained on and can be far larger.
///   Budgeting against train context overflows the server.
/// - Model ids are frequently absolute filesystem paths
///   (`/home/deck/models/Qwen3.6-35B.gguf`). Every id is registered alongside
///   its basename so a lookup by either spelling resolves.
///
/// Nothing here invents a number. A server that reports no context yields no
/// entry; the caller decides what to assume and labels it as assumed.
public enum LlamaServerCapabilities {

    /// Context window plus the ids it may be looked up under.
    public struct Entry: Sendable, Equatable {
        public let contextWindow: Int
        /// Every key this entry should be registered under: the raw id, its
        /// basename, and any alias the server advertised.
        public let keys: [String]
    }

    // MARK: - /v1/models

    /// Parse a `/v1/models` response into context sizes keyed for lookup.
    public static func parseModelsResponse(_ data: Data) -> [Entry] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }

        var entries: [Entry] = []

        // OpenAI-shaped: {"data": [{"id": ..., "context_length": ...}]}
        if let models = json["data"] as? [[String: Any]] {
            for model in models {
                guard let id = model["id"] as? String, !id.isEmpty else { continue }

                var keys = [id]
                if let aliases = model["aliases"] as? [String] {
                    keys.append(contentsOf: aliases.filter { !$0.isEmpty })
                }

                let context = contextFromModelObject(model)
                guard let context else { continue }
                entries.append(Entry(contextWindow: context, keys: keys + [basename(id)]))
            }
        }

        // llama.cpp native: {"models": [{"model": ..., "details": {...}}]}
        // Newer builds emit both shapes in one document, so this is not exclusive.
        if let models = json["models"] as? [[String: Any]] {
            for model in models {
                let id = (model["model"] as? String) ?? (model["name"] as? String) ?? ""
                guard !id.isEmpty else { continue }
                guard let context = contextFromModelObject(model) else { continue }
                entries.append(Entry(contextWindow: context, keys: [id, basename(id)]))
            }
        }

        return entries
    }

    /// Context size from a single model object, checking every location llama.cpp
    /// builds are known to put it.
    private static func contextFromModelObject(_ model: [String: Any]) -> Int? {
        if let direct = intValue(model["context_length"]) ?? intValue(model["context_window"]) {
            return positive(direct)
        }
        // llama.cpp meta block. n_ctx is the runtime window; n_ctx_train is not.
        if let meta = model["meta"] as? [String: Any],
           let nCtx = intValue(meta["n_ctx"]) {
            return positive(nCtx)
        }
        // Some builds nest under details/parameters.
        for key in ["details", "parameters"] {
            if let nested = model[key] as? [String: Any],
               let ctx = intValue(nested["n_ctx"]) ?? intValue(nested["context_length"]) {
                return positive(ctx)
            }
        }
        return nil
    }

    // MARK: - /props

    /// Parse a `/props` response. Returns the loaded model's runtime context and
    /// the names it answers to.
    ///
    /// `/props` lives at the server root rather than under `/v1`, and reports
    /// `default_generation_settings.n_ctx` on every build observed.
    public static func parsePropsResponse(_ data: Data) -> Entry? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        guard let settings = json["default_generation_settings"] as? [String: Any],
              let nCtx = intValue(settings["n_ctx"]),
              let context = positive(nCtx) else {
            return nil
        }

        var keys: [String] = []
        if let alias = json["model_alias"] as? String, !alias.isEmpty {
            keys.append(alias)
        }
        if let model = json["model"] as? String, !model.isEmpty {
            keys.append(model)
            keys.append(basename(model))
        }
        guard !keys.isEmpty else { return nil }

        return Entry(contextWindow: context, keys: keys)
    }

    // MARK: - Merging

    /// Merge parsed results into a lookup table. `props` wins for the keys it
    /// reports: it describes the model as currently loaded, while `/v1/models`
    /// may describe a catalog entry.
    public static func merge(models: [Entry], props: Entry?) -> [String: Int] {
        var table: [String: Int] = [:]

        for entry in models {
            for key in entry.keys where !key.isEmpty {
                table[key] = entry.contextWindow
            }
        }

        if let props {
            for key in props.keys where !key.isEmpty {
                table[key] = props.contextWindow
            }
        }

        return table
    }

    // MARK: - Lookup

    /// Find a context size for `model`, tolerating provider prefixes, path-style
    /// server ids, and case differences.
    ///
    /// Returns nil when the table genuinely has nothing, rather than guessing.
    public static func lookup(_ model: String, in table: [String: Int]) -> Int? {
        guard !table.isEmpty else { return nil }

        if let exact = table[model] { return exact }

        let bare = ModelDefaults.bareModelName(model)

        // Exact match on the de-prefixed id.
        if let hit = table[bare] { return hit }

        // Case-insensitive pass over the same candidates.
        let lowered = bare.lowercased()
        for (key, value) in table {
            if ModelDefaults.bareModelName(key).lowercased() == lowered { return value }
        }

        // Server ids are often full paths while the user configured a short name
        // (or vice versa). Match on one being a suffix of the other at a path or
        // word boundary, which covers "Qwen3.6-35B" vs
        // "/home/deck/models/Qwen3.6-35B-UD-Q4_K_XL.gguf".
        let stem = stem(from: bare).lowercased()
        guard stem.count >= 4 else { return nil }
        for (key, value) in table where ModelDefaults.bareModelName(key).lowercased().contains(stem) {
            return value
        }

        return nil
    }

    /// Drop the file extension and quantization suffix from a model filename,
    /// leaving something stable enough to match on.
    private static func stem(from name: String) -> String {
        var stem = (name as NSString).deletingPathExtension
        // Shrink to the leading alphanumeric/dot run: "Qwen3.6-35B" from
        // "Qwen3.6-35B-UD-Q4_K_XL".
        if let dash = stem.firstIndex(of: "-") {
            let candidate = String(stem[..<dash])
            if candidate.count >= 4 { stem = candidate }
        }
        return stem
    }

    // MARK: - Value coercion

    /// llama.cpp JSON sometimes reports integers as strings or doubles.
    private static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let i as Int: return i
        case let d as Double: return Int(d)
        case let n as NSNumber: return n.intValue
        case let s as String: return Int(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    /// Reject zero and negative values - they mean "unset", not "tiny".
    private static func positive(_ value: Int) -> Int? {
        value > 0 ? value : nil
    }

    private static func basename(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }
}
