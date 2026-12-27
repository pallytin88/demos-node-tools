#!/bin/bash
# Adds "Demos Network Node Launcher" to your Linux app menu (no root needed). One time:
#   curl -fsSL https://raw.githubusercontent.com/pallytin88/demos-node-tools/main/apps/install-linux-launcher.sh | bash
# Remove it again:  ... | bash -s -- --uninstall
set -euo pipefail
BIN="$HOME/.local/bin/demos-node-launcher"
DESK="$HOME/.local/share/applications/demos-node-launcher.desktop"
ICON="$HOME/.local/share/icons/hicolor/256x256/apps/demos-node-launcher.png"
if [[ "${1:-}" == "--uninstall" ]]; then
  rm -f "$BIN" "$DESK" "$ICON"
  echo "  ✔ Demos Network Node Launcher removed"; exit 0
fi
mkdir -p "$(dirname "$BIN")" "$(dirname "$DESK")" "$(dirname "$ICON")"
cat > "$BIN" <<'LAUNCHER'
#!/bin/bash
# Demos Network Node Launcher (Mac and Linux launcher).
# Downloads the latest demos-install.sh from GitHub, checks it against SHA256SUMS and the
# publisher's SSH signature, then runs it. Nothing is run unless both checks pass.
set -euo pipefail
REPO="pallytin88/demos-node-tools"
BRANCH="main"
SIGNER="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIM08adFbiScqQbu5Z/hOUk9ZGW5GGSDp7/o/QJErNSQi"

printf '\n  Demos Network Node Launcher (community tool, not made by the Demos team)\n  Getting the latest installer ...\n'
fail() { printf '\n  \033[31m✘ %s\033[0m\n\n' "$*" >&2; read -rp "  Press Enter to close..." _ || true; exit 1; }
command -v curl >/dev/null || fail "curl is missing. Linux: sudo apt install curl"
command -v ssh-keygen >/dev/null || fail "ssh-keygen is missing. Linux: sudo apt install openssh-client"

T=$(mktemp -d "${TMPDIR:-/tmp}/demos-installer.XXXXXX")
trap 'rm -rf "$T"' EXIT
# Pin one commit so all three files come from the same version
C=$(curl -fsS --max-time 20 -H 'Accept: application/vnd.github.sha' "https://api.github.com/repos/$REPO/commits/$BRANCH" 2>/dev/null || true)
[[ "$C" =~ ^[0-9a-f]{40}$ ]] || C="$BRANCH"
U="https://raw.githubusercontent.com/$REPO/$C"
for f in demos-install.sh SHA256SUMS SHA256SUMS.sig; do
  curl -fsSL --retry 3 --max-time 60 -o "$T/$f" "$U/$f" || fail "Couldn't download $f. Check your internet connection."
done
printf 'demos-tools %s\n' "$SIGNER" > "$T/allowed_signers"
ssh-keygen -Y verify -f "$T/allowed_signers" -I demos-tools -n demos-tools -s "$T/SHA256SUMS.sig" < "$T/SHA256SUMS" >/dev/null 2>&1 \
  || fail "SIGNATURE CHECK FAILED: the files on GitHub were not signed by the expected key. Nothing was run."
sha() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -c1-64; else shasum -a 256 "$1" | cut -c1-64; fi; }

# Replace this launcher when the signed list has a newer one. Only a copy whose checksum is in the
# verified list is ever run, never one from an older release; if anything fails, this copy carries on.
self_update() {
  [[ -z "${DEMOS_LAUNCHER_UPDATED:-}" ]] || return 0
  local self="${BASH_SOURCE[0]}" state="$HOME/.demos-launcher-serial" serial last want new
  serial=$(sed -n 's/^# serial \([0-9][0-9]*\).*/\1/p' "$T/SHA256SUMS" | head -n1)
  last=$(cat "$state" 2>/dev/null || true)
  [[ "$last" =~ ^[0-9]+$ ]] || last=0
  [[ -n "$serial" ]] && (( serial >= last )) || return 0
  echo "$serial" > "$state" 2>/dev/null || true
  want=$(awk '$2=="apps/demos-node-launcher"{print $1; exit}' "$T/SHA256SUMS")
  [[ -n "$want" && -f "$self" && "$want" != "$(sha "$self")" ]] || return 0
  curl -fsSL --retry 3 --max-time 60 -o "$T/launcher" "$U/apps/demos-node-launcher" || return 0
  [[ "$(sha "$T/launcher")" == "$want" ]] && bash -n "$T/launcher" || return 0
  echo "  Updating the launcher..."
  new=""
  # Installed copy (Linux): swap it in one step. Elsewhere (the Mac app): run the new one from a temp file.
  if [[ "$self" == "$HOME/.local/bin/demos-node-launcher" ]] && cp "$T/launcher" "$self.new" 2>/dev/null &&
     chmod 755 "$self.new" && mv -f "$self.new" "$self"; then
    new="$self"
  else
    new=$(mktemp "${TMPDIR:-/tmp}/demos-launcher.XXXXXX") && cp "$T/launcher" "$new" || return 0
  fi
  rm -rf "$T"; trap - EXIT
  DEMOS_LAUNCHER_UPDATED=1 exec bash "$new"
}
self_update

want=$(awk '$2=="demos-install.sh"{print $1; exit}' "$T/SHA256SUMS")
have=$(sha "$T/demos-install.sh")
[[ -n "$want" && "$want" == "$have" ]] || fail "CHECKSUM FAILED for demos-install.sh. Nothing was run."
printf '  \033[32m✔\033[0m Signature checked (version %s)\n' "${C:0:12}"

rc=0
bash "$T/demos-install.sh" || rc=$?
echo
read -rp "  Press Enter to close..." _ || true
exit "$rc"
LAUNCHER
chmod 755 "$BIN"
base64 -d > "$ICON" <<'ICONDATA'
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
ICONDATA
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
