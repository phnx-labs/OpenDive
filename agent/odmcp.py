#!/usr/bin/env python3
"""
odmcp: OpenDive as an MCP server, so a coding agent can read and operate Mac apps.

    claude mcp add opendive -- python3 /path/to/open-dive/agent/odmcp.py

Speaks MCP over stdio (newline-delimited JSON-RPC 2.0) with three tools:
  screen  the pruned accessibility tree of an app, the same lines odrun's model reads
  act     one odax command line (press, set, type, key, open) through odrun's guards
  run     a whole goal through odrun's model loop; needs CEREBRAS_API_KEY

The guards are odrun's: no quitting or closing shortcuts, no typing into terminals or
password fields, and nothing that sends, buys or publishes, because only the owner's
click in the menu-bar app can confirm that. While the owner is using the mouse or
keyboard, `act` and `run` refuse; during a `run`, the owner touching either stops it.
Standard library only, like odrun.
"""

import json
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import odrun  # noqa: E402

PROTOCOL = "2025-06-18"
IDLE_MS = 1500  # the owner counts as using the Mac if they touched it this recently

TOOLS = [
    {"name": "screen", "description": "The accessibility tree of a running Mac app, one element per line as "
                                      "`REF ROLE \"LABEL\" @X,Y,W,H`. Read it before `act`.",
     "inputSchema": {"type": "object", "required": ["app"], "properties": {
         "app": {"type": "string", "description": "app name, bundle ID or pid, e.g. Safari"},
         "budget": {"type": "integer", "description": "most lines to return (default 200)"},
         "web": {"type": "boolean", "description": "include web content (browsers, Electron apps)"}}}},
    {"name": "act", "description": "Run one command in a Mac app without moving the pointer: "
                                   "press ROLE \"LABEL\" | set ROLE \"LABEL\" \"TEXT\" | "
                                   "type ROLE \"LABEL\" \"TEXT\" [enter] | key SHORTCUT | open \"URL\". "
                                   "ROLE is the tree's role without the AX prefix; #REF works in place of "
                                   "ROLE \"LABEL\". Steps that send, buy or publish are refused.",
     "inputSchema": {"type": "object", "required": ["app", "command"], "properties": {
         "app": {"type": "string"}, "command": {"type": "string"}, "web": {"type": "boolean"}}}},
    {"name": "run", "description": "Give OpenDive a whole goal in a Mac app, e.g. \"What is 17 x 23?\" in "
                                   "Calculator. It plans and acts on its own (Inkling 2 Small on Cerebras) and "
                                   "returns what it did and said.",
     "inputSchema": {"type": "object", "required": ["app", "goal"], "properties": {
         "app": {"type": "string"}, "goal": {"type": "string"}, "web": {"type": "boolean"}}}},
]


class Server:
    def __init__(self):
        self.daemons = {}

    def odax(self, app, web):
        key = (app, bool(web))
        d = self.daemons.get(key)
        if d is None or d.proc.poll() is not None:
            d = self.daemons[key] = odrun.Odax(app, f"/tmp/odmcp-{os.getpid()}-{len(self.daemons)}.sock", web=bool(web))
        d.q("refresh")
        return d

    def owner_busy(self, odax):
        """Arms the takeover watch; true if the owner used the mouse or keyboard just now."""
        reply = odax.q("arm").split("idle=")[-1]
        return float(reply.split("ms")[0]) < IDLE_MS

    def call(self, name, a):
        if not isinstance(a.get("app"), str) or not a["app"].strip():
            raise ValueError("app is required")
        try:
            odax = self.odax(a["app"], a.get("web"))
        except SystemExit as e:
            raise ValueError(str(e)) from None
        if name == "screen":
            return odax.render(int(a.get("budget") or 200))
        if self.owner_busy(odax):
            raise ValueError("the owner is using the mouse or keyboard; try again once they stop")
        if name == "act":
            line = " ".join(str(a.get("command", "")).split())
            if not odrun.CMD.match(line):
                raise ValueError("not a command: use press, set, type, key or open as the tool describes")
            res = odrun.refusal(odax, line, allow_close=True, app=a["app"]) or \
                (odax.q(line).splitlines() or ["err no reply from odax"])[0]
            if res.startswith("err"):
                raise ValueError(res[4:])
            return res
        if name == "run":
            if "CEREBRAS_API_KEY" not in os.environ:
                raise ValueError("run needs CEREBRAS_API_KEY in the MCP server's environment")
            out = odrun.run(a["app"], str(a.get("goal", "")), "inkling-2-small", "low", odax=odax, verbose=False)
            return json.dumps({k: out[k] for k in ("status", "said", "total_s", "actions")} |
                              {"steps": [f"{e['cmd']} -> {e['res']}" for e in out["log"] if "cmd" in e]})
        raise ValueError(f"unknown tool {name}")

    def handle(self, msg):
        """The response to one JSON-RPC message, or None for a notification."""
        method, mid = msg.get("method"), msg.get("id")
        if mid is None:
            return None
        if method == "initialize":
            result = {"protocolVersion": (msg.get("params") or {}).get("protocolVersion") or PROTOCOL,
                      "capabilities": {"tools": {}}, "serverInfo": {"name": "opendive", "version": "0.1"}}
        elif method == "ping":
            result = {}
        elif method == "tools/list":
            result = {"tools": TOOLS}
        elif method == "tools/call":
            p = msg.get("params") or {}
            try:
                text, failed = self.call(p.get("name"), p.get("arguments") or {}), False
            except ValueError as e:
                text, failed = str(e), True
            result = {"content": [{"type": "text", "text": text}], "isError": failed}
        else:
            return {"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": f"no method {method}"}}
        return {"jsonrpc": "2.0", "id": mid, "result": result}

    def close(self):
        for d in self.daemons.values():
            d.close()


def main():
    server = Server()
    try:
        if "CEREBRAS_API_KEY" in os.environ:
            odrun.MODEL.connect()
        for line in sys.stdin:
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                out = {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": "parse error"}}
            else:
                out = server.handle(msg) if isinstance(msg, dict) else \
                    {"jsonrpc": "2.0", "id": None, "error": {"code": -32600, "message": "invalid request"}}
            if out:
                print(json.dumps(out), flush=True)
    finally:
        server.close()


if __name__ == "__main__":
    main()
