# Editor Support & Built-In LSP 3.17 (`lynz lsp`)

Lyn-Zig ships a zero-dependency **LSP 3.17** JSON-RPC 2.0 language server directly inside the `lynz` binary (`src/lsp/server.zig`).

## Capabilities

- **Real-time Diagnostics** (`textDocument/publishDiagnostics`): runs the `.lynz` compiler on every `didOpen` / `didChange` / `didSave`, reporting `LYNZ001`–`LYNZ010` at exact `line:col`.
- **Hover Documentation** (`textDocument/hover`): reactive primitives, directives, and permission syntax.
- **Autocompletion** (`textDocument/completion`): `lyn.state`, `lyn.context`, `lyn.live`, `lyn.call`, `//lyn:route`, `//lyn:admin`, `//lyn:permission`, `//lyn:service`, `isAllowed`.
- **Document Outline** (`textDocument/documentSymbol`): lists every component, page, endpoint, and server RPC in the open `.lynz` file.

## Editor Setup

### VS Code / Cursor / Antigravity

Install the unified **Lyn (Multi-Language JSX)** VS Code extension (`phpeir/editors/vscode`, v0.8.0+) for full `.lynz` support out of the box:

- Dedicated **Zig + JSX TextMate grammar** (`//lyn:route`, `//lyn:admin`, `//lyn:permission`, `//lyn:service`, Zig `@builtins` and types, `lyn.Node`, `lyn.state`/`context`/`live`/`call`, `isAllowed`, JSX tags, `on*` events, and `permission="..."`)
- Custom **`.lynz` light & dark SVG file icons** and idiomatic Zig snippets (`zcomp`, `zscomp`, `zpage`, `zstate`, `zlive`, `zcall`, `zroute`, `zadmin`, `zperm`, `zservice`)
- Automatic **LSP 3.17 stdio attachment** to `lynz lsp` (override with `lyn.zig.binPath` if `lynz` is not on `PATH` or in `./zig-out/bin/lynz`)
- Auto-closing JSX tags and commands for `Lyn: Start Dev Server`, `Lyn: Check Project`, `Lyn: Open Lyn Studio`, and `Lyn: Open Admin Console`

### Neovim (`nvim-lspconfig`)

```lua
vim.api.nvim_create_autocmd("FileType", {
  pattern = "lynz",
  callback = function()
    vim.lsp.start({
      name = "lynz-lsp",
      cmd = { "lynz", "lsp" },
      root_dir = vim.fs.root(0, { "lyn.json", "build.zig" }),
    })
  end,
})
```

### Helix (`~/.config/helix/languages.toml`)

```toml
[[language]]
name = "lynz"
scope = "source.lynz"
file-types = ["lynz"]
language-servers = ["lynz-lsp"]

[language-server.lynz-lsp]
command = "lynz"
args = ["lsp"]
```

### Zed (`settings.json`)

```json
{
  "lsp": {
    "lynz-lsp": {
      "binary": { "path": "lynz", "arguments": ["lsp"] }
    }
  }
}
```
