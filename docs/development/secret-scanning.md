# Local secret scanning

BetterLeaks is optional developer tooling for AllTheThings. Setup, scans, hooks,
and scanner integration checks run locally. They are not part of GitHub Actions,
SwiftPM tests, CMake/CTest, the native safety gate, or release packaging, and add
no hosted CI usage.

## Setup

Use native Apple Silicon macOS with Git and Python 3.9 or newer on `PATH` (the
project's Xcode developer environment supplies both). From the repository root:

```sh
tools/betterleaks.sh setup
tools/betterleaks.sh install-hook
```

Only `setup` downloads anything. It downloads the official stable
[BetterLeaks v1.10.1 release](https://github.com/betterleaks/betterleaks/releases/tag/v1.10.1),
verifies the archive's pinned SHA-256, extracts only the executable, verifies its
pinned SHA-256 and actual `version` output, and installs it under
`.cache/betterleaks/1.10.1/darwin_arm64/`. The existing `.cache/` ignore rule keeps
the executable out of Git. No package manager, Go installation, or global Git
configuration is needed.

The selected archive is `betterleaks_1.10.1_darwin_arm64.tar.gz`; its SHA-256 is
`ca91eb3b006f15478411f235b5e2712fb15cea74f6701ebadc2364efe0af1403`.
This was checked against the release's `checksums.txt` and GitHub release-asset
digest on December 25, 2026. Both archive and executable hashes are recorded in
[`tools/betterleaks.py`](../../tools/betterleaks.py). Every scan verifies the
executable hash and version again. Setup is idempotent and refuses a conflicting
executable or symlink instead of replacing it.

Hook installation is separate and opt-in. It creates an executable
`.git/hooks/pre-commit` only when that path is available or already contains this
exact hook. Existing hooks, including non-executable files and symlinks, are
preserved. A configured `core.hooksPath` at any scope causes automatic hook
installation/removal to refuse; its setting and directory remain untouched.
Linked worktrees also refuse automatic hook changes because they share hooks.

If you already manage hooks, add this command to your pre-commit flow and
propagate its nonzero exit status:

```sh
"$(git rev-parse --show-toplevel)/tools/betterleaks.sh" staged
```

Run it in Git's hook environment. Do not unset `GIT_INDEX_FILE` or replace the
index with a checkout of working files. Hook managers that stash/rebuild the
index need their own integration testing.

## Commands and coverage

```sh
tools/betterleaks.sh staged
tools/betterleaks.sh working
tools/betterleaks.sh history
```

| Command | Input |
| --- | --- |
| `staged` | Full index blobs of added, modified, renamed, copied, or type-changed paths. Deletions contribute no new content. The rest of each changed file is included for context. |
| `working` | Current contents of every path tracked in the index, including local edits and new staged files. Deleted working files are counted and omitted. Untracked/ignored files that were never added are outside this mode. |
| `history` | Locally available commit patches reachable from every ref (branches, tags, remote-tracking refs, etc.) plus detached `HEAD`, including root commits and merge diffs against each parent. No fetch occurs. |

The hook calls `staged`. A partially staged file is scanned exactly as it exists
in the active index, even if the working file is clean or contains different
secrets. `git commit -a` supplies a temporary index; the wrapper preserves it.
Scans never stage, reset, stash, rewrite history, or alter working files.

Exit status is `0` for a completed clean scan, `1` for findings, and `2` for a
tooling/scan failure. Git normally reports a failed pre-commit hook as commit
exit status `1`. A file the scanner cannot read, such as a damaged archive, is
named and gives `2`. Findings show the file, line, column, rule ID and, for
history, commit ID. Secret values, matched source excerpts, authors, commit
messages, and credential metadata are not printed. Scanner reports contain
locations only; there are no full JSON reports written to disk. Raw subprocess
errors are withheld because they can contain source text or credentials.

Full-file scans use private temporary snapshots, removed on completion or normal
interrupt. Symlinks are scanned as their stored target text; their targets are
not followed. History uses a disposable bare Git view with read-only access to
local objects and a snapshot of the refs, without the original Git config,
remotes, hooks, or ignore files. Temporary source snapshots can contain secret
values and use a private directory and restrictive file permissions; force-killing
the process can leave a directory named `att-betterleaks-*` in the OS temp folder.

## Policy and suppression protection

The explicit policy is [`tools/betterleaks.toml`](../../tools/betterleaks.toml).
It extends the rules embedded in this exact release and replaces the global
path prefilter, retaining source, tests, documentation, and normally excluded
filenames. Upstream rule-specific heuristics and false-positive filters remain.
All confidence levels are scanned. There are currently no project exceptions,
baselines, or disabled rules.

The v1.10.1 executable's `version`, `--help`, `git --help`, `dir --help`, native
scan behavior, and
[tagged implementation](https://github.com/betterleaks/betterleaks/blob/v1.10.1/cmd/root.go)
were checked. In particular, `--gitleaks-ignore-path` **does not** prevent this
release from also loading a target-local `.betterleaksignore` or `.gitleaksignore`.
The integration therefore isolates the scan root instead of relying on that flag
alone. Ignore/config files remain content to scan, not a way to suppress findings.

Ambient `BETTERLEAKS_*`, `GITLEAKS_*`, global/system Git settings, and injected Git
configuration do not select scan policy. Inline `gitleaks:allow` and
`betterleaks:allow` comments are explicitly ignored. Git diff attributes,
external diff/textconv helpers, replacement objects, and fsmonitor configuration
cannot hide these scans. Unmerged indexes and missing local objects fail visibly.

Scans and hooks use only installed dependencies. Live credential validation is
explicitly disabled with this release's `--validation=false`; credentials and
scanner configuration are not inherited from the environment. Git lazy fetching
and transport protocols are disabled. Only local `dir` and `git` scanner commands
are used. There is no automatic setup, update, fetch, or remote scanning.

When upgrading, review the new release's actual CLI, rule inheritance, ignore
discovery, redaction, and offline behavior before changing the hashes. The wrapper
is specific to v1.10.1; do not substitute another binary or assume Gitleaks/v2
compatibility.

## Findings and troubleshooting

- **A finding blocks a commit:** inspect the reported file and line locally.
  Remove real credentials and use appropriate local credential storage. If a
  credential was committed, revoke/rotate it and investigate its exposure;
  deleting the current line does not remove historical findings. Do not put the
  value in issue reports, commit messages, or scanner diagnostics.
- **A synthetic fixture is reported:** first verify why it exists. Prefer making
  the fixture non-secret-shaped when that preserves the test. If an exception is
  necessary, constrain it to the exact rule, repository-relative file, and fake
  value. Add local real-binary negative controls proving a different value in the
  same file, the same value in another file, and another secret rule still fail.
  Never exempt all tests, docs, a whole rule, or a whole directory.
- **Missing scanner:** run `tools/betterleaks.sh setup` explicitly, then retry.
  Scans (including empty staged scans) and commits fail rather than downloading.
- **Hash/version conflict:** inspect and move the conflicting
  `.cache/betterleaks` directory aside, then rerun setup. No conflicting file is
  automatically overwritten. Do not bypass the checksum checks.
- **Missing Python/Git or wrong architecture:** restore these tools on the hook's
  `PATH`; use native arm64 Python 3.9+ on macOS. GUI Git clients can have a different
  `PATH` from the terminal. Intel/Rosetta, Linux, and Windows are not supported by
  this installer.
- **Generic scanner error:** check the policy syntax, file permissions, available
  disk space, and local Git objects. Run the integration checks below. Raw scanner
  logs are not forwarded, even on errors. Restore changed tooling from a trusted
  revision rather than weakening detection to get a green result.
- **Hook conflict/custom path:** integrate the staged command manually as above.
  Inspect `git config --show-origin --get core.hooksPath` and your existing hook
  manager. Installation never changes that setting or overwrites your hook.

## Remove the hook or scanner

```sh
tools/betterleaks.sh remove-hook
```

This removes only an exact match for the managed hook, is safe to repeat, and
does not require the scanner binary. A changed hook or custom hook path is
refused. For a manually integrated hook, remove the command from your hook
manager yourself. If a custom path was configured after installing the default
hook, the original `.git/hooks/pre-commit` may still exist but be inactive; inspect
its contents before removing it manually. Do not delete another tool's hook.

After disabling the hook, the ignored `.cache/betterleaks` directory can be
removed to reclaim space. Removing only the binary while the hook is enabled
will block subsequent commits.

## Local verification and limitations

The opt-in checks live outside normal test discovery and use the real installed
binary in disposable repositories. They never install a missing dependency:

```sh
python3 -I tools/local-checks/betterleaks_checks.py --deny-network
```

`--deny-network` requires macOS `sandbox-exec`, verifies that a loopback connection
is denied with `EPERM`, and denies network access to every child process, including
scans and actual commits. Omit the flag only when checking without that sandbox;
the scans still disable fetching and validation. The suite checks clean/planted
inputs, redacted output, partial staging, `commit -a`, first commits, deletions,
renames, unusual filenames, symlink text, merge-only findings, all refs/detached
HEAD, shallow coverage notices, both allow-comment/ignore formats, ambient config,
Git attributes/helpers, missing dependencies/objects, conflicting hooks, and
preservation of custom hook paths.

Verified locally on Apple Silicon macOS 26.6.2 with Apple Git 2.50.1 and Python
3.14.7 and 3.9.6. No hosted runner was used. The checkout's staged files, tracked
working files, and locally reachable history were scanned; no fixture exception
was needed.

These are pattern-based checks, not proof that no secrets exist. The embedded
rules retain their own entropy, contextual, and false-positive heuristics.
Binary formats, encoded content, encrypted files, Git LFS objects not present
locally, and unsupported archives can conceal secrets. Decoding is limited to
five levels and archive recursion to eight; there is no explicit file-size cap.
History scans read archives as raw bytes and do not open them, so a secret
inside an archive that was later deleted is not found. No OCR or live validity
check is performed. Untracked files, reflog-only or unreachable objects,
remote-only refs, and commit messages are outside the stated coverage. Shallow
history is visibly reported as limited; missing objects fail instead of being
fetched. Submodule gitlinks are refused by file scans and must be scanned in
their own repositories. History does not recurse into submodules. The hook can
be bypassed by Git's `--no-verify` or a hook-path change, and the repository's
wrapper/policy can be edited; this is a local developer guard, not an
enforcement boundary against a contributor controlling their checkout.
