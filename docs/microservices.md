# Microservices & `--split` Mode

## What You'll Learn

A famous trap in software engineering is splitting a new project into 10 microservices on Day 1 — wasting months on Docker networking, service meshes, and duplicated schemas before you even have users.

Lyn-Zig follows a **Monolith-First, Split-When-Ready** architecture (`src/service/mesh.zig`): you write and test everything in one simple project, tag heavy or sensitive functions with a single `//lyn:service <name>` comment, and when one subsystem (like `"billing"`, `"analytics"`, or `"search"`) needs its own dedicated CPU or security boundary, you split it out into independent worker processes with **zero code rewrites**.

In this guide you will learn:

1. How to tag functions with `//lyn:service <name>` (or `/// @service <name>`).
2. How `lynz split:plan` generates production worker commands and the `LYN_SPLIT_SERVICES` topology string.
3. How `ServiceAuth` signs short-lived inter-service requests with **HMAC-SHA256**, binds each token to one request (method, path, body), and how `ReplayCache` makes every token single-use.
4. How `Mesh` performs **round-robin load balancing** across replicas and prevents infinite routing loops with **`X-Lyn-Hops` (HTTP `508 Loop Detected`)**.

### Plain-English Mental Model: How `--split` Routing Works

```text
Browser --(POST /_lyn/rpc)--> Primary Gateway (port 8080)
                                 |
                                 |-- normal RPCs --------> runs locally in Gateway
                                 |
                                 |-- //lyn:service billing
                                       |--> signs HMAC ServiceAuth token
                                       |    (bound to method + path + body, max 300 s)
                                       |--> increments X-Lyn-Hops (max 8)
                                       |--> round-robins to:
                                              http://127.0.0.1:8081 (billing replica 1)
                                              http://127.0.0.1:8082 (billing replica 2)
```

In development (without `--split`), `billing` runs directly inside the same Zig process with zero network overhead. In production (with `LYN_SPLIT_SERVICES`), the primary gateway transparently forwards `billing` RPC calls over the internal mesh — your `.lynz` frontend does not change by a single character!

## Try It: `lynz serve --split`

```bash
lynz serve --split --replicas 2
```

This starts the app, and two processes for each `//lyn:service`, on the ports after the app's. The browser still talks to the app only; stopping `lynz` stops them all.

---

## Step 1: Annotate Functions with `//lyn:service`

Mark any CPU-heavy or isolated server function or endpoint with `//lyn:service <name>`:

```zig
// ui/pages/analytics.lynz
const lyn = @import("lyn");

//lyn:service analytics
pub fn computeSprintVelocity(sprint_id: i64) !i64 {
    return sprint_id * 13;
}

//lyn:service billing
//lyn:auth admin
pub fn chargeSubscription(account_id: i64, cents: i64) ![]const u8 {
    _ = account_id;
    _ = cents;
    return "{\"charged\":true}";
}
```

(See a real working example in `examples/taskboard/ui/pages/index.lynz`, which marks `computeSprintVelocity` with `//lyn:service analytics`.)

---

## Step 2: Generate a Production Split Plan (`lynz split:plan`)

Run `split:plan` on your project (or test it right now on `examples/taskboard`):

```bash
./bin/lynz split:plan examples/taskboard --replicas=2 --port=8080
```

Expected terminal output:

```text
INTERNAL_SERVICE_KEY=$INTERNAL_SERVICE_KEY lynz serve --service analytics --port 8081
INTERNAL_SERVICE_KEY=$INTERNAL_SERVICE_KEY lynz serve --service analytics --port 8082

# Primary gateway:
LYN_SPLIT_SERVICES="analytics=http://127.0.0.1:8081,http://127.0.0.1:8082" INTERNAL_SERVICE_KEY=$INTERNAL_SERVICE_KEY lynz serve --port 8080
```

On a server, run the program of `lynz build` the same way: `./dist/app --service analytics --port 8081`. The three settings are read from the environment or `.env`:

- `INTERNAL_SERVICE_KEY` signs the calls between the processes. It must be the same everywhere and at least 32 bytes; without it the app does not start split.
- `LYN_SERVICE` is the same as `--service`.
- `LYN_SPLIT_SERVICES` tells the app where the services are. A service that is not in it runs in the app itself.

How a call goes:

- The app checks `//lyn:auth`, `//lyn:permission` and `//lyn:ratelimit` first, then signs the call for one use. A service process answers signed calls of its own functions and nothing else: no pages, no Studio, no Admin.
- The function sees the arguments and the user's id (`req.user_id`), not the visitor's cookies, headers or address.
- A replica that can't be reached is skipped for the next one. A call that did reach one is never sent twice. With none left the answer is `502`.

All processes open the same `DB_PATH`, so they run on one machine ([Known Limits](limits.md)).

Notice the exact `LYN_SPLIT_SERVICES` syntax:

