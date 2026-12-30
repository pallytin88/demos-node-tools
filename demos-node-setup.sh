#!/usr/bin/env bash
# =============================================================================
#  Demos Node Setup & VPS Hardening
#  Automates the "Demos Node Setup & VPS Hardening Guide".
#
#  Usage (on a fresh Ubuntu 22.04 / 24.04 / 26.04 LTS VPS, logged in as root):
#      bash demos-node-setup.sh                    asks a few questions
#      bash demos-node-setup.sh --config node.conf answers come from a file
#                                                  (used by demos-fleet; guide section 9)
#
#  Settings a --config file may contain (all optional; anything missing is asked):
#      NODE_USER, SSH_PORT, PUBLIC_IP, NODE_NAME (sets the hostname),
#      NODE_BRANCH or NODE_COMMIT (pin the node version), OPEN_OMNI=yes|no (peer ports 53551+9095),
#      TG_TOKEN, TG_CHAT, REFERENCE_URLS (other nodes, comma-separated),
#      COPY_ROOT_KEY=yes|no, HARDEN_SSH=yes|no, AUTO_UPDATE=yes|no (tool updates every 6 hours), ASSUME_YES=yes
#      EXISTING_NODE=keep|overwrite (a node already in ~/node; default keep),
#      OVERWRITE_KEEP_IDENTITY=yes|no (with overwrite: carry over identity, .env, peer list; default yes)
#
#  The script then:
#    - updates the system and installs base packages
#    - creates a non-root sudo user for the node
#    - installs Docker + Compose, Node.js 20, Yarn, Bun, Rust
#    - clones the Demos node (default branch), installs its dependencies
#    - binds PostgreSQL to 127.0.0.1, writes .env (EXPOSED_URL), peer list
#    - creates ~/start-node.sh, demos-switch (change branch) and demos-mainnet (join beta mainnet),
#      log rotation, encrypted swap, time sync
#    - installs a Telegram health monitor (optional alerts)
#    - installs demos-update: keeps these helper tools up to date from GitHub (every 6 hours, signed)
#    - binds internal services (database, metrics, dashboards) to 127.0.0.1
#    - configures UFW, an early nftables filter (demos-guard), fail2ban,
#      automatic security updates and audit logging (auditd)
#    - caps how much memory and CPU the node's Docker containers can use together
#    - hardens SSH LAST, and only if the new user has an SSH key
#
#  It is safe to run again: finished steps are detected and skipped.
#  It does NOT start the node. See "Next steps" at the end.
# =============================================================================

set -Eeuo pipefail

REPO_URL="https://github.com/kynesyslabs/node.git"
NODE_PORT=53550
OMNI_PORT=53551
GOSSIP_PORT=9095
LOG_FILE="/var/log/demos-node-setup.log"

# Nodes run testnet until the Demos team opens beta mainnet to other validators; demos-mainnet
# (launcher option 8) moves a node over then. The Demos repository's default branch is mainbeta.
DEFAULT_NODE_BRANCH="testnet"

# Where the helper tools are published (filled in by publish.sh); demos-update keeps them current
TOOLS_REPO="pallytin88/demos-node-tools"
TOOLS_BRANCH="main"
TOOLS_SIGNER="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIM08adFbiScqQbu5Z/hOUk9ZGW5GGSDp7/o/QJErNSQi"

# ----------------------------------------------------------------------------- helpers
info()    { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()      { printf '\033[1;32m  ✔ %s\033[0m\n' "$*"; }
warn()    { printf '\033[1;33m  ! %s\033[0m\n' "$*"; }
die()     { printf '\033[1;31m  ✘ %s\033[0m\n' "$*" >&2; exit 1; }
ask()     { # ask "Question" "default"  -> prints the answer
  local prompt="$1" default="${2:-}" reply
  if [[ -n "$default" ]]; then read -rp "  $prompt [$default]: " reply </dev/tty; echo "${reply:-$default}"
  else read -rp "  $prompt: " reply </dev/tty; echo "$reply"; fi
}
confirm() { local reply; read -rp "  $1 [y/N]: " reply </dev/tty; [[ "$reply" =~ ^[Yy] ]]; }

trap 'printf "\033[1;31m  ✘ Stopped at line %s (command: %s). Full log: %s\033[0m\n" "$LINENO" "$BASH_COMMAND" "$LOG_FILE" >&2' ERR

# Run a command as the node user, with Bun and Cargo on PATH.
as_user() {
  # runuser (util-linux) behaves the same on every Ubuntu release; Ubuntu 25.10+ ships sudo-rs as sudo
  local home; home=$(getent passwd "$NODE_USER" | cut -d: -f6)
  runuser -u "$NODE_USER" -- env HOME="$home" USER="$NODE_USER" LOGNAME="$NODE_USER" \
    bash -c "export PATH=\"\$HOME/.bun/bin:\$HOME/.cargo/bin:\$PATH\"; cd \"\$HOME\"; $1"
}

# True only if the file holds exactly one primary key, with this fingerprint.
key_matches() {
  local got
  got=$(gpg --show-keys --with-colons "$1" 2>/dev/null | awk -F: '$1=="pub"{p=1} $1=="fpr"&&p{print $10; p=0}')
  [[ "$got" == "$2" ]]
}
DOCKER_KEY_FPR=9DC858229FC7DD38854AE2D88D81803C0EBFCD88
NODESOURCE_KEY_FPR=6F71F525282841EEDAF851B42F59B5F99B1BE0B4

# Bun from its GitHub release, installed only if the release's checksum list carries the
# signature of Bun's release key (the one in Bun's official Dockerfile).
install_bun() {
  local v="$1" key=F3DCC08A8572C0749B3E18888EAB4D40A7B22B59 t zip url
  [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "  Not a Bun version: $v" >&2; return 1; }
  case "$(uname -m)" in
    x86_64) zip=bun-linux-x64; grep -q avx2 /proc/cpuinfo || zip=bun-linux-x64-baseline ;;
    aarch64) zip=bun-linux-aarch64 ;;
    *) echo "  No Bun build for $(uname -m)" >&2; return 1 ;;
  esac
  t=$(mktemp -d) || return 1
  url="https://github.com/oven-sh/bun/releases/download/bun-v$v"
  mkdir -m 700 "$t/gpg"
  cat > "$t/bun.key" <<'BUNKEY'
-----BEGIN PGP PUBLIC KEY BLOCK-----

mDMEY9GQFhYJKwYBBAHaRw8BAQdAkppAqaXl0RkROz6NfdvlwYd2UuUVfHLk2NNY
IzEdnT+0GVJvYm9idW4gPHJvYm9idW5Ab3Zlbi5zaD6IkwQTFgoAOxYhBPPcwIqF
csB0mz4YiI6rTUCnsitZBQJj0ZAWAhsDBQsJCAcCAiICBhUKCQgLAgQWAgMBAh4H
AheAAAoJEI6rTUCnsitZ96UBAMvwCLD6Ud1RZkpvvnGUU+idHt2hcNmYU2d0XxDI
HQ0rAQCA9VFOtjZefQkfhDzgIgnEEdSFXaMiyY+D+LP8awNMCrg4BGPRkBYSCisG
AQQBl1UBBQEBB0BpfePYSOEx8PihYkNXjlK5YT89CGHjEK5etleaB9i6OwMBCAeI
eAQYFgoAIBYhBPPcwIqFcsB0mz4YiI6rTUCnsitZBQJj0ZAWAhsMAAoJEI6rTUCn
sitZvhAA/j4SQxOCLheRG86A2181WAP4qLS1qxSw+fCf28DgiPfbAQCL0kcel+M9
qbRIlMnwn6TwlQgN9w1qqlSnA9CbKXT9Aw==
=dGV6
-----END PGP PUBLIC KEY BLOCK-----
BUNKEY
  if ! { curl -fsSL --retry 3 -o "$t/sums.asc" "$url/SHASUMS256.txt.asc" &&
         curl -fsSL --retry 3 -o "$t/$zip.zip" "$url/$zip.zip" &&
         gpg --homedir "$t/gpg" --batch -q --import "$t/bun.key" &&
         gpg --homedir "$t/gpg" --batch --status-fd 3 --output "$t/sums" --decrypt "$t/sums.asc" 3> "$t/status" 2>/dev/null &&
         grep -q "^\[GNUPG:\] VALIDSIG .* $key\$" "$t/status" &&
         (cd "$t" && grep " $zip.zip\$" sums | sha256sum -c --status -) &&
         unzip -q "$t/$zip.zip" -d "$t" &&
         [[ "$("$t/$zip/bun" --version)" == "$v" ]]; }; then
    echo "  Bun $v could not be verified: not installed." >&2
    rm -rf "$t"; return 1
  fi
  mkdir -p "$HOME/.bun/bin" && install -m 755 "$t/$zip/bun" "$HOME/.bun/bin/bun" && ln -sf bun "$HOME/.bun/bin/bunx" || return 1
  grep -q BUN_INSTALL "$HOME/.bashrc" 2>/dev/null ||
    printf '\n# bun\nexport BUN_INSTALL="$HOME/.bun"\nexport PATH="$BUN_INSTALL/bin:$PATH"\n' >> "$HOME/.bashrc"
  rm -rf "$t"
}

# rustup-init at a fixed version, run only if it matches the checksum recorded here.
install_rustup() {
  local v=1.29.4 target sum t
  case "$(uname -m)" in
    x86_64) target=x86_64-unknown-linux-gnu; sum=dd881cd289f588cae10e098b675fe77e2dc66cba7246a2ef2381f33a0f363c13 ;;
    aarch64) target=aarch64-unknown-linux-gnu; sum=62688ed6e38d7331725d3d7d6029811188350be85d74f07f6edf22929a8a9125 ;;
    *) echo "  No rustup build for $(uname -m)" >&2; return 1 ;;
  esac
  t=$(mktemp -d) || return 1
  if ! { curl --proto "=https" --tlsv1.2 -fsSL --retry 3 -o "$t/rustup-init" "https://static.rust-lang.org/rustup/archive/$v/$target/rustup-init" &&
         echo "$sum  $t/rustup-init" | sha256sum -c --status -; }; then
    echo "  rustup-init failed its checksum: not installed." >&2
    rm -rf "$t"; return 1
  fi
  chmod 700 "$t/rustup-init" && "$t/rustup-init" -y || return 1
  rm -rf "$t"
}

# ----------------------------------------------------------------------------- options
CONFIG_FILE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --config) [[ $# -ge 2 ]] || die "--config needs a file name"; CONFIG_FILE="$2"; shift 2 ;;
    -h|--help) sed -n '2,40p' "$0"; exit 0 ;;
    *) die "Unknown option: $1 (see --help)" ;;
  esac
done

# Settings that a --config file can provide (empty = ask)
NODE_USER=""; SSH_PORT=""; PUBLIC_IP=""; NODE_NAME=""; NODE_BRANCH=""; NODE_COMMIT=""
OPEN_OMNI=""; TG_TOKEN=""; TG_CHAT=""; REFERENCE_URLS=""; COPY_ROOT_KEY=""; HARDEN_SSH=""; ASSUME_YES=""; AUTO_UPDATE=""
EXISTING_NODE=""; OVERWRITE_KEEP_IDENTITY=""
if [[ -n "$CONFIG_FILE" ]]; then
  [[ -f "$CONFIG_FILE" ]] || die "Config file not found: $CONFIG_FILE"
  # Read KEY=value lines for the known settings only; nothing in the file is executed.
  CONFIG_KEYS=" NODE_USER SSH_PORT PUBLIC_IP NODE_NAME NODE_BRANCH NODE_COMMIT OPEN_OMNI TG_TOKEN TG_CHAT REFERENCE_URLS COPY_ROOT_KEY HARDEN_SSH AUTO_UPDATE EXISTING_NODE OVERWRITE_KEEP_IDENTITY ASSUME_YES "
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    [[ "$line" =~ ^[[:space:]]*([A-Z_]+)[[:space:]]*=(.*)$ ]] || die "Can't read this line in $CONFIG_FILE: $line"
    key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
    [[ "$CONFIG_KEYS" == *" $key "* ]] || die "Unknown setting '$key' in $CONFIG_FILE"
    val="${val#"${val%%[![:space:]]*}"}"; val="${val%"${val##*[![:space:]]}"}"
    if [[ "$val" =~ ^\'(.*)\'$ || "$val" =~ ^\"(.*)\"$ ]]; then val="${BASH_REMATCH[1]}"; fi
    printf -v "$key" '%s' "$val"
  done < "$CONFIG_FILE"
fi

# preset_yes VALUE "question": yes/no from the config file, otherwise ask
preset_yes() {
  case "${1,,}" in
    yes|y|true|1) return 0 ;;
    no|n|false|0) return 1 ;;
    *) confirm "$2" ;;
  esac
}

# ----------------------------------------------------------------------------- preflight
if [[ "$0" == -* || "$0" == bash || "${BASH_SOURCE[0]:-}" != "$0" ]]; then
  die "Don't paste this script into the terminal or use 'source'. Copy the file to the server, then run:  sudo bash demos-node-setup.sh"
fi
[[ $EUID -eq 0 ]] || die "Run this as root:  sudo bash $0"

mkdir -p "$(dirname "$LOG_FILE")"
exec > >(tee -a "$LOG_FILE") 2>&1
echo "---- $(date) : demos-node-setup started ----" >>"$LOG_FILE"

# shellcheck disable=SC1091
. /etc/os-release
CODENAME="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
if [[ "${ID:-}" != "ubuntu" && "${ID_LIKE:-}" != *ubuntu* ]]; then
  warn "This script is written for Ubuntu (22.04, 24.04, 26.04 LTS). Detected: ${PRETTY_NAME:-unknown}."
  preset_yes "$ASSUME_YES" "Continue anyway?" || exit 1
fi
case "${VERSION_ID:-}" in
  22.04|24.04|26.04) ok "Ubuntu ${VERSION_ID} LTS" ;;
  26.10) warn "Ubuntu 26.10 is a short-term release (9 months of updates). For a node, 26.04 LTS is the better choice." ;;
  *) warn "Ubuntu ${VERSION_ID:-unknown} hasn't been tested with this script (tested targets: 22.04, 24.04, 26.04 LTS)."
     preset_yes "$ASSUME_YES" "Continue anyway?" || exit 1 ;;
esac
[[ -n "$CODENAME" ]] || die "Could not detect the Ubuntu codename."

# ----------------------------------------------------------------------------- questions
info "A few questions first"
[[ -n "$CONFIG_FILE" ]] && ok "Using answers from $CONFIG_FILE"

valid_user() { [[ "$1" =~ ^[a-z_][a-z0-9_-]{0,31}$ && "$1" != "root" ]]; }
valid_ssh_port() { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 == 22 || ($1 >= 1024 && $1 <= 65535) )); }
valid_ip() { [[ "$1" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; }
valid_ref() { [[ "$1" =~ ^[A-Za-z0-9._/-]+$ ]]; }
valid_url() { [[ "$1" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._/-]*)?$ ]]; }

