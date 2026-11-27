# Turnbox

A small native macOS card in the top-right corner of your screen whenever a Claude Code session finishes a reply and is waiting on you.

Each card shows:
- the session's title and project
- a 1 to 3 sentence summary of what Claude just did
- suggested replies, when Claude asked you something (click one to send it)
- a reply box: type and press Return, and it goes into that session as your next message
- **Open Session**, which jumps to that session in the Claude desktop app

Cards stack one per session, fade after 30 seconds (not while you hover or type), and stay pending behind a speech-bubble button in the menu bar that shows how many are waiting. Click the button to bring them back.

## Install

You need macOS 15 or later (the glass look needs macOS 26), Claude Code, and Apple's Command Line Tools (`xcode-select --install` if you don't have them).

In a terminal:

```
claude plugin marketplace add roasakram/turnbox
claude plugin install turnbox@turnbox
```

Then, in any Claude Code session (run `/reload-plugins` first if it was already open):

```
/turnbox setup
```

That builds the Turnbox app on your Mac, puts it in Applications and starts it at login. It takes under a minute. From then on, every finished reply shows a card.

## Commands

| Command | What it does |
| --- | --- |
| `/turnbox` | Says whether cards are on |
| `/turnbox on` / `/turnbox off` | Turns cards on or off in every session |
| `/turnbox setup` | Builds and installs the app, starts it at login (run again after an update) |
| `/turnbox uninstall` | Removes the app and its login item (then `claude plugin uninstall turnbox@turnbox`) |

On a card: the x or Esc hides it (it stays pending in the menu bar). Right-click the menu bar button for Clear All and Quit.

## How it works

- `hooks/register.ts` is a Claude Code plugin. When the main session finishes a reply, it asks Claude Haiku for a short title, summary and suggested replies, and writes a card file to `~/.claude/turnbox/cards/`. It watches `~/.claude/turnbox/replies/` for a reply typed on that session's card and submits it as the next prompt.
- `app/Turnbox.swift` is the menu bar app that draws the cards (SwiftUI and AppKit, system Liquid Glass where available).
- Subagents, `claude -p` runs and scheduled tasks never show cards.

## Cost and privacy

Each finished reply uses one small Haiku call on your own Claude account to write the summary. Cards and replies stay in files on your Mac (`~/.claude/turnbox/`, readable only by you); nothing is sent anywhere else.

## Tuning the look

```
defaults write io.github.roasakram.turnbox tintOpacity -float 0.7   # 0 to 0.9, higher is more solid (default 0.55)
defaults write io.github.roasakram.turnbox glassStyle -int 1        # 0 regular glass (default), 1 clear
launchctl kickstart -k gui/$(id -u)/io.github.roasakram.turnbox     # restart the app to apply
```

## Development

`claude plugin test .` runs the plugin's tests. `TURNBOX_DOCK=1` gives the app a Dock icon; `kill -USR1 $(pgrep -x Turnbox)` writes a snapshot of the corner to `~/.claude/turnbox/snapshot.png`, and `kill -USR2` does what a click on the menu bar button does. The app logs to `~/.claude/turnbox/debug.log`.

## License

MIT
