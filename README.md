# virtax smoke test

Shell scripts that install [virtax](https://github.com/boxd-sh/virtax) on one empty Linux server and check what it does.

| Script | What it checks |
|---|---|
| `smoke-test.sh` | A machine, a public port, a point and copies of it, egress rules, hibernate and wake, shared memory, a killed worker program |
| `forks.sh` | The clock of a copy, what a copy shares with its source, what is refused, how long a capture takes |
| `chain.sh` | 70 points of one machine, one after the other |
| `steps.sh` | What each step of a capture takes, from virtax's own log |
| `many.sh` | 40 copies of one small machine, 20 started at the same time |
| `network.sh` | What a machine reaches, egress rules, and an open connection while the other side sleeps |
| `failure.sh` | A killed machine program, storage program and control program, and a worker that stays away |
| `two-servers.sh` | Two workers as small virtual servers with one shared pool: a move, a copy on the other worker, a public port, a worker without its network, a worker without power |
| `sdk.sh` | The same fork with the Python and the TypeScript SDK |
| `speed.sh` | How long a start, a capture, a wake, a first read of memory and a flush take, with percentiles, and up to 16 starts at once. `REPEAT=100` for more |
| `source.sh` | Virtax built from its public source with one small change, and the team's own test of services |

They run on GitHub-hosted runners: Actions, `smoke-test`, Run workflow. Each script gets a runner of its own. The results are in the job log and in an artifact for each script.

To run one on a server of your own, use a server that you can wipe. Virtax has no uninstall command.

```bash
bash smoke-test.sh
```

Timings come from shared cloud runners. They are not a benchmark.
