# Project Structure and `lyn.json`

Every Lyn port (PHP, Go, Python, Ruby, and the rest) uses the same project layout and the same `lyn.json` keys, so a Lyn app looks the same whatever language runs it. This page says the same in every port; only the code entry differs. In Lyn-Zig it is `app/boot.zig`, and the source folders have no namespace: Zig has none to give them.

How `lynz` turns the folder into a program, and what the setup function can do, is in [Projects](projects.md).

## The layout

`lynz new my-app` creates:

```text
my-app/
├── lyn.json              the project's settings (below)
├── .env                  APP_NAME, APP_ENV, APP_KEY (random); never committed
├── .gitignore            .env, the cache, databases, dist/, build/
├── ui/
│   ├── pages/            pages: ui/pages/index.lynz is /, ui/pages/layout.lynz wraps them
│   ├── components/       components the pages use
│   └── api/              JSON endpoints
├── public/               static files (images, CSS, favicon), served as they are
├── database/
│   ├── app.sqlite        the default SQLite database (made on first use, not committed)
│   └── migrations/       migrations, run in the order of their names
├── app/                  server code in Zig, with the bootstrap: app/boot.zig
└── tests/                Zig tests, run by lynz test
```

There is no `build.zig`: `lynz` writes one, with the Zig made of your files, to `.lyn-cache/app/`, and builds the app there.

Other folders under `ui/` are yours: `ui/admin/` for functions of the [Admin Console](admin.md), `ui/billing/` for a team's feature. Every `.lynz` and `.lzig` file under the source folder belongs to the project. Zig code without markup stands in `.zig` files beside `app/boot.zig`, which passes it on: `pub const prices = @import("prices.zig");`.

## File extensions

A source file ends in `.lynz` or in `.lzig`: `Card.lynz` and `Card.lzig` are the same kind of file. Use the one you like, or both in one project; components, pages, layouts, imports and hot reloading work across them. To switch, rename the files: nothing in them changes, and addresses stay the same (`ui/pages/about.lzig` is still `/about`). An `@import("../util.lynz")` finds the file after it became `util.lzig`, too.

