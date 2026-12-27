#!/usr/bin/env python3
"""plan.py: what a CI run must test (cdowin/.github#28, cdowin/signalandecho#346).

Chris, 2026-11-29: main never repeats what a PR already tested, and a run tests only what the change touches.

  plan.py plan     LANES, TOKEN and the runner's GITHUB_* variables. Writes to $GITHUB_OUTPUT:
                   lanes={"<name>": true|false, ...}, any=true|false, tested=true|false.
  plan.py record   writes tree=<the tree of GITHUB_SHA> and $RUNNER_TEMP/tested-tree.
  plan.py --self-test

LANES: one lane per line, `name: pattern pattern ...`. A pattern `.` is every file, `dir/` is a prefix, `!x`
excludes, anything else is an fnmatch glob on the path (and on the file name when it has no `/`).
A lane runs when a changed file matches one of its patterns and none of its `!` patterns.
Empty LANES is `all: . !*.md !.claude/`.

A pull request's files come from the pulls API; a push's from the compare API. No checkout is needed.
On a push to the default branch, every lane is false when a successful pull_request run of the same workflow
file recorded the same tree (artifact `tested-<workflow file>-<tree>`, written by actions/tested).
Anything unknown (a manual or scheduled run, a new branch, too many files, an API error) runs every lane.
"""
import base64
import fnmatch
import re
import json
import os
import sys
import urllib.request

DEFAULT_LANES = "all: . !*.md !.claude/"


def parse_lanes(text):
    lanes = {}
    for line in (text or DEFAULT_LANES).splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        name, _, pats = line.partition(":")
        lanes[name.strip()] = pats.split()
    return lanes or parse_lanes(DEFAULT_LANES)


def hit(path, pat):
    if pat == ".":
        return True
    if pat.endswith("/"):
        return path.startswith(pat)
    return fnmatch.fnmatchcase(path, pat) or ("/" not in pat and fnmatch.fnmatchcase(path.rsplit("/", 1)[-1], pat))


def lane_runs(files, pats):
    inc = [p for p in pats if not p.startswith("!")]
    exc = [p[1:] for p in pats if p.startswith("!")]
    return any(any(hit(f, p) for p in inc) and not any(hit(f, p) for p in exc) for f in files)


def decide(lanes, files):
    """files None means unknown: every lane runs."""
    return {name: True if files is None else lane_runs(files, pats) for name, pats in lanes.items()}


class GitHub:
    def __init__(self, token, repo, api="https://api.github.com"):
        self.token, self.repo, self.api = token, repo, api

    def get(self, path):
        url = "%s/repos/%s/%s" % (self.api, self.repo, path)
        req = urllib.request.Request(url, headers={
            "Authorization": "Bearer " + self.token, "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28"})
        with urllib.request.urlopen(req, timeout=30) as r:
            return json.load(r)


def changed_files(gh, env, event):
    name = env.get("GITHUB_EVENT_NAME")
    if name == "pull_request":
        files, page = [], 1
        while True:
            got = gh.get("pulls/%d/files?per_page=100&page=%d" % (event["pull_request"]["number"], page))
            files += [f["filename"] for f in got]
            for f in got:
                if f.get("previous_filename"):
                    files.append(f["previous_filename"])
            if len(got) < 100:
                return files, "%d files changed in the PR" % len(files)
            page += 1
            if page > 30:
                return None, "over 3000 files: every lane runs"
    if name == "push":
        before, after = event.get("before") or "", event.get("after") or env.get("GITHUB_SHA", "")
        if not before or set(before) == {"0"}:
            return None, "a new branch: every lane runs"
        got = gh.get("compare/%s...%s" % (before, after))
        files = [f["filename"] for f in got.get("files", [])]
        if len(files) >= 300:
            return None, "300 or more files: every lane runs"
        return files, "%d files changed since %s" % (len(files), before[:7])
    return None, "%s: every lane runs" % name


def tree_of(gh, sha):
    return gh.get("commits/%s" % sha)["commit"]["tree"]["sha"]


def workflow_file(env):
    """The workflow whose PR runs count: TESTED_BY (#40, e.g. check.yml for a release), else this one.
    GITHUB_WORKFLOW_REF is owner/repo/.github/workflows/x.yml@refs/..."""
    if env.get("TESTED_BY"):
        return ".github/workflows/" + env["TESTED_BY"]
    return env["GITHUB_WORKFLOW_REF"].split("@", 1)[0].split("/", 2)[2]


