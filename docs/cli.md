# CLI & Scaffolding (`lynz`)

The `lynz` binary is built directly with `zig build` (`zig-out/bin/lynz`, wrapped by `./bin/lynz`). Every command operates on a project directory containing `lyn.json` (default `.`) or a single `.lynz` file. Both `--flag=value` and `--flag value` syntax are supported.

## Command Reference

| Command | Description |
| --- | --- |
| `lynz new <dir> [--minimal\|--api\|--saas] [--force]` | Scaffold a new Lyn-Zig project (never overwrites existing files without `--force`) |
| `lynz serve [target] [--host 127.0.0.1] [--port 8080] [--no-hot] [--split] [--replicas N] [--service name]` | Start the native HTTP/1.1 dev server with HMR, Lyn Studio (`/_lyn/studio`), and Admin Console (`/_lyn/admin`) |
| `lynz check [target] [--format=text\|github\|json]` | Static-check every `.lynz` file for JSX, reactivity, permission, and route errors (exit 0/1) |
| `lynz list [target] [--json]` | List discovered pages, JSON endpoints, components, server RPCs, and Permission Objects |
| `lynz compile <file\|dir> [--out-zig=...] [--out-js=...]` | Compile one `.lynz` file (printing or writing Zig/JS) or an entire project to `.lyn-cache/gen/` |
| `lynz build [target] [--out dist] [--static]` | Precompile `.lynz` files for native `ReleaseFast` binary build, or export static HTML/JS with `--static` |
| `lynz test [target]` | Run static template checks and prepare for `zig build test` |
| `lynz migrate [target]` | Apply pending `.sql` migrations in `migrations/` to `app.db` |
| `lynz migrate:status [target]` | Show discovered migration files |
| `lynz migrate:rollback [target] [--steps 1]` | Roll back the last migration batch(es) |
| `lynz queue:work\|status\|failed\|retry [target]` | Inspect or process durable background jobs (`--queue default`, `--stop-when-empty`) |
| `lynz schedule:list\|run\|work [target]` | List or run 5-field scheduled cron tasks |
| `lynz split:plan [target] [--port 8080] [--replicas 1]` | Generate production microservice worker commands & `LYN_SPLIT_SERVICES` env |
| `lynz lsp` | Start the built-in LSP 3.17 JSON-RPC 2.0 stdio language server |
| `lynz make <Folder/Name> [--island] [--force]` | Generate a static or interactive island `.lynz` component |
| `lynz make:model\|migration\|crud\|job\|mail <Name>` | Generate typed Zig models, SQL migrations, CRUD workspaces, jobs, and mailers |
| `lynz ui:list \| ui:add <Name> \| ui:export <file> \| ui:install <bundle>` | Browse, install, export, and import shareable `.lyn-ui.json` UI Kit components |
| `lynz cache [target]` / `lynz clear [target]` | Precompile or remove `.lyn-cache/` |
| `lynz version` / `lynz help` | Show version (`lynz v0.1.0`) and usage |

## CI Integration (GitHub Actions)

```yaml
- name: Check Lyn-Zig templates & routes
  run: ./bin/lynz check --format=github

- name: Run Zig unit & integration tests
  run: zig build test
```
