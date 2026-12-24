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

# A child that asks to confirm twice the way `odrun --serve` does and prints each decision.
ASKER = f"""
import sys; sys.path.insert(0, {str(HERE)!r})
import odrun
odrun.SERVING = True
odrun.CONFIRM_WAIT_S = 1
for _ in range(2):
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
    def ask(self, *answers):
        """Answers the child's two asks in turn (None: no answer) and returns its decisions."""
        out = []
        with subprocess.Popen([sys.executable, "-c", ASKER], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              text=True) as p:
            for n, answer in enumerate(answers, 1):
                self.assertEqual(json.loads(p.stdout.readline()), {"confirm": 'press button "Send" in Mail', "id": n})
                for line in answer or []:
                    p.stdin.write(line + "\n")
                    p.stdin.flush()
                out.append(p.stdout.readline().strip())
        return out

    def test_only_true_with_the_asked_id_confirms(self):
        self.assertEqual(self.ask(['{"confirm": true, "id": 1}'], ['{"confirm": false, "id": 2}']),
                         ["decided True", "decided False"])
        self.assertEqual(self.ask(['{"confirm": "yes", "id": 1}'], ["not json", '{"confirm": true, "id": 2}']),
                         ["decided False", "decided True"])

    def test_a_late_click_never_approves_the_next_ask(self):
        # No answer to ask 1 within the wait; its late click arrives during ask 2 and is dropped.
        self.assertEqual(self.ask(None, ['{"confirm": true, "id": 1}']), ["decided False", "decided False"])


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

    def test_unknown_tools_and_versions(self):
        init, tool, odd = self.exchange(
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "1999-01-01"}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "rm", "arguments": {"app": "x"}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "act", "arguments": []}})
        self.assertEqual(init["result"]["protocolVersion"], "2025-06-18")
        self.assertEqual(tool["error"]["code"], -32602)
        self.assertTrue(odd["result"]["isError"])


if __name__ == "__main__":
    unittest.main()
