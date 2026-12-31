// SPDX-License-Identifier: GPL-3.0-only
// SPDX-FileCopyrightText: Copyright (c) 2026 Andrew Wyatt (Fewtarius)

import Foundation
import Logging
import ConversationEngine
import MCPFramework
import ConfigurationSystem
import SecurityFramework

/// Shared request preparation for callLLM and callLLMStreaming.
///
/// Phase 5 of the context management refactor extracted the request-prep
/// pipeline that was duplicated between the non-streaming and streaming paths.
/// Both paths built the same system prompt, dynamic context, Claude pinned-message
/// userContext, automatic context retrieval, reminders, custom instructions, and
/// KV-cache dynamic context. Same logic, copy-pasted. When one path diverged from
/// the other (e.g. the tool_calls persistence bug fixed in 0201306), it diverged
/// silently and only one path picked up the fix.
///
/// All extractors below are stateless and operate on the messages array in-place
/// (with return value for callers that want the side-effects captured). Every
/// helper accepts the conversation + model + samConfig so future fixes apply to
/// both paths automatically.

extension AgentOrchestrator {

    // MARK: - System prompt

    /// Build the static system prompt and the dynamic per-turn context block.
    ///
    /// The static system prompt is byte-identical across turns (for KV cache
    /// stability): user-configured prompt, sanitized for invisible
    /// character injection vectors.
    ///
    /// The dynamic context is NOT byte-identical (changes per turn: working dir,
    /// session title, LTM entries). It is meant to be appended to the last user
    /// message inside `<userContext>...</userContext>` tags so the system message
    /// prefix stays static.
    func buildSystemPromptAndDynamicContext(
        conversation: ConversationModel,
        conversationId: UUID,
        model: String,
        samConfig: SAMConfig?,
        loggerPrefix: String
    ) async -> (systemPrompt: String, dynamicContext: String) {
        let defaultPromptId = await MainActor.run {
            SystemPromptManager.shared.selectedConfigurationId
        }
        let promptId = conversation.settings.selectedSystemPromptId ?? defaultPromptId
        logger.debug("\(loggerPrefix): promptId=\(promptId?.uuidString ?? "nil"), toolsEnabled=\(samConfig?.mcpToolsEnabled ?? true)")

        let toolsEnabled = samConfig?.mcpToolsEnabled ?? true
        /// Workflow Mode is per-conversation. If the user toggled it on in
        /// the chat toolbar, propagate it to the prompt generator so the
        /// Workflow Mode component is included. Without this the toggle
        /// does nothing - the orchestration loop has its own state machine
        /// for iterations, but the prompt-side Workflow Mode component
        /// was previously orphaned.
        let workflowModeEnabled = conversation.settings.enableWorkflowMode
        var userSystemPrompt = await MainActor.run {
            SystemPromptManager.shared.generateSystemPrompt(
                for: promptId,
                toolsEnabled: toolsEnabled,
                workflowModeEnabled: workflowModeEnabled,
                model: model
            )
        }

        // SECURITY: Strip invisible Unicode used for prompt injection vectors.
        userSystemPrompt = SecurityPipeline.sanitizeInputNonNil(userSystemPrompt)

        /// The per-request user context (date/time, user, language, location,
        /// coordinates). Rendered here from a minute-stable builder rather than
        /// stored inside the user message: the stored history stays the raw user
        /// text, so the prefix a provider cached on the previous turn is replayed
        /// byte-for-byte (CLIO's user_context model).
        let userContext = SystemPromptConfiguration.buildUserContextBlock(
            conversationId: nil,
            location: LocationManager.shared.getEffectiveLocation()
        )

        var dynamicContext = userContext + "\n\nCONVERSATION_ID: \(conversationId.uuidString)"

        /// v31: the "## Available Tools" listing is no longer injected. The tools[]
        /// array sent with every request already carries each tool's name and
        /// description; a second hand-curated listing duplicated it, changed the
        /// dynamic block every time the tool set changed, and cost ~290 tokens per
        /// turn (plus a per-turn prefix churn source).

        if toolsEnabled {
            let effectiveWorkingDir = conversationManager.getEffectiveWorkingDirectory(for: conversation)
            dynamicContext += """


            # WORKING DIRECTORY CONTEXT

            Your current working directory is: `\(effectiveWorkingDir)`

            All file operations will execute relative to this directory by default.
            You do not need to run 'pwd' or ask about the starting directory - this IS your working directory.
            """
        }

        if conversation.settings.useSharedData,
           let topicId = conversation.settings.sharedTopicId,
           let topicName = conversation.settings.sharedTopicName {
            dynamicContext += """


            # SHARED TOPIC CONTEXT

            You are working within the shared topic: "\(topicName)"
            Topic ID: \(topicId.uuidString)

            **IMPORTANT: You already have access to data from this topic.** Context from other conversations
            in the "\(topicName)" topic is automatically retrieved and injected into your context on every request.
            Look for the "SHARED TOPIC CONVERSATION HISTORY" and "HIGH IMPORTANCE MESSAGES" sections in your
            system context - these contain real data from the topic that you should use to answer questions.

            This conversation shares memory and working files with other conversations in this topic.
            When answering questions, ALWAYS check the injected topic context first before claiming you
            don't have information. The data is already in your context.

            If you need MORE context beyond what was auto-injected, use the `recall_history` tool with:
            - topic_id: "\(topicId.uuidString)" to search across ALL conversations in this topic
            - Or omit topic_id to search only this conversation's archived history
            """
            logger.debug("\(loggerPrefix): Injected shared topic context for '\(topicName)'")
        }

        // LTM is gated to shared-topic conversations only.
        let hasSharedTopic = conversation.settings.useSharedData
            && conversation.settings.sharedTopicId != nil
            && conversation.settings.sharedTopicName != nil
        if hasSharedTopic,
           let sharedTopicId = conversation.settings.sharedTopicId,
           let sharedTopicName = conversation.settings.sharedTopicName {
            let ltmPath = LongTermMemory.resolveFilePath(
                conversationId: conversationId,
                sharedTopicId: sharedTopicId,
                sharedTopicName: sharedTopicName,
                useSharedData: conversation.settings.useSharedData
            )
            let ltm = LongTermMemory.load(from: ltmPath)
            if ltm.totalEntries > 0 {
                let ltmBlock = ltm.formatForSystemPrompt()
                if !ltmBlock.isEmpty {
                    dynamicContext += "\n\n" + ltmBlock
                    logger.info("\(loggerPrefix): Injected shared-topic LTM (\(ltm.totalEntries) entries)")
                }
            }
        }

        // Session naming - only present on first turn.
        if conversation.title.hasPrefix("New Conversation") {
            dynamicContext += """


            ## Session Title [MANDATORY]

            This conversation has no title. You MUST include this marker as the LAST line of your FIRST response:

            <!--session:{"title":"Your 3-6 Word Title"}-->

            Requirements:
            - 3-6 words, title case, specific to the topic
            - LAST line of response, on its own line
            - First response ONLY, never repeat
            - Example: <!--session:{"title":"Fix Authentication Token Bug"}-->
            """
            logger.debug("\(loggerPrefix): Injected session naming instruction")
        }

        return (userSystemPrompt, dynamicContext)
    }

