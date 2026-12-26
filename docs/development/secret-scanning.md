# Local secret scanning

Commits are scanned for secrets on this Mac by the shared `secret-scan` skill,
which MASK installs. Scans are not part of GitHub Actions, the build, the tests
or release packaging.

In a new checkout, run `mask register`, then:

```sh
python3 -B .agents/skills/secret-scan/scripts/secret_scan.py setup
python3 -B .agents/skills/secret-scan/scripts/secret_scan.py install-hook
```

This needs Python 3.11 or newer. `setup` downloads the pinned scanner once per
user. The commit hook scans what is staged. To scan everything tracked and all
history:

```sh
python3 -B .agents/skills/secret-scan/scripts/secret_scan.py all
```

Status 0 is clean, 1 means findings and 2 means the scan is incomplete, which is
never a pass. The skill's guide explains how to handle a finding.

This project has no rules or exceptions of its own. If it needs one, it belongs in
`.mask/skill-config/secret-scan/config.toml`.
