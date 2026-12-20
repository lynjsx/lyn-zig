# Editor Support & Built-In LSP 3.17 (`lynz lsp`)

## What You'll Learn

Writing `.lynz` files feels dramatically better when your editor highlights both Zig types and JSX tags, autocompletes `lyn.state` and `//lyn:admin`, outlines your components, and underlines `LYNZ001`–`LYNZ011` errors the instant you type — before you even switch to the terminal.

Lyn-Zig ships a zero-dependency **LSP 3.17 (Language Server Protocol)** JSON-RPC 2.0 server directly inside the `lynz` binary (`src/lsp/server.zig`). No separate Node.js language server process is required!

In this guide you will learn:

1. What LSP 3.17 features `lynz lsp` provides out of the box.
2. How to set up **VS Code / Cursor / Antigravity** with the unified Lyn extension (`phpeir/editors/vscode`, v0.8.0+).
3. Step-by-step setup for **Neovim**, **Helix**, and **Zed**.
4. How to verify and troubleshoot `lynz lsp` if diagnostics do not appear.

### Plain-English Mental Model: What Is an LSP Server?

An **LSP server** is a background program your code editor launches over `stdin`/`stdout` (standard input/output). Every time you open or edit a `.lynz` file, your editor sends a JSON-RPC message (`textDocument/didChange`) to `lynz lsp`. `lynz lsp` runs the real `.lynz` compiler (`compiler.compileSource`) in memory in under a millisecond and sends back exact `line:col` red squiggles, hover docs, completion items, and document symbols.

---

## Capabilities (`src/lsp/server.zig`)

| LSP Method | What You Get in Your Editor |
| --- | --- |
| `initialize` | Advertises `lynz-lsp` v0.5.2 with full-document sync (`textDocumentSync: 1`), hover, completion triggers (`.`, `:`, `<`, `@`), and document symbols. |
| `textDocument/didOpen` & `didChange` -> `publishDiagnostics` | Runs the `.lynz` compiler live on every edit, reporting `LYNZ001`, `LYNZ002`, `LYNZ003`, `LYNZ004`, `LYNZ010`, and `LYNZ011` at exact zero-indexed `line:character` positions. The rest of `LYNZ012`/`LYNZ013`, and `LYNZ014`, need the whole project: run `lynz check`. |
| `textDocument/hover` | Markdown reference for `lyn.state()`, `lyn.context()`, `lyn.live()`, `lyn.liveChannel()`, `lyn.liveJob()`, `lyn.call()`, `lyn.fetch()`, and directives (`//lyn:route`, `//lyn:auth`, `//lyn:permission`, `//lyn:admin`, `//lyn:service`, `//lyn:ratelimit`). |
| `textDocument/completion` | Autocompletes `lyn.state`, `lyn.context`, `lyn.live`, `lyn.liveChannel`, `//lyn:route`, `//lyn:admin`, `//lyn:permission`, `//lyn:service`, and `isAllowed`. |
| `textDocument/documentSymbol` | Populates your editor's Outline / Symbol Picker (`Cmd+Shift+O` / `Ctrl+Shift+O`) with every Component (`kind: 5`) and Server Function/Endpoint (`kind: 12`) in the file. |
| `shutdown` / `exit` | Cleanly shuts down the stdio event loop and frees all document buffers. |

---

## Editor Setup

### VS Code / Cursor / Antigravity

Install the unified **Lyn (Multi-Language JSX)** VS Code extension (`phpeir/editors/vscode`, v0.8.0+) for full `.lynz` support out of the box:

- Dedicated **Zig + JSX TextMate grammar** (`//lyn:route`, `//lyn:admin`, `//lyn:permission`, `//lyn:service`, Zig `@builtins` and types, `lyn.Node`, `lyn.state`/`context`/`live`/`call`, `isAllowed`, JSX tags, `on*` events, and `permission="..."`)
- Custom **`.lynz` light & dark SVG file icons** and idiomatic Zig snippets (`zcomp`, `zscomp`, `zpage`, `zstate`, `zlive`, `zcall`, `zroute`, `zadmin`, `zperm`, `zservice`)
- Automatic **LSP 3.17 stdio attachment** to `lynz lsp` (override with `lyn.zig.binPath` if `lynz` is not on `PATH` or in `./zig-out/bin/lynz`)
- Auto-closing JSX tags and commands for `Lyn: Start Dev Server`, `Lyn: Check Project`, `Lyn: Open Lyn Studio`, and `Lyn: Open Admin Console`

#### Step-by-Step VS Code Configuration

1. Build the `lynz` binary once so the extension can find it:

```bash
zig build -Doptimize=ReleaseSafe
```

2. If `lynz` is not on your global `PATH` and not in the current workspace's `./zig-out/bin/lynz`, open VS Code **Settings** (`Cmd+,` or `Ctrl+,`), search for `lyn.zig.binPath`, and point it to the absolute path of your compiled binary:

```json
{
  "lyn.zig.binPath": "/absolute/path/to/lyn-zig/zig-out/bin/lynz"
}
```

3. Open any `.lynz` file (for example `examples/taskboard/ui/pages/index.lynz`):
   - Type `zcomp` + `Tab` to expand an interactive `.lynz` component snippet, or `zadmin` + `Tab` for a `//lyn:admin` endpoint.
   - Open the Command Palette (`Cmd+Shift+P` / `Ctrl+Shift+P`) and run **Lyn: Start Dev Server**, **Lyn: Check Project**, **Lyn: Open Lyn Studio**, or **Lyn: Open Admin Console**.

