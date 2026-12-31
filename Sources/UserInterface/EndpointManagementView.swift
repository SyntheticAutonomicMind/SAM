// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import SwiftUI
import APIFramework
import ConfigurationSystem
import Logging
import SecurityFramework

/// Enhanced endpoint management view for configuring AI endpoints in preferences Adapted from SAM 1.0's excellent design.
struct EndpointManagementView: View {
    private static let logger = Logger(label: "com.sam.ui.endpointmanagement")
    @EnvironmentObject private var endpointManager: EndpointManager
    @State private var showingAddEndpoint = false
    @State private var editingProvider: ProviderConfiguration?
    @State private var showingDeleteConfirmation = false
    @State private var providerToDelete: ProviderConfiguration?
    @State private var providers: [ProviderConfiguration] = []
    @StateObject private var githubDeviceFlow = GitHubDeviceFlowService()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                /// Header.
                headerSection

                /// Endpoints Management.
                endpointsSection

                Spacer()
            }
            .padding()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            Task { @MainActor in
                await loadProvidersWithKeys()
            }
        }
        .sheet(isPresented: $showingAddEndpoint) {
            ProviderConfigurationSheet(
                provider: nil,
                onSave: { provider in
                    Task {
                        await saveProvider(provider)
                        showingAddEndpoint = false
                    }
                },
                onCancel: {
                    showingAddEndpoint = false
                }
            )
        }
        .sheet(item: $editingProvider) { provider in
            ProviderConfigurationSheet(
                provider: provider,
                onSave: { updatedProvider in
                    Task {
                        await saveProvider(updatedProvider)
                        editingProvider = nil
                    }
                },
                onCancel: {
                    editingProvider = nil
                }
            )
        }
        .alert("Delete Provider", isPresented: $showingDeleteConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                if let provider = providerToDelete {
                    Task {
                        await deleteProvider(provider)
                        providerToDelete = nil
                    }
                }
            }
        } message: {
            if let provider = providerToDelete {
                Text("Are you sure you want to delete the provider '\(provider.providerType.displayName)'? This action cannot be undone.")
            }
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Remote Providers")
                .font(.title2)
                .fontWeight(.semibold)
            Text("Configure AI provider endpoints for multi-model support")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
    }

    private var endpointsSection: some View {
        GroupBox("Configured Providers") {
            VStack(alignment: .leading, spacing: 12) {
                /// Header with add button.
                HStack {
                    Text("Manage AI providers for different services")
                        .font(.subheadline)
                        .foregroundColor(.secondary)

                    Spacer()

                    Button(action: { showingAddEndpoint = true }) {
                        HStack {
                            Image(systemName: "plus")
                            Text("Add Provider")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }

                /// Providers list.
                if providers.isEmpty {
                    emptyStateView
                } else {
                    providersListView
                }
            }
            .padding()
        }
        .frame(maxWidth: .infinity)
    }

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            Image(systemName: "network.slash")
                .font(.system(size: 48))
                .foregroundColor(.secondary)

            Text("No AI Services Configured")
                .font(.title3)
                .fontWeight(.medium)

            Text("Add AI services (like GitHub Copilot or OpenAI) to use different AI models and capabilities.")
                .font(.body)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            Button(action: { showingAddEndpoint = true }) {
                HStack {
                    Image(systemName: "plus")
                    Text("Add First AI Service")
                }
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: 200)
    }

    private var providersListView: some View {
        LazyVStack(spacing: 8) {
            ForEach(providers, id: \.providerId) { provider in
                ProviderRowView(
                    provider: provider,
                    onEdit: {
                        editingProvider = provider
                    },
                    onDelete: {
                        providerToDelete = provider
                        showingDeleteConfirmation = true
                    },
                    onToggle: { isEnabled in
                        updateProviderEnabled(provider.providerId, isEnabled: isEnabled)
                    }
                )
            }
        }
        .padding(.vertical, 8)
    }

    // MARK: - Provider Management

    /// Load providers and enrich with API keys from CredentialStore (Keychain).
    private func loadProvidersWithKeys() async {
        providers = []

        /// Load saved provider IDs first.
        let savedProviderIds = UserDefaults.standard.stringArray(forKey: "saved_provider_ids") ?? []

        for providerId in savedProviderIds {
            if let config = loadProviderConfiguration(for: providerId) {
                var enriched = config
                enriched.apiKey = await CredentialStore.shared.providerAPIKey(for: providerId)
                providers.append(enriched)
            }
        }

        /// Also check for default provider type configurations that might not be in saved list.
        for providerType in ProviderType.allCases {
            let defaultId = providerType.defaultIdentifier
            if !savedProviderIds.contains(defaultId), let config = loadProviderConfiguration(for: defaultId) {
                var enriched = config
                enriched.apiKey = await CredentialStore.shared.providerAPIKey(for: defaultId)
                providers.append(enriched)
            }
        }

        providers.sort { $0.providerType.displayName < $1.providerType.displayName }
    }

    private func saveProvider(_ provider: ProviderConfiguration) async {
        let key = "provider_config_\(provider.providerId)"

        // Save API key to Keychain via CredentialStore (secrets must not live in UserDefaults).
        if let apiKey = provider.apiKey, !apiKey.isEmpty {
            try? await CredentialStore.shared.setProviderAPIKey(apiKey, for: provider.providerId)
        } else {
            try? await CredentialStore.shared.deleteProviderAPIKey(for: provider.providerId)
        }

        // Save config to UserDefaults WITHOUT the API key.
        var configWithoutKey = provider
        configWithoutKey.apiKey = nil
        if let data = try? JSONEncoder().encode(configWithoutKey) {
            UserDefaults.standard.set(data, forKey: key)
            UserDefaults.standard.synchronize()

            /// Maintain a list of saved provider IDs for easier loading.
            var savedProviderIds = UserDefaults.standard.stringArray(forKey: "saved_provider_ids") ?? []
            if !savedProviderIds.contains(provider.providerId) {
                savedProviderIds.append(provider.providerId)
                UserDefaults.standard.set(savedProviderIds, forKey: "saved_provider_ids")
                UserDefaults.standard.synchronize()
            }

            /// Update local list.
            if let index = providers.firstIndex(where: { $0.providerId == provider.providerId }) {
                providers[index] = provider
            } else {
                providers.append(provider)
                providers.sort { $0.providerType.displayName < $1.providerType.displayName }
            }

            /// Save provider-specific last-used settings for auto-population.
            saveProviderDefaults(for: provider.providerType, from: provider)

            /// Recreate only this provider. A full reloadProviderConfigurations()
            /// here would tear down every provider instance, killing in-flight
            /// requests and rereading all credentials.
            await endpointManager.reloadProvider(id: provider.providerId)
        }
    }

    private func loadProviderConfiguration(for providerId: String) -> ProviderConfiguration? {
        let key = "provider_config_\(providerId)"

        guard let data = UserDefaults.standard.data(forKey: key),
              let config = try? JSONDecoder().decode(ProviderConfiguration.self, from: data) else {
            return nil
        }

        return config
    }

    private func updateProviderEnabled(_ providerId: String, isEnabled: Bool) {
        if let index = providers.firstIndex(where: { $0.providerId == providerId }) {
            var provider = providers[index]
            provider.isEnabled = isEnabled
            Task {
                await saveProvider(provider)
            }
        }
    }

    private func deleteProvider(_ provider: ProviderConfiguration) async {
        let key = "provider_config_\(provider.providerId)"
        UserDefaults.standard.removeObject(forKey: key)

        // Also remove API key from Keychain.
        try? await CredentialStore.shared.deleteProviderAPIKey(for: provider.providerId)

        providers.removeAll { $0.providerId == provider.providerId }

        /// Remove only this provider (drops it from providers/providerConfigs and
        /// from saved_provider_ids). A full reloadProviderConfigurations() here
        /// would tear down every provider instance.
        endpointManager.removeProvider(id: provider.providerId)
    }

    /// Get help text for API key field based on provider type.
    private func getAPIKeyHelpText(for type: ProviderType) -> String {
        switch type {
        case .openai:
            return "Get your API key from platform.openai.com"

        case .githubCopilot:
            return "Use your GitHub Copilot access token"

        case .deepseek:
            return "Get your API key from platform.deepseek.com"

        case .gemini:
            return "Get your API key from aistudio.google.com"

        case .minimax:
            return "Get your API key from platform.minimax.io"

        case .openrouter:
            return "Get your API key from openrouter.ai/keys"

        case .remoteLlama:
            return "Optional - only needed if your llama.cpp server was started with --api-key"

        case .ollamaCloud:
            return "Get your API key from ollama.com/cloud"

        case .zai:
            return "Get your API key from api.z.ai"

        case .zaiCoding:
            return "Get your API key from api.z.ai/coding"

        case .cheaperInference:
            return "Get your API key from cheaperinference.com"

        case .apiRoute:
            return "Get your API key from www.api-route.com"
        case .martLLM:
            return "Get your API key from martllm.com"

        case .custom:
            return "Enter the API key for your custom provider"
        }
    }

    /// Save provider-specific defaults for auto-population.
    /// CRITICAL FIX: Advanced settings (maxTokens, temperature, etc.) were removed —
    /// model data and ChatWidget configuration panels handle those now.
    private func saveProviderDefaults(for type: ProviderType, from config: ProviderConfiguration) {
        let key = "provider_defaults_\(type.rawValue)"
        let defaults: [String: Any] = [
            "baseURL": config.baseURL ?? "",
            "models": config.models
        ]
        UserDefaults.standard.set(defaults, forKey: key)
    }

    /// Load provider-specific defaults for auto-population.
    private func loadProviderDefaults(for type: ProviderType) -> [String: Any]? {
        let key = "provider_defaults_\(type.rawValue)"
        return UserDefaults.standard.dictionary(forKey: key)
    }
}

