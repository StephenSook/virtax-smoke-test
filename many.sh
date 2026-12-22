#!/usr/bin/env bash
# How many copies of one small machine fit on this server, and how fast 20 of them start at the same time.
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
NET=$(vx network create --name many --json | id)

say "== 2. How many copies fit"
free_now() { awk '/^MemAvailable/{printf "%d", $2/1024}' /proc/meminfo; }
S=$(vx machine create "$(image small)" --name small --memory 256M --net "eth0=$NET" --wait --json -- python -c "$(cat prog.py)" 64 | id); sleep 3
PS=$(capture "$S"); before=$(free_now); disks=(); for _ in $(seq 40); do disks+=("$(copy_of "$PS")"); done
one() { local t; t=$(now); vx machine create "$1" --point "$PS" --name "s$2" --net "eth0=$NET" --wait --json 2>>many.err | id >> many.txt; echo "$(ms "$t")" >> many.ms; }
: > many.txt; : > many.ms; : > many.err
t=$(now); for i in $(seq 0 19); do one "${disks[$i]}" "$i" & done; wait; say "      20 started at the same time: all running after $(ms "$t") ms, each call in ms: $(sorted < many.ms)"
: > many.ms; t=$(now); for i in $(seq 20 39); do one "${disks[$i]}" "$i" & done; wait; say "      20 more: $(ms "$t") ms, each: $(sorted < many.ms)"
alive=0; while read -r m; do [ -n "$(get "$m" /)" ] && alive=$((alive+1)); done < many.txt
is "copies that answer" "$alive" 40; after=$(free_now)
say "      memory that the server lost to 40 answering copies of a 256 MiB machine: $((before-after)) MiB; errors: $(sort many.err | uniq -c | head -2 | tr '\n' ';')"
result
