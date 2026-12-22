#!/usr/bin/env bash
# How long things take, with many repeats and percentiles. Numbers count only on a real server: a virtual one adds its own noise.
# REPEAT=100 bash speed.sh
. "$(dirname "$0")/lib.sh"
REPEAT=${REPEAT:-30}
pct() { # one number per line in, one row out
  sort -n | awk -v n="$1" '{a[NR]=$1} function q(p){i=int(p*NR+0.999999); if(i<1)i=1; return a[i]} END{ if(!NR){printf "      %-46s NO VALUES\n",n; exit} printf "      %-46s n %4d  min %8.1f  p50 %8.1f  p90 %8.1f  p99 %8.1f  max %8.1f\n",n,NR,a[1],q(.5),q(.9),q(.99),a[NR]}' | tee -a "$OUT"; }
took() { local t; t=$(now); "$@" >/dev/null 2>>speed.err; local rc=$?; [ $rc = 0 ] || { echo "$1 $2 $3 ended with $rc" >> speed.err; return 1; }; awk -v a="$t" -v b="$(now)" 'BEGIN{printf "%.1f\n",(b-a)/1e6}'; }
: > speed.err

say "== 1. The server"
say "      virtual or real: $(systemd-detect-virt || true); clock source $(cat /sys/devices/system/clocksource/clocksource0/current_clocksource); governor $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo unknown); load $(cut -d' ' -f1-3 /proc/loadavg)"
say "      disk under the worker: $(findmnt -no SOURCE,FSTYPE -T /var/lib | tr -s ' ')"
say "      All times in ms. They include the vx program itself: see the first row."
for _ in $(seq "$REPEAT"); do took vx node list; done | pct "one call that changes nothing (vx node list)"

NET=$(vx network create --name speed --json | id); BOOT=$(image boot)
PROG='import http.server,os,time
hot=bytearray(128<<20)
for i in range(0,len(hot),4096): hot[i:i+8]=os.urandom(8)
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s):
        t=time.perf_counter(); x=0
        if s.path=="/touch":
            for i in range(0,len(hot),4096): x^=hot[i]
        if s.path=="/fsync":
            f=os.open("/f",os.O_CREAT|os.O_WRONLY); r=[]
            for i in range(200):
                a=time.perf_counter(); os.pwrite(f,b"x"*4096,(i%64)*4096); os.fsync(f); r.append(f"{(time.perf_counter()-a)*1000:.3f}")
            os.close(f); b="\n".join(r)
        else: b=f"{(time.perf_counter()-t)*1000:.3f}"
        s.send_response(200); s.end_headers(); s.wfile.write(b.encode())
    def log_message(s,*a): pass
http.server.ThreadingHTTPServer(("",8080),H).serve_forever()'
M=$(vx machine create "$BOOT" --name source --cpus 1 --memory 512M --net "eth0=$NET" --wait --json -- python -c "$PROG" | id)
for _ in $(seq 60); do [ -n "$(get "$M" /)" ] && break; sleep 0.5; done
P=$(capture "$M"); [ -n "$(get "$M" /)" ] && ok "the source answers" || bad "the source does not answer"

say "== 2. One at a time"
gone() { vx machine stop "$1" --force --wait >/dev/null 2>&1; vx machine remove "$1" --disks all >/dev/null 2>&1; }
: > start; : > answer; : > touch1; : > touch2; : > dcopy
for i in $(seq "$REPEAT"); do
  t=$(now); D=$(copy_of "$P"); ms "$t" >> dcopy
  t=$(now); C=$(vx machine create "$D" --point "$P" --name "s$i" --net "eth0=$NET" --wait --json 2>>speed.err | id); ms "$t" >> start
  [ -n "$(get "$C" /)" ] && ms "$t" >> answer
  get "$C" /touch >> touch1; echo >> touch1; get "$C" /touch >> touch2; echo >> touch2; gone "$C"
done; sed -i '/^$/d' touch1 touch2
pct "copy of the point's disk, ready" < dcopy; pct "start of a machine from a point, running" < start; pct "the same, to its first answer" < answer
pct "a copy reads 128 MiB for the first time" < touch1; pct "the same copy reads it again" < touch2
is "copies that answered" "$(wc -l < answer)" "$REPEAT"
for _ in $(seq "$REPEAT"); do t=$(now); p=$(vx machine capture "$M" --json 2>>speed.err | id); a=$(ms "$t"); vx point wait "$p" >/dev/null 2>&1; echo "$a $(ms "$t")"; vx point remove "$p" >/dev/null 2>&1; done > cap
cut -d' ' -f1 cap | pct "capture of a quiet machine, call returns"; cut -d' ' -f2 cap | pct "the same, point ready"
for _ in $(seq $((REPEAT/3+1))); do a=$(took vx machine hibernate "$M" --wait); b=$(took vx machine wake "$M" --wait); echo "$a $b"; done > hib
cut -d' ' -f1 hib | pct "hibernate"; cut -d' ' -f2 hib | pct "wake"
for i in $(seq $((REPEAT/3+1))); do D=$(vx disk copy "$BOOT" --json | id); vx disk wait "$D" >/dev/null 2>&1; t=$(now); C=$(vx machine create "$D" --name "cold$i" --net "eth0=$NET" --wait --json --command sleep -- infinity 2>>speed.err | id); ms "$t"; gone "$C"; done | pct "cold boot, running"
get "$M" /fsync | pct "write of 4 KiB and fsync inside a machine"

say "== 3. Many at the same time"
for k in 1 2 4 8 16; do
  disks=(); for _ in $(seq "$k"); do disks+=("$(copy_of "$P")"); done; : > par; : > par.id
  t=$(now); for i in $(seq 0 $((k-1))); do ( a=$(now); vx machine create "${disks[$i]}" --point "$P" --name "p$k-$i" --net "eth0=$NET" --wait --json 2>>speed.err | id >> par.id; ms "$a" >> par ) & done; wait; all=$(ms "$t")
  pct "$k starts at once (all after $all ms)" < par; while read -r m; do gone "$m"; done < par.id
done
say "      errors: $(sort speed.err | uniq -c | sort -rn | head -4 | tr '\n' ';')"
result
