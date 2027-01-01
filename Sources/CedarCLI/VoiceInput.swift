import AppKit
import CoreGraphics
import Darwin
import Foundation
import ModelCraftKit

enum ComposerBoxTheme {
    case light
    case dark
    case unknown

    var backgroundSGR: String? {
        switch self {
        case .light: ANSI.bgCode(243, 244, 246)
        case .dark: ANSI.bgCode(36, 40, 50)
        case .unknown: nil
        }
    }

    func styled(
        _ text: String,
        fg: (UInt8, UInt8, UInt8)? = nil,
        bold: Bool = false,
        dim: Bool = false
    ) -> String {
        guard ANSI.isColorEnabled else { return text }
        var codes: [String] = []
        if bold {
            codes.append("1")
        } else if dim {
            codes.append("2")
        } else {
            codes.append("22")
        }
        if let fg {
            codes.append(ANSI.fgCode(fg.0, fg.1, fg.2))
        } else {
            codes.append("39")
        }
        if let bg = backgroundSGR {
            codes.append(bg)
            return "\u{001B}[\(codes.joined(separator: ";"))m\(text)"
        }
        return "\u{001B}[\(codes.joined(separator: ";"))m\(text)\u{001B}[0m"
    }
}

struct VoiceBoxRow {
    let styledContent: String
    let plainWidth: Int
}

/// Monitors the hardware macOS `Fn` (Globe) key for voice recording (hold-to-talk
/// or press-to-toggle) while the host terminal is focused.
///
/// Combines a listen-only `CGEventTap` for `.flagsChanged` (instant press/release)
/// with a lightweight `CGEventSource.flagsState` watchdog so detection works reliably
/// on Apple Silicon Macs without requiring Input Monitoring permission and never
/// gets stuck if a key-up event is dropped.
@MainActor
final class FnKeyMonitor {
    private static let holdDelayNs: UInt64 = 180_000_000 // 180ms ignores quick Globe/IME taps in hold mode
    private static let pollIntervalNs: UInt64 = 20_000_000 // 20ms catches quick taps and acts as release watchdog
    private static let recentTTYGraceSeconds: TimeInterval = 0.12
    private static let fnKeyCodes: Set<Int64> = [63, 179] // kVK_Function (0x3F), Globe (0xB3)
    private static let otherModifiers: CGEventFlags = [
        .maskCommand, .maskControl, .maskAlternate, .maskShift,
    ]
    private static let navigationKeyCodes: [CGKeyCode] = [
        115, // Home
        116, // PageUp
        117, // ForwardDelete
        119, // End
        121, // PageDown
        123, // LeftArrow
        124, // RightArrow
        125, // DownArrow
        126, // UpArrow
    ]

    private let hostMatcher = HostTerminalMatcher()
    private var isRunning = false
    private var isTerminalFocused = true
    private var lastTTYKeyTime: Date = .distantPast
    private var fnIsDown = false
    private var holdTriggered = false
    private var pendingToggleStart = false
    private var suppressedUntilRelease = false
    private var holdTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var eventTapRunner: EventTapRunner?

    var mode: VoiceInputMode {
        didSet {
            guard mode != oldValue else { return }
            holdTask?.cancel()
            holdTask = nil
            pendingToggleStart = false
            if fnIsDown && !holdTriggered {
                suppressedUntilRelease = true
            }
        }
    }

    var isVoiceActive: (@MainActor () -> Bool)?
    var canStopVoice: (@MainActor () -> Bool)?
    var onStartRecording: (@MainActor () -> Void)?
    var onStopRecording: (@MainActor () -> Void)?

