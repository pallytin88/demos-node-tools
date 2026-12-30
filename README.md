# Demos node tools

Sets up an Ubuntu VPS (22.04, 24.04 or 26.04 LTS) as a Demos Network node, hardens it, and keeps the helper tools up to date. Nothing to copy by hand.

A community tool, not made by the Demos team.

## Demos Network Node Launcher (the app)

Double-click the app on **your own computer**. Each time it starts, it downloads the latest installer from this repository and checks its signature first, so the app itself never needs updating. Then it shows a menu:

| Option | What it does |
|---|---|
| 1. Set up a node | A new VPS, or the setup again on one. If a node is already there, it asks whether to keep it, overwrite it with a fresh copy, or cancel |
| 2. Check for updates | Checks your whole fleet at once (or one node by IP): waiting tool updates and new node code. Installs the tool updates if you say yes, without asking for passwords |
| 3. Reconnect | Back to a setup that's running, after a dropped connection |
| 4. Set up Telegram Monitoring | Installs the health monitor if needed, checks your bot token, finds your chat and sends a test message. With two or more nodes in your fleet it then links them: each one alerts you if it falls behind the others and if one stops answering you get one "linked node is DOWN" message |
| 5. Add a VPS to my fleet | Adds a node to `demos-fleet/fleet.conf` in your home folder, and fetches the fleet tool |
| 6. Augment node security | Includes turning on direct login with your computer's key (no password). Pick a server from your fleet (or give its IP). It lists each protection as on or off: automatic security updates, firewall, the filter for ports Docker opens, fail2ban, safer network settings, audit logging, and password and root login over SSH. Switch any of them on or off, or turn on everything except the password and root changes. Turning off password or root login is tested from a second window and undone if the test fails |
| 7. Stake Node NFT | For a synced beta mainnet node: lists the approved NFTs in your wallet, shows how to sign, takes the pasted command and stakes |
| 8. Move to Beta Mainnet | For nodes installed on testnet or the stabilisation branch (new installs go to beta mainnet by themselves). It gets the Demos team's latest signed values, stops the old node, keeps its folder aside untouched and installs `mainbeta` fresh with the same node key. No old database, `.env` or peer list is reused |
| 9. Node dashboard | A live web page on your own computer showing every node in your fleet: online or down, block height, peers, readiness and NFT staking. "Add note" on a node records something like which VPS service it is on, and that node's Telegram messages show it too. Needs Python 3.8+. It changes nothing on your nodes, and only your computer can open it |
| 10. Back up or restore | **Back up:** saves to `demos-backups` in your home folder: the node key (encrypted on the server with your passphrase), your SSH key, your fleet list and restore instructions. **Node identity:** puts a key from a backup onto a server whose node is stopped, and keeps the key it replaces. **SSH key:** puts the backup's SSH key (and fleet list) back on your computer |
| 11. Shut down or restart a node | Choose start or shut down, then the node. Each asks for a yes and the node user's password, one server at a time (on the server: `demos-mainnet startup` and `demos-mainnet shutdown`) |
| 12. Command list | The most useful commands to type on your server (there: `demos-mainnet commands`) |
| 13. Notes for your nodes | Write something for each node, such as its VPS service. The dashboard and the node's Telegram messages show the same note, and an edit on the dashboard shows here too. Never put sensitive info in one: no passwords, seed phrases, keys or account numbers. Needs Python 3.8+ |

**Your fleet updates itself.** When the app starts and this repository has a newer version than a fleet node has, it updates that node straight away and lists the result. Nodes allow this one command without a password (`demos-update` sets up a sudo rule for exactly `demos-update --quiet` and `--check`), so nothing is asked. A node that's offline is tried again the next time you open the app.

