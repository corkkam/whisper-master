from __future__ import annotations

import json
import os
import subprocess
import sys
import time
import unittest
from datetime import datetime, timedelta, timezone
from unittest import mock

from crew import config, control, events
from tests import fake_claude

Base = fake_claude.case_base()


class _Tty:
    """A stdin that says whether it is a terminal."""

    def __init__(self, tty):
        self.tty = tty

    def isatty(self):
        return self.tty


class Case(Base):
    """A person at a terminal runs the commands, unless a test says otherwise."""

    def setUp(self):
        super().setUp()
        p = mock.patch("crew.control.sys.stdin", _Tty(True))
        p.start()
        self.addCleanup(p.stop)

    def no_tty(self):
        p = mock.patch("crew.control.sys.stdin", _Tty(False))
        p.start()
        self.addCleanup(p.stop)


class StopResumeTests(Case):
    def test_stop_and_resume_project(self):
        code, _, _ = self.call(control.run_stop, self.args(global_=False, reason="budget"))
        stop = os.path.join(self.project, ".crew", "STOP")
        self.assertEqual(code, 0)
        text = fake_claude.read_text(stop)
        self.assertTrue(text.startswith("stopped ") and text.strip().endswith("budget"))
        self.assertTrue(config.stop_set(self.project))
        self.assertEqual(self.rows("event")[-1]["kind"], "stop.on")
        self.assertEqual(self.rows("event")[-1]["detail"], "budget")
        self.assertEqual(fake_claude.read_events(self.home)[-1]["event"], "stop.on")
        self.call(control.run_resume, self.args(global_=False))
        self.assertFalse(os.path.exists(stop))
        self.assertEqual(self.rows("event")[-1]["kind"], "stop.off")
        self.assertEqual(fake_claude.read_events(self.home)[-1]["event"], "stop.off")

    def test_global_stop(self):
        self.call(control.run_stop, self.args(global_=True, reason=None))
        self.assertTrue(os.path.exists(os.path.join(self.home, "STOP")))
        self.assertEqual(self.rows("event")[-1]["detail"], "manual")  # an unknown word becomes "manual"
        self.assertEqual(self.call(control.run_stop, self.args(global_=True, reason="  "))[0], 0)
        self.assertEqual(self.rows("event")[-1]["detail"], "manual")  # a blank reason does not crash
        self.call(control.run_resume, self.args(global_=True))
        self.assertFalse(config.stop_set(self.project))

    def test_resume_needs_a_tty(self):
        # review kit-safety 3: the Bash tool of an agent has no TTY, so it cannot clear STOP
        self.call(control.run_stop, self.args(global_=False, reason=None))
        self.no_tty()
        code, _, err = self.call(control.run_resume, self.args(global_=False))
        self.assertEqual(code, 2)
        self.assertIn("TTY", err)
        self.assertTrue(config.stop_set(self.project))

    def test_resume_without_file_is_ok(self):
        self.assertEqual(self.call(control.run_resume, self.args(global_=False))[0], 0)

    def test_outside_project(self):
        os.chdir(self.root)
        self.assertEqual(self.call(control.run_stop, self.args(global_=False, reason=None))[0], 8)
        self.assertEqual(self.call(control.run_stop, self.args(global_=True, reason=None))[0], 0)


class EmitTests(Case):
    def emit(self, **kw):
        base = dict(event="huddle.start", agent="nova", agents="pm,qa", task=None, note=None, session=None)
        base.update(kw)
        return self.call(control.run_emit, self.args(**base))

    def test_writes_crew_event(self):
        self.assertEqual(self.emit(session="s1")[0], 0)
        e = fake_claude.read_events(self.home)[-1]
        self.assertEqual((e["src"], e["event"], e["agent"], e["agents"], e["session"], e["project"]),
                         ("crew", "huddle.start", "nova", ["pm", "qa"], "s1", self.project))
        self.assertEqual(self.emit(event="huddle.round", note="round 2")[0], 0)
        self.assertEqual(fake_claude.read_events(self.home)[-1]["note"], "round 2")

    def test_rejects_bad_input(self):
        self.assertEqual(self.emit(event="run.start")[0], 2)
        self.assertEqual(self.emit(agent=None)[0], 2)
        self.assertEqual(self.emit(note="free text")[0], 2)
        self.assertEqual(self.emit(agent="ghost")[0], 2)
        self.assertEqual(self.emit(agents="pm,ghost")[0], 2)
        self.assertFalse(os.path.exists(os.path.join(self.home, "events.jsonl")))

    def test_outside_project(self):
        os.chdir(self.root)
        self.assertEqual(self.emit()[0], 8)