    // MARK: - Claude pinned-message userContext

    /// Claude models lose pinned-message context between turns (they don't carry
    /// over conversation history the way OpenAI does via statefulMarker). Per the
    /// Claude Messages API guidance, re-extract `<userContext>` blocks from ALL
    /// pinned messages on every request and inject them as a system message.
    func appendClaudePinnedUserContext(
        to messages: inout [OpenAIChatMessage],
        conversation: ConversationModel,
        model: String,
        loggerPrefix: String
    ) {
        guard model.lowercased().contains("claude") else { return }

        var extractedContexts: [String] = []
        for pinnedMessage in conversation.messages where pinnedMessage.isPinned {
            let content = pinnedMessage.content
            if let userContextStart = content.range(of: "\n\n<userContext>\n"),
               let userContextEnd = content.range(of: "\n</userContext>", range: userContextStart.upperBound..<content.endIndex) {
                let userContextContent = String(content[userContextStart.upperBound..<userContextEnd.lowerBound])
                extractedContexts.append(userContextContent)
            }
        }

        guard !extractedContexts.isEmpty else { return }

        let claudeContextMessage = """
        ## User Context (Persistent)

        This context was provided in pinned messages and applies to all turns of this conversation:

        \(extractedContexts.joined(separator: "\n\n---\n\n"))
        """

        messages.append(OpenAIChatMessage(role: "system", content: claudeContextMessage))
        logger.info("CLAUDE_CONTEXT: Injected userContext from \(extractedContexts.count) pinned message(s) (\(claudeContextMessage.count) chars)")
    }