`"extension"` in `lyn.json` says which one the generators write (`lynz make`, `lynz make:crud`, `lynz ui:add`, `lynz ui:install`, Studio's UI kit). `lynz new my-app --ext=lzig` starts an app with it.

Both become the same Zig file, so `Card.lynz` beside `Card.lzig` is an error that names the two, whatever is in them (and so is `card.lzig`, as some disks take the two for one name). The generators refuse the file that is there, or replace it with `--force`, whichever extension it has.

Every Lyn port has two extensions: its own `.lyn…` one, and `l` with the language's (`.lphp`, `.lpy`, `.lgo`).

## `lyn.json`

```json
{
  "name": "My App",
  "sources": { "ui": "" },
  "pages": "ui/pages",
  "components": "ui/components",
  "extension": "lynz",
  "public": "public",
  "cache": ".lyn-cache",
  "navigation": "spa",
  "bootstrap": "app/boot.zig",
  "database": "database/app.sqlite",
  "migrations": "database/migrations",
  "port": 8080
}
```

Every key may be left out; the default is used then. `lynz new` writes them all, so they are easy to find and change. Paths are relative to the folder `lyn.json` is in.

| Key | Meaning | Default |
| --- | --- | --- |
| `name` | The app's name: the Admin Console's title (`<name> Admin`), and the title of pages that don't set one | `APP_NAME` in `.env`, or none (`Lyn Admin`) |
| `sources` | The source folder. What it maps to isn't used in Zig, so `{"ui": ""}`, `["ui"]` and `"ui"` mean the same. Only the first folder is read; `lynz` says so when there are more | `{"ui": ""}` |
| `pages` | The pages folder, inside the source folder: each file in it is a page, [at the address of its name](pages.md). `false` for none: only `//lyn:route` makes a page or an endpoint then | `ui/pages` |
| `components` | The components folder: where `lynz ui:add`, Studio's UI kit and the generators put components | `ui/components` |
| `extension` | What the generators name source files: `"lynz"` or `"lzig"`, without a dot. [Files of both](#file-extensions) are always read | `"lynz"` |
| `public` | Static files, served as they are (never dotfiles) | `public` |
| `cache` | The Zig made of your files, and its builds. Don't commit it. Give it a folder of its own: [`lynz clear`](cli.md) refuses one that holds the app's files | `.lyn-cache` |
| `navigation` | `"spa"`: links load the next page in the background and keep shared layouts alive; `"mpa"`: every link loads a whole page. See [Pages](pages.md) | `"spa"` |
| `bootstrap` | The code that runs before the app serves: users, jobs, middlewares. A Zig file with `pub fn setup` ([below](#the-code-entry-appbootzig)) | none |
| `database` | The SQLite database that the app opens, and that `lynz migrate` and Studio use. `DB_PATH` in the environment or `.env` can name another one | none (`lynz new` writes `database/app.sqlite`) |
| `migrations` | The migrations folder: `lynz migrate`, `lynz make:migration`, Studio's Migrations | `database/migrations` |
| `port` | The port of `lynz serve` and of the built app, unless `--port` or `APP_PORT` is given | `8080` |

A key with a wrong value is named, with its line, and its default is used: the other keys still count. `lynz check` and `lynz build` fail until it is right, for example with `lyn.json: "port" has to be a number from 1 to 65535: 8080 is used`. A file that isn't JSON, and a wrong `sources` or `bootstrap`, stop the app and every command: without its setup it would run without its sign-in and access rules. Keys that Lyn doesn't know are ignored.

`make`, `ui:add`, `make:crud` and `make:migration` write in these folders, and refuse one outside the project.

## The code entry: `app/boot.zig`

```zig
// app/boot.zig
const lyn = @import("lyn");

/// Runs when the app starts, in every process of it: the server, `lynz queue:work`, `lynz schedule:work`, a test.
pub fn setup(s: *lyn.lynz.serve.Setup) !void {
    try s.useUsers(.{}); // the app's users are the rows of `users`
    try s.live.watch("orders"); // a write to `orders` refreshes lyn.live("orders", ...)
}
```

`lynz` writes the program that calls `setup` (its `main.zig` is in `.lyn-cache/app/`), so there is no other entry. `.lynz` files reach what is in the file as `@import("bootstrap")`, whatever its path. [The app's setup](projects.md#the-apps-setup-bootstrap) lists what `s` has.

## Folder names and case

The standard folders are lowercase: `ui/pages`, `ui/components`. A port may keep another case only where its language has a hard rule that requires it.

**Lyn-Zig has no such rule.** Zig's own convention is snake_case for files, and so are the files that `lynz new` writes: `index.lynz`, `not_found.lynz`, `counter.lynz`. A component is used by its function's name (`<Counter />`), whatever its file is called, so `DataTable.lynz` works too, and is what `lynz ui:add DataTable` writes. (`ui/Pages/` is read as `ui/pages/` when `lyn.json` doesn't name the folder.)

## Compatibility

Projects made before this layout keep working unchanged. Every key that Lyn-Zig read before means what it meant, and `app/setup.zig` works as long as `"bootstrap"` names it. What has another name now works too, and prints one line when the app starts:

| Before | Now | The line |
| --- | --- | --- |
| `migrations/`, when `lyn.json` names no folder | `database/migrations/` | `migrations/ is now database/migrations/ (or name it in lyn.json: "migrations": "migrations")` |
| `app.db`, made by `lynz migrate` when nothing names a database | `"database"` in `lyn.json` | `app.db is used as neither lyn.json nor DB_PATH names a database: add "database": "app.db" to lyn.json` |
| `APP_SECRET` | `APP_KEY` | `APP_SECRET is now APP_KEY (both work)` |
| `ADMIN_PASSWORD`, `ADMIN_PASSWORD_HASH` | `LYN_ADMIN_PASSWORD`, `LYN_ADMIN_PASSWORD_HASH` | `ADMIN_PASSWORD is now LYN_ADMIN_PASSWORD (both work)` |
| `"navigation": "ssr"` | `"mpa"` | none: both mean the same |

With `.sql` files in both `migrations/` and `database/migrations/`, only the new folder is read, and a line says so.

`lynz new` only writes the standard layout.

## What `lynz new` writes

Every preset writes the same base: `lyn.json` with every key above (`--ext=lzig` sets `"extension"`, and names the files so), `.env` with a random `APP_KEY`, `.gitignore`, `app/boot.zig`, `public/app.css`, `ui/pages/`, `ui/components/` and `database/migrations/` (an empty folder gets a `.gitkeep`). They differ in what is in them:

| Preset | Pages | Other |
| --- | --- | --- |
| default | `layout`, `index`, `not_found`, `register`, `login`, `dashboard`, with the components `counter` and `sign_out` | `useUsers` and the role `admin` in `app/boot.zig`, a migration for `users`, `ui/api/health.lynz`, `tests/app_test.zig` |
| `--minimal` | `layout`, `index`, `not_found`, with the component `counter` | |
| `--api` | none | `ui/api/health.lynz`, `ui/api/items.lynz` with a migration for the table `items`, `tests/app_test.zig` |
| `--saas` | those of the default, `projects` and `settings` | those of the default, and a migration for `projects` |

All but `--minimal` need `lynz migrate` before `lynz serve`. No account is made in advance. The app's name comes from its folder: `lynz new my-shop` names it "My Shop" in `lyn.json` and `.env`. A folder that already has files (more than `.git`) is refused without `--force`, which writes over the files of the preset, keeps the `APP_KEY` of a `.env` that is there, and leaves other files alone.

## Upgrading an existing project

Nothing has to change. To use the standard layout:

1. Move `app/setup.zig` to `app/boot.zig` and set `"bootstrap": "app/boot.zig"`. Nothing in the `.lynz` files changes: they say `@import("bootstrap")`.
2. Move the files of `migrations/` to `database/migrations/`. The database remembers them by their file names, so none runs again.
3. Stop the app and move `app.db` to `database/app.sqlite`, with `app.db-wal` and `app.db-shm` if they are there (as `database/app.sqlite-wal` and `-shm`), set `"database": "database/app.sqlite"` and take `DB_PATH` out of `.env`; or keep the file and set `"database": "app.db"`. Add `database/*.sqlite` and `database/*.sqlite-*` to `.gitignore`.
4. Rename `APP_SECRET` to `APP_KEY` in `.env` and on the server, with the same value: a new one signs everybody out. The same for `ADMIN_PASSWORD` and `ADMIN_PASSWORD_HASH`. Code of yours that reads `s.env.get("APP_SECRET")` has to read the new name.
5. `"navigation": "ssr"` may become `"mpa"`.
6. Add the keys you want: `name`, `components`, `database`, `migrations`, `port`.