class StatusTests(Case):
    def test_last_event_per_agent(self):
        events.write_event(self.project, "run.start", "nova")
        events.write_event(self.project, "agent.start", "pm")
        events.write_event(self.project, "agent.stop", "pm", note="ok")
        events.write_event("/other/project", "agent.start", "qa")
        code, out, _ = self.call(control.run_status, self.args(json=True))
        d = json.loads(out)
        by = {a["id"]: a for a in d["agents"]}
        self.assertEqual((code, d["level"], d["stop"]["project"]), (0, "L3", False))
        self.assertEqual((by["nova"]["last_event"], by["pm"]["last_event"], by["pm"]["note"]),
                         ("run.start", "agent.stop", "ok"))
        self.assertIsNone(by["qa"]["last_event"])  # the other project's event does not count

    def test_project_path_may_be_a_symlink(self):
        link = os.path.join(self.root, "link")
        os.symlink(self.project, link)
        events.write_event(link, "agent.start", "pm")
        by = {a["id"]: a for a in json.loads(self.call(control.run_status, self.args(json=True))[1])["agents"]}
        self.assertEqual(by["pm"]["last_event"], "agent.start")

    def test_text_output(self):
        _, out, _ = self.call(control.run_status, self.args(json=False))
        self.assertIn("level L3, STOP: not set", out)


