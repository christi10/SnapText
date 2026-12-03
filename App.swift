import SwiftUI
import AppKit
import Carbon.HIToolbox

// Hotkey: ⌘⇧2. Change the three constants together.
private let HOTKEY_KEYCODE = UInt32(kVK_ANSI_2)
private let HOTKEY_MODIFIERS = UInt32(cmdKey | shiftKey)
private let HOTKEY_LABEL = "⌘⇧2"

// Hotkey that types the clipboard into the focused window (the VM): ⌃⌥⌘V.
private let TYPE_HOTKEY_KEYCODE = UInt32(kVK_ANSI_V)
private let TYPE_HOTKEY_MODIFIERS = UInt32(controlKey | optionKey | cmdKey)
private let TYPE_HOTKEY_LABEL = "⌃⌥⌘V"
private let TYPE_DELAY_US: UInt32 = 8_000 // pause after each key event; raise it if the VM drops characters

private let CLAUDE_BIN = NSHomeDirectory() + "/.local/bin/claude"
private let MODEL = "sonnet"
private let TIMEOUT_SECONDS: TimeInterval = 90

private let SYSTEM_PROMPT = """
You transcribe screenshots so the user can paste the content elsewhere. Your whole reply is put on the clipboard as is.

- Output every piece of text visible in the image, verbatim, in reading order. No preamble, no commentary, no summary, no code fences.
- Keep line breaks and indentation exactly (code, JSON, logs, stack traces).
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

private func runProcess(_ path: String, _ args: [String], cwd: URL? = nil, timeout: TimeInterval? = nil) async -> ProcResult {
    await withCheckedContinuation { cont in
        DispatchQueue.global().async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            p.currentDirectoryURL = cwd
            p.standardInput = FileHandle.nullDevice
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

private final class CancelFlag: @unchecked Sendable {
    var cancelled = false
}

// Sends the text as key presses. Return and Tab go as real keys, everything else as a Unicode character.
private func typeText(_ text: String, cancel: CancelFlag) async {
    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        DispatchQueue.global(qos: .userInitiated).async {
            // The hotkey's own modifiers must be up, or the VM sees Ctrl+Alt+<every key>.
            let held: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
            let deadline = Date().addingTimeInterval(3)
            while !CGEventSource.flagsState(.combinedSessionState).intersection(held).isEmpty, Date() < deadline {
                usleep(20_000)
            }
            let src = CGEventSource(stateID: .combinedSessionState)
            for ch in text {
                if cancel.cancelled { break }
                var key: CGKeyCode = 0
                var utf16: [UniChar] = []
                if ch == "\n" || ch == "\r\n" || ch == "\r" {
                    key = CGKeyCode(kVK_Return)
                } else if ch == "\t" {
                    key = CGKeyCode(kVK_Tab)
                } else {
                    utf16 = Array(String(ch).utf16)
                }
                for down in [true, false] {
                    guard let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: down) else { continue }
                    e.flags = []
                    if !utf16.isEmpty {
                        e.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                    }
                    e.post(tap: .cghidEventTap)
                    usleep(TYPE_DELAY_US)
                }
            }
            cont.resume()
        }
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
    func typeClipboard() {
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
            await typeText(text, cancel: cancel)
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
        let shotArgs = SELFTEST ? ["-x", "-R", "0,0,900,500", png.path] : ["-i", "-x", png.path]
        let shot = await runProcess("/usr/sbin/screencapture", shotArgs)
        let size = (try? FileManager.default.attributesOfItem(atPath: png.path)[.size] as? Int) ?? nil
        let shotErr = shot.err.trimmingCharacters(in: .whitespacesAndNewlines)
        log("screencapture status=\(shot.status) file=\(size.map { "\($0) bytes" } ?? "none") stderr=\(shotErr)")
        guard size != nil else {
            // Esc leaves no file and no message; anything on stderr is a real failure (usually Screen Recording permission).
            if !shotErr.isEmpty {
                error = "Screenshot failed: \(shotErr) — check System Settings → Privacy & Security → Screen Recording"
                phase = .failed
                NSSound(named: "Basso")?.play()
            }
            return
        }

        phase = .working
        error = nil
        let started = Date()
        let r = await runProcess(CLAUDE_BIN, [
            "-p", "Read the image file at \(png.path) and transcribe it.",
            "--model", MODEL,
            "--tools", "Read",
            "--allowedTools", "Read",
            "--system-prompt", SYSTEM_PROMPT,
            "--strict-mcp-config",
            "--disable-slash-commands",
            "--no-session-persistence",
        ], cwd: dir, timeout: TIMEOUT_SECONDS)

        let text = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
        log("claude status=\(r.status) timedOut=\(r.timedOut) seconds=\(Int(Date().timeIntervalSince(started))) chars=\(text.count) stderr=\(r.err.trimmingCharacters(in: .whitespacesAndNewlines))")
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let id = hk.id
            log("hotkey id=\(id)")
            Task { @MainActor in
                if id == 2 { SnapStore.shared.typeClipboard() } else { SnapStore.shared.capture() }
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
    }
}

struct MenuContent: View {
    @ObservedObject var store: SnapStore

    var body: some View {
        Button("Capture  \(HOTKEY_LABEL)") { store.capture() }
        Text("Type clipboard into the focused window  \(TYPE_HOTKEY_LABEL)")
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