    // MARK: - Automatic context retrieval

    /// The index of the last user message that is the user's own text.
    ///
    /// Ephemeral `<system-reminder>` messages (continuation nudges, todo
    /// guards, memory reminders) are appended to the tail every iteration.
    /// Injecting the dynamic context into one of those instead of the user's
    /// message moves the block between iterations, which invalidates the
    /// provider's cached prompt prefix - every iteration then re-prefills the
    /// whole request. The user's own message is the same object every
    /// iteration, so the block stays where it was last sent.
    func lastUserContentIndex(in messages: [OpenAIChatMessage]) -> Int? {
        let contentIndex = messages.lastIndex { msg in
            guard msg.role == "user" else { return false }
            return !(msg.content ?? "").hasPrefix("<system-reminder>")
        }
        /// Degenerate case: only reminders present. Fall back to the last user message.
        return contentIndex ?? messages.lastIndex(where: { $0.role == "user" })
    }

    /// Run the semantic-search based context retrieval (pinned + relevant memories).
    ///
    /// Returns the retrieved text instead of appending it, so callers can place
    /// it at the tail of the request (with the other per-iteration reminders).
    /// A system message inserted after the system prompt changes the prefix on
    /// every iteration that produces retrieval, which costs a full re-prefill;
    /// an appended reminder only churns the tail. The retrievedMessageIds inout
    /// parameter is updated to prevent the same message from being re-injected
    /// on subsequent iterations.
    func retrieveContextForPrompt(
        conversation: ConversationModel,
        currentUserMessage: String,
        iteration: Int,
        retrievedMessageIds: inout Set<UUID>,
        caller: String,
        loggerPrefix: String,
        sentContents: Set<String> = []
    ) async -> String? {
        let retrievedContext = await retrieveRelevantContext(
            conversation: conversation,
            currentUserMessage: currentUserMessage,
            iteration: iteration,
            caller: caller,
            retrievedMessageIds: &retrievedMessageIds,
            sentContents: sentContents
        )
        if let retrievedContext {
            logger.debug("\(loggerPrefix): Retrieved automatic context (\(retrievedContext.count) chars) for tail injection")
        }
        return retrievedContext
    }

    // MARK: - Reminders

    /// Inject document-import and memory reminders as system messages (VS Code
    /// Copilot pattern: high salience reminders visible to the model).
    ///
    /// Todo reminders are handled separately by the caller because the streaming
    /// path injects them at the END of messages (different position) while the
    /// non-streaming path injects them BEFORE the user message.
    func appendImportAndMemoryReminders(
        to messages: inout [OpenAIChatMessage],
        conversation: ConversationModel,
        model: String,
        loggerPrefix: String
    ) {
        if DocumentImportReminderInjector.shared.shouldInjectReminder(conversationId: conversation.id) {
            if let docReminder = DocumentImportReminderInjector.shared.formatDocumentReminder(conversationId: conversation.id) {
                messages.append(createSystemReminder(content: docReminder, model: model))
                logger.debug("\(loggerPrefix): Injected document import reminder (\(DocumentImportReminderInjector.shared.getImportedCount(for: conversation.id)) docs)")
            }
        }

        if MemoryReminderInjector.shared.shouldInjectReminder(conversationId: conversation.id) {
            if let memoryReminder = MemoryReminderInjector.shared.formatMemoryReminder(conversationId: conversation.id) {
                messages.append(createSystemReminder(content: memoryReminder, model: model))
                logger.debug("\(loggerPrefix): Injected memory reminder (\(MemoryReminderInjector.shared.getStoredCount(for: conversation.id)) memories)")
            }
        }
    }

