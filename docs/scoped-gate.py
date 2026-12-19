#!/usr/bin/env python3
"""The commit gate (docs/engineering-contract.md rule 72).

Every commit runs `python3 docs/scoped-gate.py`. It derives a test scope from
the paths the change touches, runs that whole scope, and reports its measured
wall time against a 90-second target. Time over the target is reported and
never fails the gate, stops a child or skips a test. The full gate (rule 72:
`zig build test --summary all`, both smokes, formatting and the contract
script) runs in CI and locally on request, for releases or for concrete
suite-wide risk that cannot be bounded. Review indirect effects and the
reported decision before integration.

Changed paths: B = `git merge-base HEAD main` (local `main`); the paths of
`git diff --name-only --no-renames B` (committed, staged and unstaged) plus
`git ls-files --others --exclude-standard` (untracked). A path that no longer
exists is deleted.

Classification of a changed path:

  Selector      docs/scoped-gate.py runs --self-test once.
  Agent TOML    Parse changed .codex/*.toml and nested TOML (Python 3.11+).
                Verify intended settings against the approved change in review.
                Both agent TOML and the selector also seed any Zig readers.
  Global        build.zig, build.zig.zon, a deleted path
                under src/ or data/, and any other path under src/ or data/
                not mapped below. Requires explicit impact assessment.
                Adds both roots' anonymous and discovery tests and both
                smokes. No named selection alone can establish coverage.
  Barrel        src/root.zig (game) and src/main.zig (client). Seed: itself,
                with no importer: it runs only its own tests, its root's
                anonymous and discovery tests, and builds no other root.
                src/main.zig runs both smokes; src/root.zig none.
  Smoke script  docs/tui_smoke.py, docs/repl_smoke.sh: that smoke runs and the
                client is built; no tests are selected.
  Source        an existing src/**/*.zig other than a barrel. Seed: itself,
                and its direct importers are in scope.
  Embedded      an existing file named by an @embedFile in src/. Seeds: the
                embedding files.
  Data          a data/*.zon or data/tables/*.zon file listed in build.zig's
                data_files (seeds: the src/ files importing its import_name),
                or data/logos/** (seeds: the files importing logos_zon).
  Test-read     a path outside src/ and data/ whose exact repository-relative
                path is a string literal in a src/**/*.zig file (for example
                docs/tui.md, which a src/tui/app.zig test compares). Seeds:
                those files.
  No effect     anything else, docs/test-costs.tsv included (it affects only
                the printed order and estimate); only the always-run checks
                apply.

Always run: `zig fmt --check build.zig src` and `./docs/verify-contract.sh`.

A Source, Barrel, Embedded, Data, Test-read, Global or smoke-script path
builds: `zig build test-scoped -Dtest-scope=<scope file> --summary all`,
which installs the client (compiling zig-out/bin/game and running the
`data: ` tests) and runs only the tests the scope file names.

Scope: every named test, other than the `data: ` tests the install runs, in
each seed file (distance 0) and, for a Source seed only, in each file whose
source holds an @import resolving to the seed's path (distance 1). There is
no further hop. `@import("game")` is not an import edge, and src/root.zig and
src/main.zig are barrels, never counted as importers. A test of any other
file runs in the full gate unless selected for another reason.
A root whose scope is empty gets no filter and no test artifact: it is
neither built nor run (a game-only change builds no client test artifact;
the install still compiles zig-out/bin/game). Each file in scope gets one
whole-namespace filter when all its named tests are selected, otherwise one
filter per selected test; no other file ever gets a filter, and a filter
matching a test of a file outside the scope fails the gate. The printed list
is ordered by distance, recorded cost class (docs/test-costs.tsv), path and
line. The estimate sums each test's class ceiling (50 ms, 250 ms or 1 s); a
test with no recorded class, or the `slow` class, counts 1 s, so the
estimate is a lower bound when slow tests are selected.

Smokes run after installation, concurrently if both apply, with private
temporary stores. Mapped inputs under src/tui/ run the TUI smoke. Mapped
inputs under src/repl/ or at src/repl.zig run the REPL smoke. Each changed
smoke script runs its own smoke. Shared src/main.zig, src/sim/cli.zig,
src/sim/queries.zig and src/sim/commands.zig and Global paths trigger both.

Discovery: a filtered test build finds a file's tests only when it analyses
the file. src/root.zig exports most game files (analysed through its
refAllDecls test) and src/main.zig's anonymous test imports most client
files; the test-bearing files neither reaches are imported by the named tests
`scoped gate: discover every game test file` (src/root.zig) and `scoped gate:
discover every client test file` (src/main.zig). Every root with a filter,
or required by a Global or Barrel change, gets its discovery test's name as
a filter. A code build fails when a test-bearing file is neither exported
nor listed in its discovery test.

Count check: the script computes how many tests the scope file's filters run
(a Zig test filter is a substring of the test's qualified name
`<path under src, '/' as '.', without .zig>.test.<name>`; an anonymous
`test { ... }` block runs under any filter) and compares that with the
counts `--summary all` reports for each scoped run step. A mismatch, or a
summary it cannot parse, fails the gate.

Flags:
  --dry-run          print the classification and selection; run nothing.
                     Its output is marked NOT GATE EVIDENCE.
  --changed PATH...  use these paths instead of the derived change set and
                     run checks on them. SCENARIO RUN is not commit evidence.
  --self-test        run this script's own checks
  --measure          regenerate docs/test-costs.tsv: run the full test suite
                     with --test-timeout 50ms, 250ms and 1s and record the
                     smallest timeout each test finished within, or `slow`

The last line of a passing run is `SCOPED GATE OK in <n.n> s (target 90 s)`,
preceded by `SCOPED GATE OVER TARGET: <n.n> s (target 90 s; not a failure)`
when the run took longer than the target. A failing run ends with
`SCOPED GATE FAILED: <reason>` and exits 1.

Python 3 standard library only; macOS and Linux.
"""

import argparse
import collections
import io
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

TARGET_S = 90
COSTS_PATH = "docs/test-costs.tsv"
SELECTOR = "docs/scoped-gate.py"
GLOBAL_PATHS = ("build.zig", "build.zig.zon")
# The two barrels and the root each belongs to. A barrel is never counted as
# an importer, and a changed barrel runs only its own tests.
BARRELS = {"src/root.zig": "game", "src/main.zig": "client"}
SMOKE_SCRIPTS = {"docs/tui_smoke.py": "tui", "docs/repl_smoke.sh": "repl"}
SMOKE_TRIGGER_FILES = ("src/sim/cli.zig", "src/sim/commands.zig", "src/sim/queries.zig", "src/main.zig")
ROOTS = ("game", "client")
# The file holding each root's anonymous `test { ... }` block, which a test
# filter never excludes.
ANONYMOUS_HOST = {"game": "src/root.zig", "client": "src/main.zig"}
# Each root's discovery test (see "Discovery" above), held in its
# ANONYMOUS_HOST file.
DISCOVERY_TEST = {"game": "scoped gate: discover every game test file",
                  "client": "scoped gate: discover every client test file"}
