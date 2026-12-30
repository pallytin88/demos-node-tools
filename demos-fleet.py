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
  python3 demos-fleet.py web [--port N]       live web page of every node, on this computer only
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
import http.server
import inspect
import json
import os
import re
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor
import urllib.error
import urllib.request
import webbrowser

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

    base = f"http://{ip}:{port}"

    def call(message):
        body = {"method": "nodeCall", "params": [{"message": message, "data": {}, "muid": "f"}]}
        return get(base, json.dumps(body).encode()).get("response")

    def build():   # the code the node is running
        try:
            v = call("getNetworkInfo")["nodeVersion"]
            short, version = str(v.get("commitShort") or ""), str(v.get("version") or "")
        except Exception:
            return ""
        short = short[:12] if short.isalnum() else ""
        return f"{short} ({version[:30]})" if short and version else short

    try:
        return dict(get(url), build=build())
    except urllib.error.HTTPError as err:
        if err.code != 403:
            raise
    # Beta mainnet refuses /info without a gateway: read the same facts from the open calls
    me, block, peers = get(base + "/publickey"), call("getLastBlockNumber"), call("getPeerlist") or []
    try:
        ready = get(base + "/health").get("ready")
    except (urllib.error.URLError, OSError, ValueError):
        ready = None
    mine = {"identity": me, "sync": {"block": block}, "status": {"ready": ready}}
    url = next((((p.get("connection") or {}).get("string", "")) for p in peers if p.get("identity") == me), "")
    return {"identity": me, "version": "?", "build": build(), "connectionString": url,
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
        "build": info.get("build", ""),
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
        _port, info, s = read_node(n)
        if info:
            row.update(state="UP", version=s["build"].split(" ")[0] or s["version"], block=s["block"], peers=s["peers"],
                       ready=s["ready"], _peer_blocks=s["peer_blocks"], _url=s["url"])
        else:
            row["problems"].append(f"not responding ({s})")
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


# ----------------------------------------------------------------------------- web dashboard
GATEWAY = "https://omnipoint.demos.network/rpc"
REFRESH_SECONDS = 10
SEAT_SECONDS = 60
SEAT_WORDS = {"2": "Validator, seat active", "3": "Unstaking: keep the node running", "0": "Left, no seat"}


def seat_of(address):
    """The NFT seat of a beta mainnet node, asked from the team's gateway: (text, NFT address)."""
    body = {"method": "nodeCall", "params": [{"message": "getValidatorInfo", "data": {"address": address}, "muid": "w"}]}
    req = urllib.request.Request(GATEWAY, data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json", "User-Agent": "demos-fleet"})
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            reply = json.loads(resp.read().decode("utf-8"))
        if reply.get("result") != 200:
            raise ValueError("refused")
        seat = reply.get("response")
        if seat is None:
            return "Not staked", ""
        return SEAT_WORDS[str(seat["status"])], str(seat.get("nftMint") or "")
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return "Unknown (can't check right now)", ""


# Some networks block the node's port on the way to your computer while SSH still gets through.
SSH_SECONDS = 30     # not more often: the servers' firewall blocks an address that connects too fast
SSH_RETRY = 600      # after a failed login, wait, so fail2ban doesn't block you
SSH_SEEN = {}        # node name -> the last answer read over SSH
NO_WINDOW = 0x08000000 if os.name == "nt" else 0   # Windows: CREATE_NO_WINDOW


def fetch_over_ssh(n, ports):
    """Ask the node from its own server. Returns (port, info); info is None if the node doesn't
    answer there either. Raises OSError if the server can't be logged in to."""
    user, ip = n.get("node_user", ""), n["ip"]
    if not re.fullmatch(r"[a-z_][a-z0-9_-]*", user) or ip.startswith("-"):
        raise OSError("no usable node_user in fleet.conf")
    script = ("import json, urllib.error, urllib.request\nNODE_PORT = %d\n" % NODE_PORT
              + inspect.getsource(fetch_info)
              + "for port in %r:\n    try:\n        print(json.dumps([port, fetch_info('127.0.0.1', 5, port)]))\n"
                "        break\n    except Exception:\n        pass\n" % (list(ports),))
    cmd = ssh_base(n, user, int(n.get("ssh_port", 22)))
    cmd[1:1] = ["-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=accept-new"]
    try:
        done = subprocess.run(cmd + ["python3 -"], input=script, capture_output=True, timeout=45,
                              encoding="utf-8", errors="replace", creationflags=NO_WINDOW)
    except subprocess.TimeoutExpired:
        raise OSError("SSH timed out")
    if done.returncode != 0:
        raise OSError((done.stderr.strip().splitlines() or ["SSH failed"])[-1][:120])
    if not done.stdout.strip():
        return ports[0], None
    port, info = json.loads(done.stdout.strip().splitlines()[-1])
    return port, info


def read_node(n):
    """(port, info, summary) of a node, or (port, None, why it couldn't be read). A node moved
    to beta mainnet may still have the old port in fleet.conf, so the other port is tried too."""
    configured = node_ports(n)[0]
    ports = (configured, 54550 if configured != 54550 else NODE_PORT)
    key = (n["ip"], n.get("node_user"), n.get("ssh_port"))
    seen = SSH_SEEN.get(n["name"])
    if seen and seen["key"] == key and time.time() - seen["at"] < seen["keep"]:
        return seen["value"]
    why = ""
    for port in ports:
        try:
            info = fetch_info(n["ip"], timeout=5, port=port)
            return port, info, summarise(info)
        except Exception as err:   # whatever a broken or strange node sends must not stop the page
            why = why or f"port {port}: {getattr(err, 'reason', err)}"[:200]
    if not n.get("node_user"):
        return configured, None, why
    keep = SSH_SECONDS
    try:
        port, info = fetch_over_ssh(n, ports)
        if info:
            value = port, dict(info, via="SSH"), summarise(info)
        else:
            value = configured, None, "the node isn't answering on its own server either"
    except Exception as err:
        value, keep = (configured, None, f"{why}; SSH: {err}"), SSH_RETRY
    SSH_SEEN[n["name"]] = {"key": key, "at": time.time(), "keep": keep, "value": value}
    return value


def latest_signers():
    """(number, signers) of the newest mainnet block, or None when it can't be read."""
    body = {"method": "nodeCall", "params": [{"message": "getLastBlock", "data": {}, "muid": "w"}]}
    try:
        req = urllib.request.Request(GATEWAY, data=json.dumps(body).encode(),
                                     headers={"Content-Type": "application/json", "User-Agent": "demos-fleet"})
        with urllib.request.urlopen(req, timeout=5) as resp:
            block = json.loads(resp.read().decode("utf-8"))["response"]
        return int(block["number"]), set(block["validation_data"]["signatures"])
    except Exception:
        return None


def web_snapshot(args, seats):
    try:
        nodes = load_fleet(args)     # read every time, so newly added nodes appear
    except (SystemExit, configparser.Error, OSError, UnicodeError) as err:
        return {"nodes": [], "note": str(err)}
    with ThreadPoolExecutor(max_workers=8) as pool:
        found = list(pool.map(read_node, nodes))
    tops = {}                        # testnet and beta mainnet have their own block heights
    for port, info, s in found:
        if info:           # without it, s is why the node couldn't be read
            heights = [h for h in [s["block"], *s["peer_blocks"]] if isinstance(h, int)]
            tops[port] = max([tops.get(port, 0), *heights])
    newest = latest_signers() if any(port == 54550 for port, _i, _s in found) else None
    out = []
    for n, (port, info, s) in zip(nodes, found):
        mainnet = port == 54550
        row = {"name": n["name"], "ip": n["ip"], "user": n.get("node_user", ""), "network": "Beta mainnet" if mainnet else "Testnet",
               "state": "DOWN", "block": None, "behind": None, "peers": None, "ready": None,
               "address": "", "build": "", "consensus": "", "seat": "", "nft": "", "via": (info or {}).get("via", ""), "problems": []}
        address = info.get("identity") if info else seats.get(n["name"], {}).get("address")
        if isinstance(address, str) and re.fullmatch(r"0x[0-9a-fA-F]{64}", address):
            row["address"] = address
        if not info:
            row["problems"].append(f"Not responding ({s})")
        else:
            row.update(block=s["block"], peers=s["peers"], ready=s["ready"], build=s["build"])
            if isinstance(s["block"], int):
                row["behind"] = max(0, tops[port] - s["block"])
            if "localhost" in str(s["url"]) or "127.0.0.1" in str(s["url"]):
                row["problems"].append("Announces localhost")
            if s["peers"] == 0:
                row["problems"].append("No peers")
            if row["behind"] and row["behind"] > 20:
                row["problems"].append(f"{row['behind']} blocks behind")
            if s["ready"] is False:
                row["problems"].append("Not ready")
            row["state"] = "WARN" if row["problems"] else "UP"
        if (mainnet or n["name"] in seats) and isinstance(address, str) and address.startswith("0x"):
            seen = seats.get(n["name"])
            if not seen or seen["address"] != address or time.time() - seen["at"] > SEAT_SECONDS:
                text, nft = seat_of(address)
                seen = seats[n["name"]] = {"address": address, "at": time.time(), "text": text, "nft": nft}
            row.update(seat=seen["text"], nft=seen["nft"], network="Beta mainnet")
        if info and mainnet and newest and row["address"]:
            picked = "Selected" if row["address"] in newest[1] else "Not this block"
            row["consensus"] = f"{picked} ({newest[0]})"
        out.append(row)
    return {"nodes": out, "note": ""}


WEB_PAGE = """<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>My Demos nodes</title><style>
:root{color-scheme:light dark;--bg:#f4f5f7;--card:#fff;--text:#16181d;--dim:#667085}
@media(prefers-color-scheme:dark){:root{--bg:#101216;--card:#1a1d23;--text:#e8eaed;--dim:#98a2b3}}
body{margin:0;padding:24px;font:15px/1.45 system-ui,sans-serif;background:var(--bg);color:var(--text)}
h1{margin:0;font-size:22px;display:inline}#ren{margin-left:10px;font:inherit;font-size:13px;color:var(--dim);background:none;border:1px solid var(--dim);border-radius:6px;cursor:pointer;vertical-align:3px}#sum,#note{color:var(--dim);margin:4px 0 20px;white-space:pre-wrap}
#grid{display:grid;gap:16px;grid-template-columns:repeat(auto-fill,minmax(280px,1fr))}
.card{background:var(--card);border-radius:12px;padding:16px;border-top:6px solid;box-shadow:0 1px 4px #0002}
.UP{border-color:#12b76a}.WARN{border-color:#f79009}.DOWN{border-color:#f04438}
.head{display:flex;justify-content:space-between;font-weight:700;font-size:17px}
.sub{color:var(--dim);margin-bottom:10px}
dl{display:grid;grid-template-columns:auto 1fr;gap:4px 12px;margin:0}dt{color:var(--dim)}dd{margin:0;text-align:right;overflow-wrap:anywhere}
.label{color:var(--dim);margin-top:10px}.addr{display:block;width:100%;padding:0;border:0;background:none;color:inherit;text-align:left;font:12px/1.5 ui-monospace,monospace;overflow-wrap:anywhere;cursor:pointer}
.problem{margin-top:10px;font-weight:600}.note{margin-bottom:6px;font-weight:600;overflow-wrap:anywhere}
.edit{display:block;margin-bottom:10px;padding:0 6px;font:inherit;font-size:12px;color:var(--dim);background:none;border:1px solid var(--dim);border-radius:6px;cursor:pointer}.stale{opacity:.45}
</style></head><body>
<h1 id="name">My Demos nodes</h1><button id="ren" type="button">Rename</button><div id="sum">Checking...</div><div id="note"></div><div id="grid"></div>
<script>
const WORD={UP:"Online",WARN:"Check",DOWN:"Down"};
function el(tag,cls,text){const e=document.createElement(tag);if(cls)e.className=cls;if(text!==undefined)e.textContent=text;return e}
function show(v){return v===null||v===undefined||v===""?"-":String(v)}
function card(n){
  const c=el("div","card "+n.state),h=el("div","head"),d=el("dl");
  h.append(el("span","",n.name),el("span","",WORD[n.state]));
  const rows=[["Block",n.block],["Blocks behind",n.behind],["Peers",n.peers],["Ready",n.ready===null?null:n.ready?"Yes":"No"],["Build",n.build]];
  if(n.user)rows.unshift(["Node user",n.user]);
  if(n.consensus)rows.push(["Consensus",n.consensus]);
  if(n.seat)rows.push(["NFT staking",n.seat]);
  if(n.nft)rows.push(["NFT",n.nft]);
  for(const [k,v] of rows)d.append(el("dt","",k),el("dd","",show(v)));
  c.append(h,el("div","sub",n.network+" \u00b7 "+n.ip+(n.via?" \u00b7 read over "+n.via:"")));
  if(n.note)c.append(el("div","note",n.note));
  const b=el("button","edit",n.note?"Edit note":"Add note");b.type="button";b.onclick=()=>editNote(n);
  c.append(b,d);
  if(n.address){
    const a=el("button","addr",n.address);a.type="button";a.title="Click to copy";
    a.onclick=()=>navigator.clipboard.writeText(n.address).then(()=>{a.textContent="Copied"});
    c.append(el("div","label","Node address (click to copy)"),a)}
  if(n.problems.length)c.append(el("div","problem",n.problems.join(", ")));
  return c}
async function editNote(n){
  const note=prompt("Note for "+n.name+", for example which VPS service it is on. It also appears in this node's Telegram messages, so no passwords, seed phrases, keys or account numbers. Leave empty to remove it:",n.note||"");
  if(note===null)return;
  const r=await fetch("/api/note",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({node:n.name,note})}).catch(()=>null);
  if(!r||!r.ok){alert("Couldn't save the note. Is the dashboard still running?");return}
  n.note=note.trim().slice(0,100);
  const a=await r.json().catch(()=>({}));
  if(a.problem)alert("Saved here, but Telegram won't show it: "+a.problem)}
function title(name){document.getElementById("name").textContent=name;document.title=name}
document.getElementById("ren").onclick=async()=>{
  const name=prompt("Name for your fleet (leave empty for the usual title):",document.getElementById("name").textContent);
  if(name===null)return;
  const r=await fetch("/api/name",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({name})}).catch(()=>null);
  if(!r||!r.ok){alert("Couldn't save the name. Is the dashboard still running?");return}
  title(name.trim().slice(0,40)||"My Demos nodes")};
async function refresh(){
  const grid=document.getElementById("grid"),sum=document.getElementById("sum");
  try{
    const r=await fetch("/api/status",{cache:"no-store"});if(!r.ok)throw 0;
    const s=await r.json();
    title(s.name);
    if(s.time){
      grid.classList.remove("stale");
      grid.replaceChildren(...s.nodes.map(card));
      document.getElementById("note").textContent=s.note;
      const up=s.nodes.filter(n=>n.state==="UP").length;
      sum.textContent=up+" of "+s.nodes.length+" healthy \u00b7 updated "+new Date(s.time*1000).toLocaleTimeString()}
  }catch(e){grid.classList.add("stale");sum.textContent="The dashboard has stopped: start it again from the launcher."}
  setTimeout(refresh,3000)}
refresh();
</script></body></html>
"""


DEFAULT_NAME = "My Demos nodes"


def name_file(args):
    return os.path.join(os.path.dirname(conf_path(args)), "dashboard-name.txt")


def load_name(args):
    try:
        with open(name_file(args), encoding="utf-8") as fh:
            return fh.read().strip()[:40] or DEFAULT_NAME
    except (OSError, UnicodeError):
        return DEFAULT_NAME


def save_name(args, name):
    """The title shown on the page; an empty one goes back to the usual title."""
    name = "".join(c for c in name if c.isprintable()).strip()[:40]
    with open(name_file(args), "w", encoding="utf-8") as fh:
        fh.write(name)
    return name or DEFAULT_NAME


def notes_file(args):
    return os.path.join(os.path.dirname(conf_path(args)), "dashboard-notes.json")


def load_notes(args):
    try:
        with open(notes_file(args), encoding="utf-8") as fh:
            notes = json.load(fh)
        return {k: v for k, v in notes.items() if isinstance(v, str)}
    except (OSError, ValueError, AttributeError):
        return {}


def save_note(args, node, note):
    """What the user wrote about a node (such as its VPS service); an empty note removes it."""
    notes = load_notes(args)
    note = "".join(c for c in note if c.isprintable()).strip()[:100]
    if note:
        notes[node] = note
    else:
        notes.pop(node, None)
    with open(notes_file(args) + ".tmp", "w", encoding="utf-8") as fh:
        json.dump(notes, fh, indent=1)
    os.replace(notes_file(args) + ".tmp", notes_file(args))
    return note


# Runs on the node: keeps the note in the Telegram monitor's settings file
NOTE_SCRIPT = """import os, shutil, sys
path = os.path.expanduser("~/.demos-monitor.env")
if not os.path.exists(path):
    sys.exit(20)
with open(path, encoding="utf-8") as fh:
    lines = [l for l in fh.read().splitlines() if not l.startswith("NODE_NOTE=")]
if NOTE:
    lines.append("NODE_NOTE=" + NOTE)
shutil.copy2(path, path + ".tmp")
with open(path + ".tmp", "w", encoding="utf-8") as fh:
    fh.write("\\n".join(lines) + "\\n")
os.replace(path + ".tmp", path)
"""


def send_note(n, note):
    """Puts the note on its node, so Telegram messages show it. Returns "" or why it couldn't."""
    if not n.get("node_user"):
        return "fleet.conf has no node_user for this node"
    cmd = ssh_base(n, n["node_user"], int(n.get("ssh_port", 22)))
    cmd[1:1] = ["-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=accept-new"]
    try:
        done = subprocess.run(cmd + ["python3 -"], input="NOTE = %r\n" % note + NOTE_SCRIPT, capture_output=True,
                              timeout=45, encoding="utf-8", errors="replace", creationflags=NO_WINDOW)
    except (OSError, subprocess.SubprocessError):
        return "couldn't reach the node over SSH"
    if done.returncode == 20:
        return "Telegram Monitoring isn't set up on this node (launcher option 4)"
    if done.returncode != 0:
        return (done.stderr.strip().splitlines() or ["SSH failed"])[-1][:120]
    return ""


def cmd_notes(args):
    """Type notes from the launcher: the same file the dashboard shows, and sent to each node for Telegram."""
    while True:
        nodes, notes = load_fleet(args), load_notes(args)
        print("\n  Notes for your nodes (they also show on the dashboard and in Telegram)")
        print("  Don't put sensitive info in a note: no passwords, seed phrases, keys or account numbers.")
        for i, n in enumerate(nodes, 1):
            print(f"    {i}) {n['name']} ({n['ip']}): {notes.get(n['name'], '-')}")
        try:
            pick_ = input("  Which node? (number, or Enter to go back): ").strip()
            if not pick_:
                return
            if not (pick_.isdecimal() and 1 <= int(pick_) <= len(nodes)):
                print("  Type a number from the list.")
                continue
            node = nodes[int(pick_) - 1]
            typed = input(f"  Note for {node['name']} (Enter keeps it, - removes it): ").strip()
        except (EOFError, KeyboardInterrupt):
            print()
            return
        note = save_note(args, node["name"], "" if typed == "-" else typed or notes.get(node["name"], ""))
        print("  Saved. Sending it to the node...")
        why = send_note(node, note)
        print(f"  Telegram won't show it: {why}" if why else "  The node has it, for its Telegram messages.")


def web_server(args, port):
    """A server for this computer only. It reads the nodes; all it can change is the page's title
    and the notes."""
    latest = {"time": 0, "nodes": [], "note": "", "name": load_name(args)}

    class Handler(http.server.BaseHTTPRequestHandler):
        def local(self):
            # a web site you visit must not be able to read this through a name pointing at 127.0.0.1
            return self.headers.get("Host") in (f"127.0.0.1:{self.server.server_port}",
                                                f"localhost:{self.server.server_port}")

        def do_POST(self):   # rename or a note, and only when asked by this page itself
            if (not self.local() or self.headers.get("Origin") != f"http://{self.headers.get('Host')}"
                    or self.headers.get("Content-Type") != "application/json" or self.path not in ("/api/name", "/api/note")):
                self.send_error(403)
                return
            try:
                size = int(self.headers.get("Content-Length", ""))
                if not 0 <= size <= 1000:
                    raise ValueError
                sent = json.loads(self.rfile.read(size).decode("utf-8"))
                if self.path == "/api/name":
                    if not isinstance(sent["name"], str):
                        raise ValueError
                    latest["name"] = save_name(args, sent["name"])
                else:
                    node, note = sent["node"], sent["note"]
                    if not isinstance(note, str) or node not in [n["name"] for n in latest["nodes"]]:
                        raise ValueError
                    note = save_note(args, node, note)
                    try:
                        why = send_note(next(n for n in load_fleet(args) if n["name"] == node), note)
                    except (SystemExit, StopIteration, ValueError, configparser.Error):
                        why = "couldn't read fleet.conf"
                    answer = json.dumps({"problem": why}).encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(answer)))
                    self.end_headers()
                    self.wfile.write(answer)
                    return
            except (OSError, ValueError, KeyError, TypeError):
                self.send_error(400)
                return
            self.send_response(204)
            self.end_headers()

        def do_GET(self):
            if not self.local():
                self.send_error(403)
                return
            if self.path == "/":
                body, kind = WEB_PAGE.encode(), "text/html; charset=utf-8"
            elif self.path == "/api/status":
                notes = load_notes(args)
                rows = [dict(n, note=notes.get(n["name"], "")) for n in latest["nodes"]]
                body, kind = json.dumps(dict(latest, nodes=rows)).encode(), "application/json"
            else:
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Frame-Options", "DENY")
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *a):
            pass

    class Server(http.server.ThreadingHTTPServer):
        allow_reuse_address = os.name != "nt"   # on Windows it would share a port already in use

    for candidate in ([port] if port == 0 else range(port, port + 10)):
        try:
            server = Server(("127.0.0.1", candidate), Handler)
            break
        except OSError:
            continue
    else:
        sys.exit(f"Ports {port} to {port + 9} are all in use. Choose another with --port.")

    def own_file():
        try:
            with open(os.path.abspath(__file__), "rb") as fh:
                return fh.read()
        except OSError:
            return None
    started = own_file()

    def collect():
        seats = {}
        while True:
            try:
                snap = web_snapshot(args, seats)
                if own_file() not in (started, None):
                    snap["note"] = ("A newer dashboard has been downloaded. Stop this one (right-click its icon "
                                    "by the clock), then choose 9 in the launcher again.\n" + snap.get("note", ""))
                latest.update(snap, time=time.time())
            except Exception as err:   # keep the page alive and say what went wrong
                latest.update(note=f"Couldn't check the nodes: {err}", time=time.time())
            time.sleep(REFRESH_SECONDS)

    threading.Thread(target=collect, daemon=True).start()
    return server