# ---- existing node installations on this VPS
node_running_in() {   # node_running_in DIR USER: prints what is running, if anything
  local dir="$1" user="$2" pid cwd what=""
  for pid in $(pgrep -u "$user" 2>/dev/null); do
    cwd="$(readlink "/proc/$pid/cwd" 2>/dev/null || true)"
    if [[ "$cwd" == "$dir" || "$cwd" == "$dir"/* ]]; then what="the node program"; break; fi
  done
  if command -v docker >/dev/null 2>&1; then
    local n
    n=$(node_containers "$dir" | wc -l)
    (( n > 0 )) && what="${what:+$what and }$n Docker container(s)"
  fi
  printf '%s' "$what"
}
node_containers() {   # IDs of containers that use files in DIR (node, database, notary, monitoring)
  local id info
  for id in $(docker ps -q 2>/dev/null); do
    info="$(docker inspect -f '{{range .Mounts}}{{.Source}} {{end}}{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$id" 2>/dev/null || true)"
    [[ "$info" == *"$1/"* || "$info" == *"$1 "* || "$info" == *"$1" ]] && echo "$id"
  done
  return 0
}
describe_node() {     # describe_node DIR USER
  local dir="$1" user="$2" branch running
  branch="$(runuser -u "$user" -- git -C "$dir" branch --show-current 2>/dev/null || true)"
  running="$(node_running_in "$dir" "$user")"
  echo "    Folder    : $dir (user $user)"
  echo "    Version   : ${branch:+branch $branch, }$(runuser -u "$user" -- git -C "$dir" log -1 --format='%h from %cs' 2>/dev/null || echo 'unknown')"
  echo "    Identity  : $([[ -f "$dir/.demos_identity" ]] && echo 'yes (.demos_identity)' || echo 'none yet')"
  echo "    Settings  : $([[ -f "$dir/.env" ]] && echo '.env present' || echo 'no .env')$([[ -f "$dir/demos_peerlist.json" ]] && echo ', peer list present')"
  echo "    Database  : $(ls -d "$dir"/postgres_*/data_* >/dev/null 2>&1 && echo 'yes' || echo 'none')"
  echo "    Running   : ${running:-no}"
}
EXISTING_DIRS=()
for _d in /home/*/node; do
  [[ -d "$_d/.git" || -f "$_d/.demos_identity" ]] && EXISTING_DIRS+=("$_d")
done
if (( ${#EXISTING_DIRS[@]} > 0 )); then
  echo
  echo "  An existing Demos node was found on this VPS:"
  for _d in "${EXISTING_DIRS[@]}"; do
    echo; describe_node "$_d" "$(stat -c %U "$_d")"
  done
  echo
fi

if [[ -n "$NODE_USER" ]]; then
  valid_user "$NODE_USER" || die "NODE_USER '$NODE_USER' in the config is not a valid username"
else
  DEFAULT_USER="${SUDO_USER:-}"
  [[ "$DEFAULT_USER" == "root" ]] && DEFAULT_USER=""
  if [[ -z "$DEFAULT_USER" && ${#EXISTING_DIRS[@]} -gt 0 ]]; then
    DEFAULT_USER="$(stat -c %U "${EXISTING_DIRS[0]}")"
    echo "  To keep using that node, answer $DEFAULT_USER (the user it belongs to)."
  fi
  while :; do
    NODE_USER="$(ask "Username that will run the node (any name you like, e.g. alice, nodeops)" "$DEFAULT_USER")"
    valid_user "$NODE_USER" && break
    warn "Use lowercase letters, digits, - or _, starting with a letter, and not 'root'."
  done
fi

TARGET_HOME="$(getent passwd "$NODE_USER" | cut -d: -f6 || true)"
TARGET_DIR="${TARGET_HOME:-/home/$NODE_USER}/node"
OVERWRITE_BRANCH=""
if [[ -d "$TARGET_DIR/.git" || -f "$TARGET_DIR/.demos_identity" ]]; then
  if [[ -n "$EXISTING_NODE" ]]; then
    case "${EXISTING_NODE,,}" in
      keep) EXISTING_NODE=keep ;;
      overwrite) EXISTING_NODE=overwrite ;;
      *) die "EXISTING_NODE '$EXISTING_NODE' in the config must be keep or overwrite" ;;
    esac
  elif [[ -n "$CONFIG_FILE" ]]; then
    EXISTING_NODE=keep
  else
    echo
    echo "  $NODE_USER already has a node in $TARGET_DIR. What should the setup do with it?"
    echo "    1) Keep it and update the setup around it (recommended)"
    echo "       The node, its identity, .env, peer list and database stay as they are."
    echo "    2) Overwrite it with a fresh copy of the node"
    echo "       Backs up the identity, .env and peer list, stops the node, then deletes"
    echo "       $TARGET_DIR and its database and downloads the node code again."
    echo "    3) Cancel and change nothing"
    while :; do
      _c="$(ask "Choose 1, 2 or 3" "1")"
      case "$_c" in 1) EXISTING_NODE=keep; break ;; 2) EXISTING_NODE=overwrite; break ;; 3) echo "  Nothing was changed."; exit 0 ;; esac
      warn "Type 1, 2 or 3."
    done
  fi
  if [[ "$EXISTING_NODE" == overwrite ]]; then
    if [[ -z "$OVERWRITE_KEEP_IDENTITY" && -z "$CONFIG_FILE" ]]; then
      echo "  Keeping the identity means the fresh node has the same node address (public key)."
      _k="$(ask "Carry over the node identity to the fresh node? (yes/no)" "yes")"
      [[ "${_k,,}" == n* ]] && OVERWRITE_KEEP_IDENTITY=no || OVERWRITE_KEEP_IDENTITY=yes
    fi
    case "${OVERWRITE_KEEP_IDENTITY,,}" in no|n|false|0) OVERWRITE_KEEP_IDENTITY=no ;; *) OVERWRITE_KEEP_IDENTITY=yes ;; esac
    # Stay on the same branch unless a different one was asked for
    OVERWRITE_BRANCH="$(runuser -u "$NODE_USER" -- git -C "$TARGET_DIR" branch --show-current 2>/dev/null || true)"
    [[ -z "$NODE_BRANCH" && -z "$NODE_COMMIT" && -n "$OVERWRITE_BRANCH" ]] && NODE_BRANCH="$OVERWRITE_BRANCH"
    if [[ -z "$CONFIG_FILE" ]]; then
      echo
      warn "This deletes $TARGET_DIR (code, logs and database). A backup of the identity, .env,"
      warn "peer list and start scripts goes to ${TARGET_HOME:-/home/$NODE_USER}/node-backup/ first."
      _t="$(ask "Type OVERWRITE to confirm (anything else cancels)" "")"
      [[ "$_t" == "OVERWRITE" ]] || { echo "  Cancelled. Nothing was changed."; exit 0; }
    fi
    ok "The existing node will be replaced with a fresh copy${NODE_BRANCH:+ (branch $NODE_BRANCH)}; identity $([[ $OVERWRITE_KEEP_IDENTITY == yes ]] && echo 'carried over' || echo 'not carried over (a new one is made)')"
  else
    ok "Keeping the existing node in $TARGET_DIR"
  fi
else
  EXISTING_NODE=""
fi
if [[ "$EXISTING_NODE" == keep ]] && grep -qE '^EXPOSED_URL=.*:54550' "$TARGET_DIR/.env" 2>/dev/null; then
  echo
  warn "This server already runs a beta mainnet node. Setup doesn't run again on top of it, because"
  warn "that would change its settings and restart Docker, taking the node offline."
  echo "  For tool updates use  sudo demos-update , for security settings the launcher's option 6."
  echo "  Nothing was changed."
  exit 0
fi
for _d in "${EXISTING_DIRS[@]}"; do
  if [[ "$_d" != "$TARGET_DIR" ]]; then
    warn "There's also a node in $_d. Two nodes on one VPS use the same ports, so only one can run at a time."
  fi
done

CURRENT_SSH_PORT="$(sshd -T 2>/dev/null | awk '/^port /{print $2; exit}' || true)"
CURRENT_SSH_PORT="${CURRENT_SSH_PORT:-22}"
if [[ -n "$SSH_PORT" ]]; then
  valid_ssh_port "$SSH_PORT" || die "SSH_PORT '$SSH_PORT' in the config must be 22 or 1024-65535"
else
  echo "  Your SSH port is currently $CURRENT_SSH_PORT (the one you connected with)."
  while :; do
    SSH_PORT="$(ask "SSH port to use from now on (keep $CURRENT_SSH_PORT unless you want to change it)" "$CURRENT_SSH_PORT")"
    valid_ssh_port "$SSH_PORT" && break
    warn "Use 22 or a number between 1024 and 65535."
  done
fi

if [[ -n "$PUBLIC_IP" ]]; then
  valid_ip "$PUBLIC_IP" || die "PUBLIC_IP '$PUBLIC_IP' in the config is not an IPv4 address"
else
  DETECTED_IP="$(curl -4 -fsS --max-time 10 ifconfig.me 2>/dev/null || true)"
  if [[ -n "$CONFIG_FILE" ]] && valid_ip "$DETECTED_IP"; then
    PUBLIC_IP="$DETECTED_IP"
  else
    while :; do
      PUBLIC_IP="$(ask "Public IP of this VPS" "$DETECTED_IP")"
      valid_ip "$PUBLIC_IP" && break
      warn "That doesn't look like an IPv4 address."
    done
  fi
fi

if [[ -n "$NODE_NAME" ]]; then
  [[ "$NODE_NAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "NODE_NAME '$NODE_NAME' must be lowercase letters, digits and -"
fi
if [[ -n "$REFERENCE_URLS" ]]; then
  IFS=',' read -ra _refs <<< "$REFERENCE_URLS"
  for _r in "${_refs[@]}"; do valid_url "$_r" || die "REFERENCE_URLS entry '$_r' is not a URL like http://123.456.789.11:53550"; done
fi
[[ -z "$NODE_BRANCH" ]] || valid_ref "$NODE_BRANCH" || die "NODE_BRANCH '$NODE_BRANCH' contains invalid characters"
[[ -z "$NODE_COMMIT" ]] || [[ "$NODE_COMMIT" =~ ^[0-9a-fA-F]{7,40}$ ]] || die "NODE_COMMIT '$NODE_COMMIT' is not a commit ID"

# Peers reach a node on its RPC port, OmniProtocol (53551) and gossip (9095); all three are
# on by default since the beta mainnet release (INSTALL.md, Network Exposure). OPEN_OMNI=no in
# a settings file still closes 53551 and 9095 for a node that has them turned off.
case "${OPEN_OMNI,,}" in no|n|false|0) OPEN_OMNI="no" ;; *) OPEN_OMNI="yes" ;; esac

if [[ -z "$CONFIG_FILE" ]]; then
  # Node name: becomes the server's hostname and the name shown in alerts (guide 9)
  CUR_HOST="$(hostname -s 2>/dev/null || hostname)"
  while true; do
    NODE_NAME="$(ask "Short name for this node, shown in alerts (e.g. demos-01; Enter keeps $CUR_HOST)" "$CUR_HOST")"
    NODE_NAME="${NODE_NAME,,}"
    [[ "$NODE_NAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] && break
    warn "Use lowercase letters, digits and - only (for example demos-01)."
  done
  [[ "$NODE_NAME" == "${CUR_HOST,,}" ]] && NODE_NAME=""

  # Other nodes you run: the monitor compares block heights with them (guide 9)
  while true; do
    refs="$(ask "IPs of your OTHER Demos nodes, comma-separated (press Enter if this is your only node)" "")"
    REFERENCE_URLS=""; bad=""
    IFS=',' read -ra parts <<< "${refs// /}"
    for r in "${parts[@]}"; do
      [[ -z "$r" ]] && continue
      [[ "$r" == http*://* ]] || r="http://$r:$NODE_PORT"
      if valid_url "$r"; then REFERENCE_URLS="${REFERENCE_URLS:+$REFERENCE_URLS,}$r"; else bad="$r"; fi
    done
    [[ -z "$bad" ]] && break
    warn "That doesn't look like an IP address: $bad"
  done

  echo "  Telegram alerts need a bot token from @BotFather in Telegram (guide 6.7). You can also add it later."
  if confirm "Set up Telegram alerts now?"; then
    TG_TOKEN="$(ask "Telegram bot token (looks like 123456:ABC...)")"
    TG_CHAT="$(ask "Telegram chat ID (press Enter if you don't know it yet)" "")"
  fi
fi

# Automatic updates of the helper tools (not the node itself) from GitHub
TOOLS_SET=yes; [[ "$TOOLS_REPO" == YOUR-GITHUB-NAME/* ]] && TOOLS_SET=no
if [[ $TOOLS_SET == no ]]; then AUTO_UPDATE=no
elif [[ -z "$AUTO_UPDATE" ]]; then
  if [[ -n "$CONFIG_FILE" ]]; then AUTO_UPDATE=yes
  else
    echo "  demos-update keeps demos-switch, demos-mainnet, the monitor and the mainnet settings up to date"
    echo "  from signed releases (it never restarts or changes the node)."
    reply="$(ask "Install tool updates automatically every 6 hours? (yes/no)" "yes")"
    if [[ "${reply,,}" == n* ]]; then AUTO_UPDATE=no; else AUTO_UPDATE=yes; fi
  fi
else
  case "${AUTO_UPDATE,,}" in no|n|false|0) AUTO_UPDATE=no ;; *) AUTO_UPDATE=yes ;; esac
fi

# Beta mainnet: new installs and fresh copies go straight there (installed, then moved with
# demos-mainnet as the last step). An existing node keeps its branch; NODE_BRANCH=testnet or
# NODE_COMMIT in a settings file still gives a testnet install.
CLEAN_START=""; BRANCH_NOTE=""; MAINNET_INSTALL=no
CUR_BRANCH=""
if [[ -d "$TARGET_DIR/.git" ]] && id "$NODE_USER" >/dev/null 2>&1; then
  CUR_BRANCH="$(runuser -u "$NODE_USER" -- git -C "$TARGET_DIR" branch --show-current 2>/dev/null || true)"
fi
UNSWITCHED_MAINBETA=no
[[ "$CUR_BRANCH" == mainbeta && ! -f "${TARGET_HOME:-/home/$NODE_USER}/start-mainnet.sh" ]] && UNSWITCHED_MAINBETA=yes
FRESH=no
[[ ! -d "$TARGET_DIR/.git" || "$EXISTING_NODE" == overwrite ]] && FRESH=yes
if [[ -z "$NODE_COMMIT" ]]; then
  if [[ -z "$NODE_BRANCH" && $FRESH == yes ]]; then
    NODE_BRANCH="$DEFAULT_NODE_BRANCH"; MAINNET_INSTALL=yes
  elif [[ "$NODE_BRANCH" == mainbeta && ( $FRESH == yes || $UNSWITCHED_MAINBETA == yes ) ]]; then
    MAINNET_INSTALL=yes
  elif [[ -z "$NODE_BRANCH" && $UNSWITCHED_MAINBETA == yes ]]; then
    MAINNET_INSTALL=yes   # an earlier move didn't finish: do it now
  fi
fi
[[ $MAINNET_INSTALL == yes ]] && REFERENCE_URLS="${REFERENCE_URLS//:53550/:54550}"
if [[ -n "$NODE_COMMIT" ]]; then VERSION_DESC="commit $NODE_COMMIT"
elif [[ -n "$NODE_BRANCH" ]]; then VERSION_DESC="branch $NODE_BRANCH$BRANCH_NOTE"
elif [[ -n "$CUR_BRANCH" ]]; then VERSION_DESC="keep current ($CUR_BRANCH)"
elif [[ -d "$TARGET_DIR/.git" ]]; then VERSION_DESC="keep current (existing checkout)"
else VERSION_DESC="repository default branch"; fi
[[ "$EXISTING_NODE" == overwrite ]] && VERSION_DESC="fresh copy, $VERSION_DESC"
# Overwrite and beta mainnet. Decided here, before anything on this server is changed or deleted.
MAINNET_KEEP=no; OLD_ADDR=""
if [[ "$EXISTING_NODE" == overwrite ]]; then
  # A node already on mainnet gets its settings back and goes on using its own data
  if [[ "$OVERWRITE_KEEP_IDENTITY" == yes ]] \
     && grep -qE '^EXPECTED_GENESIS_HASH=(0x)?d3a4b7aae29c6e35bdb58fed1f25ea03acb0c1d4d86caf6f7cc3958fdd4047c3' "$TARGET_DIR/.env" 2>/dev/null; then
    MAINNET_KEEP=yes
  elif [[ $MAINNET_INSTALL == yes ]] && command -v docker >/dev/null 2>&1; then
    _vols="$(docker volume ls -q)" || die "Docker isn't answering, so this server's node data can't be checked. Nothing was changed."
    if grep -qE '^demos_(pgdata|node_state)_54550$' <<< "$_vols"; then
      die "Docker already holds data of a node on port 54550, which a fresh beta mainnet node would reuse. Nothing was changed. Keep the node instead, or ask the Demos team (don't delete the data: it may hold your node key)."
    fi
  fi
fi
if [[ "$EXISTING_NODE" == overwrite && "$OVERWRITE_KEEP_IDENTITY" == yes && $MAINNET_INSTALL == yes && ! -s "$TARGET_DIR/.demos_identity" ]] \
   && ! { command -v docker >/dev/null 2>&1 && docker volume ls -q 2>/dev/null | grep -qE '^demos_node_state(_[0-9]+)?$'; }; then
  die "Can't find this node's key ($TARGET_DIR/.demos_identity), so its identity can't be kept. Nothing was changed. Copy the key there, or choose not to keep the identity."
fi
SHOW_PORT=$NODE_PORT; SHOW_OMNI=$OMNI_PORT; SHOW_GOSSIP=$GOSSIP_PORT
if [[ $MAINNET_INSTALL == yes ]]; then
  VERSION_DESC="beta mainnet (mainbeta)"; SHOW_PORT=54550; SHOW_OMNI=54551; SHOW_GOSSIP=10095
fi

cat <<EOF

  Summary
  -------
  Node user      : $NODE_USER
  Node name      : ${NODE_NAME:-$(hostname) (unchanged)}
  SSH port       : $SSH_PORT  (currently $CURRENT_SSH_PORT)
  Public IP      : $PUBLIC_IP
  Node URL       : http://$PUBLIC_IP:$SHOW_PORT
  Node version   : $VERSION_DESC
  Peer ports     : $SHOW_PORT$([[ $OPEN_OMNI == yes ]] && echo ", $SHOW_OMNI (OmniProtocol), $SHOW_GOSSIP (gossip)")
  Telegram alerts: $([[ -n "$TG_TOKEN" ]] && echo "yes" || echo "not now (add later in ~/.demos-monitor.env)")
  Cross-checks   : ${REFERENCE_URLS:-none}
  Tool updates   : $(if [[ $TOOLS_SET == no ]]; then echo "by hand (no GitHub repository set)"; elif [[ $AUTO_UPDATE == yes ]]; then echo "automatic, every 6 hours"; else echo "by hand: sudo demos-update"; fi)
  Log file       : $LOG_FILE
EOF
preset_yes "$ASSUME_YES" "Start the setup?" || exit 0

# ----------------------------------------------------------------------------- 1. system update
info "1/15  Updating the system and installing base packages"
if [[ -n "$NODE_NAME" && "$(hostname)" != "$NODE_NAME" ]]; then
  hostnamectl set-hostname "$NODE_NAME"
  if grep -q '^127\.0\.1\.1[[:space:]]' /etc/hosts; then
    sed -i "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1 $NODE_NAME/" /etc/hosts
  else
    echo "127.0.1.1 $NODE_NAME" >> /etc/hosts
  fi
  # stop cloud-init from putting the provider's hostname back at the next boot
  if [[ -d /etc/cloud/cloud.cfg.d ]]; then
    echo "preserve_hostname: true" > /etc/cloud/cloud.cfg.d/99-demos-hostname.cfg
  fi
  ok "Hostname set to $NODE_NAME"
fi
export DEBIAN_FRONTEND=noninteractive
# A fresh VPS runs its own automatic updates for the first minutes after boot, which locks
# the package system. Wait for it instead of failing (also covers installers run by others).
echo 'DPkg::Lock::Timeout "900";' > /etc/apt/apt.conf.d/90demos-lock-wait
# One plain line on what the package system is doing, from the last line of /var/log/dpkg.log
dpkg_activity() {
  tail -n 1 /var/log/dpkg.log 2>/dev/null | awk '
    { pkg=$4; sub(/:.*/, "", pkg); ver=$NF }
    $3=="upgrade"   { print "upgrading " pkg " (" ver ")"; exit }
    $3=="install"   { print "installing " pkg " (" ver ")"; exit }
    $3=="configure" { print "setting up " pkg; exit }
    $3=="remove" || $3=="purge" { print "removing " pkg; exit }
    $3=="trigproc"  { print "finishing " pkg; exit }
    $3=="status" { p=$5; sub(/:.*/, "", p)
      if ($4=="unpacked" || $4=="half-installed") print "unpacking " p
      else if ($4=="installed") print "installed " p
      else print "setting up " p; exit }
    $3=="startup" && $4=="archives" { print "unpacking downloaded updates"; exit }
    $3=="startup" && $4=="packages" { print "setting up updated packages"; exit }
    { print $3 " " $4; exit }' | cut -c1-60
}
# What apt is fetching right now: a package file being downloaded, or a package list being refreshed
download_activity() {
  local f name size got
  f=$(ls -t /var/cache/apt/archives/partial/*.deb 2>/dev/null | head -n 1 || true)
  if [[ -n "$f" ]]; then
    name=$(basename "$f" .deb); size=$(du -h "$f" 2>/dev/null | cut -f1)
    got=$(find /var/cache/apt/archives -maxdepth 1 -name '*.deb' -newer "$WAIT_MARK" 2>/dev/null | wc -l)
    echo "downloading ${name%%_*} (${size:-0}; $got file(s) done)"
    return
  fi
  f=$(find /var/lib/apt/lists/partial -maxdepth 1 -type f ! -name lock -printf '%T@ %f\n' 2>/dev/null | sort -rn | head -n 1 | cut -d' ' -f2)
  if [[ -n "$f" ]]; then
    # e.g. archive.ubuntu.com_ubuntu_dists_noble-updates_main_binary-amd64_Packages.xz
    echo "refreshing package lists: $(sed -E 's/_dists_/ /; s/^([^_]+)_[^ ]* /\1 /; s/_(binary|i18n|dep11|cnf)-?.*//; s/_/ /g' <<< "$f" | cut -c1-45)"
    return
  fi
  got=$(find /var/cache/apt/archives -maxdepth 1 -name '*.deb' -newer "$WAIT_MARK" 2>/dev/null | wc -l)
  if (( got > 0 )); then echo "$got update file(s) downloaded, preparing to install"
  else echo "working out which updates are needed"; fi
}
# A 16-character bar: filled when the number of updates is known, a sliding block otherwise
# Is the server's own automatic-updates run active? Its program is /usr/bin/unattended-upgrade.
# (Not the always-running unattended-upgrade-shutdown helper, which only waits for a reboot and
# shows up under the same shortened name, "unattended-upgr".)
uu_running() { pgrep -f '(^|/)bin/unattended-upgrade( |$)' >/dev/null 2>&1; }
apt_busy() {
  fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock >/dev/null 2>&1 \
    || pgrep -x 'apt|apt-get|dpkg' >/dev/null 2>&1 || uu_running
}
progress_bar() {   # progress_bar DONE TOTAL TICK
  local w=16 done_n=$1 total=$2 tick=$3 fill pos i out=""
  if [[ -n "$total" ]] && (( total > 0 )); then
    fill=$(( done_n * w / total )); (( fill > w )) && fill=$w
    for ((i = 0; i < w; i++)); do if (( i < fill )); then out+="#"; else out+="-"; fi; done
  else
    pos=$(( tick % (2 * (w - 4)) )); (( pos >= w - 4 )) && pos=$(( 2 * (w - 4) - pos ))
    for ((i = 0; i < w; i++)); do if (( i >= pos && i < pos + 4 )); then out+="#"; else out+=" "; fi; done
  fi
  printf '[%s]' "$out"
}
wait_for_apt() {
  local waited=0 tick=0 shown=0 tty="" phase="" what="" line t start_lines done_n=0 total="" cols saved_trap spin
  local spinner='|/-\'
  # The status checks below look for files that often don't exist (no download running yet).
  # That's normal, so switch off the script's strict error mode while waiting, and restore it after.
  saved_trap=$(trap -p ERR); trap - ERR; set +eE +o pipefail
  { : > /dev/tty; } 2>/dev/null && tty=/dev/tty
  start_lines=$(wc -l < /var/log/dpkg.log 2>/dev/null || echo 0)
  WAIT_MARK=$(mktemp); touch -d '-5 minutes' "$WAIT_MARK"   # files newer than this count as this run's downloads
  while apt_busy; do
    if (( shown == 0 )); then
      echo "  The server is installing its own automatic updates. Waiting for them to finish"
      echo "  (often 2-10 minutes on a new or long-idle server). Live status:"
      shown=1
    fi
    if (( waited >= 900 )); then warn "Still busy after 15 minutes; trying anyway."; break; fi
    if (( tick % 3 == 0 )); then   # look at what's happening every 3 seconds; redraw every second
      if [[ -z "$total" ]] && find /var/log/unattended-upgrades/unattended-upgrades.log -mmin -60 2>/dev/null | grep -q .; then
        total=$(grep -h 'Packages that will be upgraded:' /var/log/unattended-upgrades/unattended-upgrades.log 2>/dev/null \
                | tail -n 1 | sed 's/.*upgraded://' | wc -w)
        (( total > 0 )) || total=""
      fi
      done_n=$(tail -n +"$((start_lines + 1))" /var/log/dpkg.log 2>/dev/null | awk '$3=="status" && $4=="installed"{split($5,a,":"); s[a[1]]=1} END{print length(s)}')
      if pgrep -x dpkg >/dev/null 2>&1; then
        phase="installing${total:+ $done_n/$total}"; what="$(dpkg_activity)"
      elif uu_running; then
        phase="automatic updates${total:+ ($total)}"; what="$(download_activity)"
        (( done_n > 0 )) && { phase="installing${total:+ $done_n/$total}"; what="$(dpkg_activity)"; }
      elif pgrep -x 'apt|apt-get' >/dev/null 2>&1; then
        phase="apt is running"; what="$(download_activity)"
      else
        phase="waiting for the package lock"; what=""
      fi
    fi
    t="$(printf '%d:%02d' $((waited / 60)) $((waited % 60)))"
    spin="${spinner:$((tick % 4)):1}"
    line="  $spin $t $(progress_bar "$done_n" "$total" "$tick") $phase${what:+ | $what}"
    if [[ -n "$tty" ]]; then   # cut to the window width, or a wrapped line can't be redrawn in place
      cols=$(stty size < "$tty" 2>/dev/null | awk '{print $2}'); [[ "$cols" =~ ^[0-9]+$ && $cols -gt 20 ]] || cols=80
      printf '\r\033[K%s' "${line:0:$((cols - 1))}" > "$tty"
    fi
    if (( waited % 60 == 0 && waited > 0 )); then   # the log gets one line a minute
      [[ -n "$tty" ]] && printf '\r\033[K' > "$tty"
      echo "  [$t] $phase${what:+ | $what}"
    fi
    sleep 1; tick=$((tick + 1)); waited=$((waited + 1))
  done
  rm -f "$WAIT_MARK"
  if (( shown )); then
    [[ -n "$tty" ]] && printf '\r\033[K' > "$tty"
    done_n=$(tail -n +"$((start_lines + 1))" /var/log/dpkg.log 2>/dev/null | awk '$3=="status" && $4=="installed"{split($5,a,":"); s[a[1]]=1} END{print length(s)}')
    ok "Automatic updates finished: $done_n package(s) updated (waited $(printf '%d:%02d' $((waited / 60)) $((waited % 60))))"
  fi
  set -eE -o pipefail; eval "$saved_trap"
  return 0
}
apt-get() { wait_for_apt; command apt-get "$@"; }
apt-get update -y
apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade
apt-get install -y curl git wget unzip build-essential ca-certificates gnupg lsb-release \
  ufw fail2ban unattended-upgrades byobu python3 netcat-openbsd cron logrotate sudo
systemctl enable --now cron >/dev/null 2>&1 || true   # minimal images come without it
if dpkg -s cmdtest >/dev/null 2>&1; then
  apt-get remove -y cmdtest   # provides a fake 'yarn' that breaks ./run
  ok "Removed cmdtest (fake yarn)"
fi
ok "System updated"

# ----------------------------------------------------------------------------- 2. node user
info "2/15  Creating the node user '$NODE_USER'"
if id "$NODE_USER" >/dev/null 2>&1; then
  ok "User already exists"
else
  adduser --disabled-password --gecos "" "$NODE_USER"
  echo "  Choose a NEW password for $NODE_USER, your node user. It is not the root password:"
  echo "  you'll type it later when the server asks for $NODE_USER's password (sudo)."
  passwd "$NODE_USER" </dev/tty
  ok "User created"
fi
usermod -aG sudo "$NODE_USER"
USER_HOME="$(getent passwd "$NODE_USER" | cut -d: -f6)"
NODE_DIR="$USER_HOME/node"

# SSH key for the new user
AUTH_KEYS="$USER_HOME/.ssh/authorized_keys"
if [[ -s "$AUTH_KEYS" ]]; then
  ok "$NODE_USER already has an SSH key"
elif [[ -s /root/.ssh/authorized_keys ]] && preset_yes "$COPY_ROOT_KEY" "Copy root's SSH key(s) to $NODE_USER so you can log in as $NODE_USER?"; then
  install -d -m 700 -o "$NODE_USER" -g "$NODE_USER" "$USER_HOME/.ssh"
  install -m 600 -o "$NODE_USER" -g "$NODE_USER" /root/.ssh/authorized_keys "$AUTH_KEYS"
  ok "SSH key copied"
else
  warn "$NODE_USER has no SSH key yet. From YOUR computer run:  ssh-copy-id -p $CURRENT_SSH_PORT $NODE_USER@$PUBLIC_IP"
  warn "SSH hardening (step 15) will be skipped until a key exists. Turn it on later with the launcher's option 6."
fi

# ----------------------------------------------------------------------------- 3. docker
info "3/15  Installing Docker + Compose"
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  ok "Docker already installed ($(docker --version))"
else
  apt-get remove -y docker.io docker-doc docker-compose podman-docker containerd runc 2>/dev/null || true
  install -m 0755 -d /etc/apt/keyrings
  key_tmp=$(mktemp)
  curl -fsSL -o "$key_tmp" https://download.docker.com/linux/ubuntu/gpg
  key_matches "$key_tmp" "$DOCKER_KEY_FPR" || die "Docker's signing key isn't the expected one: nothing was installed from it."
  gpg --dearmor --yes -o /etc/apt/keyrings/docker.gpg < "$key_tmp"
  rm -f "$key_tmp"
  chmod a+r /etc/apt/keyrings/docker.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu $CODENAME stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -y
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  ok "Docker installed"
fi
# Docker settings: log size limits, and publish container ports on 127.0.0.1 by
# default (private unless a compose file explicitly asks for 0.0.0.0). Existing
# settings in daemon.json are kept.
# Resource limits: every container runs inside one systemd slice with a combined
# memory and CPU cap, so the containers (PostgreSQL, TLSNotary, monitoring) can
# never starve the node itself or the server. Adjust in the slice file (guide 3.1).
TOTAL_MB=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) / 1024 ))
CORES=$(nproc)
SLICE_MAX_MB=$(( TOTAL_MB * 60 / 100 ))
SLICE_HIGH_MB=$(( TOTAL_MB * 50 / 100 ))
SLICE_CPU=$(( CORES * 80 ))
CGROUP_DRIVER="$(docker info --format '{{.CgroupDriver}}' 2>/dev/null || true)"
if [[ "$CGROUP_DRIVER" == "systemd" ]]; then
  if [[ -f /etc/systemd/system/demos-containers.slice ]]; then
    ok "Container resource limits already set (/etc/systemd/system/demos-containers.slice)"
  else
    cat > /etc/systemd/system/demos-containers.slice <<EOF
# Combined limits for all Docker containers on this server (guide 3.1).
# After editing: sudo systemctl daemon-reload, then restart the node.
[Unit]
Description=Resource limits for the Demos node's Docker containers
Before=slices.target

[Slice]
# Above MemoryHigh the containers are slowed down and pushed to give memory back;
# MemoryMax is the hard ceiling.
MemoryHigh=${SLICE_HIGH_MB}M
MemoryMax=${SLICE_MAX_MB}M
# 100% = one full CPU core
CPUQuota=${SLICE_CPU}%
TasksMax=4096
EOF
    systemctl daemon-reload
    ok "Containers limited to ${SLICE_MAX_MB} MB RAM and ${SLICE_CPU}% CPU in total"
  fi
else
  warn "Docker uses the '${CGROUP_DRIVER:-unknown}' cgroup driver; container resource limits skipped (guide 3.1)."
fi

mkdir -p /etc/docker
DAEMON_JSON=/etc/docker/daemon.json
[[ -f "$DAEMON_JSON" ]] && cp "$DAEMON_JSON" "$DAEMON_JSON.bak.$(date +%s)"
python3 -I - "$DAEMON_JSON" "$CGROUP_DRIVER" <<'PY'
import json, os, sys
path = sys.argv[1]
driver = sys.argv[2] if len(sys.argv) > 2 else ""
cfg = {}
if os.path.exists(path) and os.path.getsize(path) > 0:
    with open(path) as fh:
        cfg = json.load(fh)
cfg.setdefault("log-driver", "json-file")
if cfg["log-driver"] in ("json-file", "local"):
    cfg.setdefault("log-opts", {"max-size": "50m", "max-file": "3"})
cfg["ip"] = "127.0.0.1"
bridge = cfg.setdefault("default-network-opts", {}).setdefault("bridge", {})
bridge["com.docker.network.bridge.host_binding_ipv4"] = "127.0.0.1"
if driver == "systemd":
    cfg.setdefault("cgroup-parent", "demos-containers.slice")
with open(path, "w") as fh:
    json.dump(cfg, fh, indent=2)
    fh.write("\n")
PY
if dockerd --help 2>/dev/null | grep -q -- '--validate'; then
  if ! dockerd --validate --config-file "$DAEMON_JSON" >/dev/null 2>&1; then
    LAST_BAK="$(ls -t "$DAEMON_JSON".bak.* 2>/dev/null | head -1 || true)"
    if [[ -n "$LAST_BAK" ]]; then cp "$LAST_BAK" "$DAEMON_JSON"; else rm -f "$DAEMON_JSON"; fi
    warn "Docker rejected the new settings; restored the previous daemon.json (guide 3.1 has the manual steps)."
  fi
fi
systemctl enable --now docker
systemctl restart docker
ok "Docker: log limits set, container ports private (127.0.0.1) by default"
usermod -aG docker "$NODE_USER"
ok "$NODE_USER added to the docker group"

# ----------------------------------------------------------------------------- 4. node.js + yarn
info "4/15  Installing Node.js 20 and Yarn"
NODE_MAJOR="$(node --version 2>/dev/null | sed -E 's/^v([0-9]+).*/\1/' || true)"
if [[ -n "$NODE_MAJOR" && "$NODE_MAJOR" -ge 20 ]]; then
  ok "Node.js already installed ($(node --version))"
else
  # NodeSource's apt repository, set up here instead of running their script as root
  key_tmp=$(mktemp)
  curl -fsSL -o "$key_tmp" https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key
  key_matches "$key_tmp" "$NODESOURCE_KEY_FPR" || die "NodeSource's signing key isn't the expected one: nothing was installed from it."
  rm -f /etc/apt/sources.list.d/nodesource.list
  gpg --dearmor --yes -o /usr/share/keyrings/nodesource.gpg < "$key_tmp"
  chmod 644 /usr/share/keyrings/nodesource.gpg
  rm -f "$key_tmp"
  cat > /etc/apt/sources.list.d/nodesource.sources <<EOF
Types: deb
URIs: https://deb.nodesource.com/node_20.x
Suites: nodistro
Components: main
Architectures: $(dpkg --print-architecture)
Signed-By: /usr/share/keyrings/nodesource.gpg
EOF
  printf 'Package: nodejs\nPin: origin deb.nodesource.com\nPin-Priority: 600\n' > /etc/apt/preferences.d/nodejs
  apt-get update -y
  apt-get install -y nodejs
  ok "Node.js installed ($(node --version))"
fi
if yarn --version 2>/dev/null | grep -qE '^1\.'; then
  ok "Yarn already installed ($(yarn --version))"
else
  npm install -g yarn
  ok "Yarn installed ($(yarn --version))"
fi

# ----------------------------------------------------------------------------- 5. bun + rust
info "5/15  Installing Bun and Rust for $NODE_USER"
as_user "$(declare -f install_bun); command -v bun >/dev/null 2>&1 || install_bun 1.4.4"
as_user "$(declare -f install_rustup); command -v cargo >/dev/null 2>&1 || install_rustup"
ok "Bun $(as_user 'bun --version') and $(as_user 'cargo --version')"

