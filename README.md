# Redpen

A system-wide grammar and spelling checker for macOS. Redpen underlines mistakes while you type in other apps, explains each one, and applies the fix with one click.

Redpen is built for people who want to improve their English, not only to correct it. Every suggestion comes with a short reason and a rule to remember.

> **Status:** early version (0.1). It works for daily use on the author's Mac, but expect rough edges. See [Limitations](#limitations).

## Features

- **Live underlines in other apps.** Spelling mistakes get a solid line and grammar mistakes a dotted line. Hover over a word to see the suggestion card.
- **Local by default.** Spelling uses the macOS spell checker. Grammar uses [Harper](https://writewithharper.com), which runs on your Mac. No text leaves your machine for these checks.
- **Optional proofreading with Claude.** Proofread and Rewrite run only when you ask for them, and only in the apps you allow. See [Privacy](#privacy).
- **Explanations and tips.** Each card says what is wrong and gives a rule for next time.
- **Rewrite with a goal.** Improve, Shorter, More formal, Friendlier, or Simpler. The result is shown as a word-by-word difference before you accept it.
- **Progress log.** Redpen counts the fixes you accept per category, so you can see which mistakes you repeat.
- **Personal dictionary and ignore list.**
- **American or British English.**

## Supported apps

| App type | Examples | Behavior |
| --- | --- | --- |
| Native text fields | TextEdit, Notes | Live underlines |
| Chromium and Electron | Chrome, Edge, Brave, Arc, Slack | Live underlines |
| WebKit | Safari, Mail | Live underlines |
| Terminals with a chat tool | iTerm2, Terminal | Live underlines in the typing box of Claude Code or Codex only |
| Code editors and other terminals | VS Code, Cursor, Warp, Ghostty, kitty | Shortcuts on the selected text only |

Other apps may work if they expose their text through the macOS Accessibility API.

## Requirements

- macOS 13 or later
- Xcode command line tools (Swift 5.9 or later)
- Optional: [Harper](https://writewithharper.com) for grammar checks
- Optional: the [Claude Code](https://claude.com/claude-code) command line tool for Proofread, Rewrite, and Explain

## Install

There is no prebuilt download yet. Build Redpen from source:

```bash
git clone https://github.com/m-nasiri/redpen.git
cd redpen
./build.sh
open build/Redpen.app
```

Install Harper for grammar checks. Without it, Redpen checks spelling only.

```bash
brew install harper
```

On first start, Redpen shows a welcome guide and asks for the **Accessibility** permission (System Settings → Privacy & Security → Accessibility). Redpen needs this permission to read the text field you type in and to apply fixes.

`build.sh` signs the app with the first code signing identity in your keychain, so macOS keeps the permission across rebuilds. To choose an identity, set `REDPEN_SIGN_IDENTITY`. Without any identity, the app is signed ad hoc and macOS asks for the permission again after each build.

## Usage

Redpen runs in the menu bar and has no Dock icon. Type in a supported app, and the underlines appear.

- Hover over an underlined word to open its card. Click a suggestion to apply it.
- A counter near the text field shows the number of findings. Click it for Proofread and Rewrite.
- The menu bar icon holds the settings for the app in front: allow Claude, turn Redpen off, or move the counter.

| Shortcut | Action |
| --- | --- |
| <kbd>⌃</kbd><kbd>⌥</kbd><kbd>P</kbd> | Proofread with Claude |
| <kbd>⌃</kbd><kbd>⌥</kbd><kbd>R</kbd> | Rewrite with Claude |
| <kbd>⌃</kbd><kbd>⌥</kbd><kbd>N</kbd> | Go to the next finding |
| <kbd>⌃</kbd><kbd>⌥</kbd><kbd>A</kbd> | Accept the suggestion on screen |

In code editors and unsupported terminals, select the text first. The shortcuts then work on the selection.

## Privacy

Redpen reads the text of the field that has keyboard focus. Know what happens to that text before you use it:

- **Local checks stay on your Mac.** The macOS spell checker and Harper make no network requests.
- **Claude features send text to Anthropic.** Proofread, Rewrite, and Explain pass the text of the current field, or your selection, to the `claude` command line tool, which sends it to Anthropic's servers under your own account. This happens only when you start one of these actions, and only in apps where you chose "Allow Claude in …". Claude is off in every app by default.
- **Password fields are never read.**
- **Settings and the progress log are stored locally** in the macOS defaults domain `local.redpen`. The progress log keeps examples of the fixes you accepted.
- **Debug mode writes text to disk.** With `defaults write local.redpen debug -bool true`, Redpen logs the text of the focused field to `$TMPDIR/redpen.log`. Keep it off in normal use, and delete the log afterward.
- **Applying a fix can use the clipboard.** Some apps accept changes only through paste. Redpen restores plain text afterward, but a copied image or formatted text is lost.

Redpen has no telemetry and no server of its own.

## How it works

1. An `AXObserver` listens for focus, text, and selection changes in the app in front. Redpen does not poll.
2. Redpen reads the focused field through the Accessibility API (`AXUIElement`).
3. Three checkers look at the text: `NSSpellChecker` at once, Harper in the background, and Claude on demand.
4. Redpen asks the app for the screen rectangle of each finding and draws the underline in a transparent, click-through window above it.
5. A fix is written back through the Accessibility API. Where an app does not accept that, Redpen selects the words and pastes the replacement. In a terminal, it types the fix with keystrokes.

The source is about 2,800 lines of Swift with no third-party packages:

```
Sources/Redpen/AX.swift        Accessibility helpers, per-app differences
Sources/Redpen/Checkers.swift  Spelling, Harper, Claude, typing box detection, self-check
Sources/Redpen/Engine.swift    Update loop, findings, positions, applying fixes
Sources/Redpen/Overlay.swift   Underlines, suggestion cards, counter
Sources/Redpen/Windows.swift   Settings, progress, and welcome windows
Sources/Redpen/Hotkeys.swift   Global keyboard shortcuts
Sources/Redpen/main.swift      Menu bar app and command line modes
```

## Limitations

- English only. Paragraphs in other languages are skipped.
- The local checkers miss many mistakes that a large language model finds, such as a wrong tense or unnatural word order. Use Proofread for those.
- VS Code and its forks have no live checking, in the editor or in the integrated terminal.
- In terminals, only the typing box of Claude Code and Codex is detected. Shell commands are not checked.
- Fields with more than 20,000 characters are skipped.
- The keyboard shortcuts are fixed. If another app uses one of them, the menu says so.
- Each app exposes its text differently, so behavior can differ between apps and app versions.

## Development

```bash
swift run Redpen --selftest          # run the built-in checks
swift run Redpen --check "I has went to teh store"   # print what the local checkers find
./build.sh && pkill -x Redpen; open build/Redpen.app # rebuild and restart
```

The debug mode and its test hooks are described in `Sources/Redpen/Engine.swift`, in the "Debugging" section.

Bug reports and pull requests are welcome. For a bug, name the app, its version, and the text field where the problem appears.

## Acknowledgments

- [Harper](https://github.com/Automattic/harper), the offline grammar checker
- [Claude Code](https://claude.com/claude-code), used for the on-demand checks

## License

[MIT](LICENSE)
