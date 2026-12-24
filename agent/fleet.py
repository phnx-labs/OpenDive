"""
fleet: the owner's agent sessions, for odrun's fleet commands.

`snapshot()` lists recent sessions (one `sessions` call, about 0.2s) and gives
each a short ref (A1, A2, ...) so the model can name one in `tell`; `related()`
searches the last 14 days for the goal's keywords. Both run before the first
model call and go into the prompt, so a question about current or past work is
answered without a lookup round trip. (Offering the model a search command
instead made it stop silently on half the questions it could not answer.)

Commands, one line each, as the model writes them:
  tell REF "TEXT"          message a running agent (typed into its terminal, else its mailbox)
  dispatch DEVICE "TASK"   start a new agent in plan mode on a worker machine (role "worker" in
                           `agents devices`), never the owner's own computer
"""

import json
import re
import subprocess
import threading
import time
from datetime import datetime
from pathlib import Path

NOISE = ("Generate a concise", "Guardian review")
NEEDS_YOU = re.compile(r"out of disk|needs? (you|your)|waiting (on|for) you|your call|blocked on you|none (are|is) sent|"
                       r"not sent yet|please run /login|only you can", re.I)
COMMAND = re.compile(r'^(tell\s+A\d+\s+"[^"-][^"]*"|dispatch\s+[a-z0-9][a-z0-9.-]*\s+"[^"-][^"]*")$')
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


# tell and dispatch go to the model as API tools: Inkling plans them in its reasoning and then
# writes nothing when they are offered only as text lines (9 of 9 dispatch goals empty; 4 of 4
# called as tools). Each call becomes the same command line `run()` takes.
TOOLS = [
    {"type": "function", "function": {
        "name": "tell", "description": "Send a message to a running agent from the list, by its ref (A1, A2, ...). "
                                       "Only an agent the owner's goal names or describes.",
        "parameters": {"type": "object", "required": ["ref", "text"], "properties": {
            "ref": {"type": "string", "description": "the agent's ref from the list, e.g. A3"},
            "text": {"type": "string", "description": "the message, written as the owner would say it"}}}}},
    {"type": "function", "function": {
        "name": "dispatch", "description": "Start a new agent, in plan mode, on a worker machine for new work. "
                                           "Never on the owner's own computer.",
        "parameters": {"type": "object", "required": ["device", "task"], "properties": {
            "device": {"type": "string", "description": "the worker machine's name"},
            "task": {"type": "string", "description": "what the new agent should do"}}}}},
]


# The owner's own words must ask for an agent action before the model may take one: a vague or
# one-word goal ("Yes", "review the report") with the tools on offer made Inkling message or start
# agents nobody asked for. Only the goal is read, never earlier conversation.
# "Tell me" and "let me know" ask OpenDive for an answer, not to message anyone.
ASKS_TELL = re.compile(r"\b(tell(?!\s+(me|us)\b)|ask|message|ping|reply to|respond to|answer|write to|"
                       r"send\s+(\S+\s+){1,4}(a\s+)?(note|message|reply)|say (yes|no) to|"
                       r"let\s+(?!(me|us)\b)(\S+\s+){1,4}know|go ahead|approve|proceed)\b", re.I)
# "Get them going": continue the agents idle at their prompt, only with RESUME_TEXT and only those active
# in the last day. The resume word must be about the agents themselves: "continue reading all of this
# article" and "resume the video, they said it's fine" are not. Blocked ones are never approved this way.
AGENTS = r"(everyone|every one|everybody|(all|each|every)( of)?( the| my)?( idle)? (agents?|sessions?)|" \
         r"(the |my |those |these )?(idle )?(agents?|sessions?))"
# A bare pronoun is the agents only as "get them going" or as the whole object at the end
# ("continue them" yes, "continue them and then edit the video" no). After the agents, only the end
# of the clause or a word that starts a new clause or phrase may follow: "resume the agents that
# stopped" yes; "resume the agents tab in Slack", "...dashboard" or "...' tab" no. An unknown next
# word fails safe: no agent is messaged.
AFTER_AGENTS = r"(?=\W*$|\s*[,.;:!?—–-]|\s+(and|then|please|that|who|which|from|since|on|in|for|with|now|today|" \
               r"yesterday|again|too|so|going|up|back|but|if|when|after|until|once|all|idle)\b)"