def artifact_name(env, tree):
    return "tested-%s-%s" % (os.path.basename(workflow_file(env)).rsplit(".", 1)[0], tree)


def tested_run(gh, env, tree):
    name = artifact_name(env, tree)
    for a in gh.get("actions/artifacts?name=%s&per_page=100" % name).get("artifacts", []):
        run_id = (a.get("workflow_run") or {}).get("id")
        if a.get("name") != name or a.get("expired") or not run_id:
            continue
        run = gh.get("actions/runs/%d" % run_id)
        if run.get("event") == "pull_request" and run.get("conclusion") == "success" and run.get("path") == workflow_file(env):
            return run_id
    return None


STEP_MAX, JOB_MAX, CAP_MAX = 6, 300, 360  # minutes, minutes, seconds: the hard cutoffs (cdowin/signalandecho#471)


def lint_text(name, text):
    """The hard cutoffs (Chris, 2026-12-17: "no more than 6 minutes ever"; the 2-minute target is judged on a normal-speed host (cdowin/signalandecho#471); 2026-11-29: "a 5 hour
    total limit"). A step's 2-minute target is a trend in the CI history, not a stop here. Reads standard 2-space workflow YAML: a job's keys at 4 spaces, a step's at 8 or more."""
    out = []
    for n, line in enumerate(text.splitlines(), 1):
        m = re.match(r"^( *)(?:- )?timeout-minutes:\s*(\d+)\s*(?:#.*)?$", line)
        if m:
            indent, minutes = len(m.group(1)), int(m.group(2))
            if indent == 4 and minutes > JOB_MAX:
                out.append("%s:%d: job timeout-minutes %d is over %d (5 hours)" % (name, n, minutes, JOB_MAX))
            elif indent >= 6 and minutes > STEP_MAX:
                out.append("%s:%d: step timeout-minutes %d is over %d" % (name, n, minutes, STEP_MAX))
            continue
        m = re.match(r"^ +cap:\s*'?(\d+)'?\s*(?:#.*)?$", line)
        if m and int(m.group(1)) > CAP_MAX:
            out.append("%s:%d: beat cap %ss is over %ss" % (name, n, m.group(1), CAP_MAX))
    return out


def lint(gh, sha):
    """Every workflow file at the commit, through the contents API (no checkout)."""
    out = []
    for f in gh.get("contents/.github/workflows?ref=%s" % sha):
        if f.get("type") == "file" and f["name"].endswith((".yml", ".yaml")):
            body = gh.get("contents/%s?ref=%s" % (f["path"], sha))
            out += lint_text(f["path"], base64.b64decode(body.get("content", "")).decode("utf-8", "replace"))
    return out


def plan(gh, env, event, lanes_text):
    """Returns (lanes dict, tested bool, lines to print)."""
    lanes = parse_lanes(lanes_text)
    lines = []
    try:
        default = (event.get("repository") or {}).get("default_branch", "main")
        name = env.get("GITHUB_EVENT_NAME")
        # tested-on any (#40): a release or manual run skips a tree a passed PR run tested, as main's push does.
        if (name == "push" and env.get("GITHUB_REF") == "refs/heads/" + default) or (
                env.get("TESTED_ON") == "any" and name != "pull_request"):
            tree = tree_of(gh, env.get("SHA") or env["GITHUB_SHA"])
            run_id = tested_run(gh, env, tree)
            if run_id:
                lines.append("tested: tree %s passed in PR run %s/%s/actions/runs/%d; it is not tested again"
                             % (tree[:12], env.get("GITHUB_SERVER_URL", "https://github.com"), env["GITHUB_REPOSITORY"], run_id))
                return {n: False for n in lanes}, True, lines
            lines.append("tested: no passed PR run tested tree %s; this run tests it" % tree[:12])
        files, why = changed_files(gh, env, event)
    except Exception as e:  # fail open: an error tests everything
        files, why = None, "error (%s: %s): every lane runs" % (type(e).__name__, e)
        lines.append("::warning title=plan::" + why)
    lines.append("changed: " + why)
    result = decide(lanes, files)
    for n, run in result.items():
        lines.append("lane %-12s %s" % (n, "runs" if run else "skips: no file it watches changed"))
    return result, False, lines


def write_outputs(pairs):
    out = os.environ.get("GITHUB_OUTPUT")
    for k, v in pairs:
        print("%s=%s" % (k, v))
        if out:
            with open(out, "a") as f:
                f.write("%s=%s\n" % (k, v))


