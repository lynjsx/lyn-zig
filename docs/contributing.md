# Contributing to Lyn-Zig

## Development Workflow

```bash
# 1. Run all Zig library & CLI unit/integration tests (with leak checking!)
zig build test

# 2. Verify freestanding pure-Zig build without SQLite3 C linking
zig build -Dsqlite=false

# 3. Verify example apps pass static checks
./bin/lynz check examples/site
./bin/lynz check examples/kanban
```

## Updating the Embedded Browser Runtime

If you edit files under `runtime/*.js`, regenerate `runtime/dist/*` before committing:

```bash
node runtime/build.mjs
zig build test
```

## Pull Request Checklist

- Every new module exports `test "..."` blocks using `std.testing.allocator` (zero memory leaks!).
- Update `docs/` and `llms.txt` whenever adding directives, CLI flags, or public APIs.
- Run `zig build && zig build test` and ensure zero compiler warnings or errors.
