#!/usr/bin/env python3
"""
demos-fleet: manage several Demos nodes from your own computer.

Runs on Linux, macOS and Windows (Python 3.8+ and the ssh/scp commands, which are
built into all three). Keep it in a folder together with demos-node-setup.sh and
your fleet.conf.

  python3 demos-fleet.py init                 create an example fleet.conf
  python3 demos-fleet.py list                 show the nodes in fleet.conf
  python3 demos-fleet.py config NODE          show the settings a node will be set up with
  python3 demos-fleet.py deploy NODE|all      set up fresh VPSs (copies and runs the setup script)
  python3 demos-fleet.py status [--watch SEC] health of every node; saves a history line per check
  python3 demos-fleet.py history [NODE] [-n N]  past status checks
  python3 demos-fleet.py ports                test from THIS computer which ports each node exposes
  python3 demos-fleet.py versions             node version (commit) on every node
  python3 demos-fleet.py exec NODE|all -- CMD run a command on nodes over SSH
  python3 demos-fleet.py switch NODE|all BRANCH [--peerlist FILE] [--new-identity]
                                              move nodes to another branch (e.g. beta mainnet)
  python3 demos-fleet.py switch NODE|all rollback   undo the last switch
  python3 demos-fleet.py mainnet NODE|all [--check]  switch nodes to beta mainnet (uses mainnet.conf)

Add --dry-run to deploy, versions, exec, switch or mainnet to print the SSH commands without running them.
See the guide, section 9.
"""
import argparse
import configparser
import csv
import datetime as dt
import json
import os
import re
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
NODE_PORT = 53550
OMNI_PORT = 53551
# Ports that must NOT be reachable from outside: database, metrics, dashboards, and TLSNotary
# (notary 7047 and its proxies 55000-55063 / 55688 stay on 127.0.0.1 on every regular validator)
SHOULD_BE_CLOSED = [5332, 5333, 9090, 9091, 9100, 3000, 3001, 3005, 3006, 7047, 55688]
GOSSIP_PORT = 9095


def node_ports(n):
    """RPC, OmniProtocol and gossip ports of a node. Beta mainnet runs on node_port = 54550
    (./run --docker --port 54550), which shifts the other two by the same amount."""
    rpc = int(n.get("node_port", NODE_PORT))
    return rpc, rpc + 1, GOSSIP_PORT + rpc - NODE_PORT
TLSN_PROXY_RANGE = range(55000, 55064)

EXAMPLE_CONF = """\
# demos-fleet settings. Keep this file private (it can hold your Telegram token):
#   Linux/macOS: chmod 600 fleet.conf
#
# [fleet] = settings shared by all nodes. Each [name] section below is one node;
# a node section can override any shared setting (for example ssh_port).

[fleet]
# User that runs the node on every VPS (any name; guide 2.2)
node_user = user
# SSH port each VPS will use after setup (22 unless you change it)
ssh_port = 22
# Pin every node to the same version: a branch name OR a commit ID (empty = testnet, until beta mainnet opens)
branch =
commit =
# Peer ports 53551 (OmniProtocol) and 9095 (gossip): needed since beta mainnet; no only if they are off
open_omni = yes
# Node RPC port: 53550 for testnet; beta mainnet nodes run on 54550 (set it per node after demos-mainnet)
node_port = 53550
# Copy root's SSH key to node_user, and lock SSH down to that key (recommended)
copy_root_key = yes
harden_ssh = yes
# One Telegram chat or group for alerts from all nodes (guide 6.7); optional
telegram_bot_token =
telegram_chat_id =
# Private key file for SSH, if not your default one (e.g. ~/.ssh/demos_fleet)
ssh_key =
# Port and user for the FIRST login to a fresh VPS (before setup)
deploy_user = root
deploy_port = 22

[demos-01]
ip = 123.456.789.10

[demos-02]
ip = 123.456.789.11

[demos-03]
ip = 123.456.789.12
"""


# ----------------------------------------------------------------------------- config
def conf_path(args):
    return os.path.abspath(args.config)


