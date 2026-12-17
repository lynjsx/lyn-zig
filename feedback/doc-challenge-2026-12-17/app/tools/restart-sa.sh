#!/bin/bash
pkill -f "zig-out/bin/challenge" 2>/dev/null; sleep 0.3
cd /private/tmp/claude-501/s/977337805110/scratchpad/doc-challenge/lyn-zig-app
nohup ./zig-out/bin/challenge > /private/tmp/claude-501/s/977337805110/scratchpad/zigtools/sa.log 2>&1 &
for i in $(seq 1 40); do curl -s -o /dev/null http://127.0.0.1:9261/deep && break; sleep 0.25; done