class MemoryTests(Case):
    def put(self, rel, body="x\n"):
        path = os.path.join(self.project, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        fake_claude.write_text(path, body)

    def test_component_files_in_load_order(self):
        for rel in ("AGENTS.md", "CLAUDE.md", "api/AGENTS.md", "api/CLAUDE.md", ".claude/agents/c-api.md",
                    "api/INTERFACE.md", "api/DECISIONS.md", ".crew/STATE.md"):
            self.put(rel)
        self.put(".claude/agent-memory/c-api/MEMORY.md", "line\n" * 300)
        code, out, _ = self.call(control.run_memory, self.args(agent="c-api", json=True))
        files = json.loads(out)["files"]
        self.assertEqual([f["path"] for f in files],
                         ["AGENTS.md", "CLAUDE.md", ".claude/agents/c-api.md",
                          ".claude/agent-memory/c-api/MEMORY.md", "api/INTERFACE.md", "api/DECISIONS.md",
                          "api/CLAUDE.md"])
        mem = files[3]
        self.assertEqual((mem["lines"], mem["bytes"]), (200, 999))  # the first 200 lines only
        self.assertEqual(files[0]["bytes"], 2)

    def test_lead_has_state(self):
        self.put(".crew/STATE.md", "state\n")
        self.put(".claude/agents/nova.md")
        _, out, _ = self.call(control.run_memory, self.args(agent="nova", json=False))
        self.assertIn(".crew/STATE.md", out)
        _, out, _ = self.call(control.run_memory, self.args(agent="pm", json=False))
        self.assertNotIn("STATE.md", out)

    def test_unknown_agent(self):
        self.assertEqual(self.call(control.run_memory, self.args(agent="ghost", json=False))[0], 2)


class CheckPublicTests(Case):
    def check(self, text):
        path = os.path.join(self.root, "t.txt")
        fake_claude.write_text(path, text)
        return self.call(control.run_check_public, self.args(text_file=path))

    def test_deny_word_exits_7(self):
        code, out, _ = self.check("Our REVENUE grew.")
        self.assertEqual((code, out.strip()), (7, "revenue"))

    def test_clean_text_exits_0(self):
        self.assertEqual(self.check("Fix the hotkey bug.")[0], 0)

    def test_project_deny_words(self):
        path = os.path.join(self.project, ".crew", "crew.json")
        d = json.loads(fake_claude.read_text(path))
        d["doctor"] = {"deny_words": ["secretword"]}
        fake_claude.write_text(path, json.dumps(d))
        self.assertEqual(self.check("revenue")[0], 0)
        self.assertEqual(self.check("a SecretWord here")[0], 7)

    def test_missing_file(self):
        self.assertEqual(self.call(control.run_check_public, self.args(text_file="/nope/x"))[0], 2)


class AutonomyTests(Case):
    def set(self, level, days=None):
        return self.call(control.run_autonomy, self.args(level=level, days=days))

    def autonomy(self):
        return json.loads(fake_claude.read_text(os.path.join(self.project, ".crew", "crew.json")))["autonomy"]

    def test_l2_clears_expiry_and_logs(self):
        code, _, _ = self.set("L2")
        a = self.autonomy()
        self.assertEqual((code, a["level"], a["expires_at"], a["set_by"]), (0, "L2", None, "owner"))
        ev = self.rows("event")[-1]
        self.assertEqual((ev["kind"], ev["level_from"], ev["level_to"]), ("autonomy", "L3", "L2"))
        self.assertEqual(config.effective_level(self.cfg(), self.rows()), "L2")

    def test_an_agent_environment_refuses_even_with_a_tty(self):
        for name in control.AGENT_ENV:
            with self.subTest(name=name), mock.patch.dict(os.environ, {name: "1"}):
                code, _, err = self.set("L2")
                self.assertEqual(code, 2)
                self.assertIn("an agent session", err)
                self.assertNotIn(name, err)  # the refusal must not tell an agent which variable to unset
        self.assertEqual(self.autonomy()["level"], "L3")

    def test_l5_needs_days_up_to_seven(self):
        self.assertEqual(self.set("L5")[0], 2)
        self.assertEqual(self.set("L5", 8)[0], 2)
        self.assertEqual(self.autonomy()["level"], "L3")
        self.assertEqual(self.set("L5", 7)[0], 0)
        a = self.autonomy()
        gap = datetime.fromisoformat(a["expires_at"]) - datetime.fromisoformat(a["set_at"])
        self.assertEqual((a["level"], gap), ("L5", timedelta(days=7)))
        self.assertEqual(config.effective_level(self.cfg(), self.rows()), "L5")

    def test_l4_defaults_to_30_days(self):
        self.assertEqual(self.set("L4")[0], 0)
        a = self.autonomy()
        self.assertEqual(datetime.fromisoformat(a["expires_at"]) - datetime.fromisoformat(a["set_at"]),
                         timedelta(days=30))
        self.assertEqual(self.set("L4", 31)[0], 2)

    def test_autonomy_needs_a_tty(self):
        # review kit-safety 3: an agent cannot raise its own level
        self.no_tty()
        code, _, err = self.set("L5", 7)
        self.assertEqual(code, 2)
        self.assertIn("TTY", err)
        self.assertEqual(self.autonomy()["level"], "L3")

    def test_bad_level_and_outside_project(self):
        self.assertEqual(self.set("L9")[0], 2)
        os.chdir(self.root)
        self.assertEqual(self.set("L2")[0], 8)

    def test_keeps_other_keys_and_resets_demotions(self):
        config.append_ledger(self.project, {"t": "event", "kind": "demote", "detail": "budget"})
        self.assertEqual(config.effective_level(self.cfg(), self.rows()), "L2")
        self.set("L3")
        self.assertEqual(config.effective_level(self.cfg(), self.rows()), "L3")
        d = json.loads(fake_claude.read_text(os.path.join(self.project, ".crew", "crew.json")))
        self.assertEqual(d["lead"], "nova")
        self.assertNotIn("gates", d)  # defaults are not written back


def old_reserve(case, run_id, minutes_ago):
    when = datetime.now(timezone.utc) - timedelta(minutes=minutes_ago)
    config.append_ledger(case.project, {"t": "reserve", "run_id": run_id, "task_id": "t-1", "cap_usd": 2.0,
                                        "ts": when.strftime("%Y-%m-%dT%H:%M:%S.000Z")})


class ConfigTests(Case):
    def get(self, **kw):
        base = dict(action="get", key=None, value=None, json=True)
        base.update(kw)
        return self.call(control.run_config, self.args(**base))

    def set(self, value, key="task_cap_usd", **kw):
        base = dict(action="set", key=key, value=value, json=True)
        base.update(kw)
        return self.call(control.run_config, self.args(**base))

    def text(self):
        return fake_claude.read_text(os.path.join(self.project, ".crew", "crew.json"))

    def lead(self, raw):
        return [a for a in raw["agents"] if a["id"] == "nova"][0]

    def test_get_shape_and_no_tty_needed(self):
        self.no_tty()
        code, out, _ = self.get()
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out), {"v": 1, "task_cap_usd": {"value": 3.0, "min": 1.05, "max": 10.0},
                                           "config_dir": None, "in_flight": False})
        self.assertIn("task_cap_usd 3.00 (1.05 to 10.00)", self.get(json=False)[1])

    def test_min_follows_the_lead_reserve_and_max_stops_at_25(self):
        raw = json.loads(self.text())
        self.lead(raw)["model"] = "sonnet"
        raw["budget"]["per_day_usd"] = 40
        fake_claude.write_text(os.path.join(self.project, ".crew", "crew.json"), json.dumps(raw))
        cap = json.loads(self.get()[1])["task_cap_usd"]
        self.assertEqual((cap["min"], cap["max"]), (0.35, 25.0))

    def test_value_is_the_cap_that_binds(self):
        raw = json.loads(self.text())
        raw["budget"]["per_task_usd"] = 5.0  # the lead's own cap of 3.0 binds
        fake_claude.write_text(os.path.join(self.project, ".crew", "crew.json"), json.dumps(raw))
        self.assertEqual(json.loads(self.get()[1])["task_cap_usd"]["value"], 3.0)

    def test_set_writes_both_keys_and_reads_back(self):
        before = json.loads(self.text())
        code, out, _ = self.set("4.0")
        self.assertEqual((code, json.loads(out)), (0, {"ok": True, "key": "task_cap_usd", "old": 3.0, "new": 4.0}))
        raw = json.loads(self.text())
        self.assertEqual((raw["budget"]["per_task_usd"], self.lead(raw)["max_budget_usd"]), (4.0, 4.0))
        self.assertEqual(json.loads(self.get()[1])["task_cap_usd"]["value"], 4.0)
        # Everything else is as it was: same keys in the same order, no defaults written back.
        self.assertEqual(list(raw), list(before))
        self.assertEqual(raw["agents"][1:], before["agents"][1:])
        self.assertNotIn("gates", raw)
        self.assertFalse(os.path.exists(os.path.join(self.project, ".crew", "crew.json.tmp")))

    def test_set_text_output_and_bounds_are_inclusive(self):
        code, out, _ = self.set("1.05", json=False)
        self.assertEqual((code, out.strip()), (0, "crew: task_cap_usd 3.00 -> 1.05"))
        self.assertEqual(self.set("10", json=False)[0], 0)

    def test_set_needs_a_tty_and_changes_no_byte(self):
        before = self.text()
        self.no_tty()
        code, out, err = self.set("4.0")
        self.assertEqual(code, 2)
        self.assertIn("TTY", err)
        self.assertFalse(json.loads(out)["ok"])
        self.assertEqual(self.text(), before)
        self.assertEqual(self.rows("event"), [])

    def test_unknown_key_and_missing_key(self):
        before = self.text()
        self.assertEqual(self.set("4.0", key="per_day_usd")[0], 2)
        self.assertEqual(self.set("4.0", key=None)[0], 2)
        self.assertEqual(self.get(key="per_day_usd")[0], 2)
        self.assertEqual(self.text(), before)

    def test_out_of_range_and_bad_numbers(self):
        before = self.text()
        for bad in ("1.04", "10.01", "0", "-1", "nan", "inf", "abc", "", None):
            with self.subTest(value=bad):
                code, out, _ = self.set(bad)
                self.assertEqual(code, 2)
                self.assertFalse(json.loads(out)["ok"])
        self.assertEqual(self.text(), before)

    def test_an_agent_environment_refuses_even_with_a_tty(self):
        before = self.text()
        for name in control.AGENT_ENV:
            with self.subTest(name=name), mock.patch.dict(os.environ, {name: "1"}):
                code, out, err = self.set("4.0")
                self.assertEqual((code, json.loads(out)["ok"]), (2, False))
                self.assertIn("an agent session", err)
                self.assertNotIn(name, err)
        self.assertEqual(self.text(), before)

    def test_open_reserve_refuses_and_an_old_one_does_not(self):
        before = self.text()
        old_reserve(self, "r-open", 5)
        code, out, _ = self.set("4.0")
        self.assertEqual(code, 10)
        self.assertFalse(json.loads(out)["ok"])
        self.assertEqual(self.text(), before)
        self.assertTrue(json.loads(self.get()[1])["in_flight"])
        config.append_ledger(self.project, {"t": "run", "run_id": "r-open", "cost_usd": 0.5})  # the run ended
        self.assertEqual(self.set("4.0")[0], 0)
        old_reserve(self, "r-crashed", 31)  # a crashed run leaves its reserve open for ever
        self.assertEqual(self.set("5.0")[0], 0)
        self.assertFalse(json.loads(self.get()[1])["in_flight"])

    def test_the_event_row_holds_no_value(self):
        self.set("4.0")
        ev = self.rows("event")[-1]
        self.assertEqual({k: v for k, v in ev.items() if k not in ("ts", "v")},
                         {"t": "event", "kind": "config", "detail": "task_cap_usd", "run_id": None,
                          "loop_id": None, "level_from": None, "level_to": None})

    def test_a_config_that_fails_doctor_is_not_written(self):
        raw = json.loads(self.text())
        raw["agents"][1]["effort"] = "turbo"  # D01 error
        fake_claude.write_text(os.path.join(self.project, ".crew", "crew.json"), json.dumps(raw))
        before = self.text()
        code, out, _ = self.set("4.0")
        self.assertEqual(code, 7)
        self.assertIn("effort must be one of", json.loads(out)["error"])
        self.assertEqual(self.text(), before)

    def test_outside_project(self):
        os.chdir(self.root)
        self.assertEqual(self.get()[0], 8)
        self.assertEqual(self.set("4.0")[0], 8)

    # ---- config_dir

    def login(self, name=".claude-shob"):
        folder = os.path.join(self.root, name)
        os.makedirs(folder, exist_ok=True)
        return folder

    def set_dir(self, value, **kw):
        return self.set(value, key="config_dir", **kw)

    def test_get_config_dir_in_json_and_text(self):
        self.assertIsNone(json.loads(self.get()[1])["config_dir"])
        self.assertIn("config_dir not set", self.get(json=False)[1])
        self.assertEqual(self.get(key="config_dir", json=False)[1].strip(), "config_dir not set")
        self.set_dir(self.login())
        self.no_tty()  # get needs no person
        self.assertEqual(json.loads(self.get()[1])["config_dir"], self.login())
        self.assertNotIn("config_dir", self.get(key="task_cap_usd", json=False)[1])

    def test_set_config_dir_writes_it_as_typed_and_reads_back(self):
        folder = self.login()
        before = json.loads(self.text())
        with mock.patch.dict(os.environ, {"HOME": self.root}):
            code, out, _ = self.set_dir("~/.claude-shob")
        self.assertEqual((code, json.loads(out)), (0, {"ok": True, "key": "config_dir", "old": None,
                                                       "new": "~/.claude-shob"}))
        raw = json.loads(self.text())
        self.assertEqual(raw["budget"]["config_dir"], "~/.claude-shob")  # the ~ stays, so the file moves with the user
        self.assertEqual(self.lead(raw), self.lead(before))  # the task cap is untouched
        self.assertEqual({k: v for k, v in raw.items() if k != "budget"}, {k: v for k, v in before.items() if k != "budget"})
        code, out, _ = self.set_dir(folder, json=False)
        self.assertEqual((code, out.strip()), (0, "crew: config_dir ~/.claude-shob -> %s" % folder))
        self.assertEqual(self.cfg()["budget"]["config_dir"], folder)

    def test_set_config_dir_refuses_a_bad_value_and_changes_no_byte(self):
        before = self.text()
        for bad in ("relative", os.path.join(self.root, "missing"), "~/nope", "", None):
            with self.subTest(value=bad):
                code, out, _ = self.set_dir(bad)
                self.assertEqual((code, json.loads(out)["ok"]), (2, False))
        self.assertEqual(self.text(), before)
        self.assertFalse(os.path.exists(os.path.join(self.root, "missing")))
        self.assertEqual(self.rows("event"), [])

    def test_set_config_dir_is_for_a_person_and_never_in_a_run(self):
        folder = self.login()
        before = self.text()
        self.no_tty()
        code, out, err = self.set_dir(folder)
        self.assertEqual((code, json.loads(out)["ok"]), (2, False))
        self.assertIn("TTY", err)
        with mock.patch.dict(os.environ, {"CREW_AGENT": "nova"}):
            self.assertEqual(self.set_dir(folder)[0], 2)
        self.assertEqual(self.text(), before)
        Case.setUp(self)  # a person again
        old_reserve(self, "r-open", 5)
        code, out, _ = self.set_dir(folder)
        self.assertEqual((code, json.loads(out)["ok"]), (10, False))
        self.assertEqual(self.text(), before)

    def test_the_config_dir_event_row_holds_no_value(self):
        self.set_dir(self.login())
        ev = self.rows("event")[-1]
        self.assertEqual((ev["kind"], ev["detail"]), ("config", "config_dir"))
        self.assertNotIn(self.login(), json.dumps(ev))


