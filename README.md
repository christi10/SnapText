# SnapText

A macOS menu bar app that turns a screenshot into text on your clipboard.

Press **⌘⇧2**, drag a region (the same crosshair as ⌘⇧4), and a few seconds later the text in that region is on the clipboard. Claude reads the image, so it handles code, tables, mixed languages and screens that plain OCR struggles with.

It is meant for text you can see but cannot copy: a remote desktop or VM without clipboard sharing, a video call, an image, a PDF scan.

## Requirements

- macOS 13 or later
- Xcode command line tools (`swiftc`)
- [Claude Code](https://claude.com/claude-code) installed at `~/.local/bin/claude` and signed in. SnapText calls `claude -p` and uses that sign-in. It needs no API key and stores no credentials.

## Build and run

```bash
./build.sh
open SnapText.app
```

There is no window and no Dock icon. Look for the viewfinder icon in the menu bar.

To start it at login, add `SnapText.app` in System Settings → General → Login Items.

## Hotkeys

| Hotkey | What it does |
|---|---|
| ⌘⇧2 | Select a region. Its text goes to the clipboard. Space switches to whole-window selection, Esc cancels. |
| ⌃⌥⌘V | Types the clipboard into the focused window, key by key. Press it again to stop. Experimental. |

The menu bar icon shows the state: hourglass while Claude reads, a tick and a sound when the text is on the clipboard, a keyboard while typing, a warning triangle on an error. The error text is in the menu, with a **Copy again** item for the last result.

### What ends up on the clipboard

- Text verbatim, with line breaks and indentation kept
- Tables as tab-separated rows, so they paste into a spreadsheet as cells
- Non-text details that matter (a ticked checkbox, an error icon) in `[square brackets]`
- `�` in place of a character Claude could not read

This is reading an image, not a real copy. Check long identifiers, hashes and tokens before you rely on them.

### Typing the clipboard (⌃⌥⌘V)

When the clipboard does not reach the other machine, the keyboard still does. This hotkey sends the clipboard text as key presses to whatever window has focus.

- Line breaks are sent as Return and tabs as Tab. In a terminal every line runs as a command, and in a form Tab moves to the next field. Try it in a plain text editor first.
- Editors that auto-indent or auto-close brackets will mangle typed code.
- Characters are sent as Unicode. A remote desktop client must pass Unicode input through; in Microsoft's Windows App that is Connections → Keyboard Mode → Unicode. This has not been tested across clients.
- If characters go missing, raise `TYPE_DELAY_US` in `App.swift`.

## Permissions

macOS asks for each one the first time it is needed. Grant it, then accept **Quit & Reopen**.

| Permission | Needed for |
|---|---|
| Screen & System Audio Recording | ⌘⇧2 |
| Accessibility | ⌃⌥⌘V |

`build.sh` signs the app with your Apple Development certificate when you have one, so the grants survive rebuilds. Without one it signs ad hoc, and macOS asks again after every rebuild.

## Configuration

Everything is a constant at the top of `App.swift`. Rebuild after changing one.

| Constant | Default | Meaning |
|---|---|---|
| `HOTKEY_KEYCODE`, `HOTKEY_MODIFIERS`, `HOTKEY_LABEL` | ⌘⇧2 | Capture hotkey |
| `TYPE_HOTKEY_KEYCODE`, `TYPE_HOTKEY_MODIFIERS`, `TYPE_HOTKEY_LABEL` | ⌃⌥⌘V | Typing hotkey |
| `TYPE_DELAY_US` | `8000` | Pause after each key event, in microseconds |
| `CLAUDE_BIN` | `~/.local/bin/claude` | Path to the Claude Code CLI |
| `MODEL` | `sonnet` | Model that reads the screenshot |
| `TIMEOUT_SECONDS` | `90` | Give up on Claude after this long |
| `SYSTEM_PROMPT` | | The transcription rules |

## Troubleshooting

Each step writes one line to `~/Library/Logs/SnapText.log`: the hotkey, the screenshot result, and Claude's exit status, duration and character count. The captured text itself is never logged.

| Symptom | Cause and fix |
|---|---|
| Nothing happens after selecting, log says `no Screen Recording permission` | Grant Screen Recording, then Quit & Reopen. |
| The toggle is on but the log still says no permission | The grant belongs to an older build's signature. Run `tccutil reset ScreenCapture local.kristjantabakou.snaptext`, press ⌘⇧2 and grant it again. |
| Warning triangle after the hourglass | Open the menu for the message. Most often the Claude Code sign-in has expired: run `claude auth login`. |
| No log line when you press the hotkey | Another app owns the shortcut. Change the hotkey constants. |

To test the whole chain without selecting anything:

```bash
open SnapText.app --args --selftest
```

This captures a fixed corner of the main screen, sends it to Claude and puts the result on the clipboard.

## Privacy

- The screenshot is sent to Anthropic through your Claude Code account. Do not capture anything you would not paste into a Claude Code session.
- The PNG is written to the temp folder and deleted as soon as Claude answers.
- Claude runs with only the `Read` tool, no MCP servers, and no saved session.

## How it works

One Swift file, built with `swiftc`, no dependencies.

1. A Carbon hotkey (`RegisterEventHotKey`) fires.
2. `/usr/sbin/screencapture -i -x` writes the selected region to a temp PNG.
3. `claude -p` reads the PNG with the `Read` tool under the transcription prompt.
4. The reply is put on `NSPasteboard`.