    // MARK: - Custom instructions + dynamic context

    /// One-time persist custom instructions to conversation history (so the model
    /// retains context for its decisions even after the instruction is disabled)
    /// and inject them into the last user message for immediate salience.
    func injectCustomInstructions(
        into messages: inout [OpenAIChatMessage],
        conversation: ConversationModel,
        loggerPrefix: String
    ) {
        guard !conversation.enabledCustomInstructionIds.isEmpty else { return }
        let customInstructionText = CustomInstructionManager.shared.getInjectedText(
            for: conversation.id,
            enabledIds: conversation.enabledCustomInstructionIds
        )
        guard !customInstructionText.isEmpty else { return }

        // One-time persist (hidden from UI via isSystemGenerated).
        let alreadyPersisted = conversation.messages.contains { msg in
            msg.isFromUser && msg.content.contains(customInstructionText.prefix(100))
        }
        if !alreadyPersisted {
            let persistContent = "<userContext>\n\(customInstructionText)\n</userContext>"
            conversation.messageBus?.addUserMessage(
                content: persistContent,
                isPinned: true,
                isSystemGenerated: true
            )
            logger.info("\(loggerPrefix): Persisted custom instruction content as hidden message (\(customInstructionText.count) chars)")
        }

        // Ephemeral injection into last user message.
        if let lastUserIndex = lastUserContentIndex(in: messages) {
            let existingContent = messages[lastUserIndex].content ?? ""
            if !existingContent.contains(customInstructionText.prefix(100)) {
                let injectedContent = existingContent + "\n\n<userContext>\n\(customInstructionText)\n</userContext>"
                messages[lastUserIndex] = OpenAIChatMessage(role: "user", content: injectedContent)
                logger.info("\(loggerPrefix): Ephemeral custom instruction injection into last user message (\(customInstructionText.count) chars)")
            }
        }
    }

    /// KV cache optimization: inject per-turn dynamic context into the last user
    /// message inside `<userContext>` tags. Keeps the system prompt byte-identical
    /// across turns (enabling cache reuse) while still giving the model access
    /// to changing context like working directory and LTM entries.
    func injectDynamicContextIntoLastUserMessage(
        into messages: inout [OpenAIChatMessage],
        dynamicContext: String,
        loggerPrefix: String
    ) {
        guard !dynamicContext.isEmpty else { return }
        guard let lastUserIndex = lastUserContentIndex(in: messages) else {
            logger.warning("\(loggerPrefix): No user message found for dynamic context injection")
            return
        }
        let existingContent = messages[lastUserIndex].content ?? ""
        let injectedContent = existingContent + "\n\n<userContext>\n\(dynamicContext)\n</userContext>"
        messages[lastUserIndex] = OpenAIChatMessage(role: "user", content: injectedContent)
        logger.debug("\(loggerPrefix): Injected dynamic context (\(dynamicContext.count) chars) into last user message for KV cache stability")
    }

    // MARK: - Context validation + archiving