    init(mode: VoiceInputMode) {
        self.mode = mode
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        holdTriggered = false
        pendingToggleStart = false
        lastTTYKeyTime = .distantPast

        // If Fn is already held when entering the composer (e.g. across transitions),
        // wait for a fresh release before arming a new press.
        let initialFlags = CGEventSource.flagsState(.combinedSessionState)
        if initialFlags.contains(.maskSecondaryFn) {
            fnIsDown = true
            suppressedUntilRelease = true
        } else {
            fnIsDown = false
            suppressedUntilRelease = false
        }

        let runner = EventTapRunner { [weak self] flags, keyCode in
            Task { @MainActor [weak self] in
                self?.handleFlagsSample(flags: flags, keyCode: keyCode, fromTap: true)
            }
        }
        runner.start()
        eventTapRunner = runner

        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.pollIntervalNs)
                guard !Task.isCancelled, let self, self.isRunning else { break }
                let flags = CGEventSource.flagsState(.combinedSessionState)
                self.handleFlagsSample(flags: flags, keyCode: nil, fromTap: false)
            }
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        holdTask?.cancel()
        holdTask = nil
        pollTask?.cancel()
        pollTask = nil
        eventTapRunner?.stop()
        eventTapRunner = nil
        fnIsDown = false
        holdTriggered = false
        pendingToggleStart = false
        suppressedUntilRelease = false
    }

    func noteTTYActivity() {
        lastTTYKeyTime = Date()
        if fnIsDown && !holdTriggered {
            suppressCurrentPress()
        }
    }

    func setTerminalFocused(_ focused: Bool) {
        isTerminalFocused = focused
        if !focused && fnIsDown && !holdTriggered {
            suppressCurrentPress()
        }
    }

    func cancelActiveInteraction() {
        holdTask?.cancel()
        holdTask = nil
        holdTriggered = false
        pendingToggleStart = false
        if fnIsDown {
            suppressedUntilRelease = true
        }
    }

    private func suppressCurrentPress() {
        holdTask?.cancel()
        holdTask = nil
        pendingToggleStart = false
        suppressedUntilRelease = true
    }

    private func isHostTerminalActive() -> Bool {
        isTerminalFocused && hostMatcher.isFrontmost()
    }

    private static func isAnyNavigationKeyDown() -> Bool {
        for code in navigationKeyCodes {
            if CGEventSource.keyState(.combinedSessionState, key: code) {
                return true
            }
        }
        return false
    }

    private func handleFlagsSample(flags: CGEventFlags, keyCode: Int64?, fromTap: Bool) {
        guard isRunning else { return }

        let rawFnDown = flags.contains(.maskSecondaryFn)
        let hasOtherMods = !flags.intersection(Self.otherModifiers).isEmpty

        if !rawFnDown {
            if fnIsDown {
                fnIsDown = false
                holdTask?.cancel()
                holdTask = nil
                let wasHoldTriggered = holdTriggered
                let wasPendingToggleStart = pendingToggleStart
                let wasSuppressed = suppressedUntilRelease
                holdTriggered = false
                pendingToggleStart = false
                suppressedUntilRelease = false

                if wasHoldTriggered {
                    onStopRecording?()
                } else if wasPendingToggleStart && !wasSuppressed && mode == .toggle {
                    if isHostTerminalActive(),
                       Date().timeIntervalSince(lastTTYKeyTime) >= Self.recentTTYGraceSeconds,
                       !Self.isAnyNavigationKeyDown(),
                       isVoiceActive?() != true {
                        onStartRecording?()
                    }
                }
            }
            return
        }

        if hasOtherMods {
            if !fnIsDown {
                fnIsDown = true
            }
            if !holdTriggered {
                suppressCurrentPress()
            }
            return
        }

        guard !fnIsDown else { return }

        if fromTap, let keyCode, !Self.fnKeyCodes.contains(keyCode) {
            return
        }

        fnIsDown = true

        guard isHostTerminalActive(),
              Date().timeIntervalSince(lastTTYKeyTime) >= Self.recentTTYGraceSeconds,
              !Self.isAnyNavigationKeyDown() else {
            suppressedUntilRelease = true
            return
        }

        suppressedUntilRelease = false
        holdTriggered = false
        pendingToggleStart = false

        switch mode {
        case .hold:
            guard isVoiceActive?() != true else {
                suppressedUntilRelease = true
                return
            }
            holdTask?.cancel()
            holdTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: Self.holdDelayNs)
                guard !Task.isCancelled, let self,
                      self.isRunning,
                      self.mode == .hold,
                      self.fnIsDown,
                      !self.suppressedUntilRelease,
                      !self.holdTriggered else {
                    return
                }

                let liveFlags = CGEventSource.flagsState(.combinedSessionState)
                guard liveFlags.contains(.maskSecondaryFn),
                      liveFlags.intersection(Self.otherModifiers).isEmpty,
                      self.isHostTerminalActive(),
                      Date().timeIntervalSince(self.lastTTYKeyTime) >= Self.recentTTYGraceSeconds,
                      !Self.isAnyNavigationKeyDown(),
                      self.isVoiceActive?() != true else {
                    self.suppressedUntilRelease = true
                    return
                }

                self.holdTriggered = true
                self.onStartRecording?()
            }

        case .toggle:
            if canStopVoice?() == true {
                suppressedUntilRelease = true
                onStopRecording?()
            } else if isVoiceActive?() == true {
                suppressedUntilRelease = true
            } else {
                pendingToggleStart = true
            }
        }
    }
}