class InFlightAutonomyTests(Case):
    def test_autonomy_is_refused_while_a_run_is_in_flight(self):
        old_reserve(self, "r-open", 2)
        code, _, err = self.call(control.run_autonomy, self.args(level="L2", days=None))
        self.assertEqual(code, 10)
        self.assertIn("in flight", err)
        self.assertEqual(json.loads(fake_claude.read_text(os.path.join(self.project, ".crew", "crew.json")))
                         ["autonomy"]["level"], "L3")
        self.assertEqual(self.rows("event"), [])
        config.append_ledger(self.project, {"t": "run", "run_id": "r-open", "cost_usd": 0.5})
        self.assertEqual(self.call(control.run_autonomy, self.args(level="L2", days=None))[0], 0)


class AgentAncestorTests(Case):
    """control._person refuses a caller that has an agent above it in the process tree. It is the fence for the
    person-only commands: an unset variable and a pty wrapper do not get past it."""

    def agent_above(self, value):
        p = mock.patch.object(control, "_agent_ancestor", return_value=value)
        p.start()
        self.addCleanup(p.stop)

    def person_commands(self):
        return {"resume": lambda: self.call(control.run_resume, self.args(global_=False)),
                "autonomy": lambda: self.call(control.run_autonomy, self.args(level="L2", days=None)),
                "config set": lambda: self.call(control.run_config, self.args(action="set", key="task_cap_usd",
                                                                              value="4.0", json=True))}

    def test_an_agent_ancestor_refuses_all_three_commands_with_a_tty_and_no_variable(self):
        self.call(control.run_stop, self.args(global_=False, reason=None))
        cfg_path = os.path.join(self.project, ".crew", "crew.json")
        before = fake_claude.read_text(cfg_path)
        self.agent_above(True)
        for name, run in self.person_commands().items():
            with self.subTest(command=name):
                code, _, err = run()
                self.assertEqual(code, 2)
                self.assertIn("an agent session", err)
                for word in control.AGENT_ENV + ("claude", "codex", "ancestor", "parent", "process"):
                    self.assertNotIn(word.lower(), err.lower(), "the refusal must not hint at the check")
        self.assertTrue(config.stop_set(self.project))
        self.assertEqual(fake_claude.read_text(cfg_path), before)

    def test_no_agent_ancestor_and_a_tty_is_a_person(self):
        self.agent_above(False)
        for name, run in self.person_commands().items():
            with self.subTest(command=name):
                self.assertEqual(run()[0], 0)

    def test_the_text_is_the_same_for_the_variable_and_the_ancestor(self):
        self.agent_above(True)
        _, _, by_ancestor = self.person_commands()["autonomy"]()
        self.agent_above(False)
        with mock.patch.dict(os.environ, {"CLAUDECODE": "1"}):
            _, _, by_variable = self.person_commands()["autonomy"]()
        self.assertEqual(by_ancestor, by_variable)

    def test_a_failed_ps_is_closed_for_an_agent_environment_and_open_without_one(self):
        self.agent_above(None)
        with mock.patch.dict(os.environ, {"CREW_AGENT": "lead"}):
            self.assertEqual(self.person_commands()["autonomy"]()[0], 2)
        self.assertEqual(self.person_commands()["autonomy"]()[0], 0)  # no variable, a TTY: the TTY test decides
        self.no_tty()
        code, _, err = self.person_commands()["resume"]()
        self.assertEqual(code, 2)
        self.assertIn("TTY", err)


