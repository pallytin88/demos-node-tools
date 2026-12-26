#!/bin/bash
# demos-install.sh: run on YOUR computer (Mac or Linux), not on the VPS.
# Sets up a fresh VPS as a Demos node in one go. Nothing to download or copy by hand:
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/pallytin88/demos-node-tools/main/demos-install.sh)
#
# It asks for the VPS IP and (once) the root password, sets up your SSH key, has the VPS
# download the latest setup script from GitHub (checked against its signature), and runs it
# inside a tmux session on the VPS, so a dropped connection doesn't stop the setup.
# Run it again to reconnect.
#
# Offline or testing: put demos-node-setup.sh next to this file and run  bash demos-install.sh --local
set -euo pipefail

# Filled in by publish.sh
TOOLS_REPO="pallytin88/demos-node-tools"
TOOLS_BRANCH="main"
TOOLS_SIGNER="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIM08adFbiScqQbu5Z/hOUk9ZGW5GGSDp7/o/QJErNSQi"

KEY="$HOME/.ssh/id_ed25519"
SESSION="demos-setup"
LOCAL=""
[[ "${1:-}" == "--local" ]] && LOCAL=1
[[ "$TOOLS_REPO" == YOUR-GITHUB-NAME/* ]] && LOCAL=1

say()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '  \033[32m✔\033[0m %s\n' "$*"; }
die()  { printf '  \033[31m✘ %s\033[0m\n' "$*" >&2; exit 1; }

command -v ssh >/dev/null || die "ssh not found. Linux: sudo apt install openssh-client"
if [[ -n "$LOCAL" ]]; then
  HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  SCRIPT="$HERE/demos-node-setup.sh"
  [[ -f "$SCRIPT" ]] || die "demos-node-setup.sh is not next to this file ($HERE)."
  bash -n "$SCRIPT" || die "demos-node-setup.sh looks damaged. Download it again."
fi

echo
echo "  Demos node installer: sets up your VPS and starts the node setup on it."
[[ -z "$LOCAL" ]] && echo "  The setup script comes straight from github.com/$TOOLS_REPO."
echo
read -rp "  VPS IP address: " IP
[[ "$IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "That doesn't look like an IP address (example: 123.45.67.89)."
read -rp "  SSH port [22]: " PORT; PORT="${PORT:-22}"
[[ "$PORT" =~ ^[0-9]+$ ]] || die "The port must be a number."
read -rp "  Was this IP used by an older server, or did you reinstall it? [y/N]: " RE
if [[ "$RE" == [yY]* ]]; then
  ssh-keygen -R "$IP" >/dev/null 2>&1 || true
  ssh-keygen -R "[$IP]:$PORT" >/dev/null 2>&1 || true
  ok "Old saved key for $IP removed"
fi
SSH_OPTS=(-p "$PORT" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15)

say "1/4  Your SSH key"
if [[ -f "$KEY.pub" ]]; then
  ok "Using your existing key ($KEY)"
else
  mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
  ssh-keygen -t ed25519 -N "" -f "$KEY" -C "$(whoami)@$(hostname -s 2>/dev/null || echo computer)" >/dev/null
  ok "Created a new key ($KEY)"
fi

say "2/4  Letting your key log in to the VPS"
LOGIN="root"; RUN="bash /root/demos-node-setup.sh"
if ssh "${SSH_OPTS[@]}" -o BatchMode=yes "root@$IP" true 2>/dev/null; then
  ok "Your key already works for root@$IP"
else
  # A server set up with this script no longer lets root log in: use its node user instead
  read -rp "  Was this VPS already set up with the Demos setup script before? [y/N]: " DONE_BEFORE
  if [[ "$DONE_BEFORE" == [yY]* ]]; then
    read -rp "  Its node user (the one you log in with): " NUSER
    [[ "$NUSER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "That isn't a valid username."
    ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$NUSER@$IP" true 2>/dev/null \
      || die "Couldn't log in as $NUSER@$IP with your key. Check the user and SSH port (the setup may have changed it)."
    ok "Logged in as $NUSER (the setup will ask for $NUSER's sudo password)"
    LOGIN="$NUSER"; RUN="sudo bash ~/demos-node-setup.sh"
  fi
fi
if [[ "$LOGIN" == root ]] && ! ssh "${SSH_OPTS[@]}" -o BatchMode=yes "root@$IP" true 2>/dev/null; then
  echo "  Enter the VPS root password (from your provider). Nothing shows as you type."
  ssh "${SSH_OPTS[@]}" "root@$IP" \
    "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys" < "$KEY.pub" \
    || die "Couldn't log in as root. Check the IP, port and password. If this VPS was set up with the Demos script before, root login is off: run this again and answer y to 'already set up'. If it says the host key changed, answer y to the 'older server' question."
  ssh "${SSH_OPTS[@]}" -o BatchMode=yes "root@$IP" true 2>/dev/null || die "The key was copied but doesn't work yet. Run this installer again."
  ok "Key login works"
fi

# Existing node? The setup shows it and asks: keep it, overwrite it with a fresh copy, or cancel
FOUND=$(ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$LOGIN@$IP" 'for d in /home/*/node; do [ -d "$d/.git" ] || [ -f "$d/.demos_identity" ] && echo "$d"; done' 2>/dev/null || true)
if [[ -n "$FOUND" ]]; then
  say "Existing Demos node found"
  printf '    %s\n' $FOUND
  echo "  The setup will show its details and ask what to do with it:"
  echo "    1) keep it and update the setup around it (identity, .env and database stay),"
  echo "    2) overwrite it with a fresh copy (identity, .env and peer list backed up first), or"
  echo "    3) cancel."
fi

if [[ -n "$LOCAL" ]]; then
  say "3/4  Copying the setup script from this computer"
  scp -P "$PORT" -o StrictHostKeyChecking=accept-new -q "$SCRIPT" "$LOGIN@$IP:demos-node-setup.sh"
  ssh "${SSH_OPTS[@]}" "$LOGIN@$IP" "bash -n ~/demos-node-setup.sh" || die "The copy on the VPS is damaged. Run this installer again."
  ok "Copied to ~/demos-node-setup.sh on the VPS"
else
  say "3/4  The VPS downloads the latest setup script from GitHub"
  # Same commands as in demos-install.bat. The VPS checks the signature and checksum itself.
  ssh "${SSH_OPTS[@]}" "$LOGIN@$IP" "R=$(printf %q "$TOOLS_REPO") B=$(printf %q "$TOOLS_BRANCH") S=$(printf %q "$TOOLS_SIGNER") bash -s" <<'REMOTE' \
    || die "The download on the VPS failed (see the message above). Check that the VPS can reach github.com, then run this again."
set -e
command -v curl >/dev/null || apt-get -o DPkg::Lock::Timeout=600 install -y curl >/dev/null
D="$HOME/demos-node-setup.sh"
T=$(mktemp -d); cd "$T"
C=$(curl -fsS --max-time 20 -H 'Accept: application/vnd.github.sha' "https://api.github.com/repos/$R/commits/$B" 2>/dev/null || true)
[[ "$C" =~ ^[0-9a-f]{40}$ ]] || C="$B"
U="https://raw.githubusercontent.com/$R/$C"
curl -fsSL --retry 3 -o s.sh "$U/demos-node-setup.sh"
curl -fsSL --retry 3 -o SUMS "$U/SHA256SUMS"
[[ -n "$S" ]] || { echo "  No signing key is set in this installer. Nothing was run."; exit 1; }
curl -fsSL --retry 3 -o SUMS.sig "$U/SHA256SUMS.sig"
echo "demos-tools $S" > as
ssh-keygen -Y verify -f as -I demos-tools -n demos-tools -s SUMS.sig < SUMS >/dev/null 2>&1 \
    || { echo "  SIGNATURE CHECK FAILED: the files on GitHub were not signed by the expected key. Nothing was run."; exit 1; }
echo "  ✔ Signature checked"
H=$(awk '$2=="demos-node-setup.sh"{print $1; exit}' SUMS)
[[ -n "$H" && "$(sha256sum s.sh | cut -c1-64)" == "$H" ]] || { echo "  CHECKSUM FAILED for demos-node-setup.sh. Nothing was run."; exit 1; }
bash -n s.sh
install -m 700 s.sh "$D"
echo "  ✔ Downloaded version ${C:0:12} to $D"
cd /; rm -rf "$T"
REMOTE
fi

say "4/4  Starting the setup on the VPS"
cat <<EOF
  The setup runs in a tmux session called '$SESSION' on the VPS. If your connection
  drops, it keeps running: run this installer again (or the line below) to get back.
    ssh -t -p $PORT $LOGIN@$IP tmux attach -t $SESSION
  If the setup changes the SSH port or turns off root login, reconnect with your node user:
    ssh -t -p <port> <user>@$IP $([[ $LOGIN == root ]] && echo "sudo ")tmux attach -t $SESSION
EOF
read -rp "  Press Enter to start..." _
ssh -t "${SSH_OPTS[@]}" "$LOGIN@$IP" \
  "command -v tmux >/dev/null || { echo 'Installing tmux...'; sudo apt-get -o DPkg::Lock::Timeout=600 install -y tmux >/dev/null; }; \
   tmux new-session -A -s $SESSION '$RUN; echo; echo Setup finished. Type exit to close this window.; exec bash'"
echo
ok "Back on your computer. Next: log in as your node user and fill in ~/node/.env and the peer list (guide steps 5-8)."