    /// Run MessageValidator's budget walk + thread_summary compression and archive
    /// dropped messages for later recall. Returns the validated/truncated messages.
    func validateAndArchiveContext(
        messages: [OpenAIChatMessage],
        conversationId: UUID,
        model: String,
        loggerPrefix: String,
        contextWindowOverride: Int? = nil
    ) async -> [OpenAIChatMessage] {
        // Resolve model capabilities + learn ratio/drift for accurate budgeting.
        // Ported from CLIO: uses compute_prompt_budget (ctx - output_reserve - buffer)
        // with tool-calling output reserve optimization (caps at 8K when tools active).
        var caps = await tokenCounter.resolveCapabilities(model: model)

        /// The Context slider is a cap on the window, not a claim about what the
        /// model can hold: honour it only when it is smaller than what the provider
        /// reports. It was a display-only value before - the slider moved, the trim
        /// budget never saw it.
        if let override = contextWindowOverride, override >= ModelDefaults.minimumContextWindow,
           override < caps.contextWindow {
            logger.info("\(loggerPrefix): Using user context cap \(override) tokens instead of model's \(caps.contextWindow)")
            caps = ContextCapabilities(
                contextWindow: override,
                maxOutputTokens: caps.maxOutputTokens,
                supportsTools: caps.supportsTools
            )
        }
        let tokenRatio = tokenCounter.learnedRatio
        // Use forcedTrimThreshold if set (reactive trim on 400), otherwise drift-aware.
        let driftThreshold: Int?
        if let forced = forcedTrimThreshold {
            driftThreshold = forced
        } else {
            driftThreshold = await tokenCounter.getDriftAwareThreshold(model: model)
        }

        let config = TrimConfig(
            caps: caps,
            tools: nil,
            toolTokens: 0,
            tokenRatio: tokenRatio,
            trimThreshold: driftThreshold
        )

        logger.debug("\(loggerPrefix): Budget = \(config.effectiveBudget) tokens (ctx=\(caps.contextWindow), maxOut=\(caps.maxOutputTokens), ratio=\(tokenRatio))")

        // Durable session thread: store every message before projection/trimming
        // so the original task can be recovered across multiple trim cycles.
        // Ported from CLIO's YaRM $self->{threads} append.
        let turnNumber = messages.filter { $0.role == "user" }.count
        // Convert to EnhancedMessage for the durable thread (avoid importing
        // OpenAIChatMessage into ConversationEngine which would create a
        // circular dependency). Skip system messages — they're regenerated
        // each turn and aren't part of the durable user/assistant/tool history.
        let enhancedForThread = messages.compactMap { msg -> EnhancedMessage? in
            guard msg.role != "system" else { return nil }
            guard let content = msg.content, !content.isEmpty else { return nil }
            return EnhancedMessage(content: content, isFromUser: msg.role == "user")
        }
        Task { [conversationManager, logger] in
            do {
                try await conversationManager.contextArchiveManager.storeDurableThread(
                    messages: enhancedForThread,
                    conversationId: conversationId,
                    turnNumber: turnNumber
                )
            } catch {
                logger.warning("\(loggerPrefix): Failed to store durable thread: \(error)")
            }
        }

        // Only project when the conversation actually pressures the budget.
        // With headroom, skip the recent-N window entirely: MessageValidator's
        // byte-stability fast path then returns the original array refs and
        // provider KV caches stay warm. Unsloth semantics: compact at 75%,
        // not every turn.
        let preProjectionTokens = MessageValidator.estimateTokens(messages, tokenRatio: tokenRatio)
        var projectedMessages: [OpenAIChatMessage]
        if preProjectionTokens > config.effectiveBudget {
            // Turn-based projection: split into turns, keep recent N, compress
            // older turns into a thread_summary. Reduces message count before
            // the budget walk for better cache stability and faster processing.
            // Ported from CLIO's build_projection.
            let projection = ProjectionBuilder.project(
                messages: messages,
                caps: caps,
                tokenRatio: tokenRatio,
                conversationId: conversationId,
                budgetTokens: config.effectiveBudget
            )
            projectedMessages = projection.messages

            // ALWAYS append the current user message as the last message.
            // selectTurns returns it separately (currentTurn) so it's never compressed
            // or dropped by the projection/compression layer. This ensures the model
            // always sees the user's latest input — without this, the model receives
            // the same context every turn and produces the same response repeatedly.
            if let currentTurn = projection.currentTurn {
                projectedMessages.append(contentsOf: currentTurn)
            }

            // Fold the projection's compressed summary into the last user message
            // for ALL providers (CLIO parity). The folded summary lives in the
            // final message of the array, so the cache-stable prefix extends
            // through [system prompt, recent turns] and every byte that changes
            // between turns is in the last message. A standalone summary system
            // message instead stops the provider prefix cache at its position -
            // and on MiniMax, buildMiniMaxMessages consolidates system messages
            // into the front prompt, rewriting the most cache-critical bytes on
            // every trim cycle. Local-inference providers additionally reject
            // mid-conversation role=system outright (Jinja chat templates).
            if let summary = projection.compressedSummary {
                // Single-artifact invariant: the regenerated summary carries prior
                // state, so any surviving summary artifacts are redundant.
                projectedMessages = MessageValidator.removeExistingThreadSummaries(projectedMessages)
                if let lastUserIdx = projectedMessages.lastIndex(where: { $0.role == "user" }) {
                    let existing = projectedMessages[lastUserIdx].content ?? ""
                    projectedMessages[lastUserIdx] = OpenAIChatMessage(
                        role: "user",
                        content: (summary.content ?? "") + "\n\n" + existing
                    )
                    logger.debug("\(loggerPrefix): Folded projection summary into last user message")
                } else {
                    projectedMessages.append(summary)
                    logger.debug("\(loggerPrefix): No user message for projection summary - appended as system message")
                }
            }
        } else {
            projectedMessages = messages
        }

        let projectedMessagesForTrim = ensureMessageAlternation(projectedMessages)
        if projectedMessagesForTrim.count != projectedMessages.count {
            logger.debug("\(loggerPrefix): ensureMessageAlternation changed message count: \(projectedMessages.count) -> \(projectedMessagesForTrim.count)")
        }
        projectedMessages = projectedMessagesForTrim

       let truncationResult = MessageValidator.validateAndTruncateWithDropped(
           messages: projectedMessages,
           config: config
       )

        if truncationResult.wasTrimmed {
            logger.info("\(loggerPrefix): Context trimmed \(messages.count) -> \(truncationResult.messages.count) messages (\(truncationResult.droppedMessages.count) dropped by budget walk)")

            if !truncationResult.droppedMessages.isEmpty {
                Task { [conversationManager, logger] in
                    do {
                        let droppedAsEnhanced = truncationResult.droppedMessages.compactMap { msg -> EnhancedMessage? in
                            guard let content = msg.content, !content.isEmpty else { return nil }
                            return EnhancedMessage(
                                content: content,
                                isFromUser: msg.role == "user"
                            )
                        }
                        if !droppedAsEnhanced.isEmpty {
                            _ = try await conversationManager.contextArchiveManager.archiveMessages(
                                droppedAsEnhanced,
                                conversationId: conversationId,
                                reason: .conversationTrimmed
                            )
                            logger.debug("\(loggerPrefix): Archived \(droppedAsEnhanced.count) dropped messages for recall")
                        }
                    } catch {
                        logger.warning("\(loggerPrefix): Failed to archive dropped messages: \(error)")
                    }
                }
            }
        } else {
            logger.debug("\(loggerPrefix): Messages within budget, no trimming needed")
        }

        return truncationResult.messages
    }

