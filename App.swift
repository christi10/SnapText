import SwiftUI
import AppKit
import Carbon.HIToolbox

// Hotkey: ⌘⇧2. Change the three constants together.
private let HOTKEY_KEYCODE = UInt32(kVK_ANSI_2)
private let HOTKEY_MODIFIERS = UInt32(cmdKey | shiftKey)
private let HOTKEY_LABEL = "⌘⇧2"

// Colour of the selection frame and pointer, so it is never mistaken for the system screenshot tool.
private let SELECTION_COLOR = NSColor(red: 0.49, green: 0.36, blue: 1.0, alpha: 1)

// Hotkey that types the clipboard into the focused window (the VM): ⌃⌥⌘V.
private let TYPE_HOTKEY_KEYCODE = UInt32(kVK_ANSI_V)
private let TYPE_HOTKEY_MODIFIERS = UInt32(controlKey | optionKey | cmdKey)
private let TYPE_HOTKEY_LABEL = "⌃⌥⌘V"
// Same, for Claude Code in a terminal: ⌃⌥⌘T. Line breaks go as Ctrl+J, which is a new line there whatever the terminal;
// a terminal that does not pass Shift+Return would send the prompt at every line.
private let TERMINAL_HOTKEY_KEYCODE = UInt32(kVK_ANSI_T)
private let TERMINAL_HOTKEY_MODIFIERS = UInt32(controlKey | optionKey | cmdKey)
private let TERMINAL_HOTKEY_LABEL = "⌃⌥⌘T"
private let TYPE_DELAY_US: UInt32 = 8_000 // pause after each key event; raise it if the VM drops characters
// Characters carried by one key event. 1 types letter by letter and works everywhere tested.
// 16 is faster and the text appears in blocks, but a remote desktop in a browser passes blocks to some apps only
// (Notepad got them, Teams got just the line breaks).
private let TYPE_CHUNK_UNITS = 1
// Line breaks go as Shift+Return: a new line that does not send the message in a chat box or run the line in PowerShell.
// Set to false for plain Return (needed for typing table rows into a spreadsheet).
private let TYPE_NEWLINE_WITH_SHIFT = true
private let TYPE_NEWLINE_DELAY_US: UInt32 = 120_000 // extra pause after a line break; apps drop the next keys while they handle it

// Where the Claude Code CLI is looked for, in order. If none exists, the login shell is asked (`command -v claude`).
private let CLAUDE_CANDIDATES = ["~/.local/bin/claude", "~/.claude/local/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
private let MODEL = "sonnet"
private let TIMEOUT_SECONDS: TimeInterval = 90
// Screenshots up to this size go to Claude inside the request (fast). Larger ones are read with the Read tool, which resizes them.
private let INLINE_MAX_BYTES = 3_000_000

private let SYSTEM_PROMPT = """
You transcribe screenshots so the user can paste the content elsewhere. Your whole reply is put on the clipboard as is.

- Output every piece of text visible in the image, verbatim, in reading order. No preamble, no commentary, no summary, no code fences.
- Keep line breaks and indentation exactly in code, JSON, logs, stack traces, command output and lists, where each line is its own item.
- Prose that is only wrapped by the width of its window is one paragraph: write each paragraph as a single line, with one blank line between paragraphs.
- Write a table as one line per row with a single tab character between cells.
- Keep each language as written (Greek stays Greek). Do not translate, correct spelling or complete cut-off text.
- Copy identifiers, GUIDs, numbers, URLs and tokens character by character. Write � for a character you cannot read instead of guessing.
- When non-text information matters to the meaning (a ticked checkbox, a selected tab, an error icon, a status colour), add it in [square brackets] at that place.
- If the image has no text, reply with a one-line description of it in [square brackets].
"""

private let SELFTEST = CommandLine.arguments.contains("--selftest")
private let LOG_URL = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/SnapText.log")

// One line per step in ~/Library/Logs/SnapText.log. Never the captured text itself.
private func log(_ message: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
    guard let data = line.data(using: .utf8) else { return }
    if let h = try? FileHandle(forWritingTo: LOG_URL) {
        h.seekToEndOfFile()
        h.write(data)
        try? h.close()
    } else {
        try? data.write(to: LOG_URL)
    }
}

private struct ProcResult {
    let status: Int32
    let timedOut: Bool
    let out: String
    let err: String
}

private final class DataBox: @unchecked Sendable {
    var data = Data()
}

private func runProcess(_ path: String, _ args: [String], cwd: URL? = nil, timeout: TimeInterval? = nil, stdinFile: URL? = nil, env: [String: String]? = nil) async -> ProcResult {
    await withCheckedContinuation { cont in
        DispatchQueue.global().async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            p.currentDirectoryURL = cwd
            p.standardInput = stdinFile.flatMap { try? FileHandle(forReadingFrom: $0) } ?? FileHandle.nullDevice
            if let env { p.environment = env }
            let out = Pipe()
            let err = Pipe()
            p.standardOutput = out
            p.standardError = err
            do {
                try p.run()
            } catch {
                cont.resume(returning: ProcResult(status: -1, timedOut: false, out: "", err: error.localizedDescription))
                return
            }
            if let timeout {
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    if p.isRunning { p.terminate() }
                }
            }
            let errBox = DataBox()
            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global().async {
                errBox.data = err.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }
            let outData = out.fileHandleForReading.readDataToEndOfFile()
            group.wait()
            p.waitUntilExit()
            cont.resume(returning: ProcResult(
                status: p.terminationStatus,
                timedOut: p.terminationReason == .uncaughtSignal,
                out: String(data: outData, encoding: .utf8) ?? "",
                err: String(data: errBox.data, encoding: .utf8) ?? ""
            ))
        }
    }
}

