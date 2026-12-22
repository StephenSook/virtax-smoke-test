#!/usr/bin/env bash
# The basics of virtax on one empty Linux server: install, a machine, a public port, a point and copies of it,
# egress rules, hibernate and wake, shared memory, and a killed worker program.
. "$(dirname "$0")/lib.sh"

say "== 2. A machine, a file, a public port"
NET=$(vx network create --name first --json | jq -r .id)
BOOT=$(vx disk from-image docker.io/library/python:3.12-alpine --name boot --json | jq -r .id)
t=$(now); timeout 300 vx disk wait "$BOOT" >/dev/null && ok "disk from an image in $(ms "$t") ms" || bad "disk from an image"
PROG='import http.server,random,secrets,os,time
random.seed(); n=0; start=time.monotonic()
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s):
        global n; n+=1; s.send_response(200); s.end_headers()
        s.wfile.write(f"{n} {random.getrandbits(32):08x} {secrets.token_hex(4)} {os.uname().nodename}".encode())
    def log_message(s,*a): pass
http.server.HTTPServer(("",8080),H).serve_forever()'
t=$(now); M=$(vx machine create "$BOOT" --name source --cpus 1 --memory 512M --net "eth0=$NET" --wait --json -- python -c "$PROG" | jq -r .id)
say "      first machine running after $(ms "$t") ms (a cold boot, one try)"
ask() { vx machine exec "$1" --no-terminal -- wget -qO- http://127.0.0.1:8080/ 2>/dev/null; }
sleep 2; for _ in 1 2 3; do a=$(ask "$M"); done; is "the counter in memory is 3" "${a%% *}" 3
echo before | vx machine fs write "$M" /state.txt
PORT=$(vx port allocate ports tcp --to "$M:eth0:8080" --json | jq -r '"\(.address):\(.port)"')
NET2=$(vx network create --name second --json | jq -r .id)
t=$(now); D2=$(vx disk copy "$BOOT" --json | jq -r .id); timeout 60 vx disk wait "$D2" >/dev/null 2>&1; rc=$?; say "      a copy of the disk of a running machine: ready after $(ms "$t") ms (exit $rc)"
OTHER=$(vx machine create "$D2" --name caller --net "eth0=$NET2" --wait --json --command sleep -- infinity | jq -r .id)
sleep 1; vx machine exec "$OTHER" --no-terminal -- wget -T 10 -qO- "http://$PORT/" >/dev/null && ok "the public port answers a machine of another network" || skip "the public port: no answer inside one server, two-servers.sh asks from another computer"
curl -fsS -m 5 "http://$PORT/" >/dev/null 2>&1 && say "      the server itself can reach its public port" || say "      the server itself cannot reach its public port: ask from another computer or from a machine"

say "== 3. A point and $RUNS copies of it"
last=$(ask "$M"); last=${last%% *}
t=$(now); P=$(vx machine capture "$M" --name p --json | jq -r .id); c=$(ms "$t"); vx point wait "$P" >/dev/null; say "      capture call $c ms, ready after $(ms "$t") ms"
PB=$(vx point get "$P" --json | jq -r '.disks[] | select(.name=="boot") | .disk')
echo after | vx machine fs write "$M" /state.txt; for _ in 1 2 3 4; do ask "$M" >/dev/null; done
: > starts.txt; ids=()
for i in $(seq "$RUNS"); do
  D=$(vx disk copy "$PB" --name "c$i" --json | jq -r .id); vx disk wait "$D" >/dev/null
  t=$(now); C=$(vx machine create "$D" --point "$P" --name "c$i" --net "eth0=$NET" --wait --json | jq -r .id); r=$(ms "$t")
  f=$(ask "$C"); echo "$i $r $(ms "$t") $f" >> starts.txt; ids+=("$C")
  if [ "$i" -gt 3 ]; then vx machine stop "$C" --force --wait >/dev/null && vx machine remove "$C" --disks all >/dev/null; fi
done
is "copies made" "$(wc -l < starts.txt)" "$RUNS"
is "every copy counts on from the point ($last)" "$(awk '{print $4}' starts.txt | sort -u | tr '\n' ' ')" "$((last+1)) "
is "a copy has the file from before the change" "$(vx machine fs read "${ids[0]}" /state.txt)" before
is "the source kept its own change" "$(vx machine fs read "$M" /state.txt)" after
say "      start call in ms, sorted: $(awk '{print $2}' starts.txt | sort -n | tr '\n' ' ')"
say "      to the first answer in ms, sorted: $(awk '{print $3}' starts.txt | sort -n | tr '\n' ' ')"
say "      different values of Python random: $(awk '{print $5}' starts.txt | sort -u | wc -l) of $RUNS, of secrets: $(awk '{print $6}' starts.txt | sort -u | wc -l) of $RUNS"

say "== 4. Does a copy keep the rule that its source sends nothing out?"
vx machine egress "$M" eth0 --none >/dev/null
out() { vx machine exec "$1" --no-terminal -- timeout 5 python -c '
import socket
try: socket.create_connection(("1.1.1.1", 443), 3); print("out")
except OSError: print("cut")' 2>/dev/null; }   # an empty answer means that the command itself failed
is "the source is cut off" "$(out "$M")" cut
P2=$(vx machine capture "$M" --name cut --json | jq -r .id); vx point wait "$P2" >/dev/null
D=$(vx disk copy "$(vx point get "$P2" --json | jq -r '.disks[]|select(.name=="boot")|.disk')" --json | jq -r .id); vx disk wait "$D" >/dev/null
X=$(vx machine create "$D" --point "$P2" --name cut-copy --net "eth0=$NET" --wait --json | jq -r .id); sleep 1
say "      copy made with no --egress flag: $(case "$(out "$X")" in out) echo 'IT REACHES THE INTERNET';; cut) echo 'it is cut off too';; *) echo 'NO ANSWER, not checked';; esac)"
vx machine egress "$M" eth0 --all >/dev/null; [ "$(out "$M")" = out ] && ok "the check can see an open way out" || bad "the check never sees a way out, so section 4 says nothing"

say "== 5. Hibernate and wake"
b=$(ask "$M"); t=$(now); vx machine hibernate "$M" --wait >/dev/null && say "      hibernated in $(ms "$t") ms"
t=$(now); vx machine wake "$M" --wait >/dev/null && say "      awake in $(ms "$t") ms"
a=$(ask "$M"); is "the counter went on after the wake" "${a%% *}" "$(( ${b%% *} + 1 ))"

say "== 6. Memory that copies share"
for p in $(pgrep -x virtax-vmm); do sudo awk -v p="$p" '/^Rss:/{r=$2}/^Pss:/{s=$2}/^Private_Dirty:/{d=$2}END{printf "      pid %s: resident %d MiB, fair share %d MiB, private %d MiB\n",p,r/1024,s/1024,d/1024}' "/proc/$p/smaps_rollup"; done | tee -a "$OUT"

say "== 7. The worker program is killed. Do the machines live on?"
b=$(ask "$M"); before=$(pgrep -x virtax-vmm | sort | tr '\n' ' ')
sudo systemctl kill --kill-whom=main -s KILL virtax-worker.service; sleep 1; t=$(now)
for _ in $(seq 90); do [ -n "$(ask "$M")" ] && break; sleep 1; done
a=$(ask "$M"); say "      reachable again after $(ms "$t") ms; counter $b then $a"
is "the same machine processes run" "$(pgrep -x virtax-vmm | sort | tr '\n' ' ')" "$before"

result
