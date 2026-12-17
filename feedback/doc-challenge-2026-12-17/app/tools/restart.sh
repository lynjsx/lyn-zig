#!/bin/bash
# restart lynz dev server on port ${1:-9260}
P=${1:-9260}
shift
pkill -f "lynz serve.*--port $P" 2>/dev/null
pkill -f "zig-out/bin/lynz serve.*--port $P" 2>/dev/null
sleep 0.5
cd /private/tmp/claude-501/s/977337805110/scratchpad/doc-challenge/lyn-zig-app
nohup ../lyn-zig-wt/bin/lynz serve --port $P "$@" > /private/tmp/claude-501/s/977337805110/scratchpad/zigtools/serve-$P.log 2>&1 &
for i in $(seq 1 60); do curl -s -o /dev/null http://127.0.0.1:$P/api/health && break; sleep 0.5; done
cat /private/tmp/claude-501/s/977337805110/scratchpad/zigtools/serve-$P.log