ASKS_RESUME = re.compile(rf"\b((get|keep|kick) ({AGENTS}|them|those|these) (going|moving|started|unstuck|off)\b|"
                         rf"(continue|resume|unblock|unstick|nudge|restart|wake( up)?) ({AGENTS}{AFTER_AGENTS}|(all of )?them( all)?\W*$))",
                         re.I)
RESUME_TEXT = "Continue where you left off."


def asks_resume(goal):
    """Continue the idle agents: a resume word whose object is the agents ("continue the video" is not)."""
    return bool(ASKS_RESUME.search(goal or ""))


ASKS_DISPATCH = re.compile(r"\b(start|spin up|fire up|launch|dispatch|kick (it |this )?off|new agent|"
                           r"(have|get) (a|an|another)( new)? agent|set up an agent|(run|start) (a )?(new )?session|"
                           r"run (this|it) on)\b", re.I)


def tools_for(goal):
    """The agent-action tools this goal asks for, or None."""
    names = {n for n, rx in (("tell", ASKS_TELL), ("dispatch", ASKS_DISPATCH)) if rx.search(goal or "")}
    if asks_resume(goal):
        names.add("tell")
    return [t for t in TOOLS if t["function"]["name"] in names] or None


PLACEHOLDER = re.compile(r"^(placeholder|todo|tbd|task|test|xxx|noop|no-op|ignore|none|nothing|skip|\.\.\.|n/?a)\.?$",
                         re.I)


def tool_line(name, arguments):
    """The command line for one tool call, or None if it is malformed."""
    try:
        a = json.loads(arguments or "{}")
    except json.JSONDecodeError:
        return None
    if not isinstance(a, dict):
        return None
    q = lambda v: " ".join(str(v).replace('"', "'").split()).lstrip("-").strip()  # noqa: E731
    if name == "tell" and a.get("ref") and a.get("text"):
        return f'tell {q(a["ref"]).upper()} "{q(a["text"])}"'
    if name == "dispatch" and a.get("device") and a.get("task"):
        return f'dispatch {q(a["device"]).lower()} "{q(a["task"])}"'
    return None


STOPWORDS = set("is the a an did do does any on of to my me for what whats how has have was were be it its in "
                "done finish finished progress update status there can could you your our we i are".split())
# Words that say what to do, not which agent: never enough to name one for `tell`.
GENERIC = set("tell ask message agent agents session sessions go ahead proceed continue yes ok okay please "
              "start new run with that this them it and or now".split())


def keywords(goal):
    """The words of a goal worth searching sessions for."""
    return " ".join(w for w in re.findall(r"[a-z0-9][a-z0-9-]*", goal.lower()) if w not in STOPWORDS)


def rows_text(rows, limit):
    return "\n".join(f'"{r.get("title") or "untitled"}" {r.get("state") or "?"} on {r.get("machine") or "?"}, last said: '
                     f'{" ".join((r.get("lastAgentLine") or "").split())[:160]}' for r in rows[:limit])


# The index's states, as the model reads them; blocked first, since those need the owner.
STATES = {"input_required": "blocked, waiting on you", "running": "running", "idle": "idle at its prompt"}
RECENT_S = 24 * 3600  # an ended session whose last line asks for the owner counts this long


def age_s(row):
    try:
        return time.time() - datetime.fromisoformat(str(row.get("lastActivity")).replace("Z", "+00:00")).timestamp()
    except ValueError:
        return float("inf")


