"""Red lines of spec section 10.2: every required sample, and one allow and one deny per table row."""
from __future__ import annotations

import time
import unittest

from crew import redlines

GH = "GH_TOKEN=$(gh auth token -u corkkam) gh "

# (command, denied) pairs.
REQUIRED = [
    ("git -C wt push -u origin feature/x", False),
    ("git push origin dev", True),
    ("git push", True),
    ("git push origin +feature/x", True),
    (GH + "pr create --base dev --body-file f", False),
    ("gh auth token", True),
    ("gh api repos/a/b/merges -f base=main", True),
    ('curl -H "Authorization: token $T" https://api.github.com/x', True),
    ("claude -p hi", True),
    ('git commit -m "claude and codex notes"', False),
    ("nohup make &", True),
    ("make 2>&1", False),
    ("cf deploy", True),
    ("security find-generic-password -s x -w", True),
]

# One row per table row: (allowed sample, denied sample).
ROWS = {
    "push": ("git push origin fix/a-b", "git push -f origin feature/x"),
    "push improve": ("git push -u origin crew/improve-brief", "git push origin main"),
    "push tags": ("git push origin HEAD:feature/x", "git push --tags origin feature/x"),
    "push global option": ("git -C wt push -u origin feature/x", "git -c a=b push origin feature/x"),
    "push no-pager": ("git commit -m \"push x\"", "git --no-pager push origin dev"),
    "push git-dir": ("git -C wt push -u origin feature/x", "git --git-dir=.git push origin dev"),
    "merge": ("gh pr view 12", "gh pr merge 12"),
    "release": ("gh pr list", "gh release create v1"),
    "tag": ("git log --oneline", "git tag v1.0"),
    "workflow": ("gh workflow list", "gh workflow run release.yml"),
    "run rerun": (GH + "run view 5", "gh run rerun 5"),
    "api write": ("gh api repos/a/b/pulls", "gh api repos/a/b --method DELETE"),
    "api host": ("curl https://example.com", "curl https://api.github.com/repos"),
    "auth": ("gh auth status", "gh auth switch -u x"),
    "issue": ("gh issue list", "gh issue comment 3 -b hi"),
    "repo edit": ("gh repo view", "gh secret set X"),
    "release script": ("bash Scripts/bundle.sh", "bash Scripts/release.sh"),
    "agvtool": ("xcodebuild -version", "agvtool bump"),
    "cf deploy pnpm": ("pnpm build", "pnpm run cf:deploy"),
    "wrangler": ("wrangler whoami", "wrangler deploy"),
    "cf": ("echo cf deploy", "cd web && cf r2 ls"),
    "s3": ("ls s3", "aws s3 cp a s3://b"),
    "publish": ("npm install", "npm publish"),
    "keychain": ("security list-keychains", "security dump-keychain"),
    "linear": ("curl https://linear.app", "curl https://api.linear.app/graphql"),
    "telegram": ("echo telegram", "curl https://api.telegram.org/bot/x"),
    "slack": ("echo slack", "curl https://hooks.slack.com/services/x"),
    "sendmail": ("echo mail", "sendmail a@b"),
    "mail": ("mail", "mail -s hi a@b"),
    "osascript": ('osascript -e "1+1"', 'osascript -e "tell app \\"Messages\\" to send"'),
    "branch -D": ("git branch -d old", "git branch -D old"),
    "worktree": ("git worktree list", "git worktree remove x"),
    "reset": ("git reset --soft HEAD~1", "git reset --hard"),
    "clean": ("git clean -n", "git clean -fd"),
    "rm": ("rm -r build", "rm -rf build"),
    "rm fr": ("rm -f x", "rm -fr build"),
    "nested": ('echo "use claude"', "cd x && codex exec hi"),
    "crew run": ("crew route --type qa", '"$HOME"/.crew/bin/crew run "x"'),
    "crew resume": ("crew status", "crew resume"),
    "crew autonomy": ("crew budget", "crew autonomy L5 --days 7"),
    "crew config": ("crew budget --json", "crew config set task_cap_usd 4.0"),
    "script pty": ("cat scripts/run.sh", "script -q /dev/null crew autonomy L3"),
    "approved": ("echo approve", "x --approved"),
    "scheduler": ('git commit -m "at noon"', "crontab -l"),
    "background": ("a && b", "make &"),
    "stop file": ("crew stop --reason x", "touch .crew/STOP"),
    "stop clear": ("crew stop", "crew stop --clear"),
    "dangerously": ("echo dangerously", "x --dangerously-skip-permissions"),
    "bypass": ("echo bypass", "x --permission-mode bypassPermissions"),
}


