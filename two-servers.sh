#!/usr/bin/env bash
# Two workers, each a small virtual server on this runner, with one shared pool (NVMe over TCP) and the control
# node on the runner itself: a move, a copy on the other worker, a worker without its network, a worker with no power.
# Steps follow https://docs.virtax.dev/setup/install/servers.
set -uo pipefail
export LIB_ONLY=1; . "$(dirname "$0")/lib.sh"
IMG=https://cloud-images.ubuntu.com/releases/26.04/release; F=ubuntu-26.04-server-cloudimg-amd64.img
NQN=nqn.2026-12.example:pool; NGUID=ce523a376d454c828c8726be7a23ffe0; ME=10.10.0.1; EDGE=10.10.0.2; W0=10.10.0.20; W1=10.10.0.21
on() { local h=$1; shift; ssh -n -o BatchMode=yes -o ConnectTimeout=5 "ubuntu@$h" "$@"; }

dump() { # at the end: what the workers wrote, in files, and their last errors in the log
  local i; for i in 0 1; do on 10.10.0.2$i "sudo journalctl -u 'virtax-*' --no-pager -o short-precise" > "worker-$i-journal.txt" 2>/dev/null
    [ "$failed" = 0 ] || { say "      last warnings of worker-$i:"; on 10.10.0.2$i "sudo journalctl -u 'virtax-*' -p warning -n 12 --no-pager -o cat; sudo dmesg | tail -6" | cut -c1-300 | tee -a "$OUT"; }; done; }
trap dump EXIT

say "== 1. Two servers and a shared pool"
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends qemu-system-x86 qemu-utils cloud-image-utils > apt.log 2>&1 || { bad "install of qemu"; tail -5 apt.log; exit 1; }
( curl -fsSLO "$IMG/$F" && curl -fsSL "$IMG/SHA256SUMS" | grep " \*\?$F\$" | sha256sum -c --quiet ) || { bad "server image"; exit 1; }
sudo modprobe nvmet-tcp 2>/dev/null || { sudo apt-get install -y -qq "linux-modules-extra-$(uname -r)" >> apt.log 2>&1; sudo modprobe nvmet-tcp; } || { bad "no nvmet-tcp on this kernel"; exit 1; }
sudo ip link add br0 type bridge; sudo ip addr add $ME/24 dev br0; sudo ip addr add $EDGE/24 dev br0; sudo ip link set br0 up
sudo sysctl -qw net.ipv4.ip_forward=1
sudo iptables -t nat -A POSTROUTING -s 10.10.0.0/24 ! -d 10.10.0.0/24 -j MASQUERADE
sudo iptables -I FORWARD -i br0 -j ACCEPT; sudo iptables -I FORWARD -o br0 -j ACCEPT
truncate -s 300G pool.img; C=/sys/kernel/config/nvmet
sudo bash -ec "mountpoint -q /sys/kernel/config || mount -t configfs none /sys/kernel/config
mkdir -p $C/subsystems/$NQN/namespaces/1 $C/ports/1; echo 1 > $C/subsystems/$NQN/attr_allow_any_host
cd $C/subsystems/$NQN/namespaces/1; echo -n $PWD/pool.img > device_path; echo $NGUID > device_nguid; echo 1 > enable
cd $C/ports/1; echo tcp > addr_trtype; echo ipv4 > addr_adrfam; echo $ME > addr_traddr; echo 4420 > addr_trsvcid
ln -s $C/subsystems/$NQN $C/ports/1/subsystems/$NQN" || { bad "the pool"; exit 1; }
install -d -m 700 "$HOME/.ssh"; [ -f "$HOME/.ssh/id_ed25519" ] || ssh-keygen -q -t ed25519 -N '' -f "$HOME/.ssh/id_ed25519"
cat "$HOME/.ssh/id_ed25519.pub" >> "$HOME/.ssh/authorized_keys"; chmod 600 "$HOME/.ssh/authorized_keys"; chmod go-w "$HOME"; sudo systemctl start ssh
power() { # power N: start server N
  sudo qemu-system-x86_64 -name "w$1" -enable-kvm -cpu host -smp 2 -m 5G -display none -serial "file:$PWD/w$1.log" -daemonize -pidfile "$PWD/w$1.pid" \
    -drive "file=$PWD/w$1.qcow2,if=virtio,cache=none" -drive "file=$PWD/w$1.seed,if=virtio,format=raw" \
    -netdev "tap,id=n,ifname=tap$1,script=no,downscript=no" -device "virtio-net-pci,netdev=n,mac=52:54:00:00:00:2$1"
}
for i in 0 1; do
  qemu-img create -q -f qcow2 -b "$F" -F qcow2 "w$i.qcow2" 40G
  printf '#cloud-config\nhostname: w%s\nssh_authorized_keys: ["%s"]\nwrite_files: [{path: /etc/sysctl.d/61-rp.conf, content: "net.ipv4.conf.all.rp_filter = 2\\n"}]\nruncmd: [sysctl -p /etc/sysctl.d/61-rp.conf]\n' "$i" "$(cat "$HOME/.ssh/id_ed25519.pub")" > user$i
  printf 'version: 2\nethernets:\n  eth0:\n    match: {macaddress: "52:54:00:00:00:2%s"}\n    set-name: eth0\n    addresses: [10.10.0.2%s/24]\n    routes: [{to: default, via: %s}]\n    nameservers: {addresses: [1.1.1.1, 8.8.8.8]}\n' "$i" "$i" "$ME" > net$i
  cloud-localds -N net$i w$i.seed user$i; sudo ip tuntap add "tap$i" mode tap; sudo ip link set "tap$i" master br0 up; power $i
