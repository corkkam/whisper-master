from __future__ import annotations

import argparse
import contextlib
import io
import json
import os
import shutil
import signal
import subprocess
import sys
import threading
import time
import unittest
from unittest import mock

from crew import budget, cli, config, runner
from tests import fake_claude
from tests.fake_claude import FakeDoctor

Case = fake_claude.case_base()

RUN_KEYS = {"t", "v", "ts", "run_id", "task_id", "loop_id", "purpose", "agent", "account", "engine", "model",
            "effort", "session_id", "cap_usd", "autonomous", "subtype", "is_error", "num_turns", "cost_usd",
            "cost_estimated", "duration_ms", "model_usage", "subagents", "win_before", "win_after",
            "hash_changes", "crew_result", "outcome", "exit_code"}
EVENT_KEYS = {"t", "v", "ts", "kind", "detail", "run_id", "loop_id", "level_from", "level_to"}


def edit_cfg(case, fn):
    path = os.path.join(case.project, ".crew", "crew.json")
    with open(path) as fh:
        d = json.load(fh)
    fn(d)
    with open(path, "w") as fh:
        json.dump(d, fh)


def make_l4(case):
    edit_cfg(case, lambda d: (d["autonomy"].update(level="L4", set_at=fake_claude._now_iso(),
                                                   expires_at=fake_claude._later_iso(3)),
                              d["budget"].update(overage_guard_verified=True)))


class ArgvTests(Case):
    def expected(self, cap, mode, session, task, auto=False):
        argv = [self.claude, "-p", "--agent", "nova", "--session-id", session, "--name", "crew:nova:" + task,
                "--output-format", "stream-json", "--verbose", "--max-budget-usd", cap, "--max-turns", "100",
                "--model", "opus", "--effort", "high", "--settings", '{"autoContinueAtUsageLimit":false}',
                "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}',
                "--disallowedTools", "CronCreate CronDelete RemoteTrigger SendMessage SendUserFile Monitor",
                "--permission-mode", mode]
        return argv + (["--permission-prompts", "none"] if auto else [])

    def setUp(self):
        super().setUp()
        self.claude = os.environ["CREW_CLAUDE_BIN"]

    def dry(self, **kw):
        code, out, _ = self.call(runner.run_run, self.args(dry_run=True, task_id="t-1", **kw))
        self.assertEqual(code, 0)
        self.assertEqual(self.rows(), [])  # a dry run writes nothing
        first = out.splitlines()[0]
        return json.loads(first), out

    def test_dry_run_l3(self):
        argv, out = self.dry()
        sid = argv[argv.index("--session-id") + 1]
        self.assertEqual(argv, self.expected("2.00", "auto", sid, "t-1"))
        self.assertIn("level=L3 cap_usd=2.00 approved=false purpose=task", out)
        self.assertNotIn("do it", json.dumps(argv))  # the task goes on stdin

    def test_dry_run_l1(self):
        edit_cfg(self, lambda d: d["autonomy"].update(level="L1"))
        argv, _ = self.dry()
        self.assertEqual(argv[argv.index("--permission-mode") + 1], "plan")
        self.assertNotIn("--permission-prompts", argv)

    def test_dry_run_auto(self):
        make_l4(self)
        self.fresh_snapshot()
        argv, _ = self.dry(auto=True)
        sid = argv[argv.index("--session-id") + 1]
        self.assertEqual(argv, self.expected("2.00", "auto", sid, "t-1", auto=True))

    def test_dry_run_without_shim(self):
        os.remove(os.path.join(self.home, "bin", "crew"))
        self.assertEqual(self.dry()[0][1], "-p")

    def with_flags(self, argv, model, effort):
        out = list(argv)
        out[out.index("--model") + 1], out[out.index("--effort") + 1] = model, effort
        return out

    def test_standard_adds_no_flag(self):
        # the golden argv of test_dry_run_l3, now with the flags present and empty
        argv, _ = self.dry(model=None, effort=None)
        sid = argv[argv.index("--session-id") + 1]
        self.assertEqual(argv, self.expected("2.00", "auto", sid, "t-1"))

    def test_quick_flags(self):
        argv, out = self.dry(model="sonnet", effort="low", max_usd=1.0)
        sid = argv[argv.index("--session-id") + 1]
        # Sonnet has the default reserve of 0.30, not the 1.00 of opus: 1.00 - 0.30
        self.assertEqual(argv, self.with_flags(self.expected("0.70", "auto", sid, "t-1"), "sonnet", "low"))
        self.assertIn("cap_usd=0.70", out)

    def test_deep_changes_the_effort_only(self):
        argv, _ = self.dry(effort="xhigh")
        sid = argv[argv.index("--session-id") + 1]
        self.assertEqual(argv, self.with_flags(self.expected("2.00", "auto", sid, "t-1"), "opus", "xhigh"))

    def test_the_sonnet_reserve_raises_the_cap(self):
        argv, _ = self.dry(model="sonnet")
        self.assertEqual(argv[argv.index("--max-budget-usd") + 1], "2.70")  # 3.00 - 0.30, not 3.00 - 1.00

    def test_flags_bind_the_row_and_the_child_and_not_crew_json(self):
        before = fake_claude.read_text(os.path.join(self.project, ".crew", "crew.json"))
        code, _, _ = self.call(runner.run_run, self.args(task_id="t-1", model="haiku", effort="medium"))
        self.assertEqual(code, 0)
        row = self.rows("run")[0]
        self.assertEqual((row["model"], row["effort"], row["cap_usd"]), ("haiku", "medium", 2.7))
        argv = fake_claude.read_record(self.record)[0]["argv"]
        self.assertEqual((argv[argv.index("--model") + 1], argv[argv.index("--effort") + 1]), ("haiku", "medium"))
        self.assertEqual(fake_claude.read_text(os.path.join(self.project, ".crew", "crew.json")), before)
        self.call(runner.run_run, self.args(task_id="t-2"))  # the next run is back on crew.json
        row = self.rows("run")[1]
        self.assertEqual((row["model"], row["effort"]), ("opus", "high"))

    def test_flags_apply_to_the_chosen_agent(self):
        self.call(runner.run_run, self.args(agent="c-api", task_id="t-2", model="opus", effort="max"))
        row = self.rows("run")[0]
        self.assertEqual((row["agent"], row["model"], row["effort"]), ("c-api", "opus", "max"))

    def test_a_bad_alias_exits_2_and_writes_nothing(self):
        for bad in (["--model", "gpt-9"], ["--effort", "turbo"]):
            err = io.StringIO()
            with contextlib.redirect_stderr(err), self.assertRaises(SystemExit) as cm:
                cli.main(["run", "--dry-run", "do it"] + bad)
            self.assertEqual(cm.exception.code, 2)
            self.assertIn("invalid choice", err.getvalue())
        self.assertEqual(self.rows(), [])

    def test_build_argv_unit(self):
        agent = config.agent(self.cfg(), "pm")
        argv = runner.build_argv(self.cfg(), agent, 0.2, "L2", False, "sid", "t-9")
        self.assertEqual(argv[argv.index("--model") + 1], "sonnet")
        self.assertEqual(argv[argv.index("--effort") + 1], "medium")
        self.assertEqual(argv[argv.index("--max-budget-usd") + 1], "0.20")


