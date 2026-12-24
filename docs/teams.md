# Lyn-Zig for Large Teams

## What You'll Learn

A framework that feels joyful for one student or solo founder can turn messy when 10 or 50 engineers share the same repository — unless clear conventions exist for folder ownership, security reviews, permission naming, and CI checks.

In this guide you will learn:

1. How to structure large Lyn-Zig repositories by **domain** rather than giant shared folders.
2. How to audit every public **Server RPC** and **Permission Object** automatically in CI using `lynz list --json`.
3. How to align team boundaries with `//lyn:service <domain>` so teams can split and scale independently with `lynz split:plan`.
4. A copy-paste **GitHub Actions CI workflow** enforcing static `.lynz` checks, zero-leak `zig build test`, and freestanding builds.

### Plain-English Mental Model: Explicit Boundaries

In Lyn-Zig, every cross-cutting boundary is visible as plain text right above a `pub fn`:

- `//lyn:route` shows public URLs.
- `//lyn:auth` and `//lyn:permission` show who is allowed to call it.
- `//lyn:ratelimit` shows abuse protection.
- `//lyn:service` shows which team's service owns its compute budget.
- `//lyn:admin` shows whether operators can invoke it in `/_lyn/admin`.

Because these directives are statically parsed by `ProjectScan`, teams can audit the entire application's attack surface in milliseconds without booting the server.

---

## Step 1: Domain-Based Folder Ownership

Instead of dumping 80 `.lynz` files into one flat `ui/pages/` folder, organize by product domain and map each directory in Git `CODEOWNERS`:

```text
my-org-app/
├── .github/
│   ├── CODEOWNERS
│   └── workflows/ci.yml
├── lyn.json
├── database/
│   └── migrations/
├── public/
├── app/
│   ├── billing/               # Billing domain Zig logic & tests
│   ├── inventory/             # Inventory domain Zig logic & tests
│   └── boot.zig               # The app's setup ("bootstrap" in lyn.json): imports the domains, db, guard
└── ui/
    ├── components/            # Shared Design System & UI Kit (.lynz)
    ├── pages/
    │   ├── layout.lynz
    │   ├── billing/           # Owned by @org/billing-team
    │   │   ├── index.lynz
    │   │   └── invoices.lynz
    │   └── inventory/         # Owned by @org/inventory-team
    │       ├── index.lynz
    │       └── [sku].lynz
    └── api/
        ├── billing.lynz       # //lyn:service billing
        └── inventory.lynz     # //lyn:service inventory
```

Example `.github/CODEOWNERS`:

```text
/ui/pages/billing/      @org/billing-team
/ui/api/billing.lynz    @org/billing-team
/src/billing/           @org/billing-team
/ui/pages/inventory/    @org/inventory-team
/ui/api/inventory.lynz  @org/inventory-team
/ui/components/         @org/design-systems
```

---

## Step 2: Auditing the Public RPC & RBAC Surface

Remember: every non-component `pub fn` called from a `.lynz` event handler becomes reachable via `POST /_lyn/rpc`. Treat every RPC function with the same security rigor as a public `POST /api/...` endpoint!

Run `lynz list` (or `lynz list --json`) during code reviews and CI:

```bash
./bin/lynz list
./bin/lynz list --json
```

### Team Security Review Checklist for Every PR

1. **RPC Authorization**: Does every mutating RPC function carry `//lyn:auth` or `//lyn:permission` (and `s.app.rpc.setGuard` wired in the project's setup)? Without your own guard, only people who may use Lyn Admin pass, so a missing guard shows up as `401`/`403`s for your users rather than as an open hole.
2. **Rate Limiting**: Do login, password-reset, export, and billing functions specify `//lyn:ratelimit <max> <decay>`?
3. **Permission Naming Convention**: Enforce consistent `<domain>.<verb>` keys (such as `billing.refund`, `inventory.adjust`, `users.import`) so `/_lyn/admin#rbac` groups them cleanly by category (`inferCategory` splits on `.` or `:`).
4. **No Secret Leakage**: Verify `lyn.state()` and `ContextRegistry` `.allow` entries contain zero PII of other users, zero password hashes, and zero API keys (`ContextRegistry.strict_mode = true`).
5. **Secrets & Redirects**: New signing keys are at least 32 bytes and come from the environment (never a hard-coded fallback). `Response.redirectExternal` is only used for fixed, trusted destinations, never for a URL taken from the request.
6. **Memory Safety**: Every new Zig module exports `test "..."` blocks using `std.testing.allocator` so `zig build test` proves zero memory leaks and zero data races.

---

## Step 3: Team-Aligned Microservices with `//lyn:service`

When the Billing team's PDF generation or the Analytics team's sprint calculations need separate scaling or deployment isolation, annotate their functions with `//lyn:service`:

```zig
// ui/api/billing.lynz
//lyn:service billing
//lyn:auth admin
//lyn:permission billing.charge label="Charge Accounts" group="Billing"
pub fn runMonthlyBilling(org_id: i64) ![]const u8 {
    _ = org_id;
    return "{\"billed\":true}";
}
```

Inspect the exact multi-team worker topology anytime:

```bash
./bin/lynz split:plan --replicas=2 --port=8080
```

---

## Step 4: Automated GitHub Actions CI Gate

Drop this workflow into `.github/workflows/ci.yml` to enforce `.lynz` static checks (with inline PR error annotations), leak-checked unit/E2E tests, and a freestanding build check on every pull request:

```yaml
name: Lyn-Zig CI

on:
  pull_request:
  push:
    branches: [main]

jobs:
  verify:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - name: Install SQLite3 headers
        run: sudo apt-get update && sudo apt-get install -y libsqlite3-dev

      - name: Install Zig 0.17.1
        uses: mlugg/setup-zig@v2
        with:
          version: 0.17.1

      - name: Build lynz CLI & run leak-checked tests
        run: zig build && zig build test

      - name: Static-check all .lynz templates & routes
        run: ./bin/lynz check --format=github

      - name: Verify pure-Zig freestanding build (-Dsqlite=false)
        run: zig build -Dsqlite=false
```

---

## Common Mistakes in Multi-Team Repos

### 1. Duplicate routes across domain folders (`LYNZ010`)

Two teams accidentally declaring `//lyn:route GET /api/health` fails CI immediately with `LYNZ010`. Namespace domain APIs (`/api/billing/health`, `/api/inventory/health`).

### 2. Inconsistent permission keys (`deleteTask` vs `tasks.delete`)

Mixed naming creates messy categories in `/_lyn/admin#rbac`. Standardize on lowercase `domain.action` (e.g., `tasks.view`, `tasks.create`, `tasks.delete`) and document them in `//lyn:permission` directives with clear `label=` and `group=` descriptions.

### 3. Sharing mutable global state across request threads without a mutex

`HttpServer` serves each TCP connection on its own thread. Protect any shared in-memory structure (caches, counters, registries) with `lyn.sync.Mutex` and add a multi-threaded stress test modeled after `tests/e2e_test.zig`.

---

## Next Steps

- [Projects & `lyn.json`](projects.md) — understand cross-file scanning, `.lyn-cache/app/` and the app's setup.
- [Microservices & `--split` Mode](microservices.md) — scale team services independently.
- [Admin Console (`/_lyn/admin`) & Granular RBAC](admin.md) — manage org-wide Roles and User Groups cleanly.
- [Contributing](contributing.md) — contribute improvements back to Lyn-Zig.