    // MARK: - Request building

    /// Build the SAMConfig with isExternalAPICall flag, and the base
    /// OpenAIChatRequest (without tools - those get injected next).
    /// User-configured sampling parameters (temperature, topP) are wired through.
    func buildBaseRequest(
        messages: [OpenAIChatMessage],
        conversation: ConversationModel,
        conversationId: UUID,
        model: String,
        iteration: Int,
        samConfig: SAMConfig?,
        statefulMarker: String?,
        streaming: Bool
    ) -> OpenAIChatRequest {
        let effectiveMaxTokens = max(conversation.settings.maxTokens ?? 8192, ModelDefaults.minimumRequestedOutputTokens)

        /// Sampling parameters: the conversation's own values win. When the
        /// conversation is still on the app's generic defaults (temperature
        /// 0.7, top_p 1.0, no top_k/min_p) a model family that publishes its
        /// own recommended setup (Qwen: thinking 1.0/0.95/20, non-thinking
        /// 0.7/0.8/20) supplies them instead - the generic defaults actively
        /// degrade the reasoning of a hybrid thinking model.
        var samplingTemperature = conversation.settings.temperature
        var samplingTopP = conversation.settings.topP
        var samplingTopK = conversation.settings.topK
        var samplingMinP = conversation.settings.minP

        let onGenericDefaults = abs(samplingTemperature - 0.7) < 0.001
            && abs(samplingTopP - 1.0) < 0.001
            && samplingTopK == nil
            && samplingMinP == nil
        if onGenericDefaults {
            /// 1. The provider's own sampling defaults (set in the provider
            ///    sheet) - the way an aliased model, whose server-side name
            ///    hides its family, gets its recommended setup.
            let providerConfig = endpointManager.provider(forModel: model)?.config
            let providerSetsSampling = providerConfig.map {
                $0.temperature != nil || $0.topP != nil || $0.topK != nil || $0.minP != nil
            } ?? false
            if providerSetsSampling, let providerConfig {
                if let value = providerConfig.temperature { samplingTemperature = value }
                if let value = providerConfig.topP { samplingTopP = value }
                if let value = providerConfig.topK { samplingTopK = value }
                if let value = providerConfig.minP { samplingMinP = value }
                logger.debug("SAMPLING: using provider '\(providerConfig.providerId)' defaults: temperature=\(samplingTemperature), top_p=\(samplingTopP), top_k=\(samplingTopK.map(String.init) ?? "-"), min_p=\(samplingMinP.map { String($0) } ?? "-")")
            } else if let preset = ModelDefaults.samplingDefaults(forModel: model, thinking: conversation.settings.enableReasoning) {
                /// 2. The model family's published recommendations.
                samplingTemperature = preset.temperature
                samplingTopP = preset.topP
                samplingTopK = preset.topK
                samplingMinP = preset.minP
                logger.debug("SAMPLING: using \(ModelDefaults.bareModelName(model)) recommendations (thinking=\(conversation.settings.enableReasoning)): temperature=\(preset.temperature), top_p=\(preset.topP), top_k=\(preset.topK.map(String.init) ?? "-"), min_p=\(preset.minP.map { String($0) } ?? "-")")
            }
        }

        let enhancedSamConfig: SAMConfig?
        if let samConfig = samConfig {
            enhancedSamConfig = SAMConfig(
                sharedMemoryEnabled: samConfig.sharedMemoryEnabled,
                mcpToolsEnabled: samConfig.mcpToolsEnabled,
                memoryCollectionId: samConfig.memoryCollectionId,
                conversationTitle: samConfig.conversationTitle,
                maxIterations: samConfig.maxIterations,
                enableReasoning: samConfig.enableReasoning,
                workingDirectory: samConfig.workingDirectory,
                systemPromptId: samConfig.systemPromptId,
                isExternalAPICall: isExternalAPICall,
                thinking: samConfig.thinking
            )
        } else if isExternalAPICall {
            enhancedSamConfig = SAMConfig(isExternalAPICall: true)
        } else {
            enhancedSamConfig = nil
        }

        return OpenAIChatRequest(
            model: model,
            messages: messages,
            temperature: samplingTemperature,
            topP: samplingTopP,
            topK: samplingTopK,
            minP: samplingMinP,
            maxTokens: effectiveMaxTokens,
            stream: streaming,
            user: conversationId.uuidString,
            samConfig: enhancedSamConfig,
            sessionId: conversationId.uuidString,
            conversationId: conversationId.uuidString,
            statefulMarker: statefulMarker,
            iterationNumber: iteration
        )
    }