private final class EventTapRunner: @unchecked Sendable {
    private final class TapContext: @unchecked Sendable {
        let lock = NSLock()
        var tap: CFMachPort?
        var runLoop: CFRunLoop?
        var stopped = false
        let onEvent: @Sendable (CGEventFlags, Int64) -> Void

        init(onEvent: @escaping @Sendable (CGEventFlags, Int64) -> Void) {
            self.onEvent = onEvent
        }
    }

    private let context: TapContext

    init(onEvent: @escaping @Sendable (CGEventFlags, Int64) -> Void) {
        self.context = TapContext(onEvent: onEvent)
    }

    func start() {
        let context = self.context
        let thread = Foundation.Thread {
            let mask: CGEventMask = (1 << CGEventType.flagsChanged.rawValue)
            let userInfo = Unmanaged.passRetained(context).toOpaque()

            let callback: CGEventTapCallBack = { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let ctx = Unmanaged<TapContext>.fromOpaque(refcon).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    let activeTap: CFMachPort? = ctx.lock.withLock { ctx.stopped ? nil : ctx.tap }
                    if let activeTap {
                        CGEvent.tapEnable(tap: activeTap, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }
                guard type == .flagsChanged else {
                    return Unmanaged.passUnretained(event)
                }
                let flags = event.flags
                let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                ctx.onEvent(flags, keyCode)
                return Unmanaged.passUnretained(event)
            }

            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .listenOnly,
                eventsOfInterest: mask,
                callback: callback,
                userInfo: userInfo
            ) else {
                Unmanaged<TapContext>.fromOpaque(userInfo).release()
                return
            }

            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            let runLoop = CFRunLoopGetCurrent()

            let alreadyStopped: Bool = context.lock.withLock {
                if context.stopped {
                    return true
                }
                context.tap = tap
                context.runLoop = runLoop
                return false
            }

            if !alreadyStopped, let source {
                CFRunLoopAddSource(runLoop, source, .commonModes)
                CGEvent.tapEnable(tap: tap, enable: true)
                CFRunLoopRun()
                CFRunLoopRemoveSource(runLoop, source, .commonModes)
            }

            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            context.lock.withLock {
                context.tap = nil
                context.runLoop = nil
            }
            Unmanaged<TapContext>.fromOpaque(userInfo).release()
        }
        thread.name = "com.zhanghongshen.modelcraft-cli.fn-key-monitor"
        thread.start()
    }

    func stop() {
        let (tap, runLoop): (CFMachPort?, CFRunLoop?) = context.lock.withLock {
            context.stopped = true
            return (context.tap, context.runLoop)
        }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let runLoop {
            CFRunLoopStop(runLoop)
        }
    }
}