private func findClaude() async -> String? {
    for candidate in CLAUDE_CANDIDATES {
        let path = (candidate as NSString).expandingTildeInPath
        if FileManager.default.isExecutableFile(atPath: path) { return path }
    }
    let r = await runProcess("/bin/zsh", ["-lic", "command -v claude"], timeout: 10)
    return r.out.split(whereSeparator: \.isNewline).map(String.init)
        .last { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) }
}

// An app started from Finder has a bare PATH; a claude installed with npm needs `node` next to it.
private func claudeEnvironment(_ claude: String) -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    let dir = (claude as NSString).deletingLastPathComponent
    env["PATH"] = "\(dir):/opt/homebrew/bin:/usr/local/bin:\(env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")"
    return env
}

// The reply text from `--output-format stream-json`: the `result` line, unless it reports an error.
private func streamResult(_ output: String) -> String? {
    for line in output.split(whereSeparator: \.isNewline) {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              obj["type"] as? String == "result" else { continue }
        if obj["is_error"] as? Bool == true { return nil }
        return (obj["result"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return nil
}

private final class CancelFlag: @unchecked Sendable {
    var cancelled = false
}

// Sends the text as key presses. Line breaks and Tab go as real keys, everything else as a Unicode character.
private func typeText(_ text: String, terminal: Bool, cancel: CancelFlag) async {
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        DispatchQueue.global(qos: .userInitiated).async {
            // The hotkey's own modifiers must be up, or the VM sees Ctrl+Alt+<every key>.
            let held: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
            let deadline = Date().addingTimeInterval(3)
            while !CGEventSource.flagsState(.combinedSessionState).intersection(held).isEmpty, Date() < deadline {
                usleep(20_000)
            }
            let src = CGEventSource(stateID: .combinedSessionState)
            func post(_ key: Int, _ down: Bool, flags: CGEventFlags = [], utf16: [UniChar] = []) {
                guard let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(key), keyDown: down) else { return }
                e.flags = flags
                if !utf16.isEmpty {
                    e.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                }
                e.post(tap: .cghidEventTap)
                usleep(TYPE_DELAY_US)
            }
            var chunk: [UniChar] = []
            func flush() {
                guard !chunk.isEmpty else { return }
                post(0, true, utf16: chunk)
                post(0, false, utf16: chunk)
                chunk.removeAll()
            }
            for ch in text {
                if cancel.cancelled { break }
                if ch == "\n" || ch == "\r\n" || ch == "\r" {
                    flush()
                    if terminal {
                        post(kVK_Control, true, flags: .maskControl)
                        post(kVK_ANSI_J, true, flags: .maskControl)
                        post(kVK_ANSI_J, false, flags: .maskControl)
                        post(kVK_Control, false)
                    } else if TYPE_NEWLINE_WITH_SHIFT {
                        post(kVK_Shift, true, flags: .maskShift)
                        post(kVK_Return, true, flags: .maskShift)
                        post(kVK_Return, false, flags: .maskShift)
                        post(kVK_Shift, false)
                    } else {
                        post(kVK_Return, true)
                        post(kVK_Return, false)
                    }
                    usleep(TYPE_NEWLINE_DELAY_US)
                } else if ch == "\t" {
                    flush()
                    post(kVK_Tab, true)
                    post(kVK_Tab, false)
                } else {
                    let utf16 = Array(String(ch).utf16)
                    if chunk.count + utf16.count > TYPE_CHUNK_UNITS { flush() }
                    chunk += utf16
                }
            }
            if !cancel.cancelled { flush() }
            cont.resume()
        }
    }
}

private final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

// Covers one screen: dims it, shows the SnapText pointer and draws the selection frame while dragging.
private final class SelectionView: NSView {
    var onFinish: ((NSRect?) -> Void)?
    private var start: NSPoint?
    private var current: NSPoint?
    private var mouse: NSPoint?

    private static let pointer: NSCursor = {
        let size = NSSize(width: 32, height: 32)
        let image = NSImage(size: size, flipped: false) { _ in
            let cross = NSBezierPath()
            cross.move(to: NSPoint(x: 16, y: 3)); cross.line(to: NSPoint(x: 16, y: 29))
            cross.move(to: NSPoint(x: 3, y: 16)); cross.line(to: NSPoint(x: 29, y: 16))
            NSColor.white.setStroke(); cross.lineWidth = 4; cross.stroke()
            SELECTION_COLOR.setStroke(); cross.lineWidth = 2; cross.stroke()
            let badge = NSRect(x: 19, y: 1, width: 12, height: 12)
            SELECTION_COLOR.setFill(); NSBezierPath(roundedRect: badge, xRadius: 3, yRadius: 3).fill()
            let t = NSAttributedString(string: "T", attributes: [.font: NSFont.boldSystemFont(ofSize: 10), .foregroundColor: NSColor.white])
            t.draw(at: NSPoint(x: badge.midX - t.size().width / 2, y: badge.midY - t.size().height / 2))
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 16, y: 16))
    }()

    private var selection: NSRect? {
        guard let start, let current else { return nil }
        return NSRect(x: min(start.x, current.x), y: min(start.y, current.y), width: abs(start.x - current.x), height: abs(start.y - current.y))
            .intersection(bounds)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: Self.pointer) }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect], owner: self))
    }

    // The cursor rect alone is not applied reliably to an overlay window, so the pointer is also set on every move.
    override func mouseEntered(with event: NSEvent) { Self.pointer.set() }
    override func mouseMoved(with event: NSEvent) { Self.pointer.set(); mouse = convert(event.locationInWindow, from: nil); needsDisplay = true }
    override func mouseExited(with event: NSEvent) { mouse = nil; needsDisplay = true }
    override func mouseDown(with event: NSEvent) { Self.pointer.set(); start = convert(event.locationInWindow, from: nil); current = start; needsDisplay = true }
    override func mouseDragged(with event: NSEvent) { Self.pointer.set(); current = convert(event.locationInWindow, from: nil); needsDisplay = true }
    override func rightMouseDown(with event: NSEvent) { onFinish?(nil) }

    override func mouseUp(with event: NSEvent) {
        guard let rect = selection, rect.width >= 4, rect.height >= 4, let window else { onFinish?(nil); return }
        onFinish?(window.convertToScreen(convert(rect, to: nil)))
    }

    private func drawLabel(_ text: String, near point: NSPoint) {
        let label = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white])
        let size = label.size()
        var box = NSRect(x: point.x, y: point.y, width: size.width + 16, height: size.height + 8)
        box.origin.x = max(4, min(box.origin.x, bounds.maxX - box.width - 4))
        box.origin.y = max(4, min(box.origin.y, bounds.maxY - box.height - 4))
        SELECTION_COLOR.setFill()
        NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        label.draw(at: NSPoint(x: box.minX + 8, y: box.minY + 4))
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.3).setFill()
        bounds.fill()
        if let rect = selection {
            NSColor.clear.setFill()
            rect.fill(using: .copy)
            SELECTION_COLOR.setStroke()
            let frame = NSBezierPath(rect: rect.insetBy(dx: -1, dy: -1))
            frame.lineWidth = 2
            frame.setLineDash([6, 3], count: 2, phase: 0)
            frame.stroke()
            drawLabel("SnapText  \(Int(rect.width)) × \(Int(rect.height))", near: NSPoint(x: rect.minX, y: rect.maxY + 6))
        } else if let mouse {
            drawLabel("SnapText — drag to copy text · Esc cancels", near: NSPoint(x: mouse.x + 18, y: mouse.y - 34))
        }
    }
}