done
t=$(now); for h in $W0 $W1; do for _ in $(seq 90); do ssh-keyscan -T 2 $h 2>/dev/null > scan; grep -q ed25519 scan && break; sleep 1; done; done
ssh-keyscan $ME $W0 $W1 >> "$HOME/.ssh/known_hosts" 2>/dev/null
for h in $W0 $W1; do on $h 'cloud-init status --wait >/dev/null; sudo -n true && ls /dev/kvm' >/dev/null && ok "server $h is up with /dev/kvm: $(on $h uname -r)" || { bad "server $h"; tail -5 w0.log w1.log; exit 1; }; done
say "      both up after $(( $(ms "$t") / 1000 )) s"

say "== 2. Install $VERSION on both"
installer
{ printf '[cluster]\nname_servers = ["1.1.1.1", "8.8.8.8"]\n[cluster.worker]\noutside = "eth0"\n[cluster.worker.storage.target]\npaths = ["%s:4420"]\nsubsystem = "%s"\n[cluster.worker.storage.pools.data]\nnguid = "%s"\n[release]\nversion = "%s"\n[[control]]\nname = "ctl-0"\nssh = "%s@%s"\nat = "%s"\n' "$ME" "$NQN" "$NGUID" "$VERSION" "$USER" "$ME" "$ME"
  for i in 0 1; do printf '[[worker]]\nname = "worker-%s"\nssh = "ubuntu@10.10.0.2%s"\nat = "10.10.0.2%s"\n[worker.storage.target]\nhost_nqn = "nqn.2014-08.example:worker-%s"\nhost_id = "%s"\n' $i $i $i $i "$(cat /proc/sys/kernel/random/uuid)"; done
  printf '[[cluster.ranges]]\nname = "ports"\nuse = "ports"\nblocks = ["%s/32"]\nonly = [{ from = 30000, to = 32767 }]\n[[ingress]]\nname = "ingress-0"\nssh = "%s@%s"\nat = "%s"\naddresses = ["%s"]\nedge = ["br0"]\n' "$EDGE" "$USER" "$ME" "$EDGE" "$EDGE"; } > cluster.toml
./virtax-install up cluster.toml --dry-run > dry-run.log 2>&1 || { bad "dry run"; tail -20 dry-run.log; exit 1; }
t=$(now); ./virtax-install up cluster.toml > install.log 2>&1 && ok "install in $(( $(ms "$t") / 1000 )) s" || { bad "install"; tail -30 install.log; exit 1; }
client $ME
health() { vx node list --json | jq -r --arg n "worker-$1" '.members[] | select(.name==$n) | .health'; }
until_is() { local want=$1 n=$2 i; for i in $(seq "$3"); do [ "$(health "$n")" = "$want" ] && return 0; sleep 0.5; done; return 1; }
LIMIT=600 # a machine here is a third level of virtualization: its boot takes minutes
until_is alive 0 120; until_is alive 1 120 && ok "both workers are alive" || { bad "workers: $(health 0) $(health 1)"; exit 1; }

# Flushes a rising number to its disk, answers with it, and keeps the longest time that it stood still.
WRITE='import http.server,os,threading,time
n=0; gap=0.0
def w():
    global n
    f=open("/data.log","a")
    while True:
        f.write("%d\n"%(n+1)); f.flush(); os.fsync(f.fileno()); n+=1; time.sleep(0.002)
