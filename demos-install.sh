#!/bin/bash
# demos-install.sh: run on YOUR computer (Mac or Linux), not on the VPS.
# Sets up a VPS as a Demos node, checks it for updates, reconnects to a running setup, adds Telegram
# alerts, adds a VPS to your fleet, and augments the security of any Demos node VPS.
# Nothing to download or copy by hand:
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/pallytin88/demos-node-tools/main/demos-install.sh)
#
# (The Demos Network Node Launcher app runs this same script, after checking its signature.)
# Setting up: it asks for the VPS IP and (once) the root password, sets up your SSH key, has the
# VPS download the latest setup script from GitHub (checked against its signature), and runs it in
# a tmux session on the VPS, so a dropped connection doesn't stop the setup.
#
# Offline or testing: put demos-node-setup.sh next to this file and run  bash demos-install.sh --local
set -euo pipefail

# Filled in by publish.sh
TOOLS_REPO="pallytin88/demos-node-tools"
TOOLS_BRANCH="main"
TOOLS_SIGNER="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIM08adFbiScqQbu5Z/hOUk9ZGW5GGSDp7/o/QJErNSQi"

RAW="https://raw.githubusercontent.com/$TOOLS_REPO/$TOOLS_BRANCH"
KEY="$HOME/.ssh/id_ed25519"
SESSION="demos-setup"
LOCAL=""
[[ "${1:-}" == "--local" ]] && LOCAL=1
[[ "$TOOLS_REPO" == YOUR-GITHUB-NAME/* ]] && LOCAL=1

say()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '  \033[32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
die()  { printf '  \033[31m✘ %s\033[0m\n' "$*" >&2; exit 1; }
yes_no() {  # yes_no "question" y|n (default)
  local a; read -rp "  $1 " a; a="${a:-$2}"; [[ "$a" == [yY]* ]]
}
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -c1-64; else shasum -a 256 "$1" | cut -c1-64; fi; }

command -v ssh >/dev/null || die "ssh not found. Linux: sudo apt install openssh-client"

# Started from a downloaded copy? Say so if GitHub has a newer installer.
check_self() {
  [[ -z "$LOCAL" && -f "${BASH_SOURCE[0]}" ]] || return 0
  command -v curl >/dev/null || return 0
  local want
  want=$(curl -fsSL --max-time 10 "$RAW/SHA256SUMS" 2>/dev/null | awk '$2=="demos-install.sh"{print $1; exit}') || return 0
  if [[ -n "$want" && "$want" != "$(sha256 "${BASH_SOURCE[0]}")" ]]; then
    warn "A newer installer is available. Open the Demos Network Node Launcher app, or run your install command again."
  fi
}

ensure_key() {
  if [[ -f "$KEY.pub" ]]; then
    ok "Using your SSH key ($KEY)"
  else
    mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
    ssh-keygen -t ed25519 -N "" -f "$KEY" -C "$(whoami)@$(hostname -s 2>/dev/null || echo computer)" >/dev/null
    ok "Created a new SSH key ($KEY)"
  fi
}

ask_server() {  # sets IP, PORT, SSH_OPTS
  read -rp "  VPS IP address: " IP
  [[ "$IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "That doesn't look like an IP address (example: 123.45.67.89)."
  read -rp "  SSH port [22]: " PORT; PORT="${PORT:-22}"
  [[ "$PORT" =~ ^[0-9]+$ ]] || die "The port must be a number."
  SSH_OPTS=(-p "$PORT" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15)
}

ask_node_user() {  # sets LOGIN to the node user, after checking that the key works for it
  local nuser
  read -rp "  Its node user (the one you log in with): " nuser
  [[ "$nuser" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "That isn't a valid username."
  ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$nuser@$IP" true 2>/dev/null \
    || die "Couldn't log in as $nuser@$IP with your key. Check the user and SSH port (the setup may have changed it). A connection that times out can mean the server blocked your IP for an hour after failed logins."
  ok "Logged in as $nuser"
  LOGIN="$nuser"
}

ask_login() {  # options 2-4: log in as root or the node user; adds your key with a password if needed
  local u
  echo "  Servers set up with the Demos setup script don't allow root: use your node user there."
  read -rp "  Log in as [root]: " u; u="${u:-root}"
  [[ "$u" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "That isn't a valid username."
  if ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$u@$IP" true 2>/dev/null; then
    ok "Logged in as $u"
  else
    warn "Your key doesn't log in as $u yet. Enter $u's password once to add it (nothing shows as you type)."
    warn "Careful: 3 wrong passwords in 10 minutes can block your IP for an hour."
    ssh "${SSH_OPTS[@]}" "$u@$IP" \
      "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys" < "$KEY.pub" \
      || die "Couldn't log in as $u. Check the IP, port, user and password. A connection that times out can mean the server blocked your IP for an hour after failed logins."
    ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$u@$IP" true 2>/dev/null || die "The key was added but doesn't work yet (password-only server?)."
    ok "Key added; logged in as $u"
  fi
  LOGIN="$u"
  [[ "$LOGIN" != root ]] && echo "  The server may ask for the password of $LOGIN (your node user, not root)."
  return 0
}

remote_fetch() {  # remote_fetch FILE: the VPS downloads FILE from GitHub to ~/FILE, checked against the signature
  # Same commands as in demos-install.bat. The VPS checks the signature and checksum itself.
  ssh "${SSH_OPTS[@]}" "$LOGIN@$IP" "R=$(printf %q "$TOOLS_REPO") B=$(printf %q "$TOOLS_BRANCH") S=$(printf %q "$TOOLS_SIGNER") F=$(printf %q "$1") bash -s" <<'REMOTE'
set -e
command -v curl >/dev/null || apt-get -o DPkg::Lock::Timeout=600 install -y curl >/dev/null
D="$HOME/$F"
T=$(mktemp -d); cd "$T"
C=$(curl -fsS --max-time 20 -H 'Accept: application/vnd.github.sha' "https://api.github.com/repos/$R/commits/$B" 2>/dev/null || true)
[[ "$C" =~ ^[0-9a-f]{40}$ ]] || C="$B"
U="https://raw.githubusercontent.com/$R/$C"
curl -fsSL --retry 3 -o s.sh "$U/$F"
curl -fsSL --retry 3 -o SUMS "$U/SHA256SUMS"
[[ -n "$S" ]] || { echo "  No signing key is set in this installer. Nothing was run."; exit 1; }
curl -fsSL --retry 3 -o SUMS.sig "$U/SHA256SUMS.sig"
echo "demos-tools $S" > as
ssh-keygen -Y verify -f as -I demos-tools -n demos-tools -s SUMS.sig < SUMS >/dev/null 2>&1 \
    || { echo "  SIGNATURE CHECK FAILED: the files on GitHub were not signed by the expected key. Nothing was run."; exit 1; }
echo "  ✔ Signature checked"
H=$(awk -v f="$F" '$2==f{print $1; exit}' SUMS)
[[ -n "$H" && "$(sha256sum s.sh | cut -c1-64)" == "$H" ]] || { echo "  CHECKSUM FAILED for $F. Nothing was run."; exit 1; }
bash -n s.sh
install -m 700 s.sh "$D"
echo "  ✔ Downloaded version ${C:0:12} to $D"
cd /; rm -rf "$T"
REMOTE
}

local_fetch() {  # local_fetch FILE DEST: download FILE to this computer, checked against the signature
  local t c raw="$RAW"; t=$(mktemp -d)
  # all three from one commit: just after an update, the branch address can serve old and new mixed
  c=$(curl -fsS --max-time 15 -H 'Accept: application/vnd.github.sha' "https://api.github.com/repos/$TOOLS_REPO/commits/$TOOLS_BRANCH" 2>/dev/null || true)
  [[ "$c" =~ ^[0-9a-f]{40}$ ]] && raw="https://raw.githubusercontent.com/$TOOLS_REPO/$c"
  curl -fsSL --retry 3 -o "$t/SHA256SUMS" "$raw/SHA256SUMS" && curl -fsSL --retry 3 -o "$t/SHA256SUMS.sig" "$raw/SHA256SUMS.sig" \
    && curl -fsSL --retry 3 -o "$t/$1" "$raw/$1" || { rm -rf "$t"; die "Couldn't download $1 from GitHub."; }
  printf 'demos-tools %s\n' "$TOOLS_SIGNER" > "$t/allowed"
  ssh-keygen -Y verify -f "$t/allowed" -I demos-tools -n demos-tools -s "$t/SHA256SUMS.sig" < "$t/SHA256SUMS" >/dev/null 2>&1 \
    || { rm -rf "$t"; die "SIGNATURE CHECK FAILED for $1. Nothing was saved."; }
  [[ "$(awk -v f="$1" '$2==f{print $1; exit}' "$t/SHA256SUMS")" == "$(sha256 "$t/$1")" ]] || { rm -rf "$t"; die "CHECKSUM FAILED for $1."; }
  cp "$t/$1" "$2"; rm -rf "$t"
}

DASH_PID=""   # the dashboard runs beside the menu, until you stop it or quit
dash_running() { [[ -n "$DASH_PID" ]] && kill -0 "$DASH_PID" 2>/dev/null; }
dash_stop() { if dash_running; then kill "$DASH_PID" 2>/dev/null || true; fi; DASH_PID=""; }
dashboard() {  # a live web page of the fleet, served on this computer only
  [[ -z "$LOCAL" ]] || die "This option needs the GitHub repository (this copy runs in --local mode)."
  local dir="$HOME/demos-fleet" log url="" i
  if dash_running; then
    if yes_no "The dashboard is running. Stop it? [y/N]:" n; then dash_stop; ok "Dashboard stopped"; return 0; fi
  fi
  if [[ ! -f "$dir/fleet.conf" ]] || [[ -z "$(fleet_nodes "$dir/fleet.conf")" ]]; then
    warn "There are no nodes in your fleet yet: add them first (option 5)."; return 0
  fi
  if ! python3 -c 'import sys; sys.exit(sys.version_info < (3, 8))' >/dev/null 2>&1; then
    warn "The dashboard needs Python 3.8 or newer: get it from https://www.python.org/downloads/"; return 0
  fi
  log="$dir/dashboard.log"
  if ! dash_running; then
    (local_fetch demos-fleet.py "$dir/demos-fleet.py") || return 0
    python3 -u "$dir/demos-fleet.py" web </dev/null >"$log" 2>&1 &
    DASH_PID=$!
    trap dash_stop EXIT
  fi
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do   # until it says where it is
    url=$(sed -n 's/.*Node dashboard: \(http[^ ]*\).*/\1/p' "$log" 2>/dev/null | head -n1)
    [[ -n "$url" ]] && break
    sleep 0.5
  done
  if [[ -z "$url" ]]; then warn "The dashboard didn't start:"; tail -n 5 "$log" 2>/dev/null; dash_stop; return 0; fi
  ok "Dashboard: $url (only this computer can open it)"
  if dash_running; then echo "  The menu stays usable. It runs until you quit the launcher, or choose 9 again to stop it."; fi
}

# ---------------------------------------------------------------------------- 1. set up a node
setup_node() {
  if [[ -n "$LOCAL" ]]; then
    local here; here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    SCRIPT="$here/demos-node-setup.sh"
    [[ -f "$SCRIPT" ]] || die "demos-node-setup.sh is not next to this file ($here)."
    bash -n "$SCRIPT" || die "demos-node-setup.sh looks damaged. Download it again."
  fi
  ask_server
  if yes_no "Was this IP used by an older server, or did you reinstall it? [y/N]:" n; then
    ssh-keygen -R "$IP" >/dev/null 2>&1 || true
    ssh-keygen -R "[$IP]:$PORT" >/dev/null 2>&1 || true
    ok "Old saved key for $IP removed"
  fi

  say "1/4  Your SSH key"
  ensure_key

  say "2/4  Logging in to the VPS"
  # Asked first: a server set up with this script refuses root, and failed root logins count
  # towards its fail2ban block (3 failures in 10 minutes = 1 hour).
  LOGIN="root"; RUN="bash /root/demos-node-setup.sh"
  if yes_no "Was this VPS already set up with the Demos setup script before? [y/N]:" n; then
    ask_node_user
    RUN="sudo bash ~/demos-node-setup.sh"
    echo "  The setup will ask for the password of $LOGIN (your node user, not root)."
  elif ssh "${SSH_OPTS[@]}" -o BatchMode=yes "root@$IP" true 2>/dev/null; then
    ok "Your key already works for root@$IP"
  else
    echo "  Enter the password for 'root', the VPS's main admin account (from your provider)."
    echo "  This is not a node user's password. Nothing shows as you type."
    ssh "${SSH_OPTS[@]}" "root@$IP" \
      "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys" < "$KEY.pub" \
      || die "Couldn't log in as root. Check the IP, port and password. If this VPS was set up with the Demos script before, root login is off: run this again and answer y to 'already set up'. If it says the host key changed, answer y to the 'older server' question."
    ssh "${SSH_OPTS[@]}" -o BatchMode=yes "root@$IP" true 2>/dev/null || die "The key was copied but doesn't work yet. Run this installer again."
    ok "Key login works"
  fi

  # Existing node? The setup shows it and asks: keep it, overwrite it with a fresh copy, or cancel
  local found
  found=$(ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$LOGIN@$IP" 'for d in /home/*/node; do [ -d "$d/.git" ] || [ -f "$d/.demos_identity" ] && echo "$d"; done' 2>/dev/null || true)
  if [[ -n "$found" ]]; then
    say "Existing Demos node found"
    printf '    %s\n' $found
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
    remote_fetch demos-node-setup.sh || die "The download on the VPS failed (see the message above). Check that the VPS can reach github.com, then run this again."
  fi

  say "4/4  Starting the setup on the VPS"
  cat <<EOF
  The setup runs in a tmux session called '$SESSION' on the VPS. If your connection
  drops, it keeps running: run the installer again and choose 'Reconnect'.
EOF
  read -rp "  Press Enter to start..." _
  ssh -t "${SSH_OPTS[@]}" "$LOGIN@$IP" \
    "command -v tmux >/dev/null || { echo 'Installing tmux...'; sudo apt-get -o DPkg::Lock::Timeout=600 install -y tmux >/dev/null; }; \
     tmux new-session -A -s $SESSION '$RUN; echo; echo Setup finished. Type exit to close this window.; exec bash'"
  echo
  ok "Back on your computer. To run the node:"
  echo "      1. Log in as your node user, then run:  byobu"
  echo "      2. Start the node:  ~/start-mainnet.sh   (F6 leaves it running)"
  echo "    DEMOS NFT holders: after syncing has completed (TG bot /status, or demos-mainnet status),"
  echo "    choose 7 to stake your NFT."
}

# ------------------------------------------------------------------- 2. check a node for updates
NODE_UPD='sudo /usr/local/sbin/demos-update --quiet; grep -q team-update /usr/local/bin/demos-mainnet || { echo "This server does not have the update command yet: update its helper tools first."; exit 42; }; demos-mainnet update-node'

update_one_software() {  # update_one_software user ip ssh-port: exit status of the server's update
  ssh -t -p "$3" -o ServerAliveInterval=30 -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 "$1@$2" "$NODE_UPD"
}

update_node_software() {  # the Demos team's node code, one server at a time
  local nodes="$1" name ip user port which="o"
  echo "  Node Update (from DEMOS Team): their newest code. Do it when the team says to. Each server asks for its password."
  if [[ -n "$nodes" ]]; then
    echo "    a) Every node in your fleet, one at a time"
    echo "    o) One node, by its IP"
    read -rp "  Which? [o]: " which
  fi
  if [[ "${which:-o}" != [aA]* ]]; then
    ask_server; ensure_key; ask_node_user
    update_one_software "$LOGIN" "$IP" "$PORT" || warn "The update did not finish (see above). If the connection dropped it may still be running: check with demos-mainnet status."
    return 0
  fi
  while read -r name ip user port _np <&3; do
    [[ -n "$name" ]] || continue
    say "$name ($ip)"
    if ! update_one_software "$user" "$ip" "$port"; then
      warn "Stopped at $name, so the remaining nodes were not touched."
      echo "  If the connection dropped, the update may still be running there: check with demos-mainnet status."
      return 0
    fi
  done 3<<< "$nodes"
  ok "Done"
}

node_power() {  # start or shut down the node on one server, never several at once
  local act cmd nodes="" pick name ip user port _np conf="$HOME/demos-fleet/fleet.conf"
  echo "    1) Start node"
  echo "    2) Shut down node"
  read -rp "  Choose 1 or 2 (Enter to go back): " act
  case "$act" in
    1) cmd=startup ;;
    2) cmd=shutdown ;;
    *) return 0 ;;
  esac
  [[ -f "$conf" ]] && nodes=$(fleet_nodes "$conf")
  pick=o
  if [[ -n "$nodes" ]]; then
    echo "  Which node?"
    awk '{printf "    %d) %s (%s)\n", NR, $1, $2}' <<< "$nodes"
    echo "    o) Another server, by its IP"
    read -rp "  Choose (Enter to go back): " pick
  fi
  if [[ "$pick" == [oO] ]]; then
    ask_server; ensure_key; ask_node_user
    ip=$IP; user=$LOGIN; port=$PORT
  elif [[ "$pick" =~ ^[0-9]+$ ]] && read -r name ip user port _np <<< "$(awk -v n="$pick" 'NR==n' <<< "$nodes")" && [[ -n "$port" ]]; then
    ensure_key
  else
    return 0
  fi
  echo "  It asks for this server's node user password."
  ssh -t -p "$port" -o ServerAliveInterval=30 -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 "$user@$ip" \
    "sudo /usr/local/sbin/demos-update --quiet; grep -q node-startup /usr/local/bin/demos-mainnet || { echo \"Update this server's helper tools first (option 2).\"; exit 42; }; demos-mainnet $cmd" \
    || warn "Not done, or it could not be confirmed (see above)."
}

