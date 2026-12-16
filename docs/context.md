# Shared Context & Access Policies

`lyn.context.ContextRegistry` manages request-wide values and reactive cross-island shared state (`window.__lyn_context`), with explicit access policies so sensitive server values never leak into browser HTML.

## Policies

| Policy | Behavior |
| --- | --- |
| `.server_only` (default) | Never exported to `window.__lyn_context` |
| `.allow` | Safe to serialize into browser islands |
| `.guard` | Runs a custom predicate `fn (ctx, key, value_json) bool` before exporting |
| `.strict` | Explicitly denies client export; setting `reg.strict_mode = true` also blocks unregistered ad-hoc keys |

## Usage

```zig
var ctx = lyn.context.ContextRegistry.init(allocator);
defer ctx.deinit();

try ctx.define(.{ .name = "db_dsn", .policy = .server_only, .default_json = "\"sqlite://app.db\"" });
try ctx.define(.{ .name = "theme", .policy = .allow, .default_json = "\"dark\"" });
try ctx.set("theme", "\"light\"");

// Exports only {"theme":"light"} — db_dsn is excluded!
const client_json = try ctx.exportClientJson(allocator);
defer allocator.free(client_json);
```

In `.lynz` components:

```zig
pub fn ThemeToggle() lyn.Node {
    var theme = lyn.context("theme", "dark");
    return (<button onClick={() => theme = theme === "dark" ? "light" : "dark"}>Theme: {theme}</button>);
}
```
