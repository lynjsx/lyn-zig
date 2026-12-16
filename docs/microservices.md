# Microservices & `--split` Mode

## What You'll Learn

A famous trap in software engineering is splitting a new project into 10 microservices on Day 1 — wasting months on Docker networking, service meshes, and duplicated schemas before you even have users.

Lyn-Zig follows a **Monolith-First, Split-When-Ready** architecture (`src/service/mesh.zig`): you write and test everything in one simple project, tag heavy or sensitive functions with a single `//lyn:service <name>` comment, and when one subsystem (like `"billing"`, `"analytics"`, or `"search"`) needs its own dedicated CPU or security boundary, you split it out into independent worker processes with **zero code rewrites**.

In this guide you will learn:

1. How to tag functions with `//lyn:service <name>` (or `/// @service <name>`).
2. How `lynz split:plan` generates production worker commands and the `LYN_SPLIT_SERVICES` topology string.
3. How `ServiceAuth` signs short-lived inter-service requests with **HMAC-SHA256**.
4. How `Mesh` performs **round-robin load balancing** across replicas and prevents infinite routing loops with **`X-Lyn-Hops` (HTTP `508 Loop Detected`)**.

### Plain-English Mental Model: How `--split` Routing Works

```text
Browser --(POST /_lyn/rpc)--> Primary Gateway (port 8080)
                                 |
                                 |-- normal RPCs --------> runs locally in Gateway
                                 |
                                 |-- //lyn:service billing
                                       |--> signs HMAC ServiceAuth token
                                       |--> increments X-Lyn-Hops (max 8)
                                       |--> round-robins to:
                                              http://127.0.0.1:8081 (billing replica 1)
                                              http://127.0.0.1:8082 (billing replica 2)
```

In development (without `--split`), `billing` runs directly inside the same Zig process with zero network overhead. In production (with `LYN_SPLIT_SERVICES`), the primary gateway transparently forwards `billing` RPC calls over the internal mesh — your `.lynz` frontend does not change by a single character!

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
LYN_SERVICE=analytics INTERNAL_SERVICE_KEY=$INTERNAL_SERVICE_KEY lynz serve --service analytics --port 8081
LYN_SERVICE=analytics INTERNAL_SERVICE_KEY=$INTERNAL_SERVICE_KEY lynz serve --service analytics --port 8082

# Primary gateway:
LYN_SPLIT_SERVICES="analytics=http://127.0.0.1:8081,http://127.0.0.1:8082" INTERNAL_SERVICE_KEY=$INTERNAL_SERVICE_KEY lynz serve --port 8080
```

Notice the exact `LYN_SPLIT_SERVICES` syntax:

- Services are separated by semicolons (`;`).
- Replicas within a service are separated by commas (`,`).
- Example with two services and two replicas each:
  `billing=http://127.0.0.1:8081,http://127.0.0.1:8082;search=http://127.0.0.1:8083,http://127.0.0.1:8084`

---

## Step 3: Wiring `Mesh`, `ServiceAuth` & Hop Loop Protection in Zig

Here is how to configure `lyn.service.Mesh` and `lyn.service.ServiceAuth` in your standalone Zig binary (`src/service/mesh.zig`):

```zig
const std = @import("std");
const lyn = @import("lyn");

pub fn configureMesh(allocator: std.mem.Allocator, env: *const lyn.env.Env, now_sec: i64) !void {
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
        // Issue a short-lived 60-second HMAC-SHA256 token carrying user identity
        const svc_token = try lyn.service.ServiceAuth.issue(
            allocator,
            mesh.internal_key,
            "billing",
            "user-42",
            60,
            now_sec,
        );
        defer allocator.free(svc_token);

        // On the receiving worker, verify token & check hop counter
        const next_hop = try lyn.service.Mesh.checkHopCount("1"); // returns 2; >= 8 -> error.LoopDetected (HTTP 508)
        const claims = lyn.service.ServiceAuth.verify(mesh.internal_key, svc_token, now_sec + 5).?;
        std.debug.print("Forwarding hop {d} to {s} as {s}\n", .{ next_hop, target_url, claims.user_id });
    }
}
```

Connect your forwarder into `app.rpc` via `app.rpc.setServiceForwarder(forwardFn, &mesh)`: whenever `ServerRegistry.invokeEntry` runs an RPC entry whose `service_name` is non-null, it calls your forwarder automatically.

---

## Complete API Reference (`src/service/mesh.zig`)

| Symbol | Signature / Value | Purpose |
| --- | --- | --- |
| `MAX_HOPS` | `u8 = 8` | Maximum allowed inter-service hops before returning `error.LoopDetected` (HTTP `508`). |
| `ServiceAuth.issue` | `(allocator, secret, service_name, user_id, ttl_sec, now_sec) ![]u8` | Signs `svc:<service>:<user_id>:<exp>.<hex_sig>` using domain `"lyn.service.mesh.v1"`. |
| `ServiceAuth.verify` | `(secret, token, now_sec) ?Claims` | Constant-time HMAC verification and expiry check returning `{ service, user_id, exp }`. |
| `Mesh.init(allocator, internal_key)` / `deinit()` | constructor / cleanup | Initializes mesh with shared signing secret. |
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

If the gateway and a worker have different `INTERNAL_SERVICE_KEY` values, `ServiceAuth.verify` returns `null` and rejects every forwarded RPC. Share the exact same secret across your gateway and worker environments via your secret manager.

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

## Next Steps

- [Lyn-Zig for Large Teams](teams.md) — organize domain ownership around `//lyn:service` boundaries.
- [Lyn Studio & Dev Error Page](studio.md) — view every discovered service in Studio's Services tab.
- [Standalone Native Zig Binaries](standalone.md) — deploy the same `ReleaseFast` binary as both gateway and workers.
