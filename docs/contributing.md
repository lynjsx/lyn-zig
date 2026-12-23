# Contributing to Lyn-Zig

## What You'll Learn

Whether you are a student submitting your first open-source documentation fix or a systems engineer optimizing the `.lynz` compiler, welcome! Lyn-Zig is intentionally small, readable, and zero-dependency so you can understand the whole framework in an afternoon.

In this guide you will learn:

1. How the `lyn-zig` repository is organized (`src/`, `runtime/`, `examples/`, `tests/`, `docs/`).
2. How to run the full leak-checked test suite, freestanding build check, and example app checks.
3. How to edit and rebuild the embedded browser runtime (`runtime/*.js` -> `runtime/dist/*`).
4. Our coding conventions (Zig 0.17 idioms, zero external Zig deps, leak checking, and docs standards).

---

## Step 1: Repository Map

```text
lyn-zig/
├── build.zig               # Build & test graph (lyn module, lynz CLI, e2e_test, -Dsqlite option)
├── bin/lynz                # Wrapper script building/invoking zig-out/bin/lynz
├── src/
│   ├── root.zig            # Public module exports & test refAllDecls
│   ├── main.zig            # CLI entrypoint (std.process.Init)
│   ├── core/               # node.zig, page.zig, context.zig, sync.zig, outbound.zig (checked outgoing connections), running.zig (the running app)
│   ├── compiler/           # jsx_parser.zig, directives.zig, compiler.zig, project.zig
│   ├── http/               # request.zig, response.zig, router.zig, middleware.zig, rpc.zig, app.zig, server.zig, client.zig (lyn.http)
│   ├── lynz/               # lynz.zig (what generated code calls), serve.zig (the app lynz builds: setup, commands, host)
│   ├── db/                 # Native SQLite3 C-ABI, QueryBuilder, Migrator, ModelRepo
│   ├── auth/               # auth.zig (PBKDF2/Sessions/Tokens), users.zig (sign-in), oauth.zig, permissions.zig (RBAC)
│   ├── cache/              # remember(), and the memory, file, database and Redis stores
│   ├── storage/            # LocalDisk, MemoryDisk, S3Disk (AWS SigV4)
│   ├── mail/               # Mailer, Message MIME, SMTP, HTTP APIs
│   ├── queue/              # Durable Queue, backoff, leases, progress
│   ├── schedule/           # 5-field CronExpression & Scheduler
│   ├── live/               # LiveHub (ETag 304, SSE, DB auto-watch)
│   ├── events/             # EventBus & BroadcastHub
│   ├── service/            # Mesh & ServiceAuth, split.zig (--split)
│   ├── admin/              # The Admin Console's API: sign-in, panels, Access Control
│   ├── dev/                # HmrHub, Studio's API, and in ui/ the pages that every Lyn port shares (never edit them here)
│   ├── lsp/                # Built-in LSP 3.17 stdio server
│   ├── ui/                 # uikit.zig & zindex.zig
│   ├── testing/            # AppTester, TestResponse, BrowserSession CDP
│   ├── config/             # env.zig (.env parser + secret redaction)
│   ├── validation/         # validator.zig (fail-closed rules)
│   ├── demo/               # Live SQLite demo runtime for showcase apps
│   └── cli/                # cli.zig (all lynz subcommands), make.zig (make:crud, make:model...)
├── runtime/                # Browser runtime JS sources & build.mjs -> runtime/dist/* (@embedFile)
├── examples/               # 4 standard showcase apps (site, taskboard, roster, coop) + kanban
├── tests/e2e_test.zig      # Full-stack integration & multi-threaded tests
├── docs/                   # All 29 documentation guides
└── llms.txt                # Compact LLM-friendly framework reference
```

---

## Step 2: Development & Verification Workflow

Before opening a pull request, run every check below from the repository root:

```bash
# 1. Build the CLI and run ALL unit + E2E tests (with Zig leak checking!)
zig build && zig build test

# 2. Verify freestanding pure-Zig build without SQLite3 C linking
#    (tests that need SQLite skip themselves, everything else must pass)
zig build -Dsqlite=false
zig build test -Dsqlite=false

# 2b. Verify the release build you recommend to users
zig build -Doptimize=ReleaseSafe

# 3. Verify all 5 example apps pass static checks with 0 diagnostics
./bin/lynz check examples/site
./bin/lynz check examples/taskboard
./bin/lynz check examples/roster
./bin/lynz check examples/coop
./bin/lynz check examples/kanban
```

Expected output for every `lynz check` command:

```text
OK: 0 diagnostics found.
```

---

## Step 3: Updating the Embedded Browser Runtime (`runtime/*.js`)

End users of Lyn-Zig never need Node.js. Contributors who specifically modify `runtime/*.js` (such as adding a helper to `runtime/zig.js` or fixing `runtime/hmr.js`) regenerate the minified `runtime/dist/*` files once using Node.js before committing. The minifier (terser) is pinned to an exact version in this repository's own `package.json` and `package-lock.json`, so install it with `npm ci` first:

```bash
npm ci                    # installs the pinned terser into ./node_modules
node runtime/build.mjs    # fails with "run `npm ci`" if terser is missing
git diff --exit-code runtime/dist   # optional: CI fails if dist doesn't match the sources
zig build test
```

Keep terser pinned to an exact version (no `^` or `~`). A different terser produces different minified output, and CI's `runtime/dist` check would fail. CI also runs `npm audit --audit-level=high`.

`runtime/assets.zig` embeds `runtime/dist/*` via `@embedFile`, so `zig build test` immediately validates the updated embedded scripts and tree-shaking graph (`src/runtime/embed.zig`).

