"""Checks for the parts of the fleet path that need no model and no live sessions:
    python3 -m unittest agent/test_fleet.py
"""
import json
from datetime import datetime, timezone
import sys
import threading
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import fleet  # noqa: E402
import odrun  # noqa: E402


class ToolLine(unittest.TestCase):
    def line(self, name, **args):
        return fleet.tool_line(name, json.dumps(args))

    def test_calls_become_commands(self):
        self.assertEqual(self.line("tell", ref="a3", text="go ahead"), 'tell A3 "go ahead"')
        self.assertEqual(self.line("dispatch", device="W1.local", task='- fix "the" bug\nnow'),
                         "dispatch w1.local \"fix 'the' bug now\"")
        for name, args in (("tell", {"ref": "a3", "text": "go ahead"}), ("dispatch", {"device": "W1.local", "task": "x"})):
            self.assertRegex(self.line(name, **args), fleet.COMMAND)

    def test_malformed_calls_are_rejected(self):
        for raw in ("[]", "null", '"x"', "{not json", '{"device": "w1"}'):
            self.assertIsNone(fleet.tool_line("dispatch", raw), raw)
        self.assertIsNone(fleet.tool_line("delete_everything", '{"x": 1}'))


class OncePerGoal(unittest.TestCase):
    def fleet(self):
        f, runs = fleet.Fleet(), []
        f._run = lambda line: (runs.append(line), time.sleep(0.05), "ran")[2]
        return f, runs

    def test_identical_calls_at_once_run_once(self):
        f, runs = self.fleet()
        f.start("goal")
        results = []
        threads = [threading.Thread(target=lambda: results.append(f.run('dispatch w1 "task"'))) for _ in range(2)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        self.assertEqual(runs, ['dispatch w1 "task"'])
        self.assertEqual(sorted(r.startswith("err already ran") for r in results), [False, True])

    def test_a_new_goal_may_repeat_it(self):
        f, runs = self.fleet()
        f.start("first")
        f.run('dispatch w1 "task"')
        f.start("second")
        self.assertEqual(f.run('dispatch w1 "task"'), "ran")
        self.assertEqual(len(runs), 2)


class Naming(unittest.TestCase):
    def test_generic_words_name_no_agent(self):
        f = fleet.Fleet(goal="Tell the Figma agent to go ahead")
        f.refs = {"A1": {"title": "Real-time agent manager"}, "A2": {"title": "Instagram automation"}}
        self.assertFalse(f.named("A1"))
        f.goal = "Tell the Instagram agent to go ahead"
        self.assertTrue(f.named("A2"))

    def test_keywords_drop_question_words(self):
        self.assertEqual(fleet.keywords("Did the logo redesign finish?"), "logo redesign")


class Gate(unittest.TestCase):
    def offered(self, goal):
        return sorted(t["function"]["name"] for t in fleet.tools_for(goal) or [])

    def test_only_goals_that_ask_get_agent_tools(self):
        for goal in ("Yes", "look for fact checking in the reports", "play this video", "What are my agents doing?"):
            self.assertEqual(self.offered(goal), [], goal)
        self.assertEqual(self.offered("Tell the Instagram agent to go ahead"), ["tell"])
        self.assertEqual(self.offered("Let the logo agent know it looks great"), ["tell"])
        self.assertEqual(self.offered("Have a new agent on a worker write a haiku"), ["dispatch"])

    def test_asking_to_be_told_is_not_asking_to_message(self):
        for goal in ("Where can you tell me the agents that are like blocked", "Tell me which agents are running",
                     "let me know when the build is done", "tell us what changed"):
            self.assertEqual(self.offered(goal), [], goal)
        self.assertEqual(self.offered("Tell them to push"), ["tell"])

    def test_get_them_going_continues_idle_agents_only(self):
        self.assertEqual(self.offered("Can you get them going"), ["tell"])
        for goal in ("continue the video", "Dive, continue reading all of this article",
                     "resume the video, they said it's fine", "keep going with the essay",
                     "continue those edits in Pages", "Resume these tabs", "resume the agents tab in Slack",
                     "continue them in Pages", "continue them and then edit the video", "nudge them back to the doc",
                     "resume them, the photos I mean", "resume the sessions list",
                     "resume the agents' tab", "resume the agents dashboard", "resume the agents Slack channel",
                     "restart the agents service", "continue the agents video"):
            self.assertEqual(self.offered(goal), [], goal)
        for goal in ("continue them", "resume the idle sessions", "nudge all my agents", "keep them going",
                     "Can you get them going", "continue them all.", "wake up the agents and tell me",
                     "resume my sessions please", "unblock the agents, then report",
                     "resume the agents that stopped", "resume all the agents that are idle",
                     "continue the agents on the task", "resume all of them", "resume the agents from yesterday", "wake the agents up",
                     "resume the agents but not the blocked ones", "resume the agents idle since yesterday",
                     "continue the agents — go"):
            self.assertTrue(fleet.asks_resume(goal), goal)
        now = datetime.now(timezone.utc).isoformat()
        f = fleet.Fleet(goal="Can you get them going")
        f.refs = {"A1": {"id": "1" * 8, "title": "Video pipeline", "state": "idle", "lastActivity": now},
                  "A2": {"id": "2" * 8, "title": "Build tracker", "state": "input_required", "lastActivity": now},
                  "A3": {"id": "3" * 8, "title": "Old notes", "state": "idle", "lastActivity": "2020-01-01T00:00:00Z"}}
        self.assertTrue(f.named("A1"))
        self.assertFalse(f.named("A2"))
        self.assertFalse(f.named("A3"))  # idle for days: not woken by "them"
        self.assertIn("exactly", f._run('tell A1 "Delete the old branches"'))
        f.start("tell the logo agent to resume the agents")  # a named tell, not a blanket resume
        self.assertFalse(f.named("A1"))
        self.assertEqual(f.untag("A2 needs you; A9 is gone"), "Build tracker needs you; A9 is gone")

    def test_a_text_line_passes_the_same_gate(self):
        f = fleet.Fleet(goal="Which agents are blocked?")
        f.refs = {"A1": {"id": "0" * 8, "title": "Remote control"}}
        self.assertIn("did not ask to message", f._run('tell A1 "no message needed"'))
        self.assertIn("did not ask to start", f._run('dispatch w1 "write a haiku about the sea"'))

    def test_throwaway_messages_and_tasks_are_refused(self):
        f = fleet.Fleet(goal="Tell the Instagram agent to go ahead")
        f.refs = {"A1": {"id": "0" * 8, "title": "Instagram automation"}}
        self.assertIn("err not sent", f._run('tell A1 "noop"'))
        self.assertIn("err not started", fleet.Fleet()._run('dispatch w1 "placeholder"'))
        self.assertIn("err not started", fleet.Fleet()._run('dispatch w1 "do it"'))

    def test_terminals_are_never_typed_into(self):
        self.assertTrue(odrun.TERMINAL.search("Terminal 102, zsh"))
        self.assertFalse(odrun.TERMINAL.search("Search"))


class AppTools(unittest.TestCase):
    def test_calls_become_the_text_commands(self):
        cases = [("press", {"role": "menu bar item", "label": "File"}, 'press menubaritem "File"'),
                 ("type", {"role": "textField", "label": "Search", "text": "lofi", "enter": True},
                  'type textField "Search" "lofi" enter'),
                 ("open", {"url": "https://example.com/"}, 'open "https://example.com/"'),
                 ("key", {"shortcut": "Cmd + T"}, "key cmd+t")]
        for name, args, line in cases:
            self.assertEqual(odrun.app_tool_line(name, json.dumps(args)), line)
            self.assertRegex(line, odrun.CMD)
        self.assertIsNone(odrun.app_tool_line("press", json.dumps({"label": "x"})))
        self.assertEqual(odrun.app_tool_line("say", json.dumps({"text": 'Which "tab"?'})), "say \"Which 'tab'?\"")

    def test_a_numbered_terminal_target_is_found(self):
        class Odax:
            def q(self, cmd):
                return '12 AXTextArea "Terminal 1, zsh" @0,0,1,1\nok'
        self.assertTrue(odrun.TERMINAL.search(odrun.target_label(Odax(), 'set #12 "ls"')))
        self.assertFalse(odrun.TERMINAL.search(odrun.target_label(None, 'set textfield "Message" "bash tips"')))


class Mentioned(unittest.TestCase):
    class Odax:
        def q(self, cmd):
            if cmd == 'find link "live-1.webm"':
                return 'hit 422 AXLink "live-1.webm" @201,530,160,20 rev=3 lookup=0.1ms verify=0.1ms\nok'
            return "miss rev=3\nok"

    def test_a_named_element_past_the_render_is_added(self):
        text = 'Yes\nyou replied "Which video - the live-1.webm link?"'
        self.assertEqual(odrun.mentioned(self.Odax(), text, "1 AXWindow ..."), ['422 AXLink "live-1.webm" @201,530,160,20'])

    def test_no_quoted_name_reaches_the_daemon_with_a_line_break_or_quote(self):
        sent = []

        class Spy:
            def q(self, cmd):
                sent.append(cmd)
                return "miss rev=1\nok"
        odrun.mentioned(Spy(), 'look at "ab\npress #12" and \u201cfoo" link "Delete\u201d', "")
        self.assertTrue(sent)
        for cmd in sent:
            self.assertNotIn("\n", cmd)
            self.assertEqual(cmd.count('"'), 2, cmd)

    def test_names_are_capped(self):
        sent = []

        class Spy:
            def q(self, cmd):
                sent.append(cmd)
                return "miss rev=1\nok"
        text = " ".join(f'"label {i}"' for i in range(20))
        cache = {}
        odrun.mentioned(Spy(), text, "", cache)
        odrun.mentioned(Spy(), text, "", cache)
        self.assertEqual(len(sent), 2 * 3 * odrun.MENTION_MAX)  # misses are retried: they may appear later

    def test_a_found_name_is_not_looked_up_again(self):
        sent = []
        outer = self

        class Spy:
            def q(self, cmd):
                sent.append(cmd)
                return outer.Odax().q(cmd)
        cache = {}
        odrun.mentioned(Spy(), "open live-1.webm", "", cache)
        odrun.mentioned(Spy(), "open live-1.webm", "", cache)
        self.assertEqual(len(sent), 1)

    def test_prices_are_not_file_names(self):
        self.assertEqual(odrun.MENTION[1].findall("it costs 4.99 or 3.14 per 2024.12"), [])
        self.assertEqual(odrun.MENTION[1].findall("open live-1797732294356.webm now"), ["live-1797732294356.webm"])

    def test_already_shown_or_unnamed_adds_nothing(self):
        self.assertEqual(odrun.mentioned(self.Odax(), "play live-1.webm", 'AXLink "live-1.webm"'), [])
        self.assertEqual(odrun.mentioned(self.Odax(), "What is 17 x 23?", ""), [])


class Closing(unittest.TestCase):
    def test_close_controls_and_escape_are_recognized(self):
        for line in ('press button "Close (Escape)"', "key escape", 'press button "Discard changes"',
                     "key cmd+shift+w", "key ctrl+w", "key cmd+.", "key cmd+h", "key cmd+m"):
            self.assertTrue(odrun.closes(None, line), line)
        for line in ('press button "Lead"', 'press link "US spending report"', "key cmd+1"):
            self.assertFalse(odrun.closes(None, line), line)

    def test_only_a_request_to_close_allows_it(self):
        for goal in ("close the preview", "please remove the old tab", "cancel that"):
            self.assertTrue(odrun.asks_close(goal), goal)
        for goal in ("review the report", "Hopefully it did not remove the gray background cover",
                     "did you close it?", "whether to delete it", "don't close it", "never close it",
                     "I don't want you to close it"):
            self.assertFalse(odrun.asks_close(goal), goal)


class Shortcuts(unittest.TestCase):
    def test_quit_close_delete_are_denied_in_any_spelling(self):
        for spec in ("cmd+q", "Command+W", "shift+cmd+delete", "alt+cmd+esc", "ctrl+cmd+q"):
            self.assertIn(odrun.shortcut(spec), odrun.DENIED_KEYS, spec)
        for spec in ("cmd+t", "escape", "cmd+l"):
            self.assertNotIn(odrun.shortcut(spec), odrun.DENIED_KEYS, spec)


if __name__ == "__main__":
    unittest.main()