// SnapText's own region picker. Returns the rectangle in screencapture's coordinates (points, origin top-left of the main screen).
@MainActor
final class SelectionOverlay {
    static let shared = SelectionOverlay()

    private var windows: [NSWindow] = []
    private var continuation: CheckedContinuation<CGRect?, Never>?
    private var previousApp: NSRunningApplication?
    private var escHotKey: EventHotKeyRef?

    func select() async -> CGRect? {
        await withCheckedContinuation { cont in
            continuation = cont
            previousApp = NSWorkspace.shared.frontmostApplication
            for screen in NSScreen.screens {
                let w = OverlayWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
                w.isReleasedWhenClosed = false
                w.level = .screenSaver
                w.isOpaque = false
                w.backgroundColor = .clear
                w.hasShadow = false
                w.acceptsMouseMovedEvents = true
                w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
                let view = SelectionView(frame: NSRect(origin: .zero, size: screen.frame.size))
                view.onFinish = { [weak self] rect in self?.finish(rect) }
                w.contentView = view
                w.setFrame(screen.frame, display: true)
                w.orderFrontRegardless()
                windows.append(w)
            }
            NSApp.activate(ignoringOtherApps: true)
            (windows.first { $0.frame.contains(NSEvent.mouseLocation) } ?? windows.first)?.makeKey()
            // Esc as a hotkey, so it cancels even if this app did not get keyboard focus.
            let id = EventHotKeyID(signature: OSType(0x534E_5054), id: 3)
            RegisterEventHotKey(UInt32(kVK_Escape), 0, id, GetApplicationEventTarget(), 0, &escHotKey)
        }
    }

