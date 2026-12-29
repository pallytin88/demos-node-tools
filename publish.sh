#!/bin/bash
# publish.sh: publish a new version of the Demos node tools to GitHub.
# Run it on YOUR computer, inside your clone of the tools repository:
#   Windows: in Git Bash    Mac/Linux: in Terminal
#
#   bash publish.sh "what changed"        check, sign, commit and push
#   bash publish.sh --dry-run             check and sign only, no commit or push
#
# What it does:
#   1. reads the GitHub repository and branch from your clone (git remote "origin")
#   2. writes them, and your signing key, into the installers, the setup script and demos-update
#   3. checks every script (syntax, line endings, embedded copies match)
#   4. writes SHA256SUMS (with a new serial number) and signs it with your SSH key
#   5. commits and pushes
# Servers with automatic updates on install the new tools within 6 hours (or at once with
# 'sudo demos-update'). New installs always get the latest version.
#
# Signing key: ~/.ssh/id_ed25519 by default; use another with  PUBLISH_KEY=~/.ssh/demos_release bash publish.sh
# Keep that key private and backed up: servers only accept files signed by it.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

die() { printf '\n  \033[31m✘ %s\033[0m\n' "$*" >&2; exit 1; }
ok()  { printf '  \033[32m✔\033[0m %s\n' "$*"; }

DRY=""; MSG=""
for a in "$@"; do
  case "$a" in
    --dry-run) DRY=1 ;;
    -h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) MSG="$a" ;;
  esac
done

# Files served from the repository. LF line endings except the Windows installer.
TOOLS=(demos-node-setup.sh demos-update demos-addons demos-switch demos-mainnet demos-monitor.py demos-guard
       demos-install.sh mainnet.conf mainnet_peerlist.json mainnet-status demos-fleet.py)
BAT=demos-install.bat
for f in "${TOOLS[@]}" "$BAT"; do [[ -f "$f" ]] || die "$f is missing in $(pwd)"; done

sha() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -c1-64; else shasum -a 256 "$1" | cut -c1-64; fi; }
edit() { # edit FILE SED_SCRIPT (portable: no sed -i)
  sed "$2" "$1" > "$1.tmp" && cat "$1.tmp" > "$1" && rm -f "$1.tmp"
}

