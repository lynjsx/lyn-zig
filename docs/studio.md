# Lyn Studio (`/_lyn/studio`) & Dev Error Page (`src/dev/studio.zig`)

**Lyn Studio** is a built-in, zero-dependency developer dashboard served at `/_lyn/studio` during development (`lynz serve`).

## Capabilities

- **Overview & `.env` Inspector** (`/_lyn/studio/api/overview`): framework version, route/RPC totals, and masked `.env` entries (`PASSWORD`, `SECRET`, `TOKEN`, `KEY`, `DSN` automatically redacted).
- **Routes & RPC Explorer** (`/_lyn/studio/api/routes`): lists every page, JSON endpoint, and registered server RPC function.
- **Middleware Matrix** (`/_lyn/studio/api/middlewares`): audits active global middleware pipeline.
- **Database Browser & SQL Runner** (`/_lyn/studio/api/db/tables`, `POST /_lyn/studio/api/db/query`): browse SQLite tables and run ad-hoc SQL queries locally.
- **Queue & Live Hub Monitors** (`/_lyn/studio/api/queue`, `/_lyn/studio/api/live`): inspect pending/running/failed job counts and live channel versions.
- **Request Profiler** (`/_lyn/studio/api/profiler`): records HTTP method, path, status, latency, and kind (`page`, `rpc`, `endpoint`, `static`, `live`).
- **Topbar `Admin ↗` link**: jumps straight to `/_lyn/admin`.

## Security

- Strictly development-only (`studio.enabled = false` disables all endpoints with HTTP 403).
- Loopback-only (`127.0.0.1` / `::1`) — non-loopback requests receive HTTP `403`.
- Mutating Studio API calls require `X-Lyn-Studio: 1` and same-origin headers.

## Dev Error Page

In development mode (`app.debug = true`), `lyn.studio.renderDevErrorPage(allocator, err_name, file, line, message)` renders a dark-themed error screen pointing straight to the `.lynz` file and line number. In production (`debug = false`), clients receive a clean generic `500 Internal Server Error`.