    /// Rebuild a request in the most conservative OpenAI-compatible shape.
    ///
    /// Strict providers (MiniMax, Moonshot) reject a request whose tool results
    /// are not immediately preceded by the assistant message that requested
    /// them, and reject tool calls whose arguments are not valid JSON. This
    /// shape keeps every tool result adjacent to its assistant, replaces
    /// unparsable arguments with an empty object, and drops the argument echo
    /// that some providers duplicate into the assistant content.
    func requestWithStrictToolShape(_ request: OpenAIChatRequest) -> OpenAIChatRequest {
        var messages = MessageValidator.enforceToolResultAdjacency(request.messages)

        messages = messages.map { message in
            guard message.role == "assistant",
                  let toolCalls = message.toolCalls,
                  !toolCalls.isEmpty else { return message }

            let sanitizedCalls: [OpenAIToolCall] = toolCalls.map { toolCall in
                let arguments = toolCall.function.arguments
                let isParsable = (try? JSONSerialization.jsonObject(
                    with: Data(arguments.utf8),
                    options: [.fragmentsAllowed]
                )) != nil
                return OpenAIToolCall(
                    id: toolCall.id,
                    type: toolCall.type,
                    function: OpenAIFunctionCall(
                        name: toolCall.function.name,
                        arguments: isParsable ? arguments : "{}"
                    ),
                    index: toolCall.index
                )
            }

            /// Some providers echo the tool call arguments into the assistant
            /// content. That text is the argument payload rather than a reply,
            /// so drop it when it is a JSON object.
            let content = message.content ?? ""
            let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
            let isArgumentEcho = trimmedContent.hasPrefix("{") && (try? JSONSerialization.jsonObject(
                with: Data(trimmedContent.utf8),
                options: [.fragmentsAllowed]
            )) != nil

            return OpenAIChatMessage(
                id: message.id,
                role: message.role,
                content: isArgumentEcho ? "" : content,
                toolCalls: sanitizedCalls,
                toolCallId: message.toolCallId,
                reasoningContent: message.reasoningContent
            )
        }

        return OpenAIChatRequest(
            model: request.model,
            messages: messages,
            temperature: request.temperature,
            topP: request.topP,
            topK: request.topK,
            minP: request.minP,
            maxTokens: request.maxTokens,
            stream: request.stream,
            tools: request.tools,
            user: request.user,
            samConfig: request.samConfig,
            contextId: request.contextId,
            enableMemory: request.enableMemory,
            sessionId: request.sessionId,
            conversationId: request.conversationId,
            statefulMarker: request.statefulMarker,
            iterationNumber: request.iterationNumber
        )
    }

