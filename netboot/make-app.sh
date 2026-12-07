#!/bin/sh
# Build "AsmOS Netboot.app" on the Mac: double-click it to start the netboot
# server and open its page. It serves the AsmOS build in this repository's
# uefi/ folder (change it on the page any time).
#
#   sh netboot/make-app.sh [DESTINATION]      (default: /Applications)
#
# Needs only the python3 that macOS offers to install with the Command Line
# Tools (xcode-select --install); no packages.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
DEST=${1:-/Applications}
APP="$DEST/AsmOS Netboot.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$HERE/asmos_netboot.py" "$APP/Contents/Resources/"
(cd "$HERE/../uefi" && pwd) > "$APP/Contents/Resources/default_root.txt"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>AsmOS Netboot</string>
  <key>CFBundleDisplayName</key><string>AsmOS Netboot</string>
  <key>CFBundleIdentifier</key><string>local.asmos.netboot</string>
  <key>CFBundleVersion</key><string>1.0</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleExecutable</key><string>asmos-netboot</string>
  <key>LSMinimumSystemVersion</key><string>11.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
EOF

cat > "$APP/Contents/MacOS/asmos-netboot" <<'EOF'
#!/bin/sh
# Already running: just show the page. Otherwise start the server, which
# opens the page itself and keeps running until "Stop server" is pressed.
RES="$(dirname "$0")/../Resources"
if curl -s -m 1 http://127.0.0.1:8640/api/ping | grep -q asmos-netboot; then
    open http://127.0.0.1:8640/
    exit 0
fi
LOG="$HOME/Library/Logs/AsmOS Netboot.log"
exec /usr/bin/python3 "$RES/asmos_netboot.py" --open >>"$LOG" 2>&1
EOF
chmod +x "$APP/Contents/MacOS/asmos-netboot"
echo "Made $APP"
