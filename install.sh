#!/bin/sh
# Puts LoomMacScreen.app in ~/Applications and has launchd start it whenever
# something connects to 127.0.0.1:5960, and again for the phone's desktop on
# 5961. With no argument it builds the app first (./build.sh); given an app
# built on another Mac, it installs that one and needs no Xcode. Again after a
# change.
set -eu

label=cloud.loom.mac-screen
app="$HOME/Applications/LoomMacScreen.app"

if [ $# -eq 0 ]; then
  ./build.sh
  set -- build/LoomMacScreen.app
fi
codesign --verify --strict "$1"

for l in "$label" cloud.loom.mac-phone; do launchctl bootout "gui/$(id -u)/$l" 2>/dev/null || true; done
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
rm -rf "$app"
ditto "$1" "$app"

agent() { # LABEL PORT LOG [ARGUMENT]
  plist="$HOME/Library/LaunchAgents/$1.plist"
  cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$1</string>
  <key>ProgramArguments</key><array><string>$app/Contents/MacOS/loom-mac-screen</string>${4:+<string>$4</string>}</array>
  <key>Sockets</key><dict>
    <key>Listeners</key><dict>
      <key>SockNodeName</key><string>127.0.0.1</string>
      <key>SockServiceName</key><string>$2</string>
      <key>SockType</key><string>stream</string>
      <key>SockFamily</key><string>IPv4</string>
    </dict>
  </dict>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/$3.log</string>
</dict></plist>
PLIST
  # The one before may take a moment to be gone.
  for _ in 1 2 3 4 5 6 7 8 9; do
    launchctl bootstrap "gui/$(id -u)" "$plist" 2>/dev/null && return
    sleep 0.5
  done
  launchctl bootstrap "gui/$(id -u)" "$plist"
}
agent "$label" 5960 loom-mac-screen
agent cloud.loom.mac-phone 5961 loom-mac-phone --phone
echo "installed $app ($(codesign -dvv "$app" 2>&1 | sed -n 's/^Authority=//p' | head -1)); listening on 127.0.0.1:5960"