def load_fleet(args):
    path = conf_path(args)
    if not os.path.exists(path):
        sys.exit(f"{path} not found. Create one with:  python3 demos-fleet.py init")
    cp = configparser.ConfigParser(inline_comment_prefixes=("#", ";"))
    cp.read(path, encoding="utf-8")
    shared = dict(cp["fleet"]) if cp.has_section("fleet") else {}
    nodes = []
    for name in cp.sections():
        if name == "fleet":
            continue
        node = dict(shared)
        node.update(dict(cp[name]))
        node["name"] = name
        if not node.get("ip"):
            sys.exit(f"[{name}] in {path} has no ip =")
        nodes.append(node)
    if not nodes:
        sys.exit(f"No nodes in {path}. Add a section like:\n[demos-01]\nip = 123.456.789.10")
    return nodes


def pick(nodes, target):
    if target == "all":
        return nodes
    found = [n for n in nodes if n["name"] == target]
    if not found:
        sys.exit(f"No node called '{target}'. Nodes: {', '.join(n['name'] for n in nodes)}")
    return found


def node_conf_text(node, nodes):
    """The --config file demos-node-setup.sh reads for this node."""
    refs = ",".join(f"http://{n['ip']}:{node_ports(n)[0]}" for n in nodes if n["name"] != node["name"])
    values = {
        "NODE_USER": node.get("node_user", ""),
        "SSH_PORT": node.get("ssh_port", ""),
        "PUBLIC_IP": node["ip"],
        "NODE_NAME": node["name"],
        "NODE_BRANCH": node.get("branch", ""),
        "NODE_COMMIT": node.get("commit", ""),
        "OPEN_OMNI": node.get("open_omni", "yes"),
        "TG_TOKEN": node.get("telegram_bot_token", ""),
        "TG_CHAT": node.get("telegram_chat_id", ""),
        "REFERENCE_URLS": refs,
        "COPY_ROOT_KEY": node.get("copy_root_key", ""),
        "HARDEN_SSH": node.get("harden_ssh", ""),
        "ASSUME_YES": "yes",
    }
    lines = [f"# Generated by demos-fleet for {node['name']}"]
    for key, val in values.items():
        if val:
            if any(c in val for c in "\n\r'\""):
                sys.exit(f"[{node['name']}] {key} contains a quote or line break; please remove it")
            lines.append(f"{key}={val}")
    return "\n".join(lines) + "\n"


# ----------------------------------------------------------------------------- ssh helpers
def ssh_base(node, user, port, tty=False):
    cmd = ["ssh", "-o", "ConnectTimeout=10", "-p", str(port)]
    if tty:
        cmd.append("-t")
    if node.get("ssh_key"):
        cmd += ["-i", os.path.expanduser(node["ssh_key"])]
    return cmd + [f"{user}@{node['ip']}"]


def scp_base(node, port):
    cmd = ["scp", "-o", "ConnectTimeout=10", "-P", str(port)]
    if node.get("ssh_key"):
        cmd += ["-i", os.path.expanduser(node["ssh_key"])]
    return cmd


def run(cmd, dry, capture=False):
    if dry:
        print("  $ " + " ".join(shlex.quote(c) for c in cmd))
        return subprocess.CompletedProcess(cmd, 0, "", "")
    return subprocess.run(cmd, text=True, capture_output=capture)


def mask(text):
    out = []
    for line in text.splitlines():
        if line.startswith("TG_TOKEN="):
            line = "TG_TOKEN=" + line.split("=", 1)[1][:6] + "…(hidden)"
        out.append(line)
    return "\n".join(out)


