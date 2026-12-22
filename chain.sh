#!/usr/bin/env bash
# A long chain: many points of one machine, one after the other. Each line is written at once, so a stop shows its place.
POOL=${POOL:-40GiB} # each point takes about 200 MiB of the pool here; a full pool stops the machine without an error
. "$(dirname "$0")/lib.sh"

cat > prog.py <<'P'
import http.server, os, sys, threading, time
ballast = bytearray(int(sys.argv[1]) << 20); busy = False; gap = 0.0
for i in range(0, len(ballast), 4096): ballast[i:i+16] = os.urandom(16)
def watch():
    global gap
    last = time.monotonic()
    while True:
        time.sleep(0.0005); t = time.monotonic(); gap = max(gap, t - last); last = t
def write():
    n = 0
    while True:
        if not busy: time.sleep(0.01); continue
        n = (n + 1) % 256
        for i in range(0, len(ballast), 4096): ballast[i] = n
for f in (watch, write): threading.Thread(target=f, daemon=True).start()
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s):
        global gap, busy
        if s.path == '/reset': gap = 0.0
        if s.path == '/busy': busy = True
        if s.path == '/calm': busy = False
        s.send_response(200); s.end_headers(); s.wfile.write(f"{time.time():.4f} {gap*1000:.1f} {time.monotonic():.3f}".encode())
    def log_message(s, *a): pass
http.server.ThreadingHTTPServer(("", 8080), H).serve_forever()
P
NET=$(vx network create --name forks --json | id); BOOT=$(image boot)
M=$(vx machine create "$BOOT" --name source --cpus 2 --memory 1G --net "eth0=$NET" --wait --json -- python -c "$(cat prog.py)" 256 | id)
for _ in $(seq 40); do [ -n "$(get "$M" /)" ] && break; sleep 0.5; done
CHAIN=${CHAIN:-70}; LIMIT=60
say "== 2. $CHAIN points of one machine, one after the other"
miss=0; for i in $(seq "$CHAIN"); do
  t=$(now); L=$(vx machine capture "$M" --json 2>err | id); a=$(ms "$t")
  if [ -z "$L" ]; then miss=$((miss+1)); say "      point $i was refused after $a ms: $(grep -m2 -v '^{' err | tr '\n' ' ' | cut -c1-200)"
  elif ! vx point wait "$L" >/dev/null 2>err; then miss=$((miss+1)); say "      point $i is not ready after $(ms "$t") ms: $(tr '\n' ' ' < err | cut -c1-200)"; vx point get "$L" --json | tr -d ' \n' | cut -c1-900 | tee -a "$OUT"; echo
  else good=$L; case $i in 1|2|10|20|30|40|50|60|6?|70) say "      point $i: call $a ms, ready after $(ms "$t") ms";; esac; fi
  [ $miss -lt 3 ] || break
done
is "points that did not get ready" "$miss" 0
[ -n "$(get "$M" /)" ] && ok "the source still answers" || bad "the source does not answer any more"
t=$(now); X=$(vx machine create "$(copy_of "$good")" --point "$good" --name last --net "eth0=$NET" --wait --json | id)
[ -n "$(get "$X" /)" ] && ok "a machine from the newest good point answers, $(ms "$t") ms with its disk copy" || bad "a machine from the newest good point does not answer"
result
