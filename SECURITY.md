# Security

## Report a vulnerability

Use [GitHub private vulnerability reporting](https://github.com/tylergannon/json.zig/security/advisories/new) when available, or email the maintainer using the public contact on [Tyler Gannon's GitHub profile](https://github.com/tylergannon). Keep credentials and vulnerability details out of public issues and pull requests.

Please include the affected commit or release, minimal reproduction input (especially for parser, decoder, or memory-safety bugs), and impact description.

## Automated checks

| Check | When it runs | What the result means |
| --- | --- | --- |
| [Tests (manual)](https://github.com/tylergannon/json.zig/actions/workflows/ci.yml) | Manual dispatch only | Verifies the pinned Zig toolchain from `.zigversion` against official SHA-256 checksums and runs the test, fixture, example, fuzz, adversarial, and benchmark suites across Linux (`x86_64`, `aarch64`) and macOS. It is not a merge gate; each pull request carries its own proof, as [AGENTS.md](AGENTS.md) requires. |
| [Security checks](https://github.com/tylergannon/json.zig/actions/workflows/security.yml) | On push to `main`, pull requests, daily at 09:17 UTC, and manual dispatch | Gitleaks scans reachable Git history without repository-specific exceptions or raw matches in logs. zizmor audits the GitHub Actions workflows with strict collection and fails on findings. |
| [CodeQL analysis](https://github.com/tylergannon/json.zig/actions/workflows/codeql.yml) | On push to `main`, pull requests, daily at 09:37 UTC, and manual dispatch | CodeQL analyzes GitHub Actions workflows (CodeQL does not analyze Zig source). Green means analysis and upload completed. Maintainers triage alerts in [Code scanning](https://github.com/tylergannon/json.zig/security/code-scanning). |
| [OpenSSF Scorecard](https://scorecard.dev/viewer/?uri=github.com/tylergannon/json.zig) | On push to `main`, branch protection changes, and daily at 09:57 UTC | Publishes a supply-chain and repository-hygiene report and uploads SARIF results to GitHub code scanning. |

## Scope

`json.zig` is a zero-dependency Zig library. Memory-safety issues (out-of-bounds access, use-after-free, integer overflow, or panics on untrusted JSON input) and malformed-input handling defects in the parser/decoder/encoder are in scope as security vulnerabilities. Automated repository scanners cover workflow and supply-chain hygiene; downstream applications remain responsible for bounding untrusted input sizes and allocation budgets.