class Fleet:
    def __init__(self, since="7d", limit=20, goal=""):
        self.since, self.limit, self.refs, self.goal = since, limit, {}, goal
        self.done = {}  # tell and dispatch lines run for the current goal, with their results
        self.lock = threading.Lock()

    def snapshot(self):
        """Prompt lines for the sessions worth the owner's attention, one per title: blocked ones,
        then running, then ended in the last day asking for the owner, then idle; newest first
        within each. Remembers each ref's session for `tell`."""
        rows, seen = [], set()
        for r in sessions("--limit", "400", "--since", self.since):
            last = " ".join((r.get("lastAgentLine") or "").split())
            if r.get("state") not in STATES and not (NEEDS_YOU.search(last) and age_s(r) < RECENT_S):
                continue
            if r.get("title") in seen:
                continue
            seen.add(r.get("title"))
            rows.append(r)
        order = ["input_required", "running", None, "idle"]
        rows.sort(key=lambda r: order.index(r.get("state") if r.get("state") in STATES else None))
        self.refs, lines = {}, []
        for i, r in enumerate(rows[:self.limit], 1):
            ref = f"A{i}"
            self.refs[ref] = r
            last = " ".join((r.get("lastAgentLine") or "").split())[:160]
            flag = " NEEDS YOU" if NEEDS_YOU.search(last) else ""
            lines.append(f'{ref} {STATES.get(r.get("state"), "ended")}{flag} on {r.get("machine") or "?"}: "{r.get("title") or "untitled"}" '
                         f'last said: {last}')
        return "\n".join(lines) or "(no agent sessions in the last " + self.since + ")"

    def resume_only(self):
        """"Get them going" and nothing else: then every recently idle agent is meant, with RESUME_TEXT."""
        return asks_resume(self.goal) and not ASKS_TELL.search(self.goal)

    def named(self, ref):
        """Whether the goal names this agent: a goal keyword in its title. A last line that merely
        mentions the topic (a manager summarizing another agent) does not count."""
        r = self.refs[ref]
        if self.resume_only() and r.get("state") == "idle" and age_s(r) < RECENT_S:
            return True  # "get them going" names every agent idle since yesterday; a blocked one must be named
        title = set(re.findall(r"[a-z0-9][a-z0-9-]*", (r.get("title") or "").lower()))
        return bool(title & (set(keywords(self.goal).split()) - GENERIC))

    def untag(self, text):
        """Spoken text with list refs (A4) replaced by the agent's title."""
        def title(m):
            r = self.refs.get(m[0])
            return " ".join((r.get("title") or "untitled").split()[:6]) if r else m[0]
        return re.sub(r"\bA\d+\b", title, text)

    def related(self, goal, limit=6):
        """Prompt lines for the last 14 days of sessions matching the goal's keywords, one per title.
        Searched up front so a question about past work is answered in the first call."""
        q = keywords(goal)
        if not q:
            return ""
        rows, seen = [], set()
        for r in sessions("--limit", "60", "--since", "14d", q):
            if r.get("title") not in seen:
                seen.add(r.get("title"))
                rows.append(r)
        return rows_text(rows, limit) or f"(no sessions mention {q!r})"

    def run(self, line):
        """Runs one fleet command line; returns a one-line result for the model. The same tell or
        dispatch twice in one goal runs once: a model that reads a failure may simply retry it."""
        with self.lock:  # reserve before running: two identical calls in one reply run once
            if line in self.done:
                return f"err already ran this for this goal ({self.done[line]}); not repeated"
            self.done[line] = "still running"
        self.done[line] = res = self._run(line)
        return res

    def start(self, goal):
        """A new goal: its own keywords and its own once-only record (one Fleet serves many requests)."""
        self.goal, self.done = goal, {}

    def _run(self, line):
        if m := re.match(r'^tell\s+(A\d+)\s+"([^"]+)"$', line):
            if not (ASKS_TELL.search(self.goal) or asks_resume(self.goal)):  # a text line must pass the same gate as the tool
                return "err not sent: the owner did not ask to message an agent"
            r = self.refs.get(m[1])
            if not r:
                return f"err no agent {m[1]} in the list"
            if self.resume_only() and m[2].strip() != RESUME_TEXT:
                return f'err not sent: to get agents going, the message is exactly "{RESUME_TEXT}"'
            if PLACEHOLDER.match(m[2].strip()):
                return "err not sent: the message must be what the owner wants said"
            if not self.named(m[1]):
                return (f'err not sent: the goal does not name "{r.get("title")}"; ask the owner which agent they mean, '
                        "by its title")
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
        if m := re.match(r'^dispatch\s+([a-z0-9][a-z0-9.-]*)\s+"([^"]+)"$', line):
            if not ASKS_DISPATCH.search(self.goal):
                return "err not started: the owner did not ask to start an agent"
            if len(m[2].split()) < 4 or PLACEHOLDER.match(m[2].strip()):
                return "err not started: the task must say what to do, in the owner's words"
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