// MARK: - UI Setup

struct ProviderRowView: View {
    let provider: ProviderConfiguration
    let onEdit: () -> Void
    let onDelete: () -> Void
    let onToggle: (Bool) -> Void

    @State private var isEnabled: Bool

    init(provider: ProviderConfiguration, onEdit: @escaping () -> Void, onDelete: @escaping () -> Void, onToggle: @escaping (Bool) -> Void) {
        self.provider = provider
        self.onEdit = onEdit
        self.onDelete = onDelete
        self.onToggle = onToggle
        self._isEnabled = State(initialValue: provider.isEnabled)
    }

    var body: some View {
        HStack(spacing: 12) {
            /// Provider type icon.
            Image(systemName: providerIcon)
                .foregroundColor(provider.providerType.iconColor)
                .font(.title3)

            /// Provider info.
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    if let customName = provider.displayName, !customName.isEmpty {
                        Text(customName)
                            .font(.headline)
                        Text(provider.providerType.displayName)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        Text(provider.providerType.displayName)
                            .font(.headline)
                    }

                    if !isEnabled {
                        Text("DISABLED")
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.2))
                            .foregroundColor(.orange)
                            .clipShape(Capsule())
                    }
                }

                if let baseURL = provider.baseURL {
                    Text(baseURL)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                HStack(spacing: 8) {
                    /// Status indicator.
                    HStack(spacing: 4) {
                        Image(systemName: isEnabled ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundColor(isEnabled ? .green : .gray)
                        Text(isEnabled ? "Active" : "Disabled")
                            .font(.caption2)
                            .foregroundColor(isEnabled ? .green : .gray)
                    }

                    if !provider.models.isEmpty {
                        Text("• \(provider.models.count) model\(provider.models.count == 1 ? "" : "s")")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }

            Spacer()

            /// Action buttons.
            HStack(spacing: 8) {
                /// Toggle enabled/disabled.
                Toggle("", isOn: $isEnabled)
                    .labelsHidden()
                    .scaleEffect(0.8)
                    .onChange(of: isEnabled) { _, newValue in
                        onToggle(newValue)
                    }

                /// Edit button.
                Button(action: onEdit) {
                    Image(systemName: "pencil")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help("Edit provider")

                /// Delete button.
                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .font(.caption)
                        .foregroundColor(.red)
                }
                .buttonStyle(.borderless)
                .help("Delete provider")
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(NSColor.controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color(NSColor.separatorColor), lineWidth: 1)
        )
    }

    private var providerIcon: String {
        switch provider.providerType {
        case .openai: return "bubble.left"
        case .githubCopilot: return "arrow.triangle.branch"
        case .deepseek: return "magnifyingglass"
        case .gemini: return "globe"
        case .minimax: return "m.circle"
        case .openrouter: return "arrow.triangle.merge"
        case .remoteLlama: return "server.rack"
        case .ollamaCloud: return "cloud"
        case .zai: return "z.circle"
        case .zaiCoding: return "z.circle"
        case .cheaperInference: return "c.circle"
        case .apiRoute: return "arrow.triangle.swap"
        case .martLLM: return "m.square"
        case .custom: return "gear"
        }
    }
}

// MARK: - Provider Configuration Sheet

struct ProviderConfigurationSheet: View {
    private static let logger = Logger(label: "com.sam.ui.providerconfig")

    let provider: ProviderConfiguration?
    let onSave: (ProviderConfiguration) -> Void
    let onCancel: () -> Void

    @State private var providerType: ProviderType = .openai
    @State private var providerId: String = "openai"
    @State private var displayName: String = ""
    @State private var isEnabled: Bool = true
    @State private var apiKey: String = ""
    @State private var baseURL: String = ""
    @State private var models: String = ""
    @State private var timeoutSeconds: Int = 300
    @State private var retryCount: Int = 2
    /// Sampling defaults for the provider (empty text = not set -> the model's
    /// family recommendation or the app default applies).
    @State private var temperatureText: String = ""
    @State private var topPText: String = ""
    @State private var topKText: String = ""
    @State private var minPText: String = ""

    /// Connection testing state (no advanced settings — model data and ChatWidget handle those).
    @State private var testingConnection = false
    @State private var connectionTestResult: String?
    @State private var isLoadingModels = false
    @State private var fetchedModels: [String] = []

    /// GitHub Device Flow states.
    @StateObject private var githubDeviceFlow = GitHubDeviceFlowService()
    @State private var showingDeviceFlow = false
    @State private var showManualTokenEntry = false

    var isEditing: Bool { provider != nil }
    var title: String { isEditing ? "Edit Provider" : "Add Provider" }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            /// Header.
            HStack {
                Text(title)
                    .font(.title2)
                    .fontWeight(.semibold)
                Spacer()
                Button("Cancel") {
                    onCancel()
                }
                .buttonStyle(.bordered)
            }

            /// Form content.
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    /// Basic Information.
                    GroupBox("Basic Information") {
                        VStack(alignment: .leading, spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Provider Type")
                                    .font(.headline)
                                Picker("Type", selection: $providerType) {
                                    ForEach(ProviderType.allCases, id: \.self) { type in
                                        HStack {
                                            Image(systemName: type.icon)
                                                .foregroundColor(type.iconColor)
                                            Text(type.displayName)
                                                .font(.system(.body, design: .monospaced))
                                        }
                                        .tag(type)
                                    }
                                }
                                .pickerStyle(.menu)
                                .disabled(isEditing)
                                .onChange(of: providerType) { _, newType in
                                    updateFieldsForProviderType(newType)
                                }
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                Text("Provider ID")
                                    .font(.headline)
                                TextField("Unique identifier", text: $providerId)
                                    .textFieldStyle(.roundedBorder)
                                    .disabled(isEditing)
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                Text("Display Name")
                                    .font(.headline)
                                TextField("Shown in the model picker (default: \(providerType.displayName))", text: $displayName)
                                    .textFieldStyle(.roundedBorder)
                                Text("A name for this provider. Useful when you configure several servers or accounts of the same type.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }

                            Toggle("Enabled", isOn: $isEnabled)
                        }
                        .padding()
                    }

                    /// Configuration.
                    GroupBox("Configuration") {
                        VStack(alignment: .leading, spacing: 12) {
                            if providerType.showsApiKeyField {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("API Key")
                                        .font(.headline)

                                    /// GitHub Copilot: Show "Connect with GitHub" button by default.
                                    if providerType == .githubCopilot {
                                        if showManualTokenEntry || !apiKey.isEmpty {
                                            /// Manual token entry mode.
                                            SecureField("Enter your API key", text: $apiKey)
                                                .textFieldStyle(.roundedBorder)

                                            /// Only show toggle if no API key is configured.
                                            if apiKey.isEmpty {
                                                Button("Use GitHub Authentication") {
                                                    showManualTokenEntry = false
                                                }
                                                .buttonStyle(.link)
                                                .font(.caption)
                                                .help("Switch to GitHub device flow authentication")
                                            }
                                        } else {
                                            /// GitHub authentication mode.
                                            Button(action: { showingDeviceFlow = true }) {
                                                HStack {
                                                    Image(systemName: "arrow.triangle.branch")
                                                    Text("Connect with GitHub")
                                                }
                                            }
                                            .buttonStyle(.borderedProminent)
                                            .controlSize(.large)
                                            .help("Authenticate with GitHub to get access token")

                                            Button("Use an existing token") {
                                                showManualTokenEntry = true
                                            }
                                            .buttonStyle(.link)
                                            .font(.caption)
                                            .help("Manually enter a GitHub token")
                                        }
                                    } else {
                                        /// Other providers: normal API key input.
                                        SecureField("Enter your API key", text: $apiKey)
                                            .textFieldStyle(.roundedBorder)
                                    }

                                    /// Provider-specific help text.
                                    if providerType == .githubCopilot && !apiKey.isEmpty {
                                        Text("Remove your existing key to re-authenticate using GitHub Authentication")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    } else {
                                        Text(getAPIKeyHelpText(for: providerType))
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                }
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                Text("Base URL")
                                    .font(.headline)
                                TextField("https://api.provider.com/v1", text: $baseURL)
                                    .textFieldStyle(.roundedBorder)

                                /// Show help text for default URLs.
                                if let defaultURL = providerType.defaultBaseURL {
                                    Text("Default: \(defaultURL)")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("Available Models")
                                        .font(.headline)

                                    Spacer()

                                    /// Fetch models button (only for remote providers with API key).
                                    if !baseURL.isEmpty &&
                                       (!providerType.requiresApiKey || !apiKey.isEmpty) {
                                        Button(action: fetchAvailableModels) {
                                            HStack {
                                                if isLoadingModels {
                                                    ProgressView()
                                                        .scaleEffect(0.8)
                                                } else {
                                                    Image(systemName: "arrow.down.circle")
                                                }
                                                Text("Fetch")
                                            }
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .disabled(isLoadingModels)
                                        .controlSize(.small)
                                    }
                                }

                                TextField("Enter models separated by commas", text: $models, axis: .vertical)
                                    .textFieldStyle(.roundedBorder)
                                    .lineLimit(3)

                                if !fetchedModels.isEmpty {
                                    Text("Found \(fetchedModels.count) model\(fetchedModels.count == 1 ? "" : "s")")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                } else {
                                    Text("Example: gpt-4o, gpt-4o-mini, gpt-3.5-turbo")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }

                            /// Advanced settings the sheet owns. Everything else on the
                            /// saved config (maxTokens, temperature, customHeaders) is
                            /// preserved on edit - see saveProvider().
                            HStack(spacing: 16) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Timeout (seconds)")
                                        .font(.headline)
                                    TextField("Timeout", value: $timeoutSeconds, format: .number)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 120)
                                    Text("Default: 300")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }

                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Retry count")
                                        .font(.headline)
                                    TextField("Retry count", value: $retryCount, format: .number)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 120)
                                    Text("Default: 2")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }

                            /// Sampling defaults. Used when a conversation is still on
                            /// the app's generic defaults (temperature 0.7, top_p 1.0).
                            /// Lets an aliased model (a server-side model name that hides
                            /// its family) get the family's recommended sampling.
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Sampling Defaults")
                                    .font(.headline)

                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Temperature").font(.caption).foregroundColor(.secondary)
                                        TextField("model default", text: $temperatureText)
                                            .textFieldStyle(.roundedBorder)
                                            .frame(width: 90)
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Top-P").font(.caption).foregroundColor(.secondary)
                                        TextField("model default", text: $topPText)
                                            .textFieldStyle(.roundedBorder)
                                            .frame(width: 90)
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Top-K").font(.caption).foregroundColor(.secondary)
                                        TextField("model default", text: $topKText)
                                            .textFieldStyle(.roundedBorder)
                                            .frame(width: 90)
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Min-P").font(.caption).foregroundColor(.secondary)
                                        TextField("model default", text: $minPText)
                                            .textFieldStyle(.roundedBorder)
                                            .frame(width: 90)
                                    }
                                }

                                Text("Optional. Leave blank to use the model family's recommended values. Applied only to conversations that have not set their own sampling.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding()
                    }

                    /// Connection Testing.
                    GroupBox("Connection Test") {
                        VStack(alignment: .leading, spacing: 12) {
                            Button("Test Connection") {
                                testConnection()
                            }
                            .disabled(testingConnection || baseURL.isEmpty || (providerType.requiresApiKey && apiKey.isEmpty))
                            .buttonStyle(.borderedProminent)

                            if testingConnection {
                                HStack {
                                    ProgressView()
                                        .scaleEffect(0.8)
                                    Text("Testing connection...")
                                        .font(.caption)
                                }
                            }

                            if let result = connectionTestResult {
                                Text(result)
                                    .font(.caption)
                                    .foregroundColor(result.contains("Success") ? .green : .red)
                            }
                        }
                        .padding()
                    }
                }
                .padding()
            }

            /// Footer buttons.
            HStack {
                Button("Cancel") {
                    onCancel()
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("Save Provider") {
                    saveProvider()
                }
                .disabled(providerId.isEmpty || (providerType.requiresApiKey && apiKey.isEmpty))
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .frame(minWidth: 600, idealWidth: 700, maxWidth: 800,
               minHeight: 500, idealHeight: 700, maxHeight: .infinity)
        .onAppear {
            loadProviderData()
        }
        .sheet(isPresented: $showingDeviceFlow) {
            GitHubDeviceFlowSheet(deviceFlow: githubDeviceFlow) { token in
                apiKey = token
                showingDeviceFlow = false

                /// Auto-fetch models after successful authentication.
                Task {
                    try? await Task.sleep(for: .milliseconds(500))
                    fetchAvailableModels()
                }
            }
        }
    }

    private func loadProviderData() {
        if let provider = provider {
            providerType = provider.providerType
            providerId = provider.providerId
            displayName = provider.displayName ?? ""
            isEnabled = provider.isEnabled
            apiKey = provider.apiKey ?? ""
            baseURL = provider.baseURL ?? ""
            models = provider.models.joined(separator: ", ")
            timeoutSeconds = provider.timeoutSeconds ?? 300
            retryCount = provider.retryCount ?? 2
            temperatureText = provider.temperature.map { String(format: "%g", $0) } ?? ""
            topPText = provider.topP.map { String(format: "%g", $0) } ?? ""
            topKText = provider.topK.map { String($0) } ?? ""
            minPText = provider.minP.map { String(format: "%g", $0) } ?? ""
        } else {
            /// Initialize with defaults for new provider.
            let timestamp = Int(Date().timeIntervalSince1970)
            providerId = "\(providerType.defaultIdentifier)-\(timestamp)"
            baseURL = providerType.defaultBaseURL ?? ""
            models = providerType.defaultModels.joined(separator: ", ")
            timeoutSeconds = 300
            retryCount = 2
        }
    }

    func testConnection() {
        guard !baseURL.isEmpty else {
            connectionTestResult = "ERROR: Base URL required"
            return
        }

        testingConnection = true
        connectionTestResult = nil

        Task {
            do {
                _ = try await fetchModelsFromProvider()
                await MainActor.run {
                    testingConnection = false
                    connectionTestResult = "SUCCESS: Connection successful"
                }
            } catch {
                await MainActor.run {
                    testingConnection = false
                    if let urlError = error as? URLError, urlError.code == .timedOut {
                        connectionTestResult = "ERROR: Connection timed out"
                    } else {
                        connectionTestResult = "ERROR: \(error.localizedDescription)"
                    }
                    Self.logger.warning("Connection test failed for \(baseURL): \(error)")
                }
            }
        }
    }

    // MARK: - Helper Methods

    /// Update form fields when provider type changes.
    private func updateFieldsForProviderType(_ newType: ProviderType) {
        /// Only update fields if this is a new provider (not editing existing).
        guard provider == nil else {
            return
        }

        /// Load previously saved defaults for this provider type.
        let savedDefaults = loadProviderDefaults(for: newType)

        /// Update base URL - use saved default if available, then system default.
        /// CRITICAL FIX: When switching to a provider type with no default base URL
        /// (e.g., remoteLlama, custom), the previous URL (often "https://api.openai.com/v1"
        /// from the initial .openai default) must be cleared. Previously this was a bug
        /// — the old baseURL persisted because neither `if savedBaseURL` nor `else if defaultURL`
        /// matched for types with `defaultBaseURL == nil`.
        if let savedBaseURL = savedDefaults?["baseURL"] as? String, !savedBaseURL.isEmpty {
            baseURL = savedBaseURL
        } else if let defaultURL = newType.defaultBaseURL {
            baseURL = defaultURL
        } else {
            /// No saved or default URL for this provider type — clear the field.
            baseURL = ""
        }

        /// Update models list - use saved default if available, then system default.
        if let savedModels = savedDefaults?["models"] as? [String], !savedModels.isEmpty {
            models = savedModels.joined(separator: ", ")
        } else {
            models = newType.defaultModels.joined(separator: ", ")
        }

        /// Clear API key if not required.
        if !newType.requiresApiKey {
            apiKey = ""
        }

        /// Update provider ID to match the new type ONLY if this is a new provider being created
        /// Don't update if editing an existing provider (provider != nil)
        if provider == nil {
            let timestamp = Int(Date().timeIntervalSince1970)
            providerId = "\(newType.defaultIdentifier)-\(timestamp)"
        }
    }

    /// Save provider-specific defaults for next time.
    /// Advanced settings (maxTokens, temperature, etc.) were removed —
    /// model data and ChatWidget configuration panels handle those now.
    private func saveProviderDefaults(for providerType: ProviderType) {
        let defaults: [String: Any] = [
            "baseURL": baseURL,
            "models": models.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        ]

        UserDefaults.standard.set(defaults, forKey: "SAMProviderDefaults_\(providerType.rawValue)")
    }

    /// Load previously saved defaults for a provider type.
    private func loadProviderDefaults(for providerType: ProviderType) -> [String: Any]? {
        return UserDefaults.standard.dictionary(forKey: "SAMProviderDefaults_\(providerType.rawValue)")
    }

    /// Get help text for API key based on provider type.
    private func getAPIKeyHelpText(for providerType: ProviderType) -> String {
        switch providerType {
        case .openai:
            return "Create an API key at platform.openai.com/api-keys"

        case .githubCopilot:
            return "Authenticate with GitHub to automatically get your Copilot token"

        case .deepseek:
            return "Get your API key from DeepSeek's developer platform"

        case .gemini:
            return "Create an API key at aistudio.google.com"

        case .minimax:
            return "Get your API key from platform.minimax.io"

        case .openrouter:
            return "Get your API key from openrouter.ai/keys - provides access to 400+ AI models"

        case .remoteLlama:
            return "Optional - only needed if your llama.cpp server was started with --api-key"

        case .ollamaCloud:
            return "Get your API key fromollama.com/cloud - hosted Ollama models with API access"

        case .zai:
            return "Get your API key from api.z.ai - Z.AI chat models with thinking support"

        case .zaiCoding:
            return "Get your API key from api.z.ai - Z.AI coding models with thinking support"

        case .cheaperInference:
            return "Get your API key from cheaperinference.com - OpenAI-compatible gateway to models from several labs"

        case .apiRoute:
            return "Get your API key from www.api-route.com - select models available to your key"
        case .martLLM:
            return "Get your API key from martllm.com - one key for chat models from many labs"

        case .custom:
            return "Enter the API key provided by your custom endpoint"
        }
    }

    /// Fetch available models from the provider's API.
    private func fetchAvailableModels() {
        guard !baseURL.isEmpty else { return }

        isLoadingModels = true
        fetchedModels = []

        Task {
            do {
                let models = try await fetchModelsFromProvider()
                await MainActor.run {
                    fetchedModels = models
                    /// Auto-populate the models field with fetched models.
                    self.models = models.joined(separator: ", ")
                    isLoadingModels = false
                }
            } catch {
                await MainActor.run {
                    /// Show error but don't clear existing models.
                    isLoadingModels = false
                    Self.logger.error("Failed to fetch models: \(error)")
                }
            }
        }
    }

    /// Actual API call to fetch models.
    private func fetchModelsFromProvider() async throws -> [String] {
        let modelsURL = baseURL.hasSuffix("/models") ? baseURL : "\(baseURL)/models"

        guard var url = URL(string: modelsURL) else {
            throw URLError(.badURL)
        }

        /// For Gemini, add API key as query parameter
        if providerType == .gemini && !apiKey.isEmpty {
            if var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                components.queryItems = [URLQueryItem(name: "key", value: apiKey)]
                if let urlWithKey = components.url {
                    url = urlWithKey
                }
            }
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        /// Add authentication if required.
        if providerType.supportsOptionalApiKey {
            if !apiKey.isEmpty {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
        } else if providerType.requiresApiKey && !apiKey.isEmpty {
            switch providerType {
            case .openai, .deepseek, .minimax, .cheaperInference, .apiRoute, .martLLM, .custom:
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

            case .openrouter:
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                request.setValue("https://www.syntheticautonomicmind.org", forHTTPHeaderField: "HTTP-Referer")
                request.setValue("SAM", forHTTPHeaderField: "X-Title")

            case .githubCopilot:
                // Use CopilotTokenStore to get the exchanged session token (tid=...)
                // which provides full model access (42+ models)
                let copilotToken = try await CopilotTokenStore.shared.getCopilotToken()
                request.setValue("Bearer \(copilotToken)", forHTTPHeaderField: "Authorization")
                let samVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.0.0"
                request.setValue("vscode/\(samVersion)", forHTTPHeaderField: "Editor-Version")
                request.setValue("copilot-chat/\(samVersion)", forHTTPHeaderField: "Editor-Plugin-Version")
                request.setValue("GitHubCopilotChat/\(samVersion)", forHTTPHeaderField: "User-Agent")

            case .gemini:
                /// Gemini uses API key as query parameter (already added to URL above)
                break

            case .ollamaCloud, .zai, .zaiCoding, .remoteLlama:
                /// No authentication required; Ollama Cloud, Z.AI use Bearer tokens.
                break
            }
        }

        /// Set timeout.
        request.timeoutInterval = 10

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard 200...299 ~= httpResponse.statusCode else {
            throw EndpointHTTPError(
                statusCode: httpResponse.statusCode,
                body: String(data: data, encoding: .utf8) ?? ""
            )
        }

        /// Parse response - support both OpenAI and llama.cpp formats.
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }

        var modelIds: [String] = []

        /// Try OpenAI format first (data array).
        if let dataArray = json["data"] as? [[String: Any]] {
            for item in dataArray {
                if let id = item["id"] as? String {
                    modelIds.append(id)
                }
            }
        }
        /// Try Gemini format (models array with name field in format "models/model-name").
        else if providerType == .gemini, let modelsArray = json["models"] as? [[String: Any]] {
            for item in modelsArray {
                if let name = item["name"] as? String {
                    /// Gemini returns names like "models/gemini-pro" - extract just the model name
                    let modelName = name.replacingOccurrences(of: "models/", with: "")
                    modelIds.append(modelName)
                }
            }
        }
        /// Try llama.cpp format (models array).
        else if let modelsArray = json["models"] as? [[String: Any]] {
            for item in modelsArray {
                /// llama.cpp uses "model" or "name" field.
                let id = item["model"] as? String ?? item["name"] as? String ?? ""
                guard !id.isEmpty else { continue }

                /// Extract clean model name from path if needed.
                let cleanId = URL(fileURLWithPath: id).lastPathComponent
                modelIds.append(cleanId)
            }
        }

        return modelIds.sorted()
    }

    private func saveProvider() {
        let trimmedDisplayName = displayName.trimmingCharacters(in: .whitespaces)
        let parsedTemperature = Double(temperatureText.trimmingCharacters(in: .whitespaces))
        let parsedTopP = Double(topPText.trimmingCharacters(in: .whitespaces))
        let parsedTopK = Int(topKText.trimmingCharacters(in: .whitespaces))
        let parsedMinP = Double(minPText.trimmingCharacters(in: .whitespaces))
        let modelList = models
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        var config: ProviderConfiguration
        if let existing = provider {
            /// Editing: seed from the saved configuration so fields the sheet does
            /// not edit (maxTokens, temperature, customHeaders) survive the save.
            /// providerType is fixed for the lifetime of a provider (the picker is
            /// disabled while editing), so only the mutable fields are copied.
            config = ProviderConfiguration(
                providerId: existing.providerId,
                providerType: existing.providerType,
                isEnabled: isEnabled,
                apiKey: existing.apiKey,
                baseURL: baseURL.isEmpty ? nil : baseURL,
                models: modelList,
                maxTokens: existing.maxTokens,
                temperature: parsedTemperature,
                topP: parsedTopP,
                topK: parsedTopK,
                minP: parsedMinP,
                customHeaders: existing.customHeaders,
                timeoutSeconds: timeoutSeconds,
                retryCount: retryCount,
                displayName: trimmedDisplayName
            )
        } else {
            config = ProviderConfiguration(
                providerId: providerId,
                providerType: providerType,
                isEnabled: isEnabled,
                baseURL: baseURL.isEmpty ? nil : baseURL,
                models: modelList,
                temperature: parsedTemperature,
                topP: parsedTopP,
                topK: parsedTopK,
                minP: parsedMinP,
                timeoutSeconds: timeoutSeconds,
                retryCount: retryCount,
                displayName: trimmedDisplayName
            )
        }

        /// Store API key in Keychain (via computed property setter).
        config.apiKey = apiKey.isEmpty ? nil : apiKey

        onSave(config)
    }
}

/// HTTP failure that keeps the status code, so callers can tell
/// "needs a key" apart from "endpoint is wrong".
private struct EndpointHTTPError: LocalizedError {
    let statusCode: Int
    let body: String

    var errorDescription: String? {
        switch statusCode {
        case 401, 403:
            return "Server rejected the request (\(statusCode)) - it needs an API key"
        case 404:
            return "No models endpoint at that URL (404) - check the base URL"
        default:
            let detail = body.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty
                ? "Server returned HTTP \(statusCode)"
                : "Server returned HTTP \(statusCode): \(detail.prefix(200))"
        }
    }
}

#Preview {
    EndpointManagementView()
}
