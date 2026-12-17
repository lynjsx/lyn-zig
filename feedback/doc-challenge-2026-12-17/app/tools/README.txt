Reproduction helpers (paths are absolute to the original scratch dir; adjust):
- restart.sh PORT     : (re)start `lynz serve --port PORT` in the app dir
- restart-sa.sh       : (re)start the standalone binary (zig-out/bin/challenge, port 9261)
- rpc.sh PORT BODY    : POST a JSON body to /_lyn/rpc with X-Lyn-Rpc: 1
- cdp.mjs plan.json   : headless Chrome driver (CDP_PORT env, default 9269); plan-*.json are the runs used in the report
- gen-data.py-style inputs were generated inline (see report); large generated files are omitted
- diagproj/           : the bad .lynz files used for the diagnostics check
