#!/usr/bin/env bash
# What each step of a capture takes, in the words of virtax's own log: 10 captures of a quiet machine, 10 of a busy one.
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
NET=$(vx network create --name steps --json | id); BOOT=$(image boot)
M=$(vx machine create "$BOOT" --name source --cpus 2 --memory 1G --net "eth0=$NET" --wait --json -- python -c "$(cat prog.py)" 64 | id)
for _ in $(seq 40); do [ -n "$(get "$M" /)" ] && break; sleep 0.5; done
steps() { # name of the case
  local since; since=$(date '+%Y-%m-%d %H:%M:%S.%N'); sleep 1
  for _ in $(seq 10); do
    get "$M" /reset >/dev/null; p=$(vx machine capture "$M" --json | id); sleep 0.4
    say "      longest gap inside: $(get "$M" / | cut -d' ' -f2) ms"; vx point wait "$p" >/dev/null 2>&1
  done
  say "== $1: every log line that names a time"
  # The machine's own process writes to a file beside its socket, the worker to the journal.
  { sudo sh -c 'for f in $(find /run/virtax/vmm -type f); do tail -n +$(($(cat "/tmp/seen$(basename "$f")" 2>/dev/null || echo 0)+1)) "$f"; wc -l < "$f" > "/tmp/seen$(basename "$f")"; done'
    sudo journalctl --since "$since" --no-pager -o cat; } | sed -E 's/\x1b\[[0-9;]*m//g; s/^[0-9TZ:.-]+ +//' > lines.txt; say "      $(wc -l < lines.txt) lines in the logs"
  grep -aE '[a-z_]+_us=|took=|held|still|state is taken|froze' lines.txt | cut -c1-700 | tee -a "$OUT"
}
sudo ls -la /run/virtax/vmm
get "$M" /calm >/dev/null; sleep 1; steps quiet
get "$M" /busy >/dev/null; sleep 1; steps "writing 64 MiB all the time"
get "$M" /calm >/dev/null
say "== every kind of line, with its count"; sed -E 's/[0-9]+/N/g; s/(mch|pnt|lay|vol|dsk)_[0-9a-fN]+/\1/g' lines.txt | cut -c1-160 | sort | uniq -c | sort -rn | head -60 | tee -a "$OUT"
result