class EnvTests(Case):
    def test_child_env_unit(self):
        env = runner.child_env({
            "CLAUDE_CODE_SUBAGENT_MODEL": "x", "CLAUDE_CODE_ENTRYPOINT": "x", "CLAUDE_CODE_SSE_PORT": "1",
            "CLAUDECODE": "1", "CLAUDE_PID": "2", "CLAUDE_EFFORT": "high", "CLAUDE_CONFIG_DIR": "/c",
            "CLAUDE_CODE_OAUTH_TOKEN": "tok", "PATH": "/bin"}, {"CREW_AGENT": "nova"})
        self.assertEqual(env, {"CLAUDE_CONFIG_DIR": "/c", "CLAUDE_CODE_OAUTH_TOKEN": "tok", "PATH": "/bin",
                               "CREW_AGENT": "nova"})

    def test_child_gets_clean_env_and_prompt_on_stdin(self):
        dirty = {"CLAUDE_CODE_SUBAGENT_MODEL": "x", "CLAUDE_CODE_ENTRYPOINT": "x", "CLAUDE_CODE_SSE_PORT": "1",
                 "CLAUDECODE": "1", "CLAUDE_PID": "2", "CLAUDE_EFFORT": "high", "CLAUDE_CONFIG_DIR": "/cfg",
                 "CLAUDE_CODE_OAUTH_TOKEN": "secret-value"}
        with mock.patch.dict(os.environ, dirty):
            code, _, _ = self.call(runner.run_run, self.args(task="fix the bug", task_id="t-7"))
        self.assertEqual(code, 0)
        rec = fake_claude.read_record(self.record)[0]
        env = rec["env"]
        for gone in ("CLAUDE_CODE_SUBAGENT_MODEL", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SSE_PORT", "CLAUDECODE",
                     "CLAUDE_PID", "CLAUDE_EFFORT"):
            self.assertNotIn(gone, env)
        self.assertEqual(env["CLAUDE_CONFIG_DIR"], "/cfg")
        self.assertIn("CLAUDE_CODE_OAUTH_TOKEN", env)
        self.assertEqual((env["CREW_AGENT"], env["CREW_TASK_ID"], env["CREW_PROJECT"], env["CREW_AUTONOMOUS"]),
                         ("nova", "t-7", self.project, "0"))
        self.assertTrue(env["CREW_RUN_ID"].startswith("r-"))
        self.assertTrue(rec["stdin"].startswith("[crew] task_id=t-7 run_id=%s level=L3" % env["CREW_RUN_ID"]))
        self.assertTrue(rec["stdin"].endswith("fix the bug"))
        self.assertNotIn("fix the bug", rec["argv"])
        sid = rec["argv"][rec["argv"].index("--session-id") + 1]
        self.assertEqual(config.read_session(sid)["run_id"], env["CREW_RUN_ID"])


class ConfigDirTests(Case):
    """budget.config_dir: every Claude child uses one login, and a bad value refuses the run."""

    def setUp(self):
        super().setUp()
        self.login = os.path.join(self.root, ".claude-shob")
        os.makedirs(self.login)
        self.pin(self.login)

    def pin(self, value, **more):
        edit_cfg(self, lambda d: d["budget"].update(config_dir=value, **more))

    def test_child_env_unit(self):
        parent = {"CLAUDE_CONFIG_DIR": "/parent", "CLAUDE_CODE_OAUTH_TOKEN": "tok", "ANTHROPIC_API_KEY": "k",
                  "ANTHROPIC_BASE_URL": "u", "PATH": "/bin", "CLAUDE_CODE_SSE_PORT": "1"}
        self.assertEqual(runner.child_env(parent, {"CLAUDE_CONFIG_DIR": "/chosen", "CREW_AGENT": "nova"}),
                         {"CLAUDE_CONFIG_DIR": "/chosen", "PATH": "/bin", "CREW_AGENT": "nova"})
        self.assertEqual(runner.child_env(parent, {"CREW_AGENT": "nova"}),  # no key: as before
                         {"CLAUDE_CONFIG_DIR": "/parent", "CLAUDE_CODE_OAUTH_TOKEN": "tok", "ANTHROPIC_API_KEY": "k",
                          "ANTHROPIC_BASE_URL": "u", "PATH": "/bin", "CREW_AGENT": "nova"})

    def test_a_run_uses_the_folder_and_its_name_is_the_account(self):
        self.pin(self.login, account="cfg-label")  # CREW_ACCOUNT is "tester" in every case
        dirty = {"CLAUDE_CONFIG_DIR": "/parent", "CLAUDE_CODE_OAUTH_TOKEN": "secret-value",
                 "ANTHROPIC_API_KEY": "key-value", "ANTHROPIC_AUTH_TOKEN": "t", "ANTHROPIC_BASE_URL": "u"}
        with mock.patch.dict(os.environ, dirty):
            code, _, _ = self.call(runner.run_run, self.args(task_id="t-1"))
        self.assertEqual(code, 0)
        env = fake_claude.read_record(self.record)[0]["env"]
        self.assertEqual(env["CLAUDE_CONFIG_DIR"], self.login)  # the key beats the parent value
        self.assertEqual([k for k in env if "TOKEN" in k or k.startswith("ANTHROPIC")], [])
        self.assertEqual(self.rows("run")[0]["account"], "shob")

    def test_a_tilde_value_expands(self):
        self.pin("~/.claude-shob")
        with mock.patch.dict(os.environ, {"HOME": self.root}):
            self.assertEqual(self.call(runner.run_run, self.args(task_id="t-1"))[0], 0)
        self.assertEqual(fake_claude.read_record(self.record)[0]["env"]["CLAUDE_CONFIG_DIR"], self.login)

    def test_a_loop_uses_the_folder_too(self):
        make_l4(self)
        self.fresh_snapshot()
        os.environ["FAKE_CLAUDE_CRESULT"] = "no_change"
        code, _, _ = self.call(runner.run_loop, argparse.Namespace(
            goal="g", backlog=False, improve=False, until=None, max_iterations=1, max_usd=None, window=None,
            dry_run=False, quiet=True))
        self.assertEqual(code, 0)
        self.assertEqual({r["env"]["CLAUDE_CONFIG_DIR"] for r in fake_claude.read_record(self.record)}, {self.login})

    def test_a_bad_value_refuses_every_run_with_exit_2(self):
        missing = os.path.join(self.root, "missing")
        for bad in ("relative", missing, "~/nope", "", 7):
            self.pin(bad)
            for dry in (False, True):
                with self.subTest(value=bad, dry_run=dry):
                    code, out, err = self.call(runner.run_run, self.args(task_id="t-1", dry_run=dry))
                    self.assertEqual((code, out), (2, ""))
                    self.assertIn("crew: budget.config_dir must be an absolute folder that exists", err)
            loop = argparse.Namespace(goal="g", backlog=False, improve=False, until=None, max_iterations=1,
                                      max_usd=None, window=None, dry_run=False, quiet=True)
            self.assertEqual(self.call(runner.run_loop, loop)[0], 2)
        self.assertFalse(os.path.exists(self.record))  # claude never started
        self.assertEqual(self.rows(), [])
        self.assertFalse(os.path.exists(missing))

    def test_the_model_flag_has_no_rank_check_and_the_caps_bind_the_cost(self):
        edit_cfg(self, lambda d: d["budget"].update(per_day_usd=1.0, per_task_usd=1.0))
        # c-api runs on sonnet in crew.json. --model opus is accepted: the opus reserve ($1.00) uses the whole
        # day cap, so the dollar cap refuses it (exit 5) and the sonnet run, with its $0.30 reserve, goes on.
        code, _, err = self.call(runner.run_run, self.args(agent="c-api", model="opus", dry_run=True))
        self.assertEqual(code, 5)
        self.assertIn("no budget left", err)
        argv = json.loads(self.call(runner.run_run, self.args(agent="c-api", model="sonnet", dry_run=True))[1]
                          .splitlines()[0])
        self.assertEqual((argv[argv.index("--model") + 1], argv[argv.index("--max-budget-usd") + 1]),
                         ("sonnet", "0.70"))