DATA_TEST_PREFIX = "data: "
# Cost classes and the ceiling, in milliseconds, each stands for in the
# estimate; an unrecorded test and a `slow` test count one second.
CLASS_ORDER = {"50": 0, "250": 1, "1000": 2, None: 3, "slow": 4}
CLASS_MS = {"50": 50, "250": 250, "1000": 1000, None: 1000, "slow": 1000}
MEASURE_TIMEOUTS = (("50", "50ms"), ("250", "250ms"), ("1000", "1s"))
SCOPED_STEP = {"game": "scoped-game", "client": "scoped-client"}

IMPORT_RE = re.compile(r'@import\(\s*"([^"]+)"\s*,?\s*\)', re.S)
EMBED_RE = re.compile(r'@embedFile\(\s*"([^"]+)"\s*,?\s*\)', re.S)
NAMED_TEST_RE = re.compile(r'test "([^"\\]*)" \{')
DATA_FILE_RE = re.compile(r'\.import_name = "([^"]+)", \.rel = "([^"]+)"')
EXPORT_RE = re.compile(r'^pub const \w+ = @import\("([^"]+\.zig)"\);', re.M)


class GateError(Exception):
    """A real gate failure: the gate prints the message and exits 1."""


Test = collections.namedtuple("Test", "root path line name qname")


def root_of(path):
    """The test artifact a source file's tests belong to."""
    return "client" if path.startswith("src/tui/") or path == "src/main.zig" else "game"


def namespace(path):
    """`src/sim/rng.zig` -> `sim.rng`: the file's namespace in its module."""
    return path[len("src/"):-len(".zig")].replace("/", ".")


def qualified_name(path, name):
    return f"{namespace(path)}.test.{name}"


def is_discovery(test):
    root = root_of(test.path)
    return test.path == ANONYMOUS_HOST[root] and test.name == DISCOVERY_TEST[root]


def scan_tests(path, text):
    """Named tests and the anonymous-test count of one source file.

    Every column-0 line starting with `test` must be `test {` or
    `test "<name>" {` with no backslash or quote in the name; any other is a
    GateError, so a test the script cannot name never escapes the count check.
    """
    named, anonymous = [], 0
    for line_no, line in enumerate(text.split("\n"), 1):
        if not re.match(r"test\b", line):
            continue
        if re.match(r"test \{", line):
            anonymous += 1
            continue
        m = NAMED_TEST_RE.match(line)
        if m is None:
            raise GateError(f"{path}:{line_no}: a test declaration this script cannot name: {line.strip()}")
        name = m.group(1)
        named.append(Test(root_of(path), path, line_no, name, qualified_name(path, name)))
    return named, anonymous


def test_block(text, header):
    """The body of the column-0 test block whose first line is `header`, up to
    its column-0 closing brace; "" when the file has no such block."""
    lines = text.split("\n")
    for i, line in enumerate(lines):
        if line == header:
            for j in range(i + 1, len(lines)):
                if lines[j] == "}":
                    return "\n".join(lines[i + 1:j])
            raise GateError(f"a test block opened by `{header}` has no column-0 closing brace")
    return ""


def resolve_import(path, target):
    return os.path.normpath(os.path.join(os.path.dirname(path), target)).replace("\\", "/")


class Repo:
    """The source tree as the gate sees it: tests, imports, embeds, data."""

    def __init__(self, texts, build_zig_text, exists):
        self.exists = exists
        self.texts = texts
        self.tests = []
        self.tests_by_file = collections.defaultdict(list)
        self.anonymous = {r: 0 for r in ROOTS}
        self.importers = collections.defaultdict(set)
        self.name_importers = collections.defaultdict(set)
        self.embedders = collections.defaultdict(set)
        self.files = sorted(texts)
        for path in self.files:
            text = texts[path]
            named, anonymous = scan_tests(path, text)
            self.tests.extend(named)
            # Discovery tests are not candidates: every root with a filter
            # runs its own (scope_filters).
            self.tests_by_file[path].extend(t for t in named if not is_discovery(t))
            if anonymous:
                root = root_of(path)
                if path != ANONYMOUS_HOST[root]:
                    raise GateError(f"{path}: an anonymous test outside {ANONYMOUS_HOST[root]}")
                self.anonymous[root] += anonymous
            for m in IMPORT_RE.finditer(text):
                target = m.group(1)
                if target in ("std", "builtin", "game"):
                    # `@import("game")` reaches the module only through the
                    # src/root.zig barrel, so it is not an import edge.
                    continue
                if target.endswith(".zig"):
                    # A barrel is never counted as an importer.
                    if path not in BARRELS:
                        self.importers[resolve_import(path, target)].add(path)
                else:
                    self.name_importers[target].add(path)
            for m in EMBED_RE.finditer(text):
                self.embedders[resolve_import(path, m.group(1))].add(path)
        self.data_imports = {}
        for import_name, rel in DATA_FILE_RE.findall(build_zig_text):
            self.data_imports[f"data/{rel}"] = import_name
        if not self.data_imports:
            raise GateError("build.zig: no data_files entries found; the Data classification cannot be derived")

    def analysed_under_any_filter(self, root):
        """Files whose tests a filtered build of `root` discovers: its
        ANONYMOUS_HOST, the files that host reaches under every filter (game:
        src/root.zig's `pub const` exports, analysed by refAllDecls; client:
        the imports of src/main.zig's anonymous test) and the imports of the
        root's discovery test."""
        host = ANONYMOUS_HOST[root]
        text = self.texts.get(host, "")
        if root == "game":
            reached = EXPORT_RE.findall(text)
        else:
            reached = IMPORT_RE.findall(test_block(text, "test {"))
        reached += IMPORT_RE.findall(test_block(text, f'test "{DISCOVERY_TEST[root]}" {{'))
        return {host} | {resolve_import(host, t) for t in reached if t.endswith(".zig")}

    def discovery_gaps(self):
        """Test-bearing files a filtered build would not discover: neither
        reached from their root's host under every filter nor listed in its
        discovery test. A gap would make a scope silently miss tests."""
        reached = {root: self.analysed_under_any_filter(root) for root in ROOTS}
        bearing = sorted({t.path for t in self.tests})
        return [p for p in bearing if p not in reached[root_of(p)]]

    def readers_of(self, path):
        """The src/ files holding `path` as an exact string literal."""
        literal = f'"{path}"'
        return tuple(f for f in self.files if literal in self.texts[f])

    @classmethod
    def load(cls, root):
        texts = {}
        for dirpath, dirnames, filenames in os.walk(os.path.join(root, "src")):
            dirnames.sort()
            for name in sorted(filenames):
                if name.endswith(".zig"):
                    full = os.path.join(dirpath, name)
                    rel = os.path.relpath(full, root).replace("\\", "/")
                    with open(full, encoding="utf-8") as f:
                        texts[rel] = f.read()
        with open(os.path.join(root, "build.zig"), encoding="utf-8") as f:
            build_zig = f.read()
        return cls(texts, build_zig, lambda p: os.path.lexists(os.path.join(root, p)))


# --- Classification -------------------------------------------------------

Classified = collections.namedtuple("Classified", "path kind detail seeds smokes")