# ----------------------------------------------------------------------------- node info
def fetch_info(ip, timeout=8, port=NODE_PORT):
    url = f"http://{ip}:{port}/info"
    def get(address, body=None):
        headers = {"User-Agent": "demos-fleet", "Content-Type": "application/json"}
        with urllib.request.urlopen(urllib.request.Request(address, data=body, headers=headers),
                                    timeout=timeout) as resp:
            return json.loads(resp.read().decode("utf-8"))

    try:
        return get(url)
    except urllib.error.HTTPError as err:
        if err.code != 403:
            raise
    # Beta mainnet refuses /info without a gateway: read the same facts from the open calls
    base = f"http://{ip}:{port}"

    def call(message):
        body = {"method": "nodeCall", "params": [{"message": message, "data": {}, "muid": "f"}]}
        return get(base, json.dumps(body).encode()).get("response")

    me, block, peers = get(base + "/publickey"), call("getLastBlockNumber"), call("getPeerlist") or []
    try:
        ready = get(base + "/health").get("ready")
    except (urllib.error.URLError, OSError, ValueError):
        ready = None
    mine = {"identity": me, "sync": {"block": block}, "status": {"ready": ready}}
    url = next((((p.get("connection") or {}).get("string", "")) for p in peers if p.get("identity") == me), "")
    return {"identity": me, "version": "?", "connectionString": url,
            "peerlist": [mine] + [p for p in peers if p.get("identity") != me]}


def summarise(info):
    me = info.get("identity")
    own_block, ready, peers, peer_blocks = None, None, 0, []
    for p in info.get("peerlist") or []:
        block = (p.get("sync") or {}).get("block")
        if p.get("identity") == me:
            own_block, ready = block, (p.get("status") or {}).get("ready")
        else:
            peers += 1
            if isinstance(block, int):
                peer_blocks.append(block)
    return {
        "version": info.get("version", "?"),
        "url": info.get("connectionString", ""),
        "block": own_block,
        "ready": ready,
        "peers": peers,
        "peer_blocks": peer_blocks,
    }


def port_open(ip, port, timeout=3.0):
    try:
        with socket.create_connection((ip, port), timeout=timeout):
            return True
    except OSError:
        return False


# ----------------------------------------------------------------------------- commands
def cmd_init(args):
    path = conf_path(args)
    if os.path.exists(path):
        sys.exit(f"{path} already exists; not overwritten.")
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(EXAMPLE_CONF)
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass
    print(f"Created {path}. Edit it (your node names and IPs), then:  python3 demos-fleet.py list")


def cmd_list(args):
    nodes = load_fleet(args)
    print(f"{'NODE':<14}{'IP':<18}{'USER':<10}{'SSH':<6}VERSION PIN")
    for n in nodes:
        pin = n.get("commit") or (f"branch {n['branch']}" if n.get("branch") else "default branch")
        print(f"{n['name']:<14}{n['ip']:<18}{n.get('node_user', ''):<10}{n.get('ssh_port', '22'):<6}{pin}")


def cmd_config(args):
    nodes = load_fleet(args)
    for n in pick(nodes, args.node):
        print(mask(node_conf_text(n, nodes)))


def cmd_deploy(args):
    nodes = load_fleet(args)
    script = os.path.join(HERE, "demos-node-setup.sh")
    if not os.path.exists(script):
        sys.exit(f"demos-node-setup.sh not found next to demos-fleet.py ({HERE})")
    targets = pick(nodes, args.node)
    for i, n in enumerate(targets, 1):
        print(f"\n=== {n['name']} ({n['ip']})  [{i}/{len(targets)}]")
        if args.as_user:
            user, port = n.get("node_user", "user"), n.get("ssh_port", "22")
            remote_dir, sudo = f"/home/{user}", "sudo "
        else:
            user, port = n.get("deploy_user", "root"), n.get("deploy_port", "22")
            remote_dir, sudo = "/root", ""
        with tempfile.NamedTemporaryFile("w", suffix=".conf", delete=False, encoding="utf-8") as fh:
            fh.write(node_conf_text(n, nodes))
            conf_file = fh.name
        try:
            dest = f"{user}@{n['ip']}:{remote_dir}/"
            r = run(scp_base(n, port) + [script, dest], args.dry_run)
            if r.returncode != 0:
                print(f"  ✘ copying the script failed; skipping {n['name']}")
                continue
            r = run(scp_base(n, port) + [conf_file, f"{user}@{n['ip']}:{remote_dir}/demos-node.conf"], args.dry_run)
            if r.returncode != 0:
                print(f"  ✘ copying the settings failed; skipping {n['name']}")
                continue
            remote = (f"{sudo}bash {remote_dir}/demos-node-setup.sh --config {remote_dir}/demos-node.conf; "
                      f"rc=$?; {sudo}rm -f {remote_dir}/demos-node.conf; exit $rc")
            r = run(ssh_base(n, user, port, tty=True) + [remote], args.dry_run)
            if args.dry_run:
                continue
            print(f"  {'✔' if r.returncode == 0 else '✘'} {n['name']}: setup {'finished' if r.returncode == 0 else 'stopped with an error'}")
        finally:
            os.unlink(conf_file)
        if i < len(targets) and not args.dry_run:
            input("\nPress Enter to continue with the next node (Ctrl+C to stop)... ")