def main(argv):
    if argv[1:] == ["--self-test"]:
        return self_test()
    env = os.environ
    gh = GitHub(env["TOKEN"], env["GITHUB_REPOSITORY"], env.get("GITHUB_API_URL", "https://api.github.com"))
    if argv[1:] == ["plan"]:
        with open(env["GITHUB_EVENT_PATH"]) as f:
            event = json.load(f)
        lanes, tested, lines = plan(gh, env, event, env.get("LANES", ""))
        print("\n".join(lines))
        write_outputs([("lanes", json.dumps(lanes, separators=(",", ":"))), ("any", str(any(lanes.values())).lower()),
                       ("tested", str(tested).lower())])
        mode = env.get("STEP_LIMIT", "enforce")
        if mode != "off":
            try:
                found = lint(gh, env["GITHUB_SHA"])
            except Exception as e:  # an API error never blocks CI on the lint alone
                print("::warning title=step limit::could not read the workflows (%s: %s)" % (type(e).__name__, e))
                found = []
            for v in found:
                print("::%s title=step limit::%s" % ("error" if mode == "enforce" else "warning", v))
            if found and mode == "enforce":
                print("step limit: %d over (HQ README \"CI rules\": a step at most 6 minutes, a job at most 5 hours)" % len(found))
                return 1
            print("step limit: %s" % ("ok" if not found else "%d over (warn only)" % len(found)))
        return 0
    if argv[1:] == ["record"]:
        tree = tree_of(gh, env["GITHUB_SHA"])
        with open(os.path.join(env["RUNNER_TEMP"], "tested-tree"), "w") as f:
            f.write(tree + "\n")
        write_outputs([("tree", tree), ("name", artifact_name(env, tree))])
        return 0
    sys.exit("usage: plan.py plan | record | --self-test")


