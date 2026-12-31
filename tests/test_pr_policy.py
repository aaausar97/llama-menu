import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
TITLE = "fix(menu)!: keep the active endpoint on failed restart"
BODY = """<!-- Keep each field on one line; delete these instructions if desired. -->
Ticket: t_f224f403
Tests: `bash tests/discovery.sh --lifecycle-ui` (passed)
UI before: https://example.invalid/before.png
UI after: https://example.invalid/after.png
Rollback: Revert the change through dev and promote dev again.

## Context
A failed restart should leave the current endpoint visible.
"""


def payload(base="dev", head="fix/t_f224f403", repository="example/llama-menu", action="opened"):
    event = {
        "action": action,
        "number": 42,
        "pull_request": {
            "title": TITLE,
            "body": BODY,
            "head": {"ref": head, "repo": {"full_name": repository}},
            "base": {"ref": base, "repo": {"full_name": "example/llama-menu"}},
        },
    }
    if action == "edited":
        event["changes"] = {"title": {"from": "Fix the restart"}}
    return event


class PullRequestPolicyTests(unittest.TestCase):
    def invoke(self, event=None, *, raw=None, event_path="file"):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "event.json"
            env = os.environ.copy()
            env.pop("GITHUB_EVENT_PATH", None)
            if event_path != "unset":
                env["GITHUB_EVENT_PATH"] = str(path)
            if event_path == "file":
                path.write_bytes(json.dumps(event).encode() if raw is None else raw)
            result = subprocess.run(
                [sys.executable, str(ROOT / ".github/pr_policy.py")],
                env=env, cwd=directory, capture_output=True, text=True, timeout=5,
            )
            self.assertFalse((Path(directory) / "pr-policy-injection").exists())
            return result

    def assert_policy(self, event, diagnostic=None):
        result = self.invoke(event)
        if diagnostic is None:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn(diagnostic, result.stderr)
        return result.stdout + result.stderr

    def test_dev_accepts_same_repo_and_fork_sources(self):
        for head, repo in (("fix/t_f224f403", "example/llama-menu"),
                           ("dev", "contributor/llama-menu"),
                           ("main", "contributor/llama-menu")):
            with self.subTest(head=head, repo=repo):
                self.assert_policy(payload(head=head, repository=repo))

    def test_main_accepts_only_exact_same_repository_dev(self):
        self.assert_policy(payload(base="main", head="dev"))
        for head, repo in (("Dev", "example/llama-menu"),
                           ("feature/dev", "example/llama-menu"),
                           ("dev", "contributor/llama-menu"),
                           ("dev", "example/other")):
            with self.subTest(head=head, repo=repo):
                self.assert_policy(payload(base="main", head=head, repository=repo), "same repository")
        self.assert_policy(payload(base="release", head="dev"), "target")

    def test_edited_payload_uses_current_title_and_body(self):
        event = payload(action="edited")
        pr = event["pull_request"]
        self.assert_policy(event)
        event["changes"] = {"body": {"from": BODY}}
        pr["body"] = BODY.replace("t_f224f403", "t_F224F403")
        self.assert_policy(event, "Ticket")
        pr["body"] = BODY
        pr["title"] = "Fix the restart"
        self.assert_policy(event, "title")

    def test_conventional_title(self):
        event = payload()
        for title in ("docs: clarify CI", "chore!: remove legacy defaults", TITLE):
            with self.subTest(title=title):
                event["pull_request"]["title"] = title
                self.assert_policy(event)
        for title in ("Fix restart", "Fix: restart", "fix(): restart", "fix:restart", "fix:   ", "fix: restart\nextra"):
            with self.subTest(title=title):
                event["pull_request"]["title"] = title
                self.assert_policy(event, "title")

    def test_ticket_is_exact_and_unique(self):
        event = payload()
        for ticket in ("t_f224f40", "t_f224f4030", "t_f224f40g", "t_F224F403", "`t_f224f403`", "t_f224f403 extra"):
            with self.subTest(ticket=ticket):
                event["pull_request"]["body"] = BODY.replace("t_f224f403", ticket)
                self.assert_policy(event, "Ticket")
        event["pull_request"]["body"] = BODY + "Ticket: t_f224f403\n"
        self.assert_policy(event, "Ticket")

    def test_fields_must_be_present_unique_and_filled_on_one_line(self):
        event = payload()
        for label in ("Ticket", "Tests", "UI before", "UI after", "Rollback"):
            line = next(line for line in BODY.splitlines() if line.startswith(label + ":"))
            for replacement in ("", f"{label}:   ", f"{label}: <!-- fill me -->", f"<!--\n{line}\n-->",
                                f"{label}:\n  evidence on a different line", line + "\n" + line):
                with self.subTest(label=label, replacement=replacement):
                    event["pull_request"]["body"] = BODY.replace(line, replacement)
                    self.assert_policy(event, label)
        for placeholder in ("TBD", "todo", "...", "-", "N/A", "`TBD`", "**TODO**", "<required>"):
            with self.subTest(placeholder=placeholder):
                event["pull_request"]["body"] = BODY.replace("Revert the change through dev and promote dev again.", placeholder)
                self.assert_policy(event, "Rollback")

    def test_comments_and_fenced_examples_do_not_supply_fields(self):
        event = payload()
        pr = event["pull_request"]
        pr["body"] = BODY + "\n<!--\nTicket: t_00000000\n-->\n```text\nTests: example only\n```\n"
        self.assert_policy(event)
        pr["body"] = pr["body"].replace("Tests: `bash tests/discovery.sh --lifecycle-ui` (passed)\n", "")
        self.assert_policy(event, "Tests")
        pr["body"] = BODY + "\n<!-- unclosed"
        self.assert_policy(event, "body")

    def test_non_ui_requires_both_na_and_accepts_template_comments(self):
        event = payload()
        pr = event["pull_request"]
        pr["body"] = BODY.replace("https://example.invalid/before.png", "N/A")
        self.assert_policy(event, "both")
        pr["body"] = BODY.replace("https://example.invalid/after.png", "N/A")
        self.assert_policy(event, "both")
        pr["body"] = pr["body"].replace("https://example.invalid/before.png", "N/A <!-- non-UI -->").replace("\n", "\r\n")
        self.assert_policy(event)

    def test_checked_in_template_must_be_filled_and_can_keep_its_instructions(self):
        event = payload()
        pr = event["pull_request"]
        template = (ROOT / ".github/pull_request_template.md").read_text(encoding="utf-8")
        pr["body"] = template
        self.assert_policy(event, "Ticket")
        fields = BODY.splitlines()[1:6]
        pr["body"] = template.replace(
            "Ticket:\nTests:\nUI before:\nUI after:\nRollback:\n", "\n".join(fields) + "\n",
        )
        self.assert_policy(event)

    def test_malformed_input_fails_closed(self):
        for raw in (b"", b"{", b"\xff", b'{"pull_request": null, "pull_request": {}}', b'{"ignored": NaN}'):
            with self.subTest(raw=raw):
                result = self.invoke(raw=raw)
                self.assertEqual(result.returncode, 1)
                self.assertIn("event JSON", result.stderr)
        for path in ("unset", "missing"):
            with self.subTest(path=path):
                result = self.invoke(event_path=path)
                self.assertEqual(result.returncode, 1)
                self.assertIn("event", result.stderr)
        for event in ([], {}, {"pull_request": None}):
            with self.subTest(event=event):
                self.assert_policy(event, "payload")
        for key, value in (("title", None), ("body", []), ("base", {"ref": "dev"}),
                           ("head", {"ref": "dev", "repo": None}),
                           ("head", {"ref": "dev", "repo": {"full_name": "example"}}),
                           ("head", {"ref": "", "repo": {"full_name": "example/llama-menu"}})):
            with self.subTest(key=key, value=value):
                event = payload()
                event["pull_request"][key] = value
                self.assert_policy(event, "payload")
        event = payload()
        event["pull_request"]["body"] = BODY.replace("\nTicket:", "\vTicket:")
        self.assert_policy(event, "body")

    def test_input_is_data_and_is_not_echoed(self):
        event = payload()
        pr = event["pull_request"]
        value = "$(touch pr-policy-injection); ::error::untrusted-marker"
        pr["title"] = "test: " + value
        pr["body"] = BODY.replace("(passed)", value)
        self.assertNotIn(value, self.assert_policy(event))
        pr["title"] = value
        self.assertNotIn(value, self.assert_policy(event, "title"))


if __name__ == "__main__":
    unittest.main()
