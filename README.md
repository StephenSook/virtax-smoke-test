# virtax smoke test

A shell script that installs [virtax](https://github.com/boxd-sh/virtax) on one empty Linux server and checks the basics: a machine, a public port, a point and copies of it, egress rules, hibernate and wake, and what happens when the worker program is killed.

It runs on a GitHub-hosted runner: Actions, `smoke-test`, Run workflow. The results are in the job log and in the `result` artifact.

To run it on a server of your own, use one that you can wipe. Virtax has no uninstall command.

```bash
bash smoke-test.sh
```

Timings come from one shared cloud runner and one try. They are not a benchmark.
