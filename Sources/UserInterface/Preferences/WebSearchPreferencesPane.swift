// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import SwiftUI
import SecurityFramework

/// Preferences pane for web search providers.
///
/// SerpAPI is the recommended paid provider and has its own pane; the
/// Keychain-backed keys for Google Programmable Search and Keenable are
/// configured here. Each key also falls back to its environment variable for
/// setups made before this pane existed.
struct WebSearchPreferencesPane: View {
    /// Switches the sidebar to the SerpAPI pane.
    let openSerpAPI: () -> Void

    @AppStorage(SerpAPIService.serpAPIEnabledDefaultsKey) private var serpAPIEnabled: Bool = false
    @State private var serpAPIKeyStored = false

    @State private var googleAPIKey = ""
    @State private var googleEngineID = ""
    @State private var keenableAPIKey = ""
    /// Set once the stored values have been read; the fields do not save
    /// before then (the first render would otherwise see empty text).
    @State private var isLoaded = false

    var body: some View {
        Form {
            serpAPISection
            googleSection
            keenableSection
            notesSection
        }
        .formStyle(.grouped)
        .frame(maxWidth: 640)
        .onAppear {
            Task { await loadStoredValues() }
        }
    }

    // MARK: - SerpAPI (recommended)

    private var serpAPISection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: "magnifyingglass.circle.fill")
                        .font(.title)
                        .foregroundColor(.accentColor)

                    VStack(alignment: .leading) {
                        Text("SerpAPI (Recommended)")
                            .font(.headline)
                        Text("Paid web search: Google, Google News, Google Images and more")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.bottom, 2)

                Text("SerpAPI is the recommended keyed search provider. When it is enabled, web_search and research query it alongside the other available providers. It is also the replacement path for the Google Custom Search JSON API, which shuts down on 1 January 2027.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                HStack {
                    Label(serpAPIStatusText, systemImage: serpAPIStatusIcon)
                        .font(.caption)
                        .foregroundColor(serpAPIStatusColor)
                    Spacer()
                    Button("Open SerpAPI Settings") { openSerpAPI() }
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var serpAPIStatusText: String {
        if !serpAPIEnabled { return "Not enabled" }
        return serpAPIKeyStored ? "Enabled" : "Enabled - add your API key in SerpAPI Settings"
    }

    private var serpAPIStatusIcon: String {
        !serpAPIEnabled ? "circle" : (serpAPIKeyStored ? "checkmark.circle.fill" : "exclamationmark.circle")
    }

    private var serpAPIStatusColor: Color {
        !serpAPIEnabled ? .secondary : (serpAPIKeyStored ? .green : .orange)
    }

    // MARK: - Other providers

    private var googleSection: some View {
        Section(header: Text("Google Programmable Search (shuts down 1 January 2027)")) {
            VStack(alignment: .leading, spacing: 8) {
                SearchCredentialField(
                    credential: .googleAPIKey,
                    placeholder: "Google API key",
                    text: $googleAPIKey,
                    isLoaded: isLoaded
                )
                SearchCredentialField(
                    credential: .googleSearchEngineID,
                    placeholder: "Programmable Search engine ID",
                    text: $googleEngineID,
                    isLoaded: isLoaded
                )
                Text("Google closed the Custom Search JSON API to new customers; existing keys stop working on 1 January 2027. SerpAPI (above) is the replacement path.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Link("Get a Google API key and search engine ID",
                     destination: URL(string: "https://programmablesearchengine.google.com/")!)
                    .font(.caption)
            }
            .padding(.vertical, 4)
        }
    }

    private var keenableSection: some View {
        Section(header: Text("Keenable (optional)")) {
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

    private var notesSection: some View {
        Section(header: Text("About")) {
            VStack(alignment: .leading, spacing: 6) {
                Text("DuckDuckGo is always available and needs no key.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text("Bing Web Search is not an option: Microsoft retired the Bing Search APIs on 11 August 2025.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text("WebRouter is opt-in through the WEBROUTER_PATH environment variable.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text("Keys typed here are stored in the macOS Keychain. An environment variable with the same name (for example GOOGLE_SEARCH_API_KEY) still works as a fallback; a stored key takes precedence.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Loading

    /// Read the stored values off the main actor; the Keychain reads block
    /// while they run.
    private func loadStoredValues() async {
        let stored = await Task.detached(priority: .userInitiated) {
            (
                serpAPI: CredentialStore.storedSerpAPIKeySynchronously() != nil,
                googleKey: SearchCredential.googleAPIKey.storedValue() ?? "",
                googleEngine: SearchCredential.googleSearchEngineID.storedValue() ?? "",
                keenableKey: SearchCredential.keenableAPIKey.storedValue() ?? ""
            )
        }.value
        serpAPIKeyStored = stored.serpAPI
        googleAPIKey = stored.googleKey
        googleEngineID = stored.googleEngine
        keenableAPIKey = stored.keenableKey
        isLoaded = true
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
    WebSearchPreferencesPane(openSerpAPI: {})
        .frame(width: 640, height: 700)
}