command_list() {  # the same list as: demos-mainnet commands
  say "Useful commands"
cat <<'CMDS'
Log in to your server first:   ssh USER@SERVER-IP   (USER is your node user)

CHECK THE NODE
  demos-mainnet status           synced, ready, validating
  demos-monitor --status         full report (needs Telegram Monitoring)
  docker logs -f --tail 100 demos-node_54550
                                 live log; Ctrl+C closes only this view

START AND STOP (asks for your password)
  demos-mainnet startup          start a stopped node
  demos-mainnet shutdown         shut it down

UPDATES
  demos-mainnet update-node      the Demos team's node update
  sudo demos-update              update these helper tools

OTHER
  demos-mainnet stake            stake your Node NFT
  sudo demos-autostart status    start-after-reboot: status, on or off
  byobu                          open byobu; F2 new tab, F6 leave it
                                 (Ctrl+C on a node started there STOPS it)
  /status                        send this to your Telegram bot
CMDS
  read -rp "  Press Enter to go back to the menu: " _
}

# Optional password on this menu. The lock is a key file protected by the password: ssh-keygen
# asks for it (hidden) and checks it, so nothing readable is stored. demos-install.bat uses the same file.
LOCK="$HOME/demos-fleet/installer.lock"
RECOVERY="$HOME/demos-fleet/installer.recovery"   # the same kind of file, opened by the recovery code

