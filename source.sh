#!/usr/bin/env bash
# Can virtax be built from its public source, changed, and run? Ubuntu 24.04, the system its build is written for.
# Also runs the team's own test of guest and host services (plugins/try) with a registry on this server.
set -uo pipefail
TAG=v${VIRTAX_VERSION:-0.1.18}; SRC=$HOME/virtax-src; HERE=$(cd "$(dirname "$0")" && pwd)
LOG=$(mktemp); note() { printf '%s\n' "$*" | tee -a "$LOG"; }
step() { local what=$1 s=$SECONDS; shift; if "$@" > step.log 2>&1; then note "PASS  $what in $((SECONDS-s)) s"; else note "FAIL  $what after $((SECONDS-s)) s"; tail -25 step.log; exit 1; fi; }
git clone -q --depth 1 -b "$TAG" https://github.com/boxd-sh/virtax "$SRC" && cd "$SRC" || exit 1
step "the build's tools (./setup --release)" ./setup --release
export PATH="$HOME/.cargo/bin:$PATH"
# One small change in the kernel part: a net with rules lets nothing out that no rule names. In the release it lets it out.
awk '/^fn first_match/{f=1} f&&/^    true$/{sub("true","false"); f=0; n++} {print} END{exit n!=1}' worker/ebpf/src/egress.rs > egress.new && mv egress.new worker/ebpf/src/egress.rs || { note "FAIL  the change does not fit"; exit 1; }
git diff --stat | cat
step "virtax-vmm built" cargo build --release --locked -p virtax-vmm
step "virtax-worker built, with the changed kernel part" cargo build --release --locked -p virtax-worker
rustup target add x86_64-unknown-linux-musl >/dev/null 2>&1
step "the team's two try services built" cargo build --release --locked -p virtax-services-try --target x86_64-unknown-linux-musl
note "      disk used by the build: $(du -sh target | cut -f1), free: $(df -h --output=avail / | tail -1)"
at=$(ip -j route get 1.1.1.1 | jq -r '.[0].prefsrc')
docker run -d -p 5000:5000 --name registry registry:2 >/dev/null 2>&1
for s in guest host; do mkdir -p "img/$s/bin"; cp "target/x86_64-unknown-linux-musl/release/try-$s-service" "img/$s/bin/"
  printf 'FROM scratch\nCOPY bin /bin\nENTRYPOINT ["/bin/try-%s-service"]\n' $s > "img/$s/Dockerfile"
  docker build -q -t "localhost:5000/try/$s:1" "img/$s" >/dev/null && docker push -q "localhost:5000/try/$s:1" >/dev/null || note "FAIL  the image of the $s service"; done
CLUSTER_EXTRA="
[[cluster.guest_services]]
name = \"try-echo\"
image = \"$at:5000/try/guest:1\"
command = [\"/bin/try-guest-service\"]
hooks = [\"before-capture\", \"after-start-from-point\", \"after-wake\"]

[[cluster.host_services]]
name = \"try-who\"
at = \"10.64.255.250\"
image = \"$at:5000/try/host:1\""
cd "$HERE" || exit 1
. "$HERE/lib.sh"
cat "$LOG" >> "$OUT"

say "== 1. The team's own test of services (plugins/try/show)"
KEEP=1 bash "$SRC/plugins/try/show" > show.txt 2>&1; rc=$?
grep -E '^(ok|FAIL) ' show.txt | sed 's/^/      /' | tee -a "$OUT"; [ $rc = 0 ] && ok "all of it is shown" || { bad "it ended with code $rc"; tail -5 show.txt; }

say "== 2. Which machine does the guest service of a copy think it is in?"
says() { printf '\x0a\x02hi' | vx machine call "$1" try-echo /virtax.echo.Echo/Say | strings | head -2 | tr '\n' ' '; }
C=$(vx machine list --json | jq -r '.machines[] | select(.name=="services-echo-copy") | .id'); S=$(vx machine list --json | jq -r '.machines[] | select(.name=="services-echo") | .id')
a=$(says "$C"); say "      the copy is $C, its source is $S"; say "      the copy's service says: $(cut -c1-230 <<<"$a")"
case "$a" in *"$C"*) say "      so it knows its own id";; *"$S"*) say "      SO IT STILL HAS THE ID OF THE SOURCE";; *) skip "no id in the answer";; esac

say "== 3. Our own build in place of the release's"
N=$(vx network create --name s --json | id); B=$(image src); T=$(vx machine create "$B" --name before --net "eth0=$N" --egress "eth0=allow 8.8.8.8/32 tcp 443" --wait --json --command sleep -- infinity | id)
out() { in_it "$1" timeout 5 python -c "
import socket
try: socket.create_connection(('$2', 443), 3); print('open')
except OSError: print('cut')" 2>/dev/null; }
is "the release: an address that no rule names" "$(out "$T" 1.1.1.1)" open
for m in $(vx machine list --json | jq -r '.machines[] | select(.phase=="running") | .id'); do vx machine stop "$m" --force --wait >/dev/null 2>&1; done
sudo systemctl stop virtax-worker.service; sudo install -m 755 "$SRC/target/release/virtax-worker" "$SRC/target/release/virtax-vmm" /usr/local/bin/
sudo systemctl start virtax-worker.service; for _ in $(seq 90); do [ "$(vx node list --json | jq -r '.members[] | select(.kind=="worker") | .health')" = alive ] && break; sleep 1; done
vx machine start "$T" --wait >/dev/null 2>&1; is "a machine runs on our build" "$(phase "$T")" running
mine=$(sha256sum < "$SRC/target/release/virtax-vmm"); n=0; for p in $(pgrep -x virtax-vmm); do [ "$(sudo sha256sum "/proc/$p/exe" | cut -d' ' -f1)" = "${mine%% *}" ] && n=$((n+1)); done
[ $n -gt 0 ] && ok "its program is the virtax-vmm that we built" || bad "its program is not the one that we built"
is "our build: an address that no rule names" "$(out "$T" 1.1.1.1)" cut
is "our build: the address that the rule names" "$(out "$T" 8.8.8.8)" open
result
