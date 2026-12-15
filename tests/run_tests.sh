#!/bin/sh
# POSIX test suite for cron-lockfile.
# Usage: ./tests/run_tests.sh            (runs bin/cron-lockfile with sh)
#        TEST_SHELL=bash ./tests/run_tests.sh
#        TEST_SHELL="bash --posix" ./tests/run_tests.sh
# SC2016: single quotes are meant for inner shells.
# SC2086: TEST_SHELL may carry flags, so it is split on purpose.
# shellcheck disable=SC2016,SC2086
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BIN=$ROOT/bin/cron-lockfile
SH=${TEST_SHELL:-sh}
command -v "${SH%% *}" >/dev/null 2>&1 || { echo "shell not found: $SH" >&2; exit 2; }
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cron-lockfile-test.XXXXXX")
PASS=0 FAIL=0 BG=''

finish() {
	for p in $BG; do kill "$p" 2>/dev/null; done
	rm -rf "$TMP"
}
trap finish EXIT
trap 'exit 130' INT TERM

clf() { $SH "$BIN" "$@"; }
ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"; }
not_ok() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
check() { # check "description" command...
	desc=$1
	shift
	if "$@"; then ok "$desc"; else not_ok "$desc"; fi
}
nap() { sleep 0.1 2>/dev/null || sleep 1; }
wait_for() { # wait up to ~5s for file $1
	n=0
	while [ ! -e "$1" ] && [ $n -lt 50 ]; do nap; n=$((n + 1)); done
	[ -e "$1" ]
}
dead_pid() { # a PID that existed a moment ago and is now gone
	sh -c 'exit 0' &
	p=$!
	wait "$p"
	echo "$p"
}
fake_lock() { # fake_lock <dir> <pid> <started-epoch>
	mkdir "$1"
	echo "$3" >"$1/started"
	uname -n >"$1/host"
	echo "$2" >"$1/pid"
}
holder() { # start a background lock holder on $1, wait until it owns it
	$SH "$BIN" "$1" -- sleep 30 &
	BG="$BG $!"
	HOLDER=$!
	wait_for "$1/pid"
}

echo "# cron-lockfile tests ($SH)"

echo "# 1. basic execution and cleanup"
L=$TMP/basic.lock
clf "$L" -- sh -c 'echo ran >"$0"' "$TMP/out1"
check "exit 0 on success" [ $? -eq 0 ]
check "command ran" grep -qx ran "$TMP/out1"
check "lock directory removed" [ ! -e "$L" ]
clf "$L" -- sh -c 'exit 7'
check "command exit status passed through" [ $? -eq 7 ]
check "lock removed after failing command" [ ! -e "$L" ]
out=$(echo piped | clf "$L" -- cat)
check "stdin reaches the command" [ "$out" = piped ]
clf "$L" -- sh -c 'test "$(cat "$0/pid")" -gt 0' "$L"
check "pid file written while running" [ $? -eq 0 ]

echo "# 2. concurrent lock rejection"
L=$TMP/busy.lock
holder "$L"
clf "$L" -- touch "$TMP/should-not-exist" 2>"$TMP/err2"
check "second run exits 1" [ $? -eq 1 ]
check "second run did not execute" [ ! -e "$TMP/should-not-exist" ]
check "second run explains why" grep -q 'held' "$TMP/err2"
clf -q "$L" -- touch "$TMP/should-not-exist" >"$TMP/out2q" 2>&1
check "-q exits 0 when held" [ $? -eq 0 ]
check "-q prints nothing" [ ! -s "$TMP/out2q" ]
check "-q did not execute" [ ! -e "$TMP/should-not-exist" ]
check "holder still owns the lock" [ "$(cat "$L/pid")" = "$HOLDER" ]
kill -TERM "$HOLDER"
wait "$HOLDER"
check "TERM to wrapper exits 143" [ $? -eq 143 ]
check "lock released after TERM" [ ! -e "$L" ]

echo "# 3. stale PID recovery"
L=$TMP/dead.lock
fake_lock "$L" "$(dead_pid)" "$(date +%s)"
clf "$L" -- touch "$TMP/ran3" 2>"$TMP/err3"
check "dead owner lock is reclaimed" [ $? -eq 0 ]
check "command ran after reclaim" [ -e "$TMP/ran3" ]
check "reclaim is reported" grep -q 'stale' "$TMP/err3"
check "lock removed afterwards" [ ! -e "$L" ]
fake_lock "$L" "$(dead_pid)" "$(date +%s)"
clf -q "$L" -- true 2>"$TMP/err3q"
check "-q reclaims silently" [ ! -s "$TMP/err3q" ]
mkdir "$L"
touch -t 202001010000 "$L"
clf "$L" -- true 2>/dev/null
check "old empty lock directory is reclaimed" [ $? -eq 0 ]
mkdir "$L"
clf "$L" -- true 2>/dev/null
check "fresh empty lock directory is respected" [ $? -eq 1 ]
rmdir "$L"
fake_lock "$L" "$(dead_pid)" "$(date +%s)"
touch "$L/keep.me"
clf "$L" -- true 2>/dev/null
check "directory with foreign files is never broken" [ $? -eq 1 ]
check "foreign files are left alone" [ -e "$L/keep.me" ]
rm -rf "$L"

echo "# 4. age-based lock breaking with -s"
L=$TMP/age.lock
sleep 30 &
LIVE=$!
BG="$BG $LIVE"
fake_lock "$L" "$LIVE" $(($(date +%s) - 100))
clf "$L" -- true 2>/dev/null
check "live owner without -s is respected" [ $? -eq 1 ]
clf -s 500 "$L" -- true 2>/dev/null
check "lock younger than -s is respected" [ $? -eq 1 ]
clf -s 50 "$L" -- touch "$TMP/ran4" 2>"$TMP/err4"
check "lock older than -s is broken" [ $? -eq 0 ]
check "command ran after age break" [ -e "$TMP/ran4" ]
check "age break is reported" grep -q 'old' "$TMP/err4"
check "lock removed afterwards" [ ! -e "$L" ]
kill "$LIVE" 2>/dev/null

echo "# 5. command line"
check "-v prints version" [ "$(clf -v)" = "cron-lockfile 0.4.2" ]
clf -h >/dev/null
check "-h exits 0" [ $? -eq 0 ]
clf 2>/dev/null
check "no arguments exits 2" [ $? -eq 2 ]
clf "$TMP/x.lock" -- 2>/dev/null
check "missing command exits 2" [ $? -eq 2 ]
clf -s abc "$TMP/x.lock" -- true 2>/dev/null
check "bad -s value exits 2" [ $? -eq 2 ]
clf -z "$TMP/x.lock" -- true 2>/dev/null
check "unknown option exits 2" [ $? -eq 2 ]
clf "$TMP/no/such/dir/x.lock" -- true 2>/dev/null
check "missing parent directory exits 2" [ $? -eq 2 ]
clf "$TMP/nodash.lock" true
check "works without --" [ $? -eq 0 ]

echo "# $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
