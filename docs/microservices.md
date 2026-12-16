# Microservices & `--split` Mode (`src/service/mesh.zig`)

Scale heavy server RPC functions horizontally into dedicated worker processes with **zero code rewrites**.

## 1. Annotate Functions with `//lyn:service`

```zig
//lyn:service analytics
pub fn computeSprintVelocity(sprint_id: i64) !i64 {
    return sprint_id * 13;
}
```

## 2. Generate a Production Split Plan (`lynz split:plan`)

```bash
./bin/lynz split:plan examples/kanban --replicas=2 --port=8080
```

Output:

```bash
LYN_SERVICE=analytics INTERNAL_SERVICE_KEY=$INTERNAL_SERVICE_KEY lynz serve --service analytics --port 8081
LYN_SERVICE=analytics INTERNAL_SERVICE_KEY=$INTERNAL_SERVICE_KEY lynz serve --service analytics --port 8082

# Primary gateway:
LYN_SPLIT_SERVICES="analytics=http://127.0.0.1:8081,http://127.0.0.1:8082" INTERNAL_SERVICE_KEY=$INTERNAL_SERVICE_KEY lynz serve --port 8080
```

## 3. Built-In Mesh Security & Reliability

- **HMAC-SHA256 `ServiceAuth`**: Short-lived signed tokens (`svc:<service>:<user_id>:<exp>.<sig>`) authenticate every gateway-to-worker RPC using `INTERNAL_SERVICE_KEY` and propagate the authenticated user ID safely.
- **Loop Protection (`X-Lyn-Hops`)**: `Mesh.checkHopCount` rejects circular chains exceeding `MAX_HOPS` (8) with `error.LoopDetected` -> HTTP `508 Loop Detected`.
- **Multi-Replica Round-Robin & Failover**: `Mesh.loadFromSplitSpec` parses `LYN_SPLIT_SERVICES` and distributes calls across all configured replica URLs via `mesh.nextReplicaUrl("analytics")`.
