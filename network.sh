#!/usr/bin/env bash
# What a machine can reach, and what happens to an open connection when a machine sleeps.
. "$(dirname "$0")/lib.sh"

SERVE='import http.server,socketserver,threading
class E(socketserver.BaseRequestHandler):
    def handle(s):
        while True:
            d=s.request.recv(99)
            if not d: return
            s.request.sendall(d)
class T(socketserver.ThreadingTCPServer): allow_reuse_address=True
threading.Thread(target=T(("",9000),E).serve_forever,daemon=True).start()
http.server.ThreadingHTTPServer(("",8080),http.server.SimpleHTTPRequestHandler).serve_forever()'
A=$(vx network create --name a --json | id); B=$(vx network create --name b --json | id); BOOT=$(image boot)
mk() { local d; d=$(vx disk copy "$BOOT" --json | id); vx machine create "$d" --name "$1" --memory 512M --net "eth0=$2" "${@:3}" --wait --json --workdir /srv -- python -c "$SERVE" | id; }
A1=$(mk a1 "$A" --known-as eth0=web); A2=$(mk a2 "$A"); B1=$(mk b1 "$B"); sleep 2
at() { in_it "$1" ip -4 -o addr show eth0 | awk '{print $4}' | cut -d/ -f1; }
IP=$(at "$A1"); say "      a1 $IP, a2 $(at "$A2") on one network; b1 $(at "$B1") on another"
try() { in_it "$1" python -c "
import socket
try: socket.create_connection(('$2', $3), 4).close(); print('open')
except socket.gaierror: print('no such name')
except TimeoutError: print('no answer')
except OSError as e: print('refused' if e.errno==111 else 'error %s' % e.errno)" 2>/dev/null; }

say "== 1. What a machine reaches"
is "a machine of the same network" "$(try "$A2" "$IP" 8080)" open
is "the same machine by its name" "$(try "$A2" web 8080)" open
say "      from another network: by address $(try "$B1" "$IP" 8080), by name $(try "$B1" web 8080)"
say "      the API at the server's address: $(try "$A2" "$addr" 7400); at the control node's own: $(try "$A2" 10.255.255.251 7400); ssh of the server: $(try "$A2" "$addr" 22)"
is "the internet (so the checks above can see an open way)" "$(try "$A2" 1.1.1.1 443)" open
say "      the cloud's metadata address: $(try "$A2" 169.254.169.254 80)"
say "      /dev/kvm in a machine from an image: $(in_it "$A2" ls /dev/kvm 2>&1 | tail -1)"

say "== 2. A machine that may send nothing out"
vx machine egress "$A2" eth0 --none >/dev/null
say "      the internet: $(try "$A2" 1.1.1.1 443); a name of the internet: $(try "$A2" example.com 443); a machine of its network: $(try "$A2" "$IP" 8080); that machine by name: $(try "$A2" web 8080)"
vx machine egress "$A2" eth0 --rule 'allow 1.1.1.1/32 tcp 443' >/dev/null
say "      with the one rule 'allow 1.1.1.1/32 tcp 443': 1.1.1.1 $(try "$A2" 1.1.1.1 443), 8.8.8.8 $(try "$A2" 8.8.8.8 443)"
vx machine egress "$A2" eth0 --rule 'allow 1.1.1.1/32 tcp 443' --rule 'deny 0.0.0.0/0' >/dev/null 2>&1 || say "      a rule 'deny 0.0.0.0/0' is refused"
say "      with 'deny 0.0.0.0/0' after it: 1.1.1.1 $(try "$A2" 1.1.1.1 443), 8.8.8.8 $(try "$A2" 8.8.8.8 443)"
vx machine egress "$A2" eth0 --all >/dev/null

say "== 3. An open connection while the other side sleeps"
in_it "$A2" sh -c "nohup python -c \"
import socket,os,time
s=socket.create_connection(('$IP',9000),5); s.settimeout(20); s.sendall(b'1'); print('first', s.recv(9), flush=True)
while not os.path.exists('/tmp/go'): time.sleep(0.1)
t=time.time(); s.sendall(b'2')
try: print('second', s.recv(9), 'after %.2f s' % (time.time()-t), flush=True)
except Exception as e: print('second failed:', e, flush=True)\" > /tmp/out 2>&1 &" ; sleep 2
vx machine hibernate "$A1" --wait >/dev/null 2>&1; say "      to a sleeping machine, a new connection: $(try "$A2" "$IP" 8080)"; sleep 5
vx machine wake "$A1" --wait >/dev/null 2>&1; in_it "$A2" touch /tmp/go; sleep 4
o=$(in_it "$A2" cat /tmp/out | tr '\n' ' '); say "      $o"
grep -q "second b'2'" <<<"$o" && ok "the connection lived through hibernate and wake" || bad "the connection did not live through hibernate and wake"

say "== 4. A tunnel from the server to a port inside, with no public port"
vx machine tunnel "$A1" 8080 --listen 18080 > tunnel.log 2>&1 & T=$!; sleep 2
curl -fsS -m 5 http://127.0.0.1:18080/ >/dev/null 2>&1 && ok "the tunnel answers on this server" || bad "the tunnel does not answer: $(tail -1 tunnel.log)"
kill $T
result
