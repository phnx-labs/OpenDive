#!/usr/bin/env python3
"""
h2h: the same tasks, the same Mac, the same stopwatch, for every contestant.

An odax daemon watches the task's app; it presses only to reset the task's
starting state before the clock starts. The clock starts when the goal is
submitted and stops when the task's expected text appears in the app's
accessibility tree, so no contestant grades itself. First change is the
first moment the tree differs from the starting state.

Contestants:
  odrun     open-dive: Inkling 2 Small on Cerebras -> odax semantic actions.
            With --partial it gets the task's "spoken" goal word by word, each
            word when `say` would finish speaking it plus --stt-lag seconds,
            plans while it listens, and its clock starts when the last word is
            spoken, as Skydive's does. A result that shows before then counts as 0.
  computer  computer-cli's own loop, `computer run` (needs the app allow-listed
            for computer-cli and ANTHROPIC_API_KEY)
  skydive   OpenAI Skydive in the ChatGPT Mac app, by voice, its native input.
            Presses ChatGPT's "Open Skydive" button through AX (no pointer, no
            focus change) to start a live session, speaks the task's
            "spoken" goal with `say` through --say-device (the Mac's speakers,
            so Skydive's microphone hears it), and always presses "Stop
            Skydive" afterwards. The clock starts when the speech ends, so
            anything Skydive does while still listening is free. It plays
            audio and drives the screen, so it refuses to start unless the
            Mac has been idle for --idle seconds.
  manual    a person gives the goal to any agent by voice or text.
            The clock starts at the person's last keyboard or mouse input
            before the app first changes. For a spoken goal there is no such
            input, so it starts at the first change, which flatters the agent;
            the result says which start it used.

    secrets exec cerebras.ai -- python3 agent/h2h.py --contestant odrun --only calc
    secrets exec cerebras.ai -- python3 agent/h2h.py --contestant odrun --partial --only yt --gap 30
    python3 agent/h2h.py --contestant skydive --only calc --say-device "MacBook Pro Speakers"
"""

import argparse
import ctypes
import ctypes.util
import json
import os
import re
import subprocess
import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import odrun  # noqa: E402

BUNDLES = {"Calculator": "com.apple.calculator", "Finder": "com.apple.finder"}

cg = ctypes.CDLL(ctypes.util.find_library("CoreGraphics"))
cg.CGEventSourceSecondsSinceLastEventType.restype = ctypes.c_double
cg.CGEventSourceSecondsSinceLastEventType.argtypes = [ctypes.c_int32, ctypes.c_uint32]
ANY_EVENT = 0xFFFFFFFF


def idle_seconds():
    """Seconds since the last keyboard or mouse input (HID state, synthetic input counts too)."""
    return cg.CGEventSourceSecondsSinceLastEventType(1, ANY_EVENT)


LOAD_GRACE_S = 10  # after an agent finishes acting, how long its result may take to show


class Watch:
    """Polls the odax render until the expected text shows up."""

    def __init__(self, odax, expect):
        self.odax, self.expect = odax, re.compile(expect)
        self.start_tree = odax.render(400)

    def until(self, t0, timeout, abort=None):
        first = None
        while time.perf_counter() - t0 < timeout:
            tree = self.odax.render(400)
            now = time.perf_counter()
            if first is None and tree != self.start_tree:
                first = now - t0
            if self.expect.search(tree):
                return {"pass": True, "total_s": round(now - t0, 3), "first_change_s": first and round(first, 3)}
            if abort and abort():
                return {"pass": False, "aborted": True, "total_s": round(now - t0, 3)}
            time.sleep(0.02)
        return {"pass": False, "timeout_s": timeout, "first_change_s": first and round(first, 3)}