# ----------------------------------------------------------------------------- 6. clone + deps
info "6/15  Getting the Demos node code and its dependencies"
OVERWRITE_BACKUP=""
if [[ "$EXISTING_NODE" == overwrite && -d "$NODE_DIR" ]]; then
  OVERWRITE_BACKUP="$USER_HOME/node-backup/overwrite-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$OVERWRITE_BACKUP"
  for _f in .demos_identity .demos_identity_testnet .env demos_peerlist.json; do
    [[ -f "$NODE_DIR/$_f" ]] && cp -p "$NODE_DIR/$_f" "$OVERWRITE_BACKUP/"
  done
  for _f in start-node.sh start-mainnet.sh; do
    [[ -f "$USER_HOME/$_f" ]] && cp -p "$USER_HOME/$_f" "$OVERWRITE_BACKUP/"
  done
  as_user "cd ~/node && git log -1 --format='%H %s' > '$OVERWRITE_BACKUP/old-version.txt' 2>/dev/null; git branch --show-current >> '$OVERWRITE_BACKUP/old-version.txt' 2>/dev/null" || true
  chown -R "$NODE_USER:$NODE_USER" "$USER_HOME/node-backup"; chmod 700 "$USER_HOME/node-backup" "$OVERWRITE_BACKUP"
  ok "Backed up identity, .env, peer list and start scripts to $OVERWRITE_BACKUP"

  # The old node's address, noted now while it still exists: the move compares it with the key carried over
  _port="$(sed -n 's/^EXPOSED_URL=.*:\([0-9]*\)[^0-9]*$/\1/p' "$NODE_DIR/.env" 2>/dev/null | tail -n1 || true)"
  OLD_ADDR="$(curl -s -m 8 "http://localhost:${_port:-53550}/publickey" 2>/dev/null | tr -d '"[:space:]' || true)"
  if [[ ! "$OLD_ADDR" =~ ^0x[0-9a-fA-F]{64}$ ]]; then
    _f="$(ls -t "$NODE_DIR"/publickey_ed25519_0x* 2>/dev/null | head -n1 || true)"; OLD_ADDR="${_f##*_}"
  fi
  [[ "$OLD_ADDR" =~ ^0x[0-9a-fA-F]{64}$ ]] || OLD_ADDR=""

  # Stop the node: its program (Ctrl+C first, like by hand), then its containers
  _pids=()
  for _p in $(pgrep -u "$NODE_USER" 2>/dev/null); do
    _cwd="$(readlink "/proc/$_p/cwd" 2>/dev/null || true)"
    [[ "$_cwd" == "$NODE_DIR" || "$_cwd" == "$NODE_DIR"/* ]] && _pids+=("$_p")
  done
  if (( ${#_pids[@]} > 0 )); then
    echo "  Stopping the running node..."
    kill -INT "${_pids[@]}" 2>/dev/null || true
    for _i in $(seq 1 30); do
      _alive=0; for _p in "${_pids[@]}"; do kill -0 "$_p" 2>/dev/null && _alive=1; done
      (( _alive )) || break; sleep 1
    done
    kill -TERM "${_pids[@]}" 2>/dev/null || true; sleep 3; kill -KILL "${_pids[@]}" 2>/dev/null || true
    ok "Node program stopped"
  fi
  if command -v docker >/dev/null 2>&1; then
    mapfile -t _cids < <(node_containers "$NODE_DIR")
    if (( ${#_cids[@]} > 0 )); then
      docker rm -f "${_cids[@]}" >/dev/null 2>&1 || true
      ok "Removed ${#_cids[@]} container(s) of the old node"
    fi
  fi
  rm -rf "$NODE_DIR"
  ok "Old node deleted ($NODE_DIR)"
fi
if [[ -d "$NODE_DIR/.git" ]]; then
  ok "Repository already present at $NODE_DIR (branch: $(as_user 'cd ~/node && git branch --show-current'))"
else
  as_user "git clone ${NODE_BRANCH:+-b $NODE_BRANCH }$REPO_URL node"
  ok "Cloned (branch: $(as_user 'cd ~/node && git branch --show-current'))"
fi
if [[ -n "$NODE_COMMIT" ]]; then
  if as_user "cd ~/node && git fetch --all -q && git checkout -q $NODE_COMMIT"; then
    ok "Pinned to commit $(as_user 'cd ~/node && git log -1 --oneline')"
  else
    warn "Could not check out commit $NODE_COMMIT (local edits? see guide 4.10); staying on the current version"
  fi
elif [[ -n "$NODE_BRANCH" ]]; then
  if as_user "cd ~/node && git fetch --all -q && git checkout -q $NODE_BRANCH && git pull -q"; then
    ok "On branch $NODE_BRANCH ($(as_user 'cd ~/node && git log -1 --oneline'))"
    if [[ "$CLEAN_START" == yes ]]; then
      as_user "touch ~/.demos-clean-start"
      ok "The next start uses a fresh database (the old chain's data doesn't fit testnet)"
    fi
  else
    warn "Could not switch to branch $NODE_BRANCH (local edits? see guide 4.10); staying on the current version"
  fi
fi

if [[ -n "$OVERWRITE_BACKUP" && "$OVERWRITE_KEEP_IDENTITY" == yes ]]; then
  # Beta mainnet: only the node key moves over (Demos team); the old .env and peer list stay in the backup
  _carry=(.demos_identity .demos_identity_testnet .env demos_peerlist.json)
  [[ $MAINNET_INSTALL == yes && $MAINNET_KEEP == no ]] && _carry=(.demos_identity .demos_identity_testnet)
  for _f in "${_carry[@]}"; do
    if [[ -f "$OVERWRITE_BACKUP/$_f" ]]; then
      cp -p "$OVERWRITE_BACKUP/$_f" "$NODE_DIR/$_f"; chown "$NODE_USER:$NODE_USER" "$NODE_DIR/$_f"
    fi
  done
  [[ -f "$NODE_DIR/.demos_identity" ]] && chmod 600 "$NODE_DIR/.demos_identity"
  ok "Carried over from the old node: ${_carry[*]}"
fi

# Match the Bun version the branch pins, if any
as_user "$(declare -f install_bun)"'
  cd ~/node
  if [ -f .bun-version ]; then
    want=$(tr -d "[:space:]" < .bun-version); have=$(bun --version)
    if [ "$want" != "$have" ]; then
      echo "  Installing pinned Bun $want (had $have)"
      install_bun "$want" || exit 1
    fi
  fi'
ok "Bun version: $(as_user 'bun --version')"

echo "  Running the repo's dependency installer. It may ask for $NODE_USER's sudo password."
if ! as_user 'cd ~/node && if [ -x ./scripts/install-deps.sh ]; then ./scripts/install-deps.sh; elif [ -x ./install-deps.sh ]; then ./install-deps.sh; elif [ -x ./install ]; then ./install; else echo "  (no installer script in this branch)"; fi'; then
  warn "The repo installer reported an error; continuing. Check INSTALL.md in ~/node if the node fails to start."
fi
# Newer branches (mainbeta): scripts/install-deps.sh already ran a frozen install, and changing
# package.json or bun.lock would mark the build as modified (a mainnet node must run a clean checkout).
if [[ ! -x "$NODE_DIR/scripts/install-deps.sh" ]]; then
  as_user 'cd ~/node && bun install'
  as_user 'cd ~/node && bun pm trust --all' || warn "bun pm trust reported an error (the @ston-fi/api pnpm message is expected and harmless)."
fi
ok "Dependencies installed"

# ----------------------------------------------------------------------------- 7. postgres on localhost
info "7/15  Keeping PostgreSQL and other internal services private"
# Docker publishes container ports on 127.0.0.1 unless a port is opened on purpose (step 3), so the
# database, TLSNotary and dashboards stay private without editing the repo's own files. Editing
# them made "git pull" (which ./run does on testnet) stop with "local changes would be overwritten".
if python3 -c 'import json,sys; sys.exit(0 if json.load(open("/etc/docker/daemon.json")).get("ip")=="127.0.0.1" else 1)' 2>/dev/null; then
  ok "Docker publishes container ports on 127.0.0.1 only (database, TLSNotary and dashboards stay private)"
else
  warn "Docker isn't set to keep container ports private (/etc/docker/daemon.json); see guide 3.1"
fi
# Put back repo files that earlier versions of this script edited (only if that was the sole change)
for rel in postgres/docker-compose.yml tlsnotary/docker-compose.yml monitoring/docker-compose.yml; do
  [[ -f "$NODE_DIR/$rel" ]] || continue
  as_user "cd ~/node && git ls-files --error-unmatch '$rel'" >/dev/null 2>&1 || continue
  as_user "cd ~/node && git diff --quiet -- '$rel'" && continue
  if [[ "$(sed 's/127\.0\.0\.1://g' "$NODE_DIR/$rel")" == "$(as_user "cd ~/node && git show HEAD:'$rel'" | sed 's/127\.0\.0\.1://g')" ]]; then
    as_user "cd ~/node && git checkout -- '$rel'" && rm -f "$NODE_DIR/$rel.bak"
    ok "Restored $rel to the original (an earlier version of this script had edited it, which blocked updates)"
  else
    warn "$rel has other local changes; leaving it (git pull may stop on it: see guide 7, Fix F)"
  fi
done
# ./run's own working copy of the database settings (postgres_<port>/, not part of the repo) can be
# bound to 127.0.0.1 too, as a second safeguard: it is never pulled, so it can't block updates.
for compose in "$NODE_DIR"/postgres_*/docker-compose.yml; do
  [[ -f "$compose" ]] || continue
  if grep -qE '^\s*-\s*"?\$\{PG_PORT\}:5432"?' "$compose"; then
    sed -i -E 's#^(\s*-\s*)"?\$\{PG_PORT\}:5432"?#\1"127.0.0.1:${PG_PORT}:5432"#' "$compose"
    ok "$(basename "$(dirname "$compose")"): database bound to 127.0.0.1"
  fi
done
chown -R "$NODE_USER:$NODE_USER" "$NODE_DIR"

# ----------------------------------------------------------------------------- 8. .env + peer list
info "8/15  Writing .env and the peer list"
cd "$NODE_DIR"
if [[ ! -f .env ]]; then
  # env.example holds the core settings on testnet (the Demos team's own guide copies it);
  # mainbeta only has .env.example
  if [[ -f env.example ]]; then cp env.example .env; elif [[ -f .env.example ]]; then cp .env.example .env; else touch .env; fi
fi
# make sure the file ends with a newline before adding lines
[[ -s .env && -n "$(tail -c1 .env)" ]] && echo >> .env
NODE_URL="http://$PUBLIC_IP:$NODE_PORT"
set_env() {   # set_env KEY VALUE: replace the first (possibly commented) line, drop repeats, or append
  if grep -qE "^[#[:space:]]*$1=" .env; then
    awk -v k="$1" -v v="$2" '$0 ~ "^[#[:space:]]*" k "=" { if (!done) { print k "=" v; done=1 }; next } { print }' .env > .env.tmp && mv .env.tmp .env
  else
    echo "$1=$2" >> .env
  fi
}
set_env EXPOSED_URL "$NODE_URL"
# TLSNotary: regular validators verify proofs offline against the notary keys in genesis,
# so the notary service is not needed. Only designated relay hosts enable it (guide 4.4).
set_env TLSNOTARY_ENABLED false
# Bare-metal (./run) values: the template ships the Docker service names (INSTALL.md, Track 2 step 7)
set_env PG_HOST localhost
set_env PG_PORT 5332
set_env TLSNOTARY_HOST localhost
chown "$NODE_USER:$NODE_USER" .env
chmod 600 .env
ok ".env: $(grep -E '^EXPOSED_URL=' .env), TLSNOTARY_ENABLED=false, PG_HOST=localhost"

if [[ ! -f demos_peerlist.json ]]; then
  if [[ -f demos_peerlist.json.example ]]; then cp demos_peerlist.json.example demos_peerlist.json; else echo '{}' > demos_peerlist.json; fi
  chown "$NODE_USER:$NODE_USER" demos_peerlist.json
  ok "Placeholder peer list created (replace it with the list provided by the Demos team)"
else
  ok "Peer list already present"
fi
[[ -f blocked_ips.json ]] || { echo '[]' > blocked_ips.json; chown "$NODE_USER:$NODE_USER" blocked_ips.json; }
chmod 700 "$NODE_DIR"
cd /

# ----------------------------------------------------------------------------- 9. start script
info "9/15  Creating ~/start-node.sh"
cat > "$USER_HOME/start-node.sh" <<'EOF'
#!/bin/bash
# Starts the Demos node with EXPOSED_URL taken from ~/node/.env
export PATH="$HOME/.bun/bin:$HOME/.cargo/bin:$PATH"
cd ~/node || exit 1
# A beta mainnet node runs in Docker: hand over, so a second copy of it is never started
if grep -qE '^EXPOSED_URL=.*:54550' .env 2>/dev/null && [ -x "$HOME/start-mainnet.sh" ]; then
  exec "$HOME/start-mainnet.sh" "$@"
fi
URL=$(grep -E '^EXPOSED_URL=' .env | tail -n 1 | cut -d= -f2- | sed 's/^"//; s/"$//')
if [ -z "$URL" ]; then
  echo "EXPOSED_URL is missing in ~/node/.env (see guide step 4.4)"
  exit 1
fi
# Mainnet genesis (beta mainnet, mainbeta branch): the node refuses to boot without the network's
# published genesis hash. Say what's missing instead of letting it fail (guide 4.10).
envval() { grep -E "^$1=" .env | tail -n 1 | cut -d= -f2- | sed 's/^"//; s/"$//'; }
GEN="$(envval DEMOS_GENESIS_FILE)"; GEN="${GEN:-data/genesis.json}"
CHAIN="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["properties"]["id"])' "$GEN" 2>/dev/null)"
if [[ -n "$CHAIN" && "$CHAIN" != 1 && "$CHAIN" != 1337 && -z "$(envval EXPECTED_GENESIS_HASH)" ]]; then
  echo "This branch joins a mainnet network (chain id $CHAIN). The node won't start until ~/node/.env has"
  echo "the values from the Demos release announcement (guide 4.10):"
  echo "  EXPECTED_GENESIS_HASH=...          (and EXPECTED_GENESIS_BLOCK_HASH=...)"
  echo "  DEMOS_GENESIS_FILE=$HOME/mainnet-genesis/genesis.json"
  echo "  DEMOS_SNAPSHOT_DIR=$HOME/mainnet-genesis/snapshot"
  echo "plus the mainnet peer list in ~/node/demos_peerlist.json."
  exit 1
fi
if [[ "$GEN" != data/genesis.json && ! -f "$GEN" ]]; then
  echo "DEMOS_GENESIS_FILE points to $GEN, which doesn't exist. Copy the published genesis.json there."
  exit 1
fi
# TLSNotary off in .env: don't start the local notary container either
if grep -qE '^TLSNOTARY_ENABLED=false' .env; then export TLSNOTARY_DISABLED=true; fi
# First start: the node no longer creates its database tables at boot. -c true creates them
# on an empty database (nothing to lose yet). Later starts keep the data.
EXTRA=()
if ! ls -d postgres_*/data_* >/dev/null 2>&1 && [[ " $* " != *" -c "* ]]; then
  echo "First start: creating the database (-c true)"
  EXTRA=(-c true)
elif [[ -f "$HOME/.demos-clean-start" && " $* " != *" -c "* ]]; then
  # Set once by the setup after moving the node to another chain: start with a fresh database
  echo "First start on the new branch: fresh database (-c true)"
  EXTRA=(-c true)
  rm -f "$HOME/.demos-clean-start"
fi
echo "Starting node with EXPOSED_URL=$URL"
exec ./run -u "$URL" "${EXTRA[@]}" "$@"
EOF
chown "$NODE_USER:$NODE_USER" "$USER_HOME/start-node.sh"
# Put Bun and Cargo on the user's PATH for every login (the Bun installer doesn't always do it)
if ! grep -q '.bun/bin' "$USER_HOME/.bashrc" 2>/dev/null; then
  echo 'export PATH="$HOME/.bun/bin:$HOME/.cargo/bin:$PATH"' >> "$USER_HOME/.bashrc"
  chown "$NODE_USER:$NODE_USER" "$USER_HOME/.bashrc"
fi
chmod 755 "$USER_HOME/start-node.sh"
ok "Start script ready: ~/start-node.sh"

# demos-switch: one command to move to another branch or commit (beta mainnet; guide 4.10)
cat > /usr/local/bin/demos-switch <<'DSWITCH'
#!/bin/bash
# demos-switch: move a Demos node to another branch or commit (for example beta mainnet),
# keeping its settings and identity. Guide section 4.10.
#
#   demos-switch status                       current branch, commit and Bun version
#   demos-switch BRANCH|COMMIT [options]      switch (stop the node first)
#   demos-switch rollback                     go back to the version before the last switch
#
# Options:
#   --new-identity      start with a new node identity (old one is kept in the backup)
#   --peerlist FILE     use this peer list (for example the mainnet list from the Demos team)
#   --yes               don't ask for confirmation
#
# Run it as the node user (not root), with the node stopped.
set -Eeuo pipefail

NODE_DIR="$HOME/node"
BACKUP_ROOT="$HOME/node-backup"
LAST_FILE="$BACKUP_ROOT/last-switch"
export PATH="$HOME/.bun/bin:$HOME/.cargo/bin:$PATH"

info() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '  \033[32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
die()  { printf '  \033[31m✘ %s\033[0m\n' "$*" >&2; exit 1; }

# Bun from its GitHub release, installed only if the release's checksum list carries the
# signature of Bun's release key (the one in Bun's official Dockerfile).
install_bun() {
  local v="$1" key=F3DCC08A8572C0749B3E18888EAB4D40A7B22B59 t zip url
  [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "  Not a Bun version: $v" >&2; return 1; }
  case "$(uname -m)" in
    x86_64) zip=bun-linux-x64; grep -q avx2 /proc/cpuinfo || zip=bun-linux-x64-baseline ;;
    aarch64) zip=bun-linux-aarch64 ;;
    *) echo "  No Bun build for $(uname -m)" >&2; return 1 ;;
  esac
  t=$(mktemp -d) || return 1
  url="https://github.com/oven-sh/bun/releases/download/bun-v$v"
  mkdir -m 700 "$t/gpg"
  cat > "$t/bun.key" <<'BUNKEY'
-----BEGIN PGP PUBLIC KEY BLOCK-----

mDMEY9GQFhYJKwYBBAHaRw8BAQdAkppAqaXl0RkROz6NfdvlwYd2UuUVfHLk2NNY
IzEdnT+0GVJvYm9idW4gPHJvYm9idW5Ab3Zlbi5zaD6IkwQTFgoAOxYhBPPcwIqF
csB0mz4YiI6rTUCnsitZBQJj0ZAWAhsDBQsJCAcCAiICBhUKCQgLAgQWAgMBAh4H
AheAAAoJEI6rTUCnsitZ96UBAMvwCLD6Ud1RZkpvvnGUU+idHt2hcNmYU2d0XxDI
HQ0rAQCA9VFOtjZefQkfhDzgIgnEEdSFXaMiyY+D+LP8awNMCrg4BGPRkBYSCisG
AQQBl1UBBQEBB0BpfePYSOEx8PihYkNXjlK5YT89CGHjEK5etleaB9i6OwMBCAeI
eAQYFgoAIBYhBPPcwIqFcsB0mz4YiI6rTUCnsitZBQJj0ZAWAhsMAAoJEI6rTUCn
sitZvhAA/j4SQxOCLheRG86A2181WAP4qLS1qxSw+fCf28DgiPfbAQCL0kcel+M9
qbRIlMnwn6TwlQgN9w1qqlSnA9CbKXT9Aw==
=dGV6
-----END PGP PUBLIC KEY BLOCK-----
BUNKEY
  if ! { curl -fsSL --retry 3 -o "$t/sums.asc" "$url/SHASUMS256.txt.asc" &&
         curl -fsSL --retry 3 -o "$t/$zip.zip" "$url/$zip.zip" &&
         gpg --homedir "$t/gpg" --batch -q --import "$t/bun.key" &&
         gpg --homedir "$t/gpg" --batch --status-fd 3 --output "$t/sums" --decrypt "$t/sums.asc" 3> "$t/status" 2>/dev/null &&
         grep -q "^\[GNUPG:\] VALIDSIG .* $key\$" "$t/status" &&
         (cd "$t" && grep " $zip.zip\$" sums | sha256sum -c --status -) &&
         unzip -q "$t/$zip.zip" -d "$t" &&
         [[ "$("$t/$zip/bun" --version)" == "$v" ]]; }; then
    echo "  Bun $v could not be verified: not installed." >&2
    rm -rf "$t"; return 1
  fi
  mkdir -p "$HOME/.bun/bin" && install -m 755 "$t/$zip/bun" "$HOME/.bun/bin/bun" && ln -sf bun "$HOME/.bun/bin/bunx" || return 1
  grep -q BUN_INSTALL "$HOME/.bashrc" 2>/dev/null ||
    printf '\n# bun\nexport BUN_INSTALL="$HOME/.bun"\nexport PATH="$BUN_INSTALL/bin:$PATH"\n' >> "$HOME/.bashrc"
  rm -rf "$t"
}
trap 'printf "\033[31m  ✘ Stopped at line %s (%s)\033[0m\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

usage() { sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

[[ $EUID -eq 0 ]] && die "Run this as the node user, not root (for example: su - demos, then demos-switch ...)."
[[ -d "$NODE_DIR/.git" ]] || die "No node repository at $NODE_DIR."
cd "$NODE_DIR"

current_ref() {
  local b; b=$(git branch --show-current)
  if [[ -n "$b" ]]; then echo "$b"; else git rev-parse --short HEAD; fi
}

show_status() {
  echo "Branch:  $(git branch --show-current || true)"
  echo "Commit:  $(git log -1 --format='%h %cd %s' --date=short)"
  echo "Bun:     $(bun --version 2>/dev/null || echo 'not found')"
  [[ -f .bun-version ]] && echo "Pinned:  bun $(tr -d '[:space:]' < .bun-version)"
  [[ -f "$LAST_FILE" ]] && echo "Before last switch: $(cut -d' ' -f1 "$LAST_FILE") (backup $(cut -d' ' -f2 "$LAST_FILE"))"
  return 0
}

node_running() {
  ss -ltn 2>/dev/null | grep -qE '[:.]53550[[:space:]]' && return 0
  pgrep -u "$(id -u)" -f "bun.*src/index" >/dev/null 2>&1 && return 0
  return 1
}

# ----------------------------------------------------------------------------- arguments
TARGET=""; NEW_ID="no"; PEERLIST=""; YES="no"; ROLLBACK="no"
[[ $# -eq 0 ]] && usage 1
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage 0 ;;
    status) show_status; exit 0 ;;
    rollback) ROLLBACK="yes" ;;
    --new-identity) NEW_ID="yes" ;;
    --peerlist) [[ $# -ge 2 ]] || die "--peerlist needs a file"; PEERLIST=$(realpath "$2"); shift ;;
    --yes|-y) YES="yes" ;;
    -*) die "Unknown option $1 (see demos-switch --help)" ;;
    *) [[ -z "$TARGET" ]] || die "Give only one branch or commit"; TARGET="$1" ;;
  esac
  shift
done

RESTORE_FROM=""
if [[ "$ROLLBACK" == "yes" ]]; then
  [[ -f "$LAST_FILE" ]] || die "Nothing to roll back to (no earlier switch recorded)."
  read -r TARGET RESTORE_FROM < "$LAST_FILE"
  [[ -d "$RESTORE_FROM" ]] || die "Backup folder $RESTORE_FROM is missing."
fi

# The move to beta mainnet keeps the old node's folder whole: rolling back swaps the folders
if [[ -n "$RESTORE_FROM" && -f "$RESTORE_FROM/old-folder" ]]; then
  OLD="$(cat "$RESTORE_FROM/old-folder")"
  [[ -d "$OLD" ]] || die "The old node folder $OLD is missing."
  if node_running || docker ps --format '{{.Names}}' | grep -q '^demos-node_5455'; then
    die "The node is still running. Stop it first (Ctrl+C in its byobu window), then run this again."
  fi
  KEPT="$HOME/node-mainnet-$(date +%Y%m%d-%H%M%S)"
  echo "  This puts your old node back in $NODE_DIR and keeps the mainnet copy in $KEPT."
  echo "  If this node holds a validator seat, unstake and exit it first."
  if [[ "$YES" != "yes" ]]; then
    read -r -p "  Continue? [y/N]: " a
    [[ "${a,,}" == y || "${a,,}" == yes ]] || { echo "  Cancelled."; exit 0; }
  fi
  cd "$HOME"
  mv "$NODE_DIR" "$KEPT"
  mv "$OLD" "$NODE_DIR"
  [[ -f "$RESTORE_FROM/.demos-monitor.env" ]] && cp -p "$RESTORE_FROM/.demos-monitor.env" "$HOME/.demos-monitor.env"
  [[ -f "$HOME/start-mainnet.sh" ]] && mv "$HOME/start-mainnet.sh" "$RESTORE_FROM/"
  mv "$LAST_FILE" "$LAST_FILE.done"
  ok "Old node is back in $NODE_DIR. Start it the way you did before (for example ~/start-node.sh)."
  exit 0
fi
[[ -n "$TARGET" ]] || usage 1
[[ "$TARGET" =~ ^[A-Za-z0-9._/-]+$ ]] || die "That doesn't look like a branch name or commit ID: $TARGET"
[[ -z "$PEERLIST" || -s "$PEERLIST" ]] || die "Peer list file $PEERLIST is missing or empty."
if [[ -n "$PEERLIST" ]]; then
  python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$PEERLIST" 2>/dev/null \
    || die "$PEERLIST is not valid JSON; check the peer list you were given."
fi

node_running && die "The node is still running. Stop it first (in its byobu window press Ctrl+C once and wait), then run this again."

# ----------------------------------------------------------------------------- find the target
info "Looking up $TARGET"
git fetch --all --tags --prune -q
if git show-ref --verify --quiet "refs/remotes/origin/$TARGET"; then
  KIND="branch"
elif git rev-parse --verify --quiet "$TARGET^{commit}" >/dev/null; then
  KIND="commit"
else
  die "No branch or commit called '$TARGET' in the repository. Check the name in the announcement."
fi
FROM=$(current_ref)
ok "Found $KIND $TARGET ($(git log -1 --format='%h %cd %s' --date=short "$( [[ $KIND == branch ]] && echo "origin/$TARGET" || echo "$TARGET")"))"

echo
echo "  This will:"
echo "    - back up .env, the peer list and your identity to $BACKUP_ROOT"
echo "    - switch the code from $FROM to $TARGET (local code edits are discarded)"
echo "    - put your settings back, keep internal ports private, update Bun and dependencies"
[[ "$NEW_ID" == "yes" ]] && echo "    - start with a NEW identity (the old one stays in the backup)"
[[ -n "$PEERLIST" ]] && echo "    - use the peer list from $PEERLIST"
[[ -n "$RESTORE_FROM" ]] && echo "    - restore settings, peer list and identity from $RESTORE_FROM"
if [[ "$YES" != "yes" ]]; then
  read -r -p "  Continue? [y/N]: " a
  [[ "${a,,}" == y || "${a,,}" == yes ]] || { echo "  Cancelled."; exit 0; }
fi

# ----------------------------------------------------------------------------- 1. backup
info "1/6  Backing up settings and identity"
BACKUP="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)-$(echo "$FROM" | tr '/' '_')"
n=2; base="$BACKUP"; while [[ -e "$BACKUP" ]]; do BACKUP="$base-$n"; n=$((n + 1)); done
mkdir -p "$BACKUP"; chmod 700 "$BACKUP_ROOT" "$BACKUP"
shopt -s nullglob dotglob
SAVED=()
for f in .env demos_peerlist.json .demos_identity*; do
  cp -p "$f" "$BACKUP/"; SAVED+=("$f")
done
shopt -u dotglob
[[ ${#SAVED[@]} -gt 0 ]] || warn "Nothing to back up (no .env, peer list or identity yet)."
ok "Saved ${SAVED[*]:-nothing} to $BACKUP"
echo "$FROM $BACKUP" > "$LAST_FILE"

# ----------------------------------------------------------------------------- 2. switch code
info "2/6  Switching the code to $TARGET"
git reset --hard -q
if [[ "$KIND" == "branch" ]]; then
  git checkout -q -B "$TARGET" "origin/$TARGET"
else
  git checkout -q --detach "$TARGET"
fi
ok "Now on $(current_ref): $(git log -1 --format='%h %s')"

# ----------------------------------------------------------------------------- 3. restore
info "3/6  Putting your settings back"
SRC="$BACKUP"; [[ -n "$RESTORE_FROM" ]] && SRC="$RESTORE_FROM"
[[ -f "$SRC/.env" ]] && cp -p "$SRC/.env" .env && ok ".env restored"
if [[ -n "$RESTORE_FROM" && -f "$SRC/.demos-monitor.env" ]]; then
  cp -p "$SRC/.demos-monitor.env" "$HOME/.demos-monitor.env" && ok "Telegram monitor settings restored"
fi
if [[ -n "$PEERLIST" ]]; then
  cp "$PEERLIST" demos_peerlist.json && ok "Peer list replaced with $PEERLIST"
elif [[ -f "$SRC/demos_peerlist.json" ]]; then
  cp -p "$SRC/demos_peerlist.json" demos_peerlist.json && ok "Peer list restored (replace it if the Demos team gave a new one)"
fi
rm -f .demos_identity*
if [[ "$NEW_ID" == "yes" ]]; then
  ok "Old identity left in the backup; the node creates a new one when it starts"
else
  restored=0
  for f in "$SRC"/.demos_identity*; do cp -p "$f" .; restored=1; done
  [[ $restored -eq 1 ]] && ok "Identity restored" || warn "No identity in the backup; the node will create one"
fi
chmod 600 .env .demos_identity* 2>/dev/null || true
shopt -u nullglob

# ----------------------------------------------------------------------------- 4. private ports
info "4/6  Internal ports"
ok "Docker keeps container ports on 127.0.0.1 (set up by demos-node-setup.sh); the repo's files stay unedited, so updates don't conflict"

# ----------------------------------------------------------------------------- 5. bun + deps
info "5/6  Bun version and dependencies"
if [[ -f .bun-version ]]; then
  want=$(tr -d '[:space:]' < .bun-version); have=$(bun --version 2>/dev/null || echo none)
  if [[ "$want" != "$have" ]]; then
    echo "  Installing Bun $want (had $have)"
    install_bun "$want" || die "Couldn't install Bun $want."
  fi
fi
ok "Bun $(bun --version)"
DEPS=""; for d in ./scripts/install-deps.sh ./install-deps.sh; do [[ -x $d ]] && { DEPS=$d; break; }; done
if [[ -n "$DEPS" ]]; then
  echo "  Running $DEPS (it may ask for your sudo password)"
  "$DEPS" || warn "$DEPS reported an error; check INSTALL.md if the node fails to start"
fi
if [[ "$DEPS" != ./scripts/install-deps.sh ]]; then   # newer branches: install-deps already ran a frozen install
  bun install
  bun pm trust --all >/dev/null 2>&1 || warn "bun pm trust reported an error (the @ston-fi/api pnpm message is harmless)"
fi
ok "Dependencies installed"

# ----------------------------------------------------------------------------- 6. new settings
info "6/6  Checking for new .env settings"
EXAMPLE=""; for e in env.example .env.example; do [[ -f $e ]] && { EXAMPLE=$e; break; }; done
if [[ -n "$EXAMPLE" && -f .env ]]; then
  missing=$(comm -13 <(grep -oE '^[A-Z0-9_]+' .env | sort -u) <(grep -oE '^[A-Z0-9_]+' "$EXAMPLE" | sort -u) || true)
  if [[ -n "$missing" ]]; then
    warn "This version has settings your .env doesn't have yet (ask the Demos team what to set):"
    echo "$missing" | sed 's/^/      /'
  else
    ok "No new settings"
  fi
fi

cat <<EOF

=============================================================================
  Switched to $TARGET.  Backup: $BACKUP
=============================================================================
  Start the node in byobu:
    - joining a NEW network (for example beta mainnet): ~/start-node.sh -c true
      (clears the old local chain data, this one time only)
    - same network, just a new version: a release may add database changes.
      Back up first (guide 8), then follow docs/runbooks/database-migrations.md
      in ~/node, and start with:                         ~/start-node.sh

  Joining beta mainnet (mainbeta)? It also needs the genesis files and hashes from
  the Demos release announcement in ~/node/.env first: ~/start-node.sh lists what's
  missing (guide 4.10).

  Check after 5-10 minutes:  curl -s http://localhost:53550/info | head -c 400
  Changed your mind?          demos-switch rollback
EOF
[[ "$NEW_ID" == "yes" ]] && echo "  New identity: back it up once the node has started (guide 8.2)."
exit 0
DSWITCH
chmod 755 /usr/local/bin/demos-switch
ok "Version switcher installed: demos-switch (guide 4.10)"

# demos-mainnet: switch to beta mainnet on launch day with the values from the announcement (guide 4.10)
cat > /usr/local/bin/demos-mainnet <<'DMAINNET'
#!/bin/bash
# demos-mainnet: move a node set up with demos-node-setup.sh onto Demos beta mainnet.
# Guide section 4.10.
#
#   demos-mainnet ~/mainnet.conf          switch, using the values in that file
#   demos-mainnet --check ~/mainnet.conf  check the file and the release, change nothing
#   demos-mainnet new-key                 create the node key, if it has none yet
#   demos-mainnet status                  after the move: running, syncing, synced or validating
#   demos-mainnet stake                   which NFTs in your wallet can take a seat, and pick one
#   demos-mainnet sign-page               check the NFT signing page and show how to open it
#   demos-mainnet update-node             node update: the Demos team's newest code (asks for password)
#   demos-mainnet shutdown                node-shutdown: stop the node (asks for password)
#   demos-mainnet startup                 node-startup: start a stopped node (asks for password)
#   demos-mainnet commands                the most useful commands, to copy
#   demos-switch rollback                 undo (back to the version and settings from before)
#
# Run it as the node user (not root), with the node stopped. Beta mainnet runs the node in
# Docker, built from the mainbeta branch:  ./run --docker --port 54550  (Demos team, Dec 2026).
# It:
# A node that ran another network is never switched in place (Demos team): its folder is kept as
# ~/node-before-mainnet-<date>, mainbeta is installed fresh in ~/node, and only the node key moves.
#
#   1. backs up .env, peer list and identity        5. puts your identity and peer list in place
#   2. checks out the release (branch or signed tag) 6. lets Docker publish the peer ports and
#   3. checks the genesis files against the            opens them in UFW and demos-guard (sudo)
#      published hashes                              7. creates ~/start-mainnet.sh, points the
#   4. writes the mainnet .env settings                 monitor at the new port, runs node-doctor
set -Eeuo pipefail

NODE_DIR="$HOME/node"
BACKUP_ROOT="$HOME/node-backup"
LAST_FILE="$BACKUP_ROOT/last-switch"     # same format as demos-switch, so its rollback works
export PATH="$HOME/.bun/bin:$HOME/.cargo/bin:$PATH"

info() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '  \033[32m✔\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
die()  { printf '  \033[31m✘ %s\033[0m\n' "$*" >&2; exit 1; }
trap 'printf "\033[31m  ✘ Stopped at line %s (%s)\033[0m\n" "$LINENO" "$BASH_COMMAND" >&2' ERR
yes_no() { local r; read -r -p "  $1 [y/N]: " r </dev/tty; [[ "$r" == [yY]* ]]; }
hex64() { [[ "$1" =~ ^(0x)?[0-9a-fA-F]{64}$ ]]; }
strip0x() { echo "${1#0x}" | tr 'A-F' 'a-f'; }

# No API key or custom RPC is needed: the node has free public Solana servers built in. A setting
# that its server rejects shows as "401 Unauthorized" on the signing page. Ask through the node, the
# way the page does, and switch such settings off.
bad_solana_setting() {  # bad_solana_setting PORT: true if the page's lookups are rejected (says what to do)
  local code
  code="$(curl -s -m 25 -o /dev/null -w '%{http_code}' -X POST "http://localhost:$1/staking/rpc" \
    -H 'Content-Type: application/json' -d '{"jsonrpc":"2.0","id":1,"method":"getLatestBlockhash"}' 2>/dev/null || true)"
  [[ "$code" == 401 || "$code" == 403 ]] || return 1
  if grep -qE '^(HELIUS_API_KEY|SOLANA_RPC|VALIDATOR_SOLANA_RPCS)=.' "$NODE_DIR/.env"; then
    sed -i -E 's/^(HELIUS_API_KEY|SOLANA_RPC|VALIDATOR_SOLANA_RPCS)=./# rejected, not used: &/' "$NODE_DIR/.env"
    warn "A Solana key or address in the node's settings is rejected, so it was switched off (none is needed)."
  else
    warn "The running node still uses a Solana setting that is rejected."
  fi
  echo "  Restart the node to apply it: Ctrl+C in its byobu window, then ~/start-mainnet.sh. Once it says Synced, run this again."
}

# ----------------------------------------------------------------------------- status
# Read-only. Mainnet nodes refuse user calls sent to them directly, so seats are asked of the
# network's gateway (the Demos team's address for validator commands).
GATEWAY="https://omnipoint.demos.network/rpc"
rpc_call() {  # rpc_call URL MESSAGE: prints the reply's JSON
  curl -s -m 8 -X POST "$1" -H 'Content-Type: application/json' \
    -d "{\"method\":\"nodeCall\",\"params\":[{\"message\":\"$2\",\"data\":{},\"muid\":\"s\"}]}" 2>/dev/null || true
}
height_of() {
  rpc_call "$1" getLastBlockNumber | python3 -c 'import json,sys
d=json.load(sys.stdin)
if d.get("result")==200 and type(d.get("response")) is int: print(d["response"])' 2>/dev/null || true
}
network_height() {  # the highest block any peer reports
  local u best=0 h
  while read -r u; do
    h=$(height_of "$u"); [[ -n "$h" ]] && (( h > best )) && best=$h
    h=$(rpc_call "$u" getPeerlist | python3 -c 'import json,sys
b=[(p.get("sync") or {}).get("block") for p in json.load(sys.stdin)["response"]]
print(max([x for x in b if type(x) is int], default=0))' 2>/dev/null || true)
    [[ -n "$h" ]] && (( h > best )) && best=$h
  done < <(python3 -c 'import json,sys
for v in json.load(open(sys.argv[1])).values():
    u=v.get("url") if isinstance(v,dict) else v
    if str(u).startswith("http"): print(u)' "$NODE_DIR/demos_peerlist.json" 2>/dev/null || true)
  (( best > 0 )) && echo "$best"
  return 0
}
gateway_call() {  # gateway_call MESSAGE KEY VALUE: prints the reply's JSON
  curl -s -m 15 -X POST "$GATEWAY" -H 'Content-Type: application/json' \
    -d "{\"method\":\"nodeCall\",\"params\":[{\"message\":\"$1\",\"data\":{\"$2\":\"$3\"},\"muid\":\"s\"}]}" 2>/dev/null || true
}
tunnel_command() {  # tunnel_command PORT: ready to paste on the user's own computer
  local host
  host=$(sed -n 's|^EXPOSED_URL=https\{0,1\}://\([^:/]*\).*|\1|p' "$NODE_DIR/.env" 2>/dev/null | tail -n1)
  echo "ssh -N -L $1:127.0.0.1:$1 $(id -un)@${host:-YOUR-SERVER-IP}"
}
seat_status() {  # seat_status ADDRESS: prints none, active, leaving, exited, or nothing if unknown
  gateway_call getValidatorInfo address "$1" | python3 -c 'import json,sys
r=json.load(sys.stdin)
if r.get("result")==200:
    v=r["response"]
    print("none" if v is None else {"2":"active","3":"leaving","0":"exited"}.get(str(v.get("status")),""))' 2>/dev/null || true
}
show_status() {
  local port url mine net behind pct address seat names
  [[ -f "$NODE_DIR/.env" ]] || die "No node at $NODE_DIR."
  port=$(sed -n 's/^EXPOSED_URL=.*:\([0-9]*\)[^0-9]*$/\1/p' "$NODE_DIR/.env" | tail -n1)
  [[ "$port" == 5455* ]] || die "This node isn't on beta mainnet yet (move it with: demos-mainnet ~/mainnet.conf)."
  url="http://localhost:$port"
  names=$(docker ps --format '{{.Names}}' 2>/dev/null || true)
  if ! grep -qx "demos-node_$port" <<< "$names"; then
    warn "The node isn't running. Start it in byobu:  ~/start-mainnet.sh"
    if grep -qE '^COMPOSE_PROFILES=.*monitoring' "$NODE_DIR/.env" && ! grep -qE '^GRAFANA_ADMIN_PASSWORD=.+' "$NODE_DIR/.env"; then
      warn "It will fail on the monitoring dashboard's missing password. Switch the dashboard off first:"
      echo "      sed -i 's/^COMPOSE_PROFILES=.*/COMPOSE_PROFILES=/' ~/node/.env"
    fi
    return 0
  fi
  mine=$(height_of "$url")
  [[ -n "$mine" ]] || { warn "The node is running but not answering yet. If this lasts, look at: docker logs -f demos-node_$port"; return 0; }
  net=$(network_height)
  [[ -n "$net" ]] || { echo "  Your block: $mine"; warn "Couldn't reach a peer to compare with. Try again shortly."; return 0; }
  behind=$(( net - mine ))
  if (( behind > 5 )); then
    pct=$(( mine * 100 / net ))
    echo "  Syncing: block $mine of $net ($pct%, $behind to go)"
    return 0
  fi
  ok "Synced (block $mine)"
  address=$(curl -s -m 8 "$url/publickey" 2>/dev/null | tr -d '"[:space:]' || true)
  [[ "$address" =~ ^0x[0-9a-fA-F]{64}$ ]] || { warn "Couldn't read this node's address, so the validator seat wasn't checked."; return 0; }
  echo "  Node address: $address"
  seat=$(seat_status "$address")
  case "$seat" in
    active) ok "Validating: this node holds a validator seat" ;;
    leaving) warn "Leaving: unstake requested, still holding its seat" ;;
    none|exited) echo "  Not a validator yet. To take a seat:  demos-mainnet stake" ;;
    *) warn "Couldn't check the validator seat." ;;
  esac
}
brief_status() {  # one word for the launcher and monitor: NA DOWN SYNCING SYNCED READY VALIDATING LEAVING
  local port url mine net address
  port=$(sed -n 's/^EXPOSED_URL=.*:\([0-9]*\)[^0-9]*$/\1/p' "$NODE_DIR/.env" 2>/dev/null | tail -n1)
  [[ "$port" == 5455* ]] || { echo NA; return 0; }
  url="http://localhost:$port"
  mine=$(height_of "$url")
  [[ -n "$mine" ]] || { echo DOWN; return 0; }
  net=$(network_height)
  [[ -n "$net" ]] && (( net - mine <= 5 )) || { echo SYNCING; return 0; }
  address=$(curl -s -m 8 "$url/publickey" 2>/dev/null | tr -d '"[:space:]' || true)
  case "$(seat_status "$address")" in
    none|exited) echo READY ;;
    active) echo VALIDATING ;;
    leaving) echo LEAVING ;;
    *) echo SYNCED ;;
  esac
}
eligible_nfts() {  # eligible_nfts WALLET: one approved NFT mint per line, from the wallet's holdings
  python3 - "$1" "$NODE_DIR/src/features/staking/nft-allowlist.json" <<'PY'
import json, os, sys, urllib.request
owner, listfile = sys.argv[1], sys.argv[2]
allowed = set(json.load(open(listfile))["mints"])
urls = ["https://api.mainnet-beta.solana.com", "https://api.mainnet.solana.com",
        "https://solana-mainnet.gateway.tatum.io", "https://solana-rpc.publicnode.com"]   # the node's own free list
def accounts(program):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "getTokenAccountsByOwner",
                       "params": [owner, {"programId": program}, {"encoding": "jsonParsed"}]}).encode()
    for url in urls:
        try:
            req = urllib.request.Request(url, data=body, headers={"Content-Type": "application/json", "User-Agent": "demos-mainnet"})
            with urllib.request.urlopen(req, timeout=20) as r:
                return json.load(r)["result"]["value"]
        except Exception:
            continue
    print("Couldn't read the wallet from Solana (wrong address, or the servers are busy).", file=sys.stderr)
    sys.exit(1)
