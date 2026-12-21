# Theodo Scan agent file

This repository contains Theodo Scan, a command-line interface (CLI) tool built with bash scripts. 
The tool is designed to work on Linux and macOS systems.
When you modify a command, update the corresponding documentation in the `README.md` file and `show_help` in `bin/theodo-scan` to reflect the changes.
If a new dependency is added to the project, please make sure to update the Requirements in the `README.md` file accordingly.
The cli is installed as a symlink, which means it always points to the local `bin/theodo-scan` from this folder.
Ensure all bash scripts are written to be executed from everywhere the script is called from.
Don't forget to update `README.md` at the end.

## The CVE chain contract

theodo-scan is the first link of a CVE chain: it builds the SBOM, Watchtower scans it and alerts,
and the teams fix or ignore what it finds. These behaviours of this CLI are part of that chain's
rules, which its maintainers keep in their internal documentation:

- **How `.trivyignore` is read and sent** (`theodo:ignored-cves`: the plain format, `exp:`, the
  comment block as the reason).
- **What the scan covers**: everything, with no `TRIVY_SKIP_DIRS` or `--skip-*`.
- **How dev-only dependencies are flagged** (`theodo:dev`: in the full SBOM but not in the
  production one). Watchtower reads it to tell prod from dev, which decides what gets a ticket.
- **Which component an SBOM belongs to** (`theodo:org`, `theodo:project`, `theodo:component`
  in the SBOM metadata).
- **The Trivy version**: the one `ci-setup.md` installs (today unpinned in every recipe:
  `setup-trivy` with no `version:` on GitHub, the latest `install.sh` on the others) and the one
  the tests expect (`EXPECTED_TRIVY_VERSION` in `tests/run.sh`).

Before changing any of them, flag it in the PR description so the maintainers update their
rules in the same batch.