def classify(path, repo):
    """One changed path's kind, its seed files and the smokes it triggers."""
    if path in GLOBAL_PATHS:
        return Classified(path, "global", "build-wide", (), ("repl", "tui"))
    if path in SMOKE_SCRIPTS:
        return Classified(path, "smoke", "smoke script", (), (SMOKE_SCRIPTS[path],))
    if not path.startswith(("src/", "data/")):
        readers = tuple(sorted(set(repo.readers_of(path)) | repo.embedders.get(path, set())))
        if path == SELECTOR:
            return Classified(path, "selector", "run --self-test", readers, ())
        if path.startswith(".codex/") and path.endswith(".toml"):
            detail = "parse agent TOML" if repo.exists(path) else "deleted agent TOML, verify removal"
            return Classified(path, "config", detail, readers, ())
        if readers:
            return Classified(path, "test-read", "", readers, ())
        return Classified(path, "none", "no build effect", (), ())
    if not repo.exists(path):
        return Classified(path, "global", "deleted", (), ("repl", "tui"))
    smokes = ()
    if path in SMOKE_TRIGGER_FILES:
        smokes = ("repl", "tui")
    elif path.startswith("src/tui/"):
        smokes = ("tui",)
    elif path == "src/repl.zig" or path.startswith("src/repl/"):
        smokes = ("repl",)
    if path in BARRELS:
        return Classified(path, "barrel", BARRELS[path], (path,), smokes)
    if path.startswith("src/") and path.endswith(".zig"):
        return Classified(path, "source", "", (path,), smokes)
    if path in repo.embedders:
        return Classified(path, "embedded", "", tuple(sorted(repo.embedders[path])), smokes)
    if path in repo.data_imports:
        name = repo.data_imports[path]
        return Classified(path, "data", name, tuple(sorted(repo.name_importers.get(name, ()))), smokes)
    if path.startswith("data/logos/"):
        return Classified(path, "data", "logos_zon", tuple(sorted(repo.name_importers.get("logos_zon", ()))), smokes)
    return Classified(path, "global", "unmapped", (), ("repl", "tui"))


def distances(classified, importers):
    """The files in scope and their distance: 0 for every seed, 1 for a file
    importing a Source seed's path directly. There is no further hop, and
    `importers` holds neither barrels nor `@import("game")` edges."""
    dist = {}
    for c in classified:
        for s in c.seeds:
            dist[s] = 0
    for c in classified:
        if c.kind == "source":
            for s in c.seeds:
                for g in importers.get(s, ()):
                    dist.setdefault(g, 1)
    return dist


def required_roots(classified):
    """Roots built even with no selected test: both for a Global change, a
    barrel's own root for a changed barrel or a barrel seed, so their
    anonymous and discovery tests run."""
    roots = set()
    for c in classified:
        if c.kind == "global":
            roots.update(ROOTS)
        roots.update(BARRELS[s] for s in c.seeds if s in BARRELS)
    return roots


Plan = collections.namedtuple("Plan", "classified build smokes is_global selected filters expected matched")


def plan_run(changed, repo, costs):
    """Classify the change and select the scope; pure, so a dry run and a
    real run on the same tree select byte-identical scopes."""
    classified = [classify(p, repo) for p in sorted(set(changed))]
    build = any(c.seeds or c.smokes or c.kind == "data" for c in classified)
    if build:
        gaps = repo.discovery_gaps()
        if gaps:
            raise GateError("test-bearing files a filtered build would not discover; export them from src/root.zig "
                            "or list them in their root's discovery test: " + ", ".join(gaps))
    smokes = tuple(sorted({s for c in classified for s in c.smokes}))
    is_global = any(c.kind == "global" for c in classified)
    dist = distances(classified, repo.importers)
    candidates = [t for path in dist for t in repo.tests_by_file.get(path, ())
                  if not t.name.startswith(DATA_TEST_PREFIX)]
    selected = sorted(candidates, key=lambda t: (dist[t.path], CLASS_ORDER[costs.get(t.qname)], t.path, t.line))
    selected = [(dist[t.path], t) for t in selected]
    filters = scope_filters([t for _, t in selected], repo, required_roots(classified))
    expected, matched = expected_counts(filters, repo)
    outside = sorted(t.qname for hits in matched.values() for t in hits
                     if t.path not in dist and not is_discovery(t))
    if outside:
        raise GateError("the scope's filters also match tests of files outside the scope: " + ", ".join(outside))
    return Plan(classified, build, smokes, is_global, selected, filters, expected, matched)


def scope_filters(selected, repo, roots_needed=()):
    """One namespace filter per file whose named tests are all selected;
    otherwise (a file holding `data: ` tests) one filter per selected test.
    Only files in scope get a filter. Every root with a filter, and every
    root in `roots_needed`, also gets its discovery test's name; any other
    root gets no filter, so no test artifact."""
    by_file = collections.defaultdict(list)
    for t in selected:
        by_file[t.path].append(t)
    filters = []
    for path in sorted(by_file):
        chosen = sorted(by_file[path], key=lambda t: t.line)
        if len(chosen) == len(repo.tests_by_file[path]):
            filters.append((root_of(path), f"{namespace(path)}.test."))
        else:
            filters.extend((t.root, t.qname) for t in chosen)
    for root in ROOTS:
        if root in roots_needed or any(r == root for r, _ in filters):
            filters.append((root, DISCOVERY_TEST[root]))
    return filters


def expected_counts(filters, repo):
    """Tests each scoped run step must report: every named test of the root
    whose qualified name contains one of the root's filters, plus the root's
    anonymous test, which runs under any filter. A root with no filters has
    no run step."""
    expected, matched = {}, {}
    for root in ROOTS:
        fs = [f for r, f in filters if r == root]
        if not fs:
            continue
        hits = [t for t in repo.tests if t.root == root and any(f in t.qname for f in fs)]
        matched[root] = hits
        expected[root] = len(hits) + repo.anonymous[root]
    return expected, matched


# --- Build summary --------------------------------------------------------

def parse_summary(output, step_names):
    """Test counts per scoped run step from `zig build --summary all` output:
    {root: total}. A step line without a parsable count is a GateError."""
    # Only the tree after the last `Build Summary:` line counts: a step that
    # writes to stderr is announced above that output by a bare
    # `+- run test <step> ...` header carrying no count.
    starts = [i for i, ln in enumerate(output.splitlines()) if ln.startswith("Build Summary:")]
    if not starts:
        raise GateError("build summary: no `Build Summary:` line in the build output")
    summary = output.splitlines()[starts[-1]:]
    counts = {}
    for root, step in step_names.items():
        # A step line reads `+- run test scoped-game 51 pass, 6 timeout (57
        # total) 2s MaxRSS:18M`; a failing build prints it once more above
        # its error report, so identical repeats are one line.
        lines = {ln.strip() for ln in summary if re.search(rf"\brun test {re.escape(step)}\b", ln)}
        if not lines:
            continue
        if len(lines) != 1:
            raise GateError(f"build summary: {len(lines)} different lines for step 'run test {step}', expected 1")
        line = lines.pop()
        m = re.search(r"\((\d+) total\)", line)
        if m is None:
            raise GateError(f"build summary: no test count on step line: {line}")
        counts[root] = int(m.group(1))
    return counts