lock_opens() { ssh-keygen -y -f "$LOCK" >/dev/null 2>&1; }   # its errors name the file: not shown

unlock_installer() {  # asked before anything else is done
  local i
  [[ -f "$LOCK" ]] || return 0
  echo "  This installer is password protected (at \"Enter passphrase\", type that password)."
  for i in 1 2 3; do
    if lock_opens; then return 0; fi
    echo "  Not accepted."
  done
  forgot_password
}

forgot_password() {  # returns only if the person may go on to the menu
  local act i sure
  echo "  Wrong password. Forgot it?"
  echo "    1) Use your recovery code, then set a new password"
  echo "    2) Start over: clear the server list on this computer, then add your servers again"
  read -rp "  Choose 1 or 2 (Enter to close): " act
  case "$act" in
    1) [[ -f "$RECOVERY" ]] || die "No recovery code was made for this password. Open the installer again and choose Start over."
       echo "  At \"Enter passphrase\", type your recovery code, with its dashes."
       for i in 1 2 3; do
         if ssh-keygen -y -f "$RECOVERY" >/dev/null 2>&1; then ok "Recovery code accepted."; new_password; return 0; fi
       done
       die "Wrong recovery code." ;;
    2) echo "  Your nodes keep running and your SSH key stays. The server list is set aside, not deleted."
       read -rp "  Type START OVER to confirm: " sure
       [[ "$sure" == "START OVER" ]] || die "Nothing was changed."
       if [[ -f "$HOME/demos-fleet/fleet.conf" ]]; then
         mv "$HOME/demos-fleet/fleet.conf" "$HOME/demos-fleet/fleet.conf.before-start-over-$(date +%Y%m%d-%H%M%S)"
       fi
       rm -f "$LOCK" "$RECOVERY"
       ok "Started over. Add each server again with option 5, then set a new password with option 14 if you like." ;;
    *) die "Wrong password." ;;
  esac
}

