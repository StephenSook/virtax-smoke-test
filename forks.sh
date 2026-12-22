#!/usr/bin/env bash
# Points and the machines started from them: clocks, names, refusals, pauses, how many fit, and a long chain.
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
offset() { local a b g; a=$(date +%s.%N); g=$(get "$1" / | cut -d' ' -f1); b=$(date +%s.%N); awk -v a="$a" -v b="$b" -v g="$g" 'BEGIN{ if (g=="") print "NO ANSWER"; else printf "%.2f s (known to %.2f)", g-(a+b)/2, (b-a)/2 }'; }

say "== 1. The clock of a machine against the server's clock"
say "      a machine that never stopped: $(offset "$M")"
P=$(capture "$M"); sleep 30
C=$(vx machine create "$(copy_of "$P")" --point "$P" --name late --net "eth0=$NET" --wait --json | id)
say "      a copy started 30 s after the capture, at once: $(offset "$C")"; sleep 10; say "      the same copy 10 s later: $(offset "$C")"
vx machine hibernate "$C" --wait >/dev/null 2>&1; sleep 20; vx machine wake "$C" --wait >/dev/null 2>&1
say "      after 20 s of hibernation, at once: $(offset "$C")"; sleep 10; say "      10 s later: $(offset "$C")"

say "== 2. What a copy shares with its source"
for f in 'hostname' 'cat /proc/sys/kernel/random/boot_id' 'cat /proc/uptime' 'ip -4 -o addr show eth0' 'cat /sys/class/net/eth0/address' 'cat /etc/hosts'; do
  a=$(in_it "$M" sh -c "$f" 2>/dev/null | tr -s ' \n' ' '); b=$(in_it "$C" sh -c "$f" 2>/dev/null | tr -s ' \n' ' ')
  [ "$a" = "$b" ] && say "      SAME       $f: $a" || say "      different  $f: [$a] and [$b]"
done

say "== 3. What is refused, in the words of vx"
no() { local what=$1; shift; local o rc; o=$("$@" 2>&1); rc=$?; say "      $what: exit $rc$(grep -m1 '^error' <<<"$o" | cut -c1-260 | sed 's/^/, /')"; }
D=$(copy_of "$P")
no "a machine from the point with no net named" vx machine create "$D" --point "$P" --name m1
no "a machine from the point with one net too many" vx machine create "$D" --point "$P" --name m2 --net "eth0=$NET" --net "eth1=$NET"
get "$M" /busy >/dev/null; sleep 1
P2=$(vx machine capture "$M" --json | id); t=$(now); B2=$(boot_of "$P2")
no "a copy of the point's disk right after the capture" vx disk copy "$B2"
vx point wait "$P2" >/dev/null 2>&1; say "      the point of a machine that had written 256 MiB was ready after $(ms "$t") ms"
P3=$(vx machine capture "$C" --json | id); vx machine stop "$C" --force >/dev/null 2>&1
no "waiting for a point whose machine was stopped right after the capture" timeout 60 vx point wait "$P3"

say "== 4. How long a machine stands still while a point is taken, seen from inside (longest gap in ms, 10 captures each)"
gaps() { for _ in $(seq 10); do get "$M" /reset >/dev/null; [ "$1" = yes ] && p=$(vx machine capture "$M" --json | id); sleep 0.4; get "$M" / | cut -d' ' -f2; [ "$1" = yes ] && vx point wait "$p" >/dev/null 2>&1; done | sorted; }
get "$M" /calm >/dev/null; sleep 1
say "      quiet, no capture:           $(gaps no)"; say "      quiet, capture:              $(gaps yes)"
get "$M" /busy >/dev/null; sleep 1
say "      writing 256 MiB, no capture: $(gaps no)"; say "      writing 256 MiB, capture:    $(gaps yes)"
get "$M" /calm >/dev/null

say "== 5. A chain: 70 points of one machine, one after the other"
: > chain.txt; for i in $(seq 70); do t=$(now); L=$(vx machine capture "$M" --json 2>>chain.err | id); vx point wait "$L" >/dev/null 2>>chain.err || echo "point $i failed" >> chain.err; echo "$i $(ms "$t")" >> chain.txt; done
say "      ms for a point until it is ready, number 1, 10, 30, 60, 63 to 70: $(awk '$1==1||$1==10||$1==30||$1==60||$1>=63{printf "%s ",$2}' chain.txt)"
say "      errors: $(sort chain.err 2>/dev/null | uniq -c | head -3 | tr '\n' ';')"
t=$(now); X=$(vx machine create "$(copy_of "$L")" --point "$L" --name last --net "eth0=$NET" --wait --json | id)
[ -n "$(get "$X" /)" ] && ok "a machine from the 70th point answers, $(ms "$t") ms with its disk copy" || bad "a machine from the 70th point does not answer"

say "== 6. How many copies fit"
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