def check_fleet(nodes):
    rows = []
    for n in nodes:
        row = {"node": n["name"], "ip": n["ip"], "state": "DOWN", "version": "", "block": "",
               "peers": "", "ready": "", "problems": []}
        try:
            s = summarise(fetch_info(n["ip"], port=node_ports(n)[0]))
            row.update(state="UP", version=s["version"], block=s["block"], peers=s["peers"],
                       ready=s["ready"], _peer_blocks=s["peer_blocks"], _url=s["url"])
        except (urllib.error.URLError, OSError, ValueError) as err:
            row["problems"].append(f"not responding ({getattr(err, 'reason', err)})")
        rows.append(row)

    heights = [r["block"] for r in rows if isinstance(r["block"], int)]
    for r in rows:
        heights += r.get("_peer_blocks", [])
    top = max(heights) if heights else None
    versions = {r["version"] for r in rows if r["version"]}
    for r in rows:
        if r["state"] != "UP":
            continue
        if "localhost" in r.get("_url", "") or "127.0.0.1" in r.get("_url", ""):
            r["problems"].append("announces localhost")
        if r["peers"] == 0:
            r["problems"].append("no peers")
        if isinstance(r["block"], int) and top is not None and top - r["block"] > 20:
            r["problems"].append(f"{top - r['block']} blocks behind")
        if r["ready"] is False:
            r["problems"].append("not ready")
        if len(versions) > 1:
            r["problems"].append("version differs from other nodes")
        if r["problems"]:
            r["state"] = "WARN"
    return rows, top


def save_history(path, rows):
    new = not os.path.exists(path)
    with open(path, "a", newline="", encoding="utf-8") as fh:
        w = csv.writer(fh)
        if new:
            w.writerow(["time_utc", "node", "state", "version", "block", "peers", "ready", "problems"])
        now = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
        for r in rows:
            w.writerow([now, r["node"], r["state"], r["version"], r["block"], r["peers"], r["ready"],
                        "; ".join(r["problems"])])


def print_status(rows, top):
    now = dt.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    print(f"\nFleet status  {now}   network height: {top if top is not None else '?'}")
    print(f"{'NODE':<14}{'STATE':<7}{'VERSION':<10}{'BLOCK':>10}{'PEERS':>7}  {'READY':<7}PROBLEMS")
    for r in rows:
        print(f"{r['node']:<14}{r['state']:<7}{str(r['version']):<10}{str(r['block']):>10}"
              f"{str(r['peers']):>7}  {str(r['ready']):<7}{'; '.join(r['problems'])}")
    ok = sum(1 for r in rows if r["state"] == "UP")
    print(f"{ok}/{len(rows)} healthy")


def cmd_status(args):
    nodes = load_fleet(args)
    hist = os.path.join(os.path.dirname(conf_path(args)), "fleet-history.csv")
    while True:
        rows, top = check_fleet(nodes)
        print_status(rows, top)
        if not args.no_save:
            save_history(hist, rows)
        if not args.watch:
            break
        time.sleep(args.watch)


