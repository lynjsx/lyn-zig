# Lyn-Zig for Large Teams

## Folder Ownership & Modular Boundaries

Organize large repositories by domain under `ui/` (`ui/pages/billing/`, `ui/pages/inventory/`, `ui/api/billing.lynz`). Pair each domain with a `//lyn:service <domain>` directive so teams can scale heavy endpoints independently via `lynz split:plan`.

## Reviewing Public RPC Surfaces

Every server function called from a `.lynz` event handler becomes reachable via `POST /_lyn/rpc`. Run `lynz list --json` in CI to audit:
1. Every exposed RPC function and whether it carries `//lyn:auth`, `//lyn:permission`, or `//lyn:ratelimit`.
2. Every discovered Permission Object (`<button permission="...">`, `//lyn:permission`, `isAllowed(...)`) so RBAC catalogs stay clean and consistent.

## CI Gates

```bash
./bin/lynz check --format=github
zig build test
```
