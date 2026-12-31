// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import SwiftUI
import ConfigurationSystem

/// Edit a user message and re-run the turn from it.
///
/// The message's original text is pre-filled; Send replaces it and removes
/// everything that followed (those replies answered the old text), then streams
/// a new response.
struct EditMessageDialog: View {
    let message: EnhancedMessage
    let onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit Message")
                .font(.headline)

            TextEditor(text: $text)
                .font(.body)
                .frame(minWidth: 420, minHeight: 120, maxHeight: 260)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color(NSColor.separatorColor), lineWidth: 1)
                )

            Text("Sending replaces this message and regenerates the response.")
                .font(.caption)
                .foregroundColor(.secondary)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.escape)
                Button("Send") {
                    let newText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !newText.isEmpty else { return }
                    onSave(newText)
                    dismiss()
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .onAppear { text = message.content }
    }
}