def check_counts(expected, reported):
    for root in ROOTS:
        want, got = expected.get(root), reported.get(root)
        if want != got:
            raise GateError(
                f"count check: {root} tests expected {want if want is not None else 'no run step'}, "
                f"build summary reports {got if got is not None else 'no run step'}")


# --- Processes and output -------------------------------------------------

def run_commands(cmds, stream):
    """Run commands concurrently from the repository root; return
    [(exit code, combined output)] in order. With `stream`, output is echoed
    as it arrives."""
    results = [None] * len(cmds)
    lock = threading.Lock()

    def one(i, cmd):
        try:
            p = subprocess.Popen(cmd, cwd=REPO, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                 text=True, errors="replace")
        except OSError as e:
            results[i] = (127, f"{cmd[0]}: {e}\n")
            return
        chunks = []
        for line in p.stdout:
            chunks.append(line)
            if stream:
                with lock:
                    sys.stdout.write(line)
                    sys.stdout.flush()
        results[i] = (p.wait(), "".join(chunks))

    threads = [threading.Thread(target=one, args=(i, c)) for i, c in enumerate(cmds)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    return results


def git_lines(args, runner):
    [(code, out)] = runner([["git", *args]], False)
    if code != 0:
        raise GateError(f"git {' '.join(args)} failed:\n{out}")
    return out


def changed_paths(runner):
    base = git_lines(["merge-base", "HEAD", "main"], runner).strip()
    diff = git_lines(["diff", "--name-only", "--no-renames", "-z", base], runner)
    untracked = git_lines(["ls-files", "--others", "--exclude-standard", "-z"], runner)
    paths = {p for p in (diff + untracked).split("\0") if p}
    return base, sorted(paths)


def load_costs(root):
    costs = {}
    path = os.path.join(root, COSTS_PATH)
    if not os.path.exists(path):
        return costs
    with open(path, encoding="utf-8") as f:
        for line_no, line in enumerate(f, 1):
            line = line.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) != 3 or parts[0] not in ROOTS or parts[1] not in ("50", "250", "1000", "slow"):
                raise GateError(f"{COSTS_PATH}:{line_no}: expected <root>\\t<50|250|1000|slow>\\t<qualified name>")
            costs[parts[2]] = parts[1]
    return costs


def print_plan(plan, repo, costs, out):
    for c in plan.classified:
        detail = f" ({c.detail})" if c.detail else ""
        seeds = f" seeds: {', '.join(c.seeds)}" if c.seeds else ""
        smokes = f" smokes: {', '.join(c.smokes)}" if c.smokes else ""
        print(f"  {c.kind}{detail}: {c.path}{seeds}{smokes}", file=out)
    print("every commit: zig fmt --check build.zig src and ./docs/verify-contract.sh", file=out)
    print("code build: " + ("install client and run data tests for inputs or smokes above"
                            if plan.build else "no build inputs, readers or smokes"), file=out)
    print(f"smokes: {', '.join(plan.smokes) if plan.smokes else 'none'}", file=out)
    scope = "the seed files' tests and, for a source seed, its direct importers' (barrels excluded)"
    if plan.is_global:
        scope += " plus discovery and anonymous tests in both roots"
        reasons = ", ".join(f"{c.path} ({c.detail})" for c in plan.classified if c.kind == "global")
        print(f"full local gate: assess {reasons}. Required if suite-wide risk cannot be bounded.", file=out)
    else:
        print("full local gate: not triggered by paths (no build-wide change or deleted or unmapped game input).",
              file=out)
    if not plan.selected:
        print("No named tests selected. Verify coverage separately before acceptance.", file=out)
    print("Review indirect effects and coverage gaps. Requests, releases and unbounded suite-wide risk "
          "require the full local gate.", file=out)
    print(f"scope: {scope}", file=out)
    artifacts = [r for r in ROOTS if any(fr == r for fr, _ in plan.filters)]
    print("test artifacts: " + (", ".join(SCOPED_STEP[r] for r in artifacts) or "none")
          + ("; not built: " + ", ".join(SCOPED_STEP[r] for r in ROOTS if r not in artifacts)
             if len(artifacts) < len(ROOTS) else ""), file=out)
    recorded = sum(t.qname in costs for t in repo.tests)
    print(f"cost table: {recorded} of {len(repo.tests)} named tests recorded", file=out)
    est_ms = 0
    slow = 0
    print(f"selected tests: {len(plan.selected)} (distance, class, file:line, name)", file=out)
    for d, t in plan.selected:
        cls = costs.get(t.qname)
        est_ms += CLASS_MS[cls]
        slow += cls == "slow"
        print(f"  {d} {cls or '-'} {t.path}:{t.line} {t.name}", file=out)
    discovery = [r for r in ROOTS if r in plan.matched]
    if discovery:
        print("discovery tests: " + ", ".join(f"{r} '{DISCOVERY_TEST[r]}'" for r in discovery), file=out)
    extra = sum(len(v) for v in plan.matched.values()) - len(plan.selected) - len(discovery)
    if extra:
        print(f"filters also match {extra} further test(s); they run and are counted", file=out)
    bound = f"; {slow} slow test(s) counted at 1 s, so this is a lower bound" if slow else ""
    print(f"test estimate: {est_ms / 1000:.1f} s{bound}", file=out)
    print(f"scope file: {len(plan.filters)} filter(s); expected run-step counts: "
          + (", ".join(f"{r} {plan.expected[r]}" for r in ROOTS if r in plan.expected) or "none"), file=out)
    for root, flt in plan.filters:
        print(f"  {root}\t{flt}", file=out)


def check_gate_inputs(plan, repo_root, runner, out):
    for c in plan.classified:
        if c.kind == "config":
            path = os.path.join(repo_root, c.path)
            if not os.path.lexists(path):
                continue
            try:
                import tomllib
                with open(path, "rb") as f:
                    tomllib.load(f)
            except ImportError as e:
                raise GateError(f"{c.path}: parsing agent TOML requires Python 3.11+") from e
            except (OSError, ValueError) as e:
                raise GateError(f"{c.path}: {e}") from e
            print(f"parsed {c.path}. Verify settings against approval.", file=out)
        elif c.kind == "selector":
            [(code, output)] = runner([[sys.executable, SELECTOR, "--self-test"]], False)
            out.write(output)
            if code != 0:
                raise GateError(f"{SELECTOR} --self-test")


