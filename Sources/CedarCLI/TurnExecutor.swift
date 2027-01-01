import Foundation
import MLXLMCommon
import ModelCraftKit
import class ModelCraftKit.Message
import class ModelCraftKit.Thread

enum LiveCommandAction {
    case handled
    case interruptAndRun(String)
    case runAfterTurn(String)
}

struct TurnOutcome {
    let leftoverDraft: (text: String, attachments: [PastedAttachment])
    let pendingCommands: [String]
}

@MainActor
final class TurnExecutor {
    let threadService: ThreadService
    let workingDirectory: URL

    private var activePatchArgument: String?
    private var interactionTask: Task<Void, Never>?

    init(
        permissionLevel: PermissionLevel,
        workingDirectory: URL
    ) {
        self.threadService = ThreadService(isUnattended: false)
        self.threadService.permissionModeOverride = permissionLevel.kitMode
        self.workingDirectory = workingDirectory
    }

    var permissionLevel: PermissionLevel {
        get { PermissionLevel(kitMode: threadService.permissionModeOverride ?? .auto) }
        set { threadService.permissionModeOverride = newValue.kitMode }
    }

    var additionalWorkingDirectories: [URL] {
        threadService.additionalWorkingDirectories
    }

    func execute(
        model: LocalModel,
        thread: Thread,
        prompt: String,
        attachments: [URL] = [],
        sttService: STTService? = nil,
        voiceMode: VoiceInputMode = .hold,
        modelProvider: (@MainActor () -> LocalModel?)? = nil,
        statusLineProvider: (@MainActor () -> String)? = nil,
        popupProvider: (@MainActor (_ text: String, _ cursor: Int) -> ComposerPopup?)? = nil,
        onCyclePermission: (@MainActor () -> Void)? = nil,
        onRecordHistory: (@MainActor (_ text: String) -> Void)? = nil,
        onLiveCommand: (@MainActor (_ command: String, _ dock: LiveTurnComposer) async -> LiveCommandAction)? = nil
    ) async throws -> TurnOutcome {
        let message = Message(role: .user, content: prompt)
        if !attachments.isEmpty {
            message.addFiles(attachments)
        }
        return try await run(
            model: model,
            thread: thread,
            initialMessage: message,
            sttService: sttService,
            voiceMode: voiceMode,
            modelProvider: modelProvider,
            statusLineProvider: statusLineProvider,
            popupProvider: popupProvider,
            onCyclePermission: onCyclePermission,
            onRecordHistory: onRecordHistory,
            onLiveCommand: onLiveCommand
        )
    }