private struct HostTerminalMatcher {
    private let hostAppPID: pid_t?
    private let fallbackBundleIDs: Set<String>

    init() {
        let regularApps = Dictionary(
            uniqueKeysWithValues: NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular }
                .map { ($0.processIdentifier, $0) }
        )
        var resolvedPID: pid_t?
        var current = getpid()
        var depth = 0
        while current > 1 && depth < 32 {
            if regularApps[current] != nil {
                resolvedPID = current
                break
            }
            guard let next = Self.parentPID(of: current), next != current else { break }
            current = next
            depth += 1
        }
        self.hostAppPID = resolvedPID

        // Fallback for daemonized multiplexers (e.g. tmux) where ppid reaches launchd.
        let termProgram = ProcessInfo.processInfo.environment["TERM_PROGRAM"]?.lowercased() ?? ""
        switch termProgram {
        case "apple_terminal":
            self.fallbackBundleIDs = ["com.apple.Terminal"]
        case "iterm.app":
            self.fallbackBundleIDs = ["com.googlecode.iterm2"]
        case "ghostty":
            self.fallbackBundleIDs = ["com.mitchellh.ghostty"]
        case "wezterm":
            self.fallbackBundleIDs = ["com.github.wez.wezterm"]
        case "warpterminal":
            self.fallbackBundleIDs = ["dev.warp.Warp-Stable", "dev.warp.Warp-Preview"]
        case "vscode":
            self.fallbackBundleIDs = [
                "com.microsoft.VSCode",
                "com.microsoft.VSCodeInsiders",
                "com.todesktop.230313mzl4w4u92",
                "com.exafunction.windsurf",
            ]
        default:
            self.fallbackBundleIDs = []
        }
    }

    @MainActor
    func isFrontmost() -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return true }
        if let hostAppPID {
            return front.processIdentifier == hostAppPID
        }
        if !fallbackBundleIDs.isEmpty, let bundleID = front.bundleIdentifier {
            return fallbackBundleIDs.contains(bundleID)
        }
        return true
    }

    private static func parentPID(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let result = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard result == size else { return nil }
        return pid_t(info.pbi_ppid)
    }
}

/// Manages interactive voice capture, reactive waveform animation, and local transcription
/// rendered directly inside the composer box.
@MainActor
final class VoiceComposerController {
    private static let spinnerFrames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
    private static let waveBars = ["▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"]
    private static let historyCapacity = 40
    private static let tickIntervalNs: UInt64 = 50_000_000 // 20 FPS smooth waveform

    private let sttService: STTService
    var mode: VoiceInputMode

    private(set) var state: STTService.State = .idle
    private(set) var transientNotice: (text: String, isError: Bool)?

    private var sessionID: UInt64 = 0
    private var recordTask: Task<Void, Never>?
    private var drainingTask: Task<Void, Never>?
    private var tickTask: Task<Void, Never>?
    private var pendingStop = false
    private var didEnterRecording = false
    private var smoothedLevel: Float = 0
    private var waveHistory: [Float] = Array(repeating: 0, count: historyCapacity)
    private var frameTick = 0
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    var onUpdate: (@MainActor () -> Void)?
    var onTranscript: (@MainActor (String) -> Void)?
    var onError: (@MainActor (Error) -> Void)?

    init(sttService: STTService, mode: VoiceInputMode = .hold) {
        self.sttService = sttService
        self.mode = mode
    }

    var isActive: Bool {
        state != .idle || recordTask != nil
    }

    var canStop: Bool {
        isActive && (state == .loading || state == .recording)
    }

