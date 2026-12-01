// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2025 Andrew Wyatt (Fewtarius)

/// WorkflowConfiguration.swift SAM Centralized workflow configuration constants Single source of truth for workflow parameters.

import Foundation

/// Centralized workflow configuration Consolidates previously scattered constants into single source of truth.
public struct WorkflowConfiguration {
    /// Default maximum iterations for autonomous workflow execution Can be customized by users in Preferences → General → Workflow Settings Range: 1-1000, Default: 300 Used by AgentOrchestrator and ChatWidget INCREASED from 100 to 300 (November 13, 2025) to support complex workflows: - SSH sessions + package installation + builds (llama.cpp install workflow) - Multi-step debugging and troubleshooting - Extended file editing and refactoring sessions.
    public static var defaultMaxIterations: Int {
        /// Read from UserDefaults if set, otherwise use hardcoded default.
        let stored = UserDefaults.standard.integer(forKey: "workflow.maxIterations")
        return stored > 0 ? stored : 300
    }

    /// Iteration threshold for user confirmation (80% of max) When iteration reaches this threshold, prompt user to continue or stop.
    public static var confirmationThreshold: Int {
        return Int(Double(defaultMaxIterations) * 0.8)
    }

    /// Hard ceiling on tool executions within a single user turn. Without it,
    /// a model that keeps issuing fresh-but-unproductive tool calls can spend
    /// the entire iteration allowance (300) before answering. Set high enough
    /// that legitimate long workflows (builds, multi-file refactors) never hit
    /// it; it exists to catch runaway research loops.
    public static var maxToolCallsPerTurn: Int {
        let stored = UserDefaults.standard.integer(forKey: "workflow.maxToolCallsPerTurn")
        return stored > 0 ? stored : 100
    }
}

/// Counts tool executions within one user turn and reports when the turn's
/// budget is spent. The orchestrator uses this to withdraw tools from the next
/// request, which forces a synthesized answer instead of another research round.
public struct ToolTurnBudget: Sendable {
    public let limit: Int
    public private(set) var used: Int

    public var isExhausted: Bool { used >= limit }
    public var remaining: Int { max(0, limit - used) }

    public init(limit: Int = WorkflowConfiguration.maxToolCallsPerTurn) {
        self.limit = limit
        self.used = 0
    }

    public mutating func record(calls: Int) {
        used += calls
    }
}