new_recovery_code() {  # shown once; only a file it opens is kept
  local h code
  h=$(od -An -N10 -tx1 /dev/urandom | tr -d ' \n')
  code="${h:0:4}-${h:4:4}-${h:8:4}-${h:12:4}-${h:16:4}"
  rm -f "$RECOVERY" "$RECOVERY.pub"
  if ! ssh-keygen -q -t ed25519 -C installer-recovery -N "$code" -f "$RECOVERY"; then warn "No recovery code could be made."; return 0; fi
  rm -f "$RECOVERY.pub"
  echo
  echo "  YOUR RECOVERY CODE (shown only now):   $code"
  echo "  Write it down and keep it somewhere safe. It resets a forgotten password."
  echo "  This is not a wallet seed phrase. Never type a seed phrase into this installer."
  read -rp "  Press Enter once you've written it down: " _
}

new_password() {  # writes to a temporary file first, so a cancelled change keeps the old one
  local tmp="$LOCK.new"
  mkdir -p "$(dirname "$LOCK")"
  rm -f "$tmp" "$tmp.pub"
  echo "  Type the new password twice (at least 5 characters; nothing shows as you type)."
  if ! ssh-keygen -q -t ed25519 -C installer-lock -f "$tmp"; then warn "Nothing was changed."; rm -f "$tmp" "$tmp.pub"; return 0; fi
  rm -f "$tmp.pub"
  if ssh-keygen -y -P "" -f "$tmp" >/dev/null 2>&1; then rm -f "$tmp"; warn "An empty password protects nothing. Nothing was changed."; return 0; fi
  mv -f "$tmp" "$LOCK"
  ok "Password set. You'll be asked for it each time the installer opens."
  echo "  It locks this menu only: also lock your computer."
  new_recovery_code
}

password_menu() {
  local act
  if [[ ! -f "$LOCK" ]]; then new_password; return 0; fi
  echo "    1) Change the password"
  echo "    2) Remove the password"
  read -rp "  Choose 1 or 2 (Enter to go back): " act
  [[ "$act" == [12] ]] || return 0
  echo "  First your current password (at \"Enter passphrase\"):"
  if ! lock_opens; then
    [[ -f "$RECOVERY" ]] || { warn "Wrong password. Nothing was changed."; return 0; }
    echo "  That isn't the password. Forgot it? Type your recovery code, with its dashes (Enter to cancel):"
    if ! ssh-keygen -y -f "$RECOVERY" >/dev/null 2>&1; then warn "Not accepted. Nothing was changed."; return 0; fi
  fi
  if [[ "$act" == 1 ]]; then new_password; else rm -f "$LOCK" "$RECOVERY"; ok "Password removed."; fi
}

check_updates() {
  [[ -z "$LOCAL" ]] || die "Update checks need the GitHub repository (this copy runs in --local mode)."
  local conf="$HOME/demos-fleet/fleet.conf" nodes=""
  [[ -f "$conf" ]] && nodes=$(fleet_nodes "$conf")
  local which def=o
  if [[ -n "$nodes" ]]; then
    def=a
    echo "    a) Tool updates: all $(printf '%s\n' "$nodes" | wc -l | xargs) node(s) in your fleet"
  fi
  echo "    o) Tool updates: one node, by its IP"
  echo "    n) Node Update (from DEMOS Team): one server at a time, asks for its password"
  read -rp "  Check which? [$def]: " which
  case "${which:-$def}" in
    [nN]*) update_node_software "$nodes" ;;
    [aA]*) if [[ -n "$nodes" ]]; then check_fleet "$nodes"; else check_one_node; fi ;;
    *) check_one_node ;;
  esac
}

# Check every fleet node (no passwords: the nodes allow "demos-update --check" and "--quiet"),
# then offer to install the waiting tool updates
check_fleet() {
  local nodes="$1" name ip user port rc waiting="" needpw="" none="" unreach="" serial
  say "Checking your fleet for updates"
  while read -r name ip user port _np; do
    printf '\n  \033[1m%s\033[0m (%s)\n' "$name" "$ip"
    rc=0
    ssh -n -p "$port" -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "$user@$ip" \
      'U=/usr/local/sbin/demos-update; [ -x $U ] || exit 20; sudo -n $U --check' 2>&1 | sed 's/^/  /' || rc=${PIPESTATUS[0]}
    case "$rc" in
      0)   ;;
      10)  waiting="$waiting$name $ip $user $port"$'\n' ;;
      20)  warn "No demos-update on this node yet: check it with 'One node' to install it."; none="$none $name" ;;
      255) warn "Couldn't log in as $user (offline, wrong user or port, or your IP is blocked)."; unreach="$unreach $name" ;;
      *)   warn "Couldn't check without a password yet (it stops asking after the node's next automatic check)."; needpw="$needpw $name" ;;
    esac
  done <<< "$nodes"
  echo
  if [[ -z "$waiting" ]]; then
    ok "No tool updates waiting on the nodes that could be checked."
  else
    local count; count=$(printf '%s' "$waiting" | grep -c .)
    if yes_no "Install the tool updates on $count node(s) now? The nodes keep running. [Y/n]:" y; then
      serial=$(curl -fsSL --max-time 10 "$RAW/SHA256SUMS" 2>/dev/null | sed -n 's/^# serial \([0-9][0-9]*\).*/\1/p' | head -n1 || true)
      local state="$HOME/demos-fleet/.rollout"
      while read -r name ip user port _np; do
        [[ -n "$name" ]] || continue
        if ssh -n -p "$port" -o BatchMode=yes -o ConnectTimeout=10 "$user@$ip" 'sudo -n /usr/local/sbin/demos-update --quiet' >/dev/null 2>&1; then
          ok "$name: updated"
          if [[ -n "$serial" ]]; then
            { grep -v "^$name " "$state" 2>/dev/null || true; echo "$name $serial"; } > "$state.tmp" && mv "$state.tmp" "$state"
          fi
        else
          warn "$name: the update didn't finish. Check it with 'One node'."
        fi
      done <<< "$waiting"
    fi
  fi
  [[ -n "$needpw$none$unreach" ]] && echo "  Not checked:$needpw$none$unreach"
  return 0
}

