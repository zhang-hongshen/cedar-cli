import Darwin
import Foundation
import ModelCraftKit

struct PickerOption {
    let id: String
    let title: String
    let detail: String?
    let isCurrent: Bool

    init(id: String, title: String, detail: String? = nil, isCurrent: Bool = false) {
        self.id = id
        self.title = title
        self.detail = detail
        self.isCurrent = isCurrent
    }
}

struct ComposerPopupItem {
    let id: String
    let title: String
    let detail: String?
    let isCurrent: Bool
    let completionText: String?
    let submitText: String?

    init(
        id: String,
        title: String,
        detail: String? = nil,
        isCurrent: Bool = false,
        completionText: String? = nil,
        submitText: String? = nil
    ) {
        self.id = id
        self.title = title
        self.detail = detail
        self.isCurrent = isCurrent
        self.completionText = completionText
        self.submitText = submitText
    }
}

struct ComposerPopup {
    let key: String
    let header: String?
    let items: [ComposerPopupItem]
    let emptyMessage: String?
    let defaultIndex: Int
    let enterSubmits: Bool
    let actionHint: String?

    init(
        key: String,
        header: String? = nil,
        items: [ComposerPopupItem],
        emptyMessage: String? = nil,
        defaultIndex: Int = 0,
        enterSubmits: Bool = true,
        actionHint: String? = nil
    ) {
        self.key = key
        self.header = header
        self.items = items
        self.emptyMessage = emptyMessage
        self.defaultIndex = defaultIndex
        self.enterSubmits = enterSubmits
        self.actionHint = actionHint
    }
}

enum InteractivePrompt {
    fileprivate static let inputQueue = DispatchQueue(label: "com.zhanghongshen.modelcraft-cli.tty-input")

    @MainActor
    private static var cachedTerminalTheme: ComposerBoxTheme?

    fileprivate enum KeyEvent {
        case character(Character)
        case enter
        case backspace
        case delete
        case tab
        case shiftTab
        case up
        case down
        case left
        case right
        case home
        case end
        case escape
        case ctrlA
        case ctrlC
        case ctrlD
        case ctrlE
        case ctrlK
        case ctrlU
        case ctrlV
        case ctrlW
        case focusIn
        case focusOut
        case eof
    }

    // MARK: - Basic line input

    fileprivate final class LineReadCancelToken: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var writeFD: Int32

        init(writeFD: Int32) {
            self.writeFD = writeFD
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock()
            let fd = writeFD
            cancelled = true
            writeFD = -1
            lock.unlock()
            if fd >= 0 {
                var byte: UInt8 = 1
                _ = Darwin.write(fd, &byte, 1)
                Darwin.close(fd)
            }
        }

