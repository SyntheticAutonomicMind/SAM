// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import SwiftUI
import AppKit
import APIFramework
import ConfigurationSystem

/// Enhanced model picker showing provider and location inline using native Picker
struct ModelPickerView: View {
    @Binding var selectedModel: String
    @ObservedObject var modelListManager: ModelListManager
    let endpointManager: EndpointManager

    /// Computed properties for model lists
    private var models: [String] {
        modelListManager.availableModels
    }

    private var sortedModels: [String] {
        models.sorted { formatModelDisplayName($0) < formatModelDisplayName($1) }
    }

    var body: some View {
        let nameWidth = modelNameColumnWidth()
        Menu {
            Section {
                /// Column header
                Text(formatColumnHeader(nameWidth: nameWidth))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .disabled(true)

                ForEach(sortedModels, id: \.self) { model in
                    Button(action: { selectedModel = model }) {
                        Text(formatModelDisplayName(model, nameWidth: nameWidth))
                            .font(.system(.caption, design: .monospaced))
                    }
                }
            }
        } label: {
            /// Show just the beautified model name in the collapsed state
            /// Use fixed width based on longest model name
            HStack {
                if selectedModel.isEmpty {
                    Text("Select a model")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                } else {
                    Text(beautifyModelName(extractBaseModelId(from: selectedModel)))
                        .font(.system(.caption, design: .monospaced))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .help(selectedModel)
                }
                Spacer()
                Image(systemName: "chevron.down")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .frame(width: calculateMinWidth())
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(5)
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(Color(NSColor.separatorColor), lineWidth: 0.5)
            )
        }
    }

    /// Beautify provider name
    private func beautifyProviderName(_ provider: String) -> String {
        switch provider.lowercased() {
        case "github_copilot": return "GitHub Copilot"
        case "unsloth": return "Unsloth"
        case "openai": return "OpenAI"
        case "local": return "Local"
        case "mlx": return "MLX"
        default: return provider.capitalized
        }
    }

    /// Minimum width for the collapsed picker: the widest model name measured
    /// with the font it is drawn in, plus room for the chevron and the padding.
    /// The old count * 7 estimate under-measured and `lineLimit(1)` then cut the
    /// tail off the longest ids (deepseek-v4.1-flash-1214 -> ...flash-1).
    private func calculateMinWidth() -> CGFloat {
        let longestName = modelListManager.availableModels
            .map { beautifyModelName(extractBaseModelId(from: $0)) }
            .max(by: { $0.count < $1.count }) ?? ""

        /// The label is `.caption` monospaced; smallSystemFontSize is the
        /// closest NSFont to it - measuring with it (and rounding up) gives a
        /// width that never truncates.
        let font = NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        let textWidth = (longestName as NSString).size(withAttributes: [.font: font]).width

        /// chevron (~12) + HStack spacing (6) + horizontal padding (16) + slack
        return max(ceil(textWidth) + 44, 150)
    }

    /// Widest rendered model name, for menu column alignment. `padding(toLength:)`
    /// truncates to the given length, so the column must fit the longest name.
    private func modelNameColumnWidth() -> Int {
        let longest = sortedModels.map { renderedModelName(for: $0).count }.max() ?? 30
        return max(30, longest)
    }

    /// Beautified model name (without provider or location) for display.
    private func renderedModelName(for model: String) -> String {
        let baseModelId: String
        if let resolved = endpointManager.provider(forModel: model) {
            baseModelId = ModelRouting.apiModelName(
                for: model,
                providerType: resolved.config.providerType,
                providerId: resolved.identifier,
                configuredModels: resolved.config.models
            )
        } else if model.contains("/") {
            baseModelId = model.split(separator: "/").last.map(String.init) ?? model
        } else {
            baseModelId = model
        }
        return beautifyModelName(baseModelId)
    }

    /// Provider identity shown in the picker's Provider column: the name the
    /// user configured for the provider when set, otherwise the type name.
    private func providerIdentity(for config: ProviderConfiguration) -> String {
        if let configured = config.displayName, !configured.isEmpty {
            return configured
        }
        return config.providerType.displayName
    }

    /// Extract base model ID from full model path
    private func extractBaseModelId(from modelId: String) -> String {
        if let lastPart = modelId.split(separator: "/").last {
            return String(lastPart)
        }
        return modelId
    }

