import Darwin
import Foundation
import ModelCraftKit
import class ModelCraftKit.Message
import class ModelCraftKit.Thread
import SwiftData

@MainActor
final class SessionRunner {
    private let modelStore: LocalModelStore
    private var model: LocalModel?
    private let project: Project
    private var thread: Thread?
    private let workingDirectory: URL
    private let executor: TurnExecutor
    private let sttService = STTService()
    private var inputHistory: [String] = []
    private var statusLineItems: [StatusLineItem]
    private var voiceInputMode: VoiceInputMode
    private var lastOperationNoticePlain: String?
    private var pendingDraft: (text: String, attachments: [PastedAttachment])?

    init(
        modelStore: LocalModelStore,
        model: LocalModel?,
        project: Project,
        thread: Thread? = nil,
        workingDirectory: URL,
        permissionLevel: PermissionLevel = .auto
    ) {
        self.modelStore = modelStore
        self.model = model
        self.project = project
        self.thread = thread
        self.workingDirectory = workingDirectory
        self.statusLineItems = CLIRuntime.statusLineItems
        self.voiceInputMode = CLIRuntime.voiceInputMode
        self.executor = TurnExecutor(
            permissionLevel: permissionLevel,
            workingDirectory: workingDirectory
        )
        ToolDefinition.register(
            SettingsTools.allTools(session: self),
            ModelTools.allTools(session: self)
        )
    }

    var toolModelStore: LocalModelStore { modelStore }
    var toolActiveModel: LocalModel? { model }
    var toolStatusLineItems: [StatusLineItem] { statusLineItems }
    var toolVoiceInputMode: VoiceInputMode { voiceInputMode }
    var toolPermissionLevel: PermissionLevel { executor.permissionLevel }
    var toolWorkingDirectory: URL { workingDirectory }
    var toolAdditionalWorkingDirectories: [URL] { executor.additionalWorkingDirectories }

    func applyStatusLineItems(_ items: [StatusLineItem]) {
        statusLineItems = items
    }

    func applyVoiceInputMode(_ mode: VoiceInputMode) {
        voiceInputMode = mode
    }

    func applyActiveModel(_ newModel: LocalModel) {
        model = newModel
    }

    func run(initialPrompt: String? = nil) async {
        await CLIMCPConfig.syncUncached()
        await runLoop(initialPrompt: initialPrompt)
        sttService.cancel()
        await sttService.unload()
    }

    private func runLoop(initialPrompt: String? = nil) async {
        let branch = CLIRuntime.gitBranch(in: workingDirectory)
        TerminalRenderer.printBanner(
            version: CedarCLI.configuration.version,
            model: model,
            directory: workingDirectory,
            branch: branch
        )

        if let initialPrompt, !initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let shouldExit = await handleUserMessage(initialPrompt, attachments: [])
            if shouldExit { return }
        }

