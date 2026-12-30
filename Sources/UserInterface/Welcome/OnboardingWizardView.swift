// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import SwiftUI
import APIFramework
import ConfigurationSystem
import ConversationEngine
import Logging

private let logger = Logger(label: "com.sam.ui.onboarding")

/// Onboarding wizard for first-time setup when no models or providers are configured.
struct OnboardingWizardView: View {
    @Binding var isPresented: Bool
    @EnvironmentObject private var endpointManager: EndpointManager
    @EnvironmentObject private var conversationManager: ConversationManager
    @AppStorage("hasSeenWelcomeScreen") private var hasSeenWelcomeScreen: Bool = false
    
    @State private var selectedPath: OnboardingPath? = nil
    @State private var showingPreferences: Bool = false
    @State private var preferencesSection: PreferencesSection = .apiEndpoints
    init(isPresented: Binding<Bool>) {
        self._isPresented = isPresented
    }
    
    enum OnboardingPath {
        case cloudAI
        case localServer
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 32) {
                Spacer().frame(height: 40)
                
                /// Header
                headerSection
                
                /// Main content
                if selectedPath == nil {
                    pathSelectionSection
                } else if selectedPath == .cloudAI {
                    cloudAISection
                } else if selectedPath == .localServer {
                    localServerSection
                }
                
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 40)
        }
        .frame(minWidth: 800, minHeight: 600)
        .sheet(isPresented: $showingPreferences) {
            PreferencesView(selectedSection: preferencesSection)
                .environmentObject(endpointManager)
                .environmentObject(conversationManager)
                .frame(minWidth: 900, minHeight: 700)
        }
        .onChange(of: showingPreferences) { oldValue, newValue in
            /// When preferences sheet closes, check if configuration is now complete
            if oldValue == true && newValue == false {
                checkConfigurationAndClose()
            }
        }
    }
    
    // MARK: - Helper Functions
    
    /// Check if configuration is complete and close wizard if so
    private func checkConfigurationAndClose() {
        /// Check for configured providers
        let hasProviders = UserDefaults.standard.dictionaryRepresentation().keys.contains { key in
            key.starts(with: "provider_config_")
        }
        
        logger.info("Configuration check: hasProviders=\(hasProviders)")
        
        /// If a provider is configured, configuration is complete
        if hasProviders {
            logger.info("Configuration complete, closing onboarding wizard")
            hasSeenWelcomeScreen = true
            isPresented = false
        }
    }
    
    // MARK: - Header Section
    
    private var headerSection: some View {
        VStack(spacing: 12) {
            Text("Welcome to SAM")
                .font(.system(size: 42, weight: .bold))
            
            Text("Let's get you set up with an AI model")
                .font(.title3)
                .foregroundColor(.secondary)
        }
    }
    
    // MARK: - Path Selection Section
    
    private var pathSelectionSection: some View {
        VStack(spacing: 24) {
            Text("Choose Your Setup")
                .font(.title2)
                .fontWeight(.semibold)
            
            HStack(spacing: 32) {
                /// Cloud AI Option
                OnboardingPathCard(
                    icon: "cloud.fill",
                    title: "Use Cloud AI",
                    description: "Connect to services like OpenAI, Google Gemini, or GitHub Copilot",
                    benefits: [
                        "Most powerful models",
                        "Quick setup",
                        "No downloads required"
                    ],
                    isSelected: false
                ) {
                    withAnimation {
                        selectedPath = .cloudAI
                    }
                }
                
                /// Local Server Option
                OnboardingPathCard(
                    icon: "server.rack",
                    title: "Connect a Local Server",
                    description: "Point SAM at a model server on this Mac or your network",
                    benefits: [
                        "100% private & offline",
                        "No API costs",
                        "Your server, your model"
                    ],
                    isSelected: false
                ) {
                    withAnimation {
                        selectedPath = .localServer
                    }
                }
            }
        }
    }
    
    // MARK: - Cloud AI Section
    
    private var cloudAISection: some View {
        VStack(spacing: 24) {
            HStack {
                Button(action: { withAnimation { selectedPath = nil } }) {
                    Image(systemName: "chevron.left")
                    Text("Back")
                }
                .buttonStyle(.plain)
                
                Spacer()
            }
            
            VStack(spacing: 16) {
                Image(systemName: "cloud.fill")
                    .font(.system(size: 48))
                    .foregroundColor(.accentColor)
                
                Text("Cloud AI Providers")
                    .font(.title2)
                    .fontWeight(.semibold)
                
                Text("Choose a provider and configure your API access")
                    .foregroundColor(.secondary)
            }
            
            VStack(alignment: .leading, spacing: 16) {
                ProviderOptionRow(
                    name: "GitHub Copilot",
                    icon: "chevron.left.forwardslash.chevron.right",
                    difficulty: "Easiest",
                    difficultyColor: .green,
                    description: "Use your existing Copilot subscription"
                )
                
                ProviderOptionRow(
                    name: "OpenAI",
                    icon: "brain.head.profile",
                    difficulty: "Easy",
                    difficultyColor: .blue,
                    description: "Get a free trial API key from OpenAI"
                )
                
                ProviderOptionRow(
                    name: "Google (Gemini)",
                    icon: "sparkles",
                    difficulty: "Easy",
                    difficultyColor: .blue,
                    description: "Get an API key from Google AI Studio"
                )
            }
            .padding()
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
            .cornerRadius(12)
            
            Button(action: {
                preferencesSection = .apiEndpoints
                showingPreferences = true
            }) {
                Text("Configure Provider")
                    .font(.headline)
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color.accentColor)
                    .cornerRadius(10)
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: 600)
    }
    
    // MARK: - Local Server Section
    
    private var localServerSection: some View {
        VStack(spacing: 24) {
            HStack {
                Button(action: { withAnimation { selectedPath = nil } }) {
                    Image(systemName: "chevron.left")
                    Text("Back")
                }
                .buttonStyle(.plain)
                
                Spacer()
            }
            
            VStack(spacing: 16) {
                Image(systemName: "server.rack")
                    .font(.system(size: 48))
                    .foregroundColor(.accentColor)
                
                Text("Connect to a Local Server")
                    .font(.title2)
                    .fontWeight(.semibold)
                
                Text("Run the model in a server on this Mac or elsewhere on your network, and point SAM at it.")
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            
            VStack(alignment: .leading, spacing: 16) {
                Text("SAM is the client - the server hosts the model.")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                
                VStack(alignment: .leading, spacing: 10) {
                    FeatureBadge(icon: "checkmark.circle.fill", text: "llama-server (llama.cpp): add as Remote llama.cpp")
                    FeatureBadge(icon: "checkmark.circle.fill", text: "Ollama, LM Studio, vLLM: add as Custom")
                }
                
                Text("Give SAM the server's URL, for example http://localhost:8080/v1, and the model name the server lists.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding()
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
            .cornerRadius(12)
            
            Button(action: {
                preferencesSection = .apiEndpoints
                showingPreferences = true
            }) {
                Text("Add a Server")
                    .font(.headline)
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color.accentColor)
                    .cornerRadius(10)
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: 600)
    }
    
    // MARK: - Supporting Views
}

// MARK: - Supporting Views

struct OnboardingPathCard: View {
    let icon: String
    let title: String
    let description: String
    let benefits: [String]
    let isSelected: Bool
    let action: () -> Void
    
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 16) {
                Image(systemName: icon)
                    .font(.system(size: 40))
                    .foregroundColor(.accentColor)
                
                VStack(alignment: .leading, spacing: 8) {
                    Text(title)
                        .font(.title3)
                        .fontWeight(.semibold)
                        .foregroundColor(.primary)
                    
                    Text(description)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.leading)
                }
                
                Divider()
                
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(benefits, id: \.self) { benefit in
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.green)
                                .font(.caption)
                            
                            Text(benefit)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                
                Spacer()
                
                HStack {
                    Spacer()
                    
                    Text("Choose")
                        .font(.headline)
                        .foregroundColor(.white)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 8)
                        .background(Color.accentColor)
                        .cornerRadius(8)
                    
                    Spacer()
                }
            }
            .padding(24)
            .frame(width: 300, height: 350)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
            .cornerRadius(16)
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(Color.accentColor.opacity(isSelected ? 1.0 : 0.0), lineWidth: 2)
            )
        }
        .buttonStyle(.plain)
    }
}

struct ProviderOptionRow: View {
    let name: String
    let icon: String
    let difficulty: String
    let difficultyColor: Color
    let description: String
    
    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundColor(.accentColor)
                .frame(width: 40)
            
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(name)
                        .font(.subheadline)
                        .fontWeight(.semibold)
                    
                    Text(difficulty)
                        .font(.caption)
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(difficultyColor)
                        .cornerRadius(4)
                }
                
                Text(description)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            
            Spacer()
        }
        .padding(.vertical, 8)
    }
}

struct FeatureBadge: View {
    let icon: String
    let text: String
    
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundColor(.green)
                .font(.caption)
            
            Text(text)
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }
}

#Preview {
    let conversationManager = ConversationManager()
    let endpointManager = EndpointManager(conversationManager: conversationManager)
    
    return OnboardingWizardView(isPresented: .constant(true))
        .environmentObject(endpointManager)
        .environmentObject(conversationManager)
}
