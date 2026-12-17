#!/bin/bash
# rpc.sh PORT BODY [extra curl args]
P=$1; B=$2; shift 2
curl -s -o /tmp/zrpc.out -w "%{http_code} " -X POST http://127.0.0.1:$P/_lyn/rpc -H 'Content-Type: application/json' -H 'X-Lyn-Rpc: 1' "$@" --data-binary "$B"; head -c 400 /tmp/zrpc.out; echo