held = set()
for program in ("TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA", "TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb"):
    for a in accounts(program):
        info = a["account"]["data"]["parsed"]["info"]
        if info["tokenAmount"]["amount"] == "1" and info["tokenAmount"]["decimals"] == 0:
            held.add(info["mint"])
for mint in sorted(held & allowed):
    print(mint)
PY
}
seat_of_mint() {  # seat_of_mint MINT: the address holding a seat with it, "free", or nothing if unknown
  gateway_call getValidatorByMint mint "$1" | python3 -c 'import json,sys
r=json.load(sys.stdin)
if r.get("result")==200:
    v=r["response"]
    if v is None: print("free")
    elif v.get("address"): print(v["address"])' 2>/dev/null || true
}
pick_nft() {
  local port wallet found mint seat mine="" n=0 pick
  local mints=()
  [[ -f "$NODE_DIR/src/features/staking/nft-allowlist.json" ]] || die "This node has no approved NFT list: move it to beta mainnet first."
  port=$(sed -n 's/^EXPOSED_URL=.*:\([0-9]*\)[^0-9]*$/\1/p' "$NODE_DIR/.env" | tail -n1)
  if [[ "$(brief_status)" == VALIDATING ]]; then ok "This node already holds a validator seat: nothing to do."; return 0; fi
  if bad_solana_setting "$port"; then return 0; fi
  echo "  Enter the PUBLIC address of the Solana wallet holding your node NFT."
  echo "  Never type a seed phrase or private key here: nothing on this server needs it."
  read -r -p "  Wallet address: " wallet </dev/tty || return 0
  wallet="${wallet//[[:space:]]/}"
  [[ -n "$wallet" ]] || return 0
  [[ "$wallet" =~ ^[1-9A-HJ-NP-Za-km-z]{32,44}$ ]] || die "That isn't a wallet address (32 to 44 letters and numbers). If you pasted a private key, don't use it here."
  echo "  Looking up the wallet..."
  found=$(eligible_nfts "$wallet") || die "Lookup failed. Try again."
  if [[ -z "$found" ]]; then warn "No approved node NFT in that wallet."; return 0; fi
  mine=$(curl -s -m 8 "http://localhost:$port/publickey" 2>/dev/null | tr -d '"[:space:]' || true)
  echo
  echo "  Approved node NFTs in this wallet (each one backs one node):"
  while read -r mint; do
    n=$((n + 1)); mints+=("$mint")
    seat=$(seat_of_mint "$mint")
    case "$seat" in
      free) seat="available" ;;
      "") seat="seat not checked" ;;
      *) if [[ "$seat" == "$mine" ]]; then seat="already backs THIS node"
         else seat="IN USE by node ${seat:0:12}...: staking it here removes that node"; fi ;;
    esac
    echo "    $n) $mint   ($seat)"
  done <<< "$found"
  read -r -p "  Which one for this node? (number, Enter to stop): " pick </dev/tty || return 0
  [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= n )) || return 0
  mint="${mints[$((pick - 1))]}"
  ok "Chosen: $mint"
  stake_steps "$port" "$mint"
}
stake_steps() {  # stake_steps PORT MINT: show the signing page, take the pasted result, stake
  local port="$1" pasted sig yes state code
  state=$(brief_status)
  if [[ "$state" != READY ]]; then
    warn "Not ready to stake yet ($state). Run  demos-mainnet status , and this again once it's synced."
    return 0
  fi
  code=$(curl -s -m 30 -o /dev/null -w '%{http_code}' "http://localhost:$port/staking" || true)
  [[ "$code" == 200 ]] || { warn "The signing page isn't available. Run  demos-mainnet sign-page  to see why."; return 0; }
  printf '\n  1. On your own computer, in a new window, paste this and leave it running:\n\n'
  echo "         $(tunnel_command "$port")"
  printf '\n  2. Open  http://localhost:%s/staking , connect your wallet, choose\n' "$port"
  echo "         $2"
  echo "     and press Sign proof."
  printf '\n  3. Press "Copy command" on that page. Then copy this command and paste into your VPS,\n'
  echo "     right here at the line below, and press Enter."
  echo "     (The signature on its own works too. Enter alone stops here.)"
  read -r -p "  Paste: " pasted </dev/tty || return 0
  [[ -n "$pasted" ]] || return 0
  sig=$(grep -oE '[1-9A-HJ-NP-Za-km-z]+' <<< "$pasted" | awk 'length>=80 && length<=90' | head -n1 || true)
  [[ -n "$sig" ]] || die "No signature found in what you pasted. Copy it from the page again, then run  demos-mainnet stake"
  echo
  warn "Staking makes this a live validator. Keep this server online: an offline one can stall the network."
  read -r -p "  Type STAKE to continue: " yes </dev/tty || return 0
  [[ "$yes" == STAKE ]] || { echo "  Stopped. Nothing was staked."; return 0; }
  if docker exec "demos-node_$port" bun run validator:stake --nft-proof "$sig" --rpc "$GATEWAY"; then
    confirm_seat "$port"
  else
    warn "The stake command reported a problem (see above)."
    sleep 10
    show_status
    echo "  If a Tx Hash is shown above, the stake was sent: don't stake again. Wait a few minutes and run  demos-mainnet status"
  fi
}
confirm_seat() {  # confirm_seat PORT: wait for the seat to appear on the network
  local address seat="" i
  address=$(curl -s -m 8 "http://localhost:$1/publickey" 2>/dev/null | tr -d '"[:space:]' || true)
  # The team's stake command waits 20s, about one block, so its "timed out" can come before the stake lands
  echo "  Waiting for the seat to appear (up to 2 minutes). A \"timed out\" message above doesn't mean it failed."
  if [[ "$address" =~ ^0x[0-9a-fA-F]{64}$ ]]; then
    for i in {1..12}; do
      seat=$(seat_status "$address")
      [[ "$seat" == active ]] && break
      sleep 10
    done
  fi
  if [[ "$seat" == active ]]; then
    ok "Stake confirmed: this node is validating. Nothing more to do."
  else
    warn "The seat isn't showing yet. Don't stake again yet: wait a few minutes, then run  demos-mainnet status"
    echo "  (Only if it said \"reported failed on-chain\" above did the stake not go through.)"
  fi
}
# ----------------------------------------------------------------------------- update-node
# The team-update: after our checks and the password, the Demos team's own `./run update` builds,
# waits for a safe moment, restarts, checks that the node signs blocks and goes back if it doesn't.
running_commit() {  # running_commit PORT: the commit the running node was built from, or nothing
  rpc_call "http://localhost:$1" getNetworkInfo | python3 -c 'import json,re,sys
c=str(json.load(sys.stdin)["response"]["nodeVersion"]["commit"])
if re.fullmatch("[0-9a-f]{40}", c): print(c)' 2>/dev/null || true
}
compose_data_part() {  # compose_data_part COMMIT: the database service and the volumes of the Docker settings
  git show "$1:docker-compose.yml" | awk '
    /^[^ #]/ { top = $1 }
    /^  [^ #]/ { svc = $1 }
    /^[[:space:]]*(#|$)/ { next }
    (top == "volumes:") || (top == "services:" && svc == "postgres:")'
}
update_node() {
  local port running target answer
  [[ -d "$NODE_DIR/.git" && -f "$NODE_DIR/.env" ]] || die "No node at $NODE_DIR."
  port=$(sed -n 's/^EXPOSED_URL=.*:\([0-9]*\)[^0-9]*$/\1/p' "$NODE_DIR/.env" | tail -n1)
  [[ "$port" == 5455* ]] || die "This is for beta mainnet nodes."
  cd "$NODE_DIR"
  grep -qx "demos-node_$port" <<< "$(docker ps --format '{{.Names}}')" \
    || die "The node isn't running. Start it (~/start-mainnet.sh), wait until it's synced, then update."
  if grep -qE '^IMAGE_(NAME|TAG)=.' .env; then die "This node runs a released image: follow the Demos team's steps for it."; fi
  [[ "$(git branch --show-current)" == mainbeta ]] || die "This only handles nodes that follow the mainbeta branch."
  [[ -z "$(git status --porcelain --untracked-files=no)" ]] || die "Files in ~/node were changed by hand (see: git -C ~/node status). Nothing was updated."
  flock -n "$NODE_DIR/run" true || die "Another update is already running on this server. Let it finish."
  [[ "$(git rev-parse --abbrev-ref '@{upstream}' 2>/dev/null)" == origin/mainbeta ]] || die "This node's branch doesn't follow origin/mainbeta."
  running=$(running_commit "$port")
  [[ -n "$running" ]] || die "Couldn't read which version the node is running. Try again in a few minutes."
  git fetch -q origin mainbeta || die "Couldn't reach the node repository."
  target=$(git rev-parse origin/mainbeta)
  if [[ "$running" == "$target" ]]; then ok "The node already runs the newest code (${target:0:7})."; return 0; fi
  git merge-base --is-ancestor "$running" "$target" 2>/dev/null && git merge-base --is-ancestor HEAD "$target" \
    || die "This node's code isn't simply behind mainbeta. Ask the Demos team before updating."
  if ! git diff --quiet "$running" "$target" -- src/migrations data/genesis.json \
     || [[ "$(compose_data_part "$running")" != "$(compose_data_part "$target")" ]]; then
    die "This update changes the database or network files, so it needs extra steps. Follow the Demos team's notes. Nothing was changed."
  fi
  info "Node Update (from DEMOS Team): ${running:0:7} -> ${target:0:7}"
  git log --no-merges --format='    %s' "$running..$target" | head -n 15
  echo
  read -r -p "  Has the Demos team told validators to update? Update this node now? [y/N]: " answer </dev/tty || answer=""
  [[ "$answer" == [yY]* ]] || { echo "  Nothing was changed."; exit 3; }
  # asked every time, also where sudo needs no password: an open session or a copied key isn't enough
  echo "  To go ahead, enter the password of $(id -un), this server's node user (nothing shows as you type)."
  su "$(id -un)" -c true </dev/tty || { warn "That password wasn't accepted. Nothing was changed."; exit 3; }

  git merge -q --ff-only "$target"
  [[ -x scripts/update-node ]] || die "The team's update script isn't in this version. Nothing was restarted; ask the Demos team."
  info "Running the Demos team's update: ./run update --port $port"
  echo "  It can take an hour: the build, then a wait for a safe moment. The node keeps running until then."
  exec ./run update --port "$port"
}
# ----------------------------------------------------------------------------- shutdown
shutdown_node() {
  local port answer
  [[ -d "$NODE_DIR" && -f "$NODE_DIR/.env" ]] || die "No node at $NODE_DIR."
  port=$(sed -n 's/^EXPOSED_URL=.*:\([0-9]*\)[^0-9]*$/\1/p' "$NODE_DIR/.env" | tail -n1)
  [[ "$port" == 5455* ]] || die "This is for beta mainnet nodes."
  cd "$NODE_DIR"
  if ! grep -qx "demos-node_$port" <<< "$(docker ps --format '{{.Names}}')"; then ok "The node is already stopped."; return 0; fi
  flock -n "$NODE_DIR/run" true || die "An update is running on this server. Let it finish first."
  warn "This takes your node offline. It stops signing blocks until you start it again,"
  echo "  and an offline validator counts against the network."
  read -r -p "  Shut down the node on $(hostname)? [y/N]: " answer </dev/tty || answer=""
  [[ "$answer" == [yY]* ]] || { echo "  Nothing was changed."; exit 3; }
  echo "  Enter the password of $(id -un), this server's node user (nothing shows as you type)."
  su "$(id -un)" -c true </dev/tty || { warn "That password wasn't accepted. The node is still running."; exit 3; }
  ./run --docker --port "$port" stop || die "The stop command failed. Check with:  demos-mainnet status"
  if grep -qx "demos-node_$port" <<< "$(docker ps --format '{{.Names}}')"; then die "The node is still running. Check with:  demos-mainnet status"; fi
  ok "The node is stopped. To start it again: launcher option 11, or ~/start-mainnet.sh -d"
  echo "  It stays stopped, also after a reboot (give it a minute before rebooting)."
}
startup_node() {
  local port answer i
  [[ -d "$NODE_DIR" && -f "$NODE_DIR/.env" ]] || die "No node at $NODE_DIR."
  port=$(sed -n 's/^EXPOSED_URL=.*:\([0-9]*\)[^0-9]*$/\1/p' "$NODE_DIR/.env" | tail -n1)
  [[ "$port" == 5455* ]] || die "This is for beta mainnet nodes."
  cd "$NODE_DIR"
  if grep -qx "demos-node_$port" <<< "$(docker ps --format '{{.Names}}')"; then
    ok "The node is already running. To restart it, shut it down first, then start it."; return 0
  fi
  flock -n "$NODE_DIR/run" true || die "An update is running on this server. Let it finish first."
  echo "  Start it only if this node's key isn't running on another server."
  read -r -p "  Start the node on $(hostname)? [y/N]: " answer </dev/tty || answer=""
  [[ "$answer" == [yY]* ]] || { echo "  Nothing was changed."; exit 3; }
  echo "  Enter the password of $(id -un), this server's node user (nothing shows as you type)."
  su "$(id -un)" -c true </dev/tty || { warn "That password wasn't accepted. Nothing was changed."; exit 3; }
  ./run --docker --port "$port" -d </dev/null || die "The node didn't start (see above)."
  echo "  Started. Waiting for it to be ready (up to 5 minutes)..."
  for (( i = 0; i < 30; i++ )); do
    sleep 10
    if curl -s -m 8 "http://localhost:$port/health" 2>/dev/null | grep -qE '"ready": ?true'; then
      ok "The node is running and ready."
      echo "  Watch its log:  docker logs -f --tail 100 demos-node_$port"
      return 0
    fi
  done
  warn "It isn't ready yet. Check in a few minutes with:  demos-mainnet status"
  exit 1
}
if [[ "${1:-}" == commands ]]; then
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

DID THE SERVER REBOOT?
  sudo journalctl --list-boots | tail -5
                                 each time the server started, newest last
  sudo journalctl -u demos-autostart --since today | tail -15
                                 whether the node was started again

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
  exit 0
fi
if [[ "${1:-}" == startup ]]; then
  [[ $EUID -eq 0 ]] && die "Run this as the node user, not root."
  for c in curl docker; do command -v "$c" >/dev/null || die "$c is missing"; done
  startup_node
  exit 0
fi
if [[ "${1:-}" == shutdown ]]; then
  [[ $EUID -eq 0 ]] && die "Run this as the node user, not root."
  command -v docker >/dev/null || die "docker is missing"
  shutdown_node
  exit 0
fi
if [[ "${1:-}" == update-node ]]; then
  [[ $EUID -eq 0 ]] && die "Run this as the node user, not root."
  for c in curl python3 docker git; do command -v "$c" >/dev/null || die "$c is missing"; done
  update_node
  exit 0
fi
if [[ "${1:-}" == stake ]]; then
  [[ $EUID -eq 0 ]] && die "Run this as the node user, not root."
  for c in curl python3 docker; do command -v "$c" >/dev/null || die "$c is missing"; done
  pick_nft
  exit 0
fi
sign_page() {
  local port names code
  port=$(sed -n 's/^EXPOSED_URL=.*:\([0-9]*\)[^0-9]*$/\1/p' "$NODE_DIR/.env" 2>/dev/null | tail -n1)
  [[ "$port" == 5455* ]] || die "This node isn't on beta mainnet yet."
  names=$(docker ps --format '{{.Names}}' 2>/dev/null || true)
  grep -qx "demos-node_$port" <<< "$names" || die "The node isn't running. Start it first:  ~/start-mainnet.sh"
  code=$(curl -s -m 30 -o /dev/null -w '%{http_code}' "http://localhost:$port/staking" || true)
  case "$code" in
    200) if bad_solana_setting "$port"; then return 0; fi
         ok "The signing page is open. On your own computer, in a new window, leave this running:"
         echo "      $(tunnel_command "$port")"
         echo "  Then open  http://localhost:$port/staking  in your browser." ;;
    404) ok "This node already holds a validator seat, so there is nothing to sign." ;;
    403|503) warn "This node runs a version from before the signing page fix (or can't reach the gateway)."
         echo "  Update it with:  demos-mainnet update-node" ;;
    *) warn "The signing page didn't answer (code ${code:-none}). The node may still be starting." ;;
  esac
}
make_identity() {  # a new node key in ~/node/.demos_identity; mainnet won't create one itself
  local new="$NODE_DIR/.demos_identity.new"
  if (cd "$NODE_DIR" && umask 077 && bun -e 'import { Demos } from "@kynesyslabs/demosdk/websdk"; process.stdout.write(new Demos().newMnemonic())' > "$new" 2>/dev/null) \
     && [[ "$(wc -w < "$new")" -ge 12 ]]; then
    mv "$new" "$NODE_DIR/.demos_identity"
    return 0
  fi
  rm -f "$new"
  return 1
}
if [[ "${1:-}" == new-key ]]; then
  [[ $EUID -eq 0 ]] && die "Run this as the node user, not root."
  [[ -d "$NODE_DIR" ]] || die "No node at $NODE_DIR."
  [[ -e "$NODE_DIR/.demos_identity" ]] && die "This node already has a key (~/node/.demos_identity). Nothing was changed."
  make_identity || die "Couldn't create a key. Is the node installed completely?"
  ok "New node key saved in ~/node/.demos_identity. Back it up off this server, and never share it."
  exit 0
fi
if [[ "${1:-}" == sign-page ]]; then
  [[ $EUID -eq 0 ]] && die "Run this as the node user, not root."
  for c in curl docker; do command -v "$c" >/dev/null || die "$c is missing"; done
  sign_page
  exit 0
fi
if [[ "${1:-}" == status ]]; then
  [[ $EUID -eq 0 ]] && die "Run this as the node user, not root."
  for c in curl python3 docker; do command -v "$c" >/dev/null || die "$c is missing"; done
  if [[ "${2:-}" == --brief ]]; then brief_status; else show_status; fi
  exit 0
fi

# ----------------------------------------------------------------------------- arguments
CHECK_ONLY="no"; CONF=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --check) CHECK_ONLY="yes" ;;
    -*) die "Unknown option $1 (see demos-mainnet --help)" ;;
    *) [[ -z "$CONF" ]] || die "Give only one settings file"; CONF="$1" ;;
  esac
  shift
done
[[ -n "$CONF" ]] || die "Give the settings file: demos-mainnet ~/mainnet.conf (start from mainnet.conf.example)."
[[ $EUID -eq 0 ]] && die "Run this as the node user, not root (for example: su - demos, then demos-mainnet ...)."
[[ -d "$NODE_DIR/.git" ]] || die "No node at $NODE_DIR. Set the server up with demos-node-setup.sh first."
for c in git python3 sha256sum docker; do command -v "$c" >/dev/null || die "$c is missing"; done
docker info >/dev/null 2>&1 || die "This user can't use Docker. Log out and back in (docker group), or check 'sudo systemctl status docker'."