def cmd_history(args):
    hist = os.path.join(os.path.dirname(conf_path(args)), "fleet-history.csv")
    if not os.path.exists(hist):
        sys.exit("No history yet. Run:  python3 demos-fleet.py status")
    with open(hist, newline="", encoding="utf-8") as fh:
        rows = [r for r in csv.DictReader(fh) if not args.node or r["node"] == args.node]
    rows = rows[-args.n:]
    print(f"{'TIME (UTC)':<21}{'NODE':<14}{'STATE':<7}{'BLOCK':>10}{'PEERS':>7}  PROBLEMS")
    for r in rows:
        print(f"{r['time_utc']:<21}{r['node']:<14}{r['state']:<7}{r['block']:>10}{r['peers']:>7}  {r['problems']}")


def cmd_ports(args):
    nodes = load_fleet(args)
    bad_total = 0
    for n in nodes:
        rpc, omni, gossip = node_ports(n)
        expect_open = [int(n.get("ssh_port", 22)), rpc]
        if n.get("open_omni", "yes").lower() not in ("no", "n", "false", "0"):
            expect_open += [omni, gossip]
        to_test = expect_open + SHOULD_BE_CLOSED + list(TLSN_PROXY_RANGE)
        with ThreadPoolExecutor(max_workers=32) as pool:
            result = dict(zip(to_test, pool.map(lambda p: port_open(n["ip"], p), to_test)))
        print(f"\n{n['name']} ({n['ip']})")
        for port in expect_open:
            ok = result[port]
            bad_total += not ok
            print(f"  {port:>11}  should be OPEN    {'OK' if ok else '!! CLOSED (check firewall / node running)'}")
        for port in SHOULD_BE_CLOSED:
            exposed = result[port]
            bad_total += exposed
            print(f"  {port:>11}  should be CLOSED  {'!! OPEN TO THE INTERNET' if exposed else 'OK'}")
        open_proxies = [p for p in TLSN_PROXY_RANGE if result[p]]
        bad_total += len(open_proxies)
        label = f"{TLSN_PROXY_RANGE.start}-{TLSN_PROXY_RANGE.stop - 1}"
        print(f"  {label:>11}  should be CLOSED  "
              f"{'!! OPEN: ' + ', '.join(map(str, open_proxies)) if open_proxies else 'OK'}")
    print(f"\n{'All ports as expected.' if not bad_total else f'{bad_total} problem(s) found.'}")
    sys.exit(1 if bad_total else 0)


def cmd_versions(args):
    nodes = load_fleet(args)
    remote = ("cd ~/node 2>/dev/null && printf '%s|%s|%s\\n' "
              "\"$(git log -1 --format=%h)\" \"$(git branch --show-current)\" "
              "\"$(PATH=$HOME/.bun/bin:$PATH bun --version 2>/dev/null)\"")
    results = []
    for n in nodes:
        user, port = n.get("node_user", "user"), n.get("ssh_port", "22")
        r = run(ssh_base(n, user, port) + [remote], args.dry_run, capture=True)
        if args.dry_run:
            continue
        line = (r.stdout or "").strip().splitlines()
        if r.returncode == 0 and line and line[-1].count("|") == 2:
            commit, branch, bun = line[-1].split("|")
            results.append((n["name"], commit, branch or "(pinned commit)", bun))
        else:
            results.append((n["name"], "?", "unreachable", ""))
    if args.dry_run:
        return
    print(f"{'NODE':<14}{'COMMIT':<10}{'BRANCH':<22}BUN")
    for name, commit, branch, bun in results:
        print(f"{name:<14}{commit:<10}{branch:<22}{bun}")
    commits = {c for _, c, b, _ in results if c != "?"}
    print("All nodes on the same commit." if len(commits) == 1 else "!! Nodes are on DIFFERENT commits.")


def cmd_exec(args):
    nodes = load_fleet(args)
    if not args.command:
        sys.exit("Give a command after --, for example:  exec all -- demos-monitor --status")
    command = " ".join(args.command)
    for n in pick(nodes, args.node):
        print(f"\n=== {n['name']} ({n['ip']})")
        run(ssh_base(n, n.get("node_user", "user"), n.get("ssh_port", "22"), tty=True) + [command], args.dry_run)


