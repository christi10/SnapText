# SnapText

A macOS menu bar app that turns a screenshot into text on your clipboard.

Press **⌘⇧2**, drag a region, and about three seconds later the text in that region is on the clipboard. Claude reads the image, so it handles code, tables, mixed languages and screens that plain OCR struggles with.

It is meant for text you can see but cannot copy: a remote desktop or VM without clipboard sharing, a video call, an image, a PDF scan.

## Requirements

- macOS 13 or later
- [Claude Code](https://claude.com/claude-code), installed and signed in. SnapText calls `claude -p` and uses that sign-in. It needs no API key and stores no credentials. The CLI is found automatically in the usual install locations, or through your login shell.

## Install

```bash
curl -fsSL https://raw.githubusercontent.com/christi10/SnapText/main/install.sh | bash
```

This downloads the latest release into `/Applications` and opens it. The app runs on Apple Silicon and Intel.

There is no window and no Dock icon. Look for the viewfinder icon in the menu bar. Then press ⌘⇧2 and allow Screen Recording when macOS asks.

To install by hand instead, download `SnapText.zip` from [Releases](https://github.com/christi10/SnapText/releases) and unzip it. The app is not notarized, so a copy downloaded with a browser is blocked by macOS until you clear the quarantine flag:

```bash
xattr -dr com.apple.quarantine SnapText.app
```

To update, run the install command again. The release build is signed ad hoc, so macOS asks for the permissions again after each update (see Troubleshooting if a toggle is on but the app is still refused).

## Build from source

Needs the Xcode command line tools (`xcode-select --install`).

```bash
./build.sh
open SnapText.app
```

To start it at login, add `SnapText.app` in System Settings → General → Login Items.

## Hotkeys

| Hotkey | What it does |
|---|---|
| ⌘⇧2 | Select a region. Its text goes to the clipboard. Esc or a right-click cancels. |
| ⌃⌥⌘V | Types the clipboard into the focused window, key by key. Press it again to stop. |
| ⌃⌥⌘T | The same, for Claude Code running in a terminal: line breaks are sent as Ctrl+J. |

The selection does not look like the system screenshot tool, so you always know which one you started: the screen dims, the pointer is a violet crosshair with a **T** badge, and the region gets a dashed violet frame labelled `SnapText` with its size.

The menu bar icon shows the state: hourglass while Claude reads, a tick and a sound when the text is on the clipboard, a keyboard while typing, a warning triangle on an error. The error text is in the menu, with a **Copy again** item for the last result.

### What ends up on the clipboard

- Text verbatim. Code, logs, command output and lists keep their line breaks and indentation
- A paragraph that is only wrapped by the window width comes out as a single line
- Tables as tab-separated rows, so they paste into a spreadsheet as cells
- Non-text details that matter (a ticked checkbox, an error icon) in `[square brackets]`
- `�` in place of a character Claude could not read

This is reading an image, not a real copy. Check long identifiers, hashes and tokens before you rely on them.

### Typing the clipboard (⌃⌥⌘V)

When the clipboard does not reach the other machine, the keyboard still does. This hotkey sends the clipboard text as key presses to whatever window has focus.

- Use it only where a normal paste is impossible. On the Mac itself, paste with ⌘V.
- Line breaks are sent as Shift+Return: a new line that does not send the message in a chat box and does not run the line in PowerShell. Some programs treat it differently (a spreadsheet moves up a cell, `cmd.exe` runs the line), so try it in a plain text editor first. Set `TYPE_NEWLINE_WITH_SHIFT` to `false` for plain Return.
- In a terminal, use ⌃⌥⌘T for a Claude Code prompt. Many terminals pass Shift+Return on as a plain Return, so ⌃⌥⌘V would send the prompt at every line. Ctrl+J is a new line in Claude Code whatever the terminal. Other programs do something else with Ctrl+J, so keep ⌃⌥⌘V for chat boxes and editors.
- Tabs are sent as Tab, which moves to the next field in a form.
- Editors that auto-indent or auto-close brackets will mangle typed code.
- Works with a Windows VM opened in the browser (Windows App web client in Edge). Characters are sent as Unicode. In the Windows App for Mac, if they come out wrong, set Connections → Keyboard Mode → Unicode. Other remote desktop clients are untested.
- Text is typed one character per key event, about 60 characters a second. `TYPE_CHUNK_UNITS` set to `16` sends blocks instead, which is much faster, but a remote desktop opened in a browser passes blocks to some apps only: Notepad received them, Teams received just the line breaks.
- If characters go missing, raise `TYPE_DELAY_US` in `App.swift`. If they go missing only at the start of a line, raise `TYPE_NEWLINE_DELAY_US`.

## Permissions

macOS asks for each one the first time it is needed. Grant it, then accept **Quit & Reopen**.

| Permission | Needed for |
|---|---|
| Screen & System Audio Recording | ⌘⇧2 |
| Accessibility | ⌃⌥⌘V, ⌃⌥⌘T |

When you build from source, `build.sh` signs the app with your Apple Development certificate if you have one, so the grants survive rebuilds. Without one it signs ad hoc, and macOS asks again after every rebuild.

## Configuration

Everything is a constant at the top of `App.swift`. Rebuild after changing one.

| Constant | Default | Meaning |
|---|---|---|
| `HOTKEY_KEYCODE`, `HOTKEY_MODIFIERS`, `HOTKEY_LABEL` | ⌘⇧2 | Capture hotkey |
| `SELECTION_COLOR` | violet | Colour of the selection frame, pointer and labels |
| `TYPE_HOTKEY_KEYCODE`, `TYPE_HOTKEY_MODIFIERS`, `TYPE_HOTKEY_LABEL` | ⌃⌥⌘V | Typing hotkey |
| `TERMINAL_HOTKEY_KEYCODE`, `TERMINAL_HOTKEY_MODIFIERS`, `TERMINAL_HOTKEY_LABEL` | ⌃⌥⌘T | Typing hotkey for Claude Code in a terminal |
| `TYPE_DELAY_US` | `8000` | Pause after each key event, in microseconds |
| `TYPE_CHUNK_UNITS` | `1` | Characters carried by one key event. `16` is faster, but some apps in a browser remote desktop receive no text |
| `TYPE_NEWLINE_WITH_SHIFT` | `true` | Send line breaks as Shift+Return instead of Return |
| `TYPE_NEWLINE_DELAY_US` | `120000` | Extra pause after a line break, so the next keys are not dropped |
| `CLAUDE_CANDIDATES` | `~/.local/bin/claude`, `~/.claude/local/claude`, `/opt/homebrew/bin/claude`, `/usr/local/bin/claude` | Where the Claude Code CLI is looked for, in order, before asking the login shell |
| `MODEL` | `sonnet` | Model that reads the screenshot |
| `TIMEOUT_SECONDS` | `90` | Give up on Claude after this long |
| `INLINE_MAX_BYTES` | `3000000` | Screenshots larger than this take the slower path (see How it works) |
| `SYSTEM_PROMPT` | | The transcription rules |

## Troubleshooting

Each step writes one line to `~/Library/Logs/SnapText.log`: the hotkey, the screenshot result, and Claude's exit status, duration and character count (`claude inline` for the fast path, `claude read` for the fallback). The captured text itself is never logged.

| Symptom | Cause and fix |
|---|---|
| Nothing happens after selecting, log says `no Screen Recording permission` | Grant Screen Recording, then Quit & Reopen. |
| The toggle is on but the log still says no permission | The grant belongs to an older build's signature. Run `tccutil reset ScreenCapture local.kristjantabakou.snaptext`, press ⌘⇧2 and grant it again. |
| Warning triangle after the hourglass | Open the menu for the message. Most often the Claude Code sign-in has expired: run `claude auth login`. |
| Menu says `Claude Code CLI not found` | Install Claude Code, or add its path to `CLAUDE_CANDIDATES` and rebuild. |
| Every capture takes 6 seconds or more, log shows `claude read` after each `claude inline` | The fast path fails on your setup and the fallback does the work. It usually means your Claude sign-in is configured in your user settings. |
| No log line when you press the hotkey | Another app owns the shortcut. Change the hotkey constants. |

To test the whole chain without selecting anything:

```bash
open SnapText.app --args --selftest
```

This captures a fixed corner of the main screen, sends it to Claude and puts the result on the clipboard.

## Privacy

- The screenshot is sent to Anthropic through your Claude Code account. Do not capture anything you would not paste into a Claude Code session.
- The PNG is written to the temp folder and deleted as soon as Claude answers.
- Claude runs with no tools (or only `Read` on the fallback path), no MCP servers, and no saved session.

## How it works

One Swift file, built with `swiftc`, no dependencies.

1. A Carbon hotkey (`RegisterEventHotKey`) fires.
2. SnapText's own overlay lets you drag a region, then `/usr/sbin/screencapture -x -R` writes that region to a temp PNG.
3. `claude -p` transcribes it under the transcription prompt:
   - **Fast path:** the PNG is sent inside the request (`--input-format stream-json`), with no tools and without your user-level hooks and plugins. About 3 seconds for a typical region.
   - **Fallback:** if that fails, or the PNG is over `INLINE_MAX_BYTES`, Claude reads the file with the `Read` tool under your normal settings. Slower (4–8 seconds), but it resizes large images.
4. The reply is put on `NSPasteboard`.

`release.sh <version>` builds the universal app and publishes it as a GitHub release.