    func start() {
        guard !isActive else { return }

        sessionID &+= 1
        let currentSession = sessionID
        transientNotice = nil
        pendingStop = false
        didEnterRecording = false
        state = .loading
        frameTick = 0
        smoothedLevel = 0
        waveHistory = Array(repeating: 0, count: Self.historyCapacity)

        let priorDrain = drainingTask
        drainingTask = nil

        startTickLoop(for: currentSession)
        onUpdate?()

        recordTask = Task { @MainActor [weak self] in
            if let priorDrain {
                await priorDrain.value
            }
            guard let self, self.sessionID == currentSession else { return }

            if self.pendingStop {
                self.finishSession()
                self.onUpdate?()
                self.resumeIdleWaiters()
                return
            }

            self.sttService.onStateChange = { [weak self] newState in
                guard let self, self.sessionID == currentSession else { return }
                guard newState != .idle else { return }
                if self.state != newState {
                    self.state = newState
                    if newState == .recording {
                        self.didEnterRecording = true
                        self.smoothedLevel = 0
                        self.waveHistory = Array(repeating: 0, count: Self.historyCapacity)
                    }
                }
                if self.pendingStop && (newState == .loading || newState == .recording) {
                    self.pendingStop = false
                    self.sttService.stop()
                }
                self.onUpdate?()
            }

            do {
                let rawTranscript = try await self.sttService.record()
                guard self.sessionID == currentSession else { return }
                let capturedAudio = self.didEnterRecording
                self.finishSession()

                let normalized = Self.normalizeTranscript(rawTranscript)
                if normalized.isEmpty {
                    if capturedAudio {
                        self.transientNotice = ("No speech detected.", false)
                    }
                    self.onUpdate?()
                } else {
                    self.onTranscript?(normalized)
                }
                self.resumeIdleWaiters()
            } catch is CancellationError {
                guard self.sessionID == currentSession else { return }
                self.finishSession()
                self.onUpdate?()
                self.resumeIdleWaiters()
            } catch {
                guard self.sessionID == currentSession else { return }
                self.finishSession()
                if let onError = self.onError {
                    onError(error)
                } else {
                    self.transientNotice = (error.localizedDescription, true)
                }
                self.onUpdate?()
                self.resumeIdleWaiters()
            }
        }
    }

    func stop() {
        guard canStop else { return }
        if sttService.state == .loading || sttService.state == .recording {
            sttService.stop()
        } else {
            pendingStop = true
        }
    }

    func cancel() {
        guard isActive || drainingTask != nil else { return }
        sessionID &+= 1
        pendingStop = false
        didEnterRecording = false
        tickTask?.cancel()
        tickTask = nil
        sttService.onStateChange = nil
        sttService.cancel()
        if let active = recordTask {
            active.cancel()
            drainingTask = active
            recordTask = nil
        }
        state = .idle
        smoothedLevel = 0
        onUpdate?()
        resumeIdleWaiters()
    }

    func clearNotice() {
        transientNotice = nil
    }

    func showNotice(_ text: String, isError: Bool = false) {
        transientNotice = (text, isError)
        onUpdate?()
    }

    func waitUntilIdle() async {
        guard isActive else { return }
        await withCheckedContinuation { continuation in
            idleWaiters.append(continuation)
        }
    }

    private func finishSession() {
        tickTask?.cancel()
        tickTask = nil
        recordTask = nil
        pendingStop = false
        didEnterRecording = false
        sttService.onStateChange = nil
        state = .idle
        smoothedLevel = 0
    }