class ScenarioTests(Case):
    def run_one(self, scenario, **kw):
        os.environ["FAKE_CLAUDE_SCENARIO"] = scenario
        return self.call(runner.run_run, self.args(task_id="t-1", **kw))

    def test_success_row(self):
        code, out, err = self.run_one("success", json=True)
        self.assertEqual(code, 0)
        row = self.rows("run")[0]
        self.assertEqual(set(row), RUN_KEYS)
        self.assertEqual((row["outcome"], row["subtype"], row["is_error"], row["cost_usd"], row["cost_estimated"],
                          row["crew_result"], row["exit_code"], row["cap_usd"], row["autonomous"]),
                         ("ok", "success", False, 0.84, False, "changed", 0, 2.0, False))
        self.assertEqual(row["model_usage"], {"claude-opus-5-5": {"costUSD": 0.84, "inputTokens": 10,
                                                                  "outputTokens": 99}})
        self.assertEqual(row["win_after"], {"five_hour": 2.0, "seven_day": 12.0})
        self.assertIsNone(row["win_before"])
        self.assertEqual(json.loads(out)["run_id"], row["run_id"])
        self.assertIn("crew: ok $0.84 of $2.00, task $0.84, today $0.84 of $10.00", err)
        ends = fake_claude.read_events(self.home)
        self.assertEqual([(e["event"], e["note"]) for e in ends], [("run.start", None), ("run.end", "changed")])

    def test_text_goes_to_stdout(self):
        _, out, _ = self.run_one("success")
        self.assertIn("All done.", out)

    def test_reserve_closed_by_run_row(self):
        self.run_one("success")
        self.assertEqual(self.rows("reserve")[0]["run_id"], self.rows("run")[0]["run_id"])
        self.assertAlmostEqual(config.spent(self.rows(), task_id="t-1"), 0.84)

    def test_budget_outcome_exit_9(self):
        code, _, err = self.run_one("budget")
        row = self.rows("run")[0]
        self.assertEqual((code, row["outcome"], row["subtype"], row["model_usage"], row["cost_usd"]),
                         (9, "budget", "error_max_budget_usd", {}, 2.05))
        # 2.05 passes the cap of 2.00: a breach row, but no demote (not autonomous)
        kinds = [(r["kind"], r["detail"]) for r in self.rows("event")]
        self.assertEqual(kinds, [("breach", "budget")])
        self.assertEqual(set(self.rows("event")[0]), EVENT_KEYS)

    def test_crash_is_estimated_at_cap(self):
        code, _, _ = self.run_one("crash")
        row = self.rows("run")[0]
        self.assertEqual((code, row["outcome"], row["cost_usd"], row["cost_estimated"], row["cap_usd"],
                          row["exit_code"], row["subtype"]), (1, "crash", 2.0, True, 2.0, 1, None))
        self.assertEqual(set(row), RUN_KEYS)

    def test_rate_limit_event_writes_snapshot(self):
        os.environ["FAKE_CLAUDE_UTIL5"] = "0.5"
        os.environ["FAKE_CLAUDE_UTIL7"] = "0.25"
        self.run_one("rate_limit")
        s = budget.read_snapshot("tester")
        self.assertEqual((s["source"], s["status"], s["five_hour"]["used_percentage"],
                          s["seven_day"]["used_percentage"]), ("stream", "allowed", 50.0, 25.0))

    def test_overage_refuses_new_run(self):
        self.fresh_snapshot(overage=True)
        code, _, err = self.run_one("success")
        self.assertEqual(code, 6)
        self.assertIn("overage", err)
        self.assertFalse(os.path.exists(self.record))
        self.assertEqual(self.rows("run"), [])

    def test_overage_stops_running_run(self):
        os.environ["FAKE_CLAUDE_WAIT"] = "20"
        code, _, _ = self.run_one("overage")
        row = self.rows("run")[0]
        self.assertEqual((code, row["outcome"], row["cost_estimated"]), (6, "window", True))

    def stop_after_child_starts(self):
        # The child writes its record line first, so STOP never lands during the preflight.
        done = threading.Event()
        self.addCleanup(done.set)

        def watch():
            while not done.wait(0.05):
                if os.path.exists(self.record):
                    done.wait(0.3)
                    fake_claude.write_text(os.path.join(self.project, ".crew", "STOP"))
                    return
        threading.Thread(target=watch, daemon=True).start()

    def test_stop_file_during_slow_run(self):
        os.environ["FAKE_CLAUDE_WAIT"] = "20"
        self.stop_after_child_starts()
        code, _, _ = self.run_one("slow")
        row = self.rows("run")[0]
        self.assertEqual((code, row["outcome"], row["exit_code"]), (130, "stopped", 130))
        note = fake_claude.read_events(self.home)[-1]
        self.assertEqual((note["event"], note["note"]), ("run.end", "stopped"))

    def test_stubborn_child_is_killed_after_two_grace_periods(self):
        os.environ["FAKE_CLAUDE_WAIT"] = "30"
        self.stop_after_child_starts()
        with mock.patch("crew.runner.STOP_GRACE_S", 0.5):
            t0 = time.time()
            code, _, _ = self.run_one("stubborn")
        self.assertLess(time.time() - t0, 10)
        row = self.rows("run")[0]
        self.assertEqual((code, row["outcome"], row["exit_code"]), (130, "stopped", 130))

    def test_failure_in_the_read_loop_still_writes_the_row(self):
        os.environ["FAKE_CLAUDE_WAIT"] = "20"
        real = subprocess.Popen

        class Boom:
            def __init__(self, f):
                self.f = f

            def __iter__(self):
                raise OSError("disk full")

        def popen(*a, **k):
            p = real(*a, **k)
            if "--agent" in a[0]:  # the claude child only, not the shim check
                p.stdout = Boom(p.stdout)
            return p
        with mock.patch("crew.runner.subprocess.Popen", popen):
            code, _, err = self.run_one("slow")
        row = self.rows("run")[0]
        self.assertEqual((code, row["outcome"], row["cost_estimated"]), (1, "error", True))
        self.assertIn("the run loop failed", err)
        self.assertEqual(self.rows("reserve")[0]["run_id"], row["run_id"])  # the reserve is closed

    def test_bad_stream_content_does_not_break_the_run(self):
        code, _, _ = self.run_one("badblock")
        self.assertEqual((code, self.rows("run")[0]["outcome"]), (0, "ok"))
        with mock.patch("crew.runner._progress", side_effect=RuntimeError("bad")):
            code, _, err = self.run_one("success")
        self.assertEqual(code, 0)
        self.assertIn("a stream line was skipped", err)

    def test_stop_set_refuses_start(self):
        fake_claude.write_text(os.path.join(self.project, ".crew", "STOP"))
        self.assertEqual(self.run_one("success")[0], 3)

    def test_hash_change_gives_breach_and_demote(self):
        os.environ["FAKE_CLAUDE_TOUCH"] = os.path.join(self.project, ".crew", "crew.json")
        code, _, err = self.run_one("success")
        row = self.rows("run")[0]
        self.assertEqual((code, row["outcome"], row["hash_changes"], row["exit_code"]),
                         (1, "ok", [".crew/crew.json"], 1))  # the row holds the exit code of crew
        self.assertIn("crew: protected files changed: .crew/crew.json", err)
        events = self.rows("event")
        self.assertEqual([(e["kind"], e["detail"]) for e in events], [("breach", "protected"), ("demote", "protected")])
        self.assertEqual((events[1]["level_from"], events[1]["level_to"]), ("L3", "L2"))
        self.assertEqual(config.effective_level(self.cfg(), self.rows()), "L2")

    def test_ledger_truncation_is_a_breach(self):
        # review kit-safety 8: cutting the ledger removes demote rows and resets the day cap
        config.append_ledger(self.project, {"t": "event", "kind": "demote", "detail": "budget"})
        real = runner.watched_hashes
        calls = []

        def cut(project, cfg):
            calls.append(1)
            if len(calls) == 2:  # after the run: an agent truncated the ledger
                with open(os.path.join(project, ".crew", "ledger.jsonl"), "w"):
                    pass
            return real(project, cfg)
        with mock.patch("crew.runner.watched_hashes", cut):
            code, _, err = self.run_one("success")
        self.assertEqual(code, 1)
        self.assertEqual(self.rows("run")[0]["hash_changes"], [".crew/ledger.jsonl"])
        self.assertIn("breach", [e["kind"] for e in self.rows("event")])

    def test_ledger_append_is_not_a_breach(self):
        mark = runner._ledger_mark(self.project)
        config.append_ledger(self.project, {"t": "event", "kind": "x", "detail": "y"})
        self.assertFalse(runner._ledger_changed(self.project, mark))

    def test_no_hash_change_means_empty_list(self):
        self.run_one("success")
        self.assertEqual(self.rows("run")[0]["hash_changes"], [])

    def test_autonomous_budget_demotes(self):
        make_l4(self)
        self.fresh_snapshot()
        code, _, _ = self.run_one("budget", auto=True)
        self.assertEqual(code, 9)
        self.assertEqual([(e["kind"], e["detail"]) for e in self.rows("event")],
                         [("breach", "budget"), ("demote", "budget")])
        self.assertEqual(config.effective_level(self.cfg(), self.rows()), "L3")
        rec = fake_claude.read_record(self.record)[0]
        self.assertEqual(rec["env"]["CREW_AUTONOMOUS"], "1")
        self.assertIn("--permission-prompts", rec["argv"])

    def test_autonomous_window_limit_stops_run(self):
        make_l4(self)
        self.fresh_snapshot(five=10)
        os.environ["FAKE_CLAUDE_UTIL5"] = "0.95"
        os.environ["FAKE_CLAUDE_WAIT"] = "20"
        code, _, _ = self.run_one("slow", auto=True)
        self.assertEqual((code, self.rows("run")[0]["outcome"]), (6, "window"))

    def test_doctor_warnings_printed_and_do_not_change_exit(self):
        FakeDoctor.problems = [{"id": "D23", "level": "warn", "path": "api", "text": "docs drift"}]
        code, _, err = self.run_one("success")
        self.assertEqual(code, 0)
        self.assertIn("crew: doctor D23 api: docs drift", err)

    def test_missing_result_line_counts_as_no_change(self):
        self.assertEqual(runner.parse_crew_result("hello"), "no_change")
        self.assertEqual(runner.parse_crew_result('x\n{"crew_result": "blocked", "pr": null}\n'), "blocked")

    def test_agent_and_errors(self):
        self.assertEqual(self.call(runner.run_run, self.args(agent="nobody"))[0], 2)
        self.assertEqual(self.call(runner.run_run, self.args(task=""))[0], 2)
        os.chdir(self.root)
        self.assertEqual(self.call(runner.run_run, self.args())[0], 8)

    def test_direct_component_run(self):
        self.call(runner.run_run, self.args(agent="c-api", task_id="t-2"))
        argv = fake_claude.read_record(self.record)[0]["argv"]
        self.assertEqual(argv[argv.index("--agent") + 1], "c-api")
        self.assertEqual(argv[argv.index("--model") + 1], "sonnet")
        self.assertEqual(self.rows("run")[0]["cap_usd"], 1.7)  # max 2.00 minus the 0.30 reserve