check_one_node() {
  ask_server
  ensure_key
  ask_login
  say "Checking $IP for updates"
  local rc=0
  ssh -t "${SSH_OPTS[@]}" "$LOGIN@$IP" \
    "if command -v demos-update >/dev/null 2>&1; then sudo demos-update --check; else exit 20; fi" || rc=$?
  case "$rc" in
    0)  ok "No tool updates waiting." ;;
    10) if yes_no "Install the tool updates now? The node keeps running. [Y/n]:" y; then
          ssh -t "${SSH_OPTS[@]}" "$LOGIN@$IP" "sudo demos-update" || die "The update failed (see above)."
        fi ;;
    20) warn "This server doesn't have demos-update yet (it was set up before tool updates existed)."
        if yes_no "Install it now? It brings the latest tools and keeps them up to date automatically. [Y/n]:" y; then
          ssh -t "${SSH_OPTS[@]}" "$LOGIN@$IP" "curl -fsSL $RAW/demos-update | sudo bash -s -- --install" || die "Installing demos-update failed (see above)."
        fi ;;
    *)  die "The check didn't finish (see the message above)." ;;
  esac
}

# ---------------------------------------------------------------------- 3. reconnect to a setup
reconnect() {
  ask_server
  ensure_key
  ask_login
  ssh -t "${SSH_OPTS[@]}" "$LOGIN@$IP" \
    "tmux has-session -t $SESSION 2>/dev/null && exec tmux attach -t $SESSION; \
     if [ \"\$(id -u)\" != 0 ]; then sudo tmux has-session -t $SESSION 2>/dev/null && exec sudo tmux attach -t $SESSION; fi; \
     echo '  No setup is running on this server.'"
}

# ------------------------------------------------------------- 4 and 6. Telegram alerts, security
run_addon() {  # run_addon configure|link|telegram|harden|mainnet
  [[ -z "$LOCAL" ]] || die "This option needs the GitHub repository (this copy runs in --local mode)."
  ask_server
  ensure_key
  ask_login
  say "Getting the helper on the VPS"
  remote_fetch demos-addons || die "The download on the VPS failed (see the message above)."
  ssh -t "${SSH_OPTS[@]}" "$LOGIN@$IP" "sudo bash ~/demos-addons $1" || warn "The helper stopped early (see the message above)."
}

# ------------------------------------------------------------------------- 5. add a VPS to the fleet
add_to_fleet() {
  [[ -z "$LOCAL" ]] || die "This option needs the GitHub repository (this copy runs in --local mode)."
  local dir="$HOME/demos-fleet" conf name user def_user nport=""
  conf="$dir/fleet.conf"
  mkdir -p "$dir"
  say "Your fleet: $conf"
  if [[ ! -f "$conf" ]]; then
    while :; do
      read -rp "  Node user on your VPSs, a login name and not an IP address [demos]: " def_user; def_user="${def_user:-demos}"
      [[ "$def_user" =~ ^[a-z_][a-z0-9_-]*$ ]] && break
    done
    cat > "$conf" <<EOF
# demos-fleet settings. Keep this file private (it can hold your Telegram token).
# [fleet] = settings shared by all nodes. Each [name] section below is one node;
# a node section can override any shared setting (for example ssh_port).

[fleet]
node_user = $def_user
ssh_port = 22
branch =
commit =
open_omni = yes
node_port = 54550
copy_root_key = yes
harden_ssh = yes
telegram_bot_token =
telegram_chat_id =
ssh_key =
deploy_user = root
deploy_port = 22
EOF
    chmod 600 "$conf"
    ok "Created $conf"
  fi
  def_user=$(awk -F' *= *' '/^\[fleet\]/{f=1;next} /^\[/{f=0} f && $1=="node_user"{print $2; exit}' "$conf")
  if [[ "$def_user" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then   # would break every node that relies on it
    warn "The node user saved in your fleet is an IP address ($def_user). It should be a login name."
    local new_user rest
    while :; do
      read -rp "  Node user on your VPSs [demos]: " new_user; new_user="${new_user:-demos}"
      [[ "$new_user" =~ ^[a-z_][a-z0-9_-]*$ ]] && break
    done
    rest=$(awk -v old="$def_user" -v new="$new_user" -F' *= *' '$1=="node_user" && $2==old {$0="node_user = " new} {print}' "$conf")
    printf '%s\n' "$rest" > "$conf"
    def_user="$new_user"
  fi
  echo "  Nodes already in it: $(grep -E '^\[[^]]+\]$' "$conf" | grep -v '^\[fleet\]$' | tr -d '[]' | xargs || true)"
  read -rp "  Name for this node (for example demos-04): " name
  [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,30}$ && "$name" != fleet ]] || die "Use letters, digits, - or _ for the name."
  local replace=""
  if grep -qxF "[$name]" "$conf"; then
    yes_no "$name is already in your fleet. Enter its details again? [y/N]:" n || return 0
    replace=yes
  fi
  ask_server
  ensure_key
  read -rp "  Its node user [${def_user:-demos}]: " user; user="${user:-${def_user:-demos}}"
  if yes_no "Is it a beta mainnet node (port 54550)? [y/N]:" n; then nport=54550; fi
  if [[ -n "$replace" ]]; then   # drop the old entry (the file keeps its permissions)
    local rest; rest=$(awk -v s="[$name]" '/^\[/{skip = ($0 == s)} !skip' "$conf")
    printf '%s\n' "$rest" > "$conf"
  fi
  {
    echo
    echo "[$name]"
    echo "ip = $IP"
    [[ "$user" != "$def_user" ]] && echo "node_user = $user"
    [[ "$PORT" != 22 ]] && echo "ssh_port = $PORT"
    [[ -n "$nport" ]] && echo "node_port = $nport"
  } >> "$conf"
  ok "Added $name ($IP) to $conf"
  if [[ ! -f "$dir/demos-fleet.py" ]] || yes_no "Update demos-fleet.py to the latest version? [Y/n]:" y; then
    if (local_fetch demos-fleet.py "$dir/demos-fleet.py"); then ok "demos-fleet.py is in $dir"
    else warn "The fleet tool will be downloaded another time; your node is saved."; fi
  fi
  if ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$user@$IP" true 2>/dev/null; then
    ok "Your key logs in as $user@$IP"
  else
    warn "Your key doesn't log in as $user@$IP yet."
    echo "  For a new server, set it up first (option 1). For one that's already set up, save your key now."
    if yes_no "Save your key there, with $user's password? [y/N]:" n; then
      warn "Careful: 3 wrong passwords in 10 minutes can block your IP for an hour."
      ssh "${SSH_OPTS[@]}" "$user@$IP" \
        "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys" < "$KEY.pub" || true
      if ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$user@$IP" true 2>/dev/null; then ok "Your key logs in as $user@$IP"
      else warn "It still doesn't log in. Check the IP, port, user and password, then add $name again (option 5)."; fi
    fi
  fi
  auto_link
  echo
  echo "  Use the fleet tool (needs Python 3) from that folder, for example:"
  echo "      cd $dir && python3 demos-fleet.py status"
}

