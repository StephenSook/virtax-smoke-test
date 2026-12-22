#!/usr/bin/env bash
# What is left after a machine's program, the storage program, the control program or the worker is gone.
. "$(dirname "$0")/lib.sh"

WRITE='import http.server,os,threading,time
n=0; slow=0.0
def w():
    global n,slow
    f=open("/data.log","a")
    while True:
        t=time.monotonic(); f.write("%d\n"%(n+1)); f.flush(); os.fsync(f.fileno()); n+=1; slow=max(slow,time.monotonic()-t); time.sleep(0.002)
threading.Thread(target=w,daemon=True).start()
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s):
        global slow
        s.send_response(200); s.end_headers(); s.wfile.write(b"%d %d"%(n,slow*1000))
        if s.path=="/reset": slow=0.0
    def log_message(s,*a): pass
http.server.ThreadingHTTPServer(("",8080),H).serve_forever()'
NET=$(vx network create --name f --json | id); BOOT=$(image boot)
mk() { local d; d=$(vx disk copy "$BOOT" --json | id); vx machine create "$d" --name "$1" --memory 512M --net "eth0=$NET" --wait --json -- python -c "$WRITE" | id; }
biggest() { ps -C virtax-vmm -o pid= --sort=-rss | head -1 | tr -d ' '; }   # with one machine on the server, this is its program
direct() { curl -fsS -m 3 "http://$1:8080/" 2>/dev/null | cut -d' ' -f1; }   # from the server straight to the machine, not through virtax's programs
health() { vx node list --json | jq -r '.members[] | select(.kind=="worker") | .health'; }
no() { local what=$1; shift; local o rc; o=$("$@" 2>&1); rc=$?; say "      $what: exit $rc$(grep -m1 '^error' <<<"$o" | cut -c1-260 | sed 's/^/, /')"; return $rc; }
M=$(mk one); sleep 3

say "== 1. A machine's own program (virtax-vmm) is killed while the machine writes and flushes"
for try in 1 2 3; do
  p=$(biggest); [ -n "$p" ] || { skip "no program found for $M"; break; }
  told=$(get "$M" / | cut -d' ' -f1); sudo kill -9 "$p"; t=$(now)
  for _ in $(seq 60); do s=$(phase "$M"); [ "$s" != running ] && break; sleep 0.25; done; seen=$(ms "$t")
  say "      try $try: the cluster says [$s] after $seen ms; $(vx machine get "$M" --json | jq -c '{phase,why,ended,failure} | with_entries(select(.value!=null))' 2>/dev/null)"
  [ "$s" = running ] || no "start it again" vx machine start "$M" --wait
  sleep 2; kept=$(in_it "$M" sh -c "awk -v t=$told '\$1==t{print; exit}' /data.log"); is "the last flushed number that was told ($told) is on the disk" "$kept" "$told"
done

say "== 2. The storage program is killed under a writing machine"
get "$M" /reset >/dev/null; a=$(get "$M" / | cut -d' ' -f1); sudo systemctl kill --kill-whom=main -s KILL virtax-storage.service; sleep 8; r=$(get "$M" /)
say "      number before $a, 8 s later [${r%% *}], slowest flush ${r##* } ms, phase $(phase "$M"), storage $(systemctl is-active virtax-storage), worker $(systemctl is-active virtax-worker)"
[ "${r%% *}" -gt "$a" ] 2>/dev/null && ok "the machine writes on" || bad "the machine does not write on"

say "== 3. The control program is killed"
a=$(get "$M" / | cut -d' ' -f1); sudo systemctl kill --kill-whom=main -s KILL virtax-control.service; t=$(now)
for _ in $(seq 120); do timeout 3 vx machine list >/dev/null 2>&1 && break; sleep 0.25; done; say "      the API answers again after $(ms "$t") ms"
sleep 1; b=$(get "$M" / | cut -d' ' -f1); [ "${b:-0}" -gt "$a" ] && ok "the machine ran on ($a, then $b)" || bad "the machine did not run on ($a, then ${b:-nothing})"

say "== 4. The worker is stopped and stays away"
N=$(mk two); sleep 3; ip=$(in_it "$N" ip -4 -o addr show eth0 | awk '{print $4}' | cut -d/ -f1); D=$(vx machine get "$N" --json | jq -r '.. | .disk? // empty' | head -1); told=$(get "$N" / | cut -d' ' -f1)
sudo systemctl stop virtax-worker.service; t=$(now); say "      programs of machines still there: $(pgrep -xc virtax-vmm)"
for _ in $(seq 120); do [ "$(health)" = dead ] && break; sleep 0.5; done; say "      the cluster calls it [$(health)] after $(ms "$t") ms; the machine is still called [$(phase "$N")]"
a=$(direct "$ip"); sleep 2; b=$(direct "$ip"); say "      asked directly, the machine on the dead worker counts [$a], 2 s later [$b]"
no "a command in the machine" timeout 10 vx machine exec "$N" --no-terminal -- true
no "a point of it" timeout 20 vx machine capture "$N"
no "a copy of its disk" timeout 20 vx disk copy "$D"
no "a new machine" timeout 20 vx machine create "$(vx disk copy "$BOOT" --json | id)" --name three --net "eth0=$NET"
no "ask it to stop" timeout 20 vx machine stop "$N" --force; say "      phase now [$(phase "$N")], wanted [$(vx machine get "$N" --json | jq -r '.wanted // empty')]"
no "remove it, its worker still away" timeout 20 vx machine remove "$N"
no "a copy of its disk after that" timeout 20 vx disk copy "$D"
a=$(direct "$ip"); sleep 2; b=$(direct "$ip"); say "      asked directly, the REMOVED machine counts [$a], 2 s later [$b]; the list of machines holds it: $(vx machine list --json | jq --arg m "$N" '[.machines[] | select(.id==$m)] | length')"
[ "${b:-0}" -gt "${a:-0}" ] && say "      SO A MACHINE THAT THE CLUSTER REMOVED STILL RUNS AND WRITES"
C=$(vx disk copy "$D" --json 2>/dev/null | id)

say "== 5. The worker comes back"
sudo systemctl start virtax-worker.service; t=$(now); for _ in $(seq 120); do [ "$(health)" = alive ] && break; sleep 0.5; done; say "      [$(health)] after $(ms "$t") ms"; sleep 5
say "      the removed machine, asked directly: [$(direct "$ip")]; the other machine: [$(phase "$M")], number $(get "$M" / | cut -d' ' -f1)"
[ -n "$C" ] || C=$(vx disk copy "$D" --json 2>/dev/null | id)
if [ -n "$C" ]; then vx disk wait "$C" >/dev/null 2>&1; X=$(vx machine create "$C" --name again --memory 512M --net "eth0=$NET" --wait --json -- sleep infinity | id)
  say "      a new machine from the removed machine's disk: last number $(in_it "$X" tail -n 1 /data.log), told before the worker went away: $told"; else say "      no copy of the removed machine's disk could be made"; fi
result