def gate(args, runner=run_commands, clock=time.monotonic, out=sys.stdout, repo_root=REPO):
    """One commit-gate run; returns the exit status."""
    start = clock()
    if args.dry_run:
        marker = "NOT GATE EVIDENCE (--dry-run)"
    elif args.changed is not None:
        marker = "SCENARIO RUN (--changed): not a default gate run"
    else:
        marker = None
    if marker:
        print(marker, file=out)
    tmp = None
    try:
        if args.changed is not None:
            base, changed = "(--changed)", sorted(set(args.changed))
        else:
            base, changed = changed_paths(runner)
        print(f"merge base: {base}", file=out)
        print(f"changed paths: {len(changed)}", file=out)
        repo = Repo.load(repo_root)
        costs = load_costs(repo_root)
        plan = plan_run(changed, repo, costs)
        print_plan(plan, repo, costs, out)
        out.flush()
        if args.dry_run:
            return 0

        def phase(name, t0):
            print(f"phase {name}: {clock() - t0:.1f} s", file=out)
            out.flush()

        t0 = clock()
        (fmt_code, fmt_out), (vc_code, vc_out) = runner(
            [["zig", "fmt", "--check", "build.zig", "src"], ["./docs/verify-contract.sh"]], False)
        out.write(fmt_out + vc_out)
        phase("fixed checks", t0)
        if fmt_code != 0:
            raise GateError("zig fmt --check build.zig src")
        if vc_code != 0:
            raise GateError("./docs/verify-contract.sh")

        check_gate_inputs(plan, repo_root, runner, out)
        if plan.build:
            tmp = tempfile.mkdtemp(prefix="scoped-gate-")
            scope_path = os.path.join(tmp, "scope.txt")
            with open(scope_path, "w", encoding="utf-8") as f:
                f.write("# docs/scoped-gate.py scope file\n")
                for root, flt in plan.filters:
                    f.write(f"{root}\t{flt}\n")
            t0 = clock()
            [(code, build_out)] = runner(
                [["zig", "build", "test-scoped", f"-Dtest-scope={scope_path}", "--summary", "all"]], True)
            phase("build and tests", t0)
            if code != 0:
                raise GateError("zig build test-scoped")
            check_counts(plan.expected, parse_summary(build_out, SCOPED_STEP))
            print("count check: " + (", ".join(f"{r} {plan.expected[r]}" for r in ROOTS if r in plan.expected)
                                     or "no scoped run step") + " (matches the build summary)", file=out)

        if plan.smokes:
            cmds = {
                "repl": ["bash", "docs/repl_smoke.sh", "zig-out/bin/game", os.path.join(tmp, "r.db")],
                "tui": [sys.executable, "docs/tui_smoke.py", "zig-out/bin/game", os.path.join(tmp, "x.db")],
            }
            t0 = clock()
            results = runner([cmds[s] for s in plan.smokes], False)
            for s, (code, smoke_out) in zip(plan.smokes, results):
                out.write(smoke_out)
                if code != 0:
                    phase("smokes", t0)
                    raise GateError(f"{s} smoke")
            phase("smokes", t0)

        elapsed = clock() - start
        if marker:
            print(marker, file=out)
        if elapsed > TARGET_S:
            print(f"SCOPED GATE OVER TARGET: {elapsed:.1f} s (target {TARGET_S} s; not a failure)", file=out)
        print(f"SCOPED GATE OK in {elapsed:.1f} s (target {TARGET_S} s)", file=out)
        return 0
    except GateError as e:
        print(f"SCOPED GATE FAILED: {e}", file=out)
        return 1
    finally:
        if tmp is not None:
            shutil.rmtree(tmp, ignore_errors=True)


# --- Cost measurement -----------------------------------------------------

def timed_out_names(output, qnames):
    """Qualified names of tests the output reports as stopped by
    --test-timeout."""
    hits = set()
    for line in output.splitlines():
        # `error: '<qualified name>' timed out after 49.061ms`; a name can
        # itself hold an apostrophe, so the match is anchored on the suffix.
        m = re.match(r"error: '(.*)' timed out after ", line)
        if m is not None and m.group(1) in qnames:
            hits.add(m.group(1))
    return hits


def measure(out=sys.stdout, runner=run_commands, repo_root=REPO):
    repo = Repo.load(repo_root)
    qnames = {t.qname for t in repo.tests}
    if len(qnames) != len(repo.tests):
        raise GateError("two tests share a qualified name; their costs cannot be told apart")
    over = {}
    for cls, timeout in MEASURE_TIMEOUTS:
        print(f"measuring: zig build test --summary all --test-timeout {timeout}", file=out)
        out.flush()
        [(code, output)] = runner([["zig", "build", "test", "--summary", "all", "--test-timeout", timeout]], False)
        over[cls] = timed_out_names(output, qnames)
        print(f"  exit {code}; {len(over[cls])} test(s) over {timeout}", file=out)
        # A test that fails rather than times out has no cost class.
        failed = [ln for ln in output.splitlines()
                  if ln.startswith("error: '") and not re.match(r"error: '.*' timed out after ", ln)]
        if failed or (code != 0 and not over[cls]):
            out.write(output)
            raise GateError(f"zig build test --test-timeout {timeout} failed other than by a test timeout")
    lines = []
    for t in repo.tests:
        if t.qname not in over["50"]:
            cls = "50"
        elif t.qname not in over["250"]:
            cls = "250"
        elif t.qname not in over["1000"]:
            cls = "1000"
        else:
            cls = "slow"
        lines.append(f"{t.root}\t{cls}\t{t.qname}")
    lines.sort()
    with open(os.path.join(repo_root, COSTS_PATH), "w", encoding="utf-8") as f:
        f.write("# Generated by `python3 docs/scoped-gate.py --measure`: each named test's cost class, the\n")
        f.write("# smallest `zig build test --summary all --test-timeout` (50ms, 250ms, 1s) it finished\n")
        f.write("# within, or slow. Lines: <root>\\t<50|250|1000|slow>\\t<qualified name>.\n")
        for line in lines:
            f.write(line + "\n")
    counts = collections.Counter(line.split("\t")[1] for line in lines)
    print(f"wrote {COSTS_PATH}: {len(lines)} tests; " + ", ".join(f"{c} {counts[c]}" for c in ("50", "250", "1000", "slow")),
          file=out)
    return 0


# --- Self-test ------------------------------------------------------------