        func finish() {
            lock.lock()
            let fd = writeFD
            writeFD = -1
            lock.unlock()
            if fd >= 0 {
                Darwin.close(fd)
            }
        }
    }

    static func readLineAsync(prompt: String? = nil) async -> String? {
        if Task.isCancelled { return nil }
        if let prompt {
            writeStderr(prompt)
        }

        var pipeFDs: [Int32] = [-1, -1]
        let hasPipe = Darwin.pipe(&pipeFDs) == 0
        let wakeReadFD = hasPipe ? pipeFDs[0] : -1
        let wakeWriteFD = hasPipe ? pipeFDs[1] : -1
        let token = LineReadCancelToken(writeFD: wakeWriteFD)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                inputQueue.async {
                    defer {
                        token.finish()
                        if wakeReadFD >= 0 {
                            Darwin.close(wakeReadFD)
                        }
                    }
                    guard !token.isCancelled else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let line = readLineBlocking(wakeReadFD: wakeReadFD, token: token)
                    continuation.resume(returning: line)
                }
            }
        } onCancel: {
            token.cancel()
        }
    }

    // MARK: - Codex-Style Composer with Live Inline Popup & Right-Aligned Status Line

    @MainActor
    fileprivate static func detectTerminalTheme(fd: Int32) -> ComposerBoxTheme {
        if let cached = cachedTerminalTheme { return cached }
        guard ANSI.isColorEnabled else {
            cachedTerminalTheme = .unknown
            return .unknown
        }

        // Only probe OSC 11 if no pending user typeahead is sitting on the TTY.
        if waitReadable(fd: fd, timeoutMs: 0) == .timeout {
            writeFD(fd, "\u{001B}]11;?\u{0007}")
            var bytes: [UInt8] = []
            while bytes.count < 64, let b = readByte(fd, timeoutMs: bytes.isEmpty ? 50 : 25) {
                bytes.append(b)
                if b == 0x07 { break } // BEL
                if bytes.count >= 2 && bytes[bytes.count - 2] == 0x1B && b == 0x5C { break } // ST
            }
            if let response = String(bytes: bytes, encoding: .ascii),
               let rgbRange = response.range(of: "rgb:") {
                let tail = response[rgbRange.upperBound...]
                let cleaned = tail
                    .replacingOccurrences(of: "\u{0007}", with: "")
                    .replacingOccurrences(of: "\u{001B}\\", with: "")
                let parts = cleaned.split(separator: "/")
                if parts.count == 3,
                   let r = Int(parts[0].prefix(2), radix: 16),
                   let g = Int(parts[1].prefix(2), radix: 16),
                   let b = Int(parts[2].prefix(2), radix: 16) {
                    let luminance = 0.299 * Double(r) + 0.587 * Double(g) + 0.114 * Double(b)
                    let theme: ComposerBoxTheme = luminance >= 128 ? .light : .dark
                    cachedTerminalTheme = theme
                    return theme
                }
            }
        }

        if let colorfgbg = ProcessInfo.processInfo.environment["COLORFGBG"] {
            let parts = colorfgbg.split(separator: ";")
            if let last = parts.last, let bg = Int(last) {
                let theme: ComposerBoxTheme = (bg >= 7 && bg != 8) ? .light : .dark
                cachedTerminalTheme = theme
                return theme
            }
        }

        cachedTerminalTheme = .unknown
        return .unknown
    }

    @MainActor
    static func readComposerLine(
        placeholder: String = "Ask Anything.",
        initialText: String = "",
        initialAttachments: [PastedAttachment] = [],
        history: [String],
        sttService: STTService? = nil,
        voiceMode: VoiceInputMode = .hold,
        statusLineProvider: @escaping @MainActor () -> String,
        popupProvider: @escaping @MainActor (_ text: String, _ cursor: Int) -> ComposerPopup?,
        onCyclePermission: @escaping @MainActor () -> Void
    ) async -> (text: String, attachments: [PastedAttachment])? {
        guard isInteractiveTTY() else {
            guard let line = await readLineAsync(prompt: "\(ANSI.boldCyan("›")) ") else { return nil }
            return (line, [])
        }

        var currentStatus = statusLineProvider()

        let fd = open("/dev/tty", O_RDWR)
        guard fd >= 0 else {
            guard let line = await readLineAsync(prompt: "\(ANSI.boldCyan("›")) ") else { return nil }
            return (line, [])
        }
        defer { close(fd) }

        var original = termios()
        guard tcgetattr(fd, &original) == 0 else {
            guard let line = await readLineAsync(prompt: "\(ANSI.boldCyan("›")) ") else { return nil }
            return (line, [])
        }
        var raw = original
        raw.c_lflag &= ~UInt(ICANON | ECHO | ISIG | IEXTEN)
        raw.c_iflag &= ~UInt(IXON | ICRNL)
        raw.c_cc.16 = 1 // VMIN
        raw.c_cc.17 = 0 // VTIME
        tcsetattr(fd, TCSADRAIN, &raw)
        defer { tcsetattr(fd, TCSADRAIN, &original) }

        let theme = detectTerminalTheme(fd: fd)
        let voiceController = sttService.map { VoiceComposerController(sttService: $0, mode: voiceMode) }
        let fnMonitor: FnKeyMonitor? = voiceController != nil ? FnKeyMonitor(mode: voiceMode) : nil
        if fnMonitor != nil {
            writeFD(fd, "\u{001B}[?1004h")
        }
        var composerActive = true
        defer {
            composerActive = false
            fnMonitor?.isVoiceActive = nil
            fnMonitor?.canStopVoice = nil
            fnMonitor?.onStartRecording = nil
            fnMonitor?.onStopRecording = nil
            fnMonitor?.stop()
            if fnMonitor != nil {
                writeFD(fd, "\u{001B}[?1004l")
            }
            writeFD(fd, "\u{001B}[?25h")
            voiceController?.onUpdate = nil
            voiceController?.onTranscript = nil
            voiceController?.cancel()
        }

        var chars: [Character] = Array(initialText)
        var cursor = chars.count
        var historyIndex: Int? = nil
        var savedDraft: [Character] = []
        var pastedAttachments: [PastedAttachment] = initialAttachments
        var attachmentCounts: [String: Int] = [:]
        for item in initialAttachments {
            let trimmed = item.placeholder.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            if let kind = trimmed.split(separator: " ").first.map(String.init) {
                attachmentCounts[kind, default: 0] += 1
            }
        }
        var lastCursorRowOffset = 0

        var activePopup: ComposerPopup? = nil
        var activePopupKey: String? = nil
        var popupSelected = 0
        var popupScrollOffset = 0
        var popupDismissedText: String? = initialText.isEmpty ? nil : initialText

        func terminalSize() -> (cols: Int, rows: Int) {
            var ws = winsize()
            if ioctl(fd, TIOCGWINSZ, &ws) == 0 {
                let cols = ws.ws_col > 20 ? Int(ws.ws_col) : 80
                let rows = ws.ws_row > 8 ? Int(ws.ws_row) : 24
                return (cols, rows)
            }
            return (80, 24)
        }

        func refreshPopup() {
            let text = String(chars)
            if let dismissed = popupDismissedText, dismissed == text {
                activePopup = nil
                activePopupKey = nil
                return
            }
            popupDismissedText = nil

            let next = popupProvider(text, cursor)
            guard let next else {
                activePopup = nil
                activePopupKey = nil
                popupSelected = 0
                popupScrollOffset = 0
                return
            }

            let previousSelectedID: String?
            if activePopupKey == next.key,
               let prev = activePopup,
               popupSelected >= 0,
               popupSelected < prev.items.count {
                previousSelectedID = prev.items[popupSelected].id
            } else {
                previousSelectedID = nil
            }

            activePopup = next
            if activePopupKey != next.key {
                activePopupKey = next.key
                popupSelected = next.items.isEmpty ? 0 : min(max(next.defaultIndex, 0), next.items.count - 1)
                popupScrollOffset = 0
            } else if let prevID = previousSelectedID,
                      let keptIdx = next.items.firstIndex(where: { $0.id == prevID }) {
                popupSelected = keptIdx
            } else {
                popupSelected = next.items.isEmpty ? 0 : min(max(next.defaultIndex, 0), next.items.count - 1)
                popupScrollOffset = 0
            }
        }

        func layoutInputRows(innerCols: Int) -> (rows: [String], cursorRow: Int, cursorCol: Int) {
            var rows: [String] = []
            var currentRow = ""
            var currentWidth = 0
            var cursorVisualRow = 0
            var cursorVisualCol = 0

            for idx in 0...chars.count {
                if idx == cursor {
                    cursorVisualRow = rows.count
                    cursorVisualCol = currentWidth
                }
                guard idx < chars.count else { break }
                let ch = chars[idx]
                if ch == "\n" || ch == "\r" {
                    rows.append(currentRow)
                    currentRow = ""
                    currentWidth = 0
                    continue
                }
                let chWidth = ANSI.charDisplayWidth(ch)
                if currentWidth + chWidth > innerCols && currentWidth > 0 {
                    rows.append(currentRow)
                    currentRow = String(ch)
                    currentWidth = chWidth
                } else {
                    currentRow.append(ch)
                    currentWidth += chWidth
                }
            }
            rows.append(currentRow)
            return (rows, cursorVisualRow, cursorVisualCol)
        }

        func renderBoxRow(
            boxWidth: Int,
            isFirstLine: Bool,
            content: String,
            isPlaceholder: Bool
        ) -> String {
            let contentWidth = ANSI.displayWidth(content)
            let trailing = String(repeating: " ", count: max(0, boxWidth - 3 - contentWidth))

            switch theme {
            case .light:
                let bg = ANSI.bgCode(243, 244, 246)
                let pad = "\u{001B}[\(bg)m"
                let chevron = isFirstLine
                    ? "\u{001B}[1;\(ANSI.fgCode(31, 41, 55));\(bg)m›"
                    : "\(pad) "
                let textStyle = isPlaceholder
                    ? "\u{001B}[22;\(ANSI.fgCode(140, 149, 162));\(bg)m"
                    : "\u{001B}[22;39;\(bg)m"
                return "\(pad) \(chevron)\(pad) \(textStyle)\(content)\(pad)\(trailing)\u{001B}[0m"

            case .dark:
                let bg = ANSI.bgCode(36, 40, 50)
                let pad = "\u{001B}[\(bg)m"
                let chevron = isFirstLine
                    ? "\u{001B}[1;\(ANSI.fgCode(245, 132, 58));\(bg)m›"
                    : "\(pad) "
                let textStyle = isPlaceholder
                    ? "\u{001B}[22;\(ANSI.fgCode(123, 132, 148));\(bg)m"
                    : "\u{001B}[22;39;\(bg)m"
                return "\(pad) \(chevron)\(pad) \(textStyle)\(content)\(pad)\(trailing)\u{001B}[0m"

            case .unknown:
                let prefix = isFirstLine ? " \(ANSI.boldCyan("›")) " : "   "
                let body = isPlaceholder ? ANSI.dim(content) : content
                return prefix + body
            }
        }

        func renderStyledBoxRow(
            boxWidth: Int,
            isFirstLine: Bool,
            row: VoiceBoxRow
        ) -> String {
            let trailing = String(repeating: " ", count: max(0, boxWidth - 3 - row.plainWidth))
            switch theme {
            case .light:
                let bg = ANSI.bgCode(243, 244, 246)
                let pad = "\u{001B}[\(bg)m"
                let chevron = isFirstLine
                    ? "\u{001B}[1;\(ANSI.fgCode(31, 41, 55));\(bg)m›"
                    : "\(pad) "
                return "\(pad) \(chevron)\(pad) \(row.styledContent)\(pad)\(trailing)\u{001B}[0m"

            case .dark:
                let bg = ANSI.bgCode(36, 40, 50)
                let pad = "\u{001B}[\(bg)m"
                let chevron = isFirstLine
                    ? "\u{001B}[1;\(ANSI.fgCode(245, 132, 58));\(bg)m›"
                    : "\(pad) "
                return "\(pad) \(chevron)\(pad) \(row.styledContent)\(pad)\(trailing)\u{001B}[0m"

            case .unknown:
                let prefix = isFirstLine ? " \(ANSI.boldCyan("›")) " : "   "
                return prefix + row.styledContent
            }
        }

        func renderBoxPaddingRow(boxWidth: Int) -> String {
            switch theme {
            case .light:
                return "\u{001B}[\(ANSI.bgCode(243, 244, 246))m\(String(repeating: " ", count: boxWidth))\u{001B}[0m"
            case .dark:
                return "\u{001B}[\(ANSI.bgCode(36, 40, 50))m\(String(repeating: " ", count: boxWidth))\u{001B}[0m"
            case .unknown:
                return ANSI.dim(String(repeating: "─", count: boxWidth))
            }
        }

        var needsNoticeClearRedraw = false

        func redraw() {
            guard composerActive else { return }
            needsNoticeClearRedraw = false
            let (cols, rows) = terminalSize()
            let boxWidth = max(24, cols - 1)
            let innerCols = max(10, boxWidth - 4)

            let layout = layoutInputRows(innerCols: innerCols)
            let voiceActive = voiceController?.isActive == true
            let voiceBoxRows = voiceController?.renderBoxRows(innerCols: innerCols, theme: theme)
            var renderedRows: [String] = []

            // Codex-style padded composer box
            renderedRows.append(renderBoxPaddingRow(boxWidth: boxWidth))
            if chars.isEmpty {
                if let voiceBoxRows, !voiceBoxRows.isEmpty {
                    for (idx, voiceRow) in voiceBoxRows.enumerated() {
                        renderedRows.append(renderStyledBoxRow(
                            boxWidth: boxWidth,
                            isFirstLine: idx == 0,
                            row: voiceRow
                        ))
                    }
                } else {
                    let voiceHintSuffix = voiceMode == .hold ? "(Hold Fn to speak)" : "(Press Fn to speak)"
                    let voiceHintPlaceholder = "\(placeholder) \(voiceHintSuffix)"
                    let effectivePlaceholder = (voiceController != nil && ANSI.displayWidth(voiceHintPlaceholder) <= innerCols)
                        ? voiceHintPlaceholder
                        : placeholder
                    let clippedPlaceholder = TerminalRenderer.truncateDisplayWidth(effectivePlaceholder, maxWidth: innerCols)
                    renderedRows.append(renderBoxRow(
                        boxWidth: boxWidth,
                        isFirstLine: true,
                        content: clippedPlaceholder,
                        isPlaceholder: true
                    ))
                }
            } else {
                for (rowIdx, rowText) in layout.rows.enumerated() {
                    renderedRows.append(renderBoxRow(
                        boxWidth: boxWidth,
                        isFirstLine: rowIdx == 0,
                        content: rowText,
                        isPlaceholder: false
                    ))
                }
                if let voiceBoxRows, !voiceBoxRows.isEmpty {
                    for voiceRow in voiceBoxRows {
                        renderedRows.append(renderStyledBoxRow(
                            boxWidth: boxWidth,
                            isFirstLine: false,
                            row: voiceRow
                        ))
                    }
                }
            }
            renderedRows.append(renderBoxPaddingRow(boxWidth: boxWidth))

            // Live inline popup OR footer status line (never replaced by voice state)
            if !voiceActive, let popup = activePopup {
                let maxVisible = max(3, min(8, rows - layout.rows.count - 6))
                renderedRows.append(contentsOf: renderPopupRows(
                    popup: popup,
                    selected: popupSelected,
                    scrollOffset: &popupScrollOffset,
                    boxWidth: boxWidth,
                    maxVisible: maxVisible
                ))
            } else {
                let leftHintPlain = " ? for shortcuts"
                let leftHintWidth = ANSI.displayWidth(leftHintPlain)
                if !currentStatus.isEmpty {
                    let truncatedStatus = truncateToDisplayWidth(currentStatus, maxWidth: boxWidth)
                    let statusWidth = ANSI.displayWidth(truncatedStatus)
                    if leftHintWidth + 2 + statusWidth <= boxWidth {
                        let gap = String(repeating: " ", count: boxWidth - leftHintWidth - statusWidth)
                        renderedRows.append("\(ANSI.dim(leftHintPlain))\(gap)\(truncatedStatus)")
                    } else {
                        let pad = String(repeating: " ", count: max(0, boxWidth - statusWidth))
                        renderedRows.append("\(pad)\(truncatedStatus)")
                    }
                } else {
                    renderedRows.append(ANSI.dim(leftHintPlain))
                }
            }

            var frame = "\u{001B}[?2026h"
            if lastCursorRowOffset > 0 {
                frame += "\u{001B}[\(lastCursorRowOffset)A"
            }
            frame += "\r\u{001B}[J"
            frame += renderedRows.joined(separator: "\n")

            let totalRows = renderedRows.count
            let targetRow = 1 + layout.cursorRow
            let targetCol = 3 + layout.cursorCol
            let upRows = (totalRows - 1) - targetRow
            if upRows > 0 {
                frame += "\u{001B}[\(upRows)A"
            }
            frame += "\r"
            if targetCol > 0 {
                frame += "\u{001B}[\(targetCol)C"
            }
            frame += voiceActive ? "\u{001B}[?25l" : "\u{001B}[?25h"
            frame += "\u{001B}[?2026l"

            writeFD(fd, frame)
            lastCursorRowOffset = targetRow
        }

        func clearComposer() {
            var frame = "\u{001B}[?2026h"
            if lastCursorRowOffset > 0 {
                frame += "\u{001B}[\(lastCursorRowOffset)A"
            }
            frame += "\r\u{001B}[J\u{001B}[?25h\u{001B}[?2026l"
            writeFD(fd, frame)
            lastCursorRowOffset = 0
        }

        func applyCompletion(_ text: String) {
            chars = Array(text)
            cursor = chars.count
            historyIndex = nil
            popupDismissedText = nil
            refreshPopup()
            redraw()
        }

        voiceController?.onUpdate = {
            guard composerActive else { return }
            redraw()
        }
        voiceController?.onTranscript = { transcript in
            guard composerActive else { return }
            VoiceComposerController.insertTranscript(transcript, into: &chars, cursor: &cursor)
            historyIndex = nil
            popupDismissedText = nil
            refreshPopup()
            redraw()
        }
        fnMonitor?.isVoiceActive = {
            voiceController?.isActive == true
        }
        fnMonitor?.canStopVoice = {
            voiceController?.canStop == true
        }
        fnMonitor?.onStartRecording = {
            guard composerActive else { return }
            voiceController?.start()
        }
        fnMonitor?.onStopRecording = {
            guard composerActive else { return }
            voiceController?.stop()
        }

        refreshPopup()
        redraw()
        fnMonitor?.start()

        while true {
            let key = await readKeyAsync(fd: fd)
            switch key {
            case .focusIn:
                fnMonitor?.setTerminalFocused(true)
                continue
            case .focusOut:
                fnMonitor?.setTerminalFocused(false)
                continue
            default:
                fnMonitor?.noteTTYActivity()
            }

            if let voiceController, voiceController.isActive {
                switch key {
                case .enter:
                    if voiceController.canStop {
                        fnMonitor?.cancelActiveInteraction()
                        voiceController.stop()
                    }
                case .escape, .ctrlC:
                    fnMonitor?.cancelActiveInteraction()
                    voiceController.cancel()
                case .ctrlD, .eof:
                    fnMonitor?.cancelActiveInteraction()
                    voiceController.cancel()
                    clearComposer()
                    return nil
                default:
                    continue
                }
                continue
            }

            let hadVoiceNotice = voiceController?.transientNotice != nil
            if hadVoiceNotice {
                voiceController?.clearNotice()
                needsNoticeClearRedraw = true
            }

            switch key {
            case .focusIn, .focusOut:
                break

            case .enter:
                if let popup = activePopup,
                   !popup.items.isEmpty,
                   popupSelected >= 0,
                   popupSelected < popup.items.count {
                    let item = popup.items[popupSelected]
                    if popup.enterSubmits, let submit = item.submitText {
                        clearComposer()
                        let activeAttachments = pastedAttachments.filter { submit.contains($0.placeholder) }
                        return (submit, activeAttachments)
                    } else if let completion = item.completionText {
                        applyCompletion(completion)
                        continue
                    } else {
                        continue
                    }
                }
                clearComposer()
                let finalText = String(chars)
                let activeAttachments = pastedAttachments.filter { finalText.contains($0.placeholder) }
                return (finalText, activeAttachments)

            case .tab:
                if let popup = activePopup, !popup.items.isEmpty {
                    if popupSelected >= 0,
                       popupSelected < popup.items.count,
                       let completion = popup.items[popupSelected].completionText {
                        applyCompletion(completion)
                    }
                } else {
                    chars.insert(" ", at: cursor)
                    cursor += 1
                    refreshPopup()
                    redraw()
                }

            case .shiftTab:
                onCyclePermission()
                currentStatus = statusLineProvider()
                refreshPopup()
                redraw()

            case .ctrlV:
                switch CLIRuntime.readClipboardPaste(existingCounts: &attachmentCounts) {
                case .attachments(let items):
                    pastedAttachments.append(contentsOf: items)
                    let tokenText = items.map(\.placeholder).joined(separator: " ")
                    let needsLeadingSpace = cursor > 0 && !chars[cursor - 1].isWhitespace
                    let insertion = Array((needsLeadingSpace ? " " : "") + tokenText + " ")
                    chars.insert(contentsOf: insertion, at: cursor)
                    cursor += insertion.count
                    refreshPopup()
                    redraw()
                case .text(let pasted):
                    let insertion = Array(pasted)
                    chars.insert(contentsOf: insertion, at: cursor)
                    cursor += insertion.count
                    refreshPopup()
                    redraw()
                case .empty:
                    break
                }

            case .character(let ch):
                chars.insert(ch, at: cursor)
                cursor += 1
                refreshPopup()
                redraw()

            case .backspace:
                if cursor > 0 {
                    // Delete an entire `[IMAGE #1]` placeholder token in one keystroke if cursor is right after it.
                    let prefixString = String(chars.prefix(cursor))
                    if let matched = pastedAttachments.first(where: { prefixString.hasSuffix($0.placeholder) }) {
                        let count = matched.placeholder.count
                        chars.removeSubrange((cursor - count)..<cursor)
                        cursor -= count
                    } else {
                        chars.remove(at: cursor - 1)
                        cursor -= 1
                    }
                    refreshPopup()
                    redraw()
                }

            case .delete:
                if cursor < chars.count {
                    chars.remove(at: cursor)
                    refreshPopup()
                    redraw()
                }

            case .left:
                if cursor > 0 {
                    cursor -= 1
                    refreshPopup()
                    redraw()
                }

            case .right:
                if cursor < chars.count {
                    cursor += 1
                    refreshPopup()
                    redraw()
                }

            case .home, .ctrlA:
                cursor = 0
                refreshPopup()
                redraw()

            case .end, .ctrlE:
                cursor = chars.count
                refreshPopup()
                redraw()

            case .ctrlU:
                if cursor > 0 {
                    chars.removeFirst(cursor)
                    cursor = 0
                    refreshPopup()
                    redraw()
                }

            case .ctrlK:
                if cursor < chars.count {
                    chars.removeSubrange(cursor..<chars.count)
                    refreshPopup()
                    redraw()
                }

            case .ctrlW:
                if cursor > 0 {
                    var idx = cursor
                    while idx > 0 && chars[idx - 1].isWhitespace { idx -= 1 }
                    while idx > 0 && !chars[idx - 1].isWhitespace { idx -= 1 }
                    chars.removeSubrange(idx..<cursor)
                    cursor = idx
                    refreshPopup()
                    redraw()
                }

            case .up:
                if let popup = activePopup, !popup.items.isEmpty {
                    popupSelected = (popupSelected - 1 + popup.items.count) % popup.items.count
                    redraw()
                    break
                }
                guard !history.isEmpty else { break }
                if let current = historyIndex {
                    if current > 0 {
                        historyIndex = current - 1
                        chars = Array(history[historyIndex!])
                        cursor = chars.count
                        refreshPopup()
                        redraw()
                    }
                } else {
                    savedDraft = chars
                    historyIndex = history.count - 1
                    chars = Array(history[historyIndex!])
                    cursor = chars.count
                    refreshPopup()
                    redraw()
                }

            case .down:
                if let popup = activePopup, !popup.items.isEmpty {
                    popupSelected = (popupSelected + 1) % popup.items.count
                    redraw()
                    break
                }
                guard let current = historyIndex else { break }
                if current + 1 < history.count {
                    historyIndex = current + 1
                    chars = Array(history[historyIndex!])
                } else {
                    historyIndex = nil
                    chars = savedDraft
                }
                cursor = chars.count
                refreshPopup()
                redraw()

            case .ctrlC:
                if !chars.isEmpty {
                    chars.removeAll()
                    pastedAttachments.removeAll()
                    attachmentCounts.removeAll()
                    cursor = 0
                    historyIndex = nil
                    popupDismissedText = nil
                    refreshPopup()
                    redraw()
                } else if activePopup != nil {
                    popupDismissedText = ""
                    refreshPopup()
                    redraw()
                }

            case .ctrlD:
                if chars.isEmpty {
                    clearComposer()
                    return nil
                } else if cursor < chars.count {
                    chars.remove(at: cursor)
                    refreshPopup()
                    redraw()
                }

            case .escape:
                if activePopup != nil {
                    popupDismissedText = String(chars)
                    refreshPopup()
                    redraw()
                }

            case .eof:
                clearComposer()
                return nil
            }

            if needsNoticeClearRedraw {
                redraw()
            }
        }
    }

    // MARK: - Interactive Single-Option Picker

    @MainActor
    static func pickOption(
        title: String,
        options: [PickerOption],
        initialSelection: Int? = nil,
        hint: String = "↑/↓ move · Enter select · Esc cancel"
    ) async -> PickerOption? {
        guard !options.isEmpty else { return nil }

        guard isInteractiveTTY() else {
            writeStderr("\n  \(ANSI.bold(title))\n")
            for (index, option) in options.enumerated() {
                let marker = option.isCurrent ? ANSI.green("●") : " "
                let detail = option.detail.map { "  \(ANSI.dim($0))" } ?? ""
                writeStderr("  \(marker) \(ANSI.cyan("\(index + 1).")) \(option.title)\(detail)\n")
            }
            guard let raw = await readLineAsync(prompt: "  \(ANSI.dim("Select number or Enter to cancel")) > ") else {
                return nil
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let idx = Int(trimmed), idx >= 1, idx <= options.count {
                return options[idx - 1]
            }
            return nil
        }

        let fd = open("/dev/tty", O_RDWR)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var original = termios()
        guard tcgetattr(fd, &original) == 0 else { return nil }
        var raw = original
        raw.c_lflag &= ~UInt(ICANON | ECHO | ISIG)
        raw.c_iflag &= ~UInt(IXON | ICRNL)
        raw.c_cc.16 = 1
        raw.c_cc.17 = 0
        tcsetattr(fd, TCSADRAIN, &raw)
        defer {
            writeFD(fd, "\u{001B}[?25h")
            tcsetattr(fd, TCSADRAIN, &original)
        }

        func terminalSize() -> (cols: Int, rows: Int) {
            var ws = winsize()
            if ioctl(fd, TIOCGWINSZ, &ws) == 0 {
                let cols = ws.ws_col > 10 ? Int(ws.ws_col) : 80
                let rows = ws.ws_row > 6 ? Int(ws.ws_row) : 24
                return (cols, rows)
            }
            return (80, 24)
        }

        var selected = initialSelection.map { min(max($0, 0), options.count - 1) }
            ?? options.firstIndex(where: \.isCurrent)
            ?? 0
        var scrollOffset = 0
        var renderedLines = 0

        func render() {
            let (cols, rows) = terminalSize()
            let maxLineWidth = max(20, cols - 1)
            let maxVisible = max(3, min(options.count, rows - 4))
            if selected < scrollOffset {
                scrollOffset = selected
            } else if selected >= scrollOffset + maxVisible {
                scrollOffset = selected - maxVisible + 1
            }
            scrollOffset = min(max(scrollOffset, 0), max(0, options.count - maxVisible))

            var lines: [String] = []
            lines.append("   \(ANSI.bold(TerminalRenderer.truncateDisplayWidth(title, maxWidth: max(4, maxLineWidth - 3))))")

            let visibleEnd = min(options.count, scrollOffset + maxVisible)
            for idx in scrollOffset..<visibleEnd {
                let option = options[idx]
                let focused = idx == selected
                let pointer = focused ? ANSI.boldCyan("❯") : " "
                let currentDot = option.isCurrent ? ANSI.green("● ") : ""
                let prefixWidth = 3 + (option.isCurrent ? 2 : 0)
                let remaining = max(10, maxLineWidth - prefixWidth)

                let titleText: String
                let detailText: String
                if let detail = option.detail, !detail.isEmpty {
                    let detailWidth = ANSI.displayWidth(detail)
                    if detailWidth + 6 < remaining {
                        let clipped = TerminalRenderer.truncateDisplayWidth(
                            option.title,
                            maxWidth: remaining - detailWidth - 2
                        )
                        titleText = focused ? ANSI.bold(clipped) : clipped
                        detailText = "  \(ANSI.dim(detail))"
                    } else {
                        let clipped = TerminalRenderer.truncateDisplayWidth(option.title, maxWidth: remaining)
                        titleText = focused ? ANSI.bold(clipped) : clipped
                        detailText = ""
                    }
                } else {
                    let clipped = TerminalRenderer.truncateDisplayWidth(option.title, maxWidth: remaining)
                    titleText = focused ? ANSI.bold(clipped) : clipped
                    detailText = ""
                }
                lines.append(" \(pointer) \(currentDot)\(titleText)\(detailText)")
            }

            lines.append("   \(ANSI.dim(TerminalRenderer.truncateDisplayWidth(hint, maxWidth: max(4, maxLineWidth - 3))))")

            var frame = "\u{001B}[?2026h"
            if renderedLines > 0 {
                frame += "\u{001B}[\(renderedLines)A\r\u{001B}[J"
            }
            frame += lines.joined(separator: "\n") + "\n"
            frame += "\u{001B}[?2026l"
            writeFD(fd, frame)
            renderedLines = lines.count
        }

        writeFD(fd, "\u{001B}[?25l\n")
        render()

        while true {
            let key = await readKeyAsync(fd: fd)
            switch key {
            case .up, .character("k"):
                selected = (selected - 1 + options.count) % options.count
                render()
            case .down, .character("j"):
                selected = (selected + 1) % options.count
                render()
            case .home:
                selected = 0
                render()
            case .end:
                selected = options.count - 1
                render()
            case .enter:
                if renderedLines > 0 {
                    writeFD(fd, "\u{001B}[\(renderedLines + 1)A\r\u{001B}[J")
                }
                return options[selected]
            case .escape, .ctrlC, .ctrlD, .eof, .character("q"):
                if renderedLines > 0 {
                    writeFD(fd, "\u{001B}[\(renderedLines + 1)A\r\u{001B}[J")
                }
                return nil
            default:
                continue
            }
        }
    }

    // MARK: - Codex-Style /statusline Interactive Configurator

    @MainActor
    static func configureStatusLine(
        currentItems: [StatusLineItem],
        snapshot: StatusLineSnapshot
    ) async -> [StatusLineItem]? {
        // Order: enabled items in their saved order, followed by disabled items in enum order.
        var orderedItems = currentItems
        for item in StatusLineItem.allCases where !orderedItems.contains(item) {
            orderedItems.append(item)
        }
        var enabled = Set(currentItems)

        guard isInteractiveTTY() else {
            writeStderr("\n  \(ANSI.bold("Status line items"))\n")
            for item in orderedItems {
                let mark = enabled.contains(item) ? ANSI.green("[x]") : ANSI.dim("[ ]")
                writeStderr("  \(mark) \(ANSI.cyan(item.label)) — \(ANSI.dim(item.description))\n")
            }
            writeStderr("  \(ANSI.dim("Run `/statusline <item1> <item2> ...` or `/statusline reset` to configure."))\n\n")
            return nil
        }

        let fd = open("/dev/tty", O_RDWR)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var original = termios()
        guard tcgetattr(fd, &original) == 0 else { return nil }
        var raw = original
        raw.c_lflag &= ~UInt(ICANON | ECHO | ISIG)
        raw.c_iflag &= ~UInt(IXON | ICRNL)
        raw.c_cc.16 = 1
        raw.c_cc.17 = 0
        tcsetattr(fd, TCSADRAIN, &raw)
        defer {
            writeFD(fd, "\u{001B}[?25h")
            tcsetattr(fd, TCSADRAIN, &original)
        }

        var cursor = 0
        var renderedLines = 0

        func activeItems() -> [StatusLineItem] {
            orderedItems.filter { enabled.contains($0) }
        }

        func terminalWidth() -> Int {
            var ws = winsize()
            if ioctl(fd, TIOCGWINSZ, &ws) == 0, ws.ws_col > 20 {
                return Int(ws.ws_col)
            }
            return 80
        }

        func render() {
            let maxLineWidth = max(24, terminalWidth() - 1)
            var lines: [String] = []
            lines.append("  \(ANSI.bold(TerminalRenderer.truncateDisplayWidth("Configure status line", maxWidth: max(4, maxLineWidth - 2))))")
            for (idx, item) in orderedItems.enumerated() {
                let focused = idx == cursor
                let pointer = focused ? ANSI.boldCyan("❯") : " "
                let check = enabled.contains(item) ? ANSI.green("[x]") : ANSI.dim("[ ]")
                let padded = item.label.padding(toLength: 19, withPad: " ", startingAt: 0)
                let label = focused ? ANSI.bold(padded) : padded
                // "  ❯ [x] " (8 cols) + label (19 cols) + " " (1 col) = 28 cols
                let descBudget = maxLineWidth - 28
                if descBudget >= 6 {
                    let clippedDesc = TerminalRenderer.truncateDisplayWidth(item.description, maxWidth: descBudget)
                    lines.append("  \(pointer) \(check) \(label) \(ANSI.dim(clippedDesc))")
                } else {
                    let clippedLabel = TerminalRenderer.truncateDisplayWidth(item.label, maxWidth: max(4, maxLineWidth - 8))
                    let styledLabel = focused ? ANSI.bold(clippedLabel) : clippedLabel
                    lines.append("  \(pointer) \(check) \(styledLabel)")
                }
            }
            let rawPreview = TerminalRenderer.renderStatusLine(items: activeItems(), snapshot: snapshot)
            let previewBudget = max(6, maxLineWidth - 11) // "  Preview: " = 11 cols
            let previewText = rawPreview.isEmpty
                ? ANSI.dim("(hidden)")
                : truncateToDisplayWidth(rawPreview, maxWidth: previewBudget)
            lines.append("")
            lines.append("  \(ANSI.dim("Preview:")) \(previewText)")
            let hintText = TerminalRenderer.truncateDisplayWidth(
                "↑/↓ move · Space toggle · ←/→ reorder · r reset · Enter save · Esc cancel",
                maxWidth: max(6, maxLineWidth - 2)
            )
            lines.append("  \(ANSI.dim(hintText))")

            var frame = "\u{001B}[?2026h"
            if renderedLines > 0 {
                frame += "\u{001B}[\(renderedLines)A\r\u{001B}[J"
            }
            frame += lines.joined(separator: "\n") + "\n"
            frame += "\u{001B}[?2026l"
            writeFD(fd, frame)
            renderedLines = lines.count
        }

        writeFD(fd, "\u{001B}[?25l\n")
        render()

        while true {
            let key = await readKeyAsync(fd: fd)
            switch key {
            case .up, .character("k"):
                cursor = (cursor - 1 + orderedItems.count) % orderedItems.count
                render()
            case .down, .character("j"):
                cursor = (cursor + 1) % orderedItems.count
                render()
            case .character(" "):
                let item = orderedItems[cursor]
                if enabled.contains(item) {
                    enabled.remove(item)
                } else {
                    enabled.insert(item)
                }
                render()
            case .left, .character("["):
                if cursor > 0 {
                    orderedItems.swapAt(cursor, cursor - 1)
                    cursor -= 1
                    render()
                }
            case .right, .character("]"):
                if cursor + 1 < orderedItems.count {
                    orderedItems.swapAt(cursor, cursor + 1)
                    cursor += 1
                    render()
                }
            case .character("r"):
                orderedItems = StatusLineItem.defaultItems
                for item in StatusLineItem.allCases where !orderedItems.contains(item) {
                    orderedItems.append(item)
                }
                enabled = Set(StatusLineItem.defaultItems)
                cursor = 0
                render()
            case .enter:
                if renderedLines > 0 {
                    writeFD(fd, "\u{001B}[\(renderedLines + 1)A\r\u{001B}[J")
                }
                return activeItems()
            case .escape, .ctrlC, .ctrlD, .eof, .character("q"):
                if renderedLines > 0 {
                    writeFD(fd, "\u{001B}[\(renderedLines + 1)A\r\u{001B}[J")
                }
                return nil
            default:
                continue
            }
        }
    }

    // MARK: - Tool Approvals & User Input Prompts

    @MainActor
    static func askApproval(
        _ request: ToolApprovalRequest,
        rawPatch: String? = nil
    ) async -> ToolApprovalDecision {
        writeStderr("\n\(ANSI.boldYellow("⚠ Approval required"))  \(ANSI.bold(request.toolName))\n")
        writeStderr("  \(request.title)\n")
        if let rawPatch, !rawPatch.isEmpty {
            let formatted = TerminalRenderer.formatPatchDiff(rawPatch)
            for line in formatted.components(separatedBy: .newlines) {
                writeStderr("  \(line)\n")
            }
        } else if let detail = request.detail, !detail.isEmpty {
            for line in detail.components(separatedBy: .newlines).prefix(20) {
                writeStderr("  \(ANSI.cyan(line))\n")
            }
        }

        let options = request.allowsAlways
            ? "[\(ANSI.boldGreen("y"))] Allow once  [\(ANSI.boldCyan("a"))] Always allow  [\(ANSI.boldRed("n"))] Deny"
            : "[\(ANSI.boldGreen("y"))] Allow once  [\(ANSI.boldRed("n"))] Deny"

        while !Task.isCancelled {
            guard let input = await readLineAsync(prompt: "  \(options) > ") else {
                return .deny
            }
            switch input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "y", "yes":
                return .allowOnce
            case "a" where request.allowsAlways, "always" where request.allowsAlways:
                return .alwaysAllow
            case "n", "no", "":
                return .deny
            default:
                writeStderr("  \(ANSI.dim("Enter y, \(request.allowsAlways ? "a, " : "")or n."))\n")
            }
        }
        return .deny
    }

    @MainActor
    static func askUserInput(
        _ request: RequestUserInput,
        workingDirectory: URL
    ) async -> [UserInputAnswer] {
        writeStderr("\n\(ANSI.boldCyan("? Input requested"))\n")
        var answers: [UserInputAnswer] = []

        for field in request.fields {
            guard !Task.isCancelled else { return answers }
            writeStderr("\n  \(ANSI.bold(field.label))\n")
            if let description = field.description, !description.isEmpty {
                writeStderr("  \(ANSI.dim(description))\n")
            }

            switch field.type {
            case .singleChoice:
                let options = field.options ?? []
                for (index, option) in options.enumerated() {
                    let badge = option.id == field.recommendedOptionID ? " " + ANSI.green("(recommended)") : ""
                    let desc = option.description.map { " — " + ANSI.dim($0) } ?? ""
                    writeStderr("    \(ANSI.cyan("\(index + 1).")) \(option.label)\(badge)\(desc)\n")
                }
                let hint = field.allowsCustomAnswer == true
                    ? "Number or custom answer (blank to skip)"
                    : "Number (blank to skip)"
                let raw = (await readLineAsync(prompt: "  \(ANSI.dim(hint)) > ") ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if raw.isEmpty {
                    answers.append(UserInputAnswer(fieldID: field.id, values: []))
                } else if let idx = Int(raw), idx >= 1, idx <= options.count {
                    answers.append(UserInputAnswer(fieldID: field.id, values: [options[idx - 1].id]))
                } else if let matched = options.first(where: { $0.id.caseInsensitiveCompare(raw) == .orderedSame }) {
                    answers.append(UserInputAnswer(fieldID: field.id, values: [matched.id]))
                } else if field.allowsCustomAnswer == true {
                    answers.append(UserInputAnswer(fieldID: field.id, values: [raw]))
                } else {
                    answers.append(UserInputAnswer(fieldID: field.id, values: []))
                }

            case .multipleChoice:
                let options = field.options ?? []
                for (index, option) in options.enumerated() {
                    let badge = option.id == field.recommendedOptionID ? " " + ANSI.green("(recommended)") : ""
                    let desc = option.description.map { " — " + ANSI.dim($0) } ?? ""
                    writeStderr("    \(ANSI.cyan("\(index + 1).")) \(option.label)\(badge)\(desc)\n")
                }
                let raw = (await readLineAsync(prompt: "  \(ANSI.dim("Comma-separated numbers (blank to skip)")) > ") ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if raw.isEmpty {
                    answers.append(UserInputAnswer(fieldID: field.id, values: []))
                } else {
                    let parts = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    var selected: [String] = []
                    for part in parts {
                        if let idx = Int(part), idx >= 1, idx <= options.count {
                            selected.append(options[idx - 1].id)
                        } else if field.allowsCustomAnswer == true, !part.isEmpty {
                            selected.append(part)
                        }
                    }
                    answers.append(UserInputAnswer(fieldID: field.id, values: selected))
                }

            case .text:
                let placeholder = field.placeholder.map { " (\($0))" } ?? ""
                let raw = (await readLineAsync(prompt: "  \(ANSI.dim("Text\(placeholder)")) > ") ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                answers.append(UserInputAnswer(fieldID: field.id, values: raw.isEmpty ? [] : [raw]))

            case .multilineText:
                writeStderr("  \(ANSI.dim("Enter multiple lines; enter a single '.' line to finish:"))\n")
                var lines: [String] = []
                while !Task.isCancelled, let line = await readLineAsync(prompt: "  | ") {
                    if line == "." { break }
                    lines.append(line)
                }
                let value = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                answers.append(UserInputAnswer(fieldID: field.id, values: value.isEmpty ? [] : [value]))

            case .file, .directory:
                let kind = field.type == .file ? "file" : "directory"
                let multi = field.allowsMultipleSelection == true ? " (comma-separated for multiple)" : ""
                let raw = (await readLineAsync(prompt: "  \(ANSI.dim("Path to \(kind)\(multi)")) > ") ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if raw.isEmpty {
                    answers.append(UserInputAnswer(fieldID: field.id, values: []))
                } else {
                    let rawPaths = field.allowsMultipleSelection == true
                        ? raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                        : [raw]
                    let resolved = rawPaths.map { item -> String in
                        let expanded = (item as NSString).expandingTildeInPath
                        if expanded.hasPrefix("/") {
                            return URL(fileURLWithPath: expanded).standardizedFileURL.path
                        }
                        return URL(fileURLWithPath: expanded, relativeTo: workingDirectory)
                            .standardizedFileURL.path
                    }
                    answers.append(UserInputAnswer(fieldID: field.id, values: resolved))
                }
            }
        }
        return answers
    }

    // MARK: - Low-level TTY Helpers

    static func isInteractiveTTY() -> Bool {
        if isatty(STDIN_FILENO) != 0 && isatty(STDOUT_FILENO) != 0 {
            return true
        }
        let fd = open("/dev/tty", O_RDWR)
        if fd >= 0 {
            close(fd)
            return true
        }
        return false
    }

    private static func writeStderr(_ text: String) {
        if let data = text.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }

    fileprivate static func writeFD(_ fd: Int32, _ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n <= 0 { break }
                written += n
            }
        }
    }

    private static func readLineBlocking(wakeReadFD: Int32, token: LineReadCancelToken) -> String? {
        let openedTTY = open("/dev/tty", O_RDONLY)
        let fd = openedTTY >= 0 ? openedTTY : STDIN_FILENO
        defer {
            if openedTTY >= 0 {
                Darwin.close(openedTTY)
            }
        }

        var bytes: [UInt8] = []
        while !token.isCancelled {
            if wakeReadFD >= 0 {
                switch waitReadable(fd: fd, wakeFD: wakeReadFD, timeoutMs: nil) {
                case .fdReady:
                    if token.isCancelled { return nil }
                case .wakeReady, .error, .timeout:
                    return nil
                }
            }

            var byte: UInt8 = 0
            let count = Darwin.read(fd, &byte, 1)
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 {
                return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
            }
            if byte == 0x0A {
                while bytes.last == 0x0D {
                    bytes.removeLast()
                }
                return String(decoding: bytes, as: UTF8.self)
            }
            bytes.append(byte)
        }
        return nil
    }

    fileprivate enum WaitReadableResult {
        case fdReady
        case wakeReady
        case timeout
        case error
    }

    private static func fdSet(_ fd: Int32, in set: inout fd_set) {
        guard fd >= 0 && fd < FD_SETSIZE else { return }
        let byteOffset = (Int(fd) / 32) * MemoryLayout<UInt32>.size
        let mask = UInt32(1) << UInt32(Int(fd) % 32)
        withUnsafeMutableBytes(of: &set) { raw in
            let current = raw.load(fromByteOffset: byteOffset, as: UInt32.self)
            raw.storeBytes(of: current | mask, toByteOffset: byteOffset, as: UInt32.self)
        }
    }

    private static func fdIsSet(_ fd: Int32, in set: inout fd_set) -> Bool {
        guard fd >= 0 && fd < FD_SETSIZE else { return false }
        let byteOffset = (Int(fd) / 32) * MemoryLayout<UInt32>.size
        let mask = UInt32(1) << UInt32(Int(fd) % 32)
        return withUnsafeBytes(of: &set) { raw in
            (raw.load(fromByteOffset: byteOffset, as: UInt32.self) & mask) != 0
        }
    }

    /// Uses `select(2)` rather than `poll(2)` because macOS returns `POLLNVAL` when polling `/dev/tty`.
    fileprivate static func waitReadable(
        fd: Int32,
        wakeFD: Int32 = -1,
        timeoutMs: Int32? = nil
    ) -> WaitReadableResult {
        guard fd >= 0 && fd < FD_SETSIZE else { return .error }
        let validWakeFD = (wakeFD >= 0 && wakeFD < FD_SETSIZE) ? wakeFD : -1
        let nfds = max(fd, validWakeFD) + 1

        let deadlineNs: UInt64?
        if let timeoutMs {
            let clampedMs = max(0, Int64(timeoutMs))
            deadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(clampedMs) * 1_000_000
        } else {
            deadlineNs = nil
        }

        while true {
            var readSet = fd_set()
            fdSet(fd, in: &readSet)
            if validWakeFD >= 0 {
                fdSet(validWakeFD, in: &readSet)
            }

            let ready: Int32
            if let deadlineNs {
                let now = DispatchTime.now().uptimeNanoseconds
                let remainingNs = deadlineNs > now ? (deadlineNs - now) : 0
                let remainingUs = remainingNs / 1_000
                var tv = timeval(
                    tv_sec: Int(remainingUs / 1_000_000),
                    tv_usec: __darwin_suseconds_t(remainingUs % 1_000_000)
                )
                ready = Darwin.select(nfds, &readSet, nil, nil, &tv)
            } else {
                ready = Darwin.select(nfds, &readSet, nil, nil, nil)
            }

            if ready < 0 {
                if errno == EINTR {
                    if let deadlineNs, DispatchTime.now().uptimeNanoseconds >= deadlineNs {
                        return .timeout
                    }
                    continue
                }
                return .error
            }
            if ready == 0 {
                return .timeout
            }
            if validWakeFD >= 0, fdIsSet(validWakeFD, in: &readSet) {
                return .wakeReady
            }
            if fdIsSet(fd, in: &readSet) {
                return .fdReady
            }
        }
    }

    fileprivate static func readKeyCancellable(
        fd: Int32,
        wakeReadFD: Int32,
        token: LineReadCancelToken
    ) async -> KeyEvent? {
        await withCheckedContinuation { continuation in
            inputQueue.async {
                while !token.isCancelled {
                    if wakeReadFD >= 0 {
                        switch waitReadable(fd: fd, wakeFD: wakeReadFD, timeoutMs: nil) {
                        case .fdReady:
                            if token.isCancelled {
                                continuation.resume(returning: nil)
                                return
                            }
                        case .wakeReady, .error, .timeout:
                            continuation.resume(returning: nil)
                            return
                        }
                    }
                    let key = readKeyBlocking(fd: fd)
                    continuation.resume(returning: key)
                    return
                }
                continuation.resume(returning: nil)
            }
        }
    }

    private static func readKeyAsync(fd: Int32) async -> KeyEvent {
        await withCheckedContinuation { continuation in
            inputQueue.async {
                continuation.resume(returning: readKeyBlocking(fd: fd))
            }
        }
    }

    private static func readByte(_ fd: Int32, timeoutMs: Int32? = nil) -> UInt8? {
        if let timeoutMs {
            guard waitReadable(fd: fd, timeoutMs: timeoutMs) == .fdReady else { return nil }
        }
        var byte: UInt8 = 0
        while true {
            let count = Darwin.read(fd, &byte, 1)
            if count == 1 { return byte }
            if count < 0 && errno == EINTR { continue }
            return nil
        }
    }

    fileprivate static func readKeyBlocking(fd: Int32) -> KeyEvent {
        guard let b0 = readByte(fd) else { return .eof }
        switch b0 {
        case 0x0D, 0x0A: return .enter
        case 0x7F, 0x08: return .backspace
        case 0x09: return .tab
        case 0x01: return .ctrlA
        case 0x03: return .ctrlC
        case 0x04: return .ctrlD
        case 0x05: return .ctrlE
        case 0x0B: return .ctrlK
        case 0x15: return .ctrlU
        case 0x16: return .ctrlV
        case 0x17: return .ctrlW
        case 0x1B:
            guard let b1 = readByte(fd, timeoutMs: 25) else { return .escape }
            if b1 == 0x5B { // CSI: ESC [
                guard let b2 = readByte(fd, timeoutMs: 25) else { return .escape }
                switch b2 {
                case 0x41: return .up
                case 0x42: return .down
                case 0x43: return .right
                case 0x44: return .left
                case 0x48: return .home
                case 0x46: return .end
                case 0x49: return .focusIn // ESC [ I
                case 0x4F: return .focusOut // ESC [ O
                case 0x5A: return .shiftTab // ESC [ Z
                case 0x33: // ESC [ 3 ~ (Delete)
                    _ = readByte(fd, timeoutMs: 25)
                    return .delete
                case 0x31, 0x37: // Home variants
                    _ = readByte(fd, timeoutMs: 25)
                    return .home
                case 0x34, 0x38: // End variants
                    _ = readByte(fd, timeoutMs: 25)
                    return .end
                default:
                    // Consume any trailing CSI parameter/final bytes so they don't leak into input.
                    var last = b2
                    while !(0x40...0x7E).contains(last) {
                        guard let next = readByte(fd, timeoutMs: 10) else { break }
                        last = next
                    }
                    return .escape
                }
            } else if b1 == 0x4F { // SS3: ESC O
                guard let b2 = readByte(fd, timeoutMs: 25) else { return .escape }
                switch b2 {
                case 0x48: return .home
                case 0x46: return .end
                case 0x41: return .up
                case 0x42: return .down
                case 0x43: return .right
                case 0x44: return .left
                default: return .escape
                }
            }
            return .escape
        default:
            var bytes = [b0]
            let expectedLength: Int
            if b0 & 0x80 == 0 {
                expectedLength = 1
            } else if b0 & 0xE0 == 0xC0 {
                expectedLength = 2
            } else if b0 & 0xF0 == 0xE0 {
                expectedLength = 3
            } else if b0 & 0xF8 == 0xF0 {
                expectedLength = 4
            } else {
                return .escape
            }
            while bytes.count < expectedLength {
                guard let next = readByte(fd, timeoutMs: 25) else { break }
                bytes.append(next)
            }
            if let str = String(bytes: bytes, encoding: .utf8), let ch = str.first {
                return .character(ch)
            }
            return .escape
        }
    }

    fileprivate static func renderPopupRows(
        popup: ComposerPopup,
        selected: Int,
        scrollOffset: inout Int,
        boxWidth: Int,
        maxVisible: Int
    ) -> [String] {
        var rows: [String] = []
        if let header = popup.header, !header.isEmpty {
            let clippedHeader = TerminalRenderer.truncateDisplayWidth(header, maxWidth: max(8, boxWidth - 3))
            rows.append("   \(ANSI.dim(clippedHeader))")
        }

        if popup.items.isEmpty {
            if let emptyMessage = popup.emptyMessage, !emptyMessage.isEmpty {
                let clipped = TerminalRenderer.truncateDisplayWidth(emptyMessage, maxWidth: max(8, boxWidth - 3))
                rows.append("   \(ANSI.dim(clipped))")
            }
            return rows
        }

        let visibleCount = max(1, maxVisible)
        if selected < scrollOffset {
            scrollOffset = selected
        } else if selected >= scrollOffset + visibleCount {
            scrollOffset = selected - visibleCount + 1
        }
        scrollOffset = min(max(scrollOffset, 0), max(0, popup.items.count - visibleCount))

        let visibleEnd = min(popup.items.count, scrollOffset + visibleCount)
        for idx in scrollOffset..<visibleEnd {
            let item = popup.items[idx]
            let focused = idx == selected
            let pointer = focused ? ANSI.boldCyan("❯") : " "
            let currentDot = item.isCurrent ? ANSI.green("● ") : ""
            let prefixWidth = 3 + (item.isCurrent ? 2 : 0)
            let remaining = max(10, boxWidth - prefixWidth)

            let titlePart: String
            let detailPart: String
            if let detail = item.detail, !detail.isEmpty {
                let detailWidth = ANSI.displayWidth(detail)
                if detailWidth + 6 < remaining {
                    let clippedTitle = TerminalRenderer.truncateDisplayWidth(
                        item.title,
                        maxWidth: remaining - detailWidth - 2
                    )
                    titlePart = focused ? ANSI.bold(clippedTitle) : clippedTitle
                    detailPart = "  \(ANSI.dim(detail))"
                } else {
                    let clippedTitle = TerminalRenderer.truncateDisplayWidth(item.title, maxWidth: remaining)
                    titlePart = focused ? ANSI.bold(clippedTitle) : clippedTitle
                    detailPart = ""
                }
            } else {
                let clippedTitle = TerminalRenderer.truncateDisplayWidth(item.title, maxWidth: remaining)
                titlePart = focused ? ANSI.bold(clippedTitle) : clippedTitle
                detailPart = ""
            }
            rows.append(" \(pointer) \(currentDot)\(titlePart)\(detailPart)")
        }

        let actionHint = popup.actionHint ?? (popup.enterSubmits
            ? "↑/↓ select · Enter run · Tab complete · Esc close"
            : "↑/↓ select · Enter/Tab insert · Esc close")
        let fullHint = TerminalRenderer.truncateDisplayWidth(
            actionHint,
            maxWidth: max(8, boxWidth - 3)
        )
        rows.append("   \(ANSI.dim(fullHint))")
        return rows
    }

    fileprivate static func truncateToDisplayWidth(_ ansiText: String, maxWidth: Int) -> String {
        guard maxWidth > 4 else { return "" }
        if ANSI.displayWidth(ansiText) <= maxWidth {
            return ansiText
        }
        let plain = ANSI.strip(ansiText)
        var out = ""
        var width = 0
        for ch in plain {
            let w = ANSI.charDisplayWidth(ch)
            if width + w + 1 > maxWidth {
                out.append("…")
                break
            }
            out.append(ch)
            width += w
        }
        return ANSI.dim(out)
    }
}

/// Docked bottom Codex-style composer active while an agent turn is streaming.
/// Keeps streamed output committed to scrollback above the composer and lets the user
/// steer the current turn, run slash/shell commands with live popups, paste attachments,
/// cycle permissions, or stop with Ctrl+C.
@MainActor
final class LiveTurnComposer {
    private static let spinnerFrames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

    private let placeholder: String
    private let statusLineProvider: @MainActor () -> String
    private let popupProvider: (@MainActor (_ text: String, _ cursor: Int) -> ComposerPopup?)?
    private let onSendMessage: @MainActor (_ text: String, _ attachments: [PastedAttachment], _ dock: LiveTurnComposer) -> Void
    private let onCommand: (@MainActor (_ command: String, _ dock: LiveTurnComposer) -> Void)?
    private let onCyclePermission: @MainActor () -> Void
    private let onInterrupt: @MainActor () -> Void
    private let voiceController: VoiceComposerController?
    private let fnMonitor: FnKeyMonitor?
    private var voiceMode: VoiceInputMode
    private var focusReportingEnabled = false

    private var fd: Int32 = -1
    private var originalTermios: termios?
    private var theme: ComposerBoxTheme = .unknown
    private var wakeReadFD: Int32 = -1
    private var cancelToken: InteractivePrompt.LineReadCancelToken?
    private var keyTask: Task<Void, Never>?
    private var spinnerTask: Task<Void, Never>?

    private var chars: [Character] = []
    private var cursor = 0
    private var pastedAttachments: [PastedAttachment] = []
    private var attachmentCounts: [String: Int] = [:]

    private var activePopup: ComposerPopup? = nil
    private var activePopupKey: String? = nil
    private var popupSelected = 0
    private var popupScrollOffset = 0
    private var popupDismissedText: String? = nil

    private var currentStreamLine = ""
    private var renderedStreamRows = 0
    private var dockCursorRowOffset = 0
    private var transientStatus: String? = nil
    private var spinnerIndex = 0
    private(set) var isActive = false
    private var isStopped = false
    private var isSuspended = false
    private var bufferedOutputWhileSuspended = ""
    private var ttyLockHeld = false
    private var ttyLockWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        placeholder: String = "Ask Anything.",
        sttService: STTService? = nil,
        voiceMode: VoiceInputMode = .hold,
        statusLineProvider: @escaping @MainActor () -> String,
        popupProvider: (@MainActor (_ text: String, _ cursor: Int) -> ComposerPopup?)? = nil,
        onSendMessage: @escaping @MainActor (_ text: String, _ attachments: [PastedAttachment], _ dock: LiveTurnComposer) -> Void,
        onCommand: (@MainActor (_ command: String, _ dock: LiveTurnComposer) -> Void)? = nil,
        onCyclePermission: @escaping @MainActor () -> Void,
        onInterrupt: @escaping @MainActor () -> Void
    ) {
        self.placeholder = placeholder
        self.voiceMode = voiceMode
        self.voiceController = sttService.map { VoiceComposerController(sttService: $0, mode: voiceMode) }
        self.fnMonitor = sttService != nil ? FnKeyMonitor(mode: voiceMode) : nil
        self.statusLineProvider = statusLineProvider
        self.popupProvider = popupProvider
        self.onSendMessage = onSendMessage
        self.onCommand = onCommand
        self.onCyclePermission = onCyclePermission
        self.onInterrupt = onInterrupt

        self.voiceController?.onUpdate = { [weak self] in
            self?.redrawDockOnly()
        }
        self.voiceController?.onTranscript = { [weak self] transcript in
            guard let self else { return }
            VoiceComposerController.insertTranscript(transcript, into: &self.chars, cursor: &self.cursor)
            self.popupDismissedText = nil
            self.refreshPopup()
            self.redrawDockOnly()
        }
        self.voiceController?.onError = { [weak self] error in
            self?.insertNotice("\(ANSI.boldRed("Voice error:")) \(error.localizedDescription)\n")
        }
        self.fnMonitor?.isVoiceActive = { [weak self] in
            self?.voiceController?.isActive == true
        }
        self.fnMonitor?.canStopVoice = { [weak self] in
            self?.voiceController?.canStop == true
        }
        self.fnMonitor?.onStartRecording = { [weak self] in
            guard let self, self.isActive, !self.isStopped else { return }
            self.voiceController?.start()
        }
        self.fnMonitor?.onStopRecording = { [weak self] in
            guard let self, self.isActive else { return }
            self.voiceController?.stop()
        }
    }

    func setVoiceMode(_ mode: VoiceInputMode, notice: String? = nil) {
        voiceMode = mode
        voiceController?.mode = mode
        fnMonitor?.mode = mode
        if let notice {
            showOperationNotice(notice)
        } else {
            redrawDockOnly()
        }
    }

    func showOperationNotice(_ text: String, isError: Bool = false) {
        if let voiceController {
            voiceController.showNotice(text, isError: isError)
        } else {
            insertNotice(text + "\n")
        }
    }

    private func enableFocusReportingIfNeeded() {
        guard !focusReportingEnabled, isActive, fd >= 0 else { return }
        InteractivePrompt.writeFD(fd, "\u{001B}[?1004h")
        focusReportingEnabled = true
    }

    private func disableFocusReportingIfNeeded() {
        guard focusReportingEnabled, fd >= 0 else { return }
        InteractivePrompt.writeFD(fd, "\u{001B}[?1004l")
        focusReportingEnabled = false
    }

    func start(flushBufferedOutput: Bool = false) {
        guard !isActive, !isStopped, InteractivePrompt.isInteractiveTTY() else { return }
        let opened = open("/dev/tty", O_RDWR)
        guard opened >= 0 else { return }

        var original = termios()
        guard tcgetattr(opened, &original) == 0 else {
            Darwin.close(opened)
            return
        }
        var raw = original
        raw.c_lflag &= ~UInt(ICANON | ECHO | ISIG | IEXTEN)
        raw.c_iflag &= ~UInt(IXON | ICRNL)
        raw.c_cc.16 = 1
        raw.c_cc.17 = 0
        tcsetattr(opened, TCSADRAIN, &raw)

        self.fd = opened
        self.originalTermios = original
        self.theme = InteractivePrompt.detectTerminalTheme(fd: opened)
        self.currentStreamLine = ""
        self.renderedStreamRows = 0
        self.dockCursorRowOffset = 0
        self.isActive = true

        var pipeFDs: [Int32] = [-1, -1]
        if Darwin.pipe(&pipeFDs) == 0 {
            self.wakeReadFD = pipeFDs[0]
            self.cancelToken = InteractivePrompt.LineReadCancelToken(writeFD: pipeFDs[1])
        } else {
            self.wakeReadFD = -1
            self.cancelToken = InteractivePrompt.LineReadCancelToken(writeFD: -1)
        }

        refreshPopup()
        drawInitialDock()
        if flushBufferedOutput, !bufferedOutputWhileSuspended.isEmpty {
            let pending = bufferedOutputWhileSuspended
            bufferedOutputWhileSuspended = ""
            appendOutput(pending)
        }
        if fnMonitor != nil {
            enableFocusReportingIfNeeded()
            fnMonitor?.start()
        }
        startLoops()
    }

    private func acquireTTYLock() async {
        if !ttyLockHeld {
            ttyLockHeld = true
            return
        }
        await withCheckedContinuation { continuation in
            ttyLockWaiters.append(continuation)
        }
    }

    private func releaseTTYLock() {
        if !ttyLockWaiters.isEmpty {
            let next = ttyLockWaiters.removeFirst()
            next.resume()
        } else {
            ttyLockHeld = false
        }
    }

    /// Exclusively suspends the live composer so an interactive TTY prompt (picker,
    /// configurator, tool approval, or user input) can own `/dev/tty` cleanly while
    /// streamed output is buffered and flushed upon resume.
    func withSuspendedTTY<T>(_ operation: @MainActor () async -> T) async -> T {
        await acquireTTYLock()
        isSuspended = true
        fnMonitor?.stop()
        voiceController?.cancel()
        if isActive {
            await detachTTY()
        }
        defer {
            isSuspended = false
            let hasWaiter = !ttyLockWaiters.isEmpty
            releaseTTYLock()
            if !hasWaiter && !isStopped && !isActive {
                start(flushBufferedOutput: true)
            }
        }
        return await operation()
    }

    func markStopping() {
        isStopped = true
        fnMonitor?.stop()
        voiceController?.cancel()
    }

    func stop() async -> (text: String, attachments: [PastedAttachment]) {
        if !isStopped, isActive, let voiceController, voiceController.isActive {
            transientStatus = voiceMode == .hold
                ? "Reply finished — release Fn to finish or Esc to cancel voice"
                : "Reply finished — press Fn to finish or Esc to cancel voice"
            redrawDockOnly()
            await voiceController.waitUntilIdle()
        }
        isStopped = true
        await acquireTTYLock()
        defer { releaseTTYLock() }
        fnMonitor?.isVoiceActive = nil
        fnMonitor?.canStopVoice = nil
        fnMonitor?.onStartRecording = nil
        fnMonitor?.onStopRecording = nil
        fnMonitor?.stop()
        voiceController?.onUpdate = nil
        voiceController?.onTranscript = nil
        voiceController?.onError = nil
        voiceController?.cancel()
        if isActive {
            await detachTTY()
        }
        if !bufferedOutputWhileSuspended.isEmpty {
            let pending = bufferedOutputWhileSuspended
            bufferedOutputWhileSuspended = ""
            if let data = pending.data(using: .utf8) {
                FileHandle.standardOutput.write(data)
            }
        }
        let finalText = String(chars)
        let activeAttachments = pastedAttachments.filter { finalText.contains($0.placeholder) }
        return (finalText, activeAttachments)
    }

    func setStatus(_ text: String?) {
        transientStatus = text
        if isActive {
            redrawDockOnly()
        }
    }

    func refreshDock() {
        if isActive {
            refreshPopup()
            redrawDockOnly()
        }
    }

    func appendOutput(_ chunk: String) {
        guard !chunk.isEmpty else { return }
        if isSuspended {
            bufferedOutputWhileSuspended.append(chunk)
            return
        }
        guard isActive, fd >= 0 else {
            if let data = chunk.data(using: .utf8) {
                FileHandle.standardOutput.write(data)
            }
            return
        }

        let normalized = chunk
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "")
        let combined = currentStreamLine + normalized

        let committedText: String
        if let lastNewline = combined.lastIndex(of: "\n") {
            committedText = String(combined[...lastNewline])
            currentStreamLine = String(combined[combined.index(after: lastNewline)...])
        } else {
            committedText = ""
            currentStreamLine = combined
        }

        let (cols, rows) = terminalSize()
        let upTotal = dockCursorRowOffset + renderedStreamRows
        var frame = "\u{001B}[?2026h"
        if upTotal > 0 {
            frame += "\u{001B}[\(upTotal)A"
        }
        frame += "\r\u{001B}[J"
        frame += committedText

        if !currentStreamLine.isEmpty {
            frame += currentStreamLine + "\n"
            renderedStreamRows = ANSI.visualRowCount(of: currentStreamLine, termCols: cols)
        } else {
            renderedStreamRows = 0
        }

        let dock = renderDockFrame(cols: cols, rows: rows)
        frame += dock.content
        frame += "\u{001B}[?2026l"

        InteractivePrompt.writeFD(fd, frame)
        dockCursorRowOffset = dock.cursorRowOffset
    }

    /// Commits a self-contained notice or command output block into scrollback above any
    /// in-progress streaming line so command output never splits an assistant sentence.
    func insertNotice(_ text: String) {
        guard !text.isEmpty else { return }
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "")
        let block = normalized.hasSuffix("\n") ? normalized : normalized + "\n"

        if isSuspended {
            bufferedOutputWhileSuspended.append(block)
            return
        }
        guard isActive, fd >= 0 else {
            if let data = block.data(using: .utf8) {
                FileHandle.standardOutput.write(data)
            }
            return
        }

        let (cols, rows) = terminalSize()
        let upTotal = dockCursorRowOffset + renderedStreamRows
        var frame = "\u{001B}[?2026h"
        if upTotal > 0 {
            frame += "\u{001B}[\(upTotal)A"
        }
        frame += "\r\u{001B}[J"
        frame += block

        if !currentStreamLine.isEmpty {
            frame += currentStreamLine + "\n"
            renderedStreamRows = ANSI.visualRowCount(of: currentStreamLine, termCols: cols)
        } else {
            renderedStreamRows = 0
        }

        let dock = renderDockFrame(cols: cols, rows: rows)
        frame += dock.content
        frame += "\u{001B}[?2026l"

        InteractivePrompt.writeFD(fd, frame)
        dockCursorRowOffset = dock.cursorRowOffset
    }

    private func detachTTY() async {
        isActive = false
        fnMonitor?.stop()
        spinnerTask?.cancel()
        spinnerTask = nil

        cancelToken?.cancel()
        if let task = keyTask {
            await task.value
        }
        keyTask = nil

        cancelToken?.finish()
        cancelToken = nil
        if wakeReadFD >= 0 {
            Darwin.close(wakeReadFD)
            wakeReadFD = -1
        }

        if fd >= 0 {
            disableFocusReportingIfNeeded()
            var frame = "\u{001B}[?2026h"
            if dockCursorRowOffset > 0 {
                frame += "\u{001B}[\(dockCursorRowOffset)A"
            }
            frame += "\r\u{001B}[J\u{001B}[?25h\u{001B}[?2026l"
            InteractivePrompt.writeFD(fd, frame)
            dockCursorRowOffset = 0
            renderedStreamRows = 0
            currentStreamLine = ""

            if var original = originalTermios {
                tcsetattr(fd, TCSADRAIN, &original)
                originalTermios = nil
            }
            Darwin.close(fd)
            fd = -1
        }
    }

    private func startLoops() {
        spinnerTask?.cancel()
        spinnerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled, let self, self.isActive else { break }
                self.spinnerIndex = (self.spinnerIndex + 1) % Self.spinnerFrames.count
                self.redrawDockOnly()
            }
        }

        guard let token = cancelToken else { return }
        let ttyFD = fd
        let readFD = wakeReadFD
        keyTask?.cancel()
        keyTask = Task { @MainActor [weak self] in
            while !token.isCancelled {
                guard let key = await InteractivePrompt.readKeyCancellable(
                    fd: ttyFD,
                    wakeReadFD: readFD,
                    token: token
                ) else {
                    break
                }
                if case .eof = key { break }
                guard let self, self.isActive else { break }
                self.handleKey(key)
            }
        }
    }

    private func refreshPopup() {
        guard let popupProvider else {
            activePopup = nil
            activePopupKey = nil
            popupSelected = 0
            popupScrollOffset = 0
            return
        }
        let text = String(chars)
        if let dismissed = popupDismissedText, dismissed == text {
            activePopup = nil
            activePopupKey = nil
            return
        }
        popupDismissedText = nil

        let next = popupProvider(text, cursor)
        guard let next else {
            activePopup = nil
            activePopupKey = nil
            popupSelected = 0
            popupScrollOffset = 0
            return
        }

        let previousSelectedID: String?
        if activePopupKey == next.key,
           let prev = activePopup,
           popupSelected >= 0,
           popupSelected < prev.items.count {
            previousSelectedID = prev.items[popupSelected].id
        } else {
            previousSelectedID = nil
        }

        activePopup = next
        if activePopupKey != next.key {
            activePopupKey = next.key
            popupSelected = next.items.isEmpty ? 0 : min(max(next.defaultIndex, 0), next.items.count - 1)
            popupScrollOffset = 0
        } else if let prevID = previousSelectedID,
                  let keptIdx = next.items.firstIndex(where: { $0.id == prevID }) {
            popupSelected = keptIdx
        } else {
            popupSelected = next.items.isEmpty ? 0 : min(max(next.defaultIndex, 0), next.items.count - 1)
            popupScrollOffset = 0
        }
    }

    private func applyCompletion(_ text: String) {
        chars = Array(text)
        cursor = chars.count
        popupDismissedText = nil
        refreshPopup()
        redrawDockOnly()
    }

    private func submitInput(_ text: String, attachments: [PastedAttachment]) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isStopped, !trimmed.isEmpty else { return }
        chars.removeAll()
        cursor = 0
        pastedAttachments.removeAll()
        attachmentCounts.removeAll()
        popupDismissedText = nil
        refreshPopup()

        if let onCommand, (trimmed.hasPrefix("/") || trimmed == "?" || trimmed.hasPrefix("!")) {
            redrawDockOnly()
            onCommand(trimmed, self)
        } else {
            onSendMessage(trimmed, attachments, self)
            redrawDockOnly()
        }
    }

    private func handleKey(_ key: InteractivePrompt.KeyEvent) {
        switch key {
        case .focusIn:
            fnMonitor?.setTerminalFocused(true)
            return
        case .focusOut:
            fnMonitor?.setTerminalFocused(false)
            return
        default:
            fnMonitor?.noteTTYActivity()
        }

        if let voiceController, voiceController.isActive {
            switch key {
            case .enter:
                if voiceController.canStop {
                    fnMonitor?.cancelActiveInteraction()
                    voiceController.stop()
                }
            case .escape, .ctrlC, .eof:
                fnMonitor?.cancelActiveInteraction()
                voiceController.cancel()
            default:
                break
            }
            return
        }

        let hadVoiceNotice = voiceController?.transientNotice != nil
        if hadVoiceNotice {
            voiceController?.clearNotice()
        }

        switch key {
        case .focusIn, .focusOut:
            break

        case .ctrlC:
            onInterrupt()

        case .enter:
            if let popup = activePopup,
               !popup.items.isEmpty,
               popupSelected >= 0,
               popupSelected < popup.items.count {
                let item = popup.items[popupSelected]
                if popup.enterSubmits, let submit = item.submitText {
                    let activeAttachments = pastedAttachments.filter { submit.contains($0.placeholder) }
                    submitInput(submit, attachments: activeAttachments)
                    return
                } else if let completion = item.completionText {
                    applyCompletion(completion)
                    return
                } else {
                    return
                }
            }
            let finalText = String(chars).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !finalText.isEmpty else { return }
            let activeAttachments = pastedAttachments.filter { finalText.contains($0.placeholder) }
            submitInput(finalText, attachments: activeAttachments)

        case .tab:
            if let popup = activePopup, !popup.items.isEmpty {
                if popupSelected >= 0,
                   popupSelected < popup.items.count,
                   let completion = popup.items[popupSelected].completionText {
                    applyCompletion(completion)
                }
            } else {
                chars.insert(" ", at: cursor)
                cursor += 1
                refreshPopup()
                redrawDockOnly()
            }

        case .shiftTab:
            onCyclePermission()
            refreshPopup()
            redrawDockOnly()

        case .ctrlV:
            switch CLIRuntime.readClipboardPaste(existingCounts: &attachmentCounts) {
            case .attachments(let items):
                pastedAttachments.append(contentsOf: items)
                let tokenText = items.map(\.placeholder).joined(separator: " ")
                let needsLeadingSpace = cursor > 0 && !chars[cursor - 1].isWhitespace
                let insertion = Array((needsLeadingSpace ? " " : "") + tokenText + " ")
                chars.insert(contentsOf: insertion, at: cursor)
                cursor += insertion.count
                refreshPopup()
                redrawDockOnly()
            case .text(let pasted):
                let insertion = Array(pasted)
                chars.insert(contentsOf: insertion, at: cursor)
                cursor += insertion.count
                refreshPopup()
                redrawDockOnly()
            case .empty:
                break
            }

        case .character(let ch):
            chars.insert(ch, at: cursor)
            cursor += 1
            refreshPopup()
            redrawDockOnly()

        case .backspace:
            if cursor > 0 {
                let prefixString = String(chars.prefix(cursor))
                if let matched = pastedAttachments.first(where: { prefixString.hasSuffix($0.placeholder) }) {
                    let count = matched.placeholder.count
                    chars.removeSubrange((cursor - count)..<cursor)
                    cursor -= count
                } else {
                    chars.remove(at: cursor - 1)
                    cursor -= 1
                }
                refreshPopup()
                redrawDockOnly()
            }

        case .delete, .ctrlD:
            if cursor < chars.count {
                chars.remove(at: cursor)
                refreshPopup()
                redrawDockOnly()
            }

        case .left:
            if cursor > 0 {
                cursor -= 1
                refreshPopup()
                redrawDockOnly()
            }

        case .right:
            if cursor < chars.count {
                cursor += 1
                refreshPopup()
                redrawDockOnly()
            }

        case .home, .ctrlA:
            cursor = 0
            refreshPopup()
            redrawDockOnly()

        case .end, .ctrlE:
            cursor = chars.count
            refreshPopup()
            redrawDockOnly()

        case .ctrlU:
            if cursor > 0 {
                chars.removeFirst(cursor)
                cursor = 0
                refreshPopup()
                redrawDockOnly()
            }

        case .ctrlK:
            if cursor < chars.count {
                chars.removeSubrange(cursor..<chars.count)
                refreshPopup()
                redrawDockOnly()
            }

        case .ctrlW:
            if cursor > 0 {
                var idx = cursor
                while idx > 0 && chars[idx - 1].isWhitespace { idx -= 1 }
                while idx > 0 && !chars[idx - 1].isWhitespace { idx -= 1 }
                chars.removeSubrange(idx..<cursor)
                cursor = idx
                refreshPopup()
                redrawDockOnly()
            }

        case .up:
            if let popup = activePopup, !popup.items.isEmpty {
                popupSelected = (popupSelected - 1 + popup.items.count) % popup.items.count
                redrawDockOnly()
            }

        case .down:
            if let popup = activePopup, !popup.items.isEmpty {
                popupSelected = (popupSelected + 1) % popup.items.count
                redrawDockOnly()
            }

        case .escape:
            if activePopup != nil {
                popupDismissedText = String(chars)
                refreshPopup()
                redrawDockOnly()
            } else if hadVoiceNotice {
                redrawDockOnly()
            }

        case .eof:
            break
        }
    }

    private func terminalSize() -> (cols: Int, rows: Int) {
        var ws = winsize()
        if fd >= 0, ioctl(fd, TIOCGWINSZ, &ws) == 0 {
            let cols = ws.ws_col > 20 ? Int(ws.ws_col) : 80
            let rows = ws.ws_row > 8 ? Int(ws.ws_row) : 24
            return (cols, rows)
        }
        return (80, 24)
    }

    private func drawInitialDock() {
        guard isActive, fd >= 0 else { return }
        let (cols, rows) = terminalSize()
        let dock = renderDockFrame(cols: cols, rows: rows)
        let frame = "\u{001B}[?2026h\(dock.content)\u{001B}[?2026l"
        InteractivePrompt.writeFD(fd, frame)
        dockCursorRowOffset = dock.cursorRowOffset
    }

    private func redrawDockOnly() {
        guard isActive, fd >= 0 else { return }
        let (cols, rows) = terminalSize()
        var frame = "\u{001B}[?2026h"
        if dockCursorRowOffset > 0 {
            frame += "\u{001B}[\(dockCursorRowOffset)A"
        }
        frame += "\r\u{001B}[J"
        let dock = renderDockFrame(cols: cols, rows: rows)
        frame += dock.content
        frame += "\u{001B}[?2026l"
        InteractivePrompt.writeFD(fd, frame)
        dockCursorRowOffset = dock.cursorRowOffset
    }

    private func layoutInputRows(innerCols: Int) -> (rows: [String], cursorRow: Int, cursorCol: Int) {
        var rows: [String] = []
        var currentRow = ""
        var currentWidth = 0
        var cursorVisualRow = 0
        var cursorVisualCol = 0

        for idx in 0...chars.count {
            if idx == cursor {
                cursorVisualRow = rows.count
                cursorVisualCol = currentWidth
            }
            guard idx < chars.count else { break }
            let ch = chars[idx]
            if ch == "\n" || ch == "\r" {
                rows.append(currentRow)
                currentRow = ""
                currentWidth = 0
                continue
            }
            let chWidth = ANSI.charDisplayWidth(ch)
            if currentWidth + chWidth > innerCols && currentWidth > 0 {
                rows.append(currentRow)
                currentRow = String(ch)
                currentWidth = chWidth
            } else {
                currentRow.append(ch)
                currentWidth += chWidth
            }
        }
        rows.append(currentRow)
        return (rows, cursorVisualRow, cursorVisualCol)
    }

    private func renderBoxRow(
        boxWidth: Int,
        isFirstLine: Bool,
        content: String,
        isPlaceholder: Bool
    ) -> String {
        let contentWidth = ANSI.displayWidth(content)
        let trailing = String(repeating: " ", count: max(0, boxWidth - 3 - contentWidth))

        switch theme {
        case .light:
            let bg = ANSI.bgCode(243, 244, 246)
            let pad = "\u{001B}[\(bg)m"
            let chevron = isFirstLine
                ? "\u{001B}[1;\(ANSI.fgCode(31, 41, 55));\(bg)m›"
                : "\(pad) "
            let textStyle = isPlaceholder
                ? "\u{001B}[22;\(ANSI.fgCode(140, 149, 162));\(bg)m"
                : "\u{001B}[22;39;\(bg)m"
            return "\(pad) \(chevron)\(pad) \(textStyle)\(content)\(pad)\(trailing)\u{001B}[0m"

        case .dark:
            let bg = ANSI.bgCode(36, 40, 50)
            let pad = "\u{001B}[\(bg)m"
            let chevron = isFirstLine
                ? "\u{001B}[1;\(ANSI.fgCode(245, 132, 58));\(bg)m›"
                : "\(pad) "
            let textStyle = isPlaceholder
                ? "\u{001B}[22;\(ANSI.fgCode(123, 132, 148));\(bg)m"
                : "\u{001B}[22;39;\(bg)m"
            return "\(pad) \(chevron)\(pad) \(textStyle)\(content)\(pad)\(trailing)\u{001B}[0m"

        case .unknown:
            let prefix = isFirstLine ? " \(ANSI.boldCyan("›")) " : "   "
            let body = isPlaceholder ? ANSI.dim(content) : content
            return prefix + body
        }
    }

    private func renderStyledBoxRow(
        boxWidth: Int,
        isFirstLine: Bool,
        row: VoiceBoxRow
    ) -> String {
        let trailing = String(repeating: " ", count: max(0, boxWidth - 3 - row.plainWidth))
        switch theme {
        case .light:
            let bg = ANSI.bgCode(243, 244, 246)
            let pad = "\u{001B}[\(bg)m"
            let chevron = isFirstLine
                ? "\u{001B}[1;\(ANSI.fgCode(31, 41, 55));\(bg)m›"
                : "\(pad) "
            return "\(pad) \(chevron)\(pad) \(row.styledContent)\(pad)\(trailing)\u{001B}[0m"

        case .dark:
            let bg = ANSI.bgCode(36, 40, 50)
            let pad = "\u{001B}[\(bg)m"
            let chevron = isFirstLine
                ? "\u{001B}[1;\(ANSI.fgCode(245, 132, 58));\(bg)m›"
                : "\(pad) "
            return "\(pad) \(chevron)\(pad) \(row.styledContent)\(pad)\(trailing)\u{001B}[0m"

        case .unknown:
            let prefix = isFirstLine ? " \(ANSI.boldCyan("›")) " : "   "
            return prefix + row.styledContent
        }
    }

    private func renderBoxPaddingRow(boxWidth: Int) -> String {
        switch theme {
        case .light:
            return "\u{001B}[\(ANSI.bgCode(243, 244, 246))m\(String(repeating: " ", count: boxWidth))\u{001B}[0m"
        case .dark:
            return "\u{001B}[\(ANSI.bgCode(36, 40, 50))m\(String(repeating: " ", count: boxWidth))\u{001B}[0m"
        case .unknown:
            return ANSI.dim(String(repeating: "─", count: boxWidth))
        }
    }

    private func renderDockFrame(cols: Int, rows: Int) -> (content: String, cursorRowOffset: Int) {
        let boxWidth = max(24, cols - 1)
        let innerCols = max(10, boxWidth - 4)
        let layout = layoutInputRows(innerCols: innerCols)
        let voiceActive = voiceController?.isActive == true
        let voiceBoxRows = voiceController?.renderBoxRows(innerCols: innerCols, theme: theme)

        var renderedRows: [String] = []
        renderedRows.append("")

        // Live activity spinner row
        let spinner = ANSI.cyan(Self.spinnerFrames[spinnerIndex])
        let activityText = TerminalRenderer.truncateDisplayWidth(
            transientStatus ?? "Working…",
            maxWidth: max(8, boxWidth - 5)
        )
        renderedRows.append("  \(spinner) \(ANSI.dim(activityText))")

        let boxTopRowIndex = renderedRows.count
        renderedRows.append(renderBoxPaddingRow(boxWidth: boxWidth))
        if chars.isEmpty {
            if let voiceBoxRows, !voiceBoxRows.isEmpty {
                for (idx, voiceRow) in voiceBoxRows.enumerated() {
                    renderedRows.append(renderStyledBoxRow(
                        boxWidth: boxWidth,
                        isFirstLine: idx == 0,
                        row: voiceRow
                    ))
                }
            } else {
                let voiceHintSuffix = voiceMode == .hold ? "(Hold Fn to speak)" : "(Press Fn to speak)"
                let voiceHintPlaceholder = "\(placeholder) \(voiceHintSuffix)"
                let effectivePlaceholder = (voiceController != nil && ANSI.displayWidth(voiceHintPlaceholder) <= innerCols)
                    ? voiceHintPlaceholder
                    : placeholder
                let clippedPlaceholder = TerminalRenderer.truncateDisplayWidth(effectivePlaceholder, maxWidth: innerCols)
                renderedRows.append(renderBoxRow(
                    boxWidth: boxWidth,
                    isFirstLine: true,
                    content: clippedPlaceholder,
                    isPlaceholder: true
                ))
            }
        } else {
            for (rowIdx, rowText) in layout.rows.enumerated() {
                renderedRows.append(renderBoxRow(
                    boxWidth: boxWidth,
                    isFirstLine: rowIdx == 0,
                    content: rowText,
                    isPlaceholder: false
                ))
            }
            if let voiceBoxRows, !voiceBoxRows.isEmpty {
                for voiceRow in voiceBoxRows {
                    renderedRows.append(renderStyledBoxRow(
                        boxWidth: boxWidth,
                        isFirstLine: false,
                        row: voiceRow
                    ))
                }
            }
        }
        renderedRows.append(renderBoxPaddingRow(boxWidth: boxWidth))

        // Live inline popup OR footer row (never replaced by voice state)
        if !voiceActive, let popup = activePopup {
            let overhead = renderedRows.count + 2
            let maxVisible = max(1, min(8, rows - overhead - 1))
            renderedRows.append(contentsOf: InteractivePrompt.renderPopupRows(
                popup: popup,
                selected: popupSelected,
                scrollOffset: &popupScrollOffset,
                boxWidth: boxWidth,
                maxVisible: maxVisible
            ))
        } else {
            let leftHintPlain = " Ctrl+C stop · Enter steer · / commands"
            let leftHintWidth = ANSI.displayWidth(leftHintPlain)
            let currentStatus = statusLineProvider()
            if !currentStatus.isEmpty {
                let truncatedStatus = InteractivePrompt.truncateToDisplayWidth(currentStatus, maxWidth: boxWidth)
                let statusWidth = ANSI.displayWidth(truncatedStatus)
                if leftHintWidth + 2 + statusWidth <= boxWidth {
                    let gap = String(repeating: " ", count: boxWidth - leftHintWidth - statusWidth)
                    renderedRows.append("\(ANSI.dim(leftHintPlain))\(gap)\(truncatedStatus)")
                } else {
                    let pad = String(repeating: " ", count: max(0, boxWidth - statusWidth))
                    renderedRows.append("\(pad)\(truncatedStatus)")
                }
            } else {
                renderedRows.append(ANSI.dim(TerminalRenderer.truncateDisplayWidth(leftHintPlain, maxWidth: boxWidth)))
            }
        }

        var content = renderedRows.joined(separator: "\n")
        let totalRows = renderedRows.count
        let targetRow = boxTopRowIndex + 1 + layout.cursorRow
        let targetCol = 3 + layout.cursorCol
        let upRows = (totalRows - 1) - targetRow
        if upRows > 0 {
            content += "\u{001B}[\(upRows)A"
        }
        content += "\r"
        if targetCol > 0 {
            content += "\u{001B}[\(targetCol)C"
        }
        content += voiceActive ? "\u{001B}[?25l" : "\u{001B}[?25h"
        return (content, targetRow)
    }
}
