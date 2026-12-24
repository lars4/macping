#!/bin/bash
# Installs macping as a per-user LaunchAgent. Run WITHOUT sudo:  bash install.sh
set -euo pipefail

LABEL="com.macping.agent"
DIR="$HOME/.macping"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
SRC="$(cd "$(dirname "$0")" && pwd)"

[ "$(uname)" = "Darwin" ] || { echo "macping only runs on macOS." >&2; exit 1; }
[ "$(id -u)" -ne 0 ]      || { echo "Please run without sudo." >&2; exit 1; }

mkdir -p "$DIR" "$HOME/Library/LaunchAgents"
if [ ! -w "$HOME/Library/LaunchAgents" ] || { [ -e "$PLIST" ] && [ ! -w "$PLIST" ]; }; then
  echo "Cannot write to $HOME/Library/LaunchAgents (wrong owner, usually from an earlier run with sudo)." >&2
  echo "Fix it with:" >&2
  echo "  sudo chown \"\$(id -un)\":staff \"\$HOME/Library/LaunchAgents\"" >&2
  echo "  sudo rm -f \"$PLIST\"" >&2
  echo "then run bash install.sh again (without sudo)." >&2
  exit 1
fi

# ---- Config -----------------------------------------------------------------
# The URL goes in through stdin so the token never shows up in the process list.
API_BASE="${MACPING_API:-https://api.telegram.org}"
api() {
  local method=$1; shift
  printf 'url = "%s/bot%s/%s"\n' "$API_BASE" "$TOKEN" "$method" | curl -K - -s --max-time 15 "$@" || true
}
value() { sed -nE "s/^[[:space:]]*$1[[:space:]]*=//p" "$DIR/config" | tail -1 | tr -d "\"' \t\r"; }

if [ ! -f "$DIR/config" ]; then
  echo "Create a bot with @BotFather in Telegram and paste its token."
  read -r -s -p "Bot token: " TOKEN; echo
  TOKEN=$(printf '%s' "$TOKEN" | tr -d "\"' \t\r")
  case "$(api getMe)" in
    '{"ok":true'*) ;;
    '') echo "Cannot reach Telegram. Check your internet connection." >&2; exit 1 ;;
    *)  echo "Telegram rejected this token." >&2; exit 1 ;;
  esac

  echo "Now open YOUR bot in Telegram, press Start or send it any message, then press Enter here."
  read -r
  CHAT_ID=$(api getUpdates | grep -oE '"chat":\{"id":-?[0-9]+' | tail -1 | sed 's/.*://' || true)
  if [ -z "$CHAT_ID" ]; then
    read -r -p "Could not detect your chat ID. Enter it manually: " CHAT_ID
  else
    echo "Detected chat ID: $CHAT_ID"
  fi
  ( umask 077; printf 'BOT_TOKEN=%s\nCHAT_ID=%s\n' "$TOKEN" "$CHAT_ID" > "$DIR/config" )
fi

# Check the pair before starting anything, and say what is wrong in plain words.
TOKEN=$(value BOT_TOKEN); CHAT_ID=$(value CHAT_ID)
if [ "$CHAT_ID" = "${TOKEN%%:*}" ]; then
  echo "The CHAT_ID in $DIR/config is the ID of the bot itself (the number before the colon)." >&2
  echo "It has to be your own ID. Delete the file with  rm $DIR/config  and run this script again." >&2
  exit 1
fi
case "$(api getChat -d "chat_id=$CHAT_ID")" in
  '{"ok":true'*|'') ;;     # fine, or offline: macping keeps trying on its own
  *"chat not found"*)
    echo "Telegram does not know this chat yet. Open your bot in Telegram, press Start, and run this script again." >&2
    echo "If that does not help, CHAT_ID in $DIR/config is wrong." >&2
    exit 1 ;;
  *Unauthorized*)
    echo "Telegram rejects the BOT_TOKEN in $DIR/config." >&2; exit 1 ;;
esac

