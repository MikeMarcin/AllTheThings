#!/usr/bin/env python3
"""Opt-in integration checks against the installed pin; never downloads anything.

Run: python3 -I tools/local-checks/betterleaks_checks.py --deny-network
Deliberately outside SwiftPM, CMake, safety-check, and normal test discovery.
"""

import argparse
import errno
import importlib.util
import json
import os
from pathlib import Path
import secrets
import shutil
import string
import subprocess
import sys
import tempfile
import zipfile


ROOT = Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("local_scanner", ROOT / "tools/betterleaks.py")
scanner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(scanner)
PREFIX = []
VALUES = []
CHECKS = 0


def expect(condition, label):
    global CHECKS
    if not condition:
        raise RuntimeError(label)  # Never dump captured output or fixture values.
    CHECKS += 1


def token():
    value = "gh" + "p_" + "".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(36))
    VALUES.append(value.encode())
    return value


def invoke(args, cwd, env, expected=0, protected=False, data=None):
    result = subprocess.run(PREFIX + [str(arg) for arg in args], cwd=cwd, env=env,
                            input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if protected:
        expect(not any(value in result.stdout + result.stderr for value in VALUES),
               "A planted value escaped into output")
    expect(result.returncode == expected,
           "Unexpected exit for {}: expected {}, got {}".format(args[0], expected, result.returncode))
    return result


class Repo:
    def __init__(self, base, name):
        self.path = base / name
        self.path.mkdir()
        self.env = {"PATH": os.environ["PATH"], "HOME": str(base / "home"),
                    "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
                    "GIT_AUTHOR_NAME": "Local checks", "GIT_AUTHOR_EMAIL": "checks@example.invalid",
                    "GIT_COMMITTER_NAME": "Local checks", "GIT_COMMITTER_EMAIL": "checks@example.invalid"}
        self.git("init", "--template=", "-b", "main")
        for name in ("betterleaks.py", "betterleaks.sh", "betterleaks.toml"):
            path = self.path / "tools" / name
            path.parent.mkdir(exist_ok=True)
            shutil.copy2(ROOT / "tools" / name, path)
        self.binary = self.path / scanner.BINARY.relative_to(ROOT)
        self.binary.parent.mkdir(parents=True)
        shutil.copy2(scanner.BINARY, self.binary)
        self.write(".gitignore", ".cache/\n")

    def write(self, name, contents):
        path = self.path / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(contents)

    def git(self, *args, expected=0, protected=False, env=None):
        return invoke(["git", *args], self.path, env or self.env, expected, protected)

    def scan(self, command, expected=0, env=None):
        return invoke([self.path / "tools/betterleaks.sh", command], self.path,
                      env or self.env, expected, protected=True)

    def commit(self, message="Local fixture", *args, expected=0):
        return self.git("commit", "-m", message, *args, expected=expected, protected=True)

    def seed(self):
        self.write("Sources/sample.swift", "let message = \"hello\"\n")
        self.write("Tests/sample.swift", "// a clean test\n")
        self.write("docs/sample.md", "Clean documentation.\n")
        self.git("add", ".")
        self.commit()


def clean_and_index(base):
    repo = Repo(base, "index with spaces")
    repo.scan("staged")  # Unborn and empty.
    repo.scan("history")
    repo.seed()
    repo.scan("setup")  # Idempotent setup must not use the network.
    repo.scan("working")
    repo.scan("history")
    repo.write(".git/hooks/pre-push", "preserve this unrelated hook\n")
    repo.scan("install-hook")
    installed = (repo.path / ".git/hooks/pre-commit").read_bytes()
    repo.scan("install-hook")
    expect((repo.path / ".git/hooks/pre-commit").read_bytes() == installed, "Hook install is not idempotent")
    expect((repo.path / ".git/hooks/pre-push").read_text() == "preserve this unrelated hook\n", "Another hook changed")

    value = token()
    dirty = 'let token = "' + value + '"\n'
    clean = 'let message = "updated"\n'
    repo.write("Sources/sample.swift", dirty)
    repo.scan("working", 1)
    repo.scan("staged")
    repo.commit("Empty commit with unstaged secret", "--allow-empty")

    repo.git("add", "Sources/sample.swift")
    repo.write("Sources/sample.swift", clean)
    result = repo.scan("staged", 1)
    expect(b'Sources/sample.swift' in result.stdout and b'github-pat' in result.stdout, "Finding lost its location/rule")
    repo.scan("working")
    before = repo.git("rev-parse", "HEAD").stdout
    repo.commit("Reject staged secret", expected=1)
    expect(repo.git("rev-parse", "HEAD").stdout == before, "Rejected commit advanced HEAD")
    expect(value.encode() in repo.git("show", ":Sources/sample.swift").stdout, "Scan changed the active index")
    repo.commit("Commit clean working file with temporary index", "-a")
    expect(repo.git("show", "HEAD:Sources/sample.swift").stdout == clean.encode(), "commit -a did not use its temporary index")

    repo.write("Sources/sample.swift", dirty)
    before = repo.git("rev-parse", "HEAD").stdout
    repo.commit("Reject commit -a secret", "-a", expected=1)
    expect(repo.git("rev-parse", "HEAD").stdout == before, "Rejected commit -a advanced HEAD")
    expect(repo.git("show", ":Sources/sample.swift").stdout == clean.encode(), "Failed commit -a changed the index")
    repo.write("Sources/sample.swift", clean + "// staged update\n")
    repo.git("add", "Sources/sample.swift")
    repo.write("Sources/sample.swift", dirty)
    repo.commit("Commit only the clean staged portion")
    expect(value.encode() not in repo.git("show", "HEAD:Sources/sample.swift").stdout, "Unstaged secret was committed")
    repo.git("restore", "Sources/sample.swift")

    for name in ("docs/tab\tname.md", "docs/line\nname.md", "docs/naïve.md"):
        repo.write(name, dirty)
    repo.git("add", "docs")
    output = repo.scan("staged", 1).stdout
    expect(output.count(b"github-pat") == 3, "Unusual tracked paths were missed")
    repo.git("reset", "--hard", "HEAD")
    repo.git("rm", "Sources/sample.swift")
    repo.scan("staged")
    repo.commit("Delete a tracked file")
    repo.scan("remove-hook")
    repo.scan("remove-hook")
    print("PASS: clean inputs, real commits, partial staging, commit -a, deletions, unusual paths", flush=True)


def failures_and_hooks(base):
    repo = Repo(base, "failures")
    repo.seed()
    repo.scan("install-hook")
    saved = repo.binary.with_name("saved")
    repo.binary.rename(saved)
    for command in ("working", "staged", "history", "install-hook"):
        result = repo.scan(command, 2)
        expect(b"setup" in result.stderr, "Missing binary has no recovery instructions")
    repo.commit("Missing scanner blocks empty commit", "--allow-empty", expected=1)
    saved.rename(repo.binary)
    original = repo.binary.read_bytes()
    repo.binary.write_bytes(b"an incompatible binary, never executed")
    for command in ("staged", "setup"):
        repo.scan(command, 2)
    expect(repo.binary.read_bytes() != original, "Setup overwrote a conflicting binary")
    repo.binary.write_bytes(original)
    repo.scan("staged")
    repo.binary.rename(saved)
    repo.binary.symlink_to(saved)
    repo.scan("staged", 2)
    repo.scan("setup", 2)
    repo.binary.unlink()
    saved.rename(repo.binary)

    command_dir = base / "limited-path"
    command_dir.mkdir()
    env = dict(repo.env, PATH=str(command_dir))
    result = repo.scan("staged", 2, env)
    expect(b"Python" in result.stderr, "Missing Python is not explained")
    (command_dir / "python3").symlink_to(sys.executable)
    (command_dir / "dirname").symlink_to(shutil.which("dirname"))
    result = repo.scan("staged", 2, env)
    expect(b"Git is missing" in result.stderr, "Missing Git is not explained")

    repo.scan("remove-hook")
    hook = repo.path / ".git/hooks/pre-commit"
    hook.write_text("#!/bin/sh\n# existing hook\n")  # Even inactive hooks must survive.
    for command in ("install-hook", "remove-hook"):
        repo.scan(command, 2)
    expect(hook.read_text() == "#!/bin/sh\n# existing hook\n", "Existing hook was replaced")
    hook.unlink()
    outside = base / "external-hook"
    outside.write_text("do not change\n")
    hook.symlink_to(outside)
    repo.scan("install-hook", 2)
    repo.scan("remove-hook", 2)
    expect(outside.read_text() == "do not change\n", "Symlink target was changed")
    hook.unlink()

    hooks = hook.parent
    saved_hooks = hooks.with_name("saved-hooks")
    hooks.rename(saved_hooks)
    hooks.symlink_to(saved_hooks, target_is_directory=True)
    repo.scan("install-hook", 2)
    repo.scan("remove-hook", 2)
    hooks.unlink()
    saved_hooks.rename(hooks)

    for custom in ("custom hooks", str(base / "shared hooks"), ""):
        repo.git("config", "core.hooksPath", custom)
        config = (repo.path / ".git/config").read_bytes()
        repo.scan("install-hook", 2)
        repo.scan("remove-hook", 2)
        expect((repo.path / ".git/config").read_bytes() == config, "Custom hook setting changed")
        expect(not hook.exists(), "Custom hook setting was bypassed")
    repo.git("config", "--unset", "core.hooksPath")
    global_config = base / "global.gitconfig"
    global_config.write_text('[core]\n hooksPath = /shared/custom/hooks\n')
    repo.scan("install-hook", 2, dict(repo.env, GIT_CONFIG_GLOBAL=str(global_config)))
    expect(global_config.read_text() == '[core]\n hooksPath = /shared/custom/hooks\n', "Global config changed")
    repo.scan("install-hook", 2, dict(repo.env, GIT_CONFIG_COUNT="1",
                                    GIT_CONFIG_KEY_0="core.hooksPath", GIT_CONFIG_VALUE_0="injected"))

    repo.scan("install-hook")
    wrapper = repo.path / "tools/betterleaks.sh"
    wrapper.rename(wrapper.with_suffix(".saved"))
    repo.commit("Missing wrapper blocks commit", "--allow-empty", expected=1)
    wrapper.with_suffix(".saved").rename(wrapper)
    repo.scan("remove-hook")
    # Fail closed on missing local objects, even for a promisor repository.
    repo.write("Sources/missing.swift", "unique missing blob\n")
    repo.git("add", "Sources/missing.swift")
    oid = repo.git("rev-parse", ":Sources/missing.swift").stdout.strip().decode()
    repo.git("config", "remote.origin.url", "https://127.0.0.1:9/no-fetch")
    repo.git("config", "remote.origin.promisor", "true")
    (repo.path / ".git/objects" / oid[:2] / oid[2:]).unlink()
    repo.scan("staged", 2)
    print("PASS: missing/incompatible dependencies, no-clobber installs, hook conflicts, custom paths, missing objects", flush=True)


def suppression_and_history(base):
    repo = Repo(base, "suppression")
    repo.seed()
    repo.git("config", "remote.origin.url", "https://127.0.0.1:9/no-fetch")
    repo.git("config", "diff.hidden.textconv", "touch SHOULD_NOT_RUN")
    repo.git("config", "diff.external", "touch SHOULD_NOT_RUN")
    repo.write(".gitattributes", "* -diff\n*.swift diff=hidden\n")
    repo.write(".git/info/attributes", "* -diff\n")
    repo.write(".gitignore", ".cache/\n*.swift\nnode_modules/\n")
    repo.write(".betterleaks.toml", 'prefilter = "true"\n[extend]\nuseDefault = true\n')
    repo.write(".gitleaks.toml", 'prefilter = "true"\n[extend]\nuseDefault = true\n')
    names = ("Sources/sample.swift", "Tests/sample.swift", "docs/sample.md", "node_modules/sample.swift", "nested/gitleaks.toml")
    for i, name in enumerate(names):
        comment = "gitleaks:allow" if i % 2 else "betterleaks:allow"
        repo.write(name, 'token = "' + token() + '" # ' + comment + '\n')
    ignores = "".join(name + ":github-pat:1\n" for name in names)
    repo.write(".betterleaksignore", ignores)
    repo.write(".gitleaksignore", ignores)
    repo.git("add", "-f", "--", *names, ".gitattributes", ".gitignore", ".betterleaks.toml", ".gitleaks.toml",
             ".betterleaksignore", ".gitleaksignore")
    hostile = dict(repo.env, BETTERLEAKS_CONFIG=str(repo.path / ".betterleaks.toml"),
                   GITLEAKS_CONFIG=str(repo.path / ".gitleaks.toml"),
                   BETTERLEAKS_CONFIG_TOML='prefilter = "true"', GITLEAKS_CONFIG_TOML='prefilter = "true"',
                   BETTERLEAKS_VALIDATION="true", GITLEAKS_ENABLE_RULE="none",
                   BETTERLEAKS_CONFIDENCE="high", BETTERLEAKS_IGNORE_PATH=str(repo.path),
                   GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="core.fsmonitor",
                   GIT_CONFIG_VALUE_0="touch SHOULD_NOT_RUN")
    for command in ("staged", "working"):
        output = repo.scan(command, 1, hostile).stdout
        expect(all(name.encode() in output for name in names), "Suppression hid source/test/doc/config/vendor coverage")
    # Deliberately commit fake values only in this disposable repository.
    repo.commit("Synthetic history fixture\n\n" + token())
    commit = repo.git("rev-parse", "HEAD").stdout.strip().decode()
    repo.git("tag", "fixture-tag")
    repo.git("update-ref", "refs/remotes/local-fixture/branch", commit)
    ignores += "".join(commit + ":" + name + ":github-pat:1\n" for name in names)
    repo.write(".betterleaksignore", ignores)
    repo.write(".gitleaksignore", ignores)
    output = repo.scan("history", 1, hostile).stdout
    expect(all(name.encode() in output for name in names), "History suppression hid findings")
    expect(commit.encode() in output, "History finding lost its commit")
    expect(not (repo.path / "SHOULD_NOT_RUN").exists(), "A Git diff/fsmonitor helper ran")
    # Make the contaminated commit reachable only from non-current refs.
    repo.git("reset", "--hard", "HEAD~1")
    repo.scan("working")
    repo.scan("history", 1)
    repo.git("tag", "-d", "fixture-tag")
    repo.git("update-ref", "-d", "refs/remotes/local-fixture/branch")
    repo.scan("history")  # Reflogs/unreachable objects intentionally excluded.
    repo.git("checkout", "--detach", commit)
    repo.scan("history", 1)  # Detached HEAD is included, even without refs.
    repo.git("checkout", "main")
    repo.write(".git/shallow", repo.git("rev-parse", "HEAD").stdout.decode())
    expect(b"shallow" in repo.scan("history").stdout, "Shallow coverage was not disclosed")
    print("PASS: ambient config, both ignore formats/allow comments, Git attributes/helpers, all refs and detached HEAD", flush=True)


def native_behavior(base):
    # Confirm the release's actual behavior, independently of wrapper assumptions.
    path = base / "native"
    path.mkdir()
    (path / "empty.ignore").write_text("")
    (path / "report.tmpl").write_text('{{ range . }}{{ dict "file" .File "fingerprint" .Fingerprint | toJSON }}\n{{ end }}')
    value = token()
    (path / "sample.swift").write_text('token = "' + value + '" # gitleaks:allow\n')
    env = scanner.environment()
    args = [scanner.BINARY, "dir", ".", "--config=" + str(scanner.POLICY), "--validation=false",
            "--redact=100", "--no-banner", "--no-color", "--log-level=error", "--exit-code=10",
            "--gitleaks-ignore-path=empty.ignore", "--report-format=template", "--report-template=report.tmpl", "--report-path=-"]
    invoke(args, path, env, protected=True)
    result = invoke(args + ["--ignore-gitleaks-allow"], path, env, 10, True)
    fingerprint = json.loads(result.stdout)["fingerprint"]
    (path / ".gitleaksignore").write_text(fingerprint + "\n")
    invoke(args + ["--ignore-gitleaks-allow"], path, env, protected=True)
    # --gitleaks-ignore-path alone does NOT disable target-local ignores in v1.10.1.
    print("PASS: native v1.10.1 allow-comment and target-ignore behavior verified", flush=True)


def unread_inputs(base):
    repo = Repo(base, "unread inputs")
    repo.seed()
    archive = repo.path / "docs/sample.zip"
    with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as package:
        package.writestr("inner.txt", 'token = "' + token() + '"\n')
    repo.git("add", ".")
    for command in ("staged", "working"):
        expect(b"docs/sample.zip" in repo.scan(command, 1).stdout, "Intact archive was not scanned")
    archive.write_bytes(archive.read_bytes()[:-30])
    repo.write("docs/found.md", 'token = "' + token() + '"\n')
    repo.git("add", ".")
    for command in ("staged", "working"):
        result = repo.scan(command, 2)
        expect(b"docs/sample.zip" in result.stderr, "Damaged archive was not identified")
        expect(b"docs/found.md" in result.stdout, "Incomplete scan withheld its findings")
    print("PASS: damaged archives make a scan incomplete, never clean", flush=True)


def deleted_archives(base):
    repo = Repo(base, "deleted archives")
    repo.seed()
    archive = repo.path / "docs/old.zip"
    for damaged in (False, True):
        with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as package:
            package.writestr("inner.txt", 'token = "' + token() + '"\n')
        if damaged:
            archive = archive.rename(archive.with_name("damaged.zip"))
            archive.write_bytes(archive.read_bytes()[:-30])
        repo.git("add", ".")
        repo.commit("Add archive")
        added = repo.git("rev-parse", "HEAD").stdout.strip()
        archive.unlink()
        repo.git("add", ".")
        repo.commit("Delete archive")
        result = repo.scan("history", 2 if damaged else 1)
        if damaged:
            expect(b"docs/damaged.zip" in result.stderr, "Damaged archive in history was not identified")
        else:
            expect(added in result.stdout, "The commit that added the archive was not reported")
        expect(b"docs/old.zip" in result.stdout, "Deleted archive was not scanned")
        expect(b"archives/" not in result.stdout + result.stderr, "Report shows a scratch path")
    print("PASS: history scans open archives that were later deleted", flush=True)


def merge_and_index_edges(base):
    repo = Repo(base, "merge and index edges")
    repo.scan("install-hook")
    repo.write("Sources/unborn.swift", 'token = "' + token() + '"\n')
    repo.git("add", ".")
    repo.commit("Block the first commit", expected=1)
    repo.git("rm", "--cached", "Sources/unborn.swift")
    (repo.path / "Sources/unborn.swift").unlink()
    repo.seed()
    repo.scan("remove-hook")

    repo.git("checkout", "-b", "side")
    repo.write("docs/side.md", "Side branch\n")
    repo.git("add", ".")
    repo.commit()
    repo.git("checkout", "main")
    repo.write("docs/main.md", "Main branch\n")
    repo.git("add", ".")
    repo.commit()
    repo.git("merge", "--no-ff", "--no-commit", "side")
    repo.write("Sources/merge.swift", 'token = "' + token() + '"\n')
    repo.git("add", ".")
    repo.commit("Synthetic secret introduced only by merge resolution")
    merge = repo.git("rev-parse", "HEAD").stdout.strip()
    output = repo.scan("history", 1).stdout
    expect(b"Sources/merge.swift" in output and merge in output, "Merge-only secret was missed")

    repo.git("mv", "Sources/merge.swift", "Sources/renamed.swift")
    expect(b"Sources/renamed.swift" in repo.scan("staged", 1).stdout, "A rename hid a full staged blob")
    repo.git("reset", "--hard", "HEAD")
    # A link's stored target text is scanned, never the external target file.
    outside = base / "external.swift"
    outside.write_text('token = "' + token() + '"\n')
    (repo.path / "Sources/link.swift").symlink_to(outside)
    repo.git("add", "Sources/link.swift")
    repo.scan("staged")
    (repo.path / "Sources/link.swift").unlink()
    (repo.path / "Sources/link.swift").symlink_to(token())
    repo.git("add", "Sources/link.swift")
    expect(b"Sources/link.swift" in repo.scan("staged", 1).stdout, "Symlink target text was not scanned")
    repo.git("reset", "--hard", "HEAD")

    oid = repo.git("rev-parse", "HEAD:Sources/sample.swift").stdout.strip().decode()
    data = ('100644 ' + oid + ' 1\tconflict.swift\n100644 ' + oid + ' 2\tconflict.swift\n').encode()
    invoke(["git", "update-index", "--index-info"], repo.path, repo.env, data=data)
    for command in ("staged", "working"):
        expect(b"unresolved merges" in repo.scan(command, 2).stderr, "Unmerged index did not fail clearly")
    repo.git("reset", "--hard", "HEAD")

    linked = base / "linked worktree"
    repo.git("worktree", "add", "-b", "linked", str(linked))
    # Tracked tooling is present; hook refusal happens before binary lookup.
    result = invoke([linked / "tools/betterleaks.sh", "install-hook"], linked, repo.env, 2, True)
    expect(b"Linked worktrees share hooks" in result.stderr, "Shared worktree hooks were not protected")
    print("PASS: unborn commits, merge-only history, renames, symlink text, unmerged index, linked-worktree hook protection", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--deny-network", action="store_true", help="Require macOS sandbox-exec network denial for every child")
    args = parser.parse_args()
    scanner.check_binary()
    if args.deny_network:
        expect(shutil.which("sandbox-exec") is not None, "sandbox-exec is required for --deny-network")
        PREFIX.extend([shutil.which("sandbox-exec"), "-p", "(version 1) (allow default) (deny network*)"])
        probe = "import socket,sys\ntry:\n socket.create_connection(('127.0.0.1',9),timeout=1)\nexcept OSError as e:\n sys.exit(0 if e.errno == " + str(errno.EPERM) + " else 1)\nsys.exit(1)"
        invoke([sys.executable, "-I", "-c", probe], ROOT, scanner.environment())
        print("Network denial verified (loopback connect returned EPERM).", flush=True)
    with tempfile.TemporaryDirectory(prefix="att-betterleaks-checks-") as temporary:
        base = Path(temporary)
        (base / "home").mkdir()
        native_behavior(base)
        clean_and_index(base)
        failures_and_hooks(base)
        suppression_and_history(base)
        unread_inputs(base)
        deleted_archives(base)
        merge_and_index_edges(base)
    print("PASS: {} assertions against BetterLeaks {} on {} {} (Python {}).".format(
        CHECKS, scanner.VERSION, scanner.platform.system(), scanner.platform.machine(), sys.version.split()[0]))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, OSError, scanner.Failure) as error:
        # Exceptions from filesystem operations may contain path/fixture text.
        message = str(error) if isinstance(error, (RuntimeError, scanner.Failure)) else "Local fixture operation failed"
        print("FAIL: " + message, file=sys.stderr)
        sys.exit(1)
