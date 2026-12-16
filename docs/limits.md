# Known Limits & Roadmap

Read these boundaries before planning a large production rollout:

1. **Zig Compiler Version**: Built and verified against **Zig 0.17.1** (`std.Io`, unmanaged `std.ArrayList`, `std.process.Init`). Earlier Zig releases (0.13–0.15) have incompatible `std.Io` APIs.
2. **Database Drivers**: Native **SQLite3** works out-of-the-box via C ABI (`-Dsqlite=true`, default). Multi-dialect SQL generation covers PostgreSQL, MySQL, and SQL Server (`sqlsrv`), while direct wire-protocol TCP drivers for Postgres/MySQL are planned as optional modules.
3. **JSON-Serializable Island State**: Values stored in `lyn.state()`, `lyn.context()`, or passed across `POST /_lyn/rpc` must be JSON-serializable scalars, arrays, or structs (no file handles, allocators, or function pointers).
4. **Browser Expressions**: Reactive JSX expressions and handlers lower Zig syntax and the 60+ `__pe.zig.*` helpers in `runtime/zig.js`; complex comptime metaprogramming or arbitrary C interop belongs in server functions invoked via RPC.
5. **TLS Termination**: In production, terminate HTTPS in front of `lyn.HttpServer` using Caddy, Nginx, or Cloudflare Tunnel (and set `SecurityHeaders.hsts_max_age`).
