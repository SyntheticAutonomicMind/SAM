// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

import SwiftUI
import AppKit
import ConversationEngine
import ConfigurationSystem
import Logging

extension ChatWidget {
    // MARK: - Chat Header

    /// One compact bar: sidebar toggle, title (with conversation menu), and
    /// the mini-prompts toggle. Diagnostics that used to live here (message
    /// count, the full conversation UUID, credits) moved into the "⋯" menu -
    /// they are useful, not chrome.
    var chatHeader: some View {
        HStack(spacing: 10) {
            Button(action: { NotificationCenter.default.post(name: .toggleSidebar, object: nil) }) {
                Image(systemName: "sidebar.left")
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .help("Toggle Sidebar (\\)")

            if let conversation = activeConversation {
                Text(conversation.title)
                    .font(.headline)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .contextMenu {
                        conversationHeaderContextMenu(conversation)
                    }

                /// Shared topic indicator with topic name
                if conversation.settings.useSharedData {
                    HStack(spacing: 4) {
                        Image(systemName: "link.circle.fill")
                            .foregroundColor(.mint)
                            .font(.caption)
                        Text(conversation.settings.sharedTopicName ?? "Shared")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }

                /// Active mini-prompts (when the panel is closed)
                if !showingCustomInstructions {
                    let enabled = CustomInstructionManager.shared.customInstructions
                        .filter { conversation.enabledCustomInstructionIds.contains($0.id) }
                        .sorted { $0.displayOrder < $1.displayOrder }
                    if !enabled.isEmpty {
                        let names = enabled.map { $0.name }.joined(separator: ", ")
                        Text(names.count > 60 ? String(names.prefix(60)) + "…" : names)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            Spacer()

            if let conversation = activeConversation {
                /// Conversation menu: everything the old second header line
                /// showed, plus the conversation actions.
                Menu {
                    Text("\(conversation.messages.count) messages")
                    Button("Copy Conversation ID") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(conversation.id.uuidString, forType: .string)
                    }
                    if selectedModel.starts(with: "github_copilot/"),
                       let quotaInfo = endpointManager.getGitHubCopilotQuotaInfo() {
                        if let creditsUsed = quotaInfo.creditsUsed, creditsUsed > 0 {
                            Text(String(format: "AI Credits used: %.2f", creditsUsed))
                        } else {
                            Text("AI Credits billing")
                        }
                    }
                    Divider()
                    conversationHeaderContextMenu(conversation)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundColor(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Conversation menu")
            }

            Button(action: {
                withAnimation { showingCustomInstructions.toggle() }
            }) {
                Image(systemName: "sidebar.right")
                    .foregroundColor(showingCustomInstructions ? .accentColor : .secondary)
            }
            .buttonStyle(.plain)
            .help("Mini-Prompts (⇧\\)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(NSColor.windowBackgroundColor))
        .overlay(
            Rectangle()
                .frame(height: 1)
                .foregroundColor(Color(NSColor.separatorColor)),
            alignment: .bottom
        )
    }
}