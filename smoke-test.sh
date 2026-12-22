#!/usr/bin/env bash
# A smoke test of virtax on one empty Linux server: install, a machine, a public port, a point and copies of it,
# egress rules, hibernate and wake, shared memory, and a killed worker program.
# Steps follow https://docs.virtax.dev/setup/install/one-server and the quickstart.
# Needs: an x86-64 server that can be wiped, /dev/kvm, kernel 6.17 or later, sudo without a password, jq.
# Never run it on a computer that holds anything of value: virtax has no uninstall command.
set -uo pipefail
VERSION=${VIRTAX_VERSION:-0.1.18}
RUNS=${RUNS:-20}
WORK=${WORK:-$HOME/virtax-smoke-test}
BASE=https://storage.googleapis.com/virtax-releases
mkdir -p "$WORK"; cd "$WORK" || exit 1
OUT=$WORK/result.txt; : > "$OUT"
passed=0; failed=0; skipped=0
say()  { printf '%s\n' "$*" | tee -a "$OUT"; }
ok()   { passed=$((passed+1));  say "PASS  $*"; }
bad()  { failed=$((failed+1));  say "FAIL  $*"; }
skip() { skipped=$((skipped+1)); say "COULD NOT CHECK  $*"; }
now()  { date +%s%N; }
ms()   { echo $(( ($(now) - $1) / 1000000 )); }
is()   { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: want [$3], got [$2]"; fi; }

say "== 0. The server"
say "kernel $(uname -r); $(nproc) processors; $(free -h | awk '/Mem/{print $2}') memory; $(lscpu | sed -n 's/^Model name: *//p')"
[ -e /dev/kvm ] || { bad "/dev/kvm is missing"; exit 1; }
sudo -n true    || { bad "sudo asks for a password"; exit 1; }
if [ -r "/boot/config-$(uname -r)" ]; then
  grep -q '^CONFIG_MAPPING_DIRTY_HELPERS=y' "/boot/config-$(uname -r)" && ok "the kernel has CONFIG_MAPPING_DIRTY_HELPERS" || bad "the kernel lacks CONFIG_MAPPING_DIRTY_HELPERS"
else skip "kernel options: no file in /boot"; fi

say "== 1. Install $VERSION"
card=$(ip -j route get 1.1.1.1 | jq -r '.[0].dev'); addr=$(ip -j route get 1.1.1.1 | jq -r '.[0].prefsrc')
install -d -m 700 "$HOME/.ssh"
[ -f "$HOME/.ssh/id_ed25519" ] || ssh-keygen -q -t ed25519 -N '' -f "$HOME/.ssh/id_ed25519"
grep -qF "$(cut -d' ' -f2 "$HOME/.ssh/id_ed25519.pub")" "$HOME/.ssh/authorized_keys" 2>/dev/null || cat "$HOME/.ssh/id_ed25519.pub" >> "$HOME/.ssh/authorized_keys"
chmod 600 "$HOME/.ssh/authorized_keys"; chmod go-w "$HOME"
sudo systemctl start ssh; ssh-keyscan -H "$addr" >> "$HOME/.ssh/known_hosts" 2>/dev/null
ssh -o BatchMode=yes "$USER@$addr" 'sudo -n true' || { bad "ssh to this server does not work"; exit 1; }
sudo sysctl -qw net.ipv4.conf.all.rp_filter=2
sudo iptables -I FORWARD -s 10.64.0.0/10 -j ACCEPT
sudo iptables -I FORWARD -d 10.64.0.0/10 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
for f in virtax-install-linux-x86_64 SHA256SUMS; do curl -fsSLO "$BASE/releases/$VERSION/$f" || { bad "download of $f"; exit 1; }; done
grep ' virtax-install-linux-x86_64$' SHA256SUMS | sha256sum -c --quiet || { bad "checksum of the installer"; exit 1; }
install -m 755 virtax-install-linux-x86_64 virtax-install
[ -f cluster.toml ] || ./virtax-install init --example single-node >/dev/null
sed -i "s/^version = \"latest\"/version = \"$VERSION\"/; s/ubuntu@192\.0\.2\.10/$USER@$addr/; s/192\.0\.2\.10/$addr/g; s/^outside = .*/outside = \"$card\"/; s/^size = \"64GiB\"/size = \"${POOL:-12GiB}\"/" cluster.toml
./virtax-install up cluster.toml --dry-run > dry-run.log 2>&1 || { bad "dry run, see dry-run.log"; exit 1; }
t=$(now); ./virtax-install up cluster.toml > install.log 2>&1; rc=$?
[ $rc = 0 ] && ok "install in $(( $(ms "$t") / 1000 )) s" || { bad "install ended with code $rc"; tail -20 install.log; exit 1; }
curl -fsSL "$BASE/install-vx.sh" | VIRTAX_VERSION=$VERSION sh >/dev/null || { bad "install of vx"; exit 1; }
export PATH="$HOME/.local/bin:$PATH" VIRTAX_API="$addr"
VIRTAX_API_KEY=$(cat .virtax-state/api-key); export VIRTAX_API_KEY
[ -n "${GITHUB_ACTIONS:-}" ] && echo "::add-mask::$VIRTAX_API_KEY"
for _ in $(seq 60); do [ "$(vx node list | grep -c alive)" -ge 2 ] && break; sleep 1; done
n=$(vx node list | grep -c alive); [ "$n" -ge 2 ] && ok "worker and ingress are alive" || bad "$n of 2 nodes alive after 60 s"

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
sleep 1; curl -fsS -m 10 "http://$PORT/" >/dev/null && ok "the public port answers" || bad "the public port does not answer"

say "== 3. A point and $RUNS copies of it"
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
is "every copy counts on from the point (5)" "$(awk '{print $4}' starts.txt | sort -u | tr '\n' ' ')" "5 "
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

say "== Result: $passed passed, $failed failed, $skipped could not be checked"
[ "$failed" = 0 ]
