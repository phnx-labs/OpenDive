"""
fleet: the owner's agent sessions, for odrun's fleet commands.

`snapshot()` lists recent sessions (one `sessions` call, about 0.16s) and gives
each a short ref (A1, A2, ...) so the model can name one in `tell`. The rows go
into the prompt, so "what are my agents doing" needs no lookup round trip.

Commands, one line each, as the model writes them:
  find "WORDS"             past and current agent work on a topic
  tell REF "TEXT"          message a running agent (typed into its terminal, else its mailbox)
  dispatch DEVICE "TASK"   start a new agent in plan mode on a worker machine (role "worker" in
                           `agents devices`), never the owner's own computer
"""

import json
import re
import subprocess
import time
from pathlib import Path

NOISE = ("Generate a concise", "Guardian review")
NEEDS_YOU = re.compile(r"out of disk|needs? (you|your)|waiting (on|for) you|your call|blocked on you|none (are|is) sent|"
                       r"not sent yet|please run /login|only you can", re.I)
COMMAND = re.compile(r'^(find\s+"[^"-][^"]*"|tell\s+A\d+\s+"[^"-][^"]*"|dispatch\s+[a-z0-9][a-z0-9-]*\s+"[^"-][^"]*")$')
LOGS = Path.home() / ".agents/scratch/opendive-dispatch"


def sessions(*args):
    out = subprocess.run(["sessions", "--all", "--json", *args], capture_output=True, text=True, timeout=30).stdout
    return [r for r in json.loads(out or "[]") if r.get("lastAgentLine") and not (r.get("title") or "").startswith(NOISE)]


def workers():
    """Online machines registered with role "worker"; the owner's interactive computer never is one."""
    out = subprocess.run(["agents", "devices", "list", "--json"], capture_output=True, text=True, timeout=30).stdout
    return {d["name"] for d in json.loads(out or "[]")
            if d.get("role") == "worker" and not d.get("interactive") and (d.get("tailscale") or {}).get("online")}


LAUNCH_WAIT_S = 20
SESSION_ID = re.compile(r"\b(?:session|sessionId|id)[\"': ]+([0-9a-f]{8})", re.I)


def launched(proc, log, device):
    """Waits until a dispatched run shows a session id, exits, or LAUNCH_WAIT_S passes,
    so the model never reports a start that did not happen."""
    deadline = time.time() + LAUNCH_WAIT_S
    while time.time() < deadline:
        text = log.read_text(errors="replace")
        if m := SESSION_ID.search(text):
            return f"started: plan-mode agent on {device}, session {m[1]}"
        if "did not start" in text or (proc.poll() not in (None, 0)):
            tail = " ".join(text.split())[-200:]
            return f"err failed to start on {device}: {tail}"
        if proc.poll() == 0:
            return f"finished on {device} already; output in {log}"
        time.sleep(0.25)
    return f"launching on {device}, not confirmed after {LAUNCH_WAIT_S}s; log {log}"


class Fleet:
    def __init__(self, since="6h", limit=20):
        self.since, self.limit, self.refs = since, limit, {}

    def snapshot(self):
        """Prompt lines for the sessions worth the owner's attention, newest first: live ones
        (running, or idle at their prompt) and any that need the owner, one per title.
        Remembers each ref's session for `tell`."""
        rows, seen = [], set()
        for r in sessions("--limit", "80", "--since", self.since):
            last = " ".join((r.get("lastAgentLine") or "").split())
            if r.get("state") not in ("running", "idle") and not NEEDS_YOU.search(last):
                continue
            if r.get("title") in seen:
                continue
            seen.add(r.get("title"))
            rows.append(r)
        self.refs, lines = {}, []
        for i, r in enumerate(rows[:self.limit], 1):
            ref = f"A{i}"
            self.refs[ref] = r
            last = " ".join((r.get("lastAgentLine") or "").split())[:160]
            flag = " NEEDS YOU" if NEEDS_YOU.search(last) else ""
            lines.append(f'{ref} {r.get("state") or "?"}{flag} on {r.get("machine") or "?"}: "{r.get("title") or "untitled"}" '
                         f'last said: {last}')
        return "\n".join(lines) or "(no agent sessions in the last " + self.since + ")"

    def run(self, line):
        """Runs one fleet command line; returns a one-line result for the model."""
        if m := re.match(r'^find\s+"([^"]+)"$', line):
            rows = sessions("--limit", "40", "--since", "14d", m[1])[:6]
            return "; ".join(f'"{r.get("title")}" on {r.get("machine")} ({r.get("state")}): '
                             f'{" ".join((r.get("lastAgentLine") or "").split())[:120]}' for r in rows) or "nothing found"
        if m := re.match(r'^tell\s+(A\d+)\s+"([^"]+)"$', line):
            r = self.refs.get(m[1])
            if not r:
                return f"err no agent {m[1]} in the list"
            sid, dev = r["id"][:8], r.get("machine") or "local"
            typed = subprocess.run(["agents", "send", "--channel", "session", "--to", sid, "--device", dev,
                                    "--text", m[2], "--json"], capture_output=True, text=True, timeout=30)
            if '"ok":true' in typed.stdout.replace(" ", ""):
                return f'sent: typed into "{r.get("title")}" on {dev}'
            mailed = subprocess.run(["agents", "send", "--channel", "mailbox", "--to", sid, "--from", "owner (via OpenDive)",
                                     "--text", m[2], "--json"], capture_output=True, text=True, timeout=30)
            if '"ok":true' in mailed.stdout.replace(" ", ""):
                return f'sent: left in the mailbox of "{r.get("title")}" on {dev}, read at its next step'
            return "err not sent: " + (typed.stderr or mailed.stderr or mailed.stdout)[-160:].strip()
        if m := re.match(r'^dispatch\s+([a-z0-9-]+)\s+"([^"]+)"$', line):
            if m[1] not in workers():
                return f"err {m[1]} is not a worker machine; workers: {', '.join(sorted(workers())) or 'none online'}"
            LOGS.mkdir(parents=True, exist_ok=True)
            log = LOGS / f"{int(time.time())}-{m[1]}.log"
            with open(log, "w") as out:
                proc = subprocess.Popen(["agents", "run", "claude", m[2], "--mode", "plan", "--device", m[1]],
                                        stdout=out, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                        start_new_session=True)
            return launched(proc, log, m[1])
        return "err not a fleet command"
