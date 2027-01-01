# JARVIS

A voice-and-hotkey assistant for macOS that lives in the MacBook notch. Say **"Hey Jarvis"** (or press **⌥Space**), ask for something, and JARVIS does it on your Mac — opening apps and sites, driving Chrome, controlling apps with AppleScript, even playing a game of chess — and answers out loud.

The brain is [Claude Code](https://claude.com/claude-code) running headless, so it uses your existing `claude` login (no API key).

## What it does

- **Wake word to start, then just talk** — idle it needs "Jarvis" or ⌥Space; while it works or talks you can simply talk over it (echo cancellation plus a filter for its own words). Use the mute button around other people.
- **Cards** — answers with places, prices or lists appear on a card under the menu bar (`card` tool).
- **Notch bubble UI** — a black Dynamic-Island-style bubble grows out of the notch. No windows, no text on screen:
  - spinning ring = working · green bars = you're talking · blue bars = JARVIS is talking · dots = working quietly
- **Mute button** — left of the orb whenever the bubble is up. Muted means JARVIS can't hear you; it keeps working and talking, and the button stays until you unmute.
- **Places** — "what's around…" is answered from Apple Maps data by the `places` tool, using your Mac's location.
- **Wake word to start, then just talk** — idle it needs "Jarvis" or ⌥Space; while it works or talks you can simply talk over it (echo cancellation plus a filter for its own words). Use the mute button around other people.
- **Cards** — answers with places, prices or lists appear on a card under the menu bar (`card` tool).
- **Voice controls** — "Be quiet, Jarvis" stops speech; "Stop, Jarvis" stops the current action.
- **Instant commands** — "open Chrome", "open YouTube", "search for …", "close this tab", volume — handled locally with no AI round-trip.
- **Context-aware** — knows the frontmost app, window title, browser URL and selected text when summoned.
- **Reliable Chrome control** — `tools/chrome` reuses existing tabs, reads pages as text + numbered elements, finds things anywhere on the page, and clicks/types like a real user.
- **Natural voice** — local [Kokoro](https://github.com/thewh1teagle/kokoro-onnx) neural TTS (British male by default), falling back to Apple's voice.

## Layout

```
Sources/
  main.swift          app entry (menu-bar app, no Dock icon)
  AppDelegate.swift   orchestration: mic ↔ brain ↔ voice, menu bar, state
  Listener.swift      wake word, command capture, voice controls
  Brain.swift         persistent `claude -p` stream-json session + system prompt
  FastPath.swift      instant local handling of simple commands
  Voice.swift         Kokoro TTS client with a speech queue + level metering
  Panel.swift         the notch bubble (SwiftUI)
  Context.swift       frontmost app / window / URL / selection snapshot
  HotKey.swift        global ⌥Space hotkey
tools/chrome          Chrome control CLI used by the brain (installed to ~/.jarvis/bin)
tts_server.py         Kokoro voice server
build.sh              builds, signs and installs ~/Applications/JARVIS.app
```

## Setup

Requirements: macOS 14+ (Apple Silicon), Xcode Command Line Tools (`swiftc`), [Claude Code](https://claude.com/claude-code) logged in, Google Chrome.

```sh
brew install cliclick           # mouse control
# Neural voice (optional — falls back to Apple's voice without it)
mkdir -p ~/.jarvis/tts && cd ~/.jarvis/tts
uv venv --python 3.12 .venv && uv pip install --python .venv/bin/python kokoro-onnx soundfile
curl -LO https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/kokoro-v1.0.onnx
curl -LO https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/voices-v1.0.bin

cd path/to/jarvis && ./build.sh --run
```

Then grant JARVIS **Microphone, Speech Recognition, Accessibility, Screen Recording** and **Automation** in System Settings › Privacy & Security, and in Chrome enable **View › Developer › Allow JavaScript from Apple Events**.

Tip: create a self-signed code-signing certificate named `JARVIS Local Signing` in your login keychain — `build.sh` uses it automatically, so macOS keeps the permissions across rebuilds.

## Notes

- JARVIS runs Claude Code with full permissions (`bypassPermissions`), except recursive force-delete; deletions go to the Trash. It's instructed not to send messages, post, buy or delete anything unless explicitly asked.
- History is written to `~/.jarvis/history.log` (menu bar › Show history log).

## Live display

"Break down this case" walks through the document card by card (`tour`): it scrolls to each card, frames it,
highlights the words it's discussing and shows its analysis beside it (for debate files, using your
prep skill: why the card is there, their best answer, yours). Say "next", "go back", "continue" or "stop".

JARVIS draws on the screen itself (`mark`): arrows for moves, boxes around what it means, each with its reason,
and a ripple wherever it clicks. Result cards appear at the top right, or beside whatever JARVIS is pointing at.

Only results go on screen (cards, drawings, walkthroughs), never a log of what it is doing.

"Help me answer these questions" reads the whole page once, then goes through the questions one at a time:
the question framed, the right answer highlighted, and why. It doesn't select or submit anything.

## The main window
Menu bar → Open JARVIS window (or say "open the dashboard", or open the app again). Chats and pages on the left,
the conversation in the middle, today's usage and this Mac's CPU, memory and battery on the right. The layout is
modelled on Stanford's OpenJarvis; the code is `Sources/Console.swift` and `Resources/console/index.html`.
