#!/bin/bash
# Builds Turnbox.app and starts it at every login. `install.sh --uninstall` removes both.
# Run by `/turnbox setup` and `/turnbox uninstall`, or by hand.
set -euo pipefail
LABEL=io.github.roasakram.turnbox
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"

stop() {
  launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  pkill -x Turnbox 2>/dev/null || true
}

if [ "${1:-}" = "--uninstall" ]; then
  stop
  rm -f "$PLIST"
  rm -rf /Applications/Turnbox.app "$HOME/Applications/Turnbox.app"
  echo "Turnbox app and login item removed."
  exit 0
fi

[ "$(uname)" = Darwin ] || { echo "Turnbox needs macOS."; exit 1; }
if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Turnbox needs Apple's Command Line Tools to build. Run: xcode-select --install, then /turnbox setup again."
  exit 1
fi

DEST=/Applications
[ -w "$DEST" ] || DEST="$HOME/Applications"
stop
bash "$(cd "$(dirname "$0")" && pwd)/build.sh" "$DEST" >/dev/null
APP="$DEST/Turnbox.app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" 2>/dev/null || true

mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$APP/Contents/MacOS/Turnbox</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
PLIST
launchctl bootstrap "$DOMAIN" "$PLIST"
echo "Turnbox is installed at $APP and starts at login. Cards appear when a session finishes a reply."