# ----------------------------------------------------------------------------- settings
KEYS="RELEASE_BRANCH RELEASE_TAG SIGNER_FINGERPRINTS NODE_PORT \
GENESIS_FILE_SHA256 SNAPSHOT_MANIFEST_SHA256 EXPECTED_GENESIS_HASH EXPECTED_GENESIS_BLOCK_HASH \
PEERLIST_FILE WHITELISTED_IPS IDENTITY_FILE HELIUS_API_KEY VALIDATOR_SOLANA_RPCS"
for k in $KEYS; do printf -v "$k" '%s' ""; done
[[ -f "$CONF" ]] || die "Settings file $CONF not found."
CONF_DIR="$(cd "$(dirname "$CONF")" && pwd)"
n=0
while IFS= read -r line || [[ -n "$line" ]]; do
  n=$((n + 1)); line="${line%$'\r'}"
  [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
  [[ "$line" =~ ^[[:space:]]*([A-Z0-9_]+)[[:space:]]*=(.*)$ ]] || die "$CONF line $n is not KEY=value: $line"
  key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
  [[ " $KEYS " == *" $key "* ]] || die "$CONF line $n: unknown setting $key"
  val="${val#"${val%%[![:space:]]*}"}"; val="${val%"${val##*[![:space:]]}"}"
  [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]] && val="${BASH_REMATCH[1]}"
  printf -v "$key" '%s' "$val"
done < "$CONF"
for k in PEERLIST_FILE IDENTITY_FILE; do   # relative paths are relative to the settings file
  v="${!k}"; v="${v/#\~/$HOME}"
  [[ -n "$v" && "$v" != /* ]] && v="$CONF_DIR/$v"
  printf -v "$k" '%s' "$v"
done
ok "Read $CONF"

RELEASE_BRANCH="${RELEASE_BRANCH:-}"; NODE_PORT="${NODE_PORT:-54550}"
[[ -n "$RELEASE_TAG" && -n "$RELEASE_BRANCH" ]] && die "Set RELEASE_BRANCH or RELEASE_TAG, not both."
[[ -n "$RELEASE_TAG$RELEASE_BRANCH" ]] || die "Set RELEASE_BRANCH (beta mainnet: mainbeta) or RELEASE_TAG in $CONF."
REF="${RELEASE_TAG:-$RELEASE_BRANCH}"
[[ "$REF" =~ ^[A-Za-z0-9._/-]+$ ]] || die "Release tag or branch has invalid characters: $REF"
[[ "$NODE_PORT" =~ ^[0-9]{4,5}$ ]] || die "NODE_PORT must be a port number (beta mainnet: 54550)."
OMNI_P=$((NODE_PORT + 1)); GOSSIP_P=$((9095 + NODE_PORT - 53550))
for k in GENESIS_FILE_SHA256 SNAPSHOT_MANIFEST_SHA256 EXPECTED_GENESIS_HASH; do
  hex64 "${!k}" || die "$k must be the 64 hex characters published by the Demos team."
done
if [[ -n "$EXPECTED_GENESIS_BLOCK_HASH" ]] && ! hex64 "$EXPECTED_GENESIS_BLOCK_HASH"; then
  die "EXPECTED_GENESIS_BLOCK_HASH has ${#EXPECTED_GENESIS_BLOCK_HASH} characters, not 64 (cut off?). Ask the team for the full value, or leave it empty: the node then checks only EXPECTED_GENESIS_HASH."
fi
[[ -s "$PEERLIST_FILE" ]] || die "Peer list $PEERLIST_FILE is missing or empty. Save the list from the Demos team there first."
python3 - "$PEERLIST_FILE" <<'PY' || die "$PEERLIST_FILE is not a valid peer list: a JSON object like {\"0x...pubkey\": \"http://host:54550\"}."
import json, re, sys
d = json.load(open(sys.argv[1]))
assert isinstance(d, dict) and d
for k, v in d.items():
    assert re.fullmatch(r"(0x)?[0-9a-fA-F]{64}", k) and re.match(r"https?://", str(v))
PY
[[ -z "$IDENTITY_FILE" || -s "$IDENTITY_FILE" ]] || die "Identity file $IDENTITY_FILE is missing or empty."
if [[ -n "$VALIDATOR_SOLANA_RPCS" ]]; then
  IFS=',' read -ra _rpcs <<< "${VALIDATOR_SOLANA_RPCS// /}"
  for r in "${_rpcs[@]}"; do [[ "$r" =~ ^https?://[^[:space:]]+$ ]] || die "VALIDATOR_SOLANA_RPCS entry is not a URL: $r"; done
fi

cd "$NODE_DIR"
OLD_URL="$(grep -E '^EXPOSED_URL=' .env 2>/dev/null | tail -n1 | cut -d= -f2- | sed 's/^"//; s/"$//')"
HOSTPART="$(sed -E 's#^(https?://[^:/]+).*#\1#' <<< "$OLD_URL")"
[[ "$HOSTPART" =~ ^https?://[^/]+$ && "$HOSTPART" != *localhost* && "$HOSTPART" != *127.0.0.1* ]] \
  || die "EXPOSED_URL in ~/node/.env must be your public address (e.g. http://123.456.789.10:53550); found '$OLD_URL'."
NEW_URL="$HOSTPART:$NODE_PORT"

# ----------------------------------------------------------------------------- an old network's data?
ON_MAINNET=no
cur="$(sed -n 's/^EXPECTED_GENESIS_HASH=//p' .env 2>/dev/null | tail -n1 | tr -d "\"' \r")"
[[ -n "$cur" && "$(strip0x "$cur")" == "$(strip0x "$EXPECTED_GENESIS_HASH")" ]] && ON_MAINNET=yes
VOLS="$(docker volume ls -q | grep -E '^demos_(pgdata|node_state)(_[0-9]+)?$' || true)"
NEW_FOLDER=no
if [[ "$ON_MAINNET" == no ]]; then
  # A Docker node on the same port uses the same volume names as beta mainnet
  if grep -qE "^demos_(pgdata|node_state)_$NODE_PORT\$" <<< "$VOLS"; then
    die "Docker already holds data of a node on port $NODE_PORT, which beta mainnet would reuse. Nothing was changed. Ask the Demos team before going on (don't delete it: it may hold your node key)."
  fi
  if [[ -n "$VOLS" ]] || compgen -G 'postgres_*/data_*' >/dev/null || compgen -G 'logs*' >/dev/null || [[ -e data/chain.db ]]; then
    NEW_FOLDER=yes
  fi
fi

# A Docker node can hold its key only inside Docker: find it, so the address stays the same
VOL_ID=""
if [[ "$NEW_FOLDER" == yes && -z "$IDENTITY_FILE" && "${DEMOS_NEW_KEY:-}" != yes ]]; then
  for v in $(grep '^demos_node_state' <<< "$VOLS" || true); do
    id="$(docker run --rm -v "$v:/state:ro" alpine sh -c '[ ! -f /state/.demos_identity ] || cat /state/.demos_identity')" \
      || die "Couldn't read the node key in Docker volume $v. Nothing was changed."
    id="$(xargs <<< "$id")"
    [[ -n "$id" ]] || continue
    [[ -z "$VOL_ID" || "$VOL_ID" == "$id" ]] || die "Docker holds two different node keys. Nothing was changed. Set IDENTITY_FILE in $CONF to the one to use."
    VOL_ID="$id"
  done
  if [[ -n "$VOL_ID" && -s .demos_identity && "$(xargs < .demos_identity)" != "$VOL_ID" ]]; then
    die "The node key in ~/node differs from the one Docker holds. Nothing was changed. Set IDENTITY_FILE in $CONF to the one to use."
  fi
fi

# ----------------------------------------------------------------------------- same identity?
# Keeping the identity: the key being carried over must give the old node's address, checked before
# anything is installed. The address is derived the way the node derives it; the key goes in on stdin.
DERIVE_JS='import { ucrypto, Hashing, uint8ArrayToHex } from "@kynesyslabs/demosdk/encryption"
const m = (await Bun.stdin.text()).trim()
await ucrypto.generateAllIdentities(new TextEncoder().encode(uint8ArrayToHex(Hashing.sha3_512(m)).slice(2)))
process.stdout.write("0x" + (await ucrypto.getIdentity("ed25519")).publicKey.toString("hex"))'
address_of_key() {  # reads a node key on stdin; prints its address, or nothing if it can't be worked out
  local key; key="$(cat)"
  if [[ -d "$NODE_DIR/node_modules" ]] && command -v bun >/dev/null; then
    (cd "$NODE_DIR" && timeout 120 bun -e "$DERIVE_JS" <<< "$key" 2>/dev/null) || true
  elif docker image inspect demos-node:local >/dev/null 2>&1; then
    timeout 120 docker run --rm -i --network none --entrypoint bun demos-node:local -e "$DERIVE_JS" <<< "$key" 2>/dev/null || true
  fi
}
old_address() {  # the old node's own record: what it answered while running, else its publickey_ file
  local a="${DEMOS_OLD_ADDRESS:-}" f
  if [[ -z "$a" ]]; then
    f="$(ls -t "$NODE_DIR"/publickey_ed25519_0x* "$NODE_DIR"/publickey_0x* 2>/dev/null | head -n1 || true)"
    a="${f##*_}"
  fi
  [[ "$a" =~ ^0x[0-9a-fA-F]{64}$ ]] && tr 'A-F' 'a-f' <<< "$a" || true
}
KEY_SRC=.demos_identity   # testnet nodes may run on .demos_identity_testnet instead
if [[ "$NEW_FOLDER" == yes && -z "$IDENTITY_FILE" && "${DEMOS_NEW_KEY:-}" != yes ]]; then
  [[ -n "$VOL_ID" || -s .demos_identity ]] || { [[ -s .demos_identity_testnet ]] && KEY_SRC=.demos_identity_testnet; }
  [[ -n "$VOL_ID" || -s "$KEY_SRC" ]] \
    || die "Can't find this node's key (~/node/.demos_identity), so its identity can't be kept. Nothing was changed. Copy the key the node uses to that file, then run this again."
  OLD_ADDR="$(old_address)"
  if [[ -n "$VOL_ID" ]]; then NEW_ADDR="$(address_of_key <<< "$VOL_ID")"; else NEW_ADDR="$(address_of_key < "$KEY_SRC")"; fi
  [[ "$NEW_ADDR" =~ ^0x[0-9a-f]{64}$ ]] || NEW_ADDR=""
  # Two key files: take the one that gives the address the old node actually ran with
  if [[ -n "$OLD_ADDR" && "$NEW_ADDR" != "$OLD_ADDR" && -s .demos_identity_testnet \
        && "$(address_of_key < .demos_identity_testnet)" == "$OLD_ADDR" ]]; then
    KEY_SRC=.demos_identity_testnet; VOL_ID=""; NEW_ADDR="$OLD_ADDR"
  fi
  [[ "$KEY_SRC" == .demos_identity ]] || ok "Your node ran on ~/node/$KEY_SRC: that is the key that moves over"
  if [[ -z "$OLD_ADDR" && "$KEY_SRC" == .demos_identity && -s .demos_identity_testnet ]] && ! cmp -s .demos_identity .demos_identity_testnet; then
    warn "There is a second key, ~/node/.demos_identity_testnet. If your node ran on that one, stop and copy it to ~/node/.demos_identity first."
  fi
  echo "  Old node's address:    ${OLD_ADDR:-not found}"
  echo "  Address after move:    ${NEW_ADDR:-could not be worked out}"
  if [[ -n "$OLD_ADDR" && -n "$NEW_ADDR" ]]; then
    [[ "$OLD_ADDR" == "$NEW_ADDR" ]] \
      || die "The addresses don't match, so this is not the key your node uses. Nothing was changed. Copy the right key to ~/node/.demos_identity, then run this again."
    ok "Identity verified: the node keeps its address"
  elif [[ "${DEMOS_UNVERIFIED_OK:-}" == yes ]]; then
    warn "The identity couldn't be verified. After the node starts, check its address is the one you expect."
  elif [[ "$CHECK_ONLY" == yes ]]; then
    warn "The identity can't be verified automatically. You'll be asked before anything is installed."
  else
    warn "The identity can't be verified automatically."
    [[ -t 0 ]] && yes_no "Is the key in ~/node/.demos_identity definitely this node's key? Move anyway?" \
      || die "Stopped. Nothing was changed."
  fi
fi

# ----------------------------------------------------------------------------- nothing may be running
running=""
ss -ltn 2>/dev/null | grep -qE '[:.]53550[[:space:]]' && running="the testnet node (port 53550)"
pgrep -u "$(id -u)" -f "bun.*src/index" >/dev/null 2>&1 && running="the testnet node"
docker ps --format '{{.Names}}' | grep -qx "demos-node_$NODE_PORT" && running="the mainnet node (demos-node_$NODE_PORT)"
[[ "$ON_MAINNET" == no && -n "$(docker ps -q --filter "label=com.docker.compose.project.working_dir=$NODE_DIR")" ]] \
  && running="the old node's Docker containers (stop them with: cd ~/node && ./run --docker down)"
if [[ -n "$running" && "$CHECK_ONLY" != yes ]]; then
  die "$running is running. Stop it first (Ctrl+C once in its byobu window, and wait), then run this again."
fi

echo
echo "  Release:     ${RELEASE_BRANCH:+branch $RELEASE_BRANCH}${RELEASE_TAG:+tag $RELEASE_TAG (signature checked)}"
echo "  Node:        Docker, ./run --docker --port $NODE_PORT  (peer ports $NODE_PORT, $OMNI_P, $GOSSIP_P)"
echo "  EXPOSED_URL: $NEW_URL"
echo "  Identity:    ${IDENTITY_FILE:-keep current}    Peers: $(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$PEERLIST_FILE")"
[[ "$NEW_FOLDER" == yes ]] && echo "  Old node:    kept aside untouched; mainbeta is installed fresh in ~/node with the same node key"
[[ "$CHECK_ONLY" == yes ]] && echo "  (--check: nothing on this server is changed)"
if [[ "$CHECK_ONLY" != yes && -t 0 ]]; then
  yes_no "Switch this node to beta mainnet now?" || { echo "  Cancelled."; exit 0; }
fi

# ----------------------------------------------------------------------------- 1. backup
if [[ "$CHECK_ONLY" != yes ]]; then
  info "1/7  Backing up settings and identity"
  FROM="$(git branch --show-current)"; FROM="${FROM:-$(git rev-parse --short HEAD)}"
  BACKUP="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)-before-mainnet"
  mkdir -p "$BACKUP"; chmod 700 "$BACKUP_ROOT" "$BACKUP"
  shopt -s nullglob dotglob
  for f in .env demos_peerlist.json .demos_identity* "$HOME/.demos-monitor.env"; do [[ -e "$f" ]] && cp -p "$f" "$BACKUP/"; done
  shopt -u nullglob dotglob
  # A later run must not forget where an earlier move kept the old node (rollback needs it)
  prev="$(cut -d' ' -f2- "$LAST_FILE" 2>/dev/null || true)"
  [[ "$NEW_FOLDER" == yes || ( -n "$prev" && -f "$prev/old-folder" ) ]] || echo "$FROM $BACKUP" > "$LAST_FILE"
  ok "Saved to $BACKUP (undo later with: demos-switch rollback)"
fi

# ----------------------------------------------------------------------------- 2. code
info "2/7  Getting the release ($REF)"
NEWDIR=""; OLD_ENV=".env"
if [[ "$NEW_FOLDER" == yes && "$CHECK_ONLY" != yes ]]; then
  ORIGIN="$(git remote get-url origin)"
  NEWDIR="$(mktemp -d "$HOME/node.new.XXXXXX")"
  trap 'if [[ -n "$NEWDIR" ]]; then rm -rf "$NEWDIR"; fi' EXIT
  git clone -q "$ORIGIN" "$NEWDIR" || die "Couldn't download a fresh copy of the node. Nothing was changed."
  chmod --reference="$NODE_DIR" "$NEWDIR"
  cd "$NEWDIR"
fi
git fetch -q --tags --force origin
if [[ -n "$RELEASE_TAG" ]]; then
  git fetch -q origin stabilisation
  git rev-parse -q --verify "refs/tags/$RELEASE_TAG" >/dev/null || die "Tag $RELEASE_TAG doesn't exist in the repository."
  SIGNERS="$(git rev-parse --absolute-git-dir)/demos-allowed-signers"
  git show origin/stabilisation:.github/allowed_signers > "$SIGNERS"
  git config gpg.ssh.allowedSignersFile "$SIGNERS"
  vout="$(git verify-tag "$RELEASE_TAG" 2>&1)" || die "Tag $RELEASE_TAG has no valid release signature:
$vout"
  fp="$(grep -oE 'SHA256:[A-Za-z0-9+/=]+' <<< "$vout" | head -n1)"
  ok "Signed: $(grep -m1 'Good' <<< "$vout")"
  if [[ -n "$SIGNER_FINGERPRINTS" ]]; then
    [[ ",${SIGNER_FINGERPRINTS// /}," == *",$fp,"* ]] || die "Signed with $fp, not one of the announced fingerprints ($SIGNER_FINGERPRINTS). Don't run it; ask the Demos team."
    ok "Signer fingerprint matches the announcement"
  fi
else
  git show-ref --verify --quiet "refs/remotes/origin/$RELEASE_BRANCH" || die "Branch $RELEASE_BRANCH doesn't exist. Check the announcement."
fi
if [[ "$CHECK_ONLY" != yes ]]; then
  git reset -q --hard
  if [[ -n "$RELEASE_TAG" ]]; then git checkout -q --detach "$RELEASE_TAG"; else git checkout -q -B "$RELEASE_BRANCH" "origin/$RELEASE_BRANCH"; fi
  ok "Now on $REF ($(git rev-parse --short HEAD)): $(git log -1 --format='%s' | cut -c1-70)"
  SRC="."
else
  SRC="$(mktemp -d)"; trap 'rm -rf "$SRC"' EXIT
  T="${RELEASE_TAG:-origin/$RELEASE_BRANCH}"
  mkdir -p "$SRC/data/snapshot" "$SRC/docs/mainnet"
  git show "$T:data/genesis.json" > "$SRC/data/genesis.json" 2>/dev/null || die "$REF has no data/genesis.json"
  git show "$T:data/snapshot/manifest.json" > "$SRC/data/snapshot/manifest.json" 2>/dev/null || die "$REF has no data/snapshot/manifest.json"
  git show "$T:docs/mainnet/parameters.env" > "$SRC/docs/mainnet/parameters.env" 2>/dev/null || true
fi

# ----------------------------------------------------------------------------- 3. genesis
info "3/7  Genesis files (in the release, data/genesis.json and data/snapshot/)"
got="$(sha256sum "$SRC/data/genesis.json" | cut -d' ' -f1)"
[[ "$got" == "$(strip0x "$GENESIS_FILE_SHA256")" ]] || die "data/genesis.json sha256 is $got, not the published $GENESIS_FILE_SHA256. Don't start the node; ask the Demos team."
ok "genesis.json matches the published sha256"
got="$(sha256sum "$SRC/data/snapshot/manifest.json" | cut -d' ' -f1)"
[[ "$got" == "$(strip0x "$SNAPSHOT_MANIFEST_SHA256")" ]] || die "Snapshot manifest sha256 is $got, not the published $SNAPSHOT_MANIFEST_SHA256. Don't start the node; ask the Demos team."
ok "Snapshot manifest matches the published sha256"
[[ -f "$SRC/docs/mainnet/parameters.env" ]] || die "$REF has no docs/mainnet/parameters.env (the mainnet parameter sheet)."

if [[ "$CHECK_ONLY" == yes ]]; then
  echo; ok "Check finished: the release and genesis files match the published values. Run without --check to switch."
  exit 0
fi

# The fresh copy is complete and checked: keep the old folder aside and put the new one in place
if [[ -n "$NEWDIR" ]]; then
  [[ -f "$NEWDIR/.env.example" ]] || die "$REF has no .env.example. Nothing was changed."
  if [[ -z "$IDENTITY_FILE" ]]; then
    if [[ -n "$VOL_ID" ]]; then
      (umask 077; printf '%s\n' "$VOL_ID" > "$NEWDIR/.demos_identity")
    elif [[ -s "$NODE_DIR/$KEY_SRC" ]] || (cd "$NODE_DIR" && make_identity); then
      install -m 600 "$NODE_DIR/$KEY_SRC" "$NEWDIR/.demos_identity"
    fi
  fi
  OLDDIR="$HOME/node-before-mainnet-$(date +%Y%m%d-%H%M%S)"
  cd "$HOME"
  mv "$NODE_DIR" "$OLDDIR"
  mv "$NEWDIR" "$NODE_DIR" || { mv "$OLDDIR" "$NODE_DIR"; die "Couldn't put the new folder in place. The old node is back as it was."; }
  NEWDIR=""
  echo "$OLDDIR" > "$BACKUP/old-folder"
  echo "$FROM $BACKUP" > "$LAST_FILE"
  cd "$NODE_DIR"
  OLD_ENV="$OLDDIR/.env"
  IDENTITY_FILE="${IDENTITY_FILE/#"$NODE_DIR/"/"$OLDDIR/"}"
  PEERLIST_FILE="${PEERLIST_FILE/#"$NODE_DIR/"/"$OLDDIR/"}"
  ok "Fresh copy is in ~/node; the old node is kept in $OLDDIR"
fi

# ----------------------------------------------------------------------------- 4. .env
info "4/7  Mainnet settings in .env"
set_env() {
  if grep -qE "^[#[:space:]]*$1=" .env; then
    awk -v k="$1" -v v="$2" '$0 ~ "^[#[:space:]]*" k "=" { if (!done) { print k "=" v; done=1 }; next } { print }' .env > .env.tmp && mv .env.tmp .env
  else
    echo "$1=$2" >> .env
  fi
}
unset_env() { grep -vE "^$1=" .env > .env.tmp || true; mv .env.tmp .env; }
# A real .env built from this release's own template, so no testnet-only values stay behind.
# The testnet .env is in the backup (demos-switch rollback restores it); your own keys move over.
if [[ -f .env.example ]]; then
  CARRY=()
  for k in GITHUB_TOKEN ETHERSCAN_API_KEY WHITELISTED_IPS WHITELISTED_KEYS \
           TWITTER_USERNAME TWITTER_PASSWORD TWITTER_EMAIL DISCORD_API_URL \
           DISCORD_BOT_TOKEN GITHUB_CLIENT_ID GITHUB_CLIENT_SECRET HUMAN_PASSPORT_API_KEY HUMAN_PASSPORT_SCORER_ID; do
    v="$( [[ -f "$OLD_ENV" ]] && sed -n "s/^$k=//p" "$OLD_ENV" | tail -n1 || true)"
    [[ -n "$v" ]] && CARRY+=("$k=$v")
  done
  cp .env.example .env
  [[ -n "$(tail -c1 .env)" ]] && echo >> .env
  for kv in "${CARRY[@]}"; do set_env "${kv%%=*}" "${kv#*=}"; done
  kept=""; for kv in "${CARRY[@]}"; do kept="$kept ${kv%%=*}"; done
  ok "New .env from this release's .env.example${kept:+ (your keys kept:$kept)}"
else
  warn "This release has no .env.example: updating the existing .env instead"
fi
while IFS= read -r line; do   # the release's must-match chain parameters (PROD=true and friends)
  [[ "$line" =~ ^([A-Z0-9_]+)=(.*)$ ]] && set_env "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
done < docs/mainnet/parameters.env
set_env PROD true
set_env EXPOSED_URL "$NEW_URL"
set_env EXPECTED_GENESIS_HASH "$(strip0x "$EXPECTED_GENESIS_HASH")"
if [[ -n "$EXPECTED_GENESIS_BLOCK_HASH" ]]; then set_env EXPECTED_GENESIS_BLOCK_HASH "$(strip0x "$EXPECTED_GENESIS_BLOCK_HASH")"
else unset_env EXPECTED_GENESIS_BLOCK_HASH; fi
# The genesis files ship in the release (data/), checked above, and are built into the Docker
# image. A path on this server would stop the Docker node; the relative path names the same
# verified file both on the host (node-doctor) and inside the container (/app/data/genesis.json).
set_env DEMOS_GENESIS_FILE data/genesis.json
unset_env DEMOS_SNAPSHOT_DIR; unset_env SUDO_PUBKEY
set_env COMPOSE_PROFILES ""    # no monitoring or notary containers on a mainnet validator (INSTALL.md)
set_env TLSNOTARY_ENABLED false
set_env TLSNOTARY_BIND 127.0.0.1
[[ -n "$WHITELISTED_IPS" ]] && set_env WHITELISTED_IPS "$WHITELISTED_IPS"   # no API keys or custom RPCs: the node has public ones built in
chmod 600 .env
for f in .env.local .env.production .env.development; do
  [[ -e "$f" ]] && { mv "$f" "$BACKUP/"; warn "Moved $f to the backup (it would override .env)"; }
done
ok "PROD=true, EXPOSED_URL=$NEW_URL, genesis hash pinned, chain parameters set"

# ----------------------------------------------------------------------------- 5. identity + peers
info "5/7  Identity and peer list"
if [[ -n "$IDENTITY_FILE" ]]; then
  shopt -s nullglob dotglob
  for f in .demos_identity*; do mv "$f" "$BACKUP/"; done
  shopt -u nullglob dotglob
  install -m 600 "$IDENTITY_FILE" .demos_identity
  ok "Identity installed as ~/node/.demos_identity (old one kept in the backup)"
  warn "Delete the copy at $IDENTITY_FILE once the node runs (keep your encrypted backup elsewhere)."
elif [[ -s .demos_identity ]]; then
  chmod 600 .demos_identity
  ok "Keeping the current identity (readable by you only)"
elif make_identity; then
  ok "New node key created in ~/node/.demos_identity: back it up off this server"
else
  warn "Couldn't create a node key. Before the first start, run:  demos-mainnet new-key"
fi
if docker volume inspect "demos_node_state_$NODE_PORT" >/dev/null 2>&1; then
  warn "A mainnet volume from an earlier run exists. If it holds a different identity, ./run stops and says how to fix it."
fi
cp "$PEERLIST_FILE" demos_peerlist.json
ok "Mainnet peer list installed (./run copies it into the node's container)"

# ----------------------------------------------------------------------------- 6. ports
info "6/7  Peer ports $NODE_PORT, $OMNI_P, $GOSSIP_P (sudo)"
echo "  The node runs in Docker. This setup makes Docker ports private unless opened on purpose,"
echo "  so these three are opened in each layer: Docker, UFW (incl. its Docker rules) and demos-guard."
sudo -v || die "This step needs sudo (your user's password)."
DAEMON_STATE="$(sudo python3 - <<'PY'
import json, os
p = "/etc/docker/daemon.json"
cfg = json.load(open(p)) if os.path.exists(p) and os.path.getsize(p) else {}
changed = False
if cfg.get("ip") == "127.0.0.1":
    del cfg["ip"]; changed = True
net = cfg.get("default-network-opts", {})
bridge = net.get("bridge", {})
if bridge.get("com.docker.network.bridge.host_binding_ipv4") == "127.0.0.1":
    del bridge["com.docker.network.bridge.host_binding_ipv4"]; changed = True
    if not bridge: net.pop("bridge", None)
    if not net: cfg.pop("default-network-opts", None)
if changed:
    os.replace(p, p + ".before-mainnet")
    with open(p, "w") as f: json.dump(cfg, f, indent=2)
print("changed" if changed else "unchanged")
PY
)"
if [[ "$DAEMON_STATE" == changed ]]; then
  sudo systemctl restart docker
  ok "Docker no longer forces published ports onto 127.0.0.1 (old settings: /etc/docker/daemon.json.before-mainnet)"
else
  ok "Docker port settings already allow publishing"
fi
for p in "$NODE_PORT" "$OMNI_P" "$GOSSIP_P"; do
  sudo ufw allow "$p/tcp" >/dev/null
  sudo ufw route allow proto tcp from any to any port "$p" >/dev/null
done
ok "UFW: $NODE_PORT, $OMNI_P, $GOSSIP_P open (host and Docker-routed)"
if command -v demos-guard >/dev/null; then
  for p in "$NODE_PORT" "$OMNI_P" "$GOSSIP_P"; do sudo demos-guard allow "$p" >/dev/null 2>&1 || true; done
  ok "demos-guard: $NODE_PORT, $OMNI_P, $GOSSIP_P allowed"
fi

# ----------------------------------------------------------------------------- 7. start script, monitor, doctor
info "7/7  Start script, monitor and pre-flight check"
cat > "$HOME/start-mainnet.sh" <<EOF
#!/bin/bash
# Starts the beta mainnet node in Docker (Demos team's command). Run inside byobu; Ctrl+C stops it.
# Builds the image from the code in ~/node first (quick when nothing changed): ./run alone would
# reuse an image already on this server, even one built from another network's code.
cd ~/node || exit 1
case "\${1:--d}" in -d) ./run --docker --port $NODE_PORT build || exit 1 ;; esac
exec ./run --docker --port $NODE_PORT "\$@"
EOF
chmod 755 "$HOME/start-mainnet.sh"
ok "Created ~/start-mainnet.sh"
if [[ -f "$HOME/.demos-monitor.env" ]]; then
  if grep -qE '^NODE_URL=' "$HOME/.demos-monitor.env"; then
    sed -i "s|^NODE_URL=.*|NODE_URL=http://localhost:$NODE_PORT|" "$HOME/.demos-monitor.env"
  else
    echo "NODE_URL=http://localhost:$NODE_PORT" >> "$HOME/.demos-monitor.env"
  fi
  ok "Telegram monitor now watches port $NODE_PORT"
fi
if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
  warn "Tracked files differ from the release:"; git status --short --untracked-files=no | sed 's/^/      /'
fi
# (node-doctor checks the server's own dependencies, which a fresh Docker-only copy doesn't have)
if [[ -x scripts/node-doctor && -d node_modules ]]; then
  ./scripts/node-doctor --production --env-from env || warn "node-doctor reported problems above: fix every FAIL (read every WARN) before starting."
fi

cat <<EOF

=============================================================================
  Switched to beta mainnet ($REF). Backup: $BACKUP
