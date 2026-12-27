#!/bin/bash
# build-apps.sh: rebuilds the Demos Network Node Launcher launcher apps in apps/.
# Only needed when the repository or signing key changes (the apps always fetch the latest
# installer, so ordinary updates don't need a rebuild). Run publish.sh afterwards.
# Needs: Go 1.21+, zip, and for the Windows icon: go install github.com/tc-hib/go-winres@latest
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
die() { printf '  ✘ %s\n' "$*" >&2; exit 1; }
ok()  { printf '  ✔ %s\n' "$*"; }

UPD=../../demos-update
REPO=$(sed -n 's/^TOOLS_REPO="\(.*\)"$/\1/p' "$UPD" | head -n1)
BRANCH=$(sed -n 's/^TOOLS_BRANCH="\(.*\)"$/\1/p' "$UPD" | head -n1)
SIGNER=$(sed -n 's/^TOOLS_SIGNER="\(.*\)"$/\1/p' "$UPD" | head -n1)
[[ "$REPO" != YOUR-GITHUB-NAME/* && -n "$REPO" && -n "$SIGNER" ]] || die "demos-update has no repository or signer yet: run publish.sh once first."
ok "Building for github.com/$REPO ($BRANCH), signer ${SIGNER:0:24}..."

OUT=..
rm -rf build && mkdir -p build
fill() { sed "s|@REPO@|$REPO|g; s|@BRANCH@|$BRANCH|g; s|@SIGNER@|$SIGNER|g" "$1"; }
fill launch.sh.in > build/demos-node-launcher
bash -n build/demos-node-launcher
cp build/demos-node-launcher "$OUT/demos-node-launcher"   # the Mac and Linux apps update themselves from this

# ---- Windows: Go launcher with icon
if command -v go-winres >/dev/null 2>&1 || [[ -x "$(go env GOPATH 2>/dev/null)/bin/go-winres" ]]; then
  WINRES=$(command -v go-winres || echo "$(go env GOPATH)/bin/go-winres")
  (cd windows && "$WINRES" simply --icon ../icon.ico --manifest cli \
     --product-name "Demos Network Node Launcher" --file-description "Demos Network Node Launcher" \
     --product-version 1.0.0 --file-version 1.0.0 --original-filename Demos-Network-Node-Launcher-Windows.exe >/dev/null)
  ok "Windows icon and version info added"
elif command -v x86_64-w64-mingw32-windres >/dev/null 2>&1; then
  cat > build/app.rc <<'RC'
1 ICON "icon.ico"
1 VERSIONINFO
FILEVERSION 1,0,0,0
PRODUCTVERSION 1,0,0,0
BEGIN
  BLOCK "StringFileInfo"
  BEGIN
    BLOCK "040904B0"
    BEGIN
      VALUE "CompanyName", "Community tool, not made by the Demos team"
      VALUE "FileDescription", "Demos Network Node Launcher"
      VALUE "ProductName", "Demos Network Node Launcher"
      VALUE "FileVersion", "1.0.0"
      VALUE "ProductVersion", "1.0.0"
      VALUE "OriginalFilename", "Demos-Network-Node-Launcher-Windows.exe"
    END
  END
  BLOCK "VarFileInfo"
  BEGIN
    VALUE "Translation", 0x409, 1200
  END
END
RC
  x86_64-w64-mingw32-windres --preprocessor=cpp --preprocessor-arg=-E --preprocessor-arg=-xc-header --preprocessor-arg=-DRC_INVOKED -O coff -I . -i build/app.rc -o windows/rsrc_windows_amd64.syso
  ok "Windows icon and version info added"
else
  echo "  (no go-winres or windres found: building the .exe without an icon)"
fi
(cd windows && [[ -f go.mod ]] || go mod init demos-node-launcher >/dev/null 2>&1)
(cd windows && GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -trimpath -buildvcs=false \
   -ldflags "-s -w -X main.repo=$REPO -X main.branch=$BRANCH -X 'main.signer=$SIGNER'" \
   -o "../$OUT/Demos-Network-Node-Launcher-Windows.exe" .)
ok "apps/Demos-Network-Node-Launcher-Windows.exe"

# ---- macOS: .app bundle that opens the launcher in Terminal
APP="build/Demos Network Node Launcher.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp icon.icns "$APP/Contents/Resources/icon.icns"
cp build/demos-node-launcher "$APP/Contents/Resources/demos-node-launcher"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Demos Network Node Launcher</string>
  <key>CFBundleDisplayName</key><string>Demos Network Node Launcher</string>
  <key>CFBundleIdentifier</key><string>io.github.${REPO%%/*}.demos-node-launcher</string>
  <key>CFBundleExecutable</key><string>launcher</string>
  <key>CFBundleIconFile</key><string>icon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>11.0</string>
</dict>
</plist>
EOF
cat > "$APP/Contents/MacOS/launcher" <<'EOF'
#!/bin/bash
# Opens the Demos Network Node Launcher in a Terminal window.
R="$(cd "$(dirname "$0")/../Resources" && pwd)"
T=$(mktemp -d "${TMPDIR:-/tmp}/demos-app.XXXXXX")
# cat (not cp) so the new file carries no download-quarantine flag
cat "$R/demos-node-launcher" > "$T/Demos Network Node Launcher.command"
chmod 700 "$T/Demos Network Node Launcher.command"
open -a Terminal "$T/Demos Network Node Launcher.command"
EOF
chmod 755 "$APP/Contents/MacOS/launcher" "$APP/Contents/Resources/demos-node-launcher"
rm -f "$OUT/Demos-Network-Node-Launcher-macOS.zip"
(cd build && zip -qry -X "../$OUT/Demos-Network-Node-Launcher-macOS.zip" "Demos Network Node Launcher.app")
ok "apps/Demos-Network-Node-Launcher-macOS.zip"

# ---- Linux: one-time script that adds the app to the menu
{
  cat <<EOF
#!/bin/bash
# Adds "Demos Network Node Launcher" to your Linux app menu (no root needed). One time:
#   curl -fsSL https://raw.githubusercontent.com/$REPO/$BRANCH/apps/install-linux-launcher.sh | bash
# Remove it again:  ... | bash -s -- --uninstall
set -euo pipefail
BIN="\$HOME/.local/bin/demos-node-launcher"
DESK="\$HOME/.local/share/applications/demos-node-launcher.desktop"
ICON="\$HOME/.local/share/icons/hicolor/256x256/apps/demos-node-launcher.png"
if [[ "\${1:-}" == "--uninstall" ]]; then
  rm -f "\$BIN" "\$DESK" "\$ICON"
  echo "  ✔ Demos Network Node Launcher removed"; exit 0
fi
mkdir -p "\$(dirname "\$BIN")" "\$(dirname "\$DESK")" "\$(dirname "\$ICON")"
cat > "\$BIN" <<'LAUNCHER'
EOF
  cat build/demos-node-launcher
  echo "LAUNCHER"
  echo 'chmod 755 "$BIN"'
  echo "base64 -d > \"\$ICON\" <<'ICONDATA'"
  base64 -w 76 icon-256.png
  echo "ICONDATA"
  cat <<'EOF'
cat > "$DESK" <<DESKTOP
[Desktop Entry]
Type=Application
Name=Demos Network Node Launcher
Comment=Set up a Demos node on a VPS, check it for updates, or reconnect to a setup
Exec=$BIN
Icon=$ICON
Terminal=true
Categories=Network;Utility;
DESKTOP
chmod 644 "$DESK"
command -v update-desktop-database >/dev/null && update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true
echo "  ✔ Demos Network Node Launcher added to your app menu (it may take a moment to appear)."
echo "    You can also start it from a terminal:  demos-node-launcher"
EOF
} > "$OUT/install-linux-launcher.sh"
chmod 755 "$OUT/install-linux-launcher.sh"
bash -n "$OUT/install-linux-launcher.sh"
ok "apps/install-linux-launcher.sh"
rm -rf build windows/rsrc_windows_*.syso
