"""Checks for the confirm gate and the MCP server that need no model, no Accessibility permission
and no running app:
    python3 -m unittest agent/test_guards.py
"""
import json
import subprocess
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).parent
sys.path.insert(0, str(HERE))
import odrun  # noqa: E402

# A child that asks to confirm the way `odrun --serve` does and prints what it decided.
ASKER = f"""
import sys; sys.path.insert(0, {str(HERE)!r})
import odrun
odrun.SERVING = True
odrun.CONFIRM_WAIT_S = 2
print("decided", odrun.confirm("Mail", 'press button "Send"'), flush=True)
"""


class Commits(unittest.TestCase):
    def test_sending_buying_and_publishing_need_a_click(self):
        for line in ('press button "Send"', 'press button "Place order"', 'press link "Checkout"',
                     'press button "Merge pull request"', 'type textField "Message" "hi" enter',
                     'type textField "Write a reply…" "ok" enter'):
            self.assertTrue(odrun.commits(None, line), line)

    def test_ordinary_steps_do_not(self):
        for line in ('press button "7"', 'press button "Sender details"', 'type textField "Search" "lofi" enter',
                     'type textField "Message" "draft"', 'key cmd+t', 'open "https://example.com"'):
            self.assertFalse(odrun.commits(None, line), line)

    def test_outside_the_menu_bar_app_nobody_can_confirm(self):
        self.assertFalse(odrun.confirm("Mail", 'press button "Send"'))
        self.assertEqual(odrun.refusal(None, 'press button "Send"'), "err not done: the owner did not click Confirm")


class ConfirmProtocol(unittest.TestCase):
    def ask(self, answer):
        with subprocess.Popen([sys.executable, "-c", ASKER], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              text=True) as p:
            self.assertEqual(json.loads(p.stdout.readline()), {"confirm": 'press button "Send" in Mail'})
            if answer is not None:
                p.stdin.write(answer + "\n")
                p.stdin.flush()
            return p.stdout.readline().strip()

    def test_only_true_confirms(self):
        self.assertEqual(self.ask('{"confirm": true}'), "decided True")
        self.assertEqual(self.ask('{"confirm": false}'), "decided False")
        self.assertEqual(self.ask('{"confirm": "yes"}'), "decided False")
        self.assertEqual(self.ask("not json"), "decided False")

    def test_no_answer_is_no(self):
        self.assertEqual(self.ask(None), "decided False")


class Mcp(unittest.TestCase):
    def exchange(self, *msgs):
        out = subprocess.run([sys.executable, str(HERE / "odmcp.py")], input="".join(json.dumps(m) + "\n" for m in msgs),
                             capture_output=True, text=True, timeout=30, env={"PATH": "/usr/bin:/bin"}).stdout
        return [json.loads(line) for line in out.splitlines()]

    def test_handshake_and_tools(self):
        init, tools = self.exchange(
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}},
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
        self.assertEqual(init["result"]["protocolVersion"], "2025-06-18")
        self.assertIn("tools", init["result"]["capabilities"])
        self.assertEqual([t["name"] for t in tools["result"]["tools"]], ["screen", "act", "run"])

    def test_errors_are_results_or_rpc_errors(self):
        missing, unknown, bad = self.exchange(
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "act", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 2, "method": "resources/list"},
            "not an object")
        self.assertTrue(missing["result"]["isError"])
        self.assertEqual(missing["result"]["content"][0]["text"], "app is required")
        self.assertEqual(unknown["error"]["code"], -32601)
        self.assertEqual(bad["error"]["code"], -32600)


if __name__ == "__main__":
    unittest.main()
