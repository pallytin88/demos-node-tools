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
