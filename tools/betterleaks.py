#!/usr/bin/env python3
"""Pinned, offline local secret scans. Run through betterleaks.sh (Python -I)."""

import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import platform
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import urllib.request


ROOT = Path(__file__).resolve().parent.parent
POLICY = ROOT / "tools/betterleaks.toml"
VERSION = "1.10.1"
# Official v1.10.1 checksums.txt and release-asset digest, checked 2026-12-25.
# This project targets Apple Silicon macOS; other platforms are not installed.
ARCHIVE = "betterleaks_1.10.1_darwin_arm64.tar.gz"
ARCHIVE_SHA256 = "ca91eb3b006f15478411f235b5e2712fb15cea74f6701ebadc2364efe0af1403"
BINARY_SHA256 = "13ac5109fa85a590c7ba6e7f130311e0c60a2bf582c3aac073176c93b46621a8"
CACHE = ROOT / ".cache/betterleaks" / VERSION / "darwin_arm64"
BINARY = CACHE / "betterleaks"
# File names the pinned scanner opens as archives. Matching a few more is harmless.
ARCHIVE_NAME = re.compile(rb"\.(?:7z|br|bz2|gz|lz|lz4|mz|rar|s2|sz|tar|tgz|xz|zip|zst|zz)(?:\.[^/]*)?$", re.I)
RECOVERY = "Run tools/betterleaks.sh setup. See docs/development/secret-scanning.md."

# Never request excerpts, values, commit messages, authors, or credential metadata.
# Even --redact=100 leaves unrelated text in BetterLeaks' normal JSON report.
REPORT = '''{{ range . }}{{ dict "file" .File "line" .StartLine "column" .StartColumn "rule" .RuleID "commit" .Commit | toJSON }}
{{ end }}'''
HOOK = b'''#!/bin/sh
# AllTheThings local BetterLeaks hook v1
set -eu
root=$(git rev-parse --show-toplevel) || exit 2
if [ ! -x "$root/tools/betterleaks.sh" ]; then
    echo 'BetterLeaks hook: restore tools/betterleaks.sh or remove the hook using the documented removal command.' >&2
    exit 2
fi
exec "$root/tools/betterleaks.sh" staged
'''


class Failure(Exception):
    """A safe diagnostic that contains no subprocess output or secret values."""


def require(condition, message):
    if not condition:
        raise Failure(message)


def environment(index=False):
    # No scanner variables, credentials, Git tracing, injected Git config, or
    # global/system config. Keep the index Git supplied to the pre-commit hook.
    env = {
        "PATH": os.environ.get("PATH", os.defpath),
        "LC_ALL": "C",
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_CONFIG_SYSTEM": os.devnull,
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_ATTR_NOSYSTEM": "1",
        "GIT_NO_REPLACE_OBJECTS": "1",
        "GIT_NO_LAZY_FETCH": "1",
        "GIT_ALLOW_PROTOCOL": "",
        "GIT_TERMINAL_PROMPT": "0",
        "GIT_OPTIONAL_LOCKS": "0",
        "GIT_CONFIG_COUNT": "3",
        "GIT_CONFIG_KEY_0": "protocol.allow",
        "GIT_CONFIG_VALUE_0": "never",
        "GIT_CONFIG_KEY_1": "core.fsmonitor",
        "GIT_CONFIG_VALUE_1": "false",
        "GIT_CONFIG_KEY_2": "core.attributesFile",
        "GIT_CONFIG_VALUE_2": os.devnull,
    }
    if index and "GIT_INDEX_FILE" in os.environ:
        env["GIT_INDEX_FILE"] = str(Path(os.environ["GIT_INDEX_FILE"]).absolute())
    return env