# --------------------------------------------- on start: roll a new GitHub version out to the fleet
fleet_nodes() {  # prints "name ip user ssh-port node-port" for each node in fleet.conf
  awk -F' *= *' '
    function flush() { if (sec != "" && sec != "fleet" && ip != "") print sec, ip, (u != "" ? u : du), (p != "" ? p : dp), (np != "" ? np : dnp) }
    /^[ \t]*#/ || /^[ \t\r]*$/ { next }
    /^\[.*\][ \t\r]*$/ { flush(); sub(/[ \t\r]+$/, ""); sec = substr($0, 2, length($0) - 2); ip = u = p = np = ""; next }
    { k = $1; gsub(/^[ \t]+/, "", k); v = $2; gsub(/[ \t\r]+$/, "", v)
      if (sec == "fleet") { if (k == "node_user") du = v; if (k == "ssh_port") dp = v; if (k == "node_port" && v != "") dnp = v }
      else { if (k == "ip") ip = v; if (k == "node_user") u = v; if (k == "ssh_port") p = v; if (k == "node_port") np = v } }
    END { flush() }' du=user dp=22 dnp=54550 "$1"
}

fleet_auto_update() {
  [[ -z "$LOCAL" ]] || return 0
  local dir="$HOME/demos-fleet" conf state sums serial when nodes todo="" total=0
  conf="$dir/fleet.conf"; state="$dir/.rollout"   # one line per node: "name serial-installed"
  [[ -f "$conf" ]] && command -v curl >/dev/null || return 0
  nodes=$(fleet_nodes "$conf"); [[ -n "$nodes" ]] || return 0
  sums=$(curl -fsSL --max-time 10 "$RAW/SHA256SUMS" 2>/dev/null) || return 0
  serial=$(printf '%s\n' "$sums" | sed -n 's/^# serial \([0-9][0-9]*\).*/\1/p' | head -n1)
  when=$(printf '%s\n' "$sums" | sed -n 's/^# serial [0-9]* (\([^)]*\)).*/\1/p' | head -n1)
  [[ -n "$serial" ]] || return 0
  local name ip user port last
  while read -r name ip user port _np; do
    total=$((total + 1))
    last=$(awk -v n="$name" '$1==n{print $2; exit}' "$state" 2>/dev/null || true)
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    (( last >= serial )) || todo="$todo$name $ip $user $port"$'\n'
  done <<< "$nodes"
  if [[ -z "$todo" ]]; then
    ok "Fleet: your $total node(s) have the latest tools (published $when)"
    return 0
  fi
  say "New version on GitHub (published $when): updating $(printf '%s' "$todo" | grep -c .) of your $total fleet node(s)"
  local failed=0 out
  while read -r name ip user port _np; do
    [[ -n "$name" ]] || continue
    # ssh -n: don't let ssh read the node list this loop is reading
    out=$(ssh -n -p "$port" -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "$user@$ip" \
      'U=/usr/local/sbin/demos-update
       if [ ! -x $U ]; then echo NOUPDATER
       elif ! systemctl is-enabled --quiet demos-update.timer 2>/dev/null; then echo AUTOOFF
       elif [ "$(id -u)" = 0 ]; then $U --quiet >/dev/null 2>&1 && echo UPDATED || echo FAILED
       elif E=$(sudo -n $U --quiet 2>&1 >/dev/null); then echo UPDATED
       else case "$E" in *password*) echo NEEDPW ;; *) echo FAILED ;; esac; fi' 2>/dev/null) || out=UNREACHABLE
    case "$out" in
      UPDATED)   ok "$name ($ip): up to date"
                 { grep -v "^$name " "$state" 2>/dev/null || true; echo "$name $serial"; } > "$state.tmp" && mv "$state.tmp" "$state" ;;
      AUTOOFF)   echo "  $name ($ip): automatic updates are off, so it was left as it is. 'Check for updates' updates it."
                 { grep -v "^$name " "$state" 2>/dev/null || true; echo "$name $serial"; } > "$state.tmp" && mv "$state.tmp" "$state" ;;
      NEEDPW)    warn "$name ($ip): asks for a password. It stops asking after its next automatic check;"
                 echo "      or update it now with 'Check for updates'."; failed=1 ;;
      NOUPDATER) warn "$name ($ip): has no demos-update yet. Choose 'Check for updates', then 'One node', for it once."; failed=1 ;;
      UNREACHABLE) warn "$name ($ip): couldn't log in as $user (offline, wrong user or port, or your IP is blocked)."; failed=1 ;;
      *)         warn "$name ($ip): the update didn't finish. Check it with 'Check for updates'."; failed=1 ;;
    esac
  done <<< "$todo"
  if (( failed == 0 )); then ok "Fleet updated"
  else echo "  Nodes that didn't update are tried again the next time you open the launcher."; fi
}

# ------------------------------------------------------------------- 8. security: on/off, per server
security_session() {  # IP, SSH_OPTS and LOGIN are set
  say "Getting the security menu on $IP"
  remote_fetch demos-addons || { warn "The download on the VPS failed (see the message above)."; return 0; }
  [[ "$LOGIN" == root ]] || echo "  The server asks for the password of $LOGIN (your node user, not root)."
  # your PUBLIC key goes along, for the menu's "direct login" item
  ssh -t "${SSH_OPTS[@]}" "$LOGIN@$IP" "sudo bash ~/demos-addons harden --key '$(awk '{print $1" "$2}' "$KEY.pub")'" || warn "The security menu stopped early (see the message above)."
}