    func cancel() { finish(nil) }

    private func finish(_ cocoaRect: NSRect?) {
        guard let cont = continuation else { return }
        continuation = nil
        if let escHotKey { UnregisterEventHotKey(escHotKey) }
        escHotKey = nil
        windows.forEach { $0.orderOut(nil) }
        windows = []
        previousApp?.activate(options: [])
        previousApp = nil
        guard let r = cocoaRect, let mainHeight = NSScreen.screens.first?.frame.height else {
            cont.resume(returning: nil)
            return
        }
        cont.resume(returning: CGRect(x: r.minX, y: mainHeight - r.maxY, width: r.width, height: r.height))
    }
}

@MainActor
final class SnapStore: ObservableObject {
    static let shared = SnapStore()

    enum Phase { case idle, working, typing, done, failed }

    @Published var phase: Phase = .idle
    @Published var lastText: String?
    @Published var error: String?

    private var busy = false
    private var typingCancel: CancelFlag?
    private var claudePath: String?

    var icon: String {
        switch phase {
        case .idle: return "text.viewfinder"
        case .working: return "hourglass"
        case .typing: return "keyboard"
        case .done: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    func capture() {
        guard !busy else { return }
        // Without this permission screencapture lets you select and then writes nothing, silently.
        guard CGPreflightScreenCaptureAccess() else {
            log("no Screen Recording permission")
            CGRequestScreenCaptureAccess()
            error = "Allow SnapText in System Settings → Privacy & Security → Screen Recording, then quit and reopen it"
            phase = .failed
            NSSound(named: "Basso")?.play()
            return
        }
        busy = true
        Task {
            await run()
            busy = false
        }
    }

    // Pressing the hotkey again while it types stops it.
    func typeClipboard(terminal: Bool = false) {
        if let typingCancel {
            typingCancel.cancelled = true
            return
        }
        guard !busy else { return }
        guard AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) else {
            error = "Allow SnapText in System Settings → Privacy & Security → Accessibility, then press \(TYPE_HOTKEY_LABEL) again"
            phase = .failed
            return
        }
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            error = "The clipboard has no text to type"
            phase = .failed
            return
        }
        busy = true
        error = nil
        phase = .typing
        let cancel = CancelFlag()
        typingCancel = cancel
        Task {
            await typeText(text, terminal: terminal, cancel: cancel)
            typingCancel = nil
            phase = .idle
            busy = false
        }
    }