| Your computer | Get it | First open |
|---|---|---|
| Windows 10 or 11 | [Demos-Network-Node-Launcher-Windows.exe](https://github.com/pallytin88/demos-node-tools/raw/main/apps/Demos-Network-Node-Launcher-Windows.exe) | Windows shows "Windows protected your PC": click **More info**, then **Run anyway** |
| macOS 11 or newer | [Demos-Network-Node-Launcher-macOS.zip](https://github.com/pallytin88/demos-node-tools/raw/main/apps/Demos-Network-Node-Launcher-macOS.zip): unzip it and drag the app to Applications | macOS says it can't check the app: click **Done**, open **System Settings → Privacy & Security**, scroll down and click **Open Anyway** next to the app's name, then confirm |
| Linux | In a terminal, once: `curl -fsSL https://raw.githubusercontent.com/pallytin88/demos-node-tools/main/apps/install-linux-launcher.sh \| bash` | It appears in your app menu as Demos Network Node Launcher (or run `demos-node-launcher`) |

The apps also update themselves: when a newer launcher is published, they check it against the signed list, replace themselves and carry on. They never go back to an older release, and keep the current copy if anything fails. The Mac app runs the newer version without changing the app itself (its icon stays as installed).

The warnings appear because the apps aren't signed with a paid Apple or Microsoft certificate; you only see them the first time. The apps need OpenSSH, which Windows 10/11, macOS and most Linux systems already have.

### Opening beta mainnet (maintainers)

Beta mainnet is open in the launcher (`MAINNET_OPEN=yes` in `mainnet-status`). To show option 7 as "Coming Soon!" again, set it to `no` and run `publish.sh`.

## Install a node without the app

Run one command on **your own computer** (not on the VPS). It shows the same menu as the app. To set up a node, it asks for the VPS IP and, once, the root password from your provider. Then it has the VPS download the latest setup script from this repository, checks the script's signature, and starts it.

**Windows** (Command Prompt):

```
curl -fsSLo "%TEMP%\demos-install.bat" https://raw.githubusercontent.com/pallytin88/demos-node-tools/main/demos-install.bat && "%TEMP%\demos-install.bat"
```

**Mac or Linux** (Terminal):

```
bash <(curl -fsSL https://raw.githubusercontent.com/pallytin88/demos-node-tools/main/demos-install.sh)
```

The setup runs in a tmux session on the VPS, so a dropped connection doesn't stop it. Run the app or command again and choose **Reconnect**. A server that was set up before has root login switched off: answer **y** to "already set up" and give your node user. At the end it asks for the node's settings and the peer list, one by one. Then log in as your node user and start the node with `byobu`, then `~/start-node.sh`.

## Updates

Every node checks this repository every 6 hours and about 5 minutes after every restart, and installs new versions of its helper tools. These are `demos-switch`, `demos-mainnet`, `demos-monitor`, `demos-guard`, `demos-addons`, `demos-update` and the beta mainnet settings. If Telegram alerts are set up, the node sends a message when it updates. Updates never stop, restart or change the node itself; the node's own code is updated by `./run`. There are two kinds of update. **Tool updates** are the ones above, from this project. **Node Update (from DEMOS Team)** is the team's node code and is never automatic: when the team says to update, use launcher option 2, then `n` (or `demos-mainnet update-node` on the server); it asks for the node user's password, then runs the team's `./run update`. It does one server at a time and refuses updates that change the database or network files. Opening the launcher also updates your fleet's tools once for each new release, on the servers that have automatic updates on.

On the VPS:

From your computer: open the app (or the install command) and choose **Check for updates**. It checks your whole fleet (or one node), shows waiting tool updates and new node code, and installs the tool updates if you say yes.

| Command | What it does |
|---|---|
| `sudo demos-update --status` | Where updates come from, last check, automatic on/off |
| `sudo demos-update --check` | Shows waiting tool updates and new node code, changes nothing |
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

New installs use the new version at once, and existing nodes pick it up within 6 hours. The signing key is `~/.ssh/id_ed25519` by default (use another with `PUBLISH_KEY=path`). Keep it private and backed up: if you lose it, servers will refuse new versions until each one is given the new key in `/etc/demos-update.conf`.

## Files

| File | Runs on | Purpose |
|---|---|---|
| `demos-install.bat` / `demos-install.sh` | your computer | One-command install |
| `demos-node-setup.sh` | VPS (root) | Full setup and hardening |
| `demos-update` | VPS | Signed automatic updates of the tools |
| `demos-addons` | VPS | Guided node settings, linking nodes, the move to beta mainnet, Telegram alerts and security upgrades (`sudo demos-addons configure`, `link`, `mainnet`, `telegram` or `harden`) |
| `demos-switch` | VPS | Change the node's branch, or roll back |
| `demos-mainnet` | VPS | Move a node to beta mainnet |
| `demos-monitor.py` | VPS | Telegram health alerts |
| `demos-guard` | VPS | Early nftables firewall layer |
| `demos-fleet.py` | your computer | Manage several nodes |
| `mainnet.conf`, `mainnet_peerlist.json` | VPS | Beta mainnet values from the Demos team |
| `mainnet-status` | launcher | `MAINNET_OPEN=yes` once beta mainnet is open to other validators |
| `publish.sh` | your computer | Sign and publish a new version |
| `apps/` | your computer | The launcher apps; `apps/src/build-apps.sh` rebuilds them if the repository or signing key changes |
