// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import SwiftUI
import SecurityFramework

/// Preferences pane for web search.
///
/// Every optional provider has its own on/off switch (off by default): SerpAPI,
/// Keenable and WebRouter. Credentials are stored in the Keychain, the WebRouter
/// path in UserDefaults. Keys also fall back to their environment variable for
/// setups made before this pane existed.
struct WebSearchPreferencesPane: View {
    @AppStorage(SerpAPIService.serpAPIEnabledDefaultsKey) private var serpAPIEnabled: Bool = false
    @AppStorage(SearchProviderPreferences.keenableEnabledKey) private var keenableEnabled: Bool = false
    @AppStorage(SearchProviderPreferences.webRouterEnabledKey) private var webRouterEnabled: Bool = false
    @AppStorage(SearchProviderPreferences.webRouterPathKey) private var webRouterPath: String = ""

    @State private var serpAPIKey = ""
    @State private var keenableAPIKey = ""
    /// Set once the stored values have been read; the fields do not save
    /// before then (the first render would otherwise see empty text).
    @State private var isLoaded = false

    @State private var accountInfo: SerpAPIService.AccountInfo?
    @State private var isLoadingAccountInfo = false
    @State private var accountError: String?

    nonisolated(unsafe) private let serpAPI = SerpAPIService()