# ---- CoreLocation helper (optional) -----------------------------------------
# Rebuilding changes the signature, and macOS would then ask for the location
# permission again. So keep the existing app unless its source has changed.
APP="$DIR/MacPingLoc.app"
if [ -x "$APP/Contents/MacOS/MacPingLoc" ] &&
   { cmp -s "$SRC/macpingloc.swift" "$DIR/macpingloc.swift" ||
     { [ ! -f "$DIR/macpingloc.swift" ] && [ "$APP/Contents/MacOS/MacPingLoc" -nt "$SRC/macpingloc.swift" ]; }; }; then
  cp "$SRC/macpingloc.swift" "$DIR/macpingloc.swift"
  echo "Location helper is up to date."
elif xcode-select -p >/dev/null 2>&1 && command -v swiftc >/dev/null 2>&1; then
  TMP="$(mktemp -d)"
  if swiftc -O "$SRC/macpingloc.swift" -o "$TMP/MacPingLoc" 2>"$TMP/swiftc.log"; then
    rm -rf "${DIR:?}/MacPingLoc.app"
    mkdir -p "$APP/Contents/MacOS"
    mv "$TMP/MacPingLoc" "$APP/Contents/MacOS/MacPingLoc"
    cat > "$APP/Contents/Info.plist" <<'PLIST_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.macping.location</string>
  <key>CFBundleName</key><string>MacPingLoc</string>
  <key>CFBundleExecutable</key><string>MacPingLoc</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
  <key>NSLocationUsageDescription</key><string>macping reports this Mac's location on request.</string>
  <key>NSLocationWhenInUseUsageDescription</key><string>macping reports this Mac's location on request.</string>
  <key>NSLocationAlwaysUsageDescription</key><string>macping reports this Mac's location on request.</string>
  <key>NSLocationAlwaysAndWhenInUseUsageDescription</key><string>macping reports this Mac's location on request.</string>
</dict>
</plist>
PLIST_EOF
    codesign --force --sign - "$APP"
    cp "$SRC/macpingloc.swift" "$DIR/macpingloc.swift"
    LOC_BUILT=1
  else
    echo "Could not build the location helper (see $TMP/swiftc.log)." >&2
    echo "/location will fall back to IP geolocation." >&2
  fi
else
  echo "Xcode Command Line Tools not found: /location will use IP geolocation only."
  echo "(Install them with 'xcode-select --install' and re-run this script for precise location.)"
fi

# ---- Audio helper (optional): lets the alarm use the built-in speakers --------
if xcode-select -p >/dev/null 2>&1 && command -v cc >/dev/null 2>&1; then
  if cc -O2 -o "$DIR/audio-out" "$SRC/audio-out.c" \
        -framework CoreAudio -framework CoreFoundation 2>"$DIR/audio-out-build.log"; then
    rm -f "$DIR/audio-out-build.log"
    echo "Audio helper built: the alarm will always use the built-in speakers."
  else
    echo "Could not build the audio helper (see $DIR/audio-out-build.log)." >&2
    echo "The alarm will play through whatever output device is active." >&2
  fi
else
  echo "No C compiler found: the alarm will play through the active output device."
  echo "(Install the Command Line Tools and re-run this script to force the built-in speakers.)"
fi

# ---- LaunchAgent ------------------------------------------------------------
cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$DIR/macping.sh</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>StandardErrorPath</key><string>$DIR/err.log</string>
</dict>
</plist>
EOF

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
# Name used by very early versions; two agents would answer everything twice.
launchctl bootout "gui/$(id -u)/ch.xirvik.macping" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/ch.xirvik.macping.plist"
# bootout can return before the old process has exited, and bootstrapping too
# early fails with "Input/output error": wait until the old agent is gone.
for _ in $(seq 1 30); do
  launchctl print "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || break
  sleep 1
done
install -m 755 "$SRC/macping.sh" "$DIR/macping.sh"
mkdir -p "$DIR/alive"
launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null || {
  sleep 3
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
}

echo
echo "macping is running. You should receive a status message in Telegram."
if [ "${LOC_BUILT:-0}" = "1" ]; then
  echo "One-time step for precise /location: run  open $DIR/MacPingLoc.app  and allow location access."
fi