=============================================================================
${OLDDIR:+Your old node is in $OLDDIR. It holds a copy of your node key: keep it private,
and delete it once the new node has run well for a while.
}  Start it in byobu (the first start builds the Docker image: several minutes):
      ~/start-mainnet.sh
  Check:   demos-mainnet status
  Logs:    docker logs -f demos-node_$NODE_PORT
  Stop:    Ctrl+C in its byobu window

  TO RESTART THE NODE later:
      1. Log in as $(id -un) and run:  byobu      (it reopens the node's window)
      2. Press Ctrl+C once and wait until it has stopped.
         Not in that window?  cd ~/node && ./run --docker --port $NODE_PORT down
      3. Start it again:  ~/start-mainnet.sh
      4. Press F6 to leave it running, then check:  demos-mainnet status
  After a server reboot, a node that was running is started again within a few minutes (type byobu to see it: Ctrl+C there stops it, F6 leaves it)
  (turn that off with: sudo demos-autostart off). If it isn't running, do steps 1, 3 and 4.

  Undo: stop it, run  demos-switch rollback , then start testnet with ~/start-node.sh
EOF
exit 0
DMAINNET
chmod 755 /usr/local/bin/demos-mainnet
ok "Beta mainnet switcher installed: demos-mainnet (guide 4.10)"

# ----------------------------------------------------------------------------- 10. log rotation
info "10/15  Setting up automatic log rotation"
cat > /etc/logrotate.d/demos-node <<EOF
$NODE_DIR/logs_*/*.log {
    daily
    maxsize 200M
    rotate 5
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
    su $NODE_USER $NODE_USER
}
EOF
cat > /etc/cron.hourly/demos-logrotate <<'EOF'
#!/bin/sh
/usr/sbin/logrotate /etc/logrotate.d/demos-node
EOF
chmod +x /etc/cron.hourly/demos-logrotate
logrotate -d /etc/logrotate.d/demos-node >/dev/null 2>&1 && ok "Log rotation configured (hourly check, 200 MB max, 5 copies)" \
  || warn "logrotate dry run reported a problem; check /etc/logrotate.d/demos-node"
journalctl --vacuum-size=200M >/dev/null 2>&1 || true

# ----------------------------------------------------------------------------- 11. encrypted swap + time
info "11/15  Encrypted swap and time sync"
apt-get install -y cryptsetup
MEM_GB=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) / 1024 / 1024 ))
OTHER_SWAP="$(swapon --show=NAME --noheadings | grep -v -e '^/swapfile$' -e '^/dev/dm-' || true)"
if grep -q '^cryptswap ' /etc/crypttab 2>/dev/null; then
  ok "Encrypted swap already configured"
elif [[ "$MEM_GB" -le 8 || -f /swapfile ]]; then
  # Replace a plain /swapfile (if any) with an encrypted one. A new random key is
  # made at every boot, so nothing written to swap survives a reboot or a copied disk.
  if swapon --show=NAME --noheadings | grep -qx /swapfile; then swapoff /swapfile; fi
  sed -i '\|^/swapfile[[:space:]]|d' /etc/fstab
  [[ -f /swapfile ]] || fallocate -l 4G /swapfile
  chmod 600 /swapfile
  dd if=/dev/zero of=/swapfile bs=1M count=1 conv=notrunc status=none   # clear the old plain-swap signature
  echo 'cryptswap /swapfile /dev/urandom swap,plain,cipher=aes-xts-plain64,size=512,nofail' >> /etc/crypttab
  echo '/dev/mapper/cryptswap none swap sw,nofail 0 0' >> /etc/fstab
  systemctl daemon-reload
  if systemctl start systemd-cryptsetup@cryptswap.service 2>/dev/null && swapon /dev/mapper/cryptswap 2>/dev/null; then
    ok "Encrypted swap active"
  else
    warn "Encrypted swap is configured and will start after the next reboot (check: swapon --show)."
  fi
else
  ok "Swap not needed (more than 8 GB RAM)"
fi
[[ -n "$OTHER_SWAP" ]] && warn "Unencrypted swap from your provider is still active: $OTHER_SWAP (guide 2.9)."
timedatectl set-ntp true || true
ok "Time sync: $(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo unknown)"

# ----------------------------------------------------------------------------- 12. telegram monitor
info "12/15  Installing the Telegram health monitor"
cat > /usr/local/bin/demos-monitor <<'PYMON'
#!/usr/bin/env python3
"""
demos-monitor: checks a Demos node and sends Telegram alerts when something is wrong.

Run every few minutes from cron. It only messages you when the node's state changes
(a new problem, or everything back to normal), plus a reminder every few hours while a
problem lasts, so it does not spam.

Checks:
  - the node answers on its /info endpoint
  - it announces a public URL, not localhost
  - it has peers besides itself
  - its block height keeps rising (not stalled)
  - it is not far behind its peers or the optional reference nodes
  - it becomes "ready" after starting

Usage:
  demos-monitor              run one check (this is what cron runs)
  demos-monitor --status     print the current status, send nothing
  demos-monitor --test       send a test message to Telegram
  demos-monitor --find-chat-id   show the chat ID of whoever last messaged your bot

Settings live in ~/.demos-monitor.env (KEY=VALUE lines). See the guide, section 6.7.
"""
import fcntl
import json
import os
import pwd
import random
import re
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

HOME = os.path.expanduser("~")
CONFIG_FILE = os.environ.get("DEMOS_MONITOR_CONFIG", os.path.join(HOME, ".demos-monitor.env"))

DEFAULTS = {
    "TELEGRAM_BOT_TOKEN": "",
    "TELEGRAM_CHAT_ID": "",
    "NODE_URL": "http://localhost:53550",
    "NODE_NAME": socket.gethostname(),
    "NODE_NOTE": "",               # written by the dashboard, shown in every message
    "REFERENCE_URLS": "",          # comma-separated, e.g. https://node2.demos.sh
    "REPORT_AFTER": "",            # linked nodes that report outages first (set by the launcher)
    "MAX_LAG_BLOCKS": "20",        # alert if this many blocks behind the network
    "STALL_MINUTES": "15",         # alert if the block height doesn't move for this long
    "REMIND_HOURS": "6",           # repeat an unresolved alert this often (0 = never)
    "COMMANDS": "yes",             # answer /status sent to the bot from your chat
    "STATE_FILE": os.path.join(HOME, ".demos-monitor.state"),
}


def load_config():
    cfg = dict(DEFAULTS)
    if os.path.exists(CONFIG_FILE):
        with open(CONFIG_FILE, encoding="utf-8") as fh:
            for raw in fh:
                line = raw.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                key, value = line.split("=", 1)
                cfg[key.strip()] = value.strip().strip('"').strip("'")
    return cfg


def http_json(url, timeout=10):
    req = urllib.request.Request(url, headers={"User-Agent": "demos-monitor"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def node_call(base, message, data=None):
    body = json.dumps({"method": "nodeCall", "params": [{"message": message, "data": data or {}, "muid": "m"}]})
    req = urllib.request.Request(base, data=body.encode(),
                                 headers={"Content-Type": "application/json", "User-Agent": "demos-monitor"})
    with urllib.request.urlopen(req, timeout=10) as resp:
        reply = json.loads(resp.read().decode("utf-8"))
    if reply.get("result") != 200:
        raise ValueError(f"{message}: {reply.get('response')}")
    return reply.get("response")


def health_ready(base):
    """The node's own readiness from /health (it answers 503 with the same body when not
    ready), or None if unknown."""
    try:
        try:
            body = http_json(base + "/health")
        except urllib.error.HTTPError as err:
            body = json.loads(err.read().decode("utf-8"))
        ready = body.get("ready")
    except (urllib.error.URLError, OSError, ValueError, AttributeError):
        return None
    return ready if isinstance(ready, bool) else None


def node_build(base):
    """The code the node is running, like "6efbaae (1.0.0-rc.35)", or "" if it doesn't say."""
    try:
        v = node_call(base.rstrip("/"), "getNetworkInfo")["nodeVersion"]
        short, version = str(v.get("commitShort") or ""), str(v.get("version") or "")
    except (urllib.error.URLError, OSError, ValueError, KeyError, TypeError, AttributeError):
        return ""
    short = short[:12] if short.isalnum() else ""
    return f"{short} ({version[:30]})" if short and version else short


def node_info(base):
    """A node's /info. Mainnet nodes refuse it without a gateway (403), so the same
    facts are then read through the calls they still answer."""
    base = base.rstrip("/")
    try:
        return http_json(base + "/info")
    except urllib.error.HTTPError as err:
        if err.code != 403:
            raise
    block = node_call(base, "getLastBlockNumber")
    me = http_json(base + "/publickey")
    peers = node_call(base, "getPeerlist")
    entry = next((p for p in peers if p.get("identity") == me), {})
    # The "ready" flag in the peer list stays false for a healthy mainnet node: ask /health instead
    entry = dict(entry, identity=me, sync=dict(entry.get("sync") or {}, block=block),
                 status=dict(entry.get("status") or {}, ready=health_ready(base)))
    return {"identity": me, "version": "?",
            "connectionString": (entry.get("connection") or {}).get("string", ""),
            "peerlist": [entry] + [p for p in peers if p.get("identity") != me]}


def own_block(info):
    """Block height a node reports for itself (its own entry in its peerlist)."""
    me = info.get("identity")
    for peer in info.get("peerlist") or []:
        if peer.get("identity") == me:
            return (peer.get("sync") or {}).get("block"), (peer.get("status") or {}).get("ready")
    return None, None


def peer_blocks(info):
    """Block heights of the other peers this node knows about."""
    me = info.get("identity")
    blocks = []
    for peer in info.get("peerlist") or []:
        if peer.get("identity") == me:
            continue
        block = (peer.get("sync") or {}).get("block")
        if isinstance(block, int):
            blocks.append(block)
    return blocks


def node_user():
    """The login this node runs under (the monitor runs from that user's cron)."""
    try:
        return pwd.getpwuid(os.getuid()).pw_name
    except (KeyError, OSError):
        return ""


def send_telegram(cfg, text):
    if node_user():
        text += f"\nNode user: {node_user()}"
    if cfg.get("NODE_NOTE"):
        text += f"\nNote: {cfg['NODE_NOTE']}"
    token, chat = cfg["TELEGRAM_BOT_TOKEN"], cfg["TELEGRAM_CHAT_ID"]
    if not token or not chat:
        print("Telegram not configured (TELEGRAM_BOT_TOKEN / TELEGRAM_CHAT_ID); message not sent:")
        print(text)
        return True   # nothing to retry; avoid repeating the same message every run
    data = urllib.parse.urlencode({"chat_id": chat, "text": text}).encode()
    url = f"https://api.telegram.org/bot{token}/sendMessage"
    try:
        with urllib.request.urlopen(url, data=data, timeout=15) as resp:
            ok = json.loads(resp.read().decode()).get("ok", False)
    except (urllib.error.URLError, OSError, ValueError) as err:
        print(f"Telegram send failed: {err}", file=sys.stderr)
        return False
    if not ok:
        print("Telegram rejected the message (check the token and chat ID).", file=sys.stderr)
    return ok


def load_state(path):
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return {}


def save_state(path, state):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(state, fh)
    os.replace(tmp, path)


LINK_DOWN_SECONDS = 230    # a linked node must miss 3 checks in a row (they run every 2 minutes)
LINKED_DOWN = "Linked node "


def other_port(ref):
    """The same node's address on the other network's usual port, or None."""
    for a, b in ((":53550", ":54550"), (":54550", ":53550")):
        if ref.rstrip("/").endswith(a):
            return ref.rstrip("/")[:-len(a)] + b
    return None


def answers(url):
    try:
        return isinstance(own_block(node_info(url))[0], int)
    except (urllib.error.URLError, OSError, ValueError, AttributeError, TypeError):
        return False


def alert_key(problem):
    """A problem without its running counts, so the same one isn't sent again at every check."""
    return re.sub(r"\d+(?= min\b)|\d+(?= blocks\b)|\(\d+ vs \d+\)|(?<=stuck at )\d+", "#", problem)


def address_line(state):
    return f"Node address: {state['address']}" if state.get("address") else ""


def split_problems(problems):
    """(this node's own problems, linked nodes that are down)."""
    linked = [p for p in problems if p.startswith(LINKED_DOWN)]
    return [p for p in problems if p not in linked], linked


def linked_ref(problem):
    return problem[len(LINKED_DOWN):].split(" ")[0]


def reported_elsewhere(cfg, state, now):
    """True while a node ahead of this one is up to report linked outages: one message, not many."""
    refs = [u.strip() for u in cfg["REFERENCE_URLS"].split(",")]
    since = state.get("linked_down", {})
    return any(u in refs and now - since.get(u, now) < LINK_DOWN_SECONDS
               for u in (x.strip() for x in cfg["REPORT_AFTER"].split(",")) if u)


def own_lines(summary):
    """The summary for Telegram: each node reports itself, so the other nodes' lines are left out."""
    return [s for s in summary if not s.startswith("Reference ") or "launcher option 4" in s]


def alert_linked(cfg, state, linked, own, now):
    """Each linked node that is down gets its own message, apart from this node's status."""
    name = cfg["NODE_NAME"]
    told = state.get("linked_alerted")
    if told is None:  # first run after an update: don't repeat what the old version already sent
        told = {linked_ref(p): state.get("last_alert", now)
                for p in state.get("problems", []) if p.startswith(LINKED_DOWN)}
    refs = [u.strip() for u in cfg["REFERENCE_URLS"].split(",")]
    addresses = state.get("linked_addresses", {})
    remind_s = float(cfg["REMIND_HOURS"]) * 3600
    down = {linked_ref(p): p for p in linked}
    covered = reported_elsewhere(cfg, state, now)
    status = f"{name}, which sent this, has a problem of its own." if own else f"{name}, which sent this, is OK."
    for ref, problem in down.items():
        if covered or (ref in told and not (remind_s > 0 and now - told[ref] > remind_s)):
            continue
        lines = [f"🔴 Linked node {ref} is DOWN", "• " + problem[len(LINKED_DOWN):]]
        if ref in addresses:
            lines.append(f"Its node address: {addresses[ref]}")
        if send_telegram(cfg, "\n".join(lines + [status])):
            told[ref] = now
    for ref in [r for r in told if r not in down]:
        # not in refs: it was unlinked, so there is nothing to announce
        if ref not in refs or send_telegram(cfg, f"✅ Linked node {ref} is answering again\n{status}"):
            del told[ref]
    state["linked_alerted"] = told


def check(cfg, state, now):
    """Returns (problems, summary_lines) and updates state in place."""
    problems, summary = [], []
    url = cfg["NODE_URL"].rstrip("/") + "/info"
    try:
        info = node_info(cfg["NODE_URL"])
    except (urllib.error.URLError, OSError, ValueError) as err:
        down = [f"Node: DOWN ({err})", address_line(state)]
        return [f"Node not responding at {url} ({err})"], [s for s in down if s]

    me = info.get("identity")
    if isinstance(me, str) and me.startswith("0x"):
        state["address"] = me   # remembered, so messages can still name the node while it's down
    block, ready = own_block(info)
    peers = peer_blocks(info)
    conn = info.get("connectionString", "")
    build = node_build(cfg["NODE_URL"])
    summary.append(f"Build: {build}" if build else f"Version: {info.get('version', '?')}")
    if address_line(state):
        summary.append(address_line(state))
    summary.append(f"URL: {conn}")
    summary.append(f"Block: {block}")
    summary.append(f"Peers: {len(peers)}")
    summary.append(f"Ready: {ready}")

    if "localhost" in conn or "127.0.0.1" in conn:
        problems.append(f"Announces {conn}: peers can't reach it (start with ~/start-node.sh)")
    if not peers:
        problems.append("No peers besides itself (check the peer list)")

    # Stall: block height unchanged for too long
    stall_s = int(cfg["STALL_MINUTES"]) * 60
    if isinstance(block, int):
        if block != state.get("last_block"):
            state["last_block"] = block
            state["last_block_change"] = now
        elif now - state.get("last_block_change", now) > stall_s:
            mins = int((now - state["last_block_change"]) / 60)
            problems.append(f"Block height stuck at {block} for {mins} min")
    else:
        problems.append("Node doesn't report its block height")

    # Not ready for too long
    if ready is False:
        state.setdefault("not_ready_since", now)
        if now - state["not_ready_since"] > stall_s:
            problems.append(f"Not ready for {int((now - state['not_ready_since']) / 60)} min")
    else:
        state.pop("not_ready_since", None)

    # Lag behind peers / reference nodes
    network = list(peers)
    refs = [u.strip() for u in cfg["REFERENCE_URLS"].split(",") if u.strip()]
    down = {u: t for u, t in (state.get("linked_down") or {}).items() if u in refs}
    state["linked_down"] = down
    for ref in refs:
        try:
            ref_info = node_info(ref)
            ref_block, _ = own_block(ref_info)
            if isinstance(ref_info.get("identity"), str):   # to name it when it stops answering
                state.setdefault("linked_addresses", {})[ref] = ref_info["identity"]
            if isinstance(ref_block, int):
                network.append(ref_block)
                summary.append(f"Reference {ref}: {ref_block}")
            down.pop(ref, None)
        except (urllib.error.URLError, OSError, ValueError, AttributeError, TypeError):
            moved = other_port(ref)
            if moved and answers(moved):   # it changed network: up, but its height can't be compared
                down.pop(ref, None)
                summary.append(f"Reference {ref}: now answers on {moved} (run launcher option 4 again)")
                continue
            summary.append(f"Reference {ref}: unreachable")
            since = down.setdefault(ref, now)
            if now - since >= LINK_DOWN_SECONDS:
                problems.append(f"{LINKED_DOWN}{ref} has not answered for {int((now - since) / 60)} min")
    if isinstance(block, int) and network:
        height = max(network)
        lag = height - block
        summary.append(f"Network height: {height} (behind by {max(lag, 0)})")
        if lag > int(cfg["MAX_LAG_BLOCKS"]):
            problems.append(f"{lag} blocks behind the network ({block} vs {height})")
    return problems, summary


# Mainnet nodes refuse user calls sent to them directly, so seats are asked of the network's gateway
GATEWAY = "https://omnipoint.demos.network/rpc"


def seat_info(cfg, state):
    """(status, NFT mint) of a mainnet node's validator seat: status is none, active, leaving
    or exited, or None when it can't be read. (None, None) on other networks."""
    if ":5455" not in cfg["NODE_URL"]:
        return None, None
    try:  # remembered, so the seat can still be shown while the node is down
        address = http_json(cfg["NODE_URL"].rstrip("/") + "/publickey")
        if isinstance(address, str) and address.startswith("0x"):
            state["address"] = address
    except (urllib.error.URLError, OSError, ValueError):
        pass
    if not state.get("address"):
        return None, None
    try:
        seat = node_call(GATEWAY, "getValidatorInfo", {"address": state["address"]})
    except (urllib.error.URLError, OSError, ValueError):
        return None, None
    if seat is None:
        return "none", None
    if not isinstance(seat, dict):
        return None, None
    word = {"2": "active", "3": "leaving", "0": "exited"}.get(str(seat.get("status")))
    return word, seat.get("nftMint")


def seat_line(cfg, word, mint):
    if ":5455" not in cfg["NODE_URL"]:
        return ""
    nft = f" (NFT {mint})" if mint else ""
    text = {"active": "validator, seat active", "leaving": "unstaking, keep the node running",
            "exited": "left, no seat", "none": "not staked"}.get(word, "unknown (can't check right now)")
    return f"NFT staking: {text}{nft}"


def seat_change(state, word, mint, name):
    """A message when the seat changes (and once when a seat is first seen), else None."""
    before = state.get("seat")
    if word is None or word == before:
        return None
    nft = f"\nNFT: {mint}" if mint else ""
    if word == "active":
        return f"🟢 Demos node {name} is a validator: its NFT seat is active.{nft}"
    if word == "leaving":
        return f"🟠 Demos node {name} is unstaking. Keep it running until you have exited.{nft}"
    if before in ("active", "leaving"):
        if before == "leaving":
            return f"⚪ Demos node {name} has left: it no longer holds a validator seat."
        return (f"🔴 Demos node {name} no longer holds a validator seat. If you didn't unstake it, check "
                "that the NFT is still in your wallet and wasn't staked on another node.")
    return None


def ready_to_stake(cfg, state):
    """True once, when a mainnet node is synced and holds no validator seat."""
    tool = "/usr/local/bin/demos-mainnet"
    if state.get("ready_sent") or ":5455" not in cfg["NODE_URL"] or not os.path.exists(tool):
        return False
    try:
        word = subprocess.run([tool, "status", "--brief"], capture_output=True, text=True,
                              timeout=90).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return False
    if word in ("VALIDATING", "LEAVING"):
        state["ready_sent"] = True   # already staked: nothing to announce
    return word == "READY"


OLD_SCHEDULE = "*/5 * * * * /usr/local/bin/demos-monitor "
NEW_SCHEDULE = "*/2 * * * * /usr/local/bin/demos-monitor "


def update_schedule():
    """Installs made before checks ran every 2 minutes still have a 5-minute cron line: change
    that exact line. A schedule you set yourself is left alone."""
    try:
        cur = subprocess.run(["crontab", "-l"], capture_output=True, text=True, timeout=20)
        if cur.returncode != 0:
            return
        lines = cur.stdout.splitlines(True)
        new = [NEW_SCHEDULE + l[len(OLD_SCHEDULE):] if l.startswith(OLD_SCHEDULE) else l for l in lines]
        checks = [l for l in new if "/usr/local/bin/demos-monitor >>" in l and not l.startswith("#")]
        if checks and not any("demos-monitor --listen" in l for l in new):  # answers /status
            log = checks[0].split(">>", 1)[1].strip()
            if not new[-1].endswith("\n"):
                new[-1] += "\n"
            new.append(f"* * * * * /usr/local/bin/demos-monitor --listen >> {log}\n")
        if new != lines:
            subprocess.run(["crontab", "-"], input="".join(new), text=True, timeout=20, check=True)
    except (OSError, subprocess.SubprocessError) as err:
        print(f"Couldn't change the check schedule: {err}", file=sys.stderr)


def only_run(path):
    """A lock held until exit, or None if another check is still running."""
    handle = open(path + ".lock", "w")
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        handle.close()
        return None
    return handle


LISTEN_SECONDS = 55    # cron starts a new listener every minute
POLL_SECONDS = 5


def consensus_line(cfg, address):
    """Whether a mainnet node is one of the signers of the newest block, or "" if unknown.
    A different group is picked for every block, so "no" is normal."""
    if ":5455" not in cfg["NODE_URL"] or not address:
        return ""
    try:
        block = node_call(GATEWAY, "getLastBlock")
        number, signers = int(block["number"]), block["validation_data"]["signatures"]
        if address in signers:
            return f"Consensus: selected, signed block {number}"
        return f"Consensus: not selected for block {number} (normal, {len(signers)} signed it)"
    except (urllib.error.URLError, OSError, ValueError, KeyError, TypeError):
        return ""


def status_text(cfg):
    """The current status, without touching what the scheduled checks remember."""
    state = load_state(cfg["STATE_FILE"])
    problems, summary = check(cfg, state, time.time())
    line = seat_line(cfg, *seat_info(cfg, state))
    if line:
        summary.append(line)
    if not any(s.startswith("Node: DOWN") for s in summary):
        line = consensus_line(cfg, state.get("address"))
        if line:
            summary.append(line)
    own, linked = split_problems(problems)
    head = f"{'🔴' if own else '🟢'} Demos node {cfg['NODE_NAME']}: {'PROBLEM' if own else 'OK'}"
    if reported_elsewhere(cfg, state, time.time()):
        linked = []
    return "\n".join([head] + ["• " + p for p in own] + own_lines(summary) + ["🔴 " + p for p in linked])


def wants_status(cfg, update):
    """True for /status sent in the configured chat. Anyone else is ignored."""
    msg = update.get("message") or update.get("channel_post") or {}
    if str((msg.get("chat") or {}).get("id")) != str(cfg["TELEGRAM_CHAT_ID"]):
        return False
    words = (msg.get("text") or "").split()
    return bool(words) and words[0].split("@")[0].lower() == "/status"


def answer_commands(cfg, path):
    """One look at the bot's messages. Several nodes may share one bot, so updates are not
    taken off the queue: a negative offset returns the latest ones to every node, and each
    node remembers the last /status it answered."""
    api = f"https://api.telegram.org/bot{cfg['TELEGRAM_BOT_TOKEN']}"
    updates = http_json(api + "/getUpdates?offset=-20&timeout=0").get("result", [])
    memory = load_state(path)
    asked = []   # (date, message id, update id) of each /status in the list
    for u in updates:
        if wants_status(cfg, u):
            msg = u.get("message") or u.get("channel_post")
            asked.append((msg.get("date", 0), msg.get("message_id", 0), u.get("update_id", 0)))
    # Remember the message itself and never go back: the list can differ from one look to the
    # next, and a place in it that moved backwards made the same /status look new again.
    done = tuple(memory.get("answered") or (0, 0))
    last = memory.pop("last_update", None)   # what older versions remembered
    if last is not None:
        done = max([done] + [a[:2] for a in asked if a[2] <= last])
    fresh = [a for a in asked if a[:2] > done and a[0] >= time.time() - 300]
    if fresh:
        done = max(fresh)[:2]
    if last is not None or fresh:
        memory["answered"] = list(done)
        save_state(path, memory)   # before sending, so a failure can't repeat the reply
    if fresh:
        date, mid, uid = max(fresh)
        print(f"Answering /status: message {mid}, update {uid}, sent {int(time.time() - date)}s ago", flush=True)
        send_telegram(cfg, status_text(cfg))


def check_commands(cfg):
    """Says why /status is or isn't answered by this node. Changes nothing."""
    print(f"Node name in replies: {cfg['NODE_NAME']}")
    try:
        cron = subprocess.run(["crontab", "-l"], capture_output=True, text=True, timeout=20).stdout
    except (OSError, subprocess.SubprocessError):
        cron = ""
    listening = any("demos-monitor --listen" in l and not l.startswith("#") for l in cron.splitlines())
    print(f"Listener scheduled:   {'yes' if listening else 'NO (it is added within 2 minutes of the scheduled check running)'}")
    if cfg["COMMANDS"].lower() == "no":
        print("Commands are turned off (COMMANDS=no in the settings file).")
    if not (cfg["TELEGRAM_BOT_TOKEN"] and cfg["TELEGRAM_CHAT_ID"]):
        print("Telegram isn't set up on this node: launcher option 4.")
        return
    print(f"Answers chat ID:      {cfg['TELEGRAM_CHAT_ID']}")
    try:
        updates = http_json(f"https://api.telegram.org/bot{cfg['TELEGRAM_BOT_TOKEN']}/getUpdates?offset=-20&timeout=0")["result"]
    except urllib.error.HTTPError as err:
        try:
            why = json.loads(err.read().decode("utf-8")).get("description", "")
        except (ValueError, OSError):
            why = ""
        print(f"Telegram refused:     {err.code} {why}")
        return
    except (urllib.error.URLError, OSError, ValueError, KeyError) as err:
        print(f"Couldn't reach Telegram: {err}")
        return
    asked = [u for u in updates if wants_status(cfg, u)]
    chats = {str(((u.get("message") or u.get("channel_post") or {}).get("chat") or {}).get("id"))
             for u in updates} - {"None", str(cfg["TELEGRAM_CHAT_ID"])}
    print(f"Telegram:             reachable, {len(asked)} recent /status from your chat")
    if chats:
        print(f"Messages from other chats (ignored): {', '.join(sorted(chats))}")


def listen(cfg):
    if cfg["COMMANDS"].lower() == "no" or not (cfg["TELEGRAM_BOT_TOKEN"] and cfg["TELEGRAM_CHAT_ID"]):
        return
    path = cfg["STATE_FILE"] + ".tg"
    lock = only_run(path)
    if lock is None:
        return
    memory = load_state(path)
    if not memory.get("menu"):  # lists /status in Telegram's command menu
        try:
            data = urllib.parse.urlencode({"commands": json.dumps(
                [{"command": "status", "description": "Latest status of your Demos node"}])}).encode()
            url = f"https://api.telegram.org/bot{cfg['TELEGRAM_BOT_TOKEN']}/setMyCommands"
            with urllib.request.urlopen(url, data=data, timeout=15):
                memory["menu"] = True
            save_state(path, memory)
        except (urllib.error.URLError, OSError, ValueError):
            pass
    end = time.time() + LISTEN_SECONDS
    time.sleep(random.uniform(0, POLL_SECONDS))   # nodes sharing a bot shouldn't all ask at once
    while True:
        try:
            answer_commands(cfg, path)
        except (urllib.error.URLError, OSError, ValueError):
            pass   # tried again in a few seconds; logging each failure would fill the log
        if time.time() + POLL_SECONDS >= end:
            return
        time.sleep(POLL_SECONDS + random.uniform(0, 1))


def main():
    cfg = load_config()
    args = sys.argv[1:]
    name = cfg["NODE_NAME"]

    if "--find-chat-id" in args:
        token = cfg["TELEGRAM_BOT_TOKEN"]
        if not token:
            sys.exit(f"Set TELEGRAM_BOT_TOKEN in {CONFIG_FILE} first.")
        updates = http_json(f"https://api.telegram.org/bot{token}/getUpdates")
        chats = {}
        for upd in updates.get("result", []):
            msg = upd.get("message") or upd.get("channel_post") or {}
            chat = msg.get("chat") or {}
            if "id" in chat:
                chats[chat["id"]] = chat.get("title") or chat.get("username") or chat.get("first_name", "")
        if not chats:
            sys.exit("No messages found. Send any message to your bot in Telegram, then run this again.")
        for cid, label in chats.items():
            print(f"TELEGRAM_CHAT_ID={cid}    ({label})")
        return

    if "--test" in args:
        if not cfg["TELEGRAM_BOT_TOKEN"] or not cfg["TELEGRAM_CHAT_ID"]:
            sys.exit(f"Set TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID in {CONFIG_FILE} first.")
        state = load_state(cfg["STATE_FILE"])
        line = seat_line(cfg, *seat_info(cfg, state))
        try:
            state["address"] = node_info(cfg["NODE_URL"])["identity"]
        except (urllib.error.URLError, OSError, ValueError, KeyError, TypeError):
            pass
        ok = send_telegram(cfg, f"✅ demos-monitor test from {name}: Telegram alerts work."
                                + (f"\n{address_line(state)}" if address_line(state) else "")
                                + (f"\n{line}" if line else "")
                                + "\nSend /status here any time for the latest status.")
        sys.exit(0 if ok else 1)

    if "--check-commands" in args:
        check_commands(cfg)
        return

    if "--listen" in args:
        listen(cfg)
        return

    if not args:  # the scheduled run
        update_schedule()
    lock = only_run(cfg["STATE_FILE"])
    if lock is None:
        return
    now = time.time()
    state = load_state(cfg["STATE_FILE"])
    problems, summary = check(cfg, state, now)
    word, mint = seat_info(cfg, state)
    if seat_line(cfg, word, mint):
        summary.append(seat_line(cfg, word, mint))

    if "--status" in args:
        print(f"{name}: {'OK' if not split_problems(problems)[0] else 'PROBLEM'}")
        for line in summary:
            print("  " + line)
        for p in problems:
            print("  ! " + p)
        save_state(cfg["STATE_FILE"], state)
        return

    own, linked = split_problems(problems)
    previous = split_problems(state.get("problems", []))[0]
    alert_linked(cfg, state, linked, own, now)   # before "problems" is overwritten below
    remind_s = float(cfg["REMIND_HOURS"]) * 3600
    keys = sorted(map(alert_key, own))
    changed = keys != sorted(map(alert_key, previous))
    reminder = own and remind_s > 0 and now - state.get("last_alert", 0) > remind_s

    if own and (changed or reminder):
        text = f"🔴 Demos node {name}: problem\n" + "\n".join("• " + p for p in own)
        text += "\n\n" + "\n".join(own_lines(summary))
        if ":5455" in cfg["NODE_URL"] and any(s.startswith("Node: DOWN") for s in summary):
            text += ("\n\nA stopped node doesn't restart by itself, and rebooting won't start it. "
                     "If the server just rebooted, wait 5 minutes first. Otherwise run:  ~/start-mainnet.sh -d"
                     "\n(Not if a message said this key is listed on another server.)"
                     "\nIf it holds a validator seat, do it soon: an offline validator can stall the network.")
        if send_telegram(cfg, text):
            state["last_alert"] = now
    elif not own and previous:
        send_telegram(cfg, f"✅ Demos node {name}: back to normal\n" + "\n".join(own_lines(summary)))
        state["last_alert"] = now

    news = seat_change(state, word, mint, name)
    if news is None or send_telegram(cfg, f"{news}\n{address_line(state)}".strip()):
        if word is not None:
            state["seat"] = word

    if ready_to_stake(cfg, state):
        state["ready_sent"] = send_telegram(
            cfg, f"🟢 Demos node {name} is synced on beta mainnet and ready to stake.\n"
                 "To take a seat, run on the server:  demos-mainnet stake\n" + address_line(state))

    state["problems"] = problems
    save_state(cfg["STATE_FILE"], state)


if __name__ == "__main__":
    main()
PYMON
chmod 755 /usr/local/bin/demos-monitor
MON_CFG="$USER_HOME/.demos-monitor.env"
if [[ ! -f "$MON_CFG" ]]; then
  cat > "$MON_CFG" <<EOF
# Settings for demos-monitor (guide 6.7). Edit with: nano ~/.demos-monitor.env
TELEGRAM_BOT_TOKEN=$TG_TOKEN
TELEGRAM_CHAT_ID=$TG_CHAT
NODE_NAME=$(hostname)
NODE_URL=http://localhost:$NODE_PORT
# Optional: other nodes to compare block height with, comma-separated
REFERENCE_URLS=$REFERENCE_URLS
MAX_LAG_BLOCKS=20
STALL_MINUTES=15
REMIND_HOURS=6
EOF
else
  [[ -n "$TG_TOKEN" ]] && sed -i "s|^TELEGRAM_BOT_TOKEN=.*|TELEGRAM_BOT_TOKEN=$TG_TOKEN|" "$MON_CFG"
  [[ -n "$TG_CHAT"  ]] && sed -i "s|^TELEGRAM_CHAT_ID=.*|TELEGRAM_CHAT_ID=$TG_CHAT|" "$MON_CFG"
  [[ -n "$REFERENCE_URLS" ]] && sed -i "s|^REFERENCE_URLS=.*|REFERENCE_URLS=$REFERENCE_URLS|" "$MON_CFG"
fi
chown "$NODE_USER:$NODE_USER" "$MON_CFG"
chmod 600 "$MON_CFG"
{ crontab -u "$NODE_USER" -l 2>/dev/null | grep -v 'demos-monitor' || true
  echo "*/2 * * * * /usr/local/bin/demos-monitor >> $USER_HOME/.demos-monitor.log 2>&1"
} | crontab -u "$NODE_USER" -
grep -q 'demos-monitor.log' /etc/logrotate.d/demos-node || cat >> /etc/logrotate.d/demos-node <<EOF
$USER_HOME/.demos-monitor.log {
    weekly
    rotate 4
    compress
    missingok
    notifempty
    copytruncate
    su $NODE_USER $NODE_USER
}
EOF
ok "Monitor installed; checks every 2 minutes (settings: ~/.demos-monitor.env)"
if [[ -n "$TG_TOKEN" && -n "$TG_CHAT" ]]; then
  if as_user '/usr/local/bin/demos-monitor --test'; then ok "Test message sent to Telegram"
  else warn "Telegram test failed; check the token and chat ID in ~/.demos-monitor.env"; fi
elif [[ -n "$TG_TOKEN" ]]; then
  warn "Chat ID missing: send any message to your bot in Telegram, then run (as $NODE_USER): demos-monitor --find-chat-id"
fi

# ----------------------------------------------------------------------------- 12b. demos-update
info "12/15  Installing demos-update (keeps these tools up to date)"
cat > /usr/local/sbin/demos-update <<'DUPDATE'
#!/bin/bash
# demos-update: keeps the Demos helper tools on this VPS up to date from GitHub.
#
#   sudo demos-update                 check for new versions and install them
#   sudo demos-update --check         show what would change, change nothing; also reports new
#                                     node code. Exit status 10 = tool updates are waiting
#   sudo demos-update --status        where updates come from and when it last ran
#   sudo demos-update --auto on|off   automatic updates every 6 hours (on by default after setup)
#   sudo demos-update --rollback      put back the versions from before the last update
#
# First install on a server that was set up before demos-update existed:
#   in the Demos Network Node Launcher, choose "Check for updates"
#
# It updates only the helper tools: demos-switch, demos-mainnet, demos-monitor, demos-guard,
# demos-addons, demos-update itself, the setup script (/root/demos-node-setup.sh) and the beta mainnet
# settings (/usr/local/share/demos/). An update never stops, restarts or changes the node; the node's
# own code is updated by ./run. It also sets up demos-autostart, which starts a beta mainnet node
# again after a server reboot (off: sudo demos-autostart off). Every file is checked against SHA256SUMS, and SHA256SUMS
# against the publisher's SSH signature, before anything is replaced.
set -Eeuo pipefail

# Filled in by publish.sh; /etc/demos-update.conf can override them.
TOOLS_REPO="pallytin88/demos-node-tools"
TOOLS_BRANCH="main"
TOOLS_SIGNER="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIM08adFbiScqQbu5Z/hOUk9ZGW5GGSDp7/o/QJErNSQi"

CONF=/etc/demos-update.conf
STATE=/var/lib/demos-update
LOG=/var/log/demos-update.log
NOTIFY_ENV=""
TOOLS_BASE_URL=""      # optional mirror (or file:// for testing) instead of GitHub

# source name | installed path | mode | when: always = install if missing, exists = only update
FILES=(
  "demos-switch|/usr/local/bin/demos-switch|755|always"
  "demos-mainnet|/usr/local/bin/demos-mainnet|755|always"
  "demos-monitor.py|/usr/local/bin/demos-monitor|755|exists"
  "demos-guard|/usr/local/sbin/demos-guard|755|exists"
  "demos-node-setup.sh|/root/demos-node-setup.sh|700|always"
  "mainnet.conf|/usr/local/share/demos/mainnet.conf|644|always"
  "mainnet_peerlist.json|/usr/local/share/demos/mainnet_peerlist.json|644|always"
  "demos-addons|/usr/local/sbin/demos-addons|755|always"
  "demos-update|/usr/local/sbin/demos-update|755|always"
)

QUIET=""
say()  { [[ -n "$QUIET" ]] || printf '%s\n' "$*"; log "$*"; }
ok()   { [[ -n "$QUIET" ]] || printf '  \033[32m✔\033[0m %s\n' "$*"; log "ok: $*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*" >&2; log "warning: $*"; }
die()  { printf '  \033[31m✘ %s\033[0m\n' "$*" >&2; log "error: $*"; notify "⚠️ demos-update on $(hostname): $*"; exit 1; }
log()  { printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$LOG" 2>/dev/null || true; }

# Safe KEY=value reader: only these keys, nothing is executed.
read_conf() {
  [[ -f "$CONF" ]] || return 0
  local line key val
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    [[ "$line" =~ ^([A-Z_]+)=(.*)$ ]] || continue
    key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
    if [[ "$val" =~ ^\'(.*)\'$ || "$val" =~ ^\"(.*)\"$ ]]; then val="${BASH_REMATCH[1]}"; fi
    [[ "$key" == TOOLS_SIGNER && -z "$val" ]] && continue   # never drop the built-in key
    case "$key" in
      TOOLS_REPO|TOOLS_BRANCH|TOOLS_SIGNER|NOTIFY_ENV|TOOLS_BASE_URL) printf -v "$key" '%s' "$val" ;;
    esac
  done < "$CONF"
}

notify() {
  local env="$NOTIFY_ENV" token chat name
  [[ -n "$env" && -r "$env" ]] || return 0
  token=$(sed -n 's/^TELEGRAM_BOT_TOKEN=//p' "$env" | tail -n1 | tr -d "\"'\r")
  chat=$(sed -n 's/^TELEGRAM_CHAT_ID=//p' "$env" | tail -n1 | tr -d "\"'\r")
  name=$(sed -n 's/^NODE_NAME=//p' "$env" | tail -n1 | tr -d "\"'\r")
  [[ -n "$token" && -n "$chat" ]] || return 0
  local text="${1//$(hostname)/${name:-$(hostname)}}"
  curl -fsS --max-time 15 "https://api.telegram.org/bot$token/sendMessage" \
    --data-urlencode "chat_id=$chat" --data-urlencode "text=$text" >/dev/null 2>&1 || true
}

hash_of() { sha256sum "$1" 2>/dev/null | cut -c1-64; }

check_file() {  # check_file SOURCE_NAME PATH: syntax check by file type
  case "$1" in
    *.py) python3 -I -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' "$2" ;;
    *.json) python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$2" ;;
    *.conf) ! grep -q $'\r' "$2" ;;
    *) bash -n "$2" ;;
  esac
}