node_security() {
  [[ -z "$LOCAL" ]] || die "This option needs the GitHub repository (this copy runs in --local mode)."
  ensure_key
  local conf="$HOME/demos-fleet/fleet.conf" nodes pick count name user port _np
  while :; do
    nodes=""
    [[ -f "$conf" ]] && nodes=$(fleet_nodes "$conf")
    if [[ -z "$nodes" ]]; then ask_server; ask_login; security_session; return 0; fi
    count=$(printf '%s\n' "$nodes" | grep -c .)
    echo
    echo "  Which server?"
    printf '%s\n' "$nodes" | awk '{printf "    %d) %s (%s)\n", NR, $1, $2}'
    echo "    o) Another server, by its IP"
    echo "    b) Back"
    read -rp "  Choose: " pick
    case "$pick" in
      b|B|"") return 0 ;;
      o|O) ask_server; ask_login; security_session ;;
      *)
        if [[ "$pick" =~ ^[0-9]{1,3}$ ]] && (( 10#$pick >= 1 && 10#$pick <= count )); then
          read -r name IP user port _np <<< "$(printf '%s\n' "$nodes" | sed -n "$((10#$pick))p")"
          SSH_OPTS=(-p "$port" -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15)
          if ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$user@$IP" true 2>/dev/null; then
            LOGIN="$user"; security_session
          else
            warn "Your key doesn't log in to $name ($IP) as $user (no key saved there, offline, wrong user or port, or your IP is blocked)."
            if yes_no "Open its menu with $user's password instead? It asks more than once; item 9 then saves your key. [y/N]:" n; then
              LOGIN="$user"; security_session
            fi
          fi
        else
          warn "Type a number from the list, o, or b."
        fi ;;
    esac
  done
}

# ------------------------------------------------------------------- 6. link my nodes together
# Each node's health monitor compares its block height with the others (REFERENCE_URLS in
# ~/.demos-monitor.env, which belongs to the node user: no sudo needed).
link_fleet() {
  local nodes="$1" name ip user port others out linked=0 failed="" noalert=""
  if [[ $(printf '%s\n' "$nodes" | grep -c .) -lt 2 ]]; then
    warn "Your fleet has only one node: add another one first (option 5)."; return 0
  fi
  say "Linking your fleet nodes to each other"
  while read -r name ip user port _np; do
    others=$(printf '%s\n' "$nodes" | awk -v me="$name" '$1 != me {printf "%shttp://%s:%s", (n++ ? "," : ""), $2, $5}')
    out=$(ssh -n -p "$port" -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new "$user@$ip" \
      "U='$others'; set -f; F=\$HOME/.demos-monitor.env; [ -f \$F ] || exit 20; if grep -q ^REFERENCE_URLS= \$F; then sed -i s#^REFERENCE_URLS=.*#REFERENCE_URLS=\$U# \$F; else echo REFERENCE_URLS=\$U >> \$F; fi" 2>&1) \
      && { ok "$name now watches: $others"; linked=$((linked + 1)); continue; }
    case $? in
      20)  noalert="$noalert $name"; continue ;;
      255) warn "$name ($ip): couldn't log in as $user." ;;
      *)   warn "$name: couldn't change its settings ($out)" ;;
    esac
    failed="$failed $name"
  done <<< "$nodes"
  ok "$linked node(s) linked"
  [[ -z "$noalert" ]] || echo "  No Telegram monitoring yet on:$noalert (set it up with option 4 to include them)."
  [[ -n "$failed" ]] && echo "  Not linked:$failed"
  return 0
}

# Linking needs no menu item: it runs after Telegram Monitoring is set up and after a node is added
auto_link() {
  local conf="$HOME/demos-fleet/fleet.conf" nodes=""
  [[ -f "$conf" ]] && nodes=$(fleet_nodes "$conf")
  [[ $(printf '%s\n' "$nodes" | grep -c .) -ge 2 ]] || return 0
  link_fleet "$nodes"
}

telegram_setup() { run_addon telegram; auto_link; }

# Says which fleet nodes have finished syncing on beta mainnet and aren't validating yet
ready_check() {
  [[ -z "$LOCAL" ]] || return 0
  local conf="$HOME/demos-fleet/fleet.conf" nodes name ip user port _np ready="" down="" msg=""
  [[ -f "$conf" ]] || return 0
  nodes=$(fleet_nodes "$conf"); [[ -n "$nodes" ]] || return 0
  while read -r name ip user port _np; do
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || continue
    case "$(ssh -n -p "$port" -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new \
             "$user@$ip" 'demos-mainnet status --brief' 2>/dev/null || true)" in
      READY) ready="$ready $name" ;;
      DOWN) down="$down $name" ;;
    esac
  done <<< "$nodes"
  [[ -n "$ready$down" ]] || return 0
  if [[ -n "$down" ]]; then
    msg="Beta mainnet node is DOWN:$down. "
    printf '\n  \033[1;31m*** Beta mainnet node is DOWN:%s ***\033[0m\n' "$down"
    echo "  Log in to it and run:  ~/start-mainnet.sh -d"
  fi
  if [[ -n "$ready" ]]; then
    msg="${msg}Ready to stake on node:$ready"
    printf '\n  \033[1;32m*** Ready to stake on node:%s ***\033[0m\n' "$ready"
    echo "  To take a seat: choose 7 and pick that server."
  fi
  if command -v osascript >/dev/null; then
    osascript -e "display dialog \"$msg\" with title \"Demos Node Launcher\" buttons {\"OK\"} default button 1 giving up after 60" >/dev/null 2>&1 || true
  elif command -v notify-send >/dev/null; then
    notify-send "Demos Node Launcher" "$msg" >/dev/null 2>&1 || true
  fi
}

# ----------------------------------------------------------------------- 11. back up your keys
backup_keys() {
  [[ -z "$LOCAL" ]] || die "This option needs the GitHub repository (this copy runs in --local mode)."
  ask_server
  ensure_key
  ask_login
  say "Getting the helper on the VPS"
  remote_fetch demos-addons || die "The download on the VPS failed (see the message above)."
  ssh -t "${SSH_OPTS[@]}" "$LOGIN@$IP" "sudo bash ~/demos-addons backup" || { warn "No backup was made (see the message above)."; return 0; }
  local dir; dir="$HOME/demos-backups/$IP-$(date +%Y%m%d-%H%M%S)"
  (umask 077; mkdir -p "$dir/ssh")
  scp -P "$PORT" -o StrictHostKeyChecking=accept-new -q "$LOGIN@$IP:demos-key-backup.enc" "$dir/node-keys.tar.gz.enc" \
    || { warn "Couldn't copy the backup to this computer. Run this option again."; return 0; }
  ok "Node key backup (encrypted) copied"
  scp -P "$PORT" -o StrictHostKeyChecking=accept-new -q "$LOGIN@$IP:demos-key-backup.txt" "$dir/README.txt" \
    && ok "Restore instructions copied (README.txt)" || warn "Couldn't copy the restore instructions."
  ssh "${SSH_OPTS[@]}" "$LOGIN@$IP" "rm -f ~/demos-key-backup.enc ~/demos-key-backup.txt" || true
  if cp "$KEY" "$KEY.pub" "$dir/ssh/" && chmod 600 "$dir/ssh/$(basename "$KEY")"; then
    ok "Your SSH key copied"
    if ssh-keygen -y -P "" -f "$dir/ssh/$(basename "$KEY")" >/dev/null 2>&1; then
      if yes_no "Your SSH key has no passphrase. Protect the copy in this backup with one? [Y/n]:" y; then
        ssh-keygen -p -f "$dir/ssh/$(basename "$KEY")" || warn "The copy was left without a passphrase."
      fi
    fi
  else
    warn "Your SSH key was NOT copied ($KEY)."
  fi
  if [[ -f "$HOME/demos-fleet/fleet.conf" ]]; then
    cp "$HOME/demos-fleet/fleet.conf" "$dir/" && ok "Your fleet list copied" || warn "Your fleet list was NOT copied."
  fi
  say "Backup saved in $dir"
}

# ------------------------------------------------------------------- 12. restore from a backup
pick_backup() {  # sets BDIR to a folder made by option 10
  local root="$HOME/demos-backups" newest="" d
  if [[ -d "$root" ]]; then
    newest="$(ls -1t "$root" 2>/dev/null | head -n1 || true)"
    echo "  Your backups in $root (newest first):"
    ls -1t "$root" | sed 's/^/    /'
  fi
  read -rp "  Which one? Type its name, or the full path of a backup folder${newest:+ [$newest]}: " d
  d="${d:-$newest}"
  [[ -n "$d" ]] || { warn "There's no backup to restore from. Make one with option 10."; return 1; }
  [[ -d "$d" ]] || d="$root/$d"
  [[ -d "$d" ]] || { warn "No folder called that."; return 1; }
  BDIR="$d"
}

