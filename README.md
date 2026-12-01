# QuietAnswer

A tiny macOS menu-bar app for teachers. Press a shortcut, it takes a screenshot, sends it to
DeepSeek, and puts the answers to every question on the screen into a small floating panel that
stays hidden until you ask for it.

## Shortcuts

| Shortcut | Action |
|---|---|
| ⌃⌥Space | Capture the screen under the mouse and answer every question on it |
| ⌃⌥S | Drag-select a region and answer the questions in it |
| tap ⌃⌥⌘ | Press and release Control+Option+Command on their own to take a photo with the Mac camera and answer the questions in it |
| ⌃⌥T | Type a question |
| ⌃⌥Z | Show / hide the answer panel (latest answer) |
| ⌃⌥H | Show / hide the history of all answers, newest first |
| ⌃⌥R | Clear the history (no confirmation) |

The menu-bar dot shows progress: `◌` working, `●` answer ready, `◦` idle.

History is kept on your Mac only, in `~/Library/Application Support/QuietAnswer/history.json`
(newest 300 answers). The menu has **Clear history**.

## Build

Requires macOS 13+ and the Xcode command-line tools.

```bash
./build.sh
```

This compiles `main.swift`, signs the app and installs it to `/Applications/QuietAnswer.app`.

## API key

The key is never stored in this repository. Give it to the app in one of two ways:

- Menu-bar icon → **Set API key…** (saved in the macOS Keychain), or
- point the app at an existing `.env`-style file that contains `DEEPSEEK_API_KEY=...`:

```bash
defaults write local.quietanswer keyFile /path/to/.env
```

## Permissions

The app needs **Screen Recording** permission: System Settings → Privacy & Security →
Screen & System Audio Recording → turn on QuietAnswer, then quit and reopen it.

The camera shortcut needs **Camera** permission; macOS asks the first time you use it. The
camera light is on for about a second while the photo is taken.

If your camera gives a mirrored or upside-down picture, the menu-bar icon → **Camera image**
sets the correction. The default, Auto, sends the photo both as taken and mirrored and lets the
model read whichever is legible.

## Screen sharing

The panel asks macOS to leave it out of screen sharing (`NSWindow.sharingType = .none`), but
recent macOS versions and some sharing apps do not honour that. Test it before relying on it;
sharing a single window instead of the whole screen is the dependable option. The menu-bar dot
is always visible.

Screenshots are sent to the DeepSeek API, so do not capture anything you would not send to a
third party.