    private func resumeIdleWaiters() {
        let waiters = idleWaiters
        idleWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func startTickLoop(for targetSession: UInt64) {
        tickTask?.cancel()
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.tickIntervalNs)
                guard !Task.isCancelled, let self, self.sessionID == targetSession, self.isActive else {
                    break
                }
                self.frameTick &+= 1
                if self.state == .recording {
                    let raw = min(1, max(0, self.sttService.level))
                    // AudioRecorder.level is squared; expand gently so normal speech moves expressively.
                    let perceptual = powf(raw, 0.55)
                    let alpha: Float = perceptual > self.smoothedLevel ? 0.72 : 0.38
                    self.smoothedLevel += (perceptual - self.smoothedLevel) * alpha
                    self.waveHistory.append(self.smoothedLevel)
                    if self.waveHistory.count > Self.historyCapacity {
                        self.waveHistory.removeFirst()
                    }
                }
                self.onUpdate?()
            }
        }
    }

    // MARK: - In-Box Rendering

    /// Returns styled rows to render inside the composer box when voice capture is active
    /// or a transient voice notice is pending; returns `nil` when idle with no notice.
    func renderBoxRows(innerCols: Int, theme: ComposerBoxTheme) -> [VoiceBoxRow]? {
        let maxCols = max(10, innerCols)

        if isActive {
            switch state {
            case .loading, .idle:
                let spinner = Self.spinnerFrames[(frameTick / 2) % Self.spinnerFrames.count]
                let label = "Starting microphone…"
                let leftPlain = "\(spinner) \(label)"
                let leftStyled = theme.styled(spinner, fg: Self.cyanColor(for: theme), bold: true)
                    + theme.styled(" \(label)", fg: Self.mutedColor(for: theme))
                return [
                    Self.fitBoxRow(
                        leftStyled: leftStyled,
                        leftPlain: leftPlain,
                        rightPlain: "Esc cancel",
                        innerCols: maxCols,
                        theme: theme
                    )
                ]

            case .recording:
                return [
                    Self.renderRecordingRow(
                        history: waveHistory,
                        mode: mode,
                        innerCols: maxCols,
                        theme: theme
                    )
                ]

            case .transcribing:
                let spinner = Self.spinnerFrames[(frameTick / 2) % Self.spinnerFrames.count]
                let label = "Transcribing…"
                let leftPlain = "\(spinner) \(label)"
                let leftStyled = theme.styled(spinner, fg: Self.cyanColor(for: theme), bold: true)
                    + theme.styled(" \(label)", fg: Self.mutedColor(for: theme))
                return [
                    Self.fitBoxRow(
                        leftStyled: leftStyled,
                        leftPlain: leftPlain,
                        rightPlain: "Esc cancel",
                        innerCols: maxCols,
                        theme: theme
                    )
                ]
            }
        }

        if let notice = transientNotice {
            if notice.isError {
                let textBudget = max(8, maxCols - 2)
                let wrapped = Self.wrapPlainText(notice.text, maxWidth: textBudget)
                let warnColor: (UInt8, UInt8, UInt8) = theme == .light ? (196, 52, 34) : (245, 102, 74)
                let textColor: (UInt8, UInt8, UInt8) = theme == .light ? (160, 88, 18) : (238, 192, 92)
                return wrapped.enumerated().map { index, line in
                    if index == 0 {
                        let styled = theme.styled("⚠", fg: warnColor, bold: true)
                            + theme.styled(" \(line)", fg: textColor)
                        return VoiceBoxRow(styledContent: styled, plainWidth: 2 + ANSI.displayWidth(line))
                    }
                    let styled = theme.styled("  \(line)", fg: textColor)
                    return VoiceBoxRow(styledContent: styled, plainWidth: 2 + ANSI.displayWidth(line))
                }
            }
            let clipped = TerminalRenderer.truncateDisplayWidth(notice.text, maxWidth: maxCols)
            let styled = theme.styled(clipped, fg: Self.mutedColor(for: theme))
            return [VoiceBoxRow(styledContent: styled, plainWidth: ANSI.displayWidth(clipped))]
        }

        return nil
    }

    private static func renderRecordingRow(
        history: [Float],
        mode: VoiceInputMode,
        innerCols: Int,
        theme: ComposerBoxTheme
    ) -> VoiceBoxRow {
        let hintCandidates: [String] = switch mode {
        case .hold:
            ["Release Fn · Esc cancel", "Release Fn", ""]
        case .toggle:
            ["Press Fn to stop · Esc cancel", "Press Fn", ""]
        }
        var chosenHint = ""
        var barCount = min(historyCapacity, max(8, innerCols))
        for hint in hintCandidates {
            let hintNeed = hint.isEmpty ? 0 : (ANSI.displayWidth(hint) + 3)
            let available = innerCols - hintNeed
            let minBars = hint.isEmpty ? 8 : 14
            if available >= minBars {
                chosenHint = hint
                barCount = min(historyCapacity, available)
                break
            }
        }
        barCount = max(5, min(barCount, innerCols))

        let waveStyled = renderScrollingWaveform(
            history: history,
            barCount: barCount,
            theme: theme
        )

        guard !chosenHint.isEmpty else {
            return VoiceBoxRow(styledContent: waveStyled, plainWidth: barCount)
        }

        let hintWidth = ANSI.displayWidth(chosenHint)
        let gapCount = max(2, innerCols - barCount - hintWidth)
        let gap = theme.styled(String(repeating: " ", count: gapCount), fg: nil)
        let hintStyled = theme.styled(chosenHint, fg: mutedColor(for: theme))
        return VoiceBoxRow(
            styledContent: waveStyled + gap + hintStyled,
            plainWidth: barCount + gapCount + hintWidth
        )
    }

    /// Renders a right-to-left scrolling waveform: newest audio enters on the right
    /// and older samples flow toward the left.
    private static func renderScrollingWaveform(
        history: [Float],
        barCount: Int,
        theme: ComposerBoxTheme
    ) -> String {
        let samples = Array(history.suffix(barCount))
        let leadingPad = max(0, barCount - samples.count)
        var out = ""

        if leadingPad > 0 {
            let quietColor = waveBarColor(levelIndex: 0, theme: theme)
            out += theme.styled(String(repeating: waveBars[0], count: leadingPad), fg: quietColor)
        }

        for sample in samples {
            let clamped = min(1, max(0, sample))
            let barIndex = min(waveBars.count - 1, Int((clamped * Float(waveBars.count - 1)).rounded()))
            let bar = waveBars[barIndex]
            let color = waveBarColor(levelIndex: barIndex, theme: theme)
            out += theme.styled(bar, fg: color)
        }
        return out
    }

    private static func fitBoxRow(
        leftStyled: String,
        leftPlain: String,
        rightPlain: String,
        innerCols: Int,
        theme: ComposerBoxTheme
    ) -> VoiceBoxRow {
        let leftWidth = ANSI.displayWidth(leftPlain)
        let rightWidth = ANSI.displayWidth(rightPlain)
        if !rightPlain.isEmpty, leftWidth + 2 + rightWidth <= innerCols {
            let gapCount = innerCols - leftWidth - rightWidth
            let gap = theme.styled(String(repeating: " ", count: gapCount), fg: nil)
            let rightStyled = theme.styled(rightPlain, fg: mutedColor(for: theme))
            return VoiceBoxRow(
                styledContent: leftStyled + gap + rightStyled,
                plainWidth: leftWidth + gapCount + rightWidth
            )
        }
        if leftWidth <= innerCols {
            return VoiceBoxRow(styledContent: leftStyled, plainWidth: leftWidth)
        }
        let clipped = TerminalRenderer.truncateDisplayWidth(leftPlain, maxWidth: innerCols)
        return VoiceBoxRow(
            styledContent: theme.styled(clipped, fg: mutedColor(for: theme)),
            plainWidth: ANSI.displayWidth(clipped)
        )
    }

    private static func waveBarColor(levelIndex: Int, theme: ComposerBoxTheme) -> (UInt8, UInt8, UInt8) {
        switch theme {
        case .light:
            switch levelIndex {
            case 0: return (172, 180, 192)
            case 1, 2: return (220, 134, 102)
            case 3, 4: return (236, 108, 56)
            default: return (224, 58, 36)
            }
        case .dark, .unknown:
            switch levelIndex {
            case 0: return (92, 100, 116)
            case 1, 2: return (190, 122, 96)
            case 3, 4: return (245, 138, 68)
            default: return (248, 86, 58)
            }
        }
    }

    private static func cyanColor(for theme: ComposerBoxTheme) -> (UInt8, UInt8, UInt8) {
        theme == .light ? (22, 136, 178) : (96, 198, 232)
    }

    private static func mutedColor(for theme: ComposerBoxTheme) -> (UInt8, UInt8, UInt8) {
        theme == .light ? (132, 142, 156) : (126, 136, 152)
    }

    static func wrapPlainText(_ text: String, maxWidth: Int) -> [String] {
        let limit = max(1, maxWidth)
        let collapsed = normalizeTranscript(text)
        guard !collapsed.isEmpty else { return [""] }

        var lines: [String] = []
        var current = ""
        var currentWidth = 0

        func flushCurrent() {
            if !current.isEmpty {
                lines.append(current)
                current = ""
                currentWidth = 0
            }
        }

        for word in collapsed.split(separator: " ") {
            let wordStr = String(word)
            let wordWidth = ANSI.displayWidth(wordStr)
            if currentWidth == 0 {
                if wordWidth <= limit {
                    current = wordStr
                    currentWidth = wordWidth
                } else {
                    for ch in wordStr {
                        let w = ANSI.charDisplayWidth(ch)
                        if currentWidth + w > limit && currentWidth > 0 {
                            flushCurrent()
                        }
                        current.append(ch)
                        currentWidth += w
                    }
                }
            } else if currentWidth + 1 + wordWidth <= limit {
                current += " " + wordStr
                currentWidth += 1 + wordWidth
            } else {
                flushCurrent()
                if wordWidth <= limit {
                    current = wordStr
                    currentWidth = wordWidth
                } else {
                    for ch in wordStr {
                        let w = ANSI.charDisplayWidth(ch)
                        if currentWidth + w > limit && currentWidth > 0 {
                            flushCurrent()
                        }
                        current.append(ch)
                        currentWidth += w
                    }
                }
            }
        }
        flushCurrent()
        return lines.isEmpty ? [""] : lines
    }

    // MARK: - Transcript Normalization & Insertion

    static func normalizeTranscript(_ raw: String) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        return singleLine
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    static func insertTranscript(
        _ transcript: String,
        into chars: inout [Character],
        cursor: inout Int
    ) {
        guard let first = transcript.first, let last = transcript.last else { return }
        let clampedCursor = min(max(cursor, 0), chars.count)
        let prefixSpace = (clampedCursor > 0 && needsSpace(between: chars[clampedCursor - 1], and: first))
            ? " "
            : ""
        let suffixSpace = (clampedCursor < chars.count && needsSpace(between: last, and: chars[clampedCursor]))
            ? " "
            : ""
        let insertion = Array(prefixSpace + transcript + suffixSpace)
        chars.insert(contentsOf: insertion, at: clampedCursor)
        cursor = clampedCursor + prefixSpace.count + transcript.count
    }

    private static func needsSpace(between lhs: Character, and rhs: Character) -> Bool {
        if lhs.isWhitespace || rhs.isWhitespace { return false }
        if isCJK(lhs) || isCJK(rhs) { return false }
        if ".,!?;:)]}".contains(rhs) { return false }
        if "([{".contains(lhs) { return false }
        return true
    }

    private static func isCJK(_ character: Character) -> Bool {
        for scalar in character.unicodeScalars {
            let v = scalar.value
            if (0x3000...0x303F).contains(v)
                || (0x3040...0x30FF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0x4E00...0x9FFF).contains(v)
                || (0xF900...0xFAFF).contains(v)
                || (0xFF00...0xFFEF).contains(v)
                || (0x20000...0x2FA1F).contains(v) {
                return true
            }
        }
        return false
    }
}