def self_test():
    fails = []

    def eq(got, want, what):
        if got != want:
            fails.append("%s: want %r, got %r" % (what, want, got))

    lanes = parse_lanes("game: game/ project.godot !*.md\nsite: site/\n# a comment\nall: . !*.md !.claude/")
    eq(decide(lanes, ["game/a.gd"]), {"game": True, "site": False, "all": True}, "game file")
    eq(decide(lanes, ["game/README.md"]), {"game": False, "site": False, "all": False}, "a doc in game")
    eq(decide(lanes, [".claude/x.json", "docs/a.md"]), {"game": False, "site": False, "all": False}, "docs only")
    eq(decide(lanes, ["project.godot"]), {"game": True, "site": False, "all": True}, "a root file")
    eq(decide(lanes, None), {"game": True, "site": True, "all": True}, "unknown files")
    eq(parse_lanes(""), {"all": [".", "!*.md", "!.claude/"]}, "default lanes")

    class Fake:
        def __init__(self, pages):
            self.pages, self.calls = pages, []

        def get(self, path):
            self.calls.append(path)
            if path not in self.pages:
                raise RuntimeError("404 " + path)
            return self.pages[path]

    env = {"GITHUB_EVENT_NAME": "push", "GITHUB_REF": "refs/heads/main", "GITHUB_SHA": "m1", "GITHUB_REPOSITORY": "o/r",
           "GITHUB_WORKFLOW_REF": "o/r/.github/workflows/check.yml@refs/heads/main"}
    ev = {"before": "b0", "after": "m1", "repository": {"default_branch": "main"}}
    art = "actions/artifacts?name=tested-check-T1&per_page=100"
    pages = {"commits/m1": {"commit": {"tree": {"sha": "T1"}}},
             art: {"artifacts": [{"name": "tested-check-T1", "expired": False, "workflow_run": {"id": 9}}]},
             "actions/runs/9": {"event": "pull_request", "conclusion": "success", "path": ".github/workflows/check.yml"},
             "compare/b0...m1": {"files": [{"filename": "game/a.gd"}]}}
    got, tested, _ = plan(Fake(pages), env, ev, "game: game/")
    eq((got, tested), ({"game": False}, True), "main skips a tree a PR tested")
    pages["actions/runs/9"] = dict(pages["actions/runs/9"], conclusion="failure")
    got, tested, _ = plan(Fake(pages), env, ev, "game: game/")
    eq((got, tested), ({"game": True}, False), "a failed PR run does not count")
    pages["actions/runs/9"] = dict(pages["actions/runs/9"], conclusion="success", path=".github/workflows/other.yml")
    got, tested, _ = plan(Fake(pages), env, ev, "game: game/")
    eq(got, {"game": True}, "another workflow's run does not count")
    got, _, lines = plan(Fake({}), env, ev, "game: game/")
    eq(got, {"game": True}, "an API error runs every lane")
    eq(any("::warning" in l for l in lines), True, "an API error warns")
    branch = dict(env, GITHUB_REF="refs/heads/feature")
    f = Fake({"compare/b0...m1": {"files": [{"filename": "docs/x.md"}]}})
    got, tested, _ = plan(f, branch, ev, "")
    eq((got, tested, any("commits/" in c for c in f.calls)), ({"all": False}, False, False), "a branch push: no tested check")
    got, _, _ = plan(Fake({}), branch, dict(ev, before="0" * 40), "game: game/")
    eq(got, {"game": True}, "a new branch runs every lane")
    pr = dict(env, GITHUB_EVENT_NAME="pull_request", GITHUB_REF="refs/pull/5/merge")
    many = [{"filename": "docs/%d.md" % i} for i in range(100)]
    f = Fake({"pulls/5/files?per_page=100&page=1": many,
              "pulls/5/files?per_page=100&page=2": [{"filename": "site/x.html", "previous_filename": "old/x.html"}]})
    got, _, _ = plan(f, pr, {"pull_request": {"number": 5}}, "site: site/\ngame: game/\nold: old/")
    eq(got, {"site": True, "game": False, "old": True}, "PR files across pages, with a rename's old path")
    got, _, _ = plan(Fake({}), dict(env, GITHUB_EVENT_NAME="workflow_dispatch"), {}, "game: game/")
    eq(got, {"game": True}, "a manual run runs every lane")
    rel = dict(env, GITHUB_EVENT_NAME="workflow_dispatch", GITHUB_REF="refs/heads/main", TESTED_ON="any", SHA="r1", GITHUB_SHA="m1")
    rpages = dict(pages); rpages["commits/r1"] = {"commit": {"tree": {"sha": "T1"}}}
    rpages["actions/runs/9"] = {"event": "pull_request", "conclusion": "success", "path": ".github/workflows/check.yml"}
    got, tested, _ = plan(Fake(rpages), rel, {}, "game: game/")
    eq((got, tested), ({"game": False}, True), "tested-on any: a release of a tested tree skips")
    got, tested, _ = plan(Fake(rpages), dict(rel, GITHUB_WORKFLOW_REF="o/r/.github/workflows/release.yml@refs/heads/main", TESTED_BY="check.yml"), {}, "game: game/")
    eq(tested, True, "tested-by: a release finds check.yml's record")
    got, tested, _ = plan(Fake(rpages), dict(rel, GITHUB_WORKFLOW_REF="o/r/.github/workflows/release.yml@refs/heads/main"), {}, "game: game/")
    eq(tested, False, "without tested-by, a release looks for its own record")
    got, tested, _ = plan(Fake(rpages), dict(rel, TESTED_ON="push"), {}, "game: game/")
    eq((got, tested), ({"game": True}, False), "tested-on push: a release tests everything")
    wf = """jobs:
  a:
    timeout-minutes: 300
    steps:
      - uses: x
        timeout-minutes: 2
      - name: on bahamut
        timeout-minutes: 6
      - name: long
        timeout-minutes: 7
      - uses: cdowin/.github/actions/beat@ci-v5
        with:
          cap: 400
  b:
    timeout-minutes: 301
"""
    got = lint_text("w.yml", wf)
    eq([g.split(": ", 1)[1] for g in got], ["step timeout-minutes 7 is over 6", "beat cap 400s is over 360s",
                                             "job timeout-minutes 301 is over 300 (5 hours)"], "lint finds the 3 over the limit")
    eq(lint_text("ok.yml", "jobs:\n  a:\n    timeout-minutes: 10\n    steps:\n      - run: x\n        timeout-minutes: 2\n"), [], "lint passes a clean file")
    enc = base64.b64encode(wf.encode()).decode()
    f = Fake({"contents/.github/workflows?ref=S": [{"type": "file", "name": "w.yml", "path": ".github/workflows/w.yml"}],
              "contents/.github/workflows/w.yml?ref=S": {"content": enc}})
    eq(len(lint(f, "S")), 3, "lint reads the workflows through the API")
    for f in fails:
        print("FAIL plan:", f)
    if not fails:
        print("ok: plan")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