def run(args, *, cwd=ROOT, env=None, data=None):
    try:
        return subprocess.run(args, cwd=cwd, env=env, input=data,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError:
        raise Failure("Could not execute a required local dependency. " + RECOVERY) from None


def git(*args, cwd=ROOT, data=None, ambient=False, optional=False):
    require(shutil.which("git") is not None, "Git is missing from PATH. Install Git and retry.")
    result = run(["git", *args], cwd=cwd,
                 env=None if ambient else environment(index=True), data=data)
    if not optional:
        require(result.returncode == 0,
                "Git could not read the local repository/index/objects. Resolve conflicts, "
                "check object availability and permissions, then retry. No fetch was attempted.")
    return result


def check_repository():
    top = git("rev-parse", "--show-toplevel").stdout.rstrip(b"\n")
    require(Path(os.fsdecode(top)).resolve() == ROOT,
            "Run this tool from its own Git checkout; repository root does not match.")


def check_platform():
    require((platform.system(), platform.machine()) == ("Darwin", "arm64"),
            "This pin supports native Apple Silicon macOS only. Use an arm64 Python 3.9+.")


def check_cache_path():
    for path in [ROOT / ".cache", ROOT / ".cache/betterleaks", CACHE.parent, CACHE, BINARY]:
        require(not path.is_symlink(), "Refusing a symlink in the BetterLeaks cache. " + RECOVERY)


def check_binary(path=BINARY):
    check_platform()
    check_cache_path()
    require(path.is_file(), "Pinned BetterLeaks is missing. " + RECOVERY)
    require(hashlib.sha256(path.read_bytes()).hexdigest() == BINARY_SHA256,
            "BetterLeaks binary differs from the pin; refusing to run or replace it. "
            "Move the conflicting .cache/betterleaks directory aside, then " + RECOVERY)
    require(os.access(path, os.X_OK), "BetterLeaks is not executable. Restore its executable bit. " + RECOVERY)
    result = run([str(path), "version"], env=environment())
    require(result.returncode == 0 and result.stdout.strip() == VERSION.encode() and not result.stderr,
            "BetterLeaks is incompatible or cannot run on this Mac. " + RECOVERY)


def setup():
    check_platform()
    check_cache_path()
    require(git("check-ignore", "-q", "--", str(BINARY), optional=True).returncode == 0,
            "The repository-local BetterLeaks cache must be ignored before setup.")
    if BINARY.exists():
        check_binary()
        print("BetterLeaks " + VERSION + " is already installed and verified.")
        return
    CACHE.mkdir(parents=True, exist_ok=True)
    url = "https://github.com/betterleaks/betterleaks/releases/download/v" + VERSION + "/" + ARCHIVE
    print("Downloading pinned BetterLeaks " + VERSION + " for Apple Silicon macOS.", flush=True)
    try:
        with urllib.request.urlopen(url, timeout=60) as response:
            archive = response.read(100_000_001)
    except Exception:
        raise Failure("Release download failed. Check network/TLS access and retry setup; nothing was installed.") from None
    require(hashlib.sha256(archive).hexdigest() == ARCHIVE_SHA256,
            "Release SHA-256 mismatch. Nothing was installed. Retry setup; do not bypass verification.")
    with tarfile.open(fileobj=io.BytesIO(archive), mode="r:gz") as bundle:
        member = bundle.getmember("betterleaks")
        require(member.isfile() and member.size < 100_000_000, "Unexpected release archive; nothing was installed.")
        payload = bundle.extractfile(member).read()
    require(hashlib.sha256(payload).hexdigest() == BINARY_SHA256,
            "Release executable SHA-256 mismatch. Nothing was installed.")
    with tempfile.TemporaryDirectory(prefix="install-", dir=CACHE) as directory:
        candidate = Path(directory) / "betterleaks"
        candidate.write_bytes(payload)
        candidate.chmod(0o755)
        check_binary(candidate)
        # Atomic, no-clobber publication; never overwrite a concurrent install.
        try:
            os.link(candidate, BINARY)
        except FileExistsError:
            check_binary()
    print("Installed verified BetterLeaks " + VERSION + " in .cache/betterleaks. No hook was changed.")


def hook_path():
    # Inspect the effective config, including global/inherited and -c settings,
    # but never change it or write into a custom/shared hooks directory.
    configured = git("config", "--get", "core.hooksPath", ambient=True, optional=True)
    require(configured.returncode == 1,
            "A custom core.hooksPath is configured (or cannot be inspected). It was preserved. "
            "Add tools/betterleaks.sh staged to your existing hook manager manually; see the documentation.")
    directory = Path(os.fsdecode(git("rev-parse", "--absolute-git-dir").stdout.rstrip(b"\n")))
    common = Path(os.fsdecode(git("rev-parse", "--git-common-dir").stdout.rstrip(b"\n")))
    if not common.is_absolute():
        common = ROOT / common
    require(directory.resolve() == common.resolve(),
            "Linked worktrees share hooks. Automatic hook changes are refused; use your hook manager manually.")
    hooks = directory / "hooks"
    require(not hooks.is_symlink(), "Refusing a symlinked hooks directory; existing hooks were preserved.")
    return hooks / "pre-commit"


def change_hook(install):
    path = hook_path()
    if install:
        check_binary()
    require(not path.is_symlink(), "Refusing to replace/remove a symlinked pre-commit hook.")
    if path.exists():
        require(path.is_file() and path.read_bytes() == HOOK,
                "Conflicting pre-commit hook; it was preserved. Integrate tools/betterleaks.sh staged manually.")
        if not install:
            path.unlink()
            print("Removed the AllTheThings BetterLeaks hook.")
            return
    elif install:
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("xb") as stream:
            stream.write(HOOK)
    else:
        print("No BetterLeaks hook is installed.")
        return
    path.chmod(0o755)
    print("AllTheThings BetterLeaks pre-commit hook is active.")


def index_entries():
    entries = {}
    for record in git("ls-files", "--stage", "-z").stdout.split(b"\0"):
        if not record:
            continue
        metadata, name = record.split(b"\t", 1)
        mode, oid, stage = metadata.split()
        require(stage == b"0", "The index has unresolved merges. Resolve them before scanning.")
        require(mode != b"160000", "Submodules need a separate scan in their own checkout; gitlinks are unsupported.")
        path = Path(os.fsdecode(name))
        require(not path.is_absolute() and ".." not in path.parts and ".git" not in path.parts,
                "Unsupported index path; refusing an incomplete scan.")
        entries[name] = oid
    return entries


def snapshot(mode, directory):
    entries = index_entries()
    if mode == "staged":
        names = git("diff", "--cached", "--name-only", "-z", "--diff-filter=ACMRT",
                    "--no-renames", "--no-ext-diff", "--no-textconv", "--ignore-submodules=none").stdout
        selected = [name for name in names.split(b"\0") if name]
    else:
        selected = list(entries)
    # Scan the parent of tree/: v1.10.1 discovers ignore files at the source root
    # even with an explicit ignore-path. The actual files remain scan inputs.
    target = directory / "input/tree"
    target.mkdir(parents=True)
    count = deleted = 0
    for name in selected:
        oid = entries[name]
        relative = Path(os.fsdecode(name))
        if mode == "staged":
            data = git("cat-file", "blob", oid.decode("ascii")).stdout
        else:
            source = ROOT / relative
            require(source.parent.resolve() == source.parent,
                    "A tracked file has a symlinked parent. Restore it before scanning.")
            try:
                info = source.lstat()
            except FileNotFoundError:
                deleted += 1
                continue
            if stat.S_ISLNK(info.st_mode):
                data = os.fsencode(os.readlink(source))
            else:
                require(stat.S_ISREG(info.st_mode), "A tracked path is not a regular file; cannot scan it safely.")
                data = source.read_bytes()
        destination = target / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(data)
        count += 1
    print("Scanning {} full {} files ({} working deletions omitted).".format(count, mode, deleted))
    return ["dir", "input"], "input/tree/"


def history_snapshot(directory):
    # A local, disposable bare view shares only object storage, not the source
    # config, hooks, ignore files, working tree, remotes, or replacement refs.
    target = directory / "history.git"
    object_format = git("rev-parse", "--show-object-format").stdout.strip().decode("ascii")
    require(object_format in ("sha1", "sha256"), "Unsupported Git object format.")
    git("init", "--bare", "--template=", "--object-format=" + object_format, str(target))
    objects = git("rev-parse", "--path-format=absolute", "--git-path", "objects").stdout.rstrip(b"\n")
    require(b"\n" not in objects and b'"' not in objects, "Unsupported Git object directory name.")
    (target / "objects/info/alternates").write_bytes(objects + b"\n")
    oids = set(git("for-each-ref", "--format=%(objectname)").stdout.splitlines())
    head = git("rev-parse", "--verify", "HEAD", optional=True)
    if head.returncode == 0:
        oids.add(head.stdout.strip())
    require(all(re.fullmatch(rb"[0-9a-f]{40}|[0-9a-f]{64}", oid) for oid in oids),
            "Unexpected local ref data; refusing an incomplete scan.")
    updates = b"".join(b"create refs/scan/" + str(i).encode() + b" " + oid + b"\n"
                       for i, oid in enumerate(sorted(oids)))
    git("update-ref", "--stdin", cwd=target, data=updates)
    if git("rev-parse", "--is-shallow-repository").stdout.strip() == b"true":
        shallow = git("rev-parse", "--path-format=absolute", "--git-path", "shallow").stdout.rstrip(b"\n")
        (target / "shallow").write_bytes(Path(os.fsdecode(shallow)).read_bytes())
        print("LIMIT: shallow repository; only locally available history can be scanned.")
    print("Scanning locally available history across all refs and HEAD; no remotes are contacted.")
    return ["git", "history.git", "--platform=none", "--git-workers=0",
            "--log-opts=--all --full-history --root -m --no-renames --text --no-ext-diff --no-textconv"], ""


def history_archives(directory):
    """Copy every archive-named file version out of history, once each.

    The history scan reads diffs as text, so it never opens an archive. Returns
    the commit that added each numbered copy.
    """
    view = directory / "history.git"
    listing = git("log", "--all", "--full-history", "--root", "-m", "--raw",
                  "--no-renames", "--no-abbrev", "-z", "--format=%H", cwd=view).stdout
    commits, commit, fields = {}, "", iter(listing.split(b"\0"))
    for field in fields:
        field = field.lstrip(b"\n")
        if field.startswith(b":"):
            _, file_mode, _, oid, _ = field.split()
            name = next(fields)
            if file_mode.startswith(b"100") and ARCHIVE_NAME.search(name):
                commits[oid, name] = commit  # Newest first, so the oldest commit stays.
        elif field:
            commit = field.decode("ascii")
    for number, (oid, name) in enumerate(commits):
        copy = directory / "archives" / str(number) / os.fsdecode(name)
        copy.parent.mkdir(parents=True)
        copy.write_bytes(git("cat-file", "blob", oid.decode("ascii"), cwd=view).stdout)
    return list(commits.values())


def unread_inputs(stderr):
    """Return inputs the scanner skipped; None marks one it did not name.

    The pinned scanner exits 0 after skipping an unreadable file or damaged
    archive. Its warnings are the only sign, apart from the findings summary.
    """
    unread = []
    for line in stderr.splitlines():
        if re.fullmatch(rb"\S+ WRN leaks found: \d+", line):
            continue
        if not re.match(rb"\S+ WRN ", line):
            raise Failure("BetterLeaks could not complete the scan (diagnostics withheld to protect secret values). "
                          "Check file/object readability and tools/betterleaks.toml; " + RECOVERY)
        match = re.search(rb' path=("(?:[^"\\]|\\.)*"|[^\s"]+)$', line)
        try:
            path = match[1].decode() if match else None
            unread.append(json.loads(path) if path and path.startswith('"') else path)
        except ValueError:
            unread.append(None)
    return unread


def scan(mode):
    check_binary()  # Also required for an empty index; never silently skip setup.
    require(POLICY.is_file(), "Missing tools/betterleaks.toml. Restore the repository policy and retry.")
    with tempfile.TemporaryDirectory(prefix="att-betterleaks-") as temporary:
        directory = Path(temporary)
        (directory / "report.tmpl").write_text(REPORT)
        (directory / "empty.ignore").write_text("")
        args, prefix = history_snapshot(directory) if mode == "history" else snapshot(mode, directory)
        passes, commits = [(args, prefix)], []
        if mode == "history":
            commits = history_archives(directory)
            if commits:
                print("Opening {} archive versions from history.".format(len(commits)))
                passes.append((["dir", "archives"], "archives/"))

        def original(name):
            _, number, path = name.split("/", 2)
            return path, commits[int(number)]

        findings, unread = [], []
        for args, base in passes:
            result = run([str(BINARY), *args, "--config=" + str(POLICY),
                          "--gitleaks-ignore-path=" + str(directory / "empty.ignore"),
                          "--ignore-gitleaks-allow", "--validation=false", "--confidence=low",
                          "--redact=100", "--no-banner", "--no-color", "--log-level=warn",
                          "--exit-code=10", "--max-target-megabytes=0",
                          "--max-decode-depth=5", "--max-archive-depth=8",
                          "--report-format=template", "--report-template=report.tmpl", "--report-path=-"],
                         cwd=directory, env=dict(environment(), TMPDIR=str(directory)))
            # No raw diagnostics or full reports reach the console or a disk report.
            require(result.returncode in (0, 10),
                    "BetterLeaks could not complete the scan (diagnostics withheld to protect secret values). "
                    "Check file/object readability and tools/betterleaks.toml; " + RECOVERY)
            skipped = unread_inputs(result.stderr)
            try:
                found = [json.loads(line) for line in result.stdout.splitlines() if line.strip()]
                for finding in found:
                    assert set(finding) == {"file", "line", "column", "rule", "commit"}
                    assert isinstance(finding["file"], str) and finding["file"].startswith(base)
                    assert isinstance(finding["line"], int) and isinstance(finding["column"], int)
                    assert re.fullmatch(r"[a-zA-Z0-9_.-]+", finding["rule"])
                    assert re.fullmatch(r"(?:[0-9a-f]{40}|[0-9a-f]{64})?", finding["commit"])
                assert bool(found) == (result.returncode == 10)
            except (ValueError, TypeError, AssertionError):
                raise Failure("Unexpected BetterLeaks report; no raw output was displayed. " + RECOVERY) from None
            if args == ["dir", "archives"]:
                for finding in found:
                    finding["file"], finding["commit"] = original(finding["file"])
                found = [finding for finding in found if finding not in findings]
                skipped = [name and original(name)[0] for name in skipped]
            findings += found
            unread += skipped
        for finding in sorted(findings, key=lambda f: (f["file"], f["line"], f["rule"], f["commit"])):
            name = finding["file"][len(prefix):]
            print("{}:{}:{}: {}{} [REDACTED]".format(
                json.dumps(name, ensure_ascii=True), finding["line"], finding["column"], finding["rule"],
                " commit=" + finding["commit"] if finding["commit"] else ""))
        print("BetterLeaks: {} finding(s).".format(len(findings)))
        if unread:
            names = sorted({json.dumps(name[len(prefix):] if name.startswith(prefix) else name)
                            for name in unread if name})
            raise Failure("The scanner could not read {} input(s); the scan is incomplete.{}".format(
                len(unread), " Paths: " + ", ".join(names[:20]) if names else ""))
        return 1 if findings else 0


def main():
    require(sys.version_info >= (3, 9), "Python 3.9+ is required. Install it and retry.")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["setup", "staged", "working", "history", "install-hook", "remove-hook"])
    args = parser.parse_args()
    os.umask(0o077)
    check_repository()
    if args.command == "setup":
        setup()
    elif args.command in ("install-hook", "remove-hook"):
        change_hook(args.command == "install-hook")
    else:
        return scan(args.command)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Failure as error:
        print("BetterLeaks: " + str(error), file=sys.stderr)
        sys.exit(2)
    except (OSError, ValueError, tarfile.TarError):
        print("BetterLeaks: local file/archive operation failed; check permissions and restore conflicting files. "
              + RECOVERY, file=sys.stderr)
        sys.exit(2)
    except KeyboardInterrupt:
        print("BetterLeaks: scan interrupted; no success was recorded.", file=sys.stderr)
        sys.exit(2)