class AncestorWalkTests(unittest.TestCase):
    """_agent_ancestor on a table of fake processes: pid -> (ppid, comm, args)."""

    APP = "/Applications/Typing.sucks Dev.app/Contents/MacOS/WhisperMasterDev"

    def walk(self, table, start):
        calls = []

        def fake_ps(*args):
            calls.append(args)
            row = table.get(int(args[-1]))
            if row is None:
                return None
            return ("%d %s" % (row[0], row[1])) if args[1] == "ppid=,comm=" else row[2]

        with mock.patch.object(control, "_ps", fake_ps), mock.patch("crew.control.os.getppid", return_value=start):
            return control._agent_ancestor(), calls

    def test_the_app_chain_is_a_person_and_script_is_not_an_agent(self):
        table = {300: (200, "/usr/bin/script", ""), 200: (100, self.APP, ""), 100: (1, "/sbin/launchd", "")}
        result, calls = self.walk(table, 300)
        self.assertIs(result, False)
        self.assertEqual([c[-1] for c in calls], ["300", "200", "100"])  # it stops at pid 1 and never asks for it

    def test_a_terminal_chain_is_a_person(self):
        table = {30: (20, "-/bin/zsh", ""), 20: (10, "/usr/bin/login", ""), 10: (1, "/Applications/cmux.app/x/cmux", "")}
        self.assertIs(self.walk(table, 30)[0], False)

    def test_a_parent_of_pid_1_has_no_calls(self):
        self.assertEqual(self.walk({}, 1), (False, []))

    def test_claude_or_codex_anywhere_above_is_an_agent(self):
        for comm in ("/Users/me/.local/bin/claude", "./claude", "claude", "/opt/x/Claude", "/Users/me/.local/bin/codex",
                     "/x/CODEX"):
            with self.subTest(comm=comm):
                table = {300: (250, "/usr/bin/script", ""), 250: (200, "/bin/zsh", ""), 200: (100, comm, ""),
                         100: (1, "/sbin/launchd", "")}
                self.assertIs(self.walk(table, 300)[0], True)

    def test_a_name_that_only_contains_the_word_is_not_an_agent(self):
        for comm in ("/x/claude-notes", "/x/codex-helper", "/x/not-claude", "/Users/me/claude/tool"):
            with self.subTest(comm=comm):
                self.assertIs(self.walk({300: (100, comm, ""), 100: (1, "/sbin/launchd", "")}, 300)[0], False)

    def test_a_node_process_is_an_agent_only_when_its_command_line_runs_one(self):
        runs = ["node /Users/me/.nvm/versions/node/v24/bin/claude -p hi",
                "node /Users/me/.nvm/versions/node/v24/lib/node_modules/@anthropic-ai/claude-code/cli.js",
                "node /Users/me/.nvm/versions/node/v24/lib/node_modules/@openai/codex/bin/codex.js exec x",
                "node /x/bin/codex", "node --no-warnings /x/bin/claude"]
        other = ["node /srv/app/server.js", "node /Users/me/.claude-shob/hooks/log.js", "node /x/claude-notes/build.js",
                 "node /x/npm-cli.js run build", "node"]
        for args, want in [(a, True) for a in runs] + [(a, False) for a in other]:
            with self.subTest(args=args):
                table = {300: (200, "/usr/bin/script", ""), 200: (100, "/opt/homebrew/bin/node", args),
                         100: (1, "/sbin/launchd", "")}
                result, calls = self.walk(table, 300)
                self.assertIs(result, want)
                self.assertEqual([c[1] for c in calls if c[1] == "args="], ["args="])  # the command line of node only

    def test_the_command_line_is_read_for_node_and_for_no_other_process(self):
        table = {300: (200, "/bin/zsh", "zsh -c claude"), 200: (100, "/usr/bin/python3", "python3 claude.py"),
                 100: (1, "/sbin/launchd", "")}
        result, calls = self.walk(table, 300)
        self.assertIs(result, False)
        self.assertTrue(all(c[1] == "ppid=,comm=" for c in calls))

    def test_the_walk_ends_after_64_steps_and_a_chain_that_deep_counts_as_an_agent(self):
        table = {pid: (pid + 1, "/bin/sh", "") for pid in range(2, 200)}
        result, calls = self.walk(table, 2)
        self.assertIs(result, True)  # nesting must not push a real claude out of the walk
        self.assertEqual(len(calls), control.MAX_ANCESTORS)
        table = {pid: (pid + 1, "/bin/sh", "") for pid in range(2, 2 + control.MAX_ANCESTORS - 1)}
        table[2 + control.MAX_ANCESTORS - 1] = (1, "/bin/sh", "")
        self.assertIs(self.walk(table, 2)[0], False)  # exactly 64 levels that end at pid 1 are fine

    def test_a_failure_of_ps_is_none(self):
        self.assertIsNone(self.walk({300: (100, "/bin/sh", "")}, 400)[0])  # no such process
        with mock.patch.object(control, "_ps", return_value="not-a-pid /bin/sh"), \
                mock.patch("crew.control.os.getppid", return_value=5):
            self.assertIsNone(control._agent_ancestor())
        node = {300: (100, "/opt/homebrew/bin/node", None), 100: (1, "/sbin/launchd", "")}
        self.assertIsNone(self.walk(node, 300)[0])  # the command line of a node process is missing

    def test_ps_runs_by_absolute_path_with_a_timeout(self):
        with mock.patch("crew.control.subprocess.run") as run:
            run.return_value = mock.Mock(returncode=0, stdout="  12 /bin/zsh\n")
            self.assertEqual(control._ps("-o", "ppid=,comm=", "-p", "5"), "12 /bin/zsh")
        self.assertEqual(run.call_args.args[0], ["/bin/ps", "-o", "ppid=,comm=", "-p", "5"])  # not found through PATH
        self.assertEqual(run.call_args.kwargs["timeout"], control.PS_TIMEOUT_S)

    def test_ps_is_none_on_every_failure(self):
        for effect in (OSError("no ps"), subprocess.TimeoutExpired("ps", 3)):
            with self.subTest(effect=type(effect).__name__), mock.patch("crew.control.subprocess.run", side_effect=effect):
                self.assertIsNone(control._ps("-p", "5"))
        for result in (mock.Mock(returncode=1, stdout=""), mock.Mock(returncode=0, stdout="  \n")):
            with self.subTest(returncode=result.returncode), mock.patch("crew.control.subprocess.run", return_value=result):
                self.assertIsNone(control._ps("-p", "5"))

    @unittest.skipUnless(os.access("/bin/ps", os.X_OK), "needs /bin/ps")
    def test_the_real_ps_gives_the_parent_and_the_name_of_this_process(self):
        parts = control._ps("-o", "ppid=,comm=", "-p", str(os.getpid())).split(None, 1)
        self.assertEqual((int(parts[0]), os.path.basename(parts[1]).lower().startswith("python")),
                         (os.getppid(), True))
        self.assertIn(control._agent_ancestor(), (True, False))  # the answer depends on who runs the tests