def check_impact(check, root):
    """Exercise the default gate with a fixture worktree and recorded commands."""
    selector = "docs/scoped-gate.py"
    config = ".codex/config.toml"
    fixed = ["fmt", "./docs/verify-contract.sh"]
    both = ["docs/repl_smoke.sh", "docs/tui_smoke.py"]

    def run(paths, expected=None, fail=None, dry=False):
        calls = []

        def fake(cmds, stream):
            results = []
            for cmd in cmds:
                if cmd[0] == "git":
                    response = {"merge-base": "base\n", "diff": "\0".join(paths) + "\0", "ls-files": ""}
                    results.append((0, response[cmd[1]]))
                    continue
                name = cmd[1] if len(cmd) > 1 else cmd[0]
                calls.append(name)
                output = ""
                if name == "build":
                    output = "Build Summary:\n"
                    for artifact, count in (expected or {}).items():
                        output += f"+- run test scoped-{artifact} {count} pass ({count} total)\n"
                if name == selector:
                    check(cmd == [sys.executable, selector, "--self-test"], "selector runs only its self-test")
                results.append((1 if name == fail else 0, output))
            return results

        out = io.StringIO()
        status = gate(argparse.Namespace(dry_run=dry, changed=None), runner=fake, out=out, repo_root=root)
        return status, calls, out.getvalue()

    status, calls, report = run([selector], {"game": 2, "client": 2})
    check(status == 0 and calls == fixed + [selector], f"selector alone runs fixed checks and one self-test: {calls}")
    check("full local gate: not triggered" in report and "no build-wide change" in report
          and "Verify coverage separately" in report,
          "selector alone has a bounded decision")
    cases = [
        ([config], {}, [], "parse agent TOML"),
        (["TODO.md"], {}, [], "no build effect"),
        (["docs/tui.md"], {"client": 3}, ["build"], "src/tui/app.zig"),
        ([selector, config, "src/b.zig"], {"game": 5}, [selector, "build"], "c1"),
        (["src/tui/app.zig"], {"client": 4}, ["build", both[1]], "v1"),
        (["src/repl.zig"], {}, ["build", both[0]], "repl"),
        ([both[0]], {}, ["build", both[0]], "smoke script"),
        ([both[1]], {}, ["build", both[1]], "smoke script"),
        ([both[0], "src/tui/app.zig"], {"client": 4}, ["build", *both], "v1"),
    ]
    for paths, counts, extra, reason in cases:
        status, calls, report = run(paths, counts)
        check(status == 0 and calls == fixed + extra and reason in report,
              f"checks for {paths}: {calls}, expected {fixed + extra} and {reason}")
        if config in paths:
            check(f"parsed {config}" in report, f"agent settings parsed for {paths}")

    for path, counts in [("src/main.zig", {"client": 3}), ("src/sim/queries.zig", {"game": 3}),
                         ("src/sim/commands.zig", {}), ("src/sim/cli.zig", {})]:
        status, calls, report = run([path], counts)
        check(status == 0 and calls == fixed + ["build", *both] and "global" not in report,
              f"shared source triggers both smokes: {path}")
    for path, reason in [("build.zig", "build-wide"), ("data/music/x.ogg", "unmapped"), ("src/gone.zig", "deleted")]:
        status, calls, report = run([path], {"game": 2, "client": 2})
        check(status == 0 and calls == fixed + ["build", *both]
              and "full local gate: assess" in report and f"{path} ({reason})" in report,
              f"explicit full-gate assessment for {path}")
    for failure in (selector, "build", *both):
        status, calls, report = run([selector, *both], fail=failure)
        check(status == 1 and "SCOPED GATE FAILED" in report and failure in calls,
              f"failure propagates from {failure}")
    with open(os.path.join(root, config), "w", encoding="utf-8") as f:
        f.write("invalid =")
    status, calls, report = run([config])
    check(status == 1 and config in report and "SCOPED GATE FAILED" in report, "invalid agent TOML fails")
    status, calls, report = run([config, selector, *both], dry=True)
    check(status == 0 and not calls and "NOT GATE EVIDENCE" in report, "dry run executes no checks")