def g():
    global gap
    l=time.monotonic()
    while True: time.sleep(0.0005); t=time.monotonic(); gap=max(gap,t-l); l=t
for f in (w,g): threading.Thread(target=f,daemon=True).start()
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s):
        global gap
        if s.path=="/reset": gap=0.0
        s.send_response(200); s.end_headers(); s.wfile.write(b"%d %.1f"%(n,gap*1000))
    def log_message(s,*a): pass
http.server.ThreadingHTTPServer(("",8080),H).serve_forever()'
NET=$(vx network create --name two --json | id); BOOT=$(image boot)
mk() { local d; d=$(vx disk copy "$BOOT" --json | id); vx disk wait "$d" >/dev/null 2>&1; vx machine create "$d" --name "$1" --on "$2" --memory 512M --net "eth0=$NET" --wait --json -- python -c "$WRITE" | id; }
where() { vx machine get "$1" --json | jq -r '.on // .worker // empty'; }
num() { get "$1" "${2:-/}" | cut -d' ' -f1; }
addr_of() { in_it "$1" ip -4 -o addr show eth0 | awk '{print $4}' | cut -d/ -f1; }
direct() { on "$1" "curl -fsS -m 3 http://$2:8080/ 2>/dev/null" | cut -d' ' -f1; }   # from its server straight to the machine
no() { local what=$1; shift; local o rc; o=$("$@" 2>&1); rc=$?; say "      $what: exit $rc$(grep -m1 '^error' <<<"$o" | cut -c1-260 | sed 's/^/, /')"; return $rc; }
last_of() { local c x; c=$(vx disk copy "$1" --json | id); timeout 60 vx disk wait "$c" >/dev/null 2>&1; x=$(vx machine create "$c" --name "look$RANDOM" --on worker-1 --memory 512M --net "eth0=$NET" --wait --json -- sleep infinity | id); in_it "$x" tail -n 1 /data.log; }
disk_of() { vx machine get "$1" --json | jq -r '.. | .disk? // empty' | head -1; }

say "== 3. A public port, asked from another computer; a move to the other worker, and a copy started there"
t=$(now); M=$(mk mover worker-0); say "      a machine on [$(where "$M")], $(ms "$t") ms with its disk"
[ -n "$M" ] && [ "$(phase "$M")" = running ] && ok "a machine runs on worker-0" || { bad "no machine runs on worker-0: [$(phase "$M")]"; vx machine get "$M" --json | tr -d ' \n' | cut -c1-1200 | tee -a "$OUT"; vx machine logs "$M" 2>&1 | tail -15; exit 1; }
sleep 2
for to in worker-1 worker-0 worker-1; do a=$(num "$M" /reset); t=$(now); no "move to $to" timeout 120 vx machine move "$M" --to $to --wait; e=$(ms "$t"); r=$(get "$M" /)
  say "      took $e ms, now on [$(where "$M")], stood still at most ${r##* } ms, number $a then ${r%% *}"; [ "${r%% *}" -gt "$a" ] 2>/dev/null && ok "it ran on after the move" || bad "it did not run on"; done
at=$(vx port allocate ports tcp --to "$M:eth0:8080" --json | jq -r '"\(.address):\(.port)"')
for _ in $(seq 20); do r=$(on $W1 "curl -fsS -m 3 http://$at/ 2>/dev/null") && break; sleep 0.5; done; [ -n "$r" ] && ok "the public port $at answers another computer" || bad "the public port $at does not answer"
S=$(mk source worker-0); sleep 2; a=$(num "$S"); t=$(now); P=$(capture "$S"); say "      a point of a machine on worker-0 is ready after $(ms "$t") ms"
c=$(copy_of "$P"); for w in worker-0 worker-1; do t=$(now); X=$(vx machine create "$c" --point "$P" --name "copy-$w" --on $w --net "eth0=$NET" --wait --json | id); for _ in $(seq 100); do b=$(num "$X"); [ -n "$b" ] && break; done
  say "      a copy on $w answers after $(ms "$t") ms with $b (the source had $a at the capture)"; [ "${b:-0}" -ge "$a" ] && ok "the copy on $w goes on from the point" || bad "the copy on $w: [$b]"; c=$(copy_of "$P"); done