@unittest.skipUnless(sys.platform == "darwin" and os.access("/usr/bin/script", os.X_OK), "needs /usr/bin/script of macOS")
class PtyTests(Base):
    """The app runs the person-only commands under `script -q /dev/null`. Prove that gives the child a TTY."""
    BIN = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "bin", "crew")
    SCRIPT = ["/usr/bin/script", "-q", "/dev/null"]

    # Forks and exits, so the child has launchd as its parent, as the app's child has: no claude that runs these tests is
    # an ancestor of it. The child writes its exit code and output to a file.
    ORPHAN = ("import json, os, subprocess, sys\n"
              "out, cwd, argv = sys.argv[1], sys.argv[2], sys.argv[3:]\n"
              "if os.fork():\n"
              "    os._exit(0)\n"
              "r = subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True, text=True, cwd=cwd)\n"
              "with open(out + '.tmp', 'w') as fh:\n"
              "    json.dump([r.returncode, r.stdout], fh)\n"
              "os.rename(out + '.tmp', out)\n")

    def run_cmd(self, argv, env=None):
        # stdin is /dev/null, as it is for the app
        return subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60,
                              cwd=self.project, env=env)

    def run_orphaned(self, argv):
        out = os.path.join(self.root, "orphan-%d.json" % time.monotonic_ns())
        subprocess.run([sys.executable, "-c", self.ORPHAN, out, self.project] + argv, check=True, timeout=30)
        deadline = time.monotonic() + 60
        while not os.path.exists(out) and time.monotonic() < deadline:
            time.sleep(0.05)
        code, stdout = json.loads(fake_claude.read_text(out))
        return subprocess.CompletedProcess(argv, code, stdout, "")

    def last_json(self, out):
        # script echoes the EOF key of its closed stdin first: the line starts with "^D" and two backspaces
        line = [x for x in out.splitlines() if "{" in x][-1]
        return json.loads(line[line.index("{"):])

    def test_script_gives_the_child_a_tty_and_keeps_its_exit_code(self):
        probe = ["/bin/sh", "-c", "test -t 0; exit $?"]
        self.assertEqual(self.run_cmd(probe).returncode, 1)
        self.assertEqual(self.run_cmd(self.SCRIPT + probe).returncode, 0)
        self.assertEqual(self.run_cmd(self.SCRIPT + ["/bin/sh", "-c", "exit 7"]).returncode, 7)

    def test_person_only_commands_work_under_script_and_refuse_without_it(self):
        cfg_path = os.path.join(self.project, ".crew", "crew.json")
        set_cap = [sys.executable, self.BIN, "config", "set", "task_cap_usd", "4.0", "--json"]
        before = fake_claude.read_text(cfg_path)
        r = self.run_cmd(set_cap)
        self.assertEqual(r.returncode, 2)
        self.assertEqual(fake_claude.read_text(cfg_path), before)
        # launchd is the parent, as for the app: a claude that runs these tests would be an ancestor otherwise
        r = self.run_orphaned(self.SCRIPT + set_cap)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(self.last_json(r.stdout), {"ok": True, "key": "task_cap_usd", "old": 3.0, "new": 4.0})
        r = self.run_orphaned(self.SCRIPT + [sys.executable, self.BIN, "autonomy", "L2"])
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(json.loads(fake_claude.read_text(cfg_path))["autonomy"]["level"], "L2")
        r = self.run_orphaned(self.SCRIPT + set_cap[:5] + ["10.01", "--json"])  # above per_day_usd: the exit code comes back
        self.assertEqual((r.returncode, self.last_json(r.stdout)["ok"]), (2, False))

    def python_named_claude(self):
        """A link named claude to a python that ps then shows as .../claude, or None.

        A framework python re-executes Python.app, so ps shows "Python" and the check would pass for the wrong
        reason (CI). The /usr/bin shims are never linked: they choose the program by the name they are called with,
        so a link named claude would start the real claude.
        """
        fake = os.path.join(self.root, "agent-bin", "claude")
        os.makedirs(os.path.dirname(fake), exist_ok=True)
        show = ("import os, subprocess; print(subprocess.run(['ps', '-o', 'comm=', '-p', str(os.getpid())], "
                "capture_output=True, text=True).stdout.strip())")
        app = os.path.join(sys.base_prefix, "Resources", "Python.app", "Contents", "MacOS", "Python")
        for exe in (sys.executable, os.path.realpath(sys.executable), app):
            if exe.startswith("/usr/bin/") or not os.path.isfile(exe):
                continue
            if os.path.lexists(fake):
                os.remove(fake)
            os.symlink(exe, fake)
            r = self.run_cmd([fake, "-c", show])
            if r.returncode == 0 and os.path.basename(r.stdout.strip()) == "claude":
                return fake
        return None

    def test_a_claude_above_script_refuses_with_no_variable_set(self):
        # an executable that is named claude, and a pty and no variable: only the process check can refuse this
        cfg_path = os.path.join(self.project, ".crew", "crew.json")
        before = fake_claude.read_text(cfg_path)
        fake = self.python_named_claude()
        if fake is None:
            self.skipTest("no python here runs under the name claude")
        run = "import subprocess, sys; sys.exit(subprocess.call(sys.argv[1:], stdin=subprocess.DEVNULL))"
        for command in (["autonomy", "L2"], ["config", "set", "task_cap_usd", "3.5"], ["resume"]):
            with self.subTest(command=command[0]):
                r = self.run_cmd([fake, "-c", run] + self.SCRIPT + [sys.executable, self.BIN] + command)
                self.assertEqual(r.returncode, 2, r.stdout)
                self.assertIn("an agent session", r.stdout)
                self.assertEqual(fake_claude.read_text(cfg_path), before)

    def test_a_pty_wrapper_does_not_get_an_agent_past_the_check(self):
        cfg_path = os.path.join(self.project, ".crew", "crew.json")
        before = fake_claude.read_text(cfg_path)
        env = dict(os.environ, CREW_AGENT="lead")  # what a run's agent has in its Bash tool
        # pty.fork and a read loop, not pty.spawn: on macOS Python 3.9 spawn never returns once the child is gone
        pty_run = ("import os, pty, sys\n"
                   "pid, fd = pty.fork()\n"
                   "if pid == 0:\n"
                   "    os.execv(sys.argv[1], sys.argv[1:])\n"
                   "while True:\n"
                   "    try:\n"
                   "        if not os.read(fd, 4096):\n"
                   "            break\n"
                   "    except OSError:\n"
                   "        break\n"
                   "sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))\n")
        pty_spawn = [sys.executable, "-c", pty_run]
        for wrapper in (self.SCRIPT, pty_spawn):
            for command in (["autonomy", "L2"], ["config", "set", "task_cap_usd", "3.5"]):
                with self.subTest(wrapper=wrapper[0], command=command[0]):
                    r = self.run_cmd(wrapper + [sys.executable, self.BIN] + command, env=env)
                    self.assertEqual(r.returncode, 2, r.stdout)
                    self.assertEqual(fake_claude.read_text(cfg_path), before)


if __name__ == "__main__":
    unittest.main()