    /// Inject MCP tools into the base request via SharedConversationService, then
    /// validate tool message pairs as a safety net.
    ///
    /// Note: ensureMessageAlternation is applied earlier in validateAndArchiveContext
    /// (before MessageValidator's byte-stability fast path) to preserve cache stability.
    func finalizeRequestWithToolsAndAlternation(
        baseRequest: OpenAIChatRequest,
        loggerPrefix: String,
        includeTools: Bool = true
    ) async -> OpenAIChatRequest {
        let requestWithTools = includeTools
            ? await conversationService.injectMCPToolsIntoRequest(baseRequest)
            : baseRequest

        // ensureMessageAlternation was already applied in validateAndArchiveContext
        // (before MessageValidator's byte-stability fast path), so we only need
        // validateToolMessagePairs here as a safety net for tool injection edge cases.
        var messages = requestWithTools.messages
        messages = MessageValidator.validateToolMessagePairs(messages)
        // Final gate before the request goes on the wire: guarantee each tool
        // result immediately follows the assistant message whose tool_calls it
        // answers. Strict OpenAI-compatible providers (MiniMax, Moonshot) reject
        // the request outright otherwise.
        messages = MessageValidator.enforceToolResultAdjacency(messages)
        logger.debug("\(loggerPrefix): Applied tool pair validation (\(messages.count) messages)")

        return OpenAIChatRequest(
            model: requestWithTools.model,
            messages: messages,
            temperature: requestWithTools.temperature,
            topP: requestWithTools.topP,
            topK: requestWithTools.topK,
            minP: requestWithTools.minP,
            maxTokens: requestWithTools.maxTokens,
            stream: requestWithTools.stream,
            tools: requestWithTools.tools,
            user: requestWithTools.user,
            samConfig: requestWithTools.samConfig,
            contextId: requestWithTools.contextId,
            enableMemory: requestWithTools.enableMemory,
            sessionId: requestWithTools.sessionId,
            conversationId: requestWithTools.conversationId,
            statefulMarker: requestWithTools.statefulMarker,
            iterationNumber: requestWithTools.iterationNumber
        )
    }
}