say "== 4. Worker-0 loses its way to the control node, but not to the pool"
ip=$(addr_of "$S"); D=$(disk_of "$S"); told=$(num "$S")
sudo iptables -N FROM0; sudo iptables -A FROM0 -p tcp --dport 4420 -j RETURN; sudo iptables -A FROM0 -p tcp --sport 22 -j RETURN; sudo iptables -A FROM0 -j DROP
sudo iptables -N TO0; sudo iptables -A TO0 -p tcp --sport 4420 -j RETURN; sudo iptables -A TO0 -p tcp --dport 22 -j RETURN; sudo iptables -A TO0 -j DROP
sudo iptables -I INPUT -s $W0 -j FROM0; sudo iptables -I OUTPUT -d $W0 -j TO0
t=$(now); until_is dead 0 150; say "      the cluster calls worker-0 [$(health 0)] after $(ms "$t") ms, and the machine [$(phase "$S")]"
a=$(direct $W0 "$ip"); sleep 2; b=$(direct $W0 "$ip"); say "      asked on its server, the machine counts [$a], 2 s later [$b]"
no "a command in it" timeout 10 vx machine exec "$S" --no-terminal -- true
no "start it on the other worker" timeout 20 vx machine start "$S" --on worker-1
no "move it" timeout 20 vx machine move "$S" --to worker-1
no "remove it at once" timeout 20 vx machine remove "$S"
no "stop it" timeout 20 vx machine stop "$S" --force
no "remove it after the stop" timeout 20 vx machine remove "$S"
seen=$(last_of "$D"); a=$(direct $W0 "$ip"); say "      a copy of its disk on worker-1 ends at [$seen]; told before the cut $told; the machine itself is at [$a]"
no "a new machine on worker-1 with the SAME disk" timeout 60 vx machine create "$D" --name heir --on worker-1 --memory 512M --net "eth0=$NET" --wait -- sleep infinity
H=$(vx machine list --json | jq -r '.machines[] | select(.name=="heir") | .id'); a=$(direct $W0 "$ip"); sleep 2; b=$(direct $W0 "$ip")
say "      the new one is [$(phase "$H")], its disk ends at [$(in_it "$H" tail -n 1 /data.log)]; the removed one, asked on its server, counts [$a], 2 s later [$b]"
[ "${b:-0}" -gt "${a:-0}" ] && [ -n "$H" ] && say "      SO TWO MACHINES HOLD ONE DISK, AND THE OLD ONE STILL GETS ITS WRITES CONFIRMED"
sudo iptables -D INPUT -s $W0 -j FROM0; sudo iptables -D OUTPUT -d $W0 -j TO0; t=$(now); until_is alive 0 150; say "      way open again: worker-0 [$(health 0)] after $(ms "$t") ms"; sleep 8
say "      the removed machine, asked on its server: [$(direct $W0 "$ip")]; the new one: [$(phase "$H")], file system: $(in_it "$H" sh -c 'dmesg 2>/dev/null | grep -ci "ext4.*error"') errors"

say "== 5. Worker-0 loses its power"
S=$(mk victim worker-0); sleep 2; P=$(capture "$S"); atpoint=$(num "$S"); D=$(disk_of "$S"); sleep 3; told=$(num "$S")
sudo kill -9 "$(sudo cat w0.pid)"; t=$(now); until_is dead 0 150; say "      [$(health 0)] after $(ms "$t") ms, the machine still [$(phase "$S")]"
c=$(copy_of "$P"); t=$(now); X=$(timeout 90 vx machine create "$c" --point "$P" --name from-point --on worker-1 --net "eth0=$NET" --wait --json 2>x.err | id)
say "      from its last point, on worker-1: answers [$(num "$X")] after $(ms "$t") ms; the point was at about $atpoint $(grep -m1 '^error' x.err)"
seen=$(last_of "$D"); say "      a copy of its disk on worker-1 ends at [$seen]; flushed and told before the power went: $told"
[ "${seen:-0}" -ge "$told" ] 2>/dev/null && ok "no flushed number is lost" || say "      LOST: $((told-${seen:-0})) flushed numbers that the machine had told"
power 0; t=$(now); until_is alive 0 360; say "      power back: worker-0 [$(health 0)] after $(( $(ms "$t") / 1000 )) s"; for _ in $(seq 60); do n=$(num "$S"); [ -n "$n" ] && break; sleep 1; done
say "      the machine: [$(phase "$S")] on [$(where "$S")], counts [$n], its disk holds $told: [$(in_it "$S" sh -c "grep -cx $told /data.log")]"
result
