# shellcheck shell=bash
# Shared by every part: the checks' words, and the install of virtax on this server. Source it, do not run it.
# Steps follow https://docs.virtax.dev/setup/install/one-server and the quickstart.
set -uo pipefail
VERSION=${VIRTAX_VERSION:-0.1.18}
RUNS=${RUNS:-20}
WORK=${WORK:-$HOME/virtax-smoke-test}
BASE=https://storage.googleapis.com/virtax-releases
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
mkdir -p "$WORK"; cd "$WORK" || exit 1
PART=$(basename "$0" .sh); OUT=$WORK/$PART.txt; : > "$OUT"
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

installer() { # fetch virtax-install and check it
  local f
  for f in virtax-install-linux-x86_64 SHA256SUMS; do curl -fsSLO "$BASE/releases/$VERSION/$f" || { bad "download of $f"; exit 1; }; done
  grep ' virtax-install-linux-x86_64$' SHA256SUMS | sha256sum -c --quiet || { bad "checksum of the installer"; exit 1; }
  install -m 755 virtax-install-linux-x86_64 virtax-install
}
client() { # vx, talking to the control node at this address
  curl -fsSL "$BASE/install-vx.sh" | VIRTAX_VERSION=$VERSION sh >/dev/null || { bad "install of vx"; exit 1; }
  export PATH="$HOME/.local/bin:$PATH" VIRTAX_API="$1"
  VIRTAX_API_KEY=$(cat .virtax-state/api-key); export VIRTAX_API_KEY
  [ -z "${GITHUB_ACTIONS:-}" ] || echo "::add-mask::$VIRTAX_API_KEY"
}

if [ -z "${LIB_ONLY:-}" ]; then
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
installer
[ -f cluster.toml ] || ./virtax-install init --example single-node >/dev/null
sed -i "s/^version = \"latest\"/version = \"$VERSION\"/; s/ubuntu@192\.0\.2\.10/$USER@$addr/; s/192\.0\.2\.10/$addr/g; s/^outside = .*/outside = \"$card\"/; s/^size = \"64GiB\"/size = \"${POOL:-12GiB}\"/" cluster.toml
[ -z "${CLUSTER_EXTRA:-}" ] || printf '%s\n' "$CLUSTER_EXTRA" >> cluster.toml
./virtax-install up cluster.toml --dry-run > dry-run.log 2>&1 || { bad "dry run, see dry-run.log"; exit 1; }
t=$(now); ./virtax-install up cluster.toml > install.log 2>&1; rc=$?
[ $rc = 0 ] && ok "install in $(( $(ms "$t") / 1000 )) s" || { bad "install ended with code $rc"; tail -20 install.log; exit 1; }
client "$addr"
for _ in $(seq 60); do [ "$(vx node list | grep -c alive)" -ge 2 ] && break; sleep 1; done
n=$(vx node list | grep -c alive); [ "$n" -ge 2 ] && ok "worker and ingress are alive" || bad "$n of 2 nodes alive after 60 s"
fi


# Words that the parts share.
LIMIT=${LIMIT:-120}
vx() { # every call has a time limit, and says so when it runs out
  timeout "$LIMIT" vx "$@"; local rc=$?
  [ $rc != 124 ] || printf 'TIMEOUT  after %s s: vx %s\n' "$LIMIT" "$(cut -c1-140 <<<"$*" | head -1)" | tee -a "$OUT" >&2
  return $rc
}
IMAGE=docker.io/library/python:3.12-alpine
id()    { jq -r .id; }
image() { local d; d=$(vx disk from-image "$IMAGE" --name "$1" --json | id); LIMIT=300 vx disk wait "$d" >/dev/null 2>&1 || bad "disk from an image"; echo "$d"; }
boot_of() { vx point get "$1" --json | jq -r '.disks[] | select(.name=="boot") | .disk'; }
copy_of() { local d; d=$(vx disk copy "$(boot_of "$1")" --json | id); vx disk wait "$d" >/dev/null 2>&1; echo "$d"; }
capture() { local p; p=$(vx machine capture "$1" --json | id); vx point wait "$p" >/dev/null 2>&1; echo "$p"; }
in_it() { local m=$1; shift; vx machine exec "$m" --no-terminal -- "$@"; }
get()   { in_it "$1" wget -T 5 -qO- "http://127.0.0.1:8080$2" 2>/dev/null; }
phase() { vx machine get "$1" --json | jq -r .phase; }
sorted() { sort -n | tr '\n' ' '; }
result() { say "== Result of $PART: $passed passed, $failed failed, $skipped could not be checked"; [ "$failed" = 0 ] && [ "$passed" -gt 0 ]; } # nothing passed is no pass