timer_units() {
  cat > /etc/systemd/system/demos-update.service <<'EOF'
[Unit]
Description=Update the Demos helper tools from GitHub
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/demos-update --quiet
EOF
  cat > /etc/systemd/system/demos-update.timer <<'EOF'
[Unit]
Description=Update check for the Demos helper tools (every 6 hours and after every restart)

[Timer]
OnBootSec=5min
OnCalendar=*-*-* 00/6:00:00
RandomizedDelaySec=30min
Persistent=true

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
}

set_auto() {
  case "$1" in
    on)  timer_units; systemctl enable --now demos-update.timer >/dev/null 2>&1
         ok "Automatic updates on: checked every 6 hours and after every restart" ;;
    off) systemctl disable --now demos-update.timer >/dev/null 2>&1 || true
         ok "Automatic updates off. Run 'sudo demos-update' to update by hand." ;;
    *)   die "Use --auto on or --auto off" ;;
  esac
}

write_conf() {
  local env="$NOTIFY_ENV"
  if [[ -z "$env" ]]; then
    for f in /home/*/.demos-monitor.env; do [[ -f "$f" ]] && { env="$f"; break; }; done
  fi
  cat > "$CONF" <<EOF
# demos-update settings (see: demos-update --help)
TOOLS_REPO=$TOOLS_REPO
TOOLS_BRANCH=$TOOLS_BRANCH
TOOLS_SIGNER=$TOOLS_SIGNER
# Telegram settings used for update messages (the monitor's file)
NOTIFY_ENV=$env
EOF
  chmod 644 "$CONF"
  NOTIFY_ENV="$env"
}

status() {
  echo "  Updates from : signed releases (branch $TOOLS_BRANCH)${TOOLS_BASE_URL:+  mirror: $TOOLS_BASE_URL}"
  if [[ -n "$TOOLS_SIGNER" ]]; then echo "  Signed by    : ${TOOLS_SIGNER:0:28}...${TOOLS_SIGNER: -12}"
  else echo "  Signed by    : (no signer set: updates are refused)"; fi
  echo "  Installed    : $(cat "$STATE/commit" 2>/dev/null || echo unknown) (serial $(cat "$STATE/serial" 2>/dev/null || echo none))"
  echo "  Last check   : $(cat "$STATE/last-check" 2>/dev/null || echo never)"
  if systemctl is-enabled demos-update.timer >/dev/null 2>&1; then
    echo "  Automatic    : on (next: $(systemctl show demos-update.timer -p NextElapseUSecRealtime --value 2>/dev/null || echo '?'))"
  else echo "  Automatic    : off"; fi
  echo "  Log          : $LOG"
}

# New commits for the node itself (reported only; the node updates its own code when it starts)
node_code_status() {
  local d owner branch behind
  for d in /home/*/node; do
    [[ -d "$d/.git" ]] || continue
    owner="$(stat -c %U "$d")"
    branch="$(runuser -u "$owner" -- git -C "$d" branch --show-current 2>/dev/null || true)"
    if ! timeout 60 runuser -u "$owner" -- git -C "$d" fetch -q origin 2>/dev/null; then
      echo "  Node code ($d): couldn't reach the node repository to check"
      continue
    fi
    # beta mainnet: compare with what the node is running, which can be older than the files
    local from=HEAD port="" running=""
    port="$(sed -n 's/^EXPOSED_URL=.*:\(5455[0-9]\)[^0-9]*$/\1/p' "$d/.env" 2>/dev/null | tail -n1)"
    if [[ -n "$port" ]]; then
      running="$(curl -s -m 8 -X POST "http://localhost:$port" -H 'Content-Type: application/json' \
        -d '{"method":"nodeCall","params":[{"message":"getNetworkInfo","data":{},"muid":"u"}]}' 2>/dev/null \
        | grep -oE '"commit":"[0-9a-f]{40}"' | head -n1 | cut -d'"' -f4)" || true
      [[ -n "$running" ]] && from="$running"
    fi
    behind="$(runuser -u "$owner" -- git -C "$d" rev-list --count "$from..@{u}" 2>/dev/null || echo '?')"
    if [[ "$behind" == 0 ]]; then
      echo "  Node code ($d, branch ${branch:-?}): up to date"
    elif [[ "$behind" == "?" ]]; then
      echo "  Node code ($d, branch ${branch:-?}): no upstream branch to compare with"
    else
      echo "  Node code ($d, branch ${branch:-?}): $behind new commit(s) from the Demos team"
      echo "    $(runuser -u "$owner" -- git -C "$d" log -1 --format='newest: %s (%cs)' '@{u}' 2>/dev/null)"
      if [[ -n "$port" ]]; then
        echo "    When the team says to update: launcher option 2, then 'Node Update (from DEMOS Team)'."
      else
        echo "    To get them: stop the node (Ctrl+C in byobu) and start it again with ~/start-node.sh"
      fi
    fi
  done
  return 0
}

# Lets each node user run ONLY "demos-update --quiet" and "--check" without a password, so the
# Demos Network Node Launcher can update a whole fleet without asking for each server's password.
ensure_sudoers() {
  local f=/etc/sudoers.d/demos-update users="" d u tmp
  for d in /home/*/node; do
    [[ -d "$d" ]] || continue
    u="$(stat -c %U "$d")"; [[ "$u" != root && "$u" != UNKNOWN ]] && users="$users $u"
  done
  users="$(echo "$users" | xargs -n1 2>/dev/null | sort -u | xargs)"
  [[ -n "$users" ]] || return 0
  tmp="$(mktemp)"
  {
    echo "# Written by demos-update: the Demos Network Node Launcher can update this node without a password."
    for u in $users; do
      echo "$u ALL=(root) NOPASSWD: /usr/local/sbin/demos-update --quiet, /usr/local/sbin/demos-update --check"
    done
  } > "$tmp"
  if cmp -s "$tmp" "$f" 2>/dev/null; then rm -f "$tmp"; return 0; fi
  if command -v visudo >/dev/null && visudo -cf "$tmp" >/dev/null 2>&1; then
    install -m 440 -o root -g root "$tmp" "$f"; log "sudo rule for launcher updates: $users"
  fi
  rm -f "$tmp"
  return 0
}

# Start on boot (beta mainnet). The team's Docker settings leave the node stopped after a reboot;
# demos-autostart brings back a node that was running before it. Turn off: sudo demos-autostart off
ensure_autostart() {
  command -v docker >/dev/null && command -v python3 >/dev/null && compgen -G '/home/*/node' >/dev/null || return 0
  local bin=/usr/local/sbin/demos-autostart units=/etc/systemd/system tmp
  tmp="$(mktemp)"
  cat > "$tmp" <<'DAUTO'
#!/usr/bin/env python3
"""demos-autostart: starts a beta mainnet node again after the server reboots.

  sudo demos-autostart status     what it remembers
  sudo demos-autostart off | on   never start anything, or go back to normal

Runs every minute. It only starts a node that was running just before the reboot, once, and not if
this server's address changed or the network shows the same node key running somewhere else.
A node you stopped, or one that stopped by itself, stays stopped.
"""
import json, os, pwd, re, shlex, subprocess, sys, time, urllib.parse, urllib.request

STATE = "/var/lib/demos-autostart"
NAME = re.compile(r"demos-node_(5455[0-9])")
TRIES = 10   # minutes to wait for the network before giving up


def sh(*cmd, timeout=60):
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)


def boot_id():
    with open("/proc/sys/kernel/random/boot_id") as fh:
        return fh.read().strip()


def stopping():
    return sh("systemctl", "is-system-running").stdout.strip() == "stopping"


def my_ip():
    found = re.search(r"\bsrc (\S+)", sh("ip", "-4", "route", "get", "1.1.1.1").stdout)
    return found.group(1) if found else None


def containers():
    """{name: (running, node folder)} of mainnet node containers, or None if Docker isn't ready."""
    out = sh("docker", "ps", "-a", "--format",
             '{{.Names}}\t{{.State}}\t{{.Label "com.docker.compose.project.working_dir"}}')
    if out.returncode != 0:
        return None
    rows = (line.split("\t") for line in out.stdout.splitlines())
    return {r[0]: (r[1] == "running", r[2]) for r in rows if len(r) == 3 and NAME.fullmatch(r[0])}


def read_json(url, body=None):
    data = json.dumps(body).encode() if body else None
    req = urllib.request.Request(url, data=data,
                                 headers={"Content-Type": "application/json", "User-Agent": "demos-autostart"})
    with urllib.request.urlopen(req, timeout=10) as resp:
        return json.loads(resp.read(5_000_000))


def exposed_url(folder):
    try:
        with open(os.path.join(folder, ".env")) as fh:
            found = [l.split("=", 1)[1].strip().strip("'\"") for l in fh if l.startswith("EXPOSED_URL=")]
        return found[-1].rstrip("/").lower() if found else ""
    except (OSError, UnicodeError):
        return ""


def node_call(base, message):
    return read_json(base, {"method": "nodeCall", "params": [{"message": message, "data": {}, "muid": "a"}]})["response"]


def peer_urls(peers):
    return [str((p.get("connection") or {}).get("string", "")).rstrip("/").lower() for p in peers]


def bootstrap_urls(folder):
    """The nodes named in this node's own peer list."""
    try:
        with open(os.path.join(folder, "demos_peerlist.json")) as fh:
            found = [v.get("url") if isinstance(v, dict) else v for v in json.load(fh).values()]
        return [str(u).rstrip("/").lower() for u in found if str(u).startswith("http")]
    except (OSError, ValueError, AttributeError):
        return []


def running_elsewhere(address, url, others):
    """The other URL that other nodes list for this node key, "" if none, None if none can be asked."""
    answered = 0
    # addresses come from other nodes: web ones only (never file:// and the like)
    for base in [u for u in dict.fromkeys(others) if u.startswith(("http://", "https://")) and u != url][:8]:
        try:
            peers = node_call(base, "getPeerlist")
            for peer, other in zip(peers, peer_urls(peers)):
                if str(peer.get("identity", "")).lower() == address.lower() and other and other != url:
                    return other
            answered += 1
        except (OSError, ValueError, KeyError, TypeError, AttributeError):
            continue
    return "" if answered else None


def path(name):
    return os.path.join(STATE, name + ".json")


def load(name):
    try:
        with open(path(name)) as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return {}


def save(name, rec):
    with open(path(name) + ".tmp", "w") as fh:
        json.dump(rec, fh)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(path(name) + ".tmp", path(name))


def notify(folder, text):
    print(text, flush=True)
    try:
        home = pwd.getpwuid(os.stat(folder).st_uid).pw_dir
        cfg = {}
        with open(os.path.join(home, ".demos-monitor.env")) as fh:
            for line in fh:
                if "=" in line and not line.startswith("#"):
                    key, value = line.strip().split("=", 1)
                    cfg[key] = value.strip("'\"")
        read_json(f"https://api.telegram.org/bot{cfg['TELEGRAM_BOT_TOKEN']}/sendMessage",
                  {"chat_id": cfg["TELEGRAM_CHAT_ID"],
                   "text": f"Demos node {cfg.get('NODE_NAME') or os.uname().nodename}: {text}"})
    except (OSError, ValueError, KeyError, UnicodeError):
        pass


def window_script(name, folder):
    """What the byobu window runs: the node's log, where Ctrl+C stops the node as it did before."""
    port = NAME.fullmatch(name).group(1)
    return f"""echo 'Started again after a reboot. This is the node log.'
echo 'Ctrl+C STOPS the node. To leave it running, press F6.'
stop=
trap 'stop=1' INT
docker logs -f --tail 100 {name}
if [ -n "$stop" ]; then
  trap '' INT
  echo; echo 'Stopping the node...'
  if cd {shlex.quote(folder)} && ./run --docker --port {port} stop; then
    echo 'Node stopped. Start it again with:  ~/start-mainnet.sh'
  else
    echo 'It may still be running. Check with:  demos-mainnet status'
  fi
fi
trap - INT
exec bash"""


def open_window(name, owner, folder):
    """A byobu window on the node, so logging in and typing byobu shows it."""
    show = window_script(name, folder)
    try:
        # its own scope: otherwise systemd closes the window when this check finishes
        sh("systemd-run", "--scope", "--quiet", "--collect",
           "runuser", "-u", owner.pw_name, "--", "env", "-i",
           f"HOME={owner.pw_dir}", f"USER={owner.pw_name}", f"LOGNAME={owner.pw_name}", "SHELL=/bin/bash",
           "LANG=C.UTF-8", "TERM=xterm-256color", "PATH=/usr/local/bin:/usr/bin:/bin",
           "byobu", "new-session", "-d", "-s", "demos-node", "-c", owner.pw_dir, show)
    except (OSError, subprocess.TimeoutExpired):
        pass   # the node runs either way


def start(name, folder):
    """The team's "start": the same containers and image as before, nothing rebuilt or copied."""
    owner = pwd.getpwuid(os.stat(folder).st_uid)
    command = f"cd {shlex.quote(folder)} && ./run --docker --port {NAME.fullmatch(name).group(1)} start"
    try:
        # no login shell: a profile that opens byobu would hang here
        sh("runuser", "-u", owner.pw_name, "--", "env", f"HOME={owner.pw_dir}", f"USER={owner.pw_name}",
           "bash", "-c", command, timeout=600)
    except subprocess.TimeoutExpired:
        return False
    time.sleep(60)
    up = (containers() or {}).get(name, (False, ""))[0]
    if up:
        open_window(name, owner, folder)
    return up


def after_reboot(name, rec, folder, boot):
    """One attempt to bring back a node that was running before this boot."""
    ip = my_ip()
    other = None
    if ip and rec.get("address"):
        other = running_elsewhere(rec["address"], rec.get("url", ""), bootstrap_urls(folder) + rec.get("peers", []))
    if rec.get("address") and (ip is None or other is None):
        rec["tries"] = rec.get("tries", 0) + 1 if rec.get("try_boot") == boot else 1
        rec["try_boot"] = boot
        if rec["tries"] < TRIES:
            return save(name, rec)   # the network isn't reachable yet: ask again next minute
    rec["state"] = "attempted"       # saved first: never a second attempt
    save(name, rec)
    reason = None
    if not rec.get("address"):
        reason = "its node address was never recorded"
    elif ip is None or other is None:
        reason = "the network couldn't be reached to check that this key isn't running elsewhere"
    elif ip != rec.get("ip") or exposed_url(folder) != rec.get("url"):
        reason = "this server's address changed"
    elif other:
        reason = f"this node key is listed at {other}. Running one key twice gets a validator punished"
    if reason:
        return notify(folder, f"the server restarted and the node was NOT started: {reason}.")
    if start(name, folder):
        notify(folder, "the server restarted and the node has been started again. Type byobu to see it (Ctrl+C there stops the node, F6 leaves it).")
    else:
        notify(folder, "the server restarted and the node could NOT be started. Run:  ~/start-mainnet.sh -d")


def tick():
    if os.path.exists(os.path.join(STATE, "off")) or stopping():
        return
    found = containers()
    if found is None or stopping():
        return
    boot = boot_id()
    known = {f[:-5] for f in os.listdir(STATE) if f.endswith(".json") and NAME.fullmatch(f[:-5])}
    for name in sorted(known | set(found)):
        running, folder = found.get(name, (False, ""))
        rec = load(name)
        if running:
            if not os.path.isabs(folder):
                continue
            port = NAME.fullmatch(name).group(1)
            try:
                rec["address"] = str(read_json(f"http://localhost:{port}/publickey"))
                peers = node_call(f"http://localhost:{port}", "getPeerlist")
                rec["peers"] = [u for p, u in zip(peers, peer_urls(peers))
                                if u and p.get("identity") != rec["address"]][:8] or rec.get("peers", [])
            except (OSError, ValueError, KeyError, TypeError, AttributeError):
                pass                  # still booting: keep what we had
            rec.update(state="running", boot=boot, ip=my_ip() or rec.get("ip"), url=exposed_url(folder))
            save(name, rec)
        elif rec.get("state") == "running":
            if stopping():
                return
            if rec.get("boot") == boot or name not in found or not os.path.isfile(os.path.join(folder, "run")):
                rec["state"] = "stopped"
                save(name, rec)
            else:
                after_reboot(name, rec, folder, boot)


def main():
    action = sys.argv[1] if len(sys.argv) > 1 else "status"
    if os.geteuid() != 0:
        sys.exit("Run it with sudo:  sudo demos-autostart " + action)
    os.makedirs(STATE, mode=0o700, exist_ok=True)
    if action == "tick":
        tick()
    elif action == "off":
        for f in os.listdir(STATE):
            os.remove(os.path.join(STATE, f))
        open(os.path.join(STATE, "off"), "w").close()
        print("Start on boot is off: after a reboot, start the node yourself.")
    elif action == "on":
        if os.path.exists(os.path.join(STATE, "off")):
            os.remove(os.path.join(STATE, "off"))
        print("Start on boot is on. A running node is noted within a minute.")
    elif action == "status":
        print("Start on boot: " + ("off" if os.path.exists(os.path.join(STATE, "off")) else "on"))
        for f in sorted(os.listdir(STATE)):
            if f.endswith(".json"):
                rec = load(f[:-5])
                print(f"  {f[:-5]}: last seen {rec.get('state', '?')}  {rec.get('address', '')}")
    else:
        sys.exit("Use: demos-autostart status | on | off")


if __name__ == "__main__":
    main()
DAUTO
  if ! cmp -s "$tmp" "$bin"; then install -m 755 -o root -g root "$tmp" "$bin.new" && mv -f "$bin.new" "$bin"; fi
  rm -f "$tmp"
  [[ -f "$units/demos-autostart.timer" ]] && systemctl is-enabled --quiet demos-autostart.timer 2>/dev/null && return 0
  cat > "$units/demos-autostart.service" <<'EOF'
[Unit]
Description=Start the Demos node again after a reboot
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/demos-autostart tick
TimeoutStartSec=20min
SyslogLevel=notice
LogLevelMax=notice
EOF
  cat > "$units/demos-autostart.timer" <<'EOF'
[Unit]
Description=Watch the Demos node so it can be started again after a reboot

[Timer]
OnBootSec=30s
OnUnitInactiveSec=60s
AccuracySec=5s

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload && systemctl enable --now demos-autostart.timer >/dev/null 2>&1 \
    && log "start on boot installed for beta mainnet nodes" || warn "Couldn't set up start on boot."
  return 0
}

rollback() {
  local prev="$STATE/previous" n=0
  [[ -d "$prev" ]] && compgen -G "$prev/*" >/dev/null || die "No earlier versions saved yet."
  local entry src dest mode when
  for entry in "${FILES[@]}"; do
    IFS='|' read -r src dest mode when <<< "$entry"
    [[ -f "$prev/$src" ]] || continue
    install -D -m "$mode" "$prev/$src" "$dest.tmp.$$" && mv -f "$dest.tmp.$$" "$dest"
    ok "Restored $dest"; n=$((n+1))
  done
  rm -f "$STATE/serial"
  ok "$n file(s) restored. Automatic updates may install the newer versions again: use --auto off to stop that."
}

# ----------------------------------------------------------------------------- main
MODE=update; AUTO_ARG=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) MODE=check ;;
    --status) MODE=status ;;
    --quiet) QUIET=1 ;;
    --install) MODE=install ;;
    --rollback) MODE=rollback ;;
    --auto) MODE=auto; AUTO_ARG="${2:-}"; shift ;;
    --no-auto) NO_AUTO=1 ;;
    -h|--help) sed -n '2,21p' "$0" 2>/dev/null | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "Unknown option: $1 (see --help)" ;;
  esac
  shift
done