def contestant_odrun(task, odax, args):
    # Same stopwatch as the other contestants, running while the agent acts: the result
    # may show before the model stops, or load after it says done.
    feed = None
    if args.partial:
        spoken = task.get("spoken", task["goal"])
        feeds = args.feeds  # timing a sentence takes one `say` per word, so once per task
        feed = feeds[spoken] = feeds.get(spoken) or odrun.GoalFeed(spoken, args.stt_lag)
        feed.t0 = None
    w, stop_at, out = Watch(odax, task["expect"]), [None], {}
    if feed:
        feed.start()
        t0 = feed.ends
    else:
        t0 = time.perf_counter()
    watcher = threading.Thread(daemon=True, target=lambda: out.update(w.until(
        t0, args.timeout, abort=lambda: stop_at[0] is not None and time.perf_counter() > stop_at[0])))
    watcher.start()
    try:
        r = odrun.run(task["app"], task["goal"], args.model, args.effort, odax=odax, verbose=False, feed=feed)
    finally:
        stop_at[0] = time.perf_counter() + LOAD_GRACE_S
        watcher.join()
    out = out or {"pass": False, "error": "watcher died"}
    ignored = [e["ignored"] for e in r["log"] if "ignored" in e]
    failed = [e["cmd"] + " -> " + e["res"] for e in r["log"] if e.get("res", "").startswith("err")]
    if feed:
        out["speech_s"] = round(feed.duration, 3)
        out["early_actions"] = r["early_actions"]
        if out.get("pass"):
            out["total_s"] = max(0.0, out["total_s"])
    return {**out, "first_action_s": r["first_action_s"], "turns": len(r["turns"]), "actions": r["actions"],
            "status": r["status"], **({"ignored": ignored} if ignored else {}), **({"failed": failed} if failed else {})}


def contestant_computer(task, odax, args):
    w = Watch(odax, task["expect"])
    cmd = ["computer", "run", "--bundle", BUNDLES[task["app"]], "--task", task["goal"],
           "--model", args.computer_model, "--json"]
    t0 = time.perf_counter()
    proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    try:
        def exited():
            if proc.poll() is None:
                return False
            odax.q("settle 200")  # let the last action reach the tree before calling it a miss
            return not w.expect.search(odax.render(400))
        res = w.until(t0, args.timeout, abort=exited)
        if res.get("aborted"):
            res["aborted"] = "computer run exited without the expected result"
    finally:
        if proc.poll() is None:
            proc.kill()
        proc.wait()
    res["exit"] = proc.returncode
    res["stderr"] = proc.stderr.read()[-300:]
    return res


class ChatGPT:
    """AX handle on the ChatGPT app, for its Open/Stop Skydive button."""

    def __init__(self):
        self.odax = odrun.Odax("com.openai.codex", f"/tmp/h2h-chatgpt-{os.getpid()}.sock", web=True)

    def press(self, label):
        return (self.odax.q(f'press button "{label}"').splitlines() or ["no reply"])[0]

    def label(self):
        self.odax.q("refresh")
        hit = self.odax.q('find button "Skydive"').splitlines()[0]
        return "open" if '"Open Skydive"' in hit else "live" if '"Stop Skydive"' in hit else hit

    def stop(self):
        """Press Stop until the button reads Open again; a session that starts late can swallow one press."""
        try:
            for _ in range(3):
                if self.label() == "open":
                    return True
                self.press("Stop Skydive")
                time.sleep(2)
            return self.label() == "open"
        except (OSError, IndexError):  # the ChatGPT odax daemon died
            return False


def say_device_id(name):
    """`say -a NAME` aborts on some names, so pass the numeric id `say -a ?` lists."""
    for line in subprocess.run(["say", "-a", "?"], capture_output=True, text=True).stdout.splitlines():
        num, _, dev = line.strip().partition(" ")
        if dev.strip() == name:
            return num
    raise SystemExit(f"no audio output named {name!r}; see `say -a ?`")


def contestant_skydive(task, odax, args):
    if not args.idle_checked:
        idle = idle_seconds()
        if idle < args.idle:
            return {"pass": False, "skipped": f"Mac used {idle:.0f}s ago, needs {args.idle:.0f}s idle"}
        args.idle_checked = True
    device = say_device_id(args.say_device)  # before a session exists
    args.chatgpt = args.chatgpt or ChatGPT()
    w = Watch(odax, task["expect"])
    started = args.chatgpt.press("Open Skydive")
    if not started.startswith("press ok"):
        # The press can still have opened a session; make sure none is left live.
        stopped = args.chatgpt.stop()
        return {"pass": False, "skipped": f"could not start a Skydive session: {started}"
                + ("" if stopped else "; a session may still be live, press Stop Skydive in ChatGPT")}
    try:
        time.sleep(args.session_wait)
        subprocess.run(["say", "-a", device, task.get("spoken", task["goal"])], check=True)
        t0 = time.perf_counter()
        return w.until(t0, args.timeout)
    finally:
        if not args.chatgpt.stop():
            # Printed, not raised, so an exception already in flight keeps its traceback.
            print("Skydive session would not stop; press Stop Skydive in ChatGPT", file=sys.stderr, flush=True)


