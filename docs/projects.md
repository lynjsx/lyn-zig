# Projects & `lyn.json`

Every Lyn-Zig application uses a `lyn.json` file at the project root:

```json
{
  "sources": { "ui": "app" },
  "cache": ".lyn-cache",
  "pages": "ui/pages",
  "public": "public",
  "navigation": "spa",
  "bootstrap": "src/bootstrap.zig"
}
```

## Standard Directory Layout

```text
my-app/
├── lyn.json
├── .env
├── public/               # Static assets served automatically (path-traversal hardened)
├── migrations/           # Numbered .sql migrations tracked in _lyn_migrations
├── ui/
│   ├── pages/            # File-based pages (index.lynz, [slug].lynz, layout.lynz, not_found.lynz)
│   ├── components/       # Reusable .lynz islands & UI Kit components
│   └── api/              # //lyn:route JSON/multipart endpoints & //lyn:admin panels
└── .lyn-cache/gen/       # Generated Zig SSR + minified island JS artifacts
```

## Cross-File Verification

`lynz check` scans every `.lynz` file in `sources`, validates JSX syntax, reactivity rules, permission attributes, and detects cross-file duplicate routes (`LYNZ010`).
