# cron-lockfile

Stop cron jobs and CI steps from running on top of each other.

`cron-lockfile` is one small POSIX `sh` script with zero dependencies. It wraps any command in a lock. If the last run is still going, the new run skips cleanly. If the last run crashed and left its lock behind, the new run notices and takes over.

```sh
cron-lockfile /var/lock/backup.lock -- /usr/local/bin/backup.sh
```

[![CI](https://github.com/UXjUsTXGoTXPoned/cron-lockfile/actions/workflows/ci.yml/badge.svg)](https://github.com/UXjUsTXGoTXPoned/cron-lockfile/actions/workflows/ci.yml)

## Why this exists

Overlapping runs cause real damage. Two backups write the same archive. Two deploys race each other. Two migrations run at once.

The usual fixes have gaps.

* `flock(1)` is great on Linux. But macOS does not ship it, most BSDs do not ship it, and minimal container images often leave it out.
* Hand-rolled PID files have a race. Two processes check for the file at the same moment, both see nothing, and both start.
* A lock that never expires turns one crash into a job that never runs again.

`cron-lockfile` fixes all three.

* `mkdir` is atomic on every POSIX filesystem. Exactly one process can create the lock directory, so there is no check-then-create race.
* The lock records its owner's PID, host and start time. A lock whose owner process is gone gets reclaimed automatically.
* With `-s <seconds>` you also cap how long a lock can live, which covers hung jobs and recycled PIDs.
* It uses only POSIX tools, so it works on Linux, macOS, the BSDs and Alpine/BusyBox with nothing extra installed. CI tests it on Linux and macOS.

## Install

Grab the single file and make it executable.

```sh
sudo curl -fsSL -o /usr/local/bin/cron-lockfile \
  https://raw.githubusercontent.com/UXjUsTXGoTXPoned/cron-lockfile/v0.4.2/bin/cron-lockfile
sudo chmod +x /usr/local/bin/cron-lockfile
cron-lockfile -v
```

Pin a tag like `v0.4.2` instead of `main` so your jobs never change under you. You can also vendor `bin/cron-lockfile` straight into your own repo. It is one file under the 0BSD license, so no attribution is required.

## Usage

```
cron-lockfile [OPTIONS] <lockdir> -- <command> [args...]
```

| Flag | Meaning |
| --- | --- |
| `-s <seconds>` | Also break the lock when it is older than `<seconds>`, even if the owner still looks alive. |
| `-q` | Quiet. When the lock is held, exit `0` with no output. Also hides the stale lock notice. |
| `-v` | Print the version and exit. |
| `-h` | Print help and exit. |

The `--` separates the lock path from your command. It is optional but recommended, because it keeps your command's own flags from being read as options.

### Exit status

| Status | Meaning |
| --- | --- |
| command's own status | The lock was acquired and your command ran. |
| `1` | The lock is held by another live run. Your command did not run. |
| `0` with `-q` | Same as above, but silent. Good for cron, where any output becomes an email. |
| `2` | Usage error, or the lock directory could not be created. |
| `128 + n` | The wrapper got signal `n` (HUP, INT or TERM). |

Note that a command which itself exits `1` looks the same as "lock held". Use `-q` or check the stderr message when that matters.

## Examples

### cron

```cron
# Every 5 minutes. Skip quietly if the last sync is still running.
*/5 * * * * cron-lockfile -q /tmp/sync.lock -- /opt/app/bin/sync

# Nightly backup. Treat any lock older than 6 hours as stuck.
0 2 * * * cron-lockfile -s 21600 /var/lock/backup.lock -- /usr/local/bin/backup.sh
```

Use an absolute lock path. Cron starts jobs in your home directory, so a relative path lands somewhere you did not expect. The parent directory must already exist.

### GitHub Actions or any CI runner

Self-hosted runners often share one machine between several jobs. Guard the step that must never overlap.

```yaml
- name: Deploy (one at a time per runner)
  run: |
    ./bin/cron-lockfile -s 1800 /tmp/deploy.lock -- ./scripts/deploy.sh
```

### GitLab CI, Jenkins, or a plain shell script

```sh
cron-lockfile -s 900 /tmp/build-cache.lock -- make warm-cache
```

### Fail the job when it is already running

Leave out `-q` and let the exit status speak.

```sh
if ! cron-lockfile /tmp/report.lock -- ./make-report; then
  echo "report skipped or failed" >&2
fi
```

## How it works

1. `mkdir <lockdir>` either succeeds or fails, atomically. Success means you own the lock.
2. The owner writes `started`, `host` and then `pid` into the directory. `pid` is written last, so its presence means the lock is complete.
3. Your command runs as a child process. Its stdin, stdout and stderr pass straight through.
4. On exit, HUP, INT or TERM the wrapper cleans up. On a signal it first sends TERM to your command and waits for it, so the lock is never released while your command still runs.
5. Cleanup only removes the lock if its `pid` file still says the wrapper's own PID. A run that was age-broken will never delete the newer run's lock.

When `mkdir` fails, the lock is checked for staleness. A lock is stale when any of these holds.

* It was made on this host and its PID is no longer running.
* `-s` was given and the lock is older than that many seconds.
* It has no PID file and has not changed for about a minute. That only happens when a run was killed between `mkdir` and writing its PID.

Breaking a stale lock never deletes blindly.

* Breakers serialize on a second lock, `<lockdir>.break`, and check staleness again while holding it.
* The stale lock is moved aside with an atomic `mv`, and the moved contents are compared with what was judged stale. If the lock changed hands in that instant, it is put back.
* Only the three files the tool writes are ever deleted, and directories are removed with `rmdir`, never `rm -rf`. A directory holding any other file is treated as held forever, so pointing the tool at the wrong path cannot wipe data.

### Limits worth knowing

* **Other hosts.** PID checks only run when the lock was made on the same host (by `uname -n`). For locks on NFS or a volume shared between containers, pass `-s` so crashed owners still expire.
* **Recycled PIDs.** If the old PID now belongs to an unrelated process, the lock looks alive. `-s` is the safety net.
* **Age breaking does not kill anything.** With `-s`, a hung run keeps running alongside the new one. Pick a limit well above your job's normal run time.
* **kill -9.** `SIGKILL` cannot be trapped, so the lock stays behind. The next run sees the dead PID and reclaims it.
* **Signals.** Your command is started in the background so the wrapper can react to signals, and the wrapper forwards INT, HUP and TERM to it as TERM.
* **Granularity.** Lock ages use whole seconds from `date +%s`, which Linux, macOS, the BSDs and BusyBox all support.

## Running the tests

```sh
./tests/run_tests.sh                       # uses /bin/sh
TEST_SHELL=bash ./tests/run_tests.sh       # any POSIX shell works
TEST_SHELL="bash --posix" ./tests/run_tests.sh
shellcheck -s sh bin/cron-lockfile tests/run_tests.sh
```

The suite covers basic runs and cleanup, lock rejection with and without `-q`, dead PID recovery, `-s` age breaking, signal cleanup, foreign directory safety and argument errors. It needs nothing beyond a POSIX shell and the standard userland, and finishes in a few seconds.

CI runs ShellCheck and the suite on `ubuntu-latest` and `macos-latest`, under both `sh` and `bash`.

## Contributing

Keep it boring. That means POSIX `sh` only (no bashisms, no `local`), no new dependencies, ShellCheck clean, and a test for every behavior change. Please run the suite under at least `dash` or `sh` and `bash` before opening a pull request.

## License

[0BSD](LICENSE). Use it, copy it, change it, ship it. No attribution needed.