        while true {
            guard let composed = await readComposerInput() else {
                return
            }

            let trimmed = composed.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            recordHistory(trimmed)

            if trimmed == "?" {
                lastOperationNoticePlain = nil
                printHelp()
                continue
            }

            if trimmed.hasPrefix("/") {
                let shouldExit = await handleSlashCommand(trimmed)
                if shouldExit { return }
                continue
            }

            lastOperationNoticePlain = nil

            if trimmed.hasPrefix("!") {
                let shellCommand = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
                if !shellCommand.isEmpty {
                    print(" \(ANSI.rgb("›", 235, 72, 42, bold: true)) \(ANSI.dim(trimmed))")
                    await runLocalShellCommand(shellCommand)
                }
                continue
            }

            print(" \(ANSI.rgb("›", 235, 72, 42, bold: true)) \(ANSI.bold(trimmed))")
            let shouldExit = await handleUserMessage(trimmed, attachments: composed.attachments.map(\.url))
            if shouldExit { return }
        }
    }

    private func recordHistory(_ entry: String) {
        let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, inputHistory.last != trimmed else { return }
        inputHistory.append(trimmed)
        if inputHistory.count > 200 {
            inputHistory.removeFirst()
        }
    }

    private func emit(_ text: String, dock: LiveTurnComposer? = nil) {
        if let dock {
            dock.insertNotice(text)
        } else {
            lastOperationNoticePlain = nil
            if let data = text.data(using: .utf8) {
                FileHandle.standardOutput.write(data)
            }
        }
    }

    /// Displays a single latest operation result right above the composer, replacing any
    /// immediately preceding operation notice so consecutive commands never stack duplicates.
    private func emitOperationNotice(
        _ styled: String,
        isError: Bool = false,
        dock: LiveTurnComposer? = nil
    ) {
        let normalized = styled.trimmingCharacters(in: .newlines)
        let plain = ANSI.strip(normalized)
        if let dock {
            dock.showOperationNotice(plain, isError: isError)
            return
        }

        let cols = TerminalRenderer.stdoutWidth()
        var output = ""
        if let previous = lastOperationNoticePlain, isatty(STDOUT_FILENO) != 0 {
            let upRows = Self.visualRowCountForBlock(previous, termCols: cols) + 1
            output += "\u{001B}[\(upRows)A\r\u{001B}[J"
        }
        output += "\(normalized)\n\n"
        if let data = output.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
        }
        lastOperationNoticePlain = isatty(STDOUT_FILENO) != 0 ? plain : nil
    }

    private static func visualRowCountForBlock(_ plain: String, termCols: Int) -> Int {
        let lines = plain.split(separator: "\n", omittingEmptySubsequences: false)
        var total = 0
        for line in lines {
            total += max(1, ANSI.visualRowCount(of: String(line), termCols: termCols))
        }
        return max(1, total)
    }

    private func runInteractiveTTY<T>(
        dock: LiveTurnComposer?,
        _ operation: @MainActor () async -> T
    ) async -> T {
        if let dock {
            return await dock.withSuspendedTTY(operation)
        }
        return await operation()
    }

    private func ensureThread() -> Thread {
        if let thread { return thread }
        let created = executor.threadService.createThread(project: project)
        thread = created
        return created
    }

    private func currentStatusSnapshot(includeGitBranch: Bool = false) -> StatusLineSnapshot {
        StatusLineSnapshot(
            modelID: model?.id,
            contextWindow: model?.contextWindow ?? 0,
            tokenCount: thread?.tokenCount ?? 0,
            permission: executor.permissionLevel,
            directory: workingDirectory,
            gitBranch: (includeGitBranch || statusLineItems.contains(.gitBranch))
                ? CLIRuntime.gitBranch(in: workingDirectory)
                : nil,
            threadTitle: thread?.title,
            threadShortID: thread.map { String($0.id.uuidString.prefix(8)).lowercased() } ?? ""
        )
    }

    private func renderCurrentStatusLine() -> String {
        TerminalRenderer.renderStatusLine(
            items: statusLineItems,
            snapshot: currentStatusSnapshot()
        )
    }

    private func readComposerInput() async -> (text: String, attachments: [PastedAttachment])? {
        let draft = pendingDraft
        pendingDraft = nil
        var cachedProjectThreads: [Thread]? = nil
        guard let composed = await InteractivePrompt.readComposerLine(
            initialText: draft?.text ?? "",
            initialAttachments: draft?.attachments ?? [],
            history: inputHistory,
            sttService: sttService,
            voiceMode: voiceInputMode,
            statusLineProvider: { [weak self] in
                self?.renderCurrentStatusLine() ?? ""
            },
            popupProvider: { [weak self] text, cursor in
                guard let self else { return nil }
                return self.buildComposerPopup(
                    text: text,
                    cursor: cursor,
                    cachedThreads: &cachedProjectThreads
                )
            },
            onCyclePermission: { [weak self] in
                guard let self else { return }
                self.executor.permissionLevel = self.executor.permissionLevel.next
            }
        ) else {
            return nil
        }

        let firstLine = composed.text

        // Triple-quote multi-line block mode
        if firstLine.trimmingCharacters(in: .whitespaces) == "\"\"\"" {
            do {
                let block = try await CLIRuntime.runInterruptible {
                    var lines: [String] = []
                    while let next = await InteractivePrompt.readLineAsync(prompt: "\(ANSI.dim("… "))") {
                        if next.trimmingCharacters(in: .whitespaces) == "\"\"\"" { break }
                        lines.append(next)
                    }
                    return lines.joined(separator: "\n")
                }
                return (block, composed.attachments)
            } catch {
                print("")
                return ("", [])
            }
        }

        // Backslash line continuation
        if firstLine.hasSuffix("\\") {
            do {
                let block = try await CLIRuntime.runInterruptible {
                    var lines = [String(firstLine.dropLast())]
                    while let next = await InteractivePrompt.readLineAsync(prompt: "\(ANSI.dim("… "))") {
                        if next.hasSuffix("\\") {
                            lines.append(String(next.dropLast()))
                        } else {
                            lines.append(next)
                            break
                        }
                    }
                    return lines.joined(separator: "\n")
                }
                return (block, composed.attachments)
            } catch {
                print("")
                return ("", [])
            }
        }

        return composed
    }

    /// Returns `true` if the REPL should exit.
    private func handleUserMessage(_ rawInput: String, attachments: [URL]) async -> Bool {
        guard let activeModel = model else {
            print("\(ANSI.yellow("No local model installed.")) Run \(ANSI.bold("/model search <query>")) and \(ANSI.bold("/model pull <org/model-id>")) first.\n")
            return false
        }

        let (finalPrompt, activatedSkills) = CLIRuntime.resolveSkillMentions(from: rawInput)
        if !activatedSkills.isEmpty {
            let names = activatedSkills.map { "$\($0)" }.joined(separator: ", ")
            print("\(ANSI.cyan("●")) \(ANSI.dim("Activated skill:")) \(ANSI.bold(names))")
        }

        do {
            let activeThread = ensureThread()
            var cachedProjectThreads: [Thread]? = nil
            let outcome = try await executor.execute(
                model: activeModel,
                thread: activeThread,
                prompt: finalPrompt,
                attachments: attachments,
                sttService: sttService,
                voiceMode: voiceInputMode,
                modelProvider: { [weak self] in self?.model },
                statusLineProvider: { [weak self] in
                    self?.renderCurrentStatusLine() ?? ""
                },
                popupProvider: { [weak self] text, cursor in
                    guard let self else { return nil }
                    return self.buildComposerPopup(
                        text: text,
                        cursor: cursor,
                        cachedThreads: &cachedProjectThreads
                    )
                },
                onCyclePermission: { [weak self] in
                    guard let self else { return }
                    self.executor.permissionLevel = self.executor.permissionLevel.next
                },
                onRecordHistory: { [weak self] text in
                    self?.recordHistory(text)
                },
                onLiveCommand: { [weak self] command, dock in
                    guard let self else { return .handled }
                    return await self.handleLiveCommand(command, dock: dock)
                }
            )
            if !outcome.leftoverDraft.text.isEmpty || !outcome.leftoverDraft.attachments.isEmpty {
                pendingDraft = outcome.leftoverDraft
            }
            print("")
            for pendingCommand in outcome.pendingCommands {
                let shouldExit = await handleSlashCommand(pendingCommand)
                if shouldExit { return true }
            }
            return false
        } catch {
            print("\n\(ANSI.boldRed("Error:")) \(error.localizedDescription)\n")
            return false
        }
    }

    private func handleLiveCommand(_ raw: String, dock: LiveTurnComposer) async -> LiveCommandAction {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "?" {
            printHelp(dock: dock)
            return .handled
        }
        if trimmed.hasPrefix("!") {
            let shellCommand = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            if !shellCommand.isEmpty {
                dock.insertNotice(" \(ANSI.rgb("›", 235, 72, 42, bold: true)) \(ANSI.dim(trimmed))\n")
                await runCapturedShellCommand(shellCommand, dock: dock)
            }
            return .handled
        }

        let parts = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        let command = String(parts[0]).lowercased()
        let argument = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""

        switch command {
        case "/exit", "/quit", "/q", "/new", "/delete", "/resume", "/rewind":
            return .interruptAndRun(trimmed)

        case "/compact":
            dock.insertNotice("\(ANSI.dim("Queued /compact — will run after this turn finishes."))\n")
            return .runAfterTurn(trimmed)

        case "/help", "/?":
            printHelp(dock: dock)
            return .handled

        case "/skills":
            printSkills(dock: dock)
            return .handled

        case "/mcp":
            await handleMCPCommand(argument, dock: dock)
            return .handled

        case "/tasks":
            printTasks(dock: dock)
            return .handled

        case "/permission", "/permissions":
            await handlePermissionCommand(argument, dock: dock)
            return .handled

        case "/dir", "/dirs", "/add-dir":
            await handleDirCommand(argument, dock: dock)
            return .handled

        case "/statusline":
            await handleStatusLineCommand(argument, dock: dock)
            return .handled

        case "/model", "/models":
            let subcommand = argument
                .split(maxSplits: 1, whereSeparator: \.isWhitespace)
                .first
                .map { String($0).lowercased() } ?? ""
            if subcommand == "pull" || subcommand == "rm" || subcommand == "remove" {
                dock.insertNotice("\(ANSI.dim("Queued \(trimmed) — will run after this turn finishes."))\n")
                return .runAfterTurn(trimmed)
            }
            await handleModelCommand(argument, dock: dock)
            return .handled

        case "/diff":
            dock.insertNotice(" \(ANSI.rgb("›", 235, 72, 42, bold: true)) \(ANSI.dim("/diff"))\n")
            await runCapturedShellCommand("git status -s && echo '' && git diff --stat", dock: dock)
            return .handled

        case "/voice":
            handleVoiceCommand(argument, dock: dock)
            return .handled

        default:
            emitOperationNotice(
                "\(ANSI.yellow("Unknown command:")) \(command). Type \(ANSI.bold("/help")) to see available commands.",
                isError: true,
                dock: dock
            )
            return .handled
        }
    }

    private func runCapturedShellCommand(_ command: String, dock: LiveTurnComposer) async {
        let cwd = workingDirectory
        let result: (output: String, status: Int32, errorMessage: String?) = await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["sh", "-c", command]
            process.currentDirectoryURL = cwd
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            return await withTaskCancellationHandler {
                do {
                    try process.run()
                } catch {
                    return ("", -1, error.localizedDescription)
                }
                try? pipe.fileHandleForWriting.close()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return (String(decoding: data, as: UTF8.self), process.terminationStatus, nil)
            } onCancel: {
                if process.isRunning {
                    process.terminate()
                }
            }
        }.value

        guard !Task.isCancelled else { return }
        if let errorMessage = result.errorMessage {
            dock.insertNotice("\(ANSI.boldRed("Shell error:")) \(errorMessage)\n")
            return
        }
        var block = ""
        if !result.output.isEmpty {
            block += result.output
            if !block.hasSuffix("\n") { block += "\n" }
        }
        if result.status != 0 {
            block += "\(ANSI.yellow("Exited with status \(result.status)"))\n"
        }
        if !block.isEmpty {
            dock.insertNotice(block)
        }
    }

    private func runLocalShellCommand(_ command: String) async {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["sh", "-c", command]
        process.currentDirectoryURL = workingDirectory
        process.standardOutput = FileHandle.standardOutput
        process.standardError = FileHandle.standardError

        let finished = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in
            finished.continuation.finish()
        }

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            finished.continuation.finish()
            print("\(ANSI.boldRed("Shell error:")) \(error.localizedDescription)\n")
            return
        }

        var interrupted = false
        await CLIRuntime.withSIGINT(onInterrupt: {
            interrupted = true
            if process.isRunning {
                process.interrupt()
            }
        }) {
            for await _ in finished.stream {}
        }

        if interrupted || process.terminationReason == .uncaughtSignal {
            print("\n\(ANSI.yellow("Interrupted."))\n")
        } else if process.terminationStatus != 0 {
            print(ANSI.yellow("Exited with status \(process.terminationStatus)"))
            print("")
        } else {
            print("")
        }
    }

    /// Returns `true` if the REPL should exit.
    private func handleSlashCommand(_ raw: String) async -> Bool {
        let parts = raw.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        let command = String(parts[0]).lowercased()
        let argument = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""

        switch command {
        case "/exit", "/quit", "/q":
            return true

        case "/help", "/?":
            printHelp()

        case "/model", "/models":
            await handleModelCommand(argument)

        case "/dir", "/dirs", "/add-dir":
            await handleDirCommand(argument)

        case "/permission", "/permissions":
            await handlePermissionCommand(argument)

        case "/statusline":
            await handleStatusLineCommand(argument)

        case "/resume":
            await handleResumeCommand(argument)

        case "/delete":
            handleDeleteCommand()

        case "/rewind":
            await handleRewindCommand(argument)

        case "/compact":
            lastOperationNoticePlain = nil
            await handleCompactCommand()

        case "/new":
            lastOperationNoticePlain = nil
            thread = nil
            pendingDraft = nil
            TerminalRenderer.clearTerminal()
            TerminalRenderer.printBanner(
                version: CedarCLI.configuration.version,
                model: model,
                directory: workingDirectory,
                branch: CLIRuntime.gitBranch(in: workingDirectory)
            )

        case "/tasks":
            printTasks()

        case "/skills":
            printSkills()

        case "/mcp":
            await handleMCPCommand(argument)

        case "/diff":
            lastOperationNoticePlain = nil
            await runLocalShellCommand("git status -s && echo '' && git diff --stat")

        case "/voice":
            handleVoiceCommand(argument)

        default:
            emitOperationNotice(
                "\(ANSI.yellow("Unknown command:")) \(command). Type \(ANSI.bold("/help")) to see available commands.",
                isError: true
            )
        }
        return false
    }

    // MARK: - Live Composer Popups (/, /rewind, /resume, /model, /permission, $skill)

    private struct SlashCommandSpec {
        let name: String
        let description: String
        let expandsInlineList: Bool
    }

    private static let slashCommandCatalog: [SlashCommandSpec] = [
        SlashCommandSpec(name: "/resume", description: "Resume a saved conversation in the current project", expandsInlineList: true),
        SlashCommandSpec(name: "/rewind", description: "Choose a conversation turn to rewind to", expandsInlineList: true),
        SlashCommandSpec(name: "/model", description: "Switch local model (or search / pull / remove, rm)", expandsInlineList: true),
        SlashCommandSpec(name: "/dir", description: "Add or remove extra writable working directories (rm)", expandsInlineList: true),
        SlashCommandSpec(name: "/permission", description: "Change permission level (or press Shift+Tab)", expandsInlineList: true),
        SlashCommandSpec(name: "/statusline", description: "Configure footer status line items and order", expandsInlineList: false),
        SlashCommandSpec(name: "/voice", description: "Switch voice mode (hold to talk / press to toggle)", expandsInlineList: false),
        SlashCommandSpec(name: "/new", description: "Clear terminal and start a new conversation", expandsInlineList: false),
        SlashCommandSpec(name: "/delete", description: "Delete the current conversation and start a fresh one", expandsInlineList: false),
        SlashCommandSpec(name: "/compact", description: "Compact conversation context now", expandsInlineList: false),
        SlashCommandSpec(name: "/skills", description: "List discovered skills (invoke inline with $<skill>)", expandsInlineList: false),
        SlashCommandSpec(name: "/mcp", description: "List or refresh MCP servers from ~/.modelcraft/mcp.json", expandsInlineList: false),
        SlashCommandSpec(name: "/tasks", description: "Show tasks/tickets in this project", expandsInlineList: false),
        SlashCommandSpec(name: "/diff", description: "Show git status and diff summary", expandsInlineList: false),
        SlashCommandSpec(name: "/help", description: "Show commands and shortcuts", expandsInlineList: false),
        SlashCommandSpec(name: "/exit", description: "Exit Cedar CLI", expandsInlineList: false),
    ]

    private func buildComposerPopup(
        text: String,
        cursor: Int,
        cachedThreads: inout [Thread]?
    ) -> ComposerPopup? {
        let trimmedLeft = String(text.drop(while: \.isWhitespace))
        if trimmedLeft.hasPrefix("/") {
            return buildSlashPopup(trimmedLeft, cachedThreads: &cachedThreads)
        }
        return buildSkillPopup(text: text, cursor: cursor)
    }

    private func buildSlashPopup(
        _ rawCommand: String,
        cachedThreads: inout [Thread]?
    ) -> ComposerPopup? {
        let parts = rawCommand.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        let command = parts.first.map { String($0).lowercased() } ?? "/"
        let hasSpace = rawCommand.contains(where: \.isWhitespace)
        let argument = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""

        switch command {
        case "/rewind":
            return buildRewindPopup(filter: argument)

        case "/resume":
            if cachedThreads == nil {
                cachedThreads = (try? CLIRuntime.fetchThreads(project: project, limit: 20)) ?? []
            }
            return buildResumePopup(threads: cachedThreads ?? [], filter: argument)

        case "/model", "/models":
            return buildModelPopup(argument: argument)

        case "/dir", "/dirs", "/add-dir":
            return buildDirPopup(commandPrefix: command, argument: argument)

        case "/permission", "/permissions":
            return buildPermissionPopup(filter: argument)

        case "/voice" where hasSpace:
            return buildVoiceModePopup(filter: argument)

        default:
            break
        }

        // Prefix-filtered slash command suggestions (only while typing the command name).
        guard !hasSpace else { return nil }
        let query = command.lowercased()
        let matches = Self.slashCommandCatalog.filter { spec in
            query == "/" || spec.name.lowercased().hasPrefix(query) || spec.name.lowercased().contains(query.dropFirst())
        }
        guard !matches.isEmpty else { return nil }

        let items = matches.map { spec in
            let detail = spec.name == "/voice"
                ? "Switch voice mode (\(voiceInputMode.displayName.lowercased()) · Enter for \(voiceInputMode.toggled.label))"
                : spec.description
            return ComposerPopupItem(
                id: spec.name,
                title: spec.name,
                detail: detail,
                completionText: spec.name,
                submitText: spec.expandsInlineList ? nil : spec.name
            )
        }
        return ComposerPopup(
            key: "slash",
            items: items,
            defaultIndex: 0,
            enterSubmits: true
        )
    }

    private func buildRewindPopup(filter: String) -> ComposerPopup {
        let userTurns: [(turnNumber: Int, message: Message)] = (thread?.conversation ?? [])
            .filter { $0.role == .user }
            .enumerated()
            .map { (turnNumber: $0.offset + 1, message: $0.element) }

        guard !userTurns.isEmpty else {
            return ComposerPopup(
                key: "rewind",
                header: "Rewind conversation",
                items: [],
                emptyMessage: "No user turns to rewind in this conversation yet."
            )
        }

        let needle = filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanedNumberNeedle = needle.hasPrefix("#") ? String(needle.dropFirst()) : needle
        let filtered = needle.isEmpty ? userTurns : userTurns.filter { turn in
            String(turn.turnNumber).hasPrefix(cleanedNumberNeedle)
                || Self.rewindPreview(for: turn.message).lowercased().contains(needle)
        }

        let numberWidth = String(userTurns.count).count
        let items = filtered.map { turn -> ComposerPopupItem in
            let num = String(turn.turnNumber).padding(toLength: numberWidth, withPad: " ", startingAt: 0)
            let preview = TerminalRenderer.truncateDisplayWidth(Self.rewindPreview(for: turn.message), maxWidth: 80)
            let discardedTurns = userTurns.count - turn.turnNumber + 1
            let turnsLabel = discardedTurns == 1 ? "1 turn" : "\(discardedTurns) turns"
            var detailParts: [String] = []
            if !turn.message.files.isEmpty {
                let count = turn.message.files.count
                detailParts.append(count == 1 ? "1 file" : "\(count) files")
            }
            detailParts.append("discards \(turnsLabel)")
            detailParts.append(Self.formatTurnTimestamp(turn.message.createdAt))
            return ComposerPopupItem(
                id: turn.message.id.uuidString,
                title: "#\(num)  \(preview)",
                detail: detailParts.joined(separator: ", "),
                completionText: "/rewind \(turn.turnNumber)",
                submitText: "/rewind \(turn.turnNumber)"
            )
        }

        return ComposerPopup(
            key: "rewind",
            header: "Rewind conversation (discards selected turn and everything after)",
            items: items,
            emptyMessage: "No matching turn for '\(filter)'.",
            defaultIndex: max(0, items.count - 1),
            enterSubmits: true
        )
    }

    private func buildResumePopup(threads: [Thread], filter: String) -> ComposerPopup {
        let needle = filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = needle.isEmpty ? threads : threads.filter { item in
            let shortID = String(item.id.uuidString.prefix(8)).lowercased()
            let title = (item.title ?? "").lowercased()
            return shortID.hasPrefix(needle) || title.contains(needle)
        }

        let items = filtered.map { item -> ComposerPopupItem in
            let shortID = String(item.id.uuidString.prefix(8)).lowercased()
            let title = item.title ?? "(untitled)"
            return ComposerPopupItem(
                id: item.id.uuidString,
                title: "\(shortID)  \(title)",
                detail: "\(item.conversation.count) msgs, \(item.displayCreatedAt)",
                isCurrent: item.id == thread?.id,
                completionText: "/resume \(shortID)",
                submitText: "/resume \(item.id.uuidString)"
            )
        }
        let defaultIndex = filtered.firstIndex(where: { $0.id != thread?.id }) ?? 0

        return ComposerPopup(
            key: "resume",
            header: "Resume conversation in \(project.title)",
            items: items,
            emptyMessage: needle.isEmpty
                ? "No saved conversations in \(project.title)."
                : "No matching conversations for '\(filter)'.",
            defaultIndex: defaultIndex,
            enterSubmits: true
        )
    }

    private func buildModelPopup(argument: String) -> ComposerPopup? {
        let subparts = argument.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        let subcommand = subparts.first.map { String($0).lowercased() } ?? ""
        let rest = subparts.count > 1 ? String(subparts[1]).trimmingCharacters(in: .whitespaces) : ""

        if subcommand == "search" || subcommand == "pull" {
            return nil
        }

        let isRemove = subcommand == "rm" || subcommand == "remove"
        let filter = isRemove ? rest.lowercased() : argument.lowercased()
        let models = modelStore.models
        let filtered = filter.isEmpty ? models : models.filter {
            $0.id.localizedCaseInsensitiveContains(filter)
        }

        let items = filtered.map { item -> ComposerPopupItem in
            let size = CLIRuntime.formatBytes(item.size)
            let detail = isRemove ? size : "\(size), \(item.contextWindow.formatted()) ctx"
            let cmd = isRemove ? "/model rm \(item.id)" : "/model \(item.id)"
            return ComposerPopupItem(
                id: item.id,
                title: item.id,
                detail: detail,
                isCurrent: item.id == model?.id,
                completionText: cmd,
                submitText: cmd
            )
        }
        let defaultIndex = filtered.firstIndex(where: { $0.id == model?.id }) ?? 0

        return ComposerPopup(
            key: isRemove ? "model-rm" : "model",
            header: isRemove ? "Remove local model" : "Switch local model (or type search / pull / rm)",
            items: items,
            emptyMessage: models.isEmpty
                ? "No local models installed. Try /model search <query>."
                : "No installed model matching '\(isRemove ? rest : argument)'.",
            defaultIndex: defaultIndex,
            enterSubmits: true
        )
    }

    private func buildDirPopup(commandPrefix: String, argument: String) -> ComposerPopup {
        let subparts = argument.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        let subcommand = subparts.first.map { String($0).lowercased() } ?? ""
        let rest = subparts.count > 1 ? String(subparts[1]).trimmingCharacters(in: .whitespaces) : ""

        if subcommand == "rm" || subcommand == "remove" {
            let added = executor.additionalWorkingDirectories
            let needle = rest.lowercased()
            let filtered = needle.isEmpty ? added : added.filter { dir in
                let abbr = CLIRuntime.abbreviatedPath(dir).lowercased()
                return dir.path.lowercased().contains(needle) || abbr.contains(needle)
            }
            let items = filtered.map { dir in
                let abbr = CLIRuntime.abbreviatedPath(dir)
                return ComposerPopupItem(
                    id: dir.path,
                    title: abbr,
                    detail: nil,
                    isCurrent: true,
                    completionText: "\(commandPrefix) rm \(abbr)",
                    submitText: "\(commandPrefix) rm \(dir.path)"
                )
            }
            return ComposerPopup(
                key: "dir-rm",
                header: "Remove writable working directory",
                items: items,
                emptyMessage: added.isEmpty
                    ? "No additional working directories added."
                    : "No added directory matching '\(rest)'.",
                defaultIndex: 0,
                enterSubmits: true,
                actionHint: "↑/↓ select · Enter remove · Esc close"
            )
        }

        let trimmedArg = argument.trimmingCharacters(in: .whitespaces)
        let addedSet = Set(executor.additionalWorkingDirectories.map(\.path))
        let primaryPath = workingDirectory.path
        let addedBadge = executor.additionalWorkingDirectories.isEmpty
            ? "type rm to remove"
            : "\(executor.additionalWorkingDirectories.count) added · type rm to remove"

        // Case 1: Browse a specific directory (empty argument or path ending with '/').
        if trimmedArg.isEmpty || trimmedArg.hasSuffix("/") {
            let browseDir: URL
            if trimmedArg.isEmpty {
                browseDir = workingDirectory
            } else if let resolved = resolveExistingDirectory(trimmedArg) {
                browseDir = resolved
            } else {
                return ComposerPopup(
                    key: "dir-browse-missing",
                    header: "Browse directory",
                    items: [],
                    emptyMessage: "Directory not found: \(trimmedArg)"
                )
            }

            let items = buildDirectoryListingItems(
                in: browseDir,
                commandPrefix: commandPrefix,
                primaryPath: primaryPath,
                addedSet: addedSet
            )
            let defaultIdx = (browseDir.path != primaryPath && !addedSet.contains(browseDir.path) && items.count > 1)
                ? 1
                : 0
            return ComposerPopup(
                key: "dir-browse:\(browseDir.path)",
                header: "Directory · \(CLIRuntime.abbreviatedPath(browseDir))  (\(addedBadge))",
                items: items,
                emptyMessage: "Empty directory.",
                defaultIndex: defaultIdx,
                enterSubmits: true,
                actionHint: "↑/↓ select · Enter add · Tab open · Esc close"
            )
        }

        // Case 2: Path prefix or folder search.
        let (baseDir, query) = splitDirectorySearchInput(trimmedArg)
        guard let baseDir else {
            return ComposerPopup(
                key: "dir-search-missing",
                header: "Search directories",
                items: [],
                emptyMessage: "Base directory not found for '\(trimmedArg)'."
            )
        }

        var items: [ComposerPopupItem] = []
        if query.hasPrefix("."), baseDir.path != "/" {
            let parent = baseDir.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            items.append(ComposerPopupItem(
                id: "parent:\(parent.path)",
                title: "../",
                detail: "Parent · \(CLIRuntime.abbreviatedPath(parent))",
                completionText: "\(commandPrefix) \(Self.browseArgument(for: parent))",
                submitText: nil
            ))
        }

        let includeSiblings = !trimmedArg.contains("/") && baseDir.path == primaryPath
        let matches = searchDirectories(under: baseDir, query: query, includeSiblings: includeSiblings, limit: 24)
        for match in matches {
            let isPrimary = match.url.path == primaryPath
            let isAdded = addedSet.contains(match.url.path)
            let detail: String
            if isPrimary {
                detail = "working root"
            } else if isAdded {
                detail = "added"
            } else {
                detail = CLIRuntime.abbreviatedPath(match.url)
            }
            items.append(ComposerPopupItem(
                id: match.url.path,
                title: match.displayName,
                detail: detail,
                isCurrent: isPrimary || isAdded,
                completionText: "\(commandPrefix) \(Self.browseArgument(for: match.url))",
                submitText: (isPrimary || isAdded) ? nil : "\(commandPrefix) \(match.url.path)"
            ))
        }

        return ComposerPopup(
            key: "dir-search:\(baseDir.path)",
            header: "Search folders in \(CLIRuntime.abbreviatedPath(baseDir))",
            items: items,
            emptyMessage: "No folders matching '\(query)'.",
            defaultIndex: 0,
            enterSubmits: true,
            actionHint: "↑/↓ select · Enter add · Tab open · Esc close"
        )
    }

    private func buildDirectoryListingItems(
        in directory: URL,
        commandPrefix: String,
        primaryPath: String,
        addedSet: Set<String>
    ) -> [ComposerPopupItem] {
        var items: [ComposerPopupItem] = []

        if directory.path != "/" {
            let parent = directory.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            items.append(ComposerPopupItem(
                id: "parent:\(parent.path)",
                title: "../",
                detail: "Go up to \(CLIRuntime.abbreviatedPath(parent))",
                completionText: "\(commandPrefix) \(Self.browseArgument(for: parent))",
                submitText: nil
            ))
        }

        if directory.path != primaryPath && !addedSet.contains(directory.path) {
            let name = directory.lastPathComponent.isEmpty ? directory.path : directory.lastPathComponent
            items.append(ComposerPopupItem(
                id: "add-current:\(directory.path)",
                title: "+ Add \(name)/",
                detail: "Grant read/write access to \(CLIRuntime.abbreviatedPath(directory))",
                completionText: "\(commandPrefix) \(Self.browseArgument(for: directory))",
                submitText: "\(commandPrefix) \(directory.path)"
            ))
        }

        let fm = FileManager.default
        let rawEntries = (try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsPackageDescendants]
        )) ?? []

        var folders: [(name: String, url: URL)] = []
        var files: [(name: String, url: URL)] = []
        for entry in rawEntries {
            let name = entry.lastPathComponent
            if name == ".DS_Store" || name == ".git" { continue }
            var isDir: ObjCBool = false
            let resolved = entry.standardizedFileURL.resolvingSymlinksInPath()
            guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                folders.append((name: name, url: resolved))
            } else {
                files.append((name: name, url: resolved))
            }
        }
        folders.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        files.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        for folder in folders {
            let isPrimary = folder.url.path == primaryPath
            let isAdded = addedSet.contains(folder.url.path)
            let detail: String
            if isPrimary {
                detail = "working root"
            } else if isAdded {
                detail = "added"
            } else {
                detail = "folder"
            }
            items.append(ComposerPopupItem(
                id: "dir:\(folder.url.path)",
                title: "\(folder.name)/",
                detail: detail,
                isCurrent: isPrimary || isAdded,
                completionText: "\(commandPrefix) \(Self.browseArgument(for: folder.url))",
                submitText: (isPrimary || isAdded) ? nil : "\(commandPrefix) \(folder.url.path)"
            ))
        }

        for file in files {
            items.append(ComposerPopupItem(
                id: "file:\(file.url.path)",
                title: file.name,
                detail: "file",
                completionText: nil,
                submitText: nil
            ))
        }

        return items
    }

    private func splitDirectorySearchInput(_ input: String) -> (baseDir: URL?, query: String) {
        if let slashIdx = input.lastIndex(of: "/") {
            let prefix = String(input[...slashIdx])
            let query = String(input[input.index(after: slashIdx)...])
            return (resolveExistingDirectory(prefix), query)
        }
        return (workingDirectory, input)
    }

    private func resolveExistingDirectory(_ rawPath: String) -> URL? {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let url: URL
        if expanded.hasPrefix("/") {
            url = URL(fileURLWithPath: expanded)
        } else {
            url = URL(fileURLWithPath: expanded, relativeTo: workingDirectory)
        }
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir),
              isDir.boolValue else {
            return nil
        }
        return resolved
    }

    private static func browseArgument(for directory: URL) -> String {
        let abbr = CLIRuntime.abbreviatedPath(directory)
        return abbr.hasSuffix("/") ? abbr : abbr + "/"
    }

    private func searchDirectories(
        under baseDir: URL,
        query: String,
        includeSiblings: Bool,
        limit: Int
    ) -> [(displayName: String, url: URL)] {
        let needle = query.lowercased()
        let ignored: Set<String> = [
            ".git", ".build", ".swiftpm", "DerivedData", "node_modules", "Pods", ".venv", "__pycache__"
        ]
        let fm = FileManager.default
        var results: [(displayName: String, url: URL, score: Int)] = []
        var seen: Set<String> = []

        func matchScore(name: String) -> Int? {
            let lower = name.lowercased()
            if lower == needle { return 0 }
            if lower.hasPrefix(needle) { return 1 }
            if lower.contains(needle) { return 2 }
            return nil
        }

        // BFS up to depth 3 under baseDir, bounded to keep live keystrokes instantaneous.
        var queue: [(url: URL, relPrefix: String, depth: Int)] = [(baseDir, "", 0)]
        var visited = 0
        let maxVisited = 200
        while !queue.isEmpty && visited < maxVisited {
            let current = queue.removeFirst()
            visited += 1
            guard let children = try? fm.contentsOfDirectory(
                at: current.url,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsPackageDescendants]
            ) else { continue }

            for child in children {
                let name = child.lastPathComponent
                if ignored.contains(name) || name == ".DS_Store" { continue }
                let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values?.isDirectory == true else { continue }
                let resolved = child.standardizedFileURL.resolvingSymlinksInPath()
                let relPath = current.relPrefix.isEmpty ? "\(name)/" : "\(current.relPrefix)\(name)/"

                if let score = matchScore(name: name), seen.insert(resolved.path).inserted {
                    results.append((displayName: relPath, url: resolved, score: score * 10 + current.depth))
                }
                if current.depth < 2 && values?.isSymbolicLink != true {
                    queue.append((resolved, relPath, current.depth + 1))
                }
            }
        }

        // Also match direct sibling folders when searching by bare name from working root.
        if includeSiblings, baseDir.path != "/" {
            let parent = baseDir.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            if let siblings = try? fm.contentsOfDirectory(
                at: parent,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsPackageDescendants]
            ) {
                for sibling in siblings {
                    let name = sibling.lastPathComponent
                    if ignored.contains(name) || name.hasPrefix(".") { continue }
                    let resolved = sibling.standardizedFileURL.resolvingSymlinksInPath()
                    guard resolved.path != baseDir.path else { continue }
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue else { continue }
                    if let score = matchScore(name: name), seen.insert(resolved.path).inserted {
                        results.append((displayName: "../\(name)/", url: resolved, score: score * 10 + 1))
                    }
                }
            }
        }

        results.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score < rhs.score }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
        return results.prefix(limit).map { ($0.displayName, $0.url) }
    }

    private func buildPermissionPopup(filter: String) -> ComposerPopup {
        let needle = filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let levels = needle.isEmpty ? PermissionLevel.allCases : PermissionLevel.allCases.filter {
            $0.label.contains(needle) || $0.summary.lowercased().contains(needle)
        }
        let current = executor.permissionLevel
        let items = levels.map { level in
            ComposerPopupItem(
                id: level.rawValue,
                title: level.label,
                detail: level.summary,
                isCurrent: level == current,
                completionText: "/permission \(level.rawValue)",
                submitText: "/permission \(level.rawValue)"
            )
        }
        let defaultIndex = levels.firstIndex(of: current) ?? 0

        return ComposerPopup(
            key: "permission",
            header: "Permission level (Shift+Tab cycles anytime)",
            items: items,
            emptyMessage: "No permission level matching '\(filter)'.",
            defaultIndex: defaultIndex,
            enterSubmits: true
        )
    }

    private func buildVoiceModePopup(filter: String) -> ComposerPopup {
        let needle = filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let modes = needle.isEmpty ? VoiceInputMode.allCases : VoiceInputMode.allCases.filter {
            $0.label.contains(needle)
                || $0.displayName.lowercased().contains(needle)
                || $0.summary.lowercased().contains(needle)
        }
        let current = voiceInputMode
        let items = modes.map { mode in
            ComposerPopupItem(
                id: mode.rawValue,
                title: mode.label,
                detail: mode.summary,
                isCurrent: mode == current,
                completionText: "/voice \(mode.rawValue)",
                submitText: "/voice \(mode.rawValue)"
            )
        }
        let defaultIndex = modes.firstIndex(of: current) ?? 0

        return ComposerPopup(
            key: "voice",
            header: "Voice input mode (Fn key)",
            items: items,
            emptyMessage: "No voice mode matching '\(filter)'.",
            defaultIndex: defaultIndex,
            enterSubmits: true
        )
    }

    private func buildSkillPopup(text: String, cursor: Int) -> ComposerPopup? {
        let chars = Array(text)
        let clampedCursor = min(max(cursor, 0), chars.count)
        guard clampedCursor > 0 else { return nil }

        // Find the `$token` immediately preceding the cursor.
        var start = clampedCursor
        while start > 0 {
            let ch = chars[start - 1]
            if ch.isWhitespace { break }
            start -= 1
        }
        guard start < clampedCursor, chars[start] == "$" else { return nil }
        let partial = String(chars[(start + 1)..<clampedCursor])
        guard partial.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-") }) else {
            return nil
        }

        let skills = SkillManager.shared.skills.values.sorted { $0.name < $1.name }
        guard !skills.isEmpty else { return nil }
        let needle = partial.lowercased()
        let matches = needle.isEmpty ? skills : skills.filter {
            $0.name.lowercased().hasPrefix(needle) || $0.name.lowercased().contains(needle)
        }
        guard !matches.isEmpty else { return nil }

        let prefixBeforeToken = String(chars[..<start])
        let suffixAfterCursor = String(chars[clampedCursor...])
        let items = matches.map { skill in
            let replacement = "$\(skill.name) "
            let completed = prefixBeforeToken + replacement + suffixAfterCursor
            return ComposerPopupItem(
                id: skill.name,
                title: "$\(skill.name)",
                detail: TerminalRenderer.truncateDisplayWidth(skill.description, maxWidth: 64),
                completionText: completed,
                submitText: nil
            )
        }

        return ComposerPopup(
            key: "skill",
            header: "Skills",
            items: items,
            defaultIndex: 0,
            enterSubmits: false
        )
    }

    private func printHelp(dock: LiveTurnComposer? = nil) {
        let items: [(String, String)] = [
            ("/resume [id]", "Resume a saved conversation in the current project"),
            ("/delete", "Delete the current conversation and start a fresh one"),
            ("/rewind [turn]", "Interactively choose a turn to rewind to"),
            ("/new", "Clear terminal and start a new conversation"),
            ("/compact", "Compact conversation context now"),
            ("/model [cmd|query]", "Switch model, or search / pull / remove (rm) local models"),
            ("/dir [path|rm]", "Add or remove extra writable working directories (/add-dir)"),
            ("/permission [level]", "Choose permission level (or press Shift+Tab)"),
            ("/statusline", "Configure footer status line items and order"),
            ("/voice [hold|toggle]", "Switch voice mode (\(voiceInputMode.displayName.lowercased()))"),
            ("/skills", "List available skills (invoke inline with $<skill>)"),
            ("/mcp [refresh]", "List or refresh MCP servers in ~/.modelcraft/mcp.json"),
            ("/tasks", "Show tasks/tickets in this project"),
            ("/diff", "Show git status and diff summary"),
            ("$<skill>", "Invoke a skill inline in your prompt"),
            ("Fn", "Voice input (hold to talk, or press to start/stop)"),
            ("Ctrl+V", "Paste image, video, audio, or PDF as [IMAGE #1]"),
            ("!<command>", "Run a local shell command immediately"),
            ("Shift+Tab", "Cycle permission level from the prompt"),
            ("/help", "Show this help"),
            ("/exit, /quit", "Exit Cedar CLI"),
        ]
        var lines = [""]
        for (cmd, desc) in items {
            let padded = cmd.padding(toLength: 21, withPad: " ", startingAt: 0)
            lines.append("  \(ANSI.cyan(padded)) \(ANSI.dim(desc))")
        }
        lines.append("")
        emit(lines.joined(separator: "\n") + "\n", dock: dock)
    }

    // MARK: - /model

    private func handleModelCommand(_ argument: String, dock: LiveTurnComposer? = nil) async {
        let subparts = argument.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        let subcommand = subparts.first.map { String($0).lowercased() } ?? ""
        let rest = subparts.count > 1 ? String(subparts[1]).trimmingCharacters(in: .whitespaces) : ""

        switch subcommand {
        case "search":
            await handleModelSearch(rest, dock: dock)
            return
        case "pull":
            lastOperationNoticePlain = nil
            await handleModelPull(rest)
            return
        case "remove", "rm":
            await handleModelRemove(rest)
            return
        default:
            break
        }

        await modelStore.reload()
        guard !modelStore.models.isEmpty else {
            emitOperationNotice(
                ANSI.dim("No local models installed. Run `/model search <query>` and `/model pull <org/model-id>`."),
                dock: dock
            )
            return
        }

        let liveSuffix = dock != nil ? " \(ANSI.dim("(applies to next turn)"))" : ""
        if argument.isEmpty {
            let options = modelStore.models.map { item in
                let size = CLIRuntime.formatBytes(item.size)
                let ctx = "\(item.contextWindow.formatted()) ctx"
                return PickerOption(
                    id: item.id,
                    title: item.id,
                    detail: "\(size), \(ctx)",
                    isCurrent: item.id == model?.id
                )
            }
            if let picked = await runInteractiveTTY(dock: dock, {
                await InteractivePrompt.pickOption(
                    title: "Select local model",
                    options: options
                )
            }), let matched = modelStore.models.first(where: { $0.id == picked.id }) {
                model = matched
                CLIRuntime.defaultModelID = matched.id
                emitOperationNotice("\(ANSI.green("✓")) Switched model to \(ANSI.bold(matched.id))\(liveSuffix)", dock: dock)
                dock?.refreshDock()
            }
            return
        }

        do {
            let matched = try CLIRuntime.resolveModel(query: argument, in: modelStore)
            model = matched
            CLIRuntime.defaultModelID = matched.id
            emitOperationNotice("\(ANSI.green("✓")) Switched model to \(ANSI.bold(matched.id))\(liveSuffix)", dock: dock)
            dock?.refreshDock()
        } catch {
            emitOperationNotice("\(ANSI.boldRed("Error:")) \(error.localizedDescription)", isError: true, dock: dock)
        }
    }

    private func handleModelSearch(_ rawQuery: String, dock: LiveTurnComposer? = nil) async {
        var category: ModelCategory = .text
        var tokens: [String] = []
        let parts = rawQuery.split(whereSeparator: \.isWhitespace).map(String.init)
        var i = 0
        while i < parts.count {
            if (parts[i] == "-c" || parts[i] == "--category"), i + 1 < parts.count {
                switch parts[i + 1].lowercased() {
                case "vision", "vlm": category = .vision
                case "omni", "audio": category = .omni
                default: category = .text
                }
                i += 2
            } else {
                tokens.append(parts[i])
                i += 1
            }
        }
        let query = tokens.joined(separator: " ")

        do {
            emit(ANSI.dim("Searching compatible models…") + "\n", dock: dock)
            let selectedCategory = category
            let models: [ModelStoreModel]
            if dock != nil {
                let (fetched, _) = try await ModelService.searchModel(
                    keyword: query,
                    category: selectedCategory,
                    page: 0,
                    pageSize: 15
                )
                guard !Task.isCancelled else { return }
                models = fetched
            } else {
                let (fetched, _) = try await CLIRuntime.runInterruptible {
                    try await ModelService.searchModel(
                        keyword: query,
                        category: selectedCategory,
                        page: 0,
                        pageSize: 15
                    )
                }
                models = fetched
            }
            guard !models.isEmpty else {
                emit(ANSI.dim("No compatible models found.") + "\n\n", dock: dock)
                return
            }
            var lines = [""]
            for item in models {
                let fit: String = switch item.deviceFit {
                case .recommended: ANSI.green("recommended")
                case .limited: ANSI.yellow("limited")
                case .incompatible: ANSI.red("incompatible")
                }
                let size = item.downloadSizeInBytes.map(CLIRuntime.formatBytes) ?? "size unknown"
                lines.append("  \(ANSI.bold(item.id))  [\(fit)]  \(ANSI.dim("\(size), \(item.downloads.formatted()) downloads"))")
            }
            lines.append("")
            lines.append(ANSI.dim("Run `/model pull <org/model-id>` to download a model."))
            lines.append("")
            emit(lines.joined(separator: "\n") + "\n", dock: dock)
        } catch is CancellationError {
            return
        } catch is CLIInterruptedError {
            emit("\n\(ANSI.yellow("Interrupted."))\n\n", dock: dock)
        } catch {
            emit("\(ANSI.boldRed("Search failed:")) \(error.localizedDescription)\n\n", dock: dock)
        }
    }

    private func handleModelPull(_ modelID: String) async {
        guard !modelID.isEmpty else {
            print(ANSI.dim("Usage: /model pull <org/model-id>\n"))
            return
        }
        do {
            print("Downloading \(ANSI.bold(modelID))…")
            try await CLIRuntime.runInterruptible {
                var lastPercent = -1
                for try await progress in ModelService.downloadModel(modelID: modelID) {
                    let percent = Int((progress.fractionCompleted * 100).rounded())
                    guard percent != lastPercent else { continue }
                    lastPercent = percent
                    let width = 28
                    let filled = Int((progress.fractionCompleted * Double(width)).rounded())
                    let bar = String(repeating: "█", count: min(width, max(0, filled)))
                        + String(repeating: "░", count: max(0, width - filled))
                    let line = "\r  \(ANSI.cyan(bar)) \(percent)%"
                    if let data = line.data(using: .utf8) {
                        FileHandle.standardOutput.write(data)
                    }
                }
            }
            print("\n\(ANSI.green("✓")) Downloaded \(ANSI.bold(modelID))")
            await modelStore.reload()
            if let downloaded = try? CLIRuntime.resolveModel(query: modelID, in: modelStore) {
                model = downloaded
                CLIRuntime.defaultModelID = downloaded.id
                print("\(ANSI.green("✓")) Active model set to \(ANSI.bold(downloaded.id))\n")
            } else {
                print("")
            }
        } catch is CLIInterruptedError {
            print("\n\(ANSI.yellow("Interrupted."))\n")
        } catch {
            print("\n\(ANSI.boldRed("Download failed:")) \(error.localizedDescription)\n")
        }
    }

    private func handleModelRemove(_ query: String) async {
        await modelStore.reload()
        guard !modelStore.models.isEmpty else {
            emitOperationNotice(ANSI.dim("No local models installed."))
            return
        }

        let targetID: String
        if query.isEmpty {
            let options = modelStore.models.map { item in
                PickerOption(
                    id: item.id,
                    title: item.id,
                    detail: CLIRuntime.formatBytes(item.size),
                    isCurrent: item.id == model?.id
                )
            }
            guard let picked = await InteractivePrompt.pickOption(
                title: "Delete local model",
                options: options
            ) else { return }
            targetID = picked.id
        } else {
            do {
                targetID = try CLIRuntime.resolveModel(query: query, in: modelStore).id
            } catch {
                emitOperationNotice("\(ANSI.boldRed("Error:")) \(error.localizedDescription)", isError: true)
                return
            }
        }

        do {
            try ModelService.deleteModel(modelID: targetID)
            if CLIRuntime.defaultModelID == targetID {
                CLIRuntime.defaultModelID = nil
            }
            await modelStore.reload()
            if model?.id == targetID {
                model = CLIRuntime.resolveOptionalModel(in: modelStore)
            }
            emitOperationNotice("\(ANSI.green("✓")) Removed \(ANSI.bold(targetID))")
        } catch {
            emitOperationNotice("\(ANSI.boldRed("Error:")) \(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - /dir (/add-dir)

    private func handleDirCommand(_ argument: String, dock: LiveTurnComposer? = nil) async {
        let trimmed = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "list" {
            var lines = [
                "",
                "  \(ANSI.bold("Primary working directory:"))",
                "    \(ANSI.green("●")) \(CLIRuntime.abbreviatedPath(workingDirectory))",
            ]
            let added = executor.additionalWorkingDirectories
            if added.isEmpty {
                lines.append("")
                lines.append("  \(ANSI.dim("No additional working directories added. Type `/dir` to browse/search folders or `/dir <path>`."))")
                lines.append("")
            } else {
                lines.append("")
                lines.append("  \(ANSI.bold("Additional writable directories:"))")
                for dir in added {
                    lines.append("    \(ANSI.cyan("●")) \(CLIRuntime.abbreviatedPath(dir))")
                }
                lines.append("")
                lines.append("  \(ANSI.dim("Run `/dir rm [path]` to remove a directory."))")
                lines.append("")
            }
            emit(lines.joined(separator: "\n") + "\n", dock: dock)
            return
        }

        let subparts = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        let subcommand = subparts.first.map { String($0).lowercased() } ?? ""
        let rest = subparts.count > 1 ? String(subparts[1]).trimmingCharacters(in: .whitespaces) : ""

        if subcommand == "rm" || subcommand == "remove" {
            await handleDirRemove(rest, dock: dock)
            return
        }

        guard let resolved = resolveExistingDirectory(trimmed) else {
            emitOperationNotice("\(ANSI.boldRed("Error:")) Directory does not exist: \(trimmed)", isError: true, dock: dock)
            return
        }
        if resolved == workingDirectory {
            emitOperationNotice("\(ANSI.dim("Already the primary working directory:")) \(CLIRuntime.abbreviatedPath(resolved))", dock: dock)
            return
        }
        if executor.additionalWorkingDirectories.contains(resolved) {
            emitOperationNotice("\(ANSI.dim("Directory already added:")) \(CLIRuntime.abbreviatedPath(resolved))", dock: dock)
            return
        }
        do {
            let added = try executor.threadService.addWorkingDirectory(resolved)
            emitOperationNotice("\(ANSI.green("✓")) Added writable directory \(ANSI.bold(CLIRuntime.abbreviatedPath(added)))", dock: dock)
        } catch {
            emitOperationNotice("\(ANSI.boldRed("Error:")) \(error.localizedDescription)", isError: true, dock: dock)
        }
    }

    private func handleDirRemove(_ query: String, dock: LiveTurnComposer? = nil) async {
        let added = executor.additionalWorkingDirectories
        guard !added.isEmpty else {
            emitOperationNotice(ANSI.dim("No additional working directories added."), dock: dock)
            return
        }

        let target: URL
        if query.isEmpty {
            let options = added.map { dir in
                PickerOption(
                    id: dir.path,
                    title: CLIRuntime.abbreviatedPath(dir),
                    detail: dir.path
                )
            }
            guard let picked = await runInteractiveTTY(dock: dock, {
                await InteractivePrompt.pickOption(
                    title: "Remove writable working directory",
                    options: options
                )
            }), let matched = added.first(where: { $0.path == picked.id }) else {
                return
            }
            target = matched
        } else if let resolved = resolveExistingDirectory(query), added.contains(resolved) {
            target = resolved
        } else if let matched = added.first(where: {
            $0.path.caseInsensitiveCompare(query) == .orderedSame
                || CLIRuntime.abbreviatedPath($0).caseInsensitiveCompare(query) == .orderedSame
                || $0.lastPathComponent.caseInsensitiveCompare(query) == .orderedSame
                || $0.path.localizedCaseInsensitiveContains(query)
        }) {
            target = matched
        } else {
            emitOperationNotice("\(ANSI.yellow("No added directory matching:")) \(query)", isError: true, dock: dock)
            return
        }

        if executor.threadService.removeWorkingDirectory(target) {
            emitOperationNotice("\(ANSI.green("✓")) Removed directory \(ANSI.bold(CLIRuntime.abbreviatedPath(target)))", dock: dock)
        }
    }

    // MARK: - /permission

    private func handlePermissionCommand(_ argument: String, dock: LiveTurnComposer? = nil) async {
        if argument.isEmpty {
            let current = executor.permissionLevel
            let options = PermissionLevel.allCases.map { level in
                PickerOption(
                    id: level.rawValue,
                    title: level.label,
                    detail: level.summary,
                    isCurrent: level == current
                )
            }
            if let picked = await runInteractiveTTY(dock: dock, {
                await InteractivePrompt.pickOption(
                    title: "Permission level (Shift+Tab cycles anytime)",
                    options: options
                )
            }), let level = PermissionLevel(argument: picked.id) {
                executor.permissionLevel = level
                emitOperationNotice("\(ANSI.green("✓")) Permission level set to \(ANSI.permissionBadge(level))", dock: dock)
                dock?.refreshDock()
            }
            return
        }

        guard let level = PermissionLevel(argument: argument) else {
            emitOperationNotice("\(ANSI.yellow("Invalid permission level:")) \(argument). Choose ask, auto, or full-access.", isError: true, dock: dock)
            return
        }
        executor.permissionLevel = level
        emitOperationNotice("\(ANSI.green("✓")) Permission level set to \(ANSI.permissionBadge(level))", dock: dock)
        dock?.refreshDock()
    }

    // MARK: - /statusline

    private func handleStatusLineCommand(_ argument: String, dock: LiveTurnComposer? = nil) async {
        let trimmed = argument.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased() == "reset" {
            CLIRuntime.resetStatusLineItems()
            statusLineItems = StatusLineItem.defaultItems
            emitOperationNotice("\(ANSI.green("✓")) Status line reset to defaults.", dock: dock)
            dock?.refreshDock()
            return
        }

        if !trimmed.isEmpty {
            let tokens = trimmed.split(whereSeparator: \.isWhitespace).map { String($0).lowercased() }
            if tokens == ["none"] || tokens == ["off"] {
                statusLineItems = []
                CLIRuntime.statusLineItems = []
                emitOperationNotice("\(ANSI.green("✓")) Status line hidden.", dock: dock)
                dock?.refreshDock()
                return
            }
            var parsed: [StatusLineItem] = []
            var invalid: [String] = []
            for token in tokens {
                if let item = StatusLineItem(persistedOrToken: token) {
                    if !parsed.contains(item) { parsed.append(item) }
                } else {
                    invalid.append(token)
                }
            }
            if !invalid.isEmpty {
                let valid = StatusLineItem.allCases.map(\.rawValue).joined(separator: ", ")
                emitOperationNotice(
                    "\(ANSI.yellow("Unknown status line item(s):")) \(invalid.joined(separator: ", "))\n"
                        + ANSI.dim("Available items: \(valid)"),
                    isError: true,
                    dock: dock
                )
                return
            }
            statusLineItems = parsed
            CLIRuntime.statusLineItems = parsed
            emitOperationNotice("\(ANSI.green("✓")) Status line updated.", dock: dock)
            dock?.refreshDock()
            return
        }

        let currentItems = statusLineItems
        let snapshot = currentStatusSnapshot(includeGitBranch: true)
        if let updated = await runInteractiveTTY(dock: dock, {
            await InteractivePrompt.configureStatusLine(
                currentItems: currentItems,
                snapshot: snapshot
            )
        }) {
            statusLineItems = updated
            CLIRuntime.statusLineItems = updated
            if updated.isEmpty {
                emitOperationNotice("\(ANSI.green("✓")) Status line hidden.", dock: dock)
            } else {
                let names = updated.map(\.label).joined(separator: ", ")
                emitOperationNotice("\(ANSI.green("✓")) Status line saved: \(ANSI.dim(names))", dock: dock)
            }
            dock?.refreshDock()
        }
    }

    // MARK: - /resume & /delete (scoped to current project by default)

    private func handleResumeCommand(_ argument: String) async {
        do {
            if !argument.isEmpty {
                let matched = try CLIRuntime.findThread(prefix: argument, project: project)
                thread = matched
                pendingDraft = nil
                let shortID = String(matched.id.uuidString.prefix(8)).lowercased()
                emitOperationNotice("\(ANSI.green("✓")) Resumed \(ANSI.bold(matched.title ?? "Untitled")) \(ANSI.dim("(\(shortID))"))")
                return
            }

            let threads = try CLIRuntime.fetchThreads(project: project, limit: 20)
            guard !threads.isEmpty else {
                emitOperationNotice(ANSI.dim("No saved conversations in \(project.title)."))
                return
            }
            let options = threads.map { item in
                let shortID = String(item.id.uuidString.prefix(8)).lowercased()
                let title = item.title ?? "(untitled)"
                return PickerOption(
                    id: item.id.uuidString,
                    title: "\(shortID)  \(title)",
                    detail: "\(item.conversation.count) msgs, \(item.displayCreatedAt)",
                    isCurrent: item.id == thread?.id
                )
            }
            if let picked = await InteractivePrompt.pickOption(
                title: "Resume conversation in \(project.title)",
                options: options
            ), let matched = threads.first(where: { $0.id.uuidString == picked.id }) {
                thread = matched
                pendingDraft = nil
                emitOperationNotice("\(ANSI.green("✓")) Resumed \(ANSI.bold(matched.title ?? "Untitled"))")
            }
        } catch {
            emitOperationNotice("\(ANSI.boldRed("Error:")) \(error.localizedDescription)", isError: true)
        }
    }

    private func handleDeleteCommand() {
        guard let activeThread = thread else {
            emitOperationNotice(ANSI.dim("No active conversation to delete."))
            return
        }
        do {
            let label = activeThread.title ?? String(activeThread.id.uuidString.prefix(8)).lowercased()
            try activeThread.deleteFromApp()
            thread = nil
            pendingDraft = nil
            emitOperationNotice("\(ANSI.green("✓")) Deleted \(ANSI.bold(label)).")
        } catch {
            emitOperationNotice("\(ANSI.boldRed("Error:")) \(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - /rewind & /compact

    private func handleRewindCommand(_ argument: String) async {
        guard let activeThread = thread else {
            emitOperationNotice(ANSI.dim("No user turn to rewind."))
            return
        }
        let userTurns: [(turnNumber: Int, message: Message)] = activeThread.conversation
            .filter { $0.role == .user }
            .enumerated()
            .map { (turnNumber: $0.offset + 1, message: $0.element) }

        guard !userTurns.isEmpty else {
            emitOperationNotice(ANSI.dim("No user turn to rewind."))
            return
        }

        let selected: (turnNumber: Int, message: Message)
        if argument.isEmpty {
            let numberWidth = String(userTurns.count).count
            let options = userTurns.map { turn -> PickerOption in
                let num = String(turn.turnNumber).padding(toLength: numberWidth, withPad: " ", startingAt: 0)
                let preview = TerminalRenderer.truncateDisplayWidth(
                    Self.rewindPreview(for: turn.message),
                    maxWidth: 100
                )
                let discardedTurns = userTurns.count - turn.turnNumber + 1
                let turnsLabel = discardedTurns == 1 ? "1 turn" : "\(discardedTurns) turns"
                var detailParts: [String] = []
                if !turn.message.files.isEmpty {
                    let count = turn.message.files.count
                    detailParts.append(count == 1 ? "1 file" : "\(count) files")
                }
                detailParts.append("discards \(turnsLabel)")
                detailParts.append(Self.formatTurnTimestamp(turn.message.createdAt))
                return PickerOption(
                    id: turn.message.id.uuidString,
                    title: "#\(num)  \(preview)",
                    detail: detailParts.joined(separator: ", ")
                )
            }
            guard let picked = await InteractivePrompt.pickOption(
                title: "Rewind conversation (discards selected turn and everything after)",
                options: options,
                initialSelection: options.count - 1
            ), let matched = userTurns.first(where: { $0.message.id.uuidString == picked.id }) else {
                return
            }
            selected = matched
        } else {
            let normalized = argument
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if normalized == "last" {
                selected = userTurns[userTurns.count - 1]
            } else {
                let numeric = normalized.hasPrefix("#") ? String(normalized.dropFirst()) : normalized
                guard let number = Int(numeric), number >= 1, number <= userTurns.count else {
                    emitOperationNotice(
                        "\(ANSI.yellow("Invalid turn:")) \(argument). Choose 1–\(userTurns.count) or run \(ANSI.bold("/rewind")) to pick interactively.",
                        isError: true
                    )
                    return
                }
                selected = userTurns[number - 1]
            }
        }

        do {
            if let draft = try await executor.threadService.rewindMessage(thread: activeThread, message: selected.message) {
                pendingDraft = Self.makeRewindDraft(from: draft)
                let discardedTurns = userTurns.count - selected.turnNumber + 1
                let turnsLabel = discardedTurns == 1 ? "1 turn" : "\(discardedTurns) turns"
                let preview = Self.rewindPreview(for: draft)
                emitOperationNotice("\(ANSI.green("✓")) Rewound to before turn #\(selected.turnNumber) (discarded \(turnsLabel)): \(ANSI.dim(TerminalRenderer.truncateInline(preview, maxLength: 80)))")
            }
        } catch {
            emitOperationNotice("\(ANSI.boldRed("Rewind failed:")) \(error.localizedDescription)", isError: true)
        }
    }

    private static func rawUserText(for message: Message) -> String {
        var text = message.content
        while text.hasPrefix("<skill_content "),
              let end = text.range(of: "</skill_content>") {
            text = String(text[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func makeRewindDraft(from draft: Message) -> (text: String, attachments: [PastedAttachment]) {
        var text = rawUserText(for: draft)
        var counts: [String: Int] = [:]
        var attachments: [PastedAttachment] = []
        var missingTokens: [String] = []
        for url in draft.files {
            let kind = CLIRuntime.attachmentKindLabel(for: url) ?? "FILE"
            let nextNumber = (counts[kind] ?? 0) + 1
            counts[kind] = nextNumber
            let placeholder = "[\(kind) #\(nextNumber)]"
            attachments.append(PastedAttachment(placeholder: placeholder, url: url))
            if !text.contains(placeholder) {
                missingTokens.append(placeholder)
            }
        }
        if !missingTokens.isEmpty {
            let prefix = missingTokens.joined(separator: " ")
            text = text.isEmpty ? prefix : "\(prefix) \(text)"
        }
        return (text, attachments)
    }

    private static func rewindPreview(for message: Message) -> String {
        let trimmed = rawUserText(for: message)
        if !trimmed.isEmpty {
            return trimmed
        }
        if !message.files.isEmpty {
            return message.files.count == 1 ? "[1 attachment]" : "[\(message.files.count) attachments]"
        }
        return "(empty)"
    }

    private static func formatTurnTimestamp(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    private func handleCompactCommand() async {
        guard let activeModel = model else {
            print(ANSI.yellow("No local model installed.\n"))
            return
        }
        guard let currentThread = thread, !currentThread.conversation.isEmpty else {
            print(ANSI.dim("No conversation to compact.\n"))
            return
        }
        do {
            print(ANSI.dim("Compacting context…"))
            let service = executor.threadService
            try await CLIRuntime.runInterruptible {
                try await service.compactContext(model: activeModel, thread: currentThread)
            }
            let usage = TerminalRenderer.tokenUsageBar(used: currentThread.tokenCount, total: activeModel.contextWindow)
            print("\(ANSI.green("✓")) Context compacted. \(usage)\n")
        } catch is CLIInterruptedError {
            print("\n\(ANSI.yellow("Interrupted."))\n")
        } catch {
            print("\(ANSI.boldRed("Compact failed:")) \(error.localizedDescription)\n")
        }
    }

    // MARK: - /voice

    private func handleVoiceCommand(_ argument: String, dock: LiveTurnComposer? = nil) {
        let normalized = argument.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let nextMode: VoiceInputMode
        if normalized.isEmpty {
            nextMode = voiceInputMode.toggled
        } else if let parsed = VoiceInputMode(argument: normalized) {
            nextMode = parsed
        } else {
            emitOperationNotice(
                "\(ANSI.yellow("Unknown voice mode:")) \(argument). Choose \(ANSI.bold("hold")) or \(ANSI.bold("toggle")), or run \(ANSI.bold("/voice")) to switch.",
                isError: true,
                dock: dock
            )
            return
        }

        voiceInputMode = nextMode
        CLIRuntime.voiceInputMode = nextMode

        let styled = "\(ANSI.green("✓")) Voice mode: \(ANSI.bold(nextMode.displayName)) \(ANSI.dim("(\(nextMode.shortHint))"))"
        if let dock {
            dock.setVoiceMode(nextMode, notice: ANSI.strip(styled))
            return
        }
        emitOperationNotice(styled)
    }

    // MARK: - /tasks & /skills

    private func printTasks(dock: LiveTurnComposer? = nil) {
        let context = ModelContainer.shared.mainContext
        let tickets = (try? context.fetch(Ticket.fetch(thread: thread, project: project))) ?? []
        guard !tickets.isEmpty else {
            emit(ANSI.dim("No tasks recorded for this project.") + "\n\n", dock: dock)
            return
        }
        var lines = [""]
        for ticket in tickets.prefix(15) {
            let statusColor: String = switch ticket.status {
            case .completed: ANSI.green(ticket.status.rawValue)
            case .working: ANSI.cyan(ticket.status.rawValue)
            case .failed: ANSI.red(ticket.status.rawValue)
            case .blocked, .paused: ANSI.yellow(ticket.status.rawValue)
            case .waiting: ANSI.dim(ticket.status.rawValue)
            }
            lines.append("  [\(statusColor)] \(ANSI.bold(ticket.title))")
            if !ticket.progress.isEmpty {
                lines.append("    \(ANSI.dim(TerminalRenderer.truncateInline(ticket.progress, maxLength: 100)))")
            }
        }
        lines.append("")
        emit(lines.joined(separator: "\n") + "\n", dock: dock)
    }

    private func printSkills(dock: LiveTurnComposer? = nil) {
        SkillManager.shared.loadSkills()
        let skills = SkillManager.shared.skills.values.sorted { $0.name < $1.name }
        guard !skills.isEmpty else {
            emit(ANSI.dim("No skills discovered.") + "\n\n", dock: dock)
            return
        }
        var lines = [""]
        for skill in skills {
            lines.append("  \(ANSI.cyan("$\(skill.name)")) — \(ANSI.dim(TerminalRenderer.truncateInline(skill.description, maxLength: 90)))")
        }
        lines.append("")
        lines.append(ANSI.dim("Mention $<skill-name> in any message to activate a skill."))
        lines.append("")
        emit(lines.joined(separator: "\n") + "\n", dock: dock)
    }

    private func handleMCPCommand(_ argument: String, dock: LiveTurnComposer? = nil) async {
        let parts = argument.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
        let subcommand = parts.first?.lowercased() ?? ""

        if subcommand == "refresh" || subcommand == "sync" {
            let target = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : nil
            let results = await CLIMCPConfig.refresh(serverID: target)
            guard !results.isEmpty else {
                let message = target.map { "No MCP server matching '\($0)' in \(CLIRuntime.abbreviatedPath(CLIMCPConfig.configFileURL))." }
                    ?? "No MCP servers configured in \(CLIRuntime.abbreviatedPath(CLIMCPConfig.configFileURL))."
                emitOperationNotice(ANSI.dim(message), dock: dock)
                return
            }
            var lines = [""]
            for result in results {
                if let count = result.toolCount {
                    lines.append("  \(ANSI.green("✓")) \(ANSI.bold(result.server.name)) (\(result.server.id)) — \(ANSI.dim("\(count) tool\(count == 1 ? "" : "s")"))")
                } else {
                    lines.append("  \(ANSI.red("✗")) \(ANSI.bold(result.server.name)) (\(result.server.id)) — \(ANSI.dim(result.error ?? "failed"))")
                }
            }
            lines.append("")
            emit(lines.joined(separator: "\n") + "\n", dock: dock)
            return
        }

        let servers = CLIMCPConfig.reload()
        guard !servers.isEmpty else {
            emit(ANSI.dim("No MCP servers configured. Add servers to \(CLIRuntime.abbreviatedPath(CLIMCPConfig.configFileURL)).") + "\n\n", dock: dock)
            return
        }
        var lines = [""]
        for server in servers {
            let summaries = MCPTool.installedToolSummaries(of: server)
            let status = MCPTool.isInstalled(server)
                ? "\(summaries.count) tool\(summaries.count == 1 ? "" : "s")"
                : "not synced"
            lines.append("  \(ANSI.cyan(server.id)) (\(server.name)) — \(ANSI.dim(status))")
        }
        lines.append("")
        lines.append(ANSI.dim("Run /mcp refresh to sync tools from \(CLIRuntime.abbreviatedPath(CLIMCPConfig.configFileURL))."))
        lines.append("")
        emit(lines.joined(separator: "\n") + "\n", dock: dock)
    }
}