    private func run(
        model: LocalModel,
        thread: Thread,
        initialMessage: Message,
        sttService: STTService?,
        voiceMode: VoiceInputMode,
        modelProvider: (@MainActor () -> LocalModel?)?,
        statusLineProvider: (@MainActor () -> String)?,
        popupProvider: (@MainActor (_ text: String, _ cursor: Int) -> ComposerPopup?)?,
        onCyclePermission: (@MainActor () -> Void)?,
        onRecordHistory: (@MainActor (_ text: String) -> Void)?,
        onLiveCommand: (@MainActor (_ command: String, _ dock: LiveTurnComposer) async -> LiveCommandAction)?
    ) async throws -> TurnOutcome {
        let renderer = TerminalRenderer()
        renderer.resetTurnState()

        var interruptedByUser = false
        var interruptedForCommand: String? = nil
        var deferredCommands: [String] = []
        var liveTasks: [UUID: Task<Void, Never>] = [:]
        var activeDock: LiveTurnComposer? = nil

        func runLive(_ operation: @escaping @MainActor () async -> Void) {
            let id = UUID()
            liveTasks[id] = Task { @MainActor in
                defer { liveTasks[id] = nil }
                guard !interruptedByUser else { return }
                await operation()
            }
        }

        func triggerInterrupt(forCommand command: String? = nil) {
            interruptedByUser = true
            if let command {
                interruptedForCommand = command
                deferredCommands = [command]
            } else {
                interruptedForCommand = nil
                deferredCommands.removeAll()
            }
            activeDock?.markStopping()
            interactionTask?.cancel()
            for task in liveTasks.values {
                task.cancel()
            }
            liveTasks.removeAll()
            Task { @MainActor in
                await threadService.stopGenerating(thread: thread)
            }
        }

        let dock: LiveTurnComposer?
        if let statusLineProvider {
            let onCommandHandler: (@MainActor (_ command: String, _ dock: LiveTurnComposer) -> Void)?
            if let handler = onLiveCommand {
                onCommandHandler = { @MainActor rawCommand, composer in
                    onRecordHistory?(rawCommand)
                    runLive {
                        let action = await handler(rawCommand, composer)
                        switch action {
                        case .handled:
                            break
                        case .interruptAndRun(let cmd):
                            triggerInterrupt(forCommand: cmd)
                        case .runAfterTurn(let cmd):
                            if !interruptedByUser {
                                deferredCommands.append(cmd)
                            }
                        }
                    }
                }
            } else {
                onCommandHandler = nil
            }

            let composer = LiveTurnComposer(
                placeholder: "Ask Anything.",
                sttService: sttService,
                voiceMode: voiceMode,
                statusLineProvider: statusLineProvider,
                popupProvider: popupProvider,
                onSendMessage: { rawText, pastedAttachments, composer in
                    onRecordHistory?(rawText)
                    runLive {
                        let (prompt, _) = CLIRuntime.resolveSkillMentions(from: rawText)
                        let message = Message(role: .user, content: prompt)
                        message.addFiles(pastedAttachments.map(\.url))
                        renderer.handleAssistantFinished()
                        renderer.resetTurnState()
                        composer.appendOutput("\n \(ANSI.rgb("›", 235, 72, 42, bold: true)) \(ANSI.bold(rawText))\n")
                        do {
                            try await self.threadService.sendMessage(
                                model: modelProvider?() ?? model, thread: thread, message: message)
                        } catch is CancellationError {
                        } catch {
                            composer.showOperationNotice(error.localizedDescription, isError: true)
                        }
                    }
                },
                onCommand: onCommandHandler,
                onCyclePermission: {
                    onCyclePermission?()
                },
                onInterrupt: {
                    triggerInterrupt()
                }
            )
            composer.start()
            if composer.isActive {
                dock = composer
                activeDock = composer
                renderer.outputHandler = { chunk in
                    composer.appendOutput(chunk)
                }
                renderer.statusHandler = { status in
                    composer.setStatus(status)
                }
            } else {
                dock = nil
            }
        } else {
            dock = nil
        }

        threadService.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .assistantChunk(let chunk):
                renderer.handleAssistantChunk(chunk)
            case .assistantFinished:
                renderer.handleAssistantFinished()
            case .toolStarted(let call):
                if call.function.name == ToolNames.applyPatch {
                    self.activePatchArgument = call.function.arguments["patch"]?.stringValue
                } else {
                    self.activePatchArgument = nil
                }
                renderer.handleToolStarted(call)
            case .toolProgress(_, let description):
                renderer.handleToolProgress(description: description)
            case .toolFinished(let call, let result):
                self.activePatchArgument = nil
                renderer.handleToolFinished(call, result: result)
            case .contextCompacting(let isCompacting):
                renderer.handleCompacting(isCompacting)
            case .tokenCountUpdated:
                dock?.refreshDock()
            }
        }

        threadService.interactionCoordinator.onPendingInteraction = { [weak self] interaction in
            guard let self else { return }
            self.interactionTask?.cancel()
            let patch = self.activePatchArgument
            let cwd = self.workingDirectory
            self.interactionTask = Task { @MainActor in
                let coordinator = self.threadService.interactionCoordinator
                let runInteraction: @MainActor () async -> Void = {
                    guard !Task.isCancelled, !interruptedByUser,
                          coordinator.pendingInteraction?.id == interaction.id else { return }
                    switch interaction {
                    case .approval(let pending):
                        let decision = await InteractivePrompt.askApproval(
                            pending.request,
                            rawPatch: pending.request.toolName == ToolNames.applyPatch ? patch : nil
                        )
                        guard !Task.isCancelled, coordinator.pendingInteraction?.id == interaction.id else { return }
                        coordinator.resolveApproval(decision)

                    case .userInput(let pending):
                        let answers = await InteractivePrompt.askUserInput(
                            pending.request,
                            workingDirectory: cwd
                        )
                        guard !Task.isCancelled, coordinator.pendingInteraction?.id == interaction.id else { return }
                        coordinator.submitUserInput(answers)
                    }
                }
                if let dock {
                    await dock.withSuspendedTTY(runInteraction)
                } else {
                    await runInteraction()
                }
            }
        }

        defer {
            activeDock = nil
            renderer.outputHandler = nil
            renderer.statusHandler = nil
            interactionTask?.cancel()
            interactionTask = nil
            for task in liveTasks.values {
                task.cancel()
            }
            liveTasks.removeAll()
            threadService.onEvent = nil
            threadService.interactionCoordinator.onPendingInteraction = nil
        }

        do {
            try await CLIRuntime.withSIGINT(onInterrupt: {
                triggerInterrupt()
            }) {
                try await self.threadService.sendMessage(
                    model: model,
                    thread: thread,
                    message: initialMessage
                )
                renderer.handleAssistantFinished()
                // A submit at the end of a reply can already own the next turn.
                while !interruptedByUser, let task = liveTasks.values.first {
                    await task.value
                }
            }
            renderer.handleAssistantFinished()
            let draft = await dock?.stop() ?? ("", [])
            return TurnOutcome(leftoverDraft: draft, pendingCommands: deferredCommands)
        } catch where interruptedByUser {
            renderer.handleAssistantFinished()
            let draft = await dock?.stop() ?? ("", [])
            if interruptedForCommand == nil {
                let notice = "\n\(ANSI.yellow("Interrupted."))\n"
                if let data = notice.data(using: .utf8) {
                    FileHandle.standardError.write(data)
                }
            }
            return TurnOutcome(leftoverDraft: draft, pendingCommands: deferredCommands)
        } catch {
            renderer.handleAssistantFinished()
            _ = await dock?.stop()
            throw error
        }
    }
}
