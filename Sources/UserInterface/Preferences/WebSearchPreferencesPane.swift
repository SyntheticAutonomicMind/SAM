// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import SwiftUI
import SecurityFramework

/// Preferences pane for web search providers.
///
/// SerpAPI is the recommended paid provider and has its own pane; the
/// Keychain-backed keys for Google Programmable Search, Bing Web Search and
/// Keenable are configured here. Each key also falls back to its environment
/// variable for setups made before this pane existed.
struct WebSearchPreferencesPane: View {
    /// Switches the sidebar to the SerpAPI pane.
    let openSerpAPI: () -> Void

    @AppStorage("serpAPIEnabled") private var serpAPIEnabled: Bool = false
    @State private var serpAPIKeyStored = false

    @State private var googleAPIKey = ""
    @State private var googleEngineID = ""
    @State private var bingAPIKey = ""
    @State private var keenableAPIKey = ""

    var body: some View {
        Form {
            serpAPISection
            googleSection
            bingSection
            keenableSection
            notesSection
        }
        .formStyle(.grouped)
        .frame(maxWidth: 640)
        .onAppear(perform: loadStoredValues)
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

                Text("SerpAPI is the recommended keyed search provider. When it is enabled, web_search and research use it first. It is also the replacement path for the Google Custom Search JSON API, which shuts down on 1 January 2027.")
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
                    text: $googleAPIKey
                )
                SearchCredentialField(
                    credential: .googleSearchEngineID,
                    placeholder: "Programmable Search engine ID",
                    text: $googleEngineID
                )
                Text("Google closed the Custom Search JSON API to new customers; existing keys stop working on 1 January 2027. SerpAPI (above) or Bing are the replacement paths.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Link("Get a Google API key and search engine ID",
                     destination: URL(string: "https://programmablesearchengine.google.com/")!)
                    .font(.caption)
            }
            .padding(.vertical, 4)
        }
    }

    private var bingSection: some View {
        Section(header: Text("Bing Web Search")) {
            VStack(alignment: .leading, spacing: 8) {
                SearchCredentialField(
                    credential: .bingAPIKey,
                    placeholder: "Bing Search subscription key",
                    text: $bingAPIKey
                )
                Link("Get a Bing Search key",
                     destination: URL(string: "https://portal.azure.com/#create/microsoft.bingsearch")!)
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
                    text: $keenableAPIKey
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

    private func loadStoredValues() {
        serpAPIKeyStored = CredentialStore.storedSerpAPIKeySynchronously() != nil
        googleAPIKey = SearchCredential.googleAPIKey.storedValue() ?? ""
        googleEngineID = SearchCredential.googleSearchEngineID.storedValue() ?? ""
        bingAPIKey = SearchCredential.bingAPIKey.storedValue() ?? ""
        keenableAPIKey = SearchCredential.keenableAPIKey.storedValue() ?? ""
    }
}

/// One Keychain-backed search credential field. Saves on change, and says so
/// when the environment variable is supplying the value instead.
private struct SearchCredentialField: View {
    let credential: SearchCredential
    let placeholder: String
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(credential.displayName)
                    .frame(width: 170, alignment: .leading)

                SecureField(placeholder, text: $text)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: text) { _, newValue in
                        /// Store in the Keychain (CredentialStore); an empty value clears it.
                        Task {
                            try? await credential.set(newValue)
                        }
                    }
            }

            if hasEnvironmentValue {
                Text("An environment variable (\(credential.environmentVariable)) also supplies this value. The key stored here takes precedence.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .padding(.leading, 178)
            }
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