def self_test(out=sys.stdout):
    checks = 0

    def check(cond, what):
        nonlocal checks
        checks += 1
        if not cond:
            raise GateError(f"self-test: {what}")

    # Qualified names and roots.
    check(qualified_name("src/sim/rng.zig", "x y") == "sim.rng.test.x y", "qualified name of a game test")
    check(qualified_name("src/tui/keys.zig", "k") == "tui.keys.test.k", "qualified name of a client test")
    check(root_of("src/tui/screens/map.zig") == "client" and root_of("src/main.zig") == "client", "client root")
    check(root_of("src/sim/state.zig") == "game" and root_of("src/root.zig") == "game", "game root")

    # Test scanning fails closed.
    named, anon = scan_tests("src/a.zig", 'const x = 1;\ntest "one" {\n}\ntest {\n}\n')
    check([t.name for t in named] == ["one"] and anon == 1 and named[0].line == 2, "scan named and anonymous")
    for bad in ('test "a\\"b" {', "test foo {", 'test "x"{'):
        try:
            scan_tests("src/a.zig", bad + "\n}\n")
            check(False, f"unparsable test line accepted: {bad}")
        except GateError:
            check(True, "")

    # A fixture tree: d imports c imports b imports a; e is unrelated;
    # src/root.zig exports a and its discovery test imports the other game
    # files; app imports "game"; view imports app; src/main.zig's anonymous
    # test imports app, png and screen, its discovery test imports emblem and
    # view, and it holds one named test.
    game_discovery = (f'test "{DISCOVERY_TEST["game"]}" {{\n    _ = @import("b.zig");\n    _ = @import("c.zig");\n'
                      '    _ = @import("d/d.zig");\n    _ = @import("e.zig");\n    _ = @import("sim/queries.zig");\n'
                      '    _ = @import("domain/award.zig");\n}\n')
    texts = {
        "src/root.zig": 'pub const a = @import("a.zig");\ntest {\n}\n' + game_discovery,
        "src/a.zig": 'const t = @import("tuning_zon");\ntest "a1" {\n}\ntest "data: a" {\n}\n',
        "src/b.zig": 'const a = @import(\n    "a.zig",\n);\ntest "b1" {\n}\n',
        "src/c.zig": 'const b = @import("b.zig");\ntest "c1" {\n}\ntest "c2" {\n}\n',
        "src/d/d.zig": 'const c = @import("../c.zig");\ntest "d1" {\n}\n',
        "src/e.zig": 'const l = @import("logos_zon");\ntest "e1" {\n}\n',
        "src/sim/queries.zig": 'test "q1" {\n}\n',
        "src/domain/award.zig": 'test "data: w" {\n}\n',
        "src/main.zig": ('test {\n    _ = @import("tui/app.zig");\n    _ = @import("tui/png.zig");\n'
                         '    _ = @import("tui/screen.zig");\n}\n'
                         f'test "{DISCOVERY_TEST["client"]}" {{\n    _ = @import("tui/emblem.zig");\n'
                         '    _ = @import("tui/view.zig");\n}\n'
                         'test "m1" {\n}\n'
                         'const game = @import("game");\n'),
        "src/tui/app.zig": 'const game = @import("game");\nconst doc = "docs/tui.md";\ntest "t1" {\n}\n',
        "src/tui/view.zig": 'const app = @import("app.zig");\ntest "v1" {\n}\n',
        "src/tui/png.zig": 'test "p" {\n    _ = @embedFile("testdata/rgb4x3.png");\n}\n',
        "src/tui/screen.zig": 'test "s" {\n    _ = @embedFile("testdata/rgb4x3.png");\n}\n',
        "src/tui/emblem.zig": 'test "m" {\n    _ = @embedFile("testdata/rgb4x3.png");\n}\n',
    }
    build_zig = '.{ .import_name = "tuning_zon", .rel = "tables/tuning.zon" },\n'
    present = set(texts) | {"src/tui/testdata/rgb4x3.png", "data/tables/tuning.zon", "data/logos/a.png",
                            "data/music/x.ogg", "build.zig", "TODO.md", "docs/tui.md"}
    repo = Repo(texts, build_zig, lambda p: p in present)
    check(repo.anonymous == {"game": 1, "client": 1}, "anonymous tests per root")
    check(not any(is_discovery(t) for ts in repo.tests_by_file.values() for t in ts),
          "discovery tests are never candidates")
    check(sum(is_discovery(t) for t in repo.tests) == 2, "discovery tests are counted tests")

    # Discovery completeness fails closed.
    check(repo.discovery_gaps() == [], f"fixture discovery gaps: {repo.discovery_gaps()}")
    gap_texts = dict(texts)
    gap_texts["src/main.zig"] = texts["src/main.zig"].replace('    _ = @import("tui/emblem.zig");\n', "")
    gap_texts["src/root.zig"] = texts["src/root.zig"].replace("pub const a", "const a")
    gap_repo = Repo(gap_texts, build_zig, lambda p: p in present)
    check(gap_repo.discovery_gaps() == ["src/a.zig", "src/tui/emblem.zig"],
          f"an unlisted file and a non-pub export are gaps: {gap_repo.discovery_gaps()}")
    try:
        plan_run(["src/b.zig"], gap_repo, {})
        check(False, "a code build with a discovery gap passed")
    except GateError:
        check(True, "")
    check(not plan_run(["TODO.md"], gap_repo, {}).build, "a no-effect change needs no discovery")
    real_gaps = Repo.load(REPO).discovery_gaps()
    check(real_gaps == [], f"test-bearing files in this tree a filtered build would not discover: {real_gaps}")

    # The direct-importer rule: a barrel and `@import("game")` are never
    # importers, and there is no second hop.
    check("src/root.zig" not in repo.importers["src/a.zig"], "a barrel export is not an import edge")
    check("src/main.zig" not in repo.importers["src/tui/app.zig"], "a barrel test import is not an import edge")
    check("src/root.zig" not in repo.importers, "@import(\"game\") is not an import edge")
    dist = distances([classify("src/a.zig", repo)], repo.importers)
    check(dist == {"src/a.zig": 0, "src/b.zig": 1}, f"direct importers only: {dist}")
    dist = distances([classify("data/tables/tuning.zon", repo)], repo.importers)
    check(dist == {"src/a.zig": 0}, f"a data seed adds no importer hop: {dist}")

    with tempfile.TemporaryDirectory() as root:
        fixture = {**texts, "build.zig": build_zig, ".codex/config.toml": 'name = "fixture"',
                   "src/sim/cli.zig": "", "src/sim/commands.zig": "", "src/repl.zig": "", "data/music/x.ogg": ""}
        for path, content in fixture.items():
            full = os.path.join(root, path)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "w", encoding="utf-8") as f:
                f.write(content)
        check_impact(check, root)

    # Every classification row.
    def cls(path):
        return classify(path, repo)

    check(cls("TODO.md")[1:] == ("none", "no build effect", (), ()), "TODO.md has no build effect")
    check(cls(".github/workflows/ci.yml").kind == "none", "CI workflow has no build effect")
    check(cls("src/domain/award.zig")[1:] == ("source", "", ("src/domain/award.zig",), ()), "plain source")
    check(cls("src/sim/queries.zig").smokes == ("repl", "tui"), "queries.zig triggers smokes")
    check(cls("src/tui/app.zig")[1:] == ("source", "", ("src/tui/app.zig",), ("tui",)), "tui source")
    check(cls("data/tables/tuning.zon")[1:] == ("data", "tuning_zon", ("src/a.zig",), ()), "data table")
    check(cls("data/logos/a.png")[1:] == ("data", "logos_zon", ("src/e.zig",), ()), "logo")
    check(cls("src/tui/testdata/rgb4x3.png")[1:3] == (
        "embedded", "") and cls("src/tui/testdata/rgb4x3.png").seeds == (
        "src/tui/emblem.zig", "src/tui/png.zig", "src/tui/screen.zig"), "embedded file")
    check(cls("build.zig")[1:] == ("global", "build-wide", (), ("repl", "tui")), "build.zig is global")
    check(cls("build.zig.zon").kind == "global", "build.zig.zon is global")
    check(cls(COSTS_PATH).kind == "none", "the cost table has no build effect")
    check(cls("src/root.zig")[1:] == ("barrel", "game", ("src/root.zig",), ()), "src/root.zig is a barrel")
    check(cls("src/main.zig")[1:] == ("barrel", "client", ("src/main.zig",), ("repl", "tui")),
          "src/main.zig is a barrel and triggers smokes")
    check(cls("src/gone.zig")[1:3] == ("global", "deleted"), "deleted source is global")
    check(cls("data/music/x.ogg")[1:3] == ("global", "unmapped"), "unmapped data is global")
    check(cls("docs/tui_smoke.py")[1:] == ("smoke", "smoke script", (), ("tui",)), "tui smoke script")
    check(cls("docs/repl_smoke.sh").smokes == ("repl",), "repl smoke script")
    check(cls("docs/tui.md")[1:] == ("test-read", "", ("src/tui/app.zig",), ()), "a doc a test reads")

    # Plans: no-effect, source scope, test-read, smoke-only and build-wide.
    p = plan_run(["TODO.md"], repo, {})
    check(not p.build and not p.selected and not p.smokes and p.expected == {}, "no-effect plan")
    p = plan_run(["src/b.zig"], repo, {})
    check([(d, t.name) for d, t in p.selected] == [(0, "b1"), (1, "c1"), (1, "c2")],
          f"source scope: the file and its direct importer, not the two-hop d: {p.selected}")
    check(p.filters == [("game", "b.test."), ("game", "c.test."), ("game", DISCOVERY_TEST["game"])],
          f"a game-only scope emits no client filter: {p.filters}")
    check(p.expected == {"game": 5}, f"expected counts include the discovery and anonymous tests: {p.expected}")
    p = plan_run(["src/domain/award.zig"], repo, {})
    check(not p.selected and p.filters == [] and p.expected == {} and p.build and not p.smokes,
          "a file with only data: tests and no importer builds no test artifact")
    p = plan_run(["src/a.zig"], repo, {})
    check(p.filters == [("game", "a.test.a1"), ("game", "b.test."), ("game", DISCOVERY_TEST["game"])],
          f"a file with data: tests is filtered per test; root.zig and app (via game) are not importers: {p.filters}")
    check(all(not t.name.startswith("data: ") for _, t in p.selected), "data: tests are never selected")
    p = plan_run(["src/tui/app.zig"], repo, {})
    check([(d, t.name) for d, t in p.selected] == [(0, "t1"), (1, "v1")] and p.smokes == ("tui",)
          and "game" not in p.expected, f"a client file: its tests and its direct client importers': {p.selected}")
    p = plan_run(["data/tables/tuning.zon"], repo, {})
    check([t.name for _, t in p.selected] == ["a1"], "a data change runs its importers' own tests only")
    p = plan_run(["docs/tui.md"], repo, {})
    check(p.build and [t.name for _, t in p.selected] == ["t1"] and not p.smokes, "test-read plan")
    p = plan_run(["docs/tui_smoke.py"], repo, {})
    check(p.build and p.smokes == ("tui",) and not p.selected and p.filters == [], "smoke-only plan")
    discovery_only = [("game", DISCOVERY_TEST["game"]), ("client", DISCOVERY_TEST["client"])]
    for changed in (["build.zig"], ["src/gone.zig"]):
        p = plan_run(changed, repo, {})
        check(p.is_global and not p.selected and p.filters == discovery_only
              and p.expected == {"game": 2, "client": 2} and p.smokes == ("repl", "tui"),
              f"build-wide plan for {changed}: no named test, both discovery tests, smokes")
    p = plan_run(["src/root.zig"], repo, {})
    check(not p.selected and p.filters == [("game", DISCOVERY_TEST["game"])] and p.expected == {"game": 2}
          and not p.smokes, f"src/root.zig: game anonymous and discovery tests only: {p.filters}")
    p = plan_run(["src/main.zig"], repo, {})
    check([t.name for _, t in p.selected] == ["m1"]
          and p.filters == [("client", "main.test."), ("client", DISCOVERY_TEST["client"])]
          and p.expected == {"client": 3} and p.smokes == ("repl", "tui"),
          f"src/main.zig: its named tests, client anonymous and discovery tests, smokes: {p.filters}")
    p = plan_run(["build.zig", "src/b.zig"], repo, {})
    check([t.name for _, t in p.selected] == ["b1", "c1", "c2"] and p.expected == {"game": 5, "client": 2},
          "a build-wide change with a source change: the source scope plus both discovery tests")

    # A filter that would match a test outside the scope fails closed:
    # `b.test.` is a substring of `x.b.test.`.
    clash = dict(texts)
    clash["src/x/b.zig"] = 'test "xb" {\n}\n'
    clash["src/root.zig"] = texts["src/root.zig"].replace("{\n    _ = @import(\"b.zig\");",
                                                          "{\n    _ = @import(\"b.zig\");\n    _ = @import(\"x/b.zig\");")
    clash_repo = Repo(clash, build_zig, lambda p: p in present or p in clash)
    check(clash_repo.discovery_gaps() == [], f"clash fixture discovery: {clash_repo.discovery_gaps()}")
    try:
        plan_run(["src/b.zig"], clash_repo, {})
        check(False, "a filter matching a test outside the scope passed")
    except GateError:
        check(True, "")

    # Scope completeness: a slow test and estimates far past the target are
    # all selected.
    big = {f"src/z{i:03}.zig": 'const a = @import("a.zig");\ntest "slow one" {\n}\ntest "x" {\n}\n'
           for i in range(200)}
    big.update(texts)
    big["src/root.zig"] = "".join(f'pub const z{i:03} = @import("z{i:03}.zig");\n'
                                  for i in range(200)) + texts["src/root.zig"]
    big_repo = Repo(big, build_zig, lambda p: p in big)
    costs = {qualified_name(f"src/z{i:03}.zig", "slow one"): "slow" for i in range(200)}
    costs.update({qualified_name(f"src/z{i:03}.zig", "x"): "1000" for i in range(200)})
    p = plan_run(["src/a.zig"], big_repo, costs)
    names = [t.qname for _, t in p.selected]
    check(all(q in names for q in costs), "every slow and over-budget test is selected")
    order = [costs.get(t.qname) for d, t in p.selected if d == 1 and t.path.startswith("src/z")]
    check(order == sorted(order, key=lambda c: CLASS_ORDER[c]), "ordering by cost class within a distance")

    # Summary parsing and the count check.
    sample = ("Build Summary: 13/13 steps succeeded; 49/49 tests passed\n"
              "test-scoped success\n"
              "+- install success\n"
              "|  +- run test 35 pass (35 total) 40ms MaxRSS:10M\n"
              "+- run test scoped-game 6 pass, 1 skip (7 total) 8ms MaxRSS:6M\n"
              "|  +- compile test scoped-game Debug native success 1s MaxRSS:173M\n"
              "+- run test scoped-client 7 pass (7 total) 8ms MaxRSS:6M\n"
              "+- run test scoped-client 7 pass (7 total) 8ms MaxRSS:6M\n")
    counts = parse_summary(sample, SCOPED_STEP)
    check(counts == {"game": 7, "client": 7}, f"summary parse: {counts}")
    stderr_header = "test-scoped\n+- run test scoped-game w\n[default] (warn): sqlite exec: x\n"
    check(parse_summary(stderr_header + sample, SCOPED_STEP) == counts,
          "a step's stderr header above the summary is not a step line")
    try:
        parse_summary(stderr_header, SCOPED_STEP)
        check(False, "output with no Build Summary line parsed")
    except GateError:
        check(True, "")
    try:
        parse_summary(sample + "+- run test scoped-game 5 pass (5 total)\n", SCOPED_STEP)
        check(False, "two different lines for one step parsed")
    except GateError:
        check(True, "")
    timeouts = ("error: 'sim.posture.test.on the contract's world' timed out after 49.061ms\n"
                "error: 'sim.rivals.test.x' timed out after 49.1ms\n"
                "error: 'sim.rivals.test.y' failed\n")
    check(timed_out_names(timeouts, {"sim.posture.test.on the contract's world", "sim.rivals.test.x",
                                     "sim.rivals.test.y"}) == {"sim.posture.test.on the contract's world",
                                                               "sim.rivals.test.x"}, "timeout lines")
    check_counts({"game": 7, "client": 7}, counts)
    for want in ({"game": 6, "client": 7}, {"game": 7}):
        try:
            check_counts(want, counts)
            check(False, f"a count mismatch passed: {want}")
        except GateError:
            check(True, "")
    try:
        parse_summary("Build Summary: 1/1 steps succeeded\n+- run test scoped-game 6 pass\n", SCOPED_STEP)
        check(False, "a step line with no count parsed")
    except GateError:
        check(True, "")

    # An over-target run (injected clock) reports and passes.
    ticks = iter([0.0] + [100.0] * 20)
    fake = io.StringIO()
    ns = argparse.Namespace(dry_run=False, changed=["TODO.md"])
    status = gate(ns, runner=lambda cmds, stream: [(0, "") for _ in cmds], clock=lambda: next(ticks), out=fake)
    text = fake.getvalue()
    check(status == 0, "an over-target run exits 0")
    check("SCOPED GATE OVER TARGET: 100.0 s (target 90 s; not a failure)" in text, "over-target notice printed")
    check(text.rstrip().endswith("SCOPED GATE OK in 100.0 s (target 90 s)"), "OK line is last")
    # A failing fixed check fails the gate.
    fake = io.StringIO()
    status = gate(ns, runner=lambda cmds, stream: [(1, "bad\n") for _ in cmds], clock=lambda: 0.0, out=fake)
    check(status == 1 and "SCOPED GATE FAILED" in fake.getvalue(), "a failing fixed check fails the gate")

    print(f"SELF-TEST OK ({checks} checks)", file=out)
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog="python3 docs/scoped-gate.py",
        description=__doc__.split("\n\n")[0] + " See the module docstring for the full rules.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=__doc__.split("\n\n", 1)[1])
    parser.add_argument("--dry-run", action="store_true", help="print the classification and selection; run nothing")
    parser.add_argument("--changed", nargs="+", metavar="PATH", help="use these paths instead of the derived change set")
    parser.add_argument("--self-test", action="store_true", help="run this script's own checks")
    parser.add_argument("--measure", action="store_true", help=f"regenerate {COSTS_PATH}")
    args = parser.parse_args(argv)
    os.chdir(REPO)
    try:
        if args.self_test:
            return self_test()
        if args.measure:
            return measure()
    except GateError as e:
        print(f"FAILED: {e}")
        return 1
    return gate(args)


if __name__ == "__main__":
    sys.exit(main())
