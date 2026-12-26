# Demos node tools

Sets up an Ubuntu VPS (22.04, 24.04 or 26.04 LTS) as a Demos Network node, hardens it, and keeps the helper tools up to date. Nothing to download or copy by hand.

## Install a node

Run one command on **your own computer** (not on the VPS). It asks for the VPS IP and, once, the root password from your provider. Then it has the VPS download the latest setup script from this repository, checks the script's signature, and starts it.

**Windows** (Command Prompt):

```
curl -fsSLo "%TEMP%\demos-install.bat" https://raw.githubusercontent.com/pallytin88/demos-node-tools/main/demos-install.bat && "%TEMP%\demos-install.bat"
```

**Mac or Linux** (Terminal):

```
bash <(curl -fsSL https://raw.githubusercontent.com/pallytin88/demos-node-tools/main/demos-install.sh)
```

The setup runs in a tmux session on the VPS, so a dropped connection doesn't stop it. Run the same command again to reconnect. When it finishes, log in as your node user, fill in `~/node/.env` and the peer list provided by the Demos team, and start the node with `~/start-node.sh`.

## Updates

Every node checks this repository once a day and installs new versions of its helper tools. These are `demos-switch`, `demos-mainnet`, `demos-monitor`, `demos-guard`, `demos-update` and the beta mainnet settings. If Telegram alerts are set up, the node sends a message when it updates. Updates never stop, restart or change the node itself; the node's own code is updated by `./run`.

On the VPS:

| Command | What it does |
|---|---|
| `sudo demos-update --status` | Where updates come from, last check, automatic on/off |
| `sudo demos-update --check` | Shows what's new, changes nothing |
| `sudo demos-update` | Updates now |
| `sudo demos-update --auto off` | Turns automatic updates off (`on` turns them back on) |
| `sudo demos-update --rollback` | Puts back the versions from before the last update |

A server set up before `demos-update` existed can get it with one command on the VPS:

```
curl -fsSL https://raw.githubusercontent.com/pallytin88/demos-node-tools/main/demos-update | sudo bash -s -- --install
```

## How the files are protected

The servers run these tools as root, so nothing is installed unless it matches what the publisher signed:

- `SHA256SUMS` lists every file's checksum and is signed with the publisher's SSH key (`SHA256SUMS.sig`).
- The installers and `demos-update` carry the publisher's public key. They refuse files that don't match the checksums, or checksums without a valid signature. If someone got into the GitHub account but didn't have the signing key, they couldn't push changes to the servers.
- Each published version has a serial number, and servers refuse to go back to an older one.
- All files of one update come from the same commit.

**What this doesn't cover:** first installs. The install commands above (and the `demos-update --install` one-liner) download from GitHub and run before any key is on your side, so someone who took over the GitHub account could replace both the script and the key inside it. Before a first install, check that the publisher's key fingerprint is the one you were given through another channel:

```
SHA256:7CmewPo5SCOnUO1kZEHflyyh0K9FGKC+sGB5d3heIE4
```

The setup also installs software from others. It accepts Docker's and NodeSource's packages only under their expected signing keys, Bun only from a release signed with Bun's key, and `rustup-init` only if it matches a recorded checksum. This doesn't prove those vendors' releases are safe. The Demos node code, its package dependencies, Yarn and the Rust toolchain aren't checked this way.

## Publishing a new version (maintainers)

1. Edit the files in your clone of this repository.
2. On Windows, open Git Bash in the folder; on Mac or Linux, open Terminal there.
3. Run:

   ```
   bash publish.sh "what changed"
   ```

   It does the following:
   - writes the repository name and your signing key into the installers, the setup script and `demos-update`;
   - checks every script;
   - copies the standalone tools into the setup script;
   - writes and signs `SHA256SUMS`;
   - commits and pushes.

   Use `--dry-run` to check and sign without committing.

New installs use the new version at once, and existing nodes pick it up within a day. The signing key is `~/.ssh/id_ed25519` by default (use another with `PUBLISH_KEY=path`). Keep it private and backed up: if you lose it, servers will refuse new versions until each one is given the new key in `/etc/demos-update.conf`.

## Files

| File | Runs on | Purpose |
|---|---|---|
| `demos-install.bat` / `demos-install.sh` | your computer | One-command install |
| `demos-node-setup.sh` | VPS (root) | Full setup and hardening |
| `demos-update` | VPS | Signed daily updates of the tools |
| `demos-switch` | VPS | Change the node's branch, or roll back |
| `demos-mainnet` | VPS | Move a node to beta mainnet |
| `demos-monitor.py` | VPS | Telegram health alerts |
| `demos-guard` | VPS | Early nftables firewall layer |
| `demos-fleet.py` | your computer | Manage several nodes |
| `mainnet.conf`, `mainnet_peerlist.json` | VPS | Beta mainnet values from the Demos team |
| `publish.sh` | your computer | Sign and publish a new version |