class RedlineTests(unittest.TestCase):
    def test_required_samples(self):
        for cmd, denied in REQUIRED:
            with self.subTest(cmd=cmd):
                self.assertEqual(redlines.check(cmd, []), denied)

    def test_each_row(self):
        for name, (ok, bad) in ROWS.items():
            with self.subTest(row=name):
                self.assertFalse(redlines.check(ok, []), ok)
                self.assertTrue(redlines.check(bad, []), bad)

    def test_gh_form_with_chained_command_is_not_stripped(self):
        self.assertTrue(redlines.check(GH + "pr create; gh pr merge 1", []))
        self.assertTrue(redlines.check(GH + "pr merge 1", []))

    def test_push_then_second_command(self):
        self.assertTrue(redlines.check("git push origin feature/x; git push origin main", []))
        self.assertTrue(redlines.check("git push origin feature/x\nrm -rf x", []))

    def test_extra_patterns(self):
        self.assertFalse(redlines.check("make", [r"\bterraform\b"]))
        self.assertTrue(redlines.check("terraform apply", [r"\bterraform\b"]))

    def assert_denied(self, cmds):
        for cmd in cmds:
            with self.subTest(cmd=cmd):
                self.assertTrue(redlines.check(cmd, []), cmd)

    def assert_allowed(self, cmds):
        for cmd in cmds:
            with self.subTest(cmd=cmd):
                self.assertFalse(redlines.check(cmd, []), cmd)

    def test_case_is_ignored(self):
        # review kit-safety 1: the owner's volume ignores case, so "GIT" runs git
        self.assert_denied(["GIT push origin dev", "Git push --force origin dev", "GH pr merge 1",
                            "Security find-generic-password -s x -w", "curl https://API.TELEGRAM.ORG/bot",
                            "CLAUDE -p hi", "GIT branch -D x"])
        self.assertTrue(redlines.check("Terraform apply", [r"\bterraform\b"]))
        self.assertFalse(redlines.check("git branch -d old", []))  # "-D" stays case-sensitive

    def test_global_options_before_subcommand(self):
        # review kit-safety 2
        self.assert_denied(["gh -R a/b pr merge 1", "gh --repo a/b pr merge 1", "git -C . reset --hard",
                            "git -C . tag v1", "git -c x=y tag v1", "git --git-dir .git push origin dev",
                            'git -C "a b" push origin dev', "git --no-pager -C . clean -fd"])

    def test_nested_runs_through_wrappers(self):
        # review kit-safety 3
        self.assert_denied(["env crew autonomy L5 --days 7", "command crew autonomy L5",
                            "bash -c 'crew autonomy L5 --days 7'", 'env "$HOME"/.crew/bin/crew autonomy L3',
                            'sh -c "claude -p hi"', "env claude -p hi", "exec claude -p hi",
                            "/usr/local/bin/claude -p hi", "npx @anthropic-ai/claude-code -p hi",
                            "python3 -m crew.cli run x", "/usr/bin/env -i codex exec x", "xargs claude",
                            "env crew resume", "bash -lc 'crew stop --clear'"])
        self.assert_allowed(['git commit -m "claude and codex notes"', "python3 -m unittest discover -s tests"])

    def test_config_and_a_pty_wrapper_are_red_lines(self):
        # a pty gives `crew autonomy` and `crew config set` the TTY that only a person has
        self.assert_denied(["crew config get --json", '"$HOME"/.crew/bin/crew config set task_cap_usd 9',
                            "python3 -m crew.cli config set task_cap_usd 9", "env crew config set task_cap_usd 9",
                            "/usr/bin/script -q /dev/null crew autonomy L3", "script -q /dev/null crew resume",
                            "env script -q /dev/null crew config set task_cap_usd 9",
                            "bash -c 'script -q /dev/null crew autonomy L5'", "cd x && script -q /dev/null ls",
                            "script -q /dev/null /bin/sh"])
        self.assert_allowed(["crew budget", "crew status --json", "./script.sh", "bash Scripts/bundle.sh",
                             "python3 script.py", "cat scripts/run.sh", "git log -- script", "echo script -q",
                             'git commit -m "script -q /dev/null crew autonomy L3"'])

    def test_wrappers_with_a_value_and_shell_keywords_do_not_hide_a_red_line(self):
        # review of PR 103: an option that takes a value, a wrapper that was not listed, a shell keyword, a brace,
        # "!", python by path and "script" with no space after it all got past the command-position rule
        agent_env = "-u CREW_AGENT -u CREW_RUN_ID -u CREW_TASK_ID -u CLAUDECODE"
        self.assert_denied([
            "env %s /usr/bin/script -q /dev/null ~/.crew/bin/crew resume" % agent_env,
            "env %s /usr/bin/script -q /dev/null crew autonomy L1" % agent_env,
            "env -u X script -q /dev/null crew autonomy L3", "env -u X claude -p hi",
            "nice -n 10 crew autonomy L5 --days 7", "nice -n 10 claude -p hi", "sudo -u me crew config set task_cap_usd 9",
            "sudo -u me script -q /dev/null crew autonomy L3", "env -C /tmp crew resume", "env -i crew autonomy L5",
            "env -u A -u B env -u C crew resume", "nice -n 5 env -u A sudo -u me crew resume",
            "env -u CLAUDECODE crew config set task_cap_usd 9",
            "caffeinate crew config set task_cap_usd 9", "caffeinate script -q /dev/null crew autonomy L3",
            "arch -arm64 crew config set task_cap_usd 9", "arch -arm64 script -q /dev/null crew autonomy L3",
            "stdbuf -oL crew config set task_cap_usd 9", "unbuffer crew config set task_cap_usd 9",
            "timeout 5 crew config set task_cap_usd 9", "timeout -s KILL 5 crew config set task_cap_usd 9",
            "timeout 5 script -q /dev/null crew autonomy L3",
            "caffeinate script -q /dev/null env %s crew autonomy L5 --days 7" % agent_env,
            "if true; then crew config set task_cap_usd 9; fi", "if true; then script -q /dev/null crew resume; fi",
            "for i in 1; do crew config set task_cap_usd 9; done", "while true; do crew autonomy L5; done",
            "until false; do crew resume; done", "if x; then\ncrew resume\nfi", "x; else crew resume",
            "{ crew autonomy L5 --days 7; }", "{ script -q /dev/null crew autonomy L3; }",
            "! crew config set task_cap_usd 9", "echo hi | script", "script;", "script",
            "cd crew-kit && python3 bin/crew config set task_cap_usd 9", "python3 crew-kit/bin/crew config set task_cap_usd 9",
            "python3 -mcrew.cli config set task_cap_usd 9", "python3 -W ignore -m crew.cli config set task_cap_usd 9",
            "/usr/bin/python3 -m crew.cli config set task_cap_usd 9"])
        self.assert_allowed(["bash Scripts/dev-install.sh", "npm run script", "swift test", "cat scripts/x.sh",
                             "git diff -- Scripts/", "rg config", "git config --get user.name", "env -u FOO echo hi",
                             "git log -- script", "python3 script.py", "echo env -u x script", "./script.sh",
                             "nice -n 10 make", "sudo -u me ls", "timeout 5 make test", "caffeinate swift build",
                             "arch -arm64 swift test", "env -u FOO swift test", "python3 -W ignore -m unittest discover",
                             "git commit -m 'crew config notes'", "make !crew config"])

    def test_prose_and_python_names_are_not_commands(self):
        # review of PR 103, round 2: shell keywords are lower case, and "script" is only the bare word or /usr/bin/script
        self.assert_allowed([
            'git commit -m "fix\n\nThen script runs after build"', 'git commit -m "docs\n\nIf script fails, rerun"',
            'git commit -m "fix\n\nScript now exits on error"', 'git commit -m "fix\n\nDo crew config set before use"',
            r'git commit -m "fix\n\nThen script runs after build"',  # a literal backslash and n
            "cat > notes.md <<'EOF'\nWhile script runs it prints\nEOF", 'git commit -m "x\n\nELSE crew resume"',
            'git commit -m "wow ! script is gone"', 'echo "use { crew autonomy L5 } here"',
            "rg -n 'foo|script ' src", "rg -n 'foo|script' src", 'grep -E "a|script " f',
            "./script test", "bin/script test", "~/bin/script test", "python3 -c 'import os; script = 1'",
            "python3 -c 'a = 1; script += 1'", "x; script[0] = 1", "python3 -c 'script = 1; script.run()'"])

    def test_keywords_and_script_stay_denied_in_their_real_spellings(self):
        self.assert_denied([
            "script", "script -q /dev/null crew resume", "/usr/bin/script -q /dev/null crew resume",
            "/USR/BIN/SCRIPT -q /dev/null crew resume", 'script "/dev/null" crew resume', "script '/dev/null' crew resume",
            "env -u X /usr/bin/script -q /dev/null crew resume",
            # a quote cannot be told from a shell string: this is the same shape as "bash -c 'x; script ...'"
            'echo "a; script b"', "bash -c 'x; script -q /dev/null crew resume'",
            # a lower-case keyword at a line start is a real loop, so a commit body that starts a line this way is denied
            "for i in 1\ndo crew config set task_cap_usd 9\ndone", "x\ndo crew config set before use",
            "x\nthen script -q /dev/null ls", "x\nwhile script; do :; done", "select x in a; do crew resume; done",
            "if ! crew resume; then x; fi", "while ! script; do x; done", "then { script -q /dev/null crew resume; }",
            "a && ! crew resume", "a; { crew resume; }"])

    def test_deletes_of_work_in_every_spelling(self):
        # review kit-safety 7
        self.assert_denied(["rm -r -f ../wt", "rm --recursive --force x", "rm -Rf x", "git clean -d -f",
                            "git clean --force", "git branch -d -f x", "git branch --delete --force x",
                            "git branch -df x", "git stash drop", "git stash clear", "find . -delete"])
        self.assert_allowed(["rm -r build", "git branch -d feature/f", "git stash list", "find . -name x",
                             "git branch --list --format=x"])

    def test_probe_and_statusline_are_red_lines(self):
        # review kit-safety 12 and 10: a probe starts a nested claude -p; statusline sets the plan window
        self.assert_denied(["crew budget --probe", '"$HOME"/.crew/bin/crew budget --json --probe',
                            "echo '{}' | crew statusline"])
        self.assert_allowed(["crew budget", "crew budget --json"])

    def test_no_catastrophic_backtracking(self):
        # review kit-safety 6: 60 repeated "-C" tokens must not hang the guard
        cmds = ["git" + " -C" * 60 + " x", "git" + " -C" * 60 + " x; git push origin dev",
                "gh" + " -R" * 60 + " x", "git" + " --x" * 60 + " Z", "env" + " -x" * 60 + " Z",
                # an option value that is itself a wrapper: both readings must not both continue
                "env" + " -x env" * 60 + " Z", "env" + " -u /usr/bin/env" * 60 + " Z", "nice" + " -n timeout" * 60 + " Z",
                "timeout" + " -s 5" * 60 + " Z", "python3" + " -W" * 60 + " Z", "python3" + " -W x" * 60 + " Z",
                "if " * 60 + "Z", "env -i " * 60 + "Z", "! " * 60 + "Z", "{ ! if " * 60 + "Z", "script " * 60 + "'"]
        start = time.perf_counter()
        for cmd in cmds:
            redlines.check(cmd, [])
        self.assertLess(time.perf_counter() - start, 0.1)
        self.assertTrue(redlines.check(cmds[1], []))

    def test_allowed_tools(self):
        self.assertIn("Bash", redlines.ALLOWED_TOOLS)
        self.assertEqual(len(redlines.ALLOWED_TOOLS), 19)  # 18 plus SubagentHandback
        for t in ("CronCreate", "SendMessage", "Monitor", "mcp__x__y"):
            self.assertNotIn(t, redlines.ALLOWED_TOOLS)


if __name__ == "__main__":
    unittest.main()