    func copyLast() {
        if let lastText { copy(lastText) }
    }

    private func run() async {
        let dir = FileManager.default.temporaryDirectory
        let png = dir.appendingPathComponent("snaptext-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: png) }

        // `open SnapText.app --args --selftest` captures a fixed corner of the screen instead of asking for a selection.
        var region = "0,0,900,500"
        if !SELFTEST {
            guard let rect = await SelectionOverlay.shared.select() else {
                log("selection cancelled")
                return
            }
            region = "\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))"
            try? await Task.sleep(nanoseconds: 150_000_000) // let the overlay leave the screen before the shot
        }
        let shotArgs = ["-x", "-R", region, png.path]
        let shot = await runProcess("/usr/sbin/screencapture", shotArgs)
        let size = (try? FileManager.default.attributesOfItem(atPath: png.path)[.size] as? Int) ?? nil
        let shotErr = shot.err.trimmingCharacters(in: .whitespacesAndNewlines)
        log("screencapture status=\(shot.status) file=\(size.map { "\($0) bytes" } ?? "none") stderr=\(shotErr)")
        guard size != nil else {
            if !shotErr.isEmpty {
                error = "Screenshot failed: \(shotErr) — check System Settings → Privacy & Security → Screen Recording"
                phase = .failed
                NSSound(named: "Basso")?.play()
            }
            return
        }

        phase = .working
        error = nil
        if claudePath == nil || !FileManager.default.isExecutableFile(atPath: claudePath!) {
            claudePath = await findClaude()
        }
        guard let claude = claudePath else {
            log("claude not found")
            error = "Claude Code CLI not found. Install it and sign in: https://claude.com/claude-code"
            phase = .failed
            NSSound(named: "Basso")?.play()
            return
        }
        let env = claudeEnvironment(claude)
        let common = [
            "--model", MODEL,
            "--system-prompt", SYSTEM_PROMPT,
            "--strict-mcp-config",
            "--disable-slash-commands",
            "--no-session-persistence",
        ]

        // Fast path: the image travels inside the request, with no tools and without the user's hooks and plugins.
        var text = ""
        var r = ProcResult(status: 0, timedOut: false, out: "", err: "")
        var started = Date()
        if let size, size <= INLINE_MAX_BYTES, let image = try? Data(contentsOf: png) {
            let message: [String: Any] = ["type": "user", "message": ["role": "user", "content": [
                ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": image.base64EncodedString()]],
                ["type": "text", "text": "Transcribe this screenshot."],
            ]]]
            let input = dir.appendingPathComponent("snaptext-\(UUID().uuidString).jsonl")
            defer { try? FileManager.default.removeItem(at: input) }
            if let json = try? JSONSerialization.data(withJSONObject: message), (try? json.write(to: input)) != nil {
                r = await runProcess(claude, [
                    "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--tools", "", "--setting-sources", "project",
                ] + common, cwd: dir, timeout: TIMEOUT_SECONDS, stdinFile: input, env: env)
                text = streamResult(r.out) ?? ""
                log("claude inline status=\(r.status) timedOut=\(r.timedOut) seconds=\(String(format: "%.1f", Date().timeIntervalSince(started))) chars=\(text.count)")
            }
        }

        // Fallback: Claude reads the file itself, with the user's normal settings. Slower, but it resizes big images
        // and works when the sign-in comes from the user's own settings.
        if text.isEmpty {
            started = Date()
            r = await runProcess(claude, [
                "-p", "Read the image file at \(png.path) and transcribe it.",
                "--tools", "Read", "--allowedTools", "Read",
            ] + common, cwd: dir, timeout: TIMEOUT_SECONDS, env: env)
            text = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
            log("claude read status=\(r.status) timedOut=\(r.timedOut) seconds=\(String(format: "%.1f", Date().timeIntervalSince(started))) chars=\(text.count) stderr=\(r.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        if r.status == 0, !text.isEmpty {
            copy(text)
            lastText = text
            phase = .done
            NSSound(named: "Glass")?.play()
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            phase = .idle
        } else {
            let detail = r.err.trimmingCharacters(in: .whitespacesAndNewlines)
            if r.timedOut {
                error = "Timed out after \(Int(TIMEOUT_SECONDS))s"
            } else if !detail.isEmpty {
                error = detail
            } else if !text.isEmpty {
                error = text
            } else {
                error = "claude exited with status \(r.status) and no output"
            }
            phase = .failed
            NSSound(named: "Basso")?.play()
        }
    }

    private func copy(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.declareTypes([.string], owner: nil)
        pb.setString(text, forType: .string)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var hotKeyRef: EventHotKeyRef?
    private var typeHotKeyRef: EventHotKeyRef?
    private var terminalHotKeyRef: EventHotKeyRef?

    func applicationDidFinishLaunching(_ notification: Notification) {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let id = hk.id
            log("hotkey id=\(id)")
            Task { @MainActor in
                switch id {
                case 2: SnapStore.shared.typeClipboard()
                case 3: SelectionOverlay.shared.cancel()
                case 4: SnapStore.shared.typeClipboard(terminal: true)
                default: SnapStore.shared.capture()
                }
            }
            return noErr
        }, 1, &spec, nil, nil)

        let id = EventHotKeyID(signature: OSType(0x534E_5054), id: 1) // 'SNPT'
        let status = RegisterEventHotKey(HOTKEY_KEYCODE, HOTKEY_MODIFIERS, id, GetApplicationEventTarget(), 0, &hotKeyRef)
        if status != noErr {
            SnapStore.shared.error = "Could not register \(HOTKEY_LABEL) (status \(status)) — another app may own it"
            SnapStore.shared.phase = .failed
        }

        if SELFTEST { SnapStore.shared.capture() }

        let typeId = EventHotKeyID(signature: OSType(0x534E_5054), id: 2)
        let typeStatus = RegisterEventHotKey(TYPE_HOTKEY_KEYCODE, TYPE_HOTKEY_MODIFIERS, typeId, GetApplicationEventTarget(), 0, &typeHotKeyRef)
        if typeStatus != noErr {
            SnapStore.shared.error = "Could not register \(TYPE_HOTKEY_LABEL) (status \(typeStatus)) — another app may own it"
            SnapStore.shared.phase = .failed
        }

        let terminalId = EventHotKeyID(signature: OSType(0x534E_5054), id: 4)
        let terminalStatus = RegisterEventHotKey(TERMINAL_HOTKEY_KEYCODE, TERMINAL_HOTKEY_MODIFIERS, terminalId, GetApplicationEventTarget(), 0, &terminalHotKeyRef)
        if terminalStatus != noErr {
            SnapStore.shared.error = "Could not register \(TERMINAL_HOTKEY_LABEL) (status \(terminalStatus)) — another app may own it"
            SnapStore.shared.phase = .failed
        }
    }
}

struct MenuContent: View {
    @ObservedObject var store: SnapStore

    var body: some View {
        Button("Capture  \(HOTKEY_LABEL)") { store.capture() }
        Text("Type clipboard into the focused window  \(TYPE_HOTKEY_LABEL)")
        Text("Same into Claude Code in a terminal  \(TERMINAL_HOTKEY_LABEL)")
        Divider()
        if let err = store.error {
            Text("Error: \(preview(err))")
        } else if let text = store.lastText {
            Text("Copied: \(preview(text))")
            Button("Copy again") { store.copyLast() }
        } else {
            Text("Nothing captured yet")
        }
        Divider()
        Button("Quit") { NSApp.terminate(nil) }
    }

    private func preview(_ s: String) -> String {
        let line = s.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.count > 70 ? String(line.prefix(70)) + "…" : line
    }
}

@main
struct SnapTextApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var store = SnapStore.shared

    var body: some Scene {
        MenuBarExtra {
            MenuContent(store: store)
        } label: {
            Image(systemName: store.icon)
        }
        .menuBarExtraStyle(.menu)
    }
}