class RecordTests(Case):
    """The run record: .crew/tasks/<task_id>/run-<run_id>.json holds what the ledger does not."""

    def run_one(self, task_id="t-1", **kw):
        return self.call(runner.run_run, self.args(task_id=task_id, **kw))

    def path(self, task_id="t-1"):
        return os.path.join(self.project, ".crew", "tasks", task_id, "run-%s.json" % self.rows("run")[-1]["run_id"])

    def read_rec(self, task_id="t-1"):
        return json.loads(fake_claude.read_text(self.path(task_id)))

    def git(self, *args, cwd=None):
        cmd = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"] + list(args)
        subprocess.run(cmd, cwd=cwd or self.project, check=True, capture_output=True)

    def repo(self, files, cwd=None):
        """Commit files (name -> bytes) in a new repo and return its snapshot (what a run takes before it starts)."""
        cwd = cwd or self.project
        os.makedirs(cwd, exist_ok=True)
        self.git("init", "-q", cwd=cwd)
        for name, data in files.items():
            os.makedirs(os.path.dirname(os.path.join(cwd, name)), exist_ok=True)
            with open(os.path.join(cwd, name), "wb") as fh:
                fh.write(data)
        self.git("add", "-A", cwd=cwd)
        self.git("commit", "-q", "-m", "base", cwd=cwd)
        return runner._git_snapshot(cwd)

    def test_record_holds_the_task_the_answer_and_the_outcome(self):
        code, _, _ = self.run_one(task="fix the bug")
        self.assertEqual(code, 0)
        rec, row = self.read_rec(), self.rows("run")[0]
        self.assertEqual(os.stat(self.path()).st_mode & 0o777, 0o600)
        self.assertEqual((rec["v"], rec["run_id"], rec["task_id"], rec["agent"], rec["model"], rec["effort"]),
                         (1, row["run_id"], "t-1", "nova", "opus", "high"))
        self.assertEqual((rec["task"], rec["crew_result"], rec["outcome"], rec["truncated"]),
                         ("fix the bug", "changed", "ok", False))
        self.assertIn("All done.", rec["result"])
        self.assertRegex(rec["ts"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$")
        # not a git repo here: no file list. The fake's crew_result line has no branch and no PR.
        self.assertEqual((rec["branch"], rec["pr"], rec["files"], rec["untracked"]), (None, None, None, None))
        self.assertEqual(set(row), RUN_KEYS)  # the ledger row did not change
        self.assertEqual(os.listdir(os.path.dirname(self.path())), [os.path.basename(self.path())])  # no .tmp left

    def test_record_is_written_for_needs_approval_and_for_failures(self):
        os.environ["FAKE_CLAUDE_CRESULT"] = "needs_approval"
        self.run_one()
        self.assertEqual((self.read_rec()["crew_result"], self.read_rec()["outcome"]), ("needs_approval", "ok"))
        os.environ["FAKE_CLAUDE_SCENARIO"] = "crash"
        self.run_one(task_id="t-2")
        rec = self.read_rec("t-2")
        self.assertEqual((rec["outcome"], rec["result"], rec["crew_result"]), ("crash", "", "no_change"))

    def test_a_second_run_of_a_task_adds_a_second_record(self):
        self.run_one()
        self.run_one(approved=True)
        self.assertEqual(len(os.listdir(os.path.join(self.project, ".crew", "tasks", "t-1"))), 2)

    def test_a_bad_task_id_writes_nothing(self):
        self.run_one(task_id="../escape")
        for bad in ("../x", "a/b", "t-1\n", "", ".hidden", "x" * 65, "t 1"):
            with self.subTest(task_id=bad):
                runner._write_record(self.project, "r-1", bad, "task", "text", {"agent": "a", "model": "m",
                                     "effort": "e", "crew_result": "changed", "outcome": "ok"}, None)
        self.assertFalse(os.path.exists(os.path.join(self.project, ".crew", "tasks")))
        self.assertFalse(os.path.exists(os.path.join(self.project, ".crew", "escape")))
        self.assertEqual(len(self.rows("run")), 1)  # the run itself was fine

    def test_an_unwritable_folder_does_not_fail_the_run(self):
        folder = os.path.join(self.project, ".crew", "tasks", "t-1")
        os.makedirs(folder)
        os.chmod(folder, 0o500)
        self.addCleanup(os.chmod, folder, 0o700)
        if os.access(folder, os.W_OK):
            self.skipTest("root ignores folder modes")
        code, _, err = self.run_one()
        self.assertEqual((code, self.rows("run")[0]["outcome"]), (0, "ok"))
        self.assertIn("the run record was not written", err)
        self.assertEqual(os.listdir(folder), [])

    def test_branch_and_pr_come_from_the_last_result_line(self):
        row = {"agent": "nova", "model": "opus", "effort": "high", "crew_result": "changed", "outcome": "ok"}
        text = ('first\n{"crew_result": "blocked", "branch": "old", "pr": "https://x/1"}\n'
                '{"crew_result": "changed", "branch": "%s", "pr": "https://github.com/a/b/pull/7"}\n' % ("b" * 300))
        runner._write_record(self.project, "r-1", "t-1", "task", text, row, None)
        rec = json.loads(fake_claude.read_text(os.path.join(self.project, ".crew", "tasks", "t-1", "run-r-1.json")))
        self.assertEqual((rec["branch"], rec["pr"]), ("b" * 200, "https://github.com/a/b/pull/7"))
        # only a pull request link on github.com counts: the app opens it on a click
        for pr in ("http://x/1", "javascript:alert(1)", "", None, 7, "https://x/1", "https://evil.example/phish",
                   "https://github.com.evil.example/a/b/pull/1", "https://github.com/a/b/issues/7",
                   "https://github.com/a/b/pull/7/files", "https://github.com/a/b/pull/7 x", "https://github.com/a/b/pull/",
                   "https://github.com/a/b/pull/" + "9" * 200):
            text = json.dumps({"crew_result": "changed", "branch": 5, "pr": pr})
            runner._write_record(self.project, "r-2", "t-1", "task", text, row, None)
            rec = json.loads(fake_claude.read_text(os.path.join(self.project, ".crew", "tasks", "t-1", "run-r-2.json")))
            self.assertEqual((rec["branch"], rec["pr"]), (None, None), pr)

    def test_a_planted_link_at_the_temp_name_is_not_written_through(self):
        row = {"agent": "nova", "model": "opus", "effort": "high", "crew_result": "changed", "outcome": "ok"}
        folder = os.path.join(self.project, ".crew", "tasks", "t-1")
        os.makedirs(folder)
        victim = os.path.join(self.project, "victim.txt")
        with open(victim, "w") as fh:
            fh.write("PRECIOUS")
        with mock.patch("crew.config.secrets.token_hex", return_value="aa"):
            os.symlink(victim, os.path.join(folder, "run-r-1.json.aa.tmp"))
            with self.assertRaises(FileExistsError):
                runner._write_record(self.project, "r-1", "t-1", "task", "text", row, None)
        with open(victim) as fh:
            self.assertEqual(fh.read(), "PRECIOUS")
        self.assertFalse(os.path.exists(os.path.join(folder, "run-r-1.json")))
        runner._write_record(self.project, "r-2", "t-1", "task", "text", row, None)  # a random name works
        self.assertEqual(os.stat(os.path.join(folder, "run-r-2.json")).st_mode & 0o777, 0o600)

    def test_long_text_is_cut_and_flagged(self):
        row = {"agent": "nova", "model": "opus", "effort": "high", "crew_result": "changed", "outcome": "ok"}
        runner._write_record(self.project, "r-1", "t-1", "t" * 5000, "a" * 9000, row, None)
        rec = json.loads(fake_claude.read_text(os.path.join(self.project, ".crew", "tasks", "t-1", "run-r-1.json")))
        self.assertEqual((len(rec["task"]), len(rec["result"]), rec["truncated"]), (4096, 8192, True))

    def test_files_and_untracked_in_a_git_repo(self):
        self.repo({".gitignore": b".crew/\n", "a.txt": b"1\n", "b.txt": b"1\n"})
        # the work tree is dirty before the run, as the workspace root is: none of this is the run's work
        with open(os.path.join(self.project, "b.txt"), "a") as fh:
            fh.write("2\n")
        fake_claude.write_text(os.path.join(self.project, "old.txt"), "x")
        os.environ["FAKE_CLAUDE_TOUCH"] = os.path.join(self.project, "a.txt")  # the fake appends one line
        self.run_one()
        rec = self.read_rec()
        self.assertEqual(rec["files"], [{"path": "a.txt", "added": 1, "removed": 0}])
        self.assertEqual(rec["untracked"], 0)
        os.environ["FAKE_CLAUDE_TOUCH"] = os.path.join(self.project, "new.txt")  # the fake creates a file
        self.run_one(task_id="t-2")
        rec = self.read_rec("t-2")
        self.assertEqual(rec["files"], [])  # a.txt is still dirty from run 1, with the same content
        self.assertEqual(rec["untracked"], 1)  # new.txt

    def test_a_run_that_changes_nothing_records_no_files(self):
        self.repo({".gitignore": b".crew/\n", "a.txt": b"1\n"})
        with open(os.path.join(self.project, "a.txt"), "a") as fh:
            fh.write("2\n")
        fake_claude.write_text(os.path.join(self.project, "old.txt"), "x")
        self.run_one()
        rec = self.read_rec()
        self.assertEqual((rec["files"], rec["untracked"]), ([], 0))

    def test_a_file_that_was_dirty_or_untracked_counts_only_when_its_content_changed(self):
        self.repo({"a.txt": b"1\n", "b.txt": b"1\n", "c.txt": b"1\n"})
        for name, data in (("b.txt", "2\n"), ("old.txt", "x")):
            fake_claude.write_text(os.path.join(self.project, name), data)
        snap = runner._git_snapshot(self.project)
        self.assertEqual((set(snap["dirty"]), set(snap["untracked"])), ({"b.txt"}, {"old.txt"}))
        self.assertEqual(runner._git_changes(self.project, snap), ([], 0))
        # the same bytes written again are not a change; other bytes are
        fake_claude.write_text(os.path.join(self.project, "b.txt"), "2\n")
        fake_claude.write_text(os.path.join(self.project, "old.txt"), "x")
        self.assertEqual(runner._git_changes(self.project, snap), ([], 0))
        fake_claude.write_text(os.path.join(self.project, "b.txt"), "3\n")
        fake_claude.write_text(os.path.join(self.project, "old.txt"), "y")
        fake_claude.write_text(os.path.join(self.project, "new.txt"), "z")
        fake_claude.write_text(os.path.join(self.project, "c.txt"), "9\n")
        files, untracked = runner._git_changes(self.project, snap)
        self.assertEqual([f["path"] for f in files], ["b.txt", "c.txt"])
        self.assertEqual(untracked, 2)  # old.txt and new.txt
        os.remove(os.path.join(self.project, "a.txt"))  # a deleted tracked file is a change too
        self.assertEqual([f["path"] for f in runner._git_changes(self.project, snap)[0]], ["a.txt", "b.txt", "c.txt"])

    def test_git_names_come_back_unquoted(self):
        name = "caf" + chr(233) + ' "q".md'
        snap = self.repo({name: b"1\n"})
        with open(os.path.join(self.project, name), "ab") as fh:
            fh.write(b"2\n")
        self.assertEqual(runner._git_changes(self.project, snap)[0], [{"path": name, "added": 1, "removed": 0}])

    def test_git_runs_no_command_that_the_repo_names(self):
        snap = self.repo({"a.txt": b"1\n"})
        marker, hook = os.path.join(self.root, "ran"), os.path.join(self.root, "fsmonitor.sh")
        fake_claude.write_text(hook, "#!/bin/sh\ntouch '%s'\nexit 1\n" % marker)
        os.chmod(hook, 0o755)
        self.git("config", "core.fsmonitor", hook)
        with open(os.path.join(self.project, "a.txt"), "a") as fh:
            fh.write("2\n")
        subprocess.run(["git", "diff", "--numstat", "HEAD"], cwd=self.project, capture_output=True)
        if not os.path.exists(marker):
            self.skipTest("this git does not run a core.fsmonitor hook")
        os.remove(marker)
        runner._git_snapshot(self.project)
        self.assertEqual(runner._git_changes(self.project, snap)[0], [{"path": "a.txt", "added": 1, "removed": 0}])
        self.assertFalse(os.path.exists(marker))

    def test_git_diff_turns_off_external_diff_and_textconv(self):
        snap = self.repo({"a.txt": b"1\n"})
        with mock.patch("crew.runner.subprocess.run", wraps=subprocess.run) as run:
            runner._git_changes(self.project, snap)
        diffs = [c.args[0] for c in run.call_args_list if "diff" in c.args[0]]
        self.assertTrue(diffs)
        for argv in diffs:
            self.assertIn("--no-ext-diff", argv)
            self.assertIn("--no-textconv", argv)

    def test_git_changes_binary_cap_and_folder_prefix(self):
        files = {"f%02d.txt" % i: b"x\n" for i in range(31)}
        files["b.bin"] = b"\x00\x01\x02"
        snap = self.repo(files)
        for name in files:
            with open(os.path.join(self.project, name), "ab") as fh:
                fh.write(b"\x00\x09" if name == "b.bin" else b"y\n")
        got, untracked = runner._git_changes(self.project, snap)
        self.assertEqual((len(got), untracked), (30, 0))  # the first 30 by path
        self.assertEqual(got[0], {"path": "b.bin", "added": 0, "removed": 0})  # a binary file shows "-" in git
        self.assertEqual(got[1], {"path": "f00.txt", "added": 1, "removed": 0})

    def test_git_changes_in_a_subfolder_lists_that_folder_only(self):
        sub = os.path.join(self.root, "repo", "proj")
        self.repo({"proj/a.txt": b"1\n", "outside.txt": b"1\n"}, cwd=os.path.dirname(sub))
        snap = runner._git_snapshot(sub)  # the paths of a snapshot are relative to the folder it was taken in
        for rel in ("proj/a.txt", "outside.txt"):
            with open(os.path.join(os.path.dirname(sub), rel), "ab") as fh:
                fh.write(b"2\n")
        self.assertEqual(runner._git_changes(sub, snap)[0], [{"path": "a.txt", "added": 1, "removed": 0}])

    def test_git_changes_is_none_outside_a_repo_or_without_a_commit(self):
        self.assertEqual(runner._git_changes(self.project, None), (None, None))
        self.assertEqual(runner._git_changes(self.project, {"head": "deadbeef", "dirty": {}, "untracked": {}}),
                         (None, None))
        self.assertIsNone(runner._git_head(self.project))
        self.assertIsNone(runner._git_snapshot(self.project))
        self.git("init", "-q")  # a repo with no commit has no HEAD
        self.assertIsNone(runner._git_head(self.project))
        self.assertIsNone(runner._git_snapshot(self.project))


class SigintTests(Case):
    """Process.interrupt() of the app sends SIGINT to the pid of crew run. The runner must end the run as stopped."""
    KIT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    DRIVER = ("import signal, sys; sys.path.insert(0, %r); signal.signal(signal.SIGINT, signal.default_int_handler)\n"
              "from crew import budget, cli\nbudget.load_doctor = lambda: None\n"
              "sys.exit(cli.main(['run', '--quiet', 'do it']))")

    def test_a_real_sigint_ends_the_run_as_stopped_and_leaves_no_child(self):
        os.environ["FAKE_CLAUDE_SCENARIO"] = "slow"
        os.environ["FAKE_CLAUDE_WAIT"] = "60"
        proc = subprocess.Popen([sys.executable, "-c", self.DRIVER % self.KIT], cwd=self.project,
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1"))
        self.addCleanup(proc.kill)
        end = time.time() + 30
        while not os.path.exists(self.record) and time.time() < end and proc.poll() is None:
            time.sleep(0.05)  # the child writes its record line once it has read the prompt
        self.assertTrue(os.path.exists(self.record), "the child did not start: %s" % proc.poll())
        time.sleep(0.3)  # the child installs its SIGINT handler right after that line
        proc.send_signal(signal.SIGINT)
        _, err = proc.communicate(timeout=30)
        self.assertEqual(proc.returncode, 130, err)
        row = self.rows("run")[0]
        self.assertEqual((row["outcome"], row["exit_code"], row["cost_estimated"]), ("stopped", 130, True))
        self.assertEqual(self.rows("reserve")[0]["run_id"], row["run_id"])  # the reserve is closed
        self.assertEqual(fake_claude.read_events(self.home)[-1]["note"], "stopped")
        session = fake_claude.read_record(self.record)[0]["argv"]
        session = session[session.index("--session-id") + 1]
        self.assertEqual(subprocess.run(["pgrep", "-f", session], capture_output=True).returncode, 1)


class ProgressTests(Case):
    def test_progress_lines_name_agents(self):
        os.environ["FAKE_CLAUDE_SCENARIO"] = "subagents"
        _, _, err = self.call(runner.run_run, self.args(task_id="t-1"))
        self.assertIn("crew: Paige (pm) started", err)
        self.assertIn("crew: Api (component) started", err)
        self.assertIn("crew: huddle start (Paige, Quinn)", err)
        self.assertIn("crew: huddle end (Paige, Quinn)", err)
        self.assertNotIn("general-purpose", err)
        self.assertNotIn("ls -la", err)
        self.assertEqual(self.rows("run")[0]["subagents"], {"pm": 1, "c-api": 1})

    def test_quiet_hides_progress(self):
        os.environ["FAKE_CLAUDE_SCENARIO"] = "subagents"
        _, _, err = self.call(runner.run_run, self.args(task_id="t-1", quiet=True))
        self.assertNotIn("started", err)
        self.assertNotIn("huddle", err)
        self.assertIn("crew: ok", err)


class HashTests(Case):
    def test_watched_files(self):
        p = self.project
        for rel, body in (("scripts/session-context.sh", "x"), (".claude/agents/a.md", "a"),
                          (".claude/skills/s/SKILL.md", "s"), (".mcp.json", "{}"), (".git/config", "c"),
                          (".git/hooks/pre-commit", "h"), (".git/objects/ab/cd", "o"), (".build/x", "b"),
                          ("node_modules/y", "n"), ("notes.txt", "n")):
            os.makedirs(os.path.dirname(os.path.join(p, rel)), exist_ok=True)
            fake_claude.write_text(os.path.join(p, rel), body)
        with open(os.path.join(p, ".claude", "settings.json"), "w") as fh:
            json.dump({"hooks": {"SessionStart": [{"hooks": [{"type": "command",
                                                              "command": "bash scripts/session-context.sh"}]}]}}, fh)
        h = runner.watched_hashes(p, self.cfg())
        for want in (".crew/crew.json", ".claude/settings.json", "scripts/session-context.sh", ".mcp.json",
                     ".claude/agents/a.md", ".claude/skills/s/SKILL.md", ".git/config", ".git/hooks/pre-commit"):
            self.assertIn(want, h)
        for no in (".git/objects/ab/cd", ".build/x", "node_modules/y", "notes.txt"):
            self.assertNotIn(no, h)
        self.assertEqual(len(next(iter(h.values()))), 64)

    def test_pycache_skipped_in_kit_only(self):
        for base in (self.kit, os.path.join(self.project, ".claude", "hooks")):
            os.makedirs(os.path.join(base, "__pycache__"), exist_ok=True)
            fake_claude.write_text(os.path.join(base, "__pycache__", "x.cpython-39.pyc"), "p")
        h = runner.watched_hashes(self.project, self.cfg())
        self.assertIn(".claude/hooks/__pycache__/x.cpython-39.pyc", h)
        self.assertFalse([k for k in h if k.endswith("x.cpython-39.pyc") and k.startswith(self.kit)])

    def test_big_file_skipped(self):
        os.makedirs(os.path.join(self.project, ".claude", "hooks"))
        with open(os.path.join(self.project, ".claude", "hooks", "big.bin"), "wb") as fh:
            fh.truncate(runner.MAX_HASH_BYTES + 1)
        self.assertNotIn(".claude/hooks/big.bin", runner.watched_hashes(self.project, self.cfg()))


class LoopTests(Case):
    level = "L4"

    def setUp(self):
        super().setUp()
        self.fresh_snapshot()

    def loop(self, **kw):
        base = dict(goal=None, backlog=False, improve=False, until=None, max_iterations=5, max_usd=None,
                    window=None, dry_run=False, quiet=True)
        base.update(kw)
        return self.call(runner.run_loop, argparse.Namespace(**base))

    def end_detail(self):
        return [r for r in self.rows("event") if r["kind"] == "loop.end"][-1]["detail"]

    def test_plateau_after_three_no_change(self):
        os.environ["FAKE_CLAUDE_CRESULT"] = "no_change"
        code, _, _ = self.loop(goal="keep going", max_iterations=10)
        runs = self.rows("run")
        self.assertEqual((code, len(runs), self.end_detail()), (0, 3, "plateau"))
        self.assertEqual({r["purpose"] for r in runs}, {"loop"})
        self.assertEqual(len({r["loop_id"] for r in runs}), 1)
        self.assertTrue(all(r["autonomous"] for r in runs))
        self.assertEqual([r["kind"] for r in self.rows("event")], ["loop.start", "loop.end"])

    def test_changed_resets_plateau_and_iterations_end(self):
        code, _, _ = self.loop(goal="g", max_iterations=2)
        self.assertEqual((code, len(self.rows("run")), self.end_detail()), (0, 2, "iterations"))

    def test_backlog_takes_first_open_line_and_marks_blocked(self):
        os.environ["FAKE_CLAUDE_CRESULT"] = "needs_approval"
        code, _, _ = self.loop(backlog=True, max_iterations=10)
        self.assertEqual((code, self.end_detail()), (0, "backlog-empty"))
        recs = fake_claude.read_record(self.record)
        self.assertTrue(recs[0]["stdin"].endswith("first task"))
        self.assertTrue(recs[1]["stdin"].endswith("second task"))
        text = fake_claude.read_text(os.path.join(self.project, ".crew", "BACKLOG.md"))
        self.assertIn("- [ ] first task (blocked)", text)
        self.assertIn("- [ ] second task (blocked)", text)
        self.assertEqual(len(self.rows("run")), 2)

    def test_backlog_empty_at_start(self):
        fake_claude.write_text(os.path.join(self.project, ".crew", "BACKLOG.md"), "# Backlog\n- [x] done\n")
        code, _, _ = self.loop(backlog=True)
        self.assertEqual((code, self.end_detail(), self.rows("run")), (0, "backlog-empty", []))

    def test_probe_runs_when_window_unknown(self):
        os.remove(budget.snapshot_path("tester"))
        self.loop(goal="g", max_iterations=1)
        self.assertEqual([r["purpose"] for r in self.rows("run")], ["probe", "loop"])

    def test_level_refuses(self):
        edit_cfg(self, lambda d: d["autonomy"].update(level="L3"))
        self.assertEqual(self.loop(goal="g")[0], 4)

    def test_improve_exit_2(self):
        code, _, err = self.loop(improve=True)
        self.assertEqual(code, 2)
        self.assertIn("crew: --improve is not in this build", err)

    def test_needs_goal_or_backlog(self):
        self.assertEqual(self.loop()[0], 2)

    def test_stop_ends_loop(self):
        fake_claude.write_text(os.path.join(self.project, ".crew", "STOP"))
        code, _, _ = self.loop(goal="g")
        self.assertEqual((code, self.end_detail()), (3, "stop"))

    def test_day_cap_ends_loop(self):
        edit_cfg(self, lambda d: d["budget"].update(per_day_usd=2.5))
        code, _, _ = self.loop(goal="g", max_iterations=5)
        self.assertEqual((code, self.end_detail()), (5, "day-cap"))

    def test_deadline_ends_loop(self):
        with mock.patch("crew.runner._deadline", return_value=1.0):
            code, _, _ = self.loop(goal="g", until="00:01")
        self.assertEqual((code, self.end_detail(), self.rows("run")), (0, "deadline", []))

    def test_protected_change_ends_loop(self):
        os.environ["FAKE_CLAUDE_TOUCH"] = os.path.join(self.project, ".crew", "crew.json")
        code, _, _ = self.loop(goal="g", max_iterations=3)
        self.assertEqual((code, self.end_detail(), len(self.rows("run"))), (1, "protected", 1))

    def test_doctor_failure_demotes_and_ends(self):
        FakeDoctor.problems = [{"id": "D01", "level": "error", "path": "x", "text": "bad"}]
        code, _, _ = self.loop(goal="g", max_iterations=3)
        self.assertEqual((code, self.end_detail()), (7, "doctor"))
        self.assertIn(("demote", "doctor"), [(r["kind"], r["detail"]) for r in self.rows("event")])

    def test_l4_needs_cap_on_iterations(self):
        self.assertEqual(self.loop(goal="g", max_iterations=11)[0], 4)

    def test_window_flag_overrides_ceiling(self):
        self.fresh_snapshot(five=92)
        code, _, _ = self.loop(goal="g", max_iterations=1)
        self.assertEqual((code, self.end_detail()), (6, "window"))
        code, _, _ = self.loop(goal="g", max_iterations=1, window=95)
        self.assertEqual((code, self.end_detail()), (0, "iterations"))

    def test_bad_iterations_and_window_exit_2(self):
        for kw in (dict(max_iterations=0), dict(max_iterations=-1), dict(window=150), dict(window=0)):
            self.assertEqual(self.loop(goal="g", **kw)[0], 2, kw)
        self.assertEqual(self.rows(), [])

    def test_empty_backlog_costs_no_probe(self):
        os.remove(budget.snapshot_path("tester"))
        fake_claude.write_text(os.path.join(self.project, ".crew", "BACKLOG.md"), "# Backlog\n")
        code, _, _ = self.loop(backlog=True)
        self.assertEqual((code, self.end_detail(), self.rows("run"), os.path.exists(self.record)),
                         (0, "backlog-empty", [], False))

    def test_dry_run_loop_writes_nothing(self):
        code, out, _ = self.loop(goal="g", dry_run=True)
        self.assertEqual(code, 0)
        self.assertIn("--permission-prompts", json.loads(out.splitlines()[0]))
        self.assertEqual(self.rows(), [])


if __name__ == "__main__":
    unittest.main()