def cmd_switch(args):
    nodes = load_fleet(args)
    ref = args.ref
    if ref != "rollback" and not re.fullmatch(r"[A-Za-z0-9._/-]+", ref):
        sys.exit(f"That doesn't look like a branch name or commit ID: {ref}")
    if args.peerlist and not os.path.isfile(args.peerlist):
        sys.exit(f"Peer list file not found: {args.peerlist}")
    if args.peerlist:
        try:
            with open(args.peerlist, encoding="utf-8") as fh:
                json.load(fh)
        except ValueError:
            sys.exit(f"{args.peerlist} is not valid JSON; check the peer list you were given.")
    local_tool = os.path.join(HERE, "demos-switch")
    targets = pick(nodes, args.node)
    print("Stop the node on each server first (Ctrl+C in its byobu window); demos-switch refuses to run while it is up.")
    for i, n in enumerate(targets, 1):
        print(f"\n=== {n['name']} ({n['ip']})  [{i}/{len(targets)}]")
        user, port = n.get("node_user", "user"), n.get("ssh_port", "22")
        dest = f"{user}@{n['ip']}:"
        tool = "demos-switch"
        if os.path.isfile(local_tool):  # use the newest copy, so older nodes work too
            if run(scp_base(n, port) + [local_tool, dest + "demos-switch"], args.dry_run).returncode != 0:
                print(f"  ✘ copying demos-switch failed; skipping {n['name']}")
                continue
            tool = "bash ~/demos-switch"
        remote = [tool, shlex.quote(ref)]
        if args.peerlist:
            if run(scp_base(n, port) + [args.peerlist, dest + "demos_peerlist.new.json"], args.dry_run).returncode != 0:
                print(f"  ✘ copying the peer list failed; skipping {n['name']}")
                continue
            remote += ["--peerlist", "~/demos_peerlist.new.json"]
        if args.new_identity:
            remote.append("--new-identity")
        r = run(ssh_base(n, user, port, tty=True) + [" ".join(remote)], args.dry_run)
        if not args.dry_run:
            print(f"  {'✔' if r.returncode == 0 else '✘'} {n['name']}: "
                  f"{'switched' if r.returncode == 0 else 'not switched (see the messages above)'}")
            if i < len(targets):
                input("\nPress Enter to continue with the next node (Ctrl+C to stop)... ")
    if ref != "rollback" and not args.dry_run:
        key = "commit" if re.fullmatch(r"[0-9a-fA-F]{7,40}", ref) else "branch"
        print(f"\nRemember to set  {key} = {ref}  in fleet.conf, so new nodes get the same version.")


def cmd_mainnet(args):
    """Run demos-mainnet on nodes: copies demos-mainnet, mainnet.conf and the peer list it names
    to ~/demos-seed/ on each node, then runs it there (guide 4.10)."""
    nodes = load_fleet(args)
    conf = os.path.abspath(args.conf)
    if not os.path.isfile(conf):
        sys.exit(f"{conf} not found. Start from mainnet.conf.example.")
    tool = os.path.join(HERE, "demos-mainnet")
    if not os.path.isfile(tool):
        sys.exit(f"demos-mainnet not found next to demos-fleet.py ({HERE})")
    peer = ""
    with open(conf, encoding="utf-8") as fh:
        for line in fh:
            if line.strip().startswith("PEERLIST_FILE="):
                peer = line.split("=", 1)[1].strip().strip('"').strip("'")
            if line.strip().startswith("IDENTITY_FILE=") and line.split("=", 1)[1].strip():
                sys.exit("mainnet.conf sets IDENTITY_FILE: each validator key belongs to one node. "
                         "Run demos-mainnet on that node by hand instead (guide 4.10).")
    if not peer:
        sys.exit("mainnet.conf has no PEERLIST_FILE.")
    peer_path = peer if os.path.isabs(peer) else os.path.join(os.path.dirname(conf), peer)
    if not os.path.isfile(peer_path):
        sys.exit(f"Peer list {peer_path} (PEERLIST_FILE in mainnet.conf) not found.")
    flag = ["--check"] if args.check else []
    print("Stop the testnet node on each server first (Ctrl+C in its byobu window).")
    for i, n in enumerate(pick(nodes, args.node), 1):
        print(f"\n=== {n['name']} ({n['ip']})")
        user, port = n.get("node_user", "user"), n.get("ssh_port", "22")
        if run(ssh_base(n, user, port) + ["mkdir -p ~/demos-seed && chmod 700 ~/demos-seed"], args.dry_run).returncode != 0:
            print(f"  ✘ can't log in; skipping {n['name']}")
            continue
        dest = f"{user}@{n['ip']}:demos-seed/"
        if run(scp_base(n, port) + [tool, conf, peer_path, dest], args.dry_run).returncode != 0:
            print(f"  ✘ copying failed; skipping {n['name']}")
            continue
        remote = " ".join(["bash ~/demos-seed/demos-mainnet"] + flag + ["~/demos-seed/" + os.path.basename(conf)])
        r = run(ssh_base(n, user, port, tty=True) + [remote], args.dry_run)
        if not args.dry_run:
            print(f"  {'✔' if r.returncode == 0 else '✘'} {n['name']}: "
                  f"{'done' if r.returncode == 0 else 'stopped (see the messages above)'}")
    if not args.check and not args.dry_run:
        print("\nStart each node with ~/start-mainnet.sh (in byobu), then set  node_port = 54550  "
              "for those nodes in fleet.conf so status and ports check the right port.")