restore_identity() {
  [[ -z "$LOCAL" ]] || die "This option needs the GitHub repository (this copy runs in --local mode)."
  pick_backup || return 0
  [[ -f "$BDIR/node-keys.tar.gz.enc" ]] || { warn "That folder has no node-keys.tar.gz.enc."; return 0; }
  echo "  Now the server to put the node key on:"
  ask_server
  ensure_key
  ask_login
  say "Getting the helper on the VPS"
  remote_fetch demos-addons || die "The download on the VPS failed (see the message above)."
  scp -P "$PORT" -o StrictHostKeyChecking=accept-new -q "$BDIR/node-keys.tar.gz.enc" "$LOGIN@$IP:demos-restore.enc" \
    || { warn "Couldn't copy the backup to the server."; return 0; }
  ssh -t "${SSH_OPTS[@]}" "$LOGIN@$IP" "sudo bash ~/demos-addons restore" || warn "The restore stopped early (see the message above)."
  ssh "${SSH_OPTS[@]}" "$LOGIN@$IP" "rm -f ~/demos-restore.enc" || true
}

restore_ssh_key() {  # on this computer only
  pick_backup || return 0
  local src="$BDIR/ssh/$(basename "$KEY")" old
  [[ -f "$src" && -f "$src.pub" ]] || { warn "That backup has no SSH key."; return 0; }
  mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
  local same=""
  [[ -f "$KEY.pub" ]] && [[ "$(awk '{print $2}' "$KEY.pub")" == "$(awk '{print $2}' "$src.pub")" ]] && same=yes
  if [[ -n "$same" && -f "$KEY" ]]; then
    ok "This computer already has that SSH key."
  else
    if [[ -z "$same" ]] && [[ -f "$KEY" || -f "$KEY.pub" ]]; then
      warn "This computer already has a different SSH key. Servers that only know it would stop accepting you."
      yes_no "Replace it with the one from the backup? The current one is kept under another name. [y/N]:" n \
        || { ok "Your SSH key was left as it is."; restore_fleet; return 0; }
      old="$KEY.before-restore-$(date +%Y%m%d-%H%M%S)"
      [[ ! -f "$KEY" ]] || mv "$KEY" "$old"
      [[ ! -f "$KEY.pub" ]] || mv "$KEY.pub" "$old.pub"
      ok "Current key kept as $old"
    fi
    (umask 077; cp "$src" "$KEY") && cp "$src.pub" "$KEY.pub" && chmod 600 "$KEY" || { warn "Couldn't copy the SSH key."; return 0; }
    ok "SSH key restored to $KEY"
    if ! ssh-keygen -y -P "" -f "$KEY" >/dev/null 2>&1; then
      echo "  It has a passphrase. The launcher logs in without asking for one, so it needs the key without it."
      if yes_no "Remove the passphrase from the restored key? [Y/n]:" y; then
        ssh-keygen -p -N "" -f "$KEY" || warn "The passphrase is still set."
      fi
    fi
  fi
  restore_fleet
}

restore_fleet() {
  local conf="$HOME/demos-fleet/fleet.conf"
  [[ -f "$BDIR/fleet.conf" ]] || return 0
  if [[ -f "$conf" ]]; then
    cmp -s "$conf" "$BDIR/fleet.conf" && return 0
    yes_no "Replace your fleet list with the one from the backup? [y/N]:" n || return 0
    cp "$conf" "$conf.before-restore"
  else
    yes_no "Restore your fleet list too? [Y/n]:" y || return 0
  fi
  mkdir -p "$HOME/demos-fleet"
  cp "$BDIR/fleet.conf" "$conf" && chmod 600 "$conf" && ok "Fleet list restored"
}

restore_menu() {
  echo "    a) Node identity (onto a server)"
  echo "    s) SSH key (onto this computer)"
  echo "    b) Back"
  local w; read -rp "  Restore what? " w
  case "$w" in
    a|A) restore_identity ;;
    s|S) restore_ssh_key ;;
    *) return 0 ;;
  esac
}

# ---------------------------------------------------------------------------------------- menu
echo
echo "  Demos node installer"
[[ -z "$LOCAL" ]] || echo "  (local mode: uses demos-node-setup.sh from this folder)"
unlock_installer
check_self
fleet_auto_update
ready_check
MAINNET_OPEN=no
[[ -z "$LOCAL" ]] && MAINNET_OPEN=$(curl -fsSL --max-time 10 "$RAW/mainnet-status" 2>/dev/null | sed -n 's/^MAINNET_OPEN=//p' | tr -d '[:space:]' || true)
while :; do
  echo
  echo "  What would you like to do?"
  echo "    1) Set up a node (a new VPS, or run the setup again on one)"
  echo "    2) Check for updates (Tool updates, or Node Update (from DEMOS Team))"
  echo "    3) Reconnect to a setup that's running"
  echo "    4) Set up Telegram Monitoring"
  echo "    5) Add a VPS to my fleet"
  echo "    6) Augment node security (see what is on for each server, and turn items on or off)"
  if [[ "${MAINNET_OPEN:-no}" == yes ]]; then
    echo "    7) Stake Node NFT"
    echo "    8) Move to Beta Mainnet (for nodes on testnet)"
  else
    printf '\033[90m    7) Stake Node NFT   Coming Soon!\033[0m\n'
    printf '\033[90m    8) Move to Beta Mainnet   Coming Soon!\033[0m\n'
  fi
  echo "    9) Node dashboard (live web page of your fleet, on this computer)"
  echo "   10) Back up your node key and SSH key"
  echo "   11) Restore from a backup (node identity, or SSH key)"
  echo "   12) Shut down or restart a node (asks for its password)"
  echo "   13) Command list (what to type on your server)"
  echo "   14) Password Protect Installer"
  echo "    q) Quit"
  read -rp "  Choose 1-14 or q: " CHOICE
  case "$CHOICE" in
    1) setup_node; exit 0 ;;
    2) check_updates ;;
    3) reconnect ;;
    4) telegram_setup ;;
    5) add_to_fleet ;;
    6) node_security ;;
    7|8) if [[ "$CHOICE" == 7 ]]; then ACT=stake; else ACT=mainnet; fi
       if [[ "${MAINNET_OPEN:-no}" != yes ]]; then
         warn "Coming soon: beta mainnet isn't open to other validators yet. The Demos team will announce when it is."
         yes_no "Has the Demos team told you that your node can join now? [y/N]:" n && run_addon "$ACT"
       else
         run_addon "$ACT"
       fi ;;
    9) dashboard ;;
    10) backup_keys ;;
    11) restore_menu ;;
    12) node_power ;;
    13) command_list ;;
    14) password_menu ;;
    q|Q) exit 0 ;;
    *) warn "Type a number from 1 to 14, or q." ;;
  esac
done