#### Debug in VS Code

`lynz new` writes a `.vscode` folder with an option for **Run and Debug**. Set a breakpoint in an event handler of a `.lynz` file, choose **Lyn: browser only**, and press F5. It starts `lynz serve` if it doesn't run yet, opens Chrome at `http://127.0.0.1:8080`, and stops in handlers and in what the browser computes again when state changes. `lynz` must be on your `PATH`.

- This works with a development server only. With `LYN_ENV=production`, and in the program of `lynz build`, pages have no source map.
- When `.env` names another `APP_PORT`, change `url` in `.vscode/launch.json` as well.
- When the DevTools of that Chrome window are open, both stop at a breakpoint. Close DevTools, or continue in both.
- There is no option for server code: a debugger knows the Zig file that a `.lynz` file becomes, not the `.lynz` file. `lldb .lyn-cache/app/zig-out/bin/app` takes breakpoints in those files, which have the same lines (`breakpoint set -f index.zig -l 6` for line 6 of `index.lynz`), and in your own `.zig` files.

For a project without the folder, make a new one beside it and copy the files:

```bash
lynz new /tmp/new-app
cp -R /tmp/new-app/.vscode my-app/
```

---

### Neovim (`nvim-lspconfig` / Built-In `vim.lsp`)

First, teach Neovim to recognize `.lynz` files as filetype `lynz`, then attach `lynz lsp` automatically in your `init.lua`:

```lua
-- 1. Register the .lynz filetype
vim.filetype.add({
  extension = {
    lynz = "lynz",
  },
})

-- 2. Auto-start lynz-lsp whenever a .lynz buffer opens
vim.api.nvim_create_autocmd("FileType", {
  pattern = "lynz",
  callback = function()
    vim.lsp.start({
      name = "lynz-lsp",
      cmd = { "lynz", "lsp" }, -- or { "/path/to/lyn-zig/zig-out/bin/lynz", "lsp" }
      root_dir = vim.fs.root(0, { "lyn.json", "build.zig" }),
    })
  end,
})
```

Verify attachment inside Neovim by opening a `.lynz` file and running `:LspInfo` or `:checkhealth vim.lsp`.

---

### Helix (`~/.config/helix/languages.toml`)

Add `lynz` and its language server block to `~/.config/helix/languages.toml`:

```toml
[[language]]
name = "lynz"
scope = "source.lynz"
file-types = ["lynz"]
comment-token = "//"
indent = { tab-width = 4, unit = "    " }
language-servers = ["lynz-lsp"]

[language-server.lynz-lsp]
command = "lynz"
args = ["lsp"]
```

Verify with `hx --health lynz` — Helix should report `lynz-lsp` as available.

---

### Zed (`~/.config/zed/settings.json`)

Configure the `lynz-lsp` binary path in Zed's `settings.json`:

```json
{
  "lsp": {
    "lynz-lsp": {
      "binary": {
        "path": "lynz",
        "arguments": ["lsp"]
      }
    }
  },
  "file_types": {
    "Zig": ["zig", "lynz"]
  }
}
```

If `lynz` is not on your shell `PATH`, replace `"path": "lynz"` with the full path to `zig-out/bin/lynz`.

---

## Where Does Each Component Run?

| Piece | Runs On | Notes |
| --- | --- | --- |
| `lynz lsp` (`src/lsp/server.zig`) | Local developer machine over stdio | Never deployed to production servers. |
| VS Code TextMate grammar & snippets | Local editor UI | Instant syntax highlighting and JSX tag auto-closing. |

### What Reaches the Browser (Security)

- `lynz lsp` communicates strictly over local `stdin`/`stdout` between your editor and the compiler. It opens zero network ports and sends zero telemetry.

---

## Common Mistakes & Troubleshooting

### 1. Editor shows no squiggles or completions for `.lynz` files

Most commonly, `lynz` is not on your shell `PATH`.

**Fix:** Run `which lynz` in a fresh terminal. If it prints nothing, either copy `zig-out/bin/lynz` into `/usr/local/bin/lynz` or set the absolute path in `lyn.zig.binPath` (VS Code) / `cmd` (Neovim) / `command` (Helix) / `binary.path` (Zed).

### 2. Testing `lynz lsp` manually from the terminal

You can smoke-test the LSP server directly by piping a framed JSON-RPC `initialize` request:

```bash
printf 'Content-Length: 55\r\n\r\n{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' | ./bin/lynz lsp
```

You should see a `Content-Length: ...` response containing `"name":"lynz-lsp"`.

### 3. Neovim highlights `.lynz` as plain text

Make sure `vim.filetype.add({ extension = { lynz = "lynz" } })` runs before opening `.lynz` buffers, or link `lynz` to Zig syntax (`vim.treesitter.language.register("zig", "lynz")`) if you use Tree-sitter.

---

## Try It Yourself

1. Open `examples/site/ui/pages/index.lynz` in your configured editor.
2. Temporarily add `<div html={x}><span>bad</span></div>` and watch your editor highlight `LYNZ002` immediately without running a single terminal command.
3. Open your editor's Document Outline / Symbol Picker to jump directly between `siteAddToCart` and `Index`.

## Next Steps

- [Components, State & Server Functions](components.md) — full list of `LYNZ001`–`LYNZ014` diagnostics.
- [Hot Reloading (`/_lyn/hmr`)](hot-reloading.md) — pair live editor diagnostics with instant browser reloads.
- [Testing & Headless Browser E2E](testing.md) — run automated HTTP, RPC, and browser tests.