[[ $EUID -eq 0 ]] || { echo "Run it with sudo:  sudo demos-update $*"; exit 1; }
mkdir -p "$STATE"
read_conf
[[ "$TOOLS_REPO" == YOUR-GITHUB-NAME/* && -z "$TOOLS_BASE_URL" ]] && die "No GitHub repository is set. Put TOOLS_REPO=owner/repo in $CONF."

case "$MODE" in
  status) status; exit 0 ;;
  auto) set_auto "$AUTO_ARG"; exit 0 ;;
  rollback) rollback; exit 0 ;;
  install) write_conf ;;
esac

ensure_sudoers
[[ "$MODE" == check ]] || ensure_autostart || true   # never let it stop an update
if systemctl is-enabled --quiet demos-update.timer 2>/dev/null && ! grep -qsF 'OnCalendar=*-*-* 00/6:00:00' /etc/systemd/system/demos-update.timer; then
  timer_units; systemctl restart demos-update.timer 2>/dev/null || true
  log "timer updated: now checks every 6 hours and after every restart"
fi

exec 9>/run/demos-update.lock
flock -n 9 || die "Another demos-update is running."
command -v curl >/dev/null || die "curl is missing: sudo apt install curl"

# Pin one commit, so every file comes from the same version (raw files are cached for minutes).
COMMIT=""
if [[ -n "$TOOLS_BASE_URL" ]]; then
  BASE="$TOOLS_BASE_URL"; COMMIT="mirror"
else
  COMMIT=$(curl -fsS --max-time 20 -H 'Accept: application/vnd.github.sha' \
           "https://api.github.com/repos/$TOOLS_REPO/commits/$TOOLS_BRANCH" 2>/dev/null || true)
  [[ "$COMMIT" =~ ^[0-9a-f]{40}$ ]] || COMMIT="$TOOLS_BRANCH"
  BASE="https://raw.githubusercontent.com/$TOOLS_REPO/$COMMIT"
fi

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fetch() { curl -fsSL --retry 3 --max-time 120 -o "$TMP/$1" "$BASE/$1"; }

fetch SHA256SUMS || die "Couldn't download the update list ($TOOLS_BRANCH). Check that this server can reach github.com."
[[ -n "$TOOLS_SIGNER" ]] || die "No signing key is set: refusing to install unverified files."
fetch SHA256SUMS.sig || die "SHA256SUMS.sig is missing in the repository: refusing to update unsigned files."
printf 'demos-tools %s\n' "$TOOLS_SIGNER" > "$TMP/allowed_signers"
ssh-keygen -Y verify -f "$TMP/allowed_signers" -I demos-tools -n demos-tools \
    -s "$TMP/SHA256SUMS.sig" < "$TMP/SHA256SUMS" >/dev/null 2>&1 \
    || die "SIGNATURE CHECK FAILED for SHA256SUMS: nothing was changed. The files on GitHub were not signed by the expected key."
ok "Signature checked"

SERIAL=$(sed -n 's/^# serial \([0-9][0-9]*\).*/\1/p' "$TMP/SHA256SUMS" | head -n1)
OLD_SERIAL=$(cat "$STATE/serial" 2>/dev/null || echo 0)
if [[ -n "$SERIAL" && "$SERIAL" -lt "$OLD_SERIAL" ]]; then
  die "The published version ($SERIAL) is older than the installed one ($OLD_SERIAL): refusing to go back. Use --rollback to downgrade on purpose."
fi

CHANGED=(); NEW=(); entry=""
for entry in "${FILES[@]}"; do
  IFS='|' read -r src dest mode when <<< "$entry"
  want=$(awk -v f="$src" '$0 !~ /^#/ && $2 == f {print $1; exit}' "$TMP/SHA256SUMS")
  [[ -n "$want" ]] || continue
  [[ -e "$dest" || "$when" == always ]] || continue
  [[ "$(hash_of "$dest")" == "$want" ]] && continue
  fetch "$src" || die "Couldn't download $src."
  [[ "$(hash_of "$TMP/$src")" == "$want" ]] || die "CHECKSUM MISMATCH for $src: nothing was changed."
  check_file "$src" "$TMP/$src" || die "$src failed its syntax check: nothing was changed."
  CHANGED+=("$entry")
  NEW+=("${dest##*/}")
done

date '+%F %T' > "$STATE/last-check"
if [[ ${#CHANGED[@]} -eq 0 ]]; then
  ok "Helper tools are up to date ($COMMIT)"
  [[ "$MODE" == check ]] && { node_code_status; exit 0; }
  [[ -n "$SERIAL" ]] && echo "$SERIAL" > "$STATE/serial"
  [[ "$MODE" == install && -z "${NO_AUTO:-}" ]] && set_auto on
  exit 0
fi

if [[ "$MODE" == check ]]; then
  echo "  New versions available (${COMMIT:0:12}):"
  for e in "${CHANGED[@]}"; do IFS='|' read -r src dest _ _ <<< "$e"; echo "    $dest"; done
  echo "  Install them with:  sudo demos-update"
  node_code_status
  exit 10
fi

# Replace each file atomically (rename), keeping the old one for --rollback.
rm -rf "$STATE/previous.new"; mkdir -p "$STATE/previous.new"
for e in "${CHANGED[@]}"; do
  IFS='|' read -r src dest mode _ <<< "$e"
  [[ -f "$dest" ]] && cp -p "$dest" "$STATE/previous.new/$src"
done
for e in "${CHANGED[@]}"; do
  IFS='|' read -r src dest mode _ <<< "$e"
  install -D -m "$mode" "$TMP/$src" "$dest.tmp.$$"
  mv -f "$dest.tmp.$$" "$dest"
  ok "Updated $dest"
done
if compgen -G "$STATE/previous.new/*" >/dev/null; then
  rm -rf "$STATE/previous"; mv "$STATE/previous.new" "$STATE/previous"
else rm -rf "$STATE/previous.new"; fi
[[ -n "$SERIAL" ]] && echo "$SERIAL" > "$STATE/serial"
echo "$COMMIT" > "$STATE/commit"
log "updated to $COMMIT: ${NEW[*]}"
notify "🔄 Demos tools updated on $(hostname): ${NEW[*]}"
ok "${#CHANGED[@]} file(s) updated. The node itself was not touched."

[[ "$MODE" == install && -z "${NO_AUTO:-}" ]] && set_auto on
# What a new updater sets up (timers, start on boot) only happens when it runs: run it once now
if [[ " ${NEW[*]} " == *" demos-update "* && -z "${DEMOS_UPDATE_AGAIN:-}" ]]; then
  flock -u 9
  DEMOS_UPDATE_AGAIN=1 /usr/local/sbin/demos-update --quiet || warn "The new updater will finish its setup at the next check."
fi
exit 0
DUPDATE
chmod 755 /usr/local/sbin/demos-update
mkdir -p /usr/local/share/demos
if [[ $TOOLS_SET == yes ]]; then
  cat > /etc/demos-update.conf <<EOF
# demos-update settings (see: demos-update --help)
TOOLS_REPO=$TOOLS_REPO
TOOLS_BRANCH=$TOOLS_BRANCH
TOOLS_SIGNER=$TOOLS_SIGNER
# Telegram settings used for update messages (the monitor's file)
NOTIFY_ENV=$MON_CFG
EOF
  chmod 644 /etc/demos-update.conf
  # Brings the mainnet settings and anything newer than this script; never fatal for the setup
  if /usr/local/sbin/demos-update --quiet; then ok "Helper tools are up to date"
  else warn "Couldn't check for tool updates now; it will try again later (sudo demos-update)"; fi
  if [[ $AUTO_UPDATE == yes ]]; then /usr/local/sbin/demos-update --auto on || warn "Couldn't turn on automatic updates"
  else systemctl disable --now demos-update.timer >/dev/null 2>&1 || true; ok "Tool updates by hand: sudo demos-update"; fi
else
  ok "demos-update installed (no GitHub repository set in this script: updates by hand)"
fi

# ----------------------------------------------------------------------------- 13. firewall
info "13/15  Firewall (UFW + early demos-guard filter)"
ufw default deny incoming
ufw default allow outgoing
ufw limit "$SSH_PORT/tcp"
[[ "$CURRENT_SSH_PORT" != "$SSH_PORT" ]] && ufw allow "$CURRENT_SSH_PORT/tcp"   # keep current session safe
ufw allow "$NODE_PORT/tcp"
if [[ "$OPEN_OMNI" == "yes" ]]; then ufw allow "$OMNI_PORT/tcp"; ufw allow "$GOSSIP_PORT/tcp"; fi

# Make UFW filter traffic to Docker containers too (rules from the ufw-docker
# project). After this, a container port is only reachable from the internet if
# it is allowed with:  ufw route allow proto tcp from any to any port <container-port>
if ! grep -q '^# BEGIN UFW AND DOCKER' /etc/ufw/after.rules; then
  cp /etc/ufw/after.rules "/etc/ufw/after.rules.bak.$(date +%s)"
  cat >> /etc/ufw/after.rules <<'UFWDOCKER'

# BEGIN UFW AND DOCKER
*filter
:ufw-user-forward - [0:0]
:ufw-docker-logging-deny - [0:0]
:DOCKER-USER - [0:0]
-A DOCKER-USER -j ufw-user-forward

-A DOCKER-USER -j RETURN -s 10.0.0.0/8
-A DOCKER-USER -j RETURN -s 172.16.0.0/12
-A DOCKER-USER -j RETURN -s 192.168.0.0/16

-A DOCKER-USER -p udp -m udp --sport 53 --dport 1024:65535 -j RETURN

-A DOCKER-USER -j ufw-docker-logging-deny -p tcp -m tcp --tcp-flags FIN,SYN,RST,ACK SYN -d 192.168.0.0/16
-A DOCKER-USER -j ufw-docker-logging-deny -p tcp -m tcp --tcp-flags FIN,SYN,RST,ACK SYN -d 10.0.0.0/8
-A DOCKER-USER -j ufw-docker-logging-deny -p tcp -m tcp --tcp-flags FIN,SYN,RST,ACK SYN -d 172.16.0.0/12
-A DOCKER-USER -j ufw-docker-logging-deny -p udp -m udp --dport 0:32767 -d 192.168.0.0/16
-A DOCKER-USER -j ufw-docker-logging-deny -p udp -m udp --dport 0:32767 -d 10.0.0.0/8
-A DOCKER-USER -j ufw-docker-logging-deny -p udp -m udp --dport 0:32767 -d 172.16.0.0/12

-A DOCKER-USER -j RETURN

-A ufw-docker-logging-deny -m limit --limit 3/min --limit-burst 10 -j LOG --log-prefix "[UFW DOCKER BLOCK] "
-A ufw-docker-logging-deny -j DROP

COMMIT
# END UFW AND DOCKER
UFWDOCKER
  ok "UFW now also controls traffic to Docker containers"
else
  ok "UFW-Docker rules already present"
fi

ufw --force enable
ufw reload
ok "UFW enabled: SSH $SSH_PORT, node $NODE_PORT$([[ $OPEN_OMNI == yes ]] && echo ", OmniProtocol $OMNI_PORT, gossip $GOSSIP_PORT")"
if iptables -S DOCKER-USER 2>/dev/null | grep -q 'ufw-user-forward'; then
  ok "Docker traffic goes through UFW (DOCKER-USER chain active)"
else
  warn "DOCKER-USER rules not active yet; they will be after a reboot (check: sudo iptables -S DOCKER-USER)"
fi

# Early filter: nftables chain at prerouting priority -110, before Docker's NAT
# (-100), so unauthorised traffic never reaches a container. Own table only.
apt-get install -y nftables >/dev/null
cat > /usr/local/sbin/demos-guard <<'DGUARD'
#!/usr/bin/env bash
# =============================================================================
#  demos-guard: early firewall for a Demos node (nftables, prerouting priority -110)
#
#  Drops new incoming connections on the public interface BEFORE Docker's
#  destination NAT (priority -100) can forward them to a container, unless the
#  port is on the allowlist. Works alongside UFW; never touches Docker's or
#  UFW's rules (it only manages its own table, inet demos_guard).
#
#  Settings: /etc/demos-guard.conf      Rules generated to: /etc/demos-guard.nft
#
#  Usage (as root / with sudo):
#    demos-guard status            show settings, allowed ports and drop counters
#    demos-guard allow PORT        allow new incoming TCP connections to PORT
#    demos-guard remove PORT       stop allowing PORT
#    demos-guard apply             (re)load the rules from the settings file
#    demos-guard off               remove the filter until the next apply/boot
#    demos-guard safe-apply [SEC]  apply, then undo after SEC seconds (default 120)
#                                  unless you run:  demos-guard confirm
# =============================================================================
set -Eeuo pipefail

CONF=/etc/demos-guard.conf
RULES=/etc/demos-guard.nft
ROLLBACK_PID=/run/demos-guard-rollback.pid

die() { echo "demos-guard: $*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "run with sudo"
[[ -f "$CONF" ]] || die "settings file $CONF not found"

# shellcheck disable=SC1090
load_conf() { PUBLIC_IFACE=""; TCP_PORTS=""; UDP_PORTS=""; . "$CONF"; }
load_conf

valid_port() { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 65535 )); }

render() {
  [[ -n "$PUBLIC_IFACE" ]] || die "PUBLIC_IFACE is empty in $CONF"
  local p tcp="" udp=""
  for p in $TCP_PORTS; do valid_port "$p" || die "bad TCP port '$p' in $CONF"; tcp+="${tcp:+, }$p"; done
  for p in $UDP_PORTS; do valid_port "$p" || die "bad UDP port '$p' in $CONF"; udp+="${udp:+, }$p"; done
  [[ -n "$tcp" ]] || die "TCP_PORTS is empty: that would block SSH"
  cat <<EOF
#!/usr/sbin/nft -f
# Generated by demos-guard from $CONF. Do not edit; use: sudo demos-guard allow|remove PORT
# Only this table is replaced; Docker's and UFW's rules are never touched.
table inet demos_guard
delete table inet demos_guard

table inet demos_guard {
    set allowed_tcp {
        type inet_service
        elements = { $tcp }
    }
$( [[ -n "$udp" ]] && printf '    set allowed_udp {\n        type inet_service\n        elements = { %s }\n    }\n' "$udp" )
    chain ingress {
        # Before Docker's destination NAT (-100): unauthorised traffic never reaches a container.
        type filter hook prerouting priority -110; policy accept;

        # Only the public interface is filtered: loopback, Docker's bridges and container
        # traffic (including containers' own outgoing connections) are left alone.
        iifname != "$PUBLIC_IFACE" accept

        ct state established,related accept
        ct state invalid drop

        # Needed for the network itself: ping, path MTU, IPv6 neighbour discovery,
        # and DHCP replies on providers that assign addresses by DHCP.
        meta l4proto { icmp, ipv6-icmp } accept
        udp dport { 68, 546 } accept

        tcp dport @allowed_tcp accept
$( [[ -n "$udp" ]] && echo '        udp dport @allowed_udp accept' )

        limit rate 3/minute burst 10 packets log prefix "[DEMOS GUARD DROP] "
        counter drop
    }
}
EOF
}

do_apply() {
  local tmp; tmp="$(mktemp)"
  render > "$tmp"
  nft -c -f "$tmp" || { rm -f "$tmp"; die "rule check failed; nothing changed"; }
  install -m 600 "$tmp" "$RULES"; rm -f "$tmp"
  nft -f "$RULES"
  echo "demos-guard: active on $PUBLIC_IFACE, TCP allowed: $TCP_PORTS${UDP_PORTS:+, UDP allowed: $UDP_PORTS}"
}

set_ports() { # set_ports KEY "value"
  local key="$1" val="$2"
  if grep -q "^$key=" "$CONF"; then sed -i "s|^$key=.*|$key=\"$val\"|" "$CONF"
  else echo "$key=\"$val\"" >> "$CONF"; fi
  load_conf
}

# SSH ports from the SSH server's own settings; if that can't be read, assume 22.
ssh_ports() { local p; p="$(sshd -T 2>/dev/null | awk '/^port /{print $2}')"; echo "${p:-22}"; }

cancel_rollback() {
  if [[ -f "$ROLLBACK_PID" ]]; then
    kill "$(cat "$ROLLBACK_PID")" 2>/dev/null || true
    rm -f "$ROLLBACK_PID"
    return 0
  fi
  return 1
}

case "${1:-status}" in
  apply) do_apply ;;
  safe-apply)
    secs="${2:-120}"
    valid_port "$secs" || die "usage: demos-guard safe-apply [SECONDS]"
    cancel_rollback || true
    do_apply
    # Undo timer in its own session, so it still runs if your SSH connection drops.
    setsid nohup bash -c "sleep $secs; nft delete table inet demos_guard 2>/dev/null; rm -f $ROLLBACK_PID" >/dev/null 2>&1 &
    echo $! > "$ROLLBACK_PID"
    echo "demos-guard: will be undone in $secs s unless you run:  sudo demos-guard confirm"
    ;;
  confirm)
    if cancel_rollback; then echo "demos-guard: kept"; else echo "demos-guard: nothing to confirm (no undo timer running)"; fi ;;
  allow|remove)
    port="${2:-}"; valid_port "$port" || die "usage: demos-guard $1 PORT"
    proto="${3:-tcp}"; [[ "$proto" == tcp || "$proto" == udp ]] || die "protocol must be tcp or udp"
    key=$([[ $proto == tcp ]] && echo TCP_PORTS || echo UDP_PORTS)
    current=" ${!key} "
    if [[ "$1" == allow ]]; then
      [[ "$current" == *" $port "* ]] && { echo "demos-guard: $proto $port already allowed"; exit 0; }
      set_ports "$key" "$(echo ${!key} "$port" | xargs -n1 | sort -n | xargs)"
    else
      if [[ $proto == tcp ]] && ssh_ports | grep -qx "$port" && [[ "${4:-}" != "--force" ]]; then
        die "port $port is your SSH port; removing it would lock you out (add --force to do it anyway)"
      fi
      set_ports "$key" "$(echo " ${!key} " | sed "s/ $port / /g" | xargs)"
    fi
    do_apply ;;
  off)
    nft delete table inet demos_guard 2>/dev/null && echo "demos-guard: removed until next apply or reboot" \
      || echo "demos-guard: was not active" ;;
  status)
    echo "Settings ($CONF): interface=$PUBLIC_IFACE  TCP=[$TCP_PORTS]  UDP=[$UDP_PORTS]"
    if nft list table inet demos_guard >/dev/null 2>&1; then
      echo "State: ACTIVE"
      nft list chain inet demos_guard ingress | grep -E 'counter packets' | sed 's/^[[:space:]]*/  dropped: /'
    else
      echo "State: NOT ACTIVE"
    fi ;;
  *) sed -n '2,20p' "$0"; exit 1 ;;
esac
DGUARD
chmod 755 /usr/local/sbin/demos-guard

PUBLIC_IFACE="$(ip route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="dev") {print $(i+1); exit}}')"
[[ -n "$PUBLIC_IFACE" ]] || PUBLIC_IFACE="$(ip -o -4 route show default | awk '{print $5; exit}')"
GUARD_TCP="$SSH_PORT $NODE_PORT"
[[ "$CURRENT_SSH_PORT" != "$SSH_PORT" ]] && GUARD_TCP="$GUARD_TCP $CURRENT_SSH_PORT"
[[ "$OPEN_OMNI" == "yes" ]] && GUARD_TCP="$GUARD_TCP $OMNI_PORT $GOSSIP_PORT"
GUARD_TCP="$(echo "$GUARD_TCP" | xargs -n1 | sort -nu | xargs)"
if [[ -f /etc/demos-guard.conf ]]; then
  ok "demos-guard settings already exist; kept (/etc/demos-guard.conf)"
  if [[ "$OPEN_OMNI" == "yes" ]]; then
    for p in "$OMNI_PORT" "$GOSSIP_PORT"; do
      grep -qE "(^|[^0-9])$p([^0-9]|$)" /etc/demos-guard.conf || { /usr/local/bin/demos-guard allow "$p" >/dev/null 2>&1 && ok "demos-guard: added peer port $p"; }
    done
  fi
else
  cat > /etc/demos-guard.conf <<EOF
# demos-guard settings (guide 2.5). Change ports with:  sudo demos-guard allow|remove PORT
PUBLIC_IFACE=$PUBLIC_IFACE
TCP_PORTS="$GUARD_TCP"
UDP_PORTS=""
EOF
fi

cat > /etc/systemd/system/demos-guard.service <<'EOF'
[Unit]
Description=Demos early ingress filter (nftables, before Docker NAT)
Wants=network-pre.target
Before=network-pre.target docker.service shutdown.target
Conflicts=shutdown.target
DefaultDependencies=no

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/demos-guard.nft
ExecStop=/usr/sbin/nft delete table inet demos_guard

[Install]
WantedBy=sysinit.target
EOF
systemctl daemon-reload

if [[ -z "$PUBLIC_IFACE" ]]; then
  warn "Could not detect the public network interface; demos-guard NOT enabled (guide 2.5)."
elif systemctl is-enabled --quiet demos-guard 2>/dev/null && nft list table inet demos_guard >/dev/null 2>&1; then
  /usr/local/sbin/demos-guard apply
  ok "demos-guard already enabled; rules reloaded"
else
  /usr/local/sbin/demos-guard safe-apply 180
  echo
  echo "  demos-guard is ON for interface $PUBLIC_IFACE (allowed TCP: $(. /etc/demos-guard.conf; echo "$TCP_PORTS"))."
  echo "  Test it now: open a NEW terminal on your computer and log in again:"
  echo "      ssh $([[ $CURRENT_SSH_PORT != 22 ]] && echo "-p $CURRENT_SSH_PORT ")root@$PUBLIC_IP"
  echo "  If you don't answer within 3 minutes, it switches itself off again."
  reply=""
  read -r -t 170 -p "  Did the new login work? [y/N]: " reply </dev/tty || true
  if [[ "$reply" =~ ^[Yy] ]]; then
    /usr/local/sbin/demos-guard confirm
    systemctl enable demos-guard >/dev/null 2>&1
    ok "demos-guard enabled; it loads at every boot, before Docker"
  else
    /usr/local/sbin/demos-guard off >/dev/null 2>&1 || true
    /usr/local/sbin/demos-guard confirm >/dev/null 2>&1 || true
    warn "demos-guard switched off and NOT enabled. Check /etc/demos-guard.conf, then: sudo demos-guard safe-apply"
  fi
fi

# ----------------------------------------------------------------------------- 14. fail2ban + updates
info "14/15  fail2ban, automatic security updates and audit logging"
[[ -f /etc/fail2ban/jail.local ]] && cp /etc/fail2ban/jail.local "/etc/fail2ban/jail.local.bak.$(date +%s)"
cat > /etc/fail2ban/jail.local <<EOF
[sshd]
enabled  = true
port     = $SSH_PORT
backend  = systemd
maxretry = 3
bantime  = 1h
findtime = 10m
EOF
systemctl enable fail2ban >/dev/null 2>&1
systemctl restart fail2ban
ok "fail2ban active for SSH port $SSH_PORT"

cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
ok "Automatic security updates enabled"

cat > /etc/sysctl.d/90-demos-hardening.conf <<'EOF'
# Demos network hardening. Docker's IP forwarding is left untouched.
net.ipv4.tcp_syncookies = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv4.icmp_echo_ignore_broadcasts = 1
kernel.dmesg_restrict = 1
kernel.kptr_restrict = 2
EOF
sysctl --system >/dev/null 2>&1 || true
ok "Safer network settings applied"

# Audit logging: records who changed or read key files, and every command run as
# root by a logged-in person (sudo). Search with: sudo ausearch -k <key> -i (guide 8.5)
apt-get install -y auditd >/dev/null
cat > /etc/audit/rules.d/demos.rules <<EOF
# Demos node audit rules (generated by demos-node-setup.sh). Keys in -k are for ausearch.
# Skip any single rule that can't load (for example a folder that doesn't exist yet).
-i

# Node identity (any read or change) and node settings
-w $NODE_DIR/.demos_identity -p rwa -k demos_identity
-w $NODE_DIR/.demos_identity_testnet -p rwa -k demos_identity
-w $NODE_DIR/.env -p wa -k demos_config
-w $NODE_DIR/demos_peerlist.json -p wa -k demos_config
-w $USER_HOME/start-node.sh -p wa -k demos_config
-w $USER_HOME/.demos-monitor.env -p wa -k demos_config

# Logins and access
-w /etc/ssh/sshd_config -p wa -k ssh_config
-w /etc/ssh/sshd_config.d/ -p wa -k ssh_config
-w /root/.ssh/ -p wa -k ssh_keys
-w $USER_HOME/.ssh/ -p wa -k ssh_keys
-w /etc/sudoers -p wa -k sudoers
-w /etc/sudoers.d/ -p wa -k sudoers
-w /etc/passwd -p wa -k accounts
-w /etc/group -p wa -k accounts
-w /etc/shadow -p wa -k accounts

# Firewall and Docker settings
-w /etc/ufw/ -p wa -k firewall
-w /etc/demos-guard.conf -p wa -k firewall
-w /etc/docker/daemon.json -p wa -k docker_config
-w /etc/systemd/system/demos-containers.slice -p wa -k docker_config

# Scheduled jobs
-w /etc/crontab -p wa -k cron
-w /etc/cron.d/ -p wa -k cron
-w /var/spool/cron/ -p wa -k cron

# Every command run as root by a logged-in person (sudo, su)
-a always,exit -F arch=b64 -S execve -F euid=0 -F auid>=1000 -F auid!=unset -k root_commands
EOF
# Keep audit logs bounded: 5 files of 20 MB, oldest rotated out
sed -i -E 's/^max_log_file *=.*/max_log_file = 20/; s/^num_logs *=.*/num_logs = 5/; s/^max_log_file_action *=.*/max_log_file_action = ROTATE/' /etc/audit/auditd.conf
systemctl enable auditd >/dev/null 2>&1
systemctl restart auditd || true
augenrules --load >/dev/null 2>&1 || true
if auditctl -l 2>/dev/null | grep -q 'demos_identity'; then
  ok "Audit logging active ($(auditctl -l | grep -c -- '-k ') rules)"
else
  warn "Audit rules not loaded yet; they will be after a reboot (check: sudo auditctl -l)"
fi

# ----------------------------------------------------------------------------- 15. ssh hardening
info "15/15  SSH hardening"
SSH_HARDENED="no"
if [[ -s "$AUTH_KEYS" ]]; then
  printf '\n\033[1;31m  !! WARNING: THIS TURNS OFF PASSWORD LOGIN OVER SSH !!\033[0m\n'
  printf '\033[1;33m'
  echo "  After this, only a computer that has your SSH key can log in to this server."
  echo "  If that computer is lost, broken or replaced and you have no copy of the key, you are"
  echo "  LOCKED OUT of SSH. The way back in is your VPS provider's web console, with your password."
  echo "  BACK UP NOW, on your own computer, both files: id_ed25519 and id_ed25519.pub"
  echo "  (Mac/Linux: ~/.ssh/   Windows: %USERPROFILE%\\.ssh\\)"
  printf '\033[0m\n'
fi
# The SSH settings that don't touch who can log in, or how. Password and root login stay as they
# are (also on a server where they were already turned off).
basic_ssh() {
  local f=/etc/ssh/sshd_config.d/01-demos-hardening.conf old rest=""
  old="$(mktemp)"
  if [[ -f "$f" ]]; then
    cp -p "$f" "$old"
    rest="$(awk '!/^[[:space:]]*#/ && NF && tolower($1)!="port" && tolower($1)!="logingracetime" && tolower($1)!="x11forwarding"' "$f")"
  else
    rm -f "$old"
  fi
  {
    echo "# Written by demos-node-setup.sh. Comments must stay on their own lines."
    echo "Port $SSH_PORT"
    echo "LoginGraceTime 30"
    echo "X11Forwarding no"
    if [[ -n "$rest" ]]; then echo "$rest"; fi
  } > "$f"
  if ! sshd -t; then
    if [[ -f "$old" ]]; then cat "$old" > "$f"; else rm -f "$f"; fi
    rm -f "$old"; warn "SSH config check failed; SSH settings were not changed."; return 0
  fi
  rm -f "$old"
  if [[ "$SSH_PORT" != "22" ]] && systemctl is-active --quiet ssh.socket 2>/dev/null; then
    systemctl disable --now ssh.socket
    systemctl enable ssh
  fi
  systemctl restart ssh
  ok "Other SSH protections applied (port $SSH_PORT, 30s login limit, no X11 forwarding)."
}
echo "  All other protections are already on. This question is only about password and root login."
echo "  You can change either one later with the launcher's 'Augment node security'."
if [[ ! -s "$AUTH_KEYS" ]]; then
  warn "$NODE_USER has no SSH key, so password and root login stay as they are."
  basic_ssh
elif ! preset_yes "$HARDEN_SSH" "Turn off root login and password logins (only $NODE_USER with its key can log in)?"; then
  warn "Password and root login left as they are."
  basic_ssh
else
  # 01- so it is read before cloud-init's 50-cloud-init.conf: sshd keeps the FIRST value it
  # reads for each setting, so a later file could otherwise switch password logins back on
  HARDEN_CONF=/etc/ssh/sshd_config.d/01-demos-hardening.conf
  rm -f /etc/ssh/sshd_config.d/99-hardening.conf
  [[ -f "$HARDEN_CONF" ]] && cp "$HARDEN_CONF" "$HARDEN_CONF.bak.$(date +%s)"
  cat > "$HARDEN_CONF" <<EOF
# Written by demos-node-setup.sh. Comments must stay on their own lines.
Port $SSH_PORT
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
MaxAuthTries 3
LoginGraceTime 30
X11Forwarding no
AllowUsers $NODE_USER
EOF
  if ! sshd -t; then
    mv "$HARDEN_CONF" "$HARDEN_CONF.invalid"
    die "SSH config check failed; hardening was NOT applied (saved as $HARDEN_CONF.invalid)."
  fi
  if [[ "$SSH_PORT" != "22" ]] && systemctl is-active --quiet ssh.socket 2>/dev/null; then
    systemctl disable --now ssh.socket
    systemctl enable ssh
  fi
  systemctl restart ssh
  SSH_HARDENED="yes"
  ok "SSH hardened. This session stays open."
  if ! grep -qx 'passwordauthentication no' <<< "$(sshd -T 2>/dev/null)"; then
    warn "Another SSH setting still allows password logins. Check: sudo sshd -T | grep -i password"
  fi
fi

# ----------------------------------------------------------------------------- beta mainnet
MOVED=no
if [[ $MAINNET_INSTALL == yes ]]; then
  info "Moving the new node to beta mainnet"
  MAINNET_CONF=/usr/local/share/demos/mainnet.conf
  if [[ -f "$MAINNET_CONF" && -f /usr/local/share/demos/mainnet_peerlist.json ]]; then
    echo "  It may ask for $NODE_USER's password (to open the mainnet ports)."
    # stdin closed on purpose: the move then runs without asking "switch now?"
    # A new node or a new identity: don't adopt (or require) a key Docker may still hold. Overwrite
    # with the same identity: hand over the old address; if none was found, carry on with a warning.
    _new=""
    if [[ -z "$EXISTING_NODE" || ( "$EXISTING_NODE" == overwrite && "$OVERWRITE_KEEP_IDENTITY" == no ) ]]; then
      _new="DEMOS_NEW_KEY=yes "
    elif [[ "$EXISTING_NODE" == overwrite ]]; then
      if [[ -n "$OLD_ADDR" ]]; then _new="DEMOS_OLD_ADDRESS=$OLD_ADDR "; else _new="DEMOS_UNVERIFIED_OK=yes "; fi
    fi
    as_user "cd ~ && ${_new}/usr/local/bin/demos-mainnet $MAINNET_CONF </dev/null" || warn "The move stopped with an error (see above)."
    NODE_HOME="$(getent passwd "$NODE_USER" | cut -d: -f6)"
    if grep -qE '^EXPOSED_URL=.*:54550' "$NODE_DIR/.env" && [[ -x "$NODE_HOME/start-mainnet.sh" ]]; then MOVED=yes; fi
  else
    warn "The beta mainnet settings weren't downloaded, so the node wasn't moved."
  fi
fi

# ----------------------------------------------------------------------------- summary
SSH_CMD="ssh $NODE_USER@$PUBLIC_IP"
if [[ "$SSH_PORT" != "22" ]]; then SSH_CMD="ssh -p $SSH_PORT $NODE_USER@$PUBLIC_IP"; fi
cat <<EOF

=============================================================================
  Setup finished.  Log: $LOG_FILE
=============================================================================

EOF
if [[ "$SSH_HARDENED" == "yes" ]]; then
  cat <<EOF
  IMPORTANT: before closing this window, open a NEW terminal on your computer
  and log in:

      $SSH_CMD

  Only close this session once that works. Root login is now disabled.
EOF
fi
if [[ "$SSH_HARDENED" != "yes" && "$CURRENT_SSH_PORT" != "$SSH_PORT" ]]; then
  cat <<EOF
  IMPORTANT: the SSH port is now $SSH_PORT. Before closing this window, open a NEW
  terminal on your computer and log in:

      $SSH_CMD
EOF
fi
if [[ "$SSH_HARDENED" == "yes" || "$CURRENT_SSH_PORT" != "$SSH_PORT" ]]; then
  [[ "$CURRENT_SSH_PORT" != "$SSH_PORT" ]] && cat <<EOF
  Once the new port works, close the old one:
      sudo ufw delete allow $CURRENT_SSH_PORT/tcp
      sudo demos-guard remove $CURRENT_SSH_PORT
EOF
fi
if [[ $MAINNET_INSTALL == yes && $MOVED == yes ]]; then
  cat <<EOF

=============================================================================
  TO RUN YOUR NODE  (beta mainnet)
=============================================================================
  1. Log in:                  $SSH_CMD
  2. Open a session:          byobu
  3. Start the node:          ~/start-mainnet.sh
                              The first start builds it: several minutes. F6 leaves it running.
  4. DEMOS NFT HOLDERS: after syncing has completed (check via TG bot: send /status,
     or use the command:  demos-mainnet status), choose 7 "Stake Node NFT" in the launcher.

  Back up your node key off this server:  ~/node/.demos_identity
  Tool updates:  sudo demos-update
=============================================================================
EOF
  exit 0
elif [[ $MAINNET_INSTALL == yes ]]; then
  cat <<EOF

=============================================================================
  THE NODE IS INSTALLED, BUT NOT ON BETA MAINNET YET
=============================================================================
  Fix what the messages above say, then in the launcher choose 8 "Move to Beta Mainnet".
  Don't start the node before that.
=============================================================================
EOF
  exit 0
fi
cat <<EOF

  Next steps (as $NODE_USER, in a new login so the docker group applies):

  1. Log in:            $SSH_CMD
  2. Check settings:    python3 -m json.tool ~/node/demos_peerlist.json   (peer list is valid)
  3. Start the node:    byobu
                        ~/start-node.sh              (the first start creates the database)
                        Detach with F6. Later restarts: ~/start-node.sh
  4. Back up identity:  copy ~/node/.demos_identity* off the server (guide 8.2)
  5. Check it works:    curl -s http://localhost:$NODE_PORT/info | python3 -m json.tool
                        (guide step 4.8 lists the expected output)

  6. Health monitor:    demos-monitor --status        (current state)
                        demos-monitor --test          (Telegram test message)
                        Settings: nano ~/.demos-monitor.env   (guide 6.7)
  7. Dashboards:        keep their ports closed; from YOUR computer open a tunnel:
                        ${SSH_CMD/ssh /ssh -L 3000:localhost:3000 -L 9090:localhost:9090 }
                        then browse http://localhost:3000 (guide 6.6)
  8. Encrypted swap:    swapon --show   should list /dev/dm-0 (after a reboot at the latest)
  9. Private ports:     sudo ss -tlnp | grep docker-proxy    every line should show 127.0.0.1
                        Early filter:  sudo demos-guard status
 10. Container limits:  systemctl status demos-containers.slice   (memory and CPU used)
 11. Audit log:         sudo ausearch -k demos_identity -i         (who read or changed the identity)
                        sudo aureport --summary                    (overview; guide 8.5)
 12. Switch version:    stop the node, then: demos-switch BRANCH   (guide 4.10)
 13. Beta mainnet:      in the launcher, choose 8 "Move to Beta Mainnet".
 14. Tool updates:      sudo demos-update --status    (where updates come from, last check)
                        sudo demos-update             (update now; the node is not touched)
                        A container that must be public (only if the Demos team says so)
                        needs ALL THREE: "0.0.0.0:PORT:PORT" in its compose file,
                        sudo ufw route allow proto tcp from any to any port PORT, and
                        sudo demos-guard allow PORT   (guide 3.1)

  Several nodes: run this script on each VPS, keep them on the same branch or commit,
  and give each its own identity (guide section 9).

  Beta mainnet: in the launcher, choose 8 "Move to Beta Mainnet".
EOF

# Printed last, so the commands to run the node are on screen when setup ends
cat <<EOF

=============================================================================
  TO RUN YOUR NODE
=============================================================================
  1. Log in:                  $SSH_CMD
  2. Open a session:          byobu
  3. Start the node:          ~/start-node.sh
  Press F6 to leave it running. To check on it:  demos-monitor --status

  4. DEMOS NFT holders: this node is on testnet. In the launcher choose 8 "Move to Beta
     Mainnet" first; after syncing has completed, choose 7 "Stake Node NFT".
=============================================================================
EOF