def dashboard_at(port):
    """True if a dashboard is already being served on this computer at that port."""
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(f"http://127.0.0.1:{port}/", timeout=2) as resp:
            return b"<title>My Demos nodes</title>" in resp.read(2000)
    except Exception:   # nothing there, or some other program's server
        return False


TRAY_SCRIPT = """
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
$url = $env:DEMOS_DASHBOARD_URL
$icon = New-Object System.Windows.Forms.NotifyIcon
$icon.Icon = [System.Drawing.SystemIcons]::Information
$icon.Text = 'Demos node dashboard'
$menu = New-Object System.Windows.Forms.ContextMenuStrip
$menu.Items.Add('Open dashboard').add_Click({ Start-Process $url })
$menu.Items.Add('Stop dashboard').add_Click({ [System.Windows.Forms.Application]::Exit() })
$icon.ContextMenuStrip = $menu
$icon.add_DoubleClick({ Start-Process $url })
$icon.Visible = $true
$icon.ShowBalloonTip(5000, 'Demos node dashboard', 'Running here. Double-click to open, right-click to stop.', 'Info')
[System.Windows.Forms.Application]::Run()
$icon.Visible = $false
$icon.Dispose()
"""


def tray_wait(url):
    """Windows: an icon by the clock until "Stop dashboard" is chosen there."""
    try:
        done = subprocess.run(["powershell", "-NoProfile", "-STA", "-Command", TRAY_SCRIPT],
                              env=dict(os.environ, DEMOS_DASHBOARD_URL=url), creationflags=NO_WINDOW,
                              stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        failed = done.stderr.strip() if done.returncode else ""
    except OSError as err:
        failed = str(err)
    if failed:   # never leave it running with no way to stop it
        print(f"Tray icon failed: {failed}")
        import ctypes
        ctypes.windll.user32.MessageBoxW(
            None, f"The dashboard is running at {url}\n(the tray icon couldn't be shown).\n\nPress OK to stop it.",
            "Demos node dashboard", 0x40)


def cmd_web(args):
    if args.tray and sys.stdout is None:   # pythonw has no console: keep messages in a file
        log = os.path.join(os.path.dirname(conf_path(args)), "dashboard.log")
        sys.stdout = sys.stderr = open(log, "w", encoding="utf-8", buffering=1)
    if args.port and dashboard_at(args.port):
        url = f"http://127.0.0.1:{args.port}/"
        print(f"\n  Node dashboard: {url}  (already running)")
        if not args.no_browser:
            webbrowser.open(url)
        return
    server = web_server(args, args.port)
    url = f"http://127.0.0.1:{server.server_port}/"
    threading.Thread(target=server.serve_forever, daemon=True).start()
    print(f"\n  Node dashboard: {url}")
    print("  Only this computer can open it.")
    if not args.no_browser:
        webbrowser.open(url)
    if args.tray and os.name == "nt":
        tray_wait(url)
    elif sys.stdin and sys.stdin.isatty():
        input("  Press Enter to stop it. ")
    else:
        threading.Event().wait()
    server.shutdown()


def main():
    ap = argparse.ArgumentParser(description="Manage several Demos nodes from your own computer.")
    ap.add_argument("--config", default=os.path.join(HERE, "fleet.conf"), help="fleet settings file")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("init")
    sub.add_parser("notes", help="write a note for each node").set_defaults(func=cmd_notes)
    sub.add_parser("list")
    p = sub.add_parser("config"); p.add_argument("node")
    p = sub.add_parser("deploy"); p.add_argument("node"); p.add_argument("--dry-run", action="store_true")
    p.add_argument("--as-user", action="store_true", help="log in as node_user and use sudo (VPS already hardened)")
    p = sub.add_parser("status"); p.add_argument("--watch", type=int, metavar="SEC")
    p.add_argument("--no-save", action="store_true", help="don't add this check to fleet-history.csv")
    p = sub.add_parser("history"); p.add_argument("node", nargs="?"); p.add_argument("-n", type=int, default=30)
    sub.add_parser("ports")
    p = sub.add_parser("web"); p.add_argument("--port", type=int, default=8080)
    p.add_argument("--no-browser", action="store_true")
    p.add_argument("--tray", action="store_true", help="Windows: run behind an icon by the clock")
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
    {"notes": cmd_notes, "init": cmd_init, "list": cmd_list, "config": cmd_config, "deploy": cmd_deploy, "status": cmd_status,
     "history": cmd_history, "ports": cmd_ports, "web": cmd_web, "versions": cmd_versions, "exec": cmd_exec,
     "switch": cmd_switch, "mainnet": cmd_mainnet}[args.cmd](args)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\nStopped.")