- Services are separated by semicolons (`;`).
- Replicas within a service are separated by commas (`,`).
- Example with two services and two replicas each:
  `billing=http://127.0.0.1:8081,http://127.0.0.1:8082;search=http://127.0.0.1:8083,http://127.0.0.1:8084`

---

## Step 3: The Library: `Mesh` & `ServiceAuth` in Your Own Binary

A `lynz` project needs none of this. Here is how to configure `lyn.service.Mesh` and `lyn.service.ServiceAuth` in your standalone Zig binary (`src/service/mesh.zig`):

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn configureMesh(allocator: std.mem.Allocator, io: std.Io, env: *const lyn.env.Env, now_sec: i64) !void {
    // At least 32 bytes and identical on every service (`openssl rand -hex 32`).
    // A shorter key makes Mesh.init return error.WeakSecret.
    const internal_key = try env.require("INTERNAL_SERVICE_KEY");

    var mesh = try lyn.service.Mesh.init(allocator, internal_key);
    defer mesh.deinit();

    // If this process is a dedicated worker (e.g., LYN_SERVICE=billing), tell Mesh
    // so calls to "billing" execute locally instead of forwarding to itself!
    if (env.get("LYN_SERVICE")) |self_svc| {
        try mesh.setSelf(self_svc);
    }

    // Load remote replicas from LYN_SPLIT_SERVICES
    if (env.get("LYN_SPLIT_SERVICES")) |spec| {
        try mesh.loadFromSplitSpec(spec);
    }

    // Round-robin replica selection (returns null if local or unmapped)
    if (mesh.nextReplicaUrl("billing")) |target_url| {
        // The exact request we are about to forward
        const body = "{\"fn\":\"chargeSubscription\",\"args\":[7,500]}";

        // Issue a short-lived HMAC-SHA256 token carrying the user identity. It is bound to THIS
        // request: the method, the path and a SHA-256 of the body are signed in, plus a random id (jti).
        // TTL must be 1..300 seconds (ServiceAuth.max_ttl_sec), or you get error.InvalidTtl.
        const svc_token = try lyn.service.ServiceAuth.issue(
            allocator,
            io,
            mesh.internal_key,
            "billing", // service name: no ':' or spaces (error.InvalidClaim)
            "user-42", // user id: same rule
            "POST",
            "/_lyn/rpc",
            body,
            60,
            now_sec,
        );
        defer allocator.free(svc_token);

        // On the receiving worker: check the hop counter, then verify the token against the
        // request it arrived with. Keep ONE ReplayCache per worker process for its whole lifetime:
        // it accepts each token id only once, so a captured token can't be sent again.
        var replay = lyn.service.ReplayCache.init(allocator);
        defer replay.deinit();

        const next_hop = try lyn.service.Mesh.checkHopCount("1"); // returns 2; >= 8 -> error.LoopDetected (HTTP 508)
        const claims = lyn.service.ServiceAuth.verify(
            mesh.internal_key,
            svc_token,
            "POST",
            "/_lyn/rpc",
            body,
            now_sec + 5,
            &replay,
        ) orelse return error.Unauthorized; // wrong key, expired, other method/path/body, or replayed
        std.debug.print("Forwarding hop {d} to {s} as {s}\n", .{ next_hop, target_url, claims.user_id });
    }
}
```

If anyone changes the body (`"args":[7,50000]`), the path (`/refund`) or the method on the way, `verify` returns `null`. Sending the same token a second time also returns `null`, because the `ReplayCache` has already seen its `jti`.

Connect your forwarder into `app.rpc` via `app.rpc.setServiceForwarder(forwardFn, &mesh)`: whenever `ServerRegistry.invokeEntry` runs an RPC entry whose `service_name` is non-null, it calls your forwarder automatically.

---

## Complete API Reference (`src/service/mesh.zig`)

| Symbol | Signature / Value | Purpose |
| --- | --- | --- |
| `MAX_HOPS` | `u8 = 8` | Maximum allowed inter-service hops before returning `error.LoopDetected` (HTTP `508`). |
| `ServiceAuth.issue` | `(allocator, io, secret, service_name, user_id, method, path, body, ttl_sec, now_sec) ![]u8` | Signs `svc2:<service>:<user_id>:<exp>:<jti>:<request_hash>.<hex_sig>` using domain `"lyn.service.mesh.v2"`. Errors: `error.WeakSecret` (key < 32 bytes), `error.InvalidClaim`, `error.InvalidTtl` (not 1..300 s). |
| `ServiceAuth.verify` | `(secret, token, method, path, body, now_sec, ?*ReplayCache) ?Claims` | Constant-time HMAC check, expiry, method/path/body match, and (with a cache) single use. Returns `{ service, user_id, exp, jti }`. |
| `ServiceAuth.max_ttl_sec` | `i64 = 300` | Longest allowed token lifetime. |
| `ReplayCache.init(allocator)` / `deinit()` | constructor / cleanup | Thread-safe set of seen token ids (up to 100,000; expired ids are pruned when it fills up). |
| `Mesh.init(allocator, internal_key)` / `deinit()` | constructor / cleanup | Initializes mesh with shared signing secret (at least 32 bytes, else `error.WeakSecret`). |
| `Mesh.setSelf(name)` | `!void` | Marks this process's own service name so `nextReplicaUrl(name)` returns `null` (execute locally). |
| `Mesh.registerService(name, urls)` | `!void` | Registers a service and its replica URL list programmatically. |
| `Mesh.loadFromSplitSpec(spec)` | `!void` | Parses `LYN_SPLIT_SERVICES` (`svc=url1,url2;svc2=url3`). |
| `Mesh.nextReplicaUrl(service_name)` | `?[]const u8` | Returns next replica URL in round-robin order, or `null` when local/unregistered. |
| `Mesh.checkHopCount(hops_header)` | `!u8` | Increments `X-Lyn-Hops` and returns `error.LoopDetected` if `>= MAX_HOPS` (`8`). |
| `Mesh.generateSplitPlan(allocator, services, base_port, replicas)` | `![]u8` | Formats worker commands and `LYN_SPLIT_SERVICES` string for `lynz split:plan`. |

---

## Where Does Each Line Run?

| Layer | Runs On | Purpose |
| --- | --- | --- |
| `//lyn:service <name>` | Discovered at compile time (`ProjectScan`) | Tags RPCs/endpoints with their logical service group and shows them in Studio (`/_lyn/studio`). |
| `Mesh` & `ServiceAuth` | Native Zig Gateway & Worker processes | Handles round-robin forwarding, hop protection, and HMAC authentication. |
| Browser button (`onClick={() => velocity = computeSprintVelocity(3)}`) | Browser JS -> Primary Gateway (`POST /_lyn/rpc`) | Browser never needs to know whether `analytics` is local or running on remote replicas! |