def main():
    ap = argparse.ArgumentParser(description="Manage several Demos nodes from your own computer.")
    ap.add_argument("--config", default=os.path.join(HERE, "fleet.conf"), help="fleet settings file")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("init")
    sub.add_parser("list")
    p = sub.add_parser("config"); p.add_argument("node")
    p = sub.add_parser("deploy"); p.add_argument("node"); p.add_argument("--dry-run", action="store_true")
    p.add_argument("--as-user", action="store_true", help="log in as node_user and use sudo (VPS already hardened)")
    p = sub.add_parser("status"); p.add_argument("--watch", type=int, metavar="SEC")
    p.add_argument("--no-save", action="store_true", help="don't add this check to fleet-history.csv")
    p = sub.add_parser("history"); p.add_argument("node", nargs="?"); p.add_argument("-n", type=int, default=30)
    sub.add_parser("ports")
    p = sub.add_parser("versions"); p.add_argument("--dry-run", action="store_true")
    p = sub.add_parser("exec"); p.add_argument("node"); p.add_argument("--dry-run", action="store_true")
    p.add_argument("command", nargs=argparse.REMAINDER)
    p = sub.add_parser("switch", help="move nodes to another branch or commit (guide 4.10)")
    p.add_argument("node"); p.add_argument("ref", help="branch name, commit ID, or 'rollback'")
    p.add_argument("--peerlist", metavar="FILE", help="new peer list to install on every node")
    p.add_argument("--new-identity", action="store_true", help="start each node with a new identity")
    p.add_argument("--dry-run", action="store_true")
    p = sub.add_parser("mainnet", help="switch nodes to beta mainnet with demos-mainnet (guide 4.10)")
    p.add_argument("node"); p.add_argument("--conf", default=os.path.join(HERE, "mainnet.conf"))
    p.add_argument("--check", action="store_true", help="check only, change nothing")
    p.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()
    if args.cmd == "exec":
        cmd = args.command
        if "--" in cmd:
            flags, cmd = cmd[:cmd.index("--")], cmd[cmd.index("--") + 1:]
            args.dry_run = args.dry_run or "--dry-run" in flags
        args.command = cmd
    if args.cmd in ("deploy", "versions", "exec", "switch", "mainnet") and not args.dry_run and not shutil.which("ssh"):
        sys.exit("The ssh command was not found. Windows 10/11: Settings > Apps > Optional features > "
                 "OpenSSH Client. Linux: sudo apt install openssh-client")
    {"init": cmd_init, "list": cmd_list, "config": cmd_config, "deploy": cmd_deploy, "status": cmd_status,
     "history": cmd_history, "ports": cmd_ports, "versions": cmd_versions, "exec": cmd_exec,
     "switch": cmd_switch, "mainnet": cmd_mainnet}[args.cmd](args)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\nStopped.")
