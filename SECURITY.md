# Security Policy

## Reporting a vulnerability

Please do not open a public issue for security problems.

Report vulnerabilities privately through GitHub's private vulnerability reporting:
open https://github.com/lynjsx/lyn-zig/security/advisories/new (or the **Security** tab of
the repository, then **Report a vulnerability**).

Include the affected version or commit, a description of the problem, and steps or a
proof of concept to reproduce it. We aim to acknowledge reports within 5 working days,
and to agree a disclosure date with you once a fix is ready.

## Supported versions

Security fixes are made on the latest release line only.

| Version | Supported |
|---------|-----------|
| 0.9.x   | Yes       |
| < 0.7   | No        |

## Scope

This policy covers the Zig package (`src/`, the `lynz` CLI built from `src/main.zig` and the
`bin/lynz` wrapper) and the browser runtime in `runtime/`. The apps in `examples/` are demos:
report problems in them too, but they are not supported releases.

Security-relevant defaults and what changed in the hardening passes are described in
`feedback/hardening-baseline.md` and `feedback/hardening-round2.md`.