### What Reaches the Browser (Security)

- Internal worker URLs (`http://127.0.0.1:8081`), `INTERNAL_SERVICE_KEY`, and `ServiceAuth` tokens **never** leave the private server network.
- Bind worker processes to loopback or a private cluster network so external browsers can only talk to the primary gateway (never directly to internal worker ports).

---

## Common Mistakes & Troubleshooting

### 1. Mismatched `INTERNAL_SERVICE_KEY` between gateway and workers

If the gateway and a worker have different `INTERNAL_SERVICE_KEY` values, `ServiceAuth.verify` returns `null` and rejects every forwarded RPC. Share the exact same secret (at least 32 bytes) across your gateway and worker environments via your secret manager.

### 1b. Every token fails after an upgrade

Tokens from older Lyn-Zig versions (`svc:...`, signed without method, path and body) no longer verify, and the `issue`/`verify` signatures changed. Update every service and **redeploy the gateway and all workers together**.

### 1c. `verify` returns `null` even with the right key

The worker must pass the **same** method, path and body bytes that the gateway signed. Verify against the raw body you received, before parsing or re-serializing it. A token is also refused once it is older than its TTL or after it has been accepted once by the `ReplayCache`.

### 2. Infinite forwarding loop (`error.LoopDetected` / HTTP `508`)

This happens when Service A calls Service B which calls Service A again (or when a worker forgets `mesh.setSelf("billing")` and forwards `"billing"` back to itself!).

**Fix:** Always set `LYN_SERVICE=<name>` and call `mesh.setSelf(name)` on every dedicated worker process.

### 3. `No //lyn:service directives found in project.`

Make sure the `//lyn:service <name>` comment sits directly above a `pub fn` with no blank line between the comment block and the function signature (blank lines reset the comment block in `src/compiler/compiler.zig`).

---

## Try It Yourself

1. Run `./bin/lynz split:plan examples/taskboard --replicas=3 --port=8080` and inspect the generated ports (`8081`, `8082`, `8083`).
2. Write a Zig `test "..."` that loads `"billing=http://127.0.0.1:8081,http://127.0.0.1:8082"` into `Mesh`, calls `nextReplicaUrl("billing")` four times, and confirms strict alternating round-robin (`8081`, `8082`, `8081`, `8082`).
3. Verify `Mesh.checkHopCount("8")` returns `error.LoopDetected`.
4. Issue a token for `POST /charge` with body `{"amount":5}`, then check that `ServiceAuth.verify` returns `null` for body `{"amount":500}`, and that a second `verify` with the same `ReplayCache` returns `null`.

## Next Steps

- [Lyn-Zig for Large Teams](teams.md) — organize domain ownership around `//lyn:service` boundaries.
- [Lyn Studio & Dev Error Page](studio.md) — view every discovered service in Studio's Services tab.
- [Standalone Native Zig Binaries](standalone.md) — deploy the same `ReleaseSafe` binary as both gateway and workers.
