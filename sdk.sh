#!/usr/bin/env bash
# The published SDKs against a running cluster: the same fork in Python and in TypeScript.
. "$(dirname "$0")/lib.sh"

say "== 1. Python, from PyPI"
python3 -m venv venv && venv/bin/pip -q install "virtax==$VERSION" 2>&1 | tail -1
cat > fork.py <<'P'
import time, virtax
with virtax.Client() as c:
    print("      sdk", virtax.__version__, "cluster", c.cluster.version().build)
    net = c.network.create(name="py")
    image = c.image.oci("docker.io/library/python:3.12-alpine")
    def run(m, *words):
        out = b""
        with c.inside.exec(m, list(words)) as command:
            command.end()
            for w in command:
                match w:
                    case virtax.Output(bytes=data): out += data
                    case virtax.Exited(code=code): return code, out.decode().strip()
    t = time.time(); m = c.machine.create(image, name="py-source", args=["sleep", "infinity"], devices=[virtax.NetDevice(name="eth0", network=net.id)], wait=True).machine
    print("      machine in %.0f ms" % ((time.time()-t)*1000)); print("      exec", run(m, "sh", "-c", "echo kept > /note; uname -r"))
    point = c.machine.capture(m, name="py-point", wait=True)
    for i in range(3):
        start = c.image.point(point); t = time.time()
        f = c.machine.create(start, name=f"py-fork-{i}", devices=[virtax.NetDevice(name="eth0", network=net.id)], wait=True).machine
        print("      fork in %.0f ms" % ((time.time()-t)*1000), run(f, "cat", "/note"))
    try: c.disk.get("dsk_0000000000000000")
    except virtax.Missing as e: print("      a missing disk raises", type(e).__name__, type(e.failure).__name__)
P
venv/bin/python fork.py > py.out 2>&1; rc=$?; tee -a "$OUT" < py.out; [ $rc = 0 ] && [ "$(grep -c "(0, 'kept')" py.out)" = 3 ] && ok "the Python SDK forks a machine" || bad "the Python SDK, exit $rc"

say "== 2. TypeScript, from npm, on Node $(node --version)"
mkdir -p ts; cd ts || exit 1; npm init -y >/dev/null; npm i --silent "virtax@$VERSION" 2>&1 | tail -1
cat > fork.mjs <<'J'
import { connect } from "virtax";
const c = await connect();
const { device } = c.machine;
const network = await c.network.create({ name: "ts" });
const m = await c.machine.create({ name: "ts-source", from: await c.image.oci("docker.io/library/python:3.12-alpine"), args: ["sleep", "infinity"], devices: [device.net({ name: "eth0", network })] });
await c.machine.until(m, "running");
const point = await c.machine.capture(m, { name: "ts-point" }, { wait: true });
for (let i = 0; i < 3; i++) { const from = await c.image.point(point); const t = Date.now();
  const f = await c.machine.create({ name: `ts-fork-${i}`, from, devices: [device.net({ name: "eth0", network })] }); await c.machine.until(f, "running"); console.log(`      fork in ${Date.now() - t} ms`); }
process.exit(0);
J
node fork.mjs > ts.out 2>&1; rc=$?; head -20 ts.out | tee -a "$OUT"; [ $rc = 0 ] && ok "the TypeScript SDK forks a machine" || bad "the TypeScript SDK, exit $rc"
cd .. || exit 1

say "== 3. The event stream"
timeout 6 vx cluster events > events.out 2>&1 & sleep 1; vx network create --name seen >/dev/null; wait; say "      lines in 6 s: $(wc -l < events.out); $(head -2 events.out | tr '\n' ';' | cut -c1-200)"
result