`zig build test` also runs the server/browser parity test (`tests/parity_test.zig`; `zig build parity` runs it alone). It sends Zig-built JSON (`std.json.ObjectMap`, `std.json.ArrayHashMap`, structs, every integer width and float) to the embedded runtime running in Node, runs each `runtime/zig.js` helper on it, and compares the result with what the server's Zig gives, listing every value's type and every map's key order. When you change a helper, add a case there. The test is skipped when `node` is not installed.

`zig build outbound` checks `lyn.http`, mail, S3, OAuth and Redis against local fakes with a throwaway certificate (`tests/outbound/`; it needs `node` and `openssl`, and is skipped without them). `zig build unit -Dtest-filter=name` runs the tests of `src/` with that name.

`tests/runtime_test.zig` runs the embedded runtime on pages rendered by Zig, with the security scenarios in `tests/js/runtime_security.js` (also skipped without `node`).

`tests/pages_test.zig` uses the pages of Studio and the Admin Console as a person does: it starts a sample app with something in every section (`tests/lynz/shop`) and an empty one, and the scripts in `tests/js/pages` open every view with what these apps answer. They come from lyn-php; a line that differs here is marked `lyn-zig:`. Some of them run once more in jsdom, which `npm ci` installs. `zig build lynz` runs them with the other tests of `.lynz` projects.

`zig build apps` makes, builds and serves projects with `lynz` itself, and shows and builds the demos of components (`tests/apps_test.zig` and the files that it names). It takes minutes the first time.

The pages in `src/dev/ui/` are the same files in every Lyn port, and a test compares their hashes. What Studio's answers look like is in `src/dev/shapes.txt`, and every test that asks the API checks its answers against it (`src/dev/contract.zig`).

`tests/fuzz_test.zig` feeds random and mutated input to every parser. `zig build test` runs a short version with a fixed seed. After changing a parser, run a long one: `zig build fuzz -Doptimize=ReleaseSafe -Dfuzz-rounds=100000`.

---

## Step 4: Coding & Documentation Conventions

1. **Zero external Zig package dependencies**: Use Zig 0.17 `std` only (and direct C ABI declarations for optional `libsqlite3`).
2. **Zero memory leaks**: Every new module under `src/` must include `test "..."` blocks using `std.testing.allocator` and be exported from `src/root.zig` so `std.testing.refAllDecls(@This())` executes them automatically.
3. **Zig 0.17 idioms**:
   - Use unmanaged containers (`std.ArrayList(T) = .empty`, `std.StringHashMapUnmanaged(T) = .empty`) passing `allocator` explicitly.
   - Always pair heap allocations with `defer` / `errdefer`.
   - Never leave unused variables or parameters — discard explicitly (`_ = param;`) only when needed.
4. **Fail-closed security defaults**: Any new auth, admin, validation, storage, or channel feature must fail closed on missing credentials, invalid paths, or unknown rules. Signing keys go through the 32-byte minimum (`requireSecret` in `src/http/security.zig`), secrets come from `io.randomSecure`, dev-only endpoints use `security.devRequestRefusal`, and every fix gets a regression test. `feedback/hardening-baseline.md` lists the current baseline.
5. **Documentation parity**:
   - Update the relevant guide in `docs/` and `llms.txt` whenever you add a directive, CLI flag, diagnostic code, or public API.
   - Keep zero emojis across all docs and Admin/Studio UI templates (use SVG icons in UI templates).
   - Ensure every Markdown table avoids raw unescaped pipes inside cells and every relative link resolves cleanly.

---

## Common Mistakes & Troubleshooting

### 1. Memory leak failures under `zig build test`

`std.testing.allocator` fails any test that leaks heap memory. Always pair `init()` with `defer x.deinit();`, pair `allocPrint` / `dupe` / `toOwnedSlice` with `defer allocator.free(s);`, and use `errdefer` on partially constructed structs before returning.

### 2. New test block never runs during `zig build test`

`src/root.zig` uses `std.testing.refAllDecls(@This())` to discover tests across every exported module. If you add a new file under `src/`, make sure `src/root.zig` exports it with `pub const my_mod = @import("...");` so `zig build test` executes its tests.

### 3. Editing `runtime/*.js` without regenerating `runtime/dist/*`

Zig embeds `runtime/dist/*` (not the unminified `runtime/*.js` sources). Always run `npm ci` once, then `node runtime/build.mjs && zig build test` after modifying any file in `runtime/`.

### 4. Breaking freestanding builds (`-Dsqlite=false`)

Any code touching `sqlite3_*` extern symbols must stay gated behind `if (comptime build_options.enable_sqlite)` (see `src/db/db.zig`). Tests that need a database start with `if (comptime !db_mod.sqlite_enabled) return error.SkipZigTest;`. Always verify `zig build -Dsqlite=false` and `zig build test -Dsqlite=false` before opening a PR.

### 5. Reporting a security problem

Don't open a public issue. Follow `SECURITY.md` (GitHub private vulnerability reporting).

---

## Pull Request Checklist

- [ ] `zig build && zig build test` passes with zero warnings, zero errors, and zero memory leaks.
- [ ] `zig build -Dsqlite=false` compiles cleanly and `zig build test -Dsqlite=false` passes.
- [ ] All 5 example apps pass `./bin/lynz check`.
- [ ] If `runtime/*.js` changed, `npm ci && node runtime/build.mjs` was re-run and `runtime/dist/*` updated.
- [ ] `docs/` and `llms.txt` match the implementation 100%.

---

## Next Steps

- [Getting Started](getting-started.md) — set up your local Zig 0.17.1+ environment.
- [Testing & Headless Browser E2E](testing.md) — learn how `AppTester` and `e2e_test.zig` work.
- [Known Limits & Roadmap](limits.md) — pick an open roadmap item to contribute!