def contestant_manual(task, odax, args):
    w = Watch(odax, task["expect"])
    if w.expect.search(w.start_tree):
        return {"pass": False, "skipped": "expected result already showing before the goal was given"}
    print(f"\n>>> Give the agent this goal now: {task['goal']}", file=sys.stderr, flush=True)
    shown = time.perf_counter()
    end = shown + args.timeout
    last_input, first = None, None
    while time.perf_counter() < end:
        now = time.perf_counter()
        event = now - idle_seconds()  # when the latest keyboard or mouse input happened
        if first is None and event > shown:
            last_input = event
        tree = odax.render(400)
        if first is None and tree != w.start_tree:
            first = time.perf_counter()
        if w.expect.search(tree):
            t0, start = (last_input, "last input") if last_input else (first, "first change")
            return {"pass": True, "total_s": round(time.perf_counter() - t0, 3), "clock_start": start,
                    "first_change_s": round(first - t0, 3) if first else None}
        time.sleep(0.02)
    return {"pass": False, "timeout_s": args.timeout}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--contestant", required=True, choices=["odrun", "computer", "skydive", "manual"])
    ap.add_argument("--tasks", default=str(Path(__file__).parent / "testdata/tasks.json"))
    ap.add_argument("--only", help="regex on task ids")
    ap.add_argument("--repeat", type=int, default=1)
    ap.add_argument("--timeout", type=float, default=180)
    ap.add_argument("--gap", type=float, default=0, help="seconds to wait between runs, to stay under a model's tokens-per-minute limit")
    ap.add_argument("--idle", type=float, default=60, help="skydive: required seconds without user input")
    ap.add_argument("--say-device", default="MacBook Pro Speakers", help="skydive: `say -a` output Skydive's mic can hear")
    ap.add_argument("--session-wait", type=float, default=2.0, help="skydive: seconds for a new session to start listening")
    ap.add_argument("--model", default="inkling-2-small")
    ap.add_argument("--effort", default="low")
    ap.add_argument("--computer-model", default="claude-sonnet-5-5")
    ap.add_argument("--partial", action="store_true", help="odrun: hear the spoken goal word by word and plan while it arrives")
    ap.add_argument("--stt-lag", type=float, default=0.3, help="odrun --partial: seconds each word arrives after it is spoken")
    ap.add_argument("--out")
    args = ap.parse_args()
    args.idle_checked = False
    args.chatgpt = None
    args.feeds = {}
    if args.contestant == "odrun":
        if "CEREBRAS_API_KEY" not in os.environ:
            raise SystemExit("run under: secrets exec cerebras.ai -- python3 agent/h2h.py ...")
        odrun.MODEL.connect()
        if args.partial:
            odrun.LISTEN.connect()

    tasks = [t for t in json.loads(Path(args.tasks).read_text()) if not args.only or re.search(args.only, t["id"])]
    results, daemons = [], {}
    try:
        for task in tasks:
            odax = odrun.daemon_for(task, daemons, "/tmp/h2h")
            for i in range(args.repeat):
                if results:
                    time.sleep(args.gap)
                odrun.prepare(task, odax)
                r = globals()["contestant_" + args.contestant](task, odax, args)
                r.update(id=task["id"], rep=i, contestant=args.contestant)
                print(json.dumps(r), flush=True)
                results.append(r)
                if "skipped" in r and args.contestant == "skydive":
                    return
    finally:
        for d in daemons.values():
            d.close()
        if args.chatgpt:
            args.chatgpt.odax.close()
        if args.out:
            Path(args.out).write_text(json.dumps(results, indent=1))


if __name__ == "__main__":
    main()