    var body: some View {
        Form {
            Section(header: Text("SerpAPI")) {
                Toggle("Enable SerpAPI", isOn: $serpAPIEnabled)
                    .onChange(of: serpAPIEnabled) { _, newValue in
                        if newValue {
                            Task { await loadAccountInfo() }
                        }
                    }

                if serpAPIEnabled {
                    SerpAPIKeyField(text: $serpAPIKey, isLoaded: isLoaded)

                    HStack {
                        Link("Get an API key", destination: URL(string: "https://serpapi.com/users/sign_up")!)
                            .font(.caption)

                        Spacer()

                        if !serpAPIKey.isEmpty {
                            Button("Refresh Account Info") {
                                Task { await loadAccountInfo() }
                            }
                            .font(.caption)
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }

            if serpAPIEnabled && !serpAPIKey.isEmpty {
                Section(header: Text("Account Status")) {
                    if isLoadingAccountInfo {
                        HStack {
                            ProgressView()
                                .scaleEffect(0.7)
                            Text("Loading account information...")
                                .foregroundColor(.secondary)
                        }
                    } else if let error = accountError {
                        Label {
                            Text(error)
                                .foregroundColor(.red)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.red)
                        }
                    } else if let account = accountInfo {
                        accountInfoView(account)
                    }
                }

                Section(header: Text("SerpAPI Engines")) {
                    ForEach(SerpAPIService.SearchEngine.allCases, id: \.self) { engine in
                        HStack {
                            Image(systemName: engine.icon)
                                .frame(width: 24)
                                .foregroundColor(.accentColor)
                            Text(engine.displayName)
                            Spacer()
                        }
                    }
                }
            }

            keenableSection
            webRouterSection
        }
        .formStyle(.grouped)
        .frame(maxWidth: 640)
        .onAppear {
            Task { await loadStoredValues() }
        }
    }

    // MARK: - SerpAPI account

    @ViewBuilder
    private func accountInfoView(_ account: SerpAPIService.AccountInfo) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let email = account.accountEmail {
                HStack {
                    Text("Account:")
                        .frame(width: 100, alignment: .leading)
                        .foregroundColor(.secondary)
                    Text(email)
                }
            }

            if let planName = account.planName {
                HStack {
                    Text("Plan:")
                        .frame(width: 100, alignment: .leading)
                        .foregroundColor(.secondary)
                    Text(planName)
                }
            }

            if let searches = account.searches {
                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Text("Usage This Month")
                        .font(.subheadline)
                        .fontWeight(.medium)

                    if let thisMonth = searches.thisMonth,
                       let limit = searches.thisMonthLimit {
                        let remaining = limit - thisMonth
                        let percentage = Double(thisMonth) / Double(limit)

                        HStack {
                            Text("\(thisMonth)")
                                .font(.title2)
                                .fontWeight(.bold)
                            Text("/ \(limit)")
                                .foregroundColor(.secondary)

                            Spacer()

                            Text("\(remaining) remaining")
                                .foregroundColor(remaining > 100 ? .green : remaining > 10 ? .orange : .red)
                        }

                        ProgressView(value: percentage)
                            .tint(percentage < 0.7 ? .green : percentage < 0.9 ? .orange : .red)

                        if remaining <= 0 {
                            Label {
                                Text("Monthly limit reached. SerpAPI will not be available to SAM until next month.")
                                    .font(.caption)
                            } icon: {
                                Image(systemName: "exclamationmark.triangle.fill")
                            }
                            .foregroundColor(.red)
                        } else if remaining <= 10 {
                            Label {
                                Text("Low on searches. Consider upgrading your plan.")
                                    .font(.caption)
                            } icon: {
                                Image(systemName: "exclamationmark.triangle")
                            }
                            .foregroundColor(.orange)
                        }
                    }

                    if let total = searches.total {
                        Text("Total searches: \(total)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }

            if let rateLimit = account.accountRateLimitPerMonth {
                HStack {
                    Text("Rate Limit:")
                        .frame(width: 100, alignment: .leading)
                        .foregroundColor(.secondary)
                    Text("\(rateLimit) searches/month")
                }
            }
        }
    }

    private func loadAccountInfo() async {
        await MainActor.run {
            isLoadingAccountInfo = true
            accountError = nil
            accountInfo = nil
        }

        do {
            let info = try await serpAPI.getAccountInfo()
            await MainActor.run {
                self.accountInfo = info
                self.isLoadingAccountInfo = false
            }
        } catch {
            await MainActor.run {
                self.accountError = error.localizedDescription
                self.isLoadingAccountInfo = false
            }
        }
    }

    // MARK: - Keenable

    private var keenableSection: some View {
        Section(header: Text("Keenable")) {
            Toggle("Enable Keenable", isOn: $keenableEnabled)

            if keenableEnabled {
                VStack(alignment: .leading, spacing: 8) {
                    SearchCredentialField(
                        credential: .keenableAPIKey,
                        placeholder: "Keenable API key",
                        text: $keenableAPIKey,
                        isLoaded: isLoaded
                    )
                    Text("Keenable logs each query and its results on its default data policy (no fixed retention period).")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Link("Get a Keenable API key", destination: URL(string: "https://keenable.ai")!)
                        .font(.caption)
                }
                .padding(.vertical, 4)
            }
        }
    }

    // MARK: - WebRouter

    private var webRouterSection: some View {
        Section(header: Text("WebRouter")) {
            Toggle("Enable WebRouter", isOn: $webRouterEnabled)

            if webRouterEnabled {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Executable")
                            .frame(width: 170, alignment: .leading)

                        TextField("Path to the webrouter executable", text: $webRouterPath)
                            .textFieldStyle(.roundedBorder)

                        Button("Choose…") { chooseWebRouterExecutable() }
                    }

                    HStack(spacing: 4) {
                        Image(systemName: webRouterPathIsExecutable ? "checkmark.circle.fill" : "exclamationmark.circle")
                            .foregroundColor(webRouterPathIsExecutable ? .green : .orange)
                        Text(webRouterStatusText)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    .padding(.leading, 178)

                    Text("WebRouter is a command line tool that puts one interface over many search APIs. Install it, then choose the webrouter executable here. Queries go to whichever search API answers, under that API's terms.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Link("Installation instructions", destination: URL(string: "https://docs.webrouter.net/quickstart")!)
                        .font(.caption)
                }
                .padding(.vertical, 4)
            }
        }
    }

    /// The path the provider will use: the stored preference, else `WEBROUTER_PATH`.
    private var webRouterEffectivePath: String {
        let stored = webRouterPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stored.isEmpty { return stored }
        return (ProcessInfo.processInfo.environment["WEBROUTER_PATH"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var webRouterPathIsExecutable: Bool {
        let path = webRouterEffectivePath
        guard !path.isEmpty else { return false }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return false }
        return !isDirectory.boolValue && FileManager.default.isExecutableFile(atPath: path)
    }

    private var webRouterStatusText: String {
        let path = webRouterEffectivePath
        if path.isEmpty { return "No path set" }
        if webRouterPathIsExecutable { return "Using \(path)" }
        return "\(path) is not an executable"
    }

    private func chooseWebRouterExecutable() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Select the webrouter executable"
        panel.title = "WebRouter Executable"

        if panel.runModal() == .OK, let url = panel.url {
            webRouterPath = url.path
        }
    }

    // MARK: - Loading

    /// Read the stored values off the main actor; the Keychain reads block
    /// while they run.
    private func loadStoredValues() async {
        keenableAPIKey = await Task.detached(priority: .userInitiated) {
            SearchCredential.keenableAPIKey.storedValue() ?? ""
        }.value

        serpAPIKey = await CredentialStore.shared.serpAPIKey() ?? ""
        isLoaded = true

        if serpAPIEnabled && !serpAPIKey.isEmpty {
            await loadAccountInfo()
        }
    }
}

/// SerpAPI API key field. Saves to the Keychain on change (no debounce, skipped
/// when the value already matches what is stored) and shows a save error inline.
private struct SerpAPIKeyField: View {
    @Binding var text: String
    /// False until the pane has read the stored values; no save runs before that.
    let isLoaded: Bool

    @State private var saveError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("API Key")
                    .frame(width: 170, alignment: .leading)

                SecureField("Enter your SerpAPI key", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .task(id: text) { await save(text) }
            }

            if let saveError {
                Label(saveError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundColor(.red)
                    .padding(.leading, 178)
            }
        }
    }

    /// Store the value in the Keychain; an empty value clears it. There is
    /// deliberately no debounce: `.task(id:)` is cancelled when the pane
    /// disappears, so a delay would drop a key typed just before switching
    /// sections or closing.
    private func save(_ newValue: String) async {
        /// `.task(id:)` runs on the first render, before the pane has loaded
        /// the stored values. Saving "" then would clear a stored key.
        guard isLoaded else { return }
        saveError = nil
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != (CredentialStore.storedSerpAPIKeySynchronously() ?? "") else { return }
        do {
            try await CredentialStore.shared.setSerpAPIKey(newValue)
        } catch {
            saveError = "Could not save: \(error.localizedDescription)"
        }
    }
}

/// One Keychain-backed search credential field. Saves on change (no debounce,
/// skipped when the value already matches what is stored), shows a save error
/// inline, and says so when the environment variable is supplying the value
/// instead.
private struct SearchCredentialField: View {
    let credential: SearchCredential
    let placeholder: String
    @Binding var text: String
    /// False until the pane has read the stored values; no save runs before that.
    let isLoaded: Bool

    @State private var saveError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(credential.displayName)
                    .frame(width: 170, alignment: .leading)

                SecureField(placeholder, text: $text)
                    .textFieldStyle(.roundedBorder)
                    .task(id: text) { await save(text) }
            }

            if let saveError {
                Label(saveError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundColor(.red)
                    .padding(.leading, 178)
            }

            if hasEnvironmentValue {
                Text("An environment variable (\(credential.environmentVariable)) also supplies this value. The key stored here takes precedence.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .padding(.leading, 178)
            }
        }
    }

    /// Store the value in the Keychain; an empty value clears it. A value that
    /// already matches what is stored is skipped, so loading the pane does not
    /// rewrite every key. There is deliberately no debounce: `.task(id:)` is
    /// cancelled when the pane disappears, so a short delay would drop a key
    /// typed (or cleared) just before switching sections or closing.
    private func save(_ newValue: String) async {
        /// `.task(id:)` runs on the first render, before the pane has loaded
        /// the stored values. Saving "" then would clear a stored key.
        guard isLoaded else { return }
        saveError = nil
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != (credential.storedValue() ?? "") else { return }
        do {
            try await credential.set(newValue)
            saveError = nil
        } catch {
            saveError = "Could not save: \(error.localizedDescription)"
        }
    }

    private var hasEnvironmentValue: Bool {
        let value = (ProcessInfo.processInfo.environment[credential.environmentVariable] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty
    }
}

// MARK: - UI Setup

#Preview {
    WebSearchPreferencesPane()
        .frame(width: 640, height: 800)
}
