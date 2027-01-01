"""Validate the current pull request from a GitHub Actions event file."""

import json
import os
from pathlib import Path
import re
import sys


TITLE = re.compile(r"[a-z][a-z0-9-]*(?:\([\w./-]+\))?!?: \S[^\r\n]*")
REPOSITORY = re.compile(r"[A-Za-z0-9-]+/[A-Za-z0-9_.-]+")
REF = re.compile(r"[^~^:?*\[\\\s\x00-\x1f\x7f]+")
FIELD = re.compile(r" {0,3}(Ticket|Tests|UI before|UI after|Rollback):(.*)")
LABELS = ("Ticket", "Tests", "UI before", "UI after", "Rollback")
FENCE = re.compile(r" {0,3}(`{3,}|~{3,})(.*)")
BODY_CONTROL = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\ud800-\udfff]")
PLACEHOLDERS = {"", "-", "--", "...", "…", "tbd", "todo", "n/a", "na", "none", "pending", "fill me"}


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError
        result[key] = value
    return result


def reject_constant(_value):
    raise ValueError


def branch(side):
    if isinstance(side, dict) and isinstance(side.get("repo"), dict):
        ref = side.get("ref")
        repo = side["repo"].get("full_name")
        if isinstance(ref, str) and REF.fullmatch(ref) and isinstance(repo, str) and REPOSITORY.fullmatch(repo):
            return ref, repo
    return None


def check_body(body):
    if BODY_CONTROL.search(body):
        return "Invalid control character in the PR body."
    fields = {}
    comment = False
    fence = ""
    for line in body.split("\n"):
        line = line.removesuffix("\r")
        marker = FENCE.fullmatch(line) if not comment else None
        if fence:
            if marker and marker[1].startswith(fence) and not marker[2].strip():
                fence = ""
            continue
        if marker:
            fence = marker[1]
            continue

        visible = ""
        while line or comment:
            if comment:
                _, end, line = line.partition("-->")
                if not end:
                    break
                comment = False
            else:
                text, start, line = line.partition("<!--")
                visible += text
                if start:
                    visible += " "
                    comment = True
        match = FIELD.fullmatch(visible)
        if match:
            label, value = match.groups()
            if label in fields:
                return f"Use exactly one {label} line."
            fields[label] = value.strip()

    if comment:
        return "Close HTML comments in the PR body."
    if not re.fullmatch(r"t_[0-9a-f]{8}", fields.get("Ticket", "")):
        return "Ticket must be t_ followed by exactly eight lowercase hexadecimal digits."
    for label in LABELS[1:]:
        value = fields.get(label, "")
        if value == "N/A" and label in ("UI before", "UI after"):
            continue
        if value.strip("`*_ \t").casefold() in PLACEHOLDERS or re.fullmatch(r"<[\w -]+>", value):
            return f"Fill in the {label} field on one line."
    if (fields["UI before"] == "N/A") != (fields["UI after"] == "N/A"):
        return "Use N/A for both UI fields or give evidence for both."
    return None


def check_event():
    event_path = os.environ.get("GITHUB_EVENT_PATH")
    if not event_path:
        return "GITHUB_EVENT_PATH must point to the pull request event file."
    try:
        event = json.loads(Path(event_path).read_text(encoding="utf-8"),
                           object_pairs_hook=unique_object, parse_constant=reject_constant)
    except (OSError, ValueError, RecursionError):
        return "Cannot read valid event JSON."

    pr = event.get("pull_request") if isinstance(event, dict) else None
    if not isinstance(pr, dict):
        return "Invalid pull request payload."

    title, body = pr.get("title"), pr.get("body")
    head, base = branch(pr.get("head")), branch(pr.get("base"))
    if not isinstance(title, str) or not isinstance(body, str) or head is None or base is None:
        return "Invalid pull request payload."
    if base[0] not in ("dev", "main"):
        return "Pull requests must target dev or main."
    if base[0] == "main" and head != ("dev", base[1]):
        return "Only dev from the same repository may target main."
    if not TITLE.fullmatch(title) or len(title.splitlines()) != 1 or not title.isprintable():
        return "Use a Conventional Commits title: type(scope)!: description."
    return check_body(body)


def main():
    error = check_event()
    if error:
        print(error, file=sys.stderr)
        return 1
    print("PR policy passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
