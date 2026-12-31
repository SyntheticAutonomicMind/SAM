// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import SwiftUI
import ConfigurationSystem

/// Context-window usage, from the messages in the conversation.
///
/// A cheap estimate (about four characters per token over the visible
/// messages) - enough to answer "how full is the window" without running the
/// real tokenizer on every re-render.
struct ContextUsage: Equatable {
    let tokens: Int
    let window: Int

    /// 0...1
    var fraction: Double {
        guard window > 0 else { return 0 }
        return min(1.0, max(0.0, Double(tokens) / Double(window)))
    }

    var percent: Int { Int((fraction * 100).rounded()) }

    static func from(messages: [EnhancedMessage], window: Int) -> ContextUsage {
        var characters = 0
        for message in messages {
            characters += message.content.count
        }
        return ContextUsage(tokens: max(1, characters / 4), window: window)
    }

    static func format(_ count: Int) -> String {
        if count >= 1_000_000 {
            return String(format: "%.1fM", Double(count) / 1_000_000)
        }
        if count >= 1_000 {
            return String(format: "%.1fk", Double(count) / 1_000)
        }
        return "\(count)"
    }
}

/// Small ring + "used / window" readout shown beside the composer.
struct ContextUsageIndicator: View {
    let usage: ContextUsage

    private var color: Color {
        switch usage.fraction {
        case ..<0.5: return .secondary
        case ..<0.75: return .primary
        case ..<0.9: return .orange
        default: return .red
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            ZStack {
                Circle()
                    .stroke(Color.secondary.opacity(0.25), lineWidth: 2)
                Circle()
                    .trim(from: 0, to: usage.fraction)
                    .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 12, height: 12)

            Text("\(ContextUsage.format(usage.tokens)) / \(ContextUsage.format(usage.window))")
                .font(.system(.caption2, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
        .help("Context usage: \(usage.tokens) of \(usage.window) tokens (\(usage.percent)%)")
    }
}