# ---- 1. repository, branch, signing key
command -v git >/dev/null || die "git is missing. Windows: install Git for Windows and use Git Bash."
if [[ ! -d .git ]]; then
  # First publish from an unpacked folder: connect it to the GitHub repository named in the files
  R0=$(sed -n 's/^TOOLS_REPO="\(.*\)"$/\1/p' demos-update | head -n1)
  [[ "$R0" == YOUR-GITHUB-NAME/* || -z "$R0" ]] && die "This folder isn't a git clone. Clone your GitHub repository and put the files in it."
  git init -q && git symbolic-ref HEAD refs/heads/main && git remote add origin "https://github.com/$R0.git"
  ok "Connected this folder to github.com/$R0"
fi
# A brand-new repository: publish on 'main' (the links in the docs use it)
if ! git rev-parse -q --verify HEAD >/dev/null && [[ "$(git branch --show-current)" != main ]]; then
  git symbolic-ref HEAD refs/heads/main
fi
URL=$(git remote get-url origin 2>/dev/null) || die "This folder isn't a git clone with an 'origin' remote. Clone your GitHub repository and put the files in it."
REPO=$(printf '%s' "$URL" | sed -E 's#^(https://github\.com/|git@github\.com:|ssh://git@github\.com/)##; s#\.git$##; s#/$##')
[[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "origin ($URL) isn't a GitHub repository."
BRANCH=$(git branch --show-current)
[[ -n "$BRANCH" ]] || die "Not on a branch (detached HEAD). Run: git checkout main"
KEY="${PUBLISH_KEY:-$HOME/.ssh/id_ed25519}"
[[ -f "$KEY" && -f "$KEY.pub" ]] || die "Signing key $KEY (and $KEY.pub) not found. Make one: ssh-keygen -t ed25519"
SIGNER=$(cut -d' ' -f1,2 "$KEY.pub")
[[ "$SIGNER" =~ ^ssh-[a-z0-9-]+\ [A-Za-z0-9+/=]+$ ]] || die "Can't read the public key $KEY.pub"
ok "Repository github.com/$REPO, branch $BRANCH"
ok "Signing key $KEY ($(cut -c1-24 <<< "${SIGNER#* }")...)"

# Never sign commits you haven't looked at: stop if GitHub has any that this folder doesn't.
REMOTE_HEAD=$(git ls-remote --heads origin "$BRANCH") || die "Couldn't reach GitHub to compare with this folder."
if [[ -n "$REMOTE_HEAD" ]]; then
  git fetch -q origin "$BRANCH" || die "Couldn't fetch from GitHub."
  git merge-base --is-ancestor FETCH_HEAD HEAD 2>/dev/null \
    || die "GitHub has commits that aren't in this folder. If you didn't make them, secure your account. Review them first:  git log -p HEAD..origin/$BRANCH"
elif git rev-parse -q --verify "refs/remotes/origin/$BRANCH" >/dev/null; then
  die "The branch $BRANCH is gone from GitHub. Check your account before publishing."
fi

# ---- 2. line endings, then stamp repository and signer into the scripts
lf()   { awk '{sub(/\r$/,"")}1' "$1" > "$1.tmp" && cat "$1.tmp" > "$1" && rm -f "$1.tmp"; }
crlf() { awk '{sub(/\r$/,""); printf "%s\r\n", $0}' "$1" > "$1.tmp" && cat "$1.tmp" > "$1" && rm -f "$1.tmp"; }
for f in "${TOOLS[@]}"; do lf "$f"; done
for f in demos-node-setup.sh demos-update demos-addons demos-install.sh; do
  edit "$f" "s|^TOOLS_REPO=\"[^\"]*\"\$|TOOLS_REPO=\"$REPO\"|; s|^TOOLS_BRANCH=\"[^\"]*\"\$|TOOLS_BRANCH=\"$BRANCH\"|; s|^TOOLS_SIGNER=\"[^\"]*\"\$|TOOLS_SIGNER=\"$SIGNER\"|"
done
lf "$BAT"
edit "$BAT" "s|^set \"TOOLS_REPO=.*|set \"TOOLS_REPO=$REPO\"|; s|^set \"TOOLS_BRANCH=.*|set \"TOOLS_BRANCH=$BRANCH\"|; s|^set \"TOOLS_SIGNER=.*|set \"TOOLS_SIGNER=$SIGNER\"|"
crlf "$BAT"
edit demos-update "s|raw.githubusercontent.com/OWNER/REPO/main|raw.githubusercontent.com/$REPO/$BRANCH|"
for f in demos-install.sh demos-install.bat README.md; do
  [[ -f "$f" ]] && edit "$f" "s|raw.githubusercontent.com/OWNER/REPO/main|raw.githubusercontent.com/$REPO/$BRANCH|g; s|raw.githubusercontent.com/YOUR-GITHUB-NAME/demos-node-tools/main|raw.githubusercontent.com/$REPO/$BRANCH|g"
done
crlf "$BAT"
ok "Repository and signer written into the installers, setup script and demos-update"

# ---- 3. checks
for f in demos-node-setup.sh demos-update demos-addons demos-switch demos-mainnet demos-guard demos-install.sh; do
  bash -n "$f" || die "$f has a syntax error."
done
if command -v python3 >/dev/null && python3 -c 'pass' 2>/dev/null; then
  for f in demos-monitor.py demos-fleet.py; do python3 -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' "$f" || die "$f has a syntax error."; done
  python3 -c 'import json,sys; json.load(open(sys.argv[1]))' mainnet_peerlist.json || die "mainnet_peerlist.json isn't valid JSON."
else
  echo "  (python3 not found: Python files not checked)"
fi
# The setup script carries copies of these tools; they must match the standalone files.
for pair in "DSWITCH demos-switch" "DMAINNET demos-mainnet" "PYMON demos-monitor.py" "DGUARD demos-guard" "DUPDATE demos-update"; do
  set -- $pair
  awk -v m="$1" 'index($0, "<<'"'"'" m "'"'"'") {f=1; next} f && $0 == m {exit} f' demos-node-setup.sh > .embedded.tmp
  if ! cmp -s .embedded.tmp "$2"; then
    # refresh the embedded copy from the standalone file
    awk -v m="$1" -v src="$2" '
      index($0, "<<'"'"'" m "'"'"'") {print; while ((getline l < src) > 0) print l; skip=1; next}
      skip && $0 == m {skip=0}
      !skip {print}' demos-node-setup.sh > .setup.tmp
    cat .setup.tmp > demos-node-setup.sh; rm -f .setup.tmp
    ok "Updated the copy of $2 inside demos-node-setup.sh"
  fi
done
rm -f .embedded.tmp
bash -n demos-node-setup.sh || die "demos-node-setup.sh has a syntax error after refreshing its embedded tools."
if [[ -d apps ]]; then
  for f in apps/install-linux-launcher.sh apps/src/build-apps.sh apps/src/launch.sh.in; do
    [[ -f "$f" ]] && { bash -n "$f" || die "$f has a syntax error."; }
  done
  # The launcher apps pin the repository and signing key: rebuild them if either changed
  if [[ -f apps/install-linux-launcher.sh ]] && ! grep -qF "$SIGNER" apps/install-linux-launcher.sh; then
    echo "  ! The launcher apps were built for another repository or key: run  bash apps/src/build-apps.sh  and publish again."
  fi
fi
ok "All scripts checked"

# The launcher apps update themselves from these: signed like everything else, stored byte for byte
APPS=()
if [[ -d apps ]]; then
  APPS=(apps/demos-node-launcher apps/Demos-Network-Node-Launcher-Windows.exe)
  for f in "${APPS[@]}"; do
    [[ -f "$f" ]] || die "$f is missing: run  bash apps/src/build-apps.sh"
    grep -qaF "$SIGNER" "$f" && grep -qaF "$REPO" "$f" \
      || die "$f was built for another repository or key (users' apps would stop working): run  bash apps/src/build-apps.sh"
  done
  cmp -s apps/demos-node-launcher <(sed "s|@REPO@|$REPO|g; s|@BRANCH@|$BRANCH|g; s|@SIGNER@|$SIGNER|g" apps/src/launch.sh.in) \
    || die "apps/demos-node-launcher is out of date: run  bash apps/src/build-apps.sh"
fi

# ---- 4. SHA256SUMS + signature
{
  echo "# serial $(date +%s) ($(date -u '+%Y-%m-%d %H:%M UTC'))  github.com/$REPO"
  for f in "${TOOLS[@]}" "$BAT" ${APPS[@]+"${APPS[@]}"}; do echo "$(sha "$f")  $f"; done
} > SHA256SUMS
rm -f SHA256SUMS.sig
ssh-keygen -Y sign -q -f "$KEY" -n demos-tools SHA256SUMS || die "Signing failed (ssh-keygen -Y needs OpenSSH 8.1 or newer)."
printf 'demos-tools %s\n' "$SIGNER" > .allowed_signers.tmp
ssh-keygen -Y verify -f .allowed_signers.tmp -I demos-tools -n demos-tools -s SHA256SUMS.sig < SHA256SUMS >/dev/null \
  || { rm -f .allowed_signers.tmp; die "The new signature doesn't verify."; }
rm -f .allowed_signers.tmp
ok "SHA256SUMS written and signed"

# ---- 5. commit and push
# Line endings: LF for scripts, CRLF kept for the .bat, binaries stored byte for byte
touch .gitattributes
for rule in '* text eol=lf' '*.bat -text' '*.exe -text' '*.zip -text' '*.png -text' '*.ico -text' '*.icns -text' '*.syso -text'; do
  grep -qxF "$rule" .gitattributes || printf '%s\n' "$rule" >> .gitattributes
done
if [[ -n "$DRY" ]]; then
  ok "Dry run: nothing committed or pushed."
  exit 0
fi
if [[ -z "$(git config user.name || true)" || -z "$(git config user.email || true)" ]]; then
  OWNER="${REPO%%/*}"
  git config user.name "$OWNER"; git config user.email "$OWNER@users.noreply.github.com"
fi
git add -- "${TOOLS[@]}" "$BAT" SHA256SUMS SHA256SUMS.sig .gitattributes publish.sh
[[ -f README.md ]] && git add README.md
[[ -d apps ]] && git add -- apps
if git diff --cached --quiet; then ok "Nothing changed since the last publish."; exit 0; fi
git commit -q -m "${MSG:-Update Demos node tools}" && ok "Committed"
echo "  Pushing to GitHub (the first time, a GitHub sign-in window may open)..."
git push -q -u origin "$BRANCH" || die "Push failed. Check that github.com/$REPO exists and that you signed in as its owner, then run this again."
ok "Pushed to github.com/$REPO"
cat <<EOF

  Published. New installs use it right away; servers with automatic updates pick it up
  within 6 hours, or at once with:  sudo demos-update

  Install command for your users:
    Windows (Command Prompt):
      curl -fsSLo "%TEMP%\\demos-install.bat" https://raw.githubusercontent.com/$REPO/$BRANCH/demos-install.bat && "%TEMP%\\demos-install.bat"
    Mac / Linux (Terminal):
      bash <(curl -fsSL https://raw.githubusercontent.com/$REPO/$BRANCH/demos-install.sh)
EOF