    /// Format column header with same spacing as data rows
    private func formatColumnHeader(nameWidth: Int = 30) -> String {
        let paddedName = "Model Name".padding(toLength: nameWidth, withPad: " ", startingAt: 0)
        let paddedProvider = "Provider".padding(toLength: 18, withPad: " ", startingAt: 0)
        let paddedLocation = "Location".padding(toLength: 8, withPad: " ", startingAt: 0)
        return "\(paddedName)  \(paddedProvider)  \(paddedLocation)"
    }

    /// Format model display name with provider and location
    private func formatModelDisplayName(_ model: String, nameWidth: Int = 30) -> String {
        let baseModelId: String
        let provider: String

        /// Who actually serves this id. A vendor segment in the id
        /// (`nvidia/nemotron-3-ultra-550b-a55b:free`) is the model's vendor, not the
        /// provider - the provider is whichever configured provider lists it.
        if let resolved = endpointManager.provider(forModel: model) {
            provider = providerIdentity(for: resolved.config)
            baseModelId = ModelRouting.apiModelName(
                for: model,
                providerType: resolved.config.providerType,
                providerId: resolved.identifier,
                configuredModels: resolved.config.models
            )
        } else if model.contains("/") {
            let parts = model.split(separator: "/")
            provider = parts.first.map { beautifyProviderName(String($0)) } ?? ""
            baseModelId = parts.last.map(String.init) ?? model
        } else {
            provider = ""
            baseModelId = model
        }

        let displayName = beautifyModelName(baseModelId)
        /// Where the model is served: SAM's own llama.cpp server provider, or a
        /// hosted API. There is no in-process engine any more.
        let location = endpointManager.deployment(forModel: model) == .remoteServer ? "Server" : "Cloud"

        /// Use fixed-width spacing for uniform column alignment
        /// Format: "ModelName (padded to 30) | Provider (padded to 18) | Location (padded to 8)"
        let paddedName = displayName.padding(toLength: nameWidth, withPad: " ", startingAt: 0)
        let paddedProvider = (provider.isEmpty ? "-" : provider).padding(toLength: max(18, provider.count + 2), withPad: " ", startingAt: 0)
        let paddedLocation = location.padding(toLength: 8, withPad: " ", startingAt: 0)

        return "\(paddedName)  \(paddedProvider)  \(paddedLocation)"
    }

    /// Beautify model name
    private func beautifyModelName(_ name: String) -> String {
        /// Remove version dates
        var cleanId = name
        let datePattern = "-\\d{4}-\\d{2}-\\d{2}$"
        if let range = cleanId.range(of: datePattern, options: .regularExpression) {
            cleanId = String(cleanId[..<range.lowerBound])
        }

        /// Special cases for common models
        let specialCases: [String: String] = [
            "gpt-3.5-turbo": "GPT-3.5 Turbo",
            "gpt-4": "GPT-4",
            "gpt-4.1": "GPT-4.1",
            "gpt-41-copilot": "GPT-4.1 Copilot",
            "gpt-4o": "GPT-4o",
            "gpt-4o-mini": "GPT-4o Mini",
            "gpt-5": "GPT-5",
            "gpt-5-mini": "GPT-5 Mini",
            "gpt-5.1": "GPT-5.1",
            "gpt-5.1-codex": "GPT-5.1 Codex",
            "gpt-5.1-codex-mini": "GPT-5.1 Codex Mini"
        ]

        if let special = specialCases[cleanId.lowercased()] {
            return special
        }

        /// Handle prefixed models (claude, gemini, etc.)
        if cleanId.lowercased().hasPrefix("claude-") ||
           cleanId.lowercased().hasPrefix("gemini-") ||
           cleanId.lowercased().hasPrefix("grok-") {
            let parts = cleanId.split(separator: "-")
            return parts.map { part in
                String(part.prefix(1).uppercased() + part.dropFirst())
            }.joined(separator: " ")
        }

        /// Default: capitalize and replace dashes
        return cleanId.split(separator: "-").map { part in
            String(part.prefix(1).uppercased() + part.dropFirst())
        }.joined(separator: " ")
    }
}
