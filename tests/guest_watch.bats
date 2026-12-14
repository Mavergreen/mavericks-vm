#!/usr/bin/env bats
# platform: host-agnostic -- Linux action and test harness; GNU tools where documented.
#
# QUEUE 241: the guest is watched from the boot on, so a hang the test itself times out and cleans up
# still leaves what the guest looked like while it hung. These tests never run the watch loop as a
# daemon: their ssh only records, and the loop runs in the foreground for a counted number of samples.

setup() {
    REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    B="$BATS_TEST_TMPDIR/bin"; mkdir -p "$B"
    export STUB_LOG="$BATS_TEST_TMPDIR/ssh.log" SSH_IN="$BATS_TEST_TMPDIR/ssh.stdin"
    : > "$STUB_LOG"
    # a recording ssh: argv to STUB_LOG, stdin (unless -n) to SSH_IN; it runs nothing. SSH_FAIL fails it;
    # the facts command answers SSH_FACTS; the tar of the watch dir answers with SSH_TAR's file
    cat > "$B/ssh" <<'S'
#!/bin/bash
printf 'ssh %s\n' "$*" >> "$STUB_LOG"
[ -z "${SSH_FAIL:-}" ] || exit 255
case " $* " in *" -n "*) ;; *) cat > "$SSH_IN" ;; esac
case "$*" in
  *hw.ncpu*) echo "${SSH_FACTS:-2 CPUs, 4096 MB, Mac OS X 10.9.5 (13F1112)}" ;;
  *"tar cf -"*) [ -z "${SSH_TAR:-}" ] || cat "$SSH_TAR" ;;
  *ps\ -axo*) echo "  PID  PPID STAT" ;;
esac
exit 0
S
    chmod +x "$B/ssh"
    export PATH="$B:$REPO/tests/stubs:$PATH" HOME="$BATS_TEST_TMPDIR/home"
    mkdir -p "$HOME/.ssh"; : > "$HOME/.ssh/config"
}

@test "start prints the guest's CPUs and memory, then starts the loop detached" {
    run bash "$REPO/scripts/guest-watch.sh" start
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [[ "$output" == *"mavericks-vm: guest: 2 CPUs, 4096 MB, Mac OS X 10.9.5 (13F1112)"* ]] || { echo "$output"; false; }
    cmp "$SSH_IN" "$REPO/scripts/guest-watch-loop.sh"
    grep -q 'mavericks rm -rf /tmp/mavericks-vm-watch && mkdir -p /tmp/mavericks-vm-watch && cat > /tmp/mavericks-vm-watch/loop.sh' "$STUB_LOG"
    grep -qF -- 'sh /tmp/mavericks-vm-watch/loop.sh /tmp/mavericks-vm-watch > /dev/null 2>&1 < /dev/null &' "$STUB_LOG" || { cat "$STUB_LOG"; false; }
}

@test "watch-processes false prints the guest's facts and starts nothing" {
    run bash "$REPO/scripts/guest-watch.sh" start false
    [ "$status" -eq 0 ]
    [[ "$output" == *"mavericks-vm: guest: 2 CPUs"* ]] || { echo "$output"; false; }
    [[ "$output" == *"watch-processes is false"* ]] || { echo "$output"; false; }
    [ "$(grep -c . "$STUB_LOG")" -eq 1 ] || { cat "$STUB_LOG"; false; }
}

@test "the loop starts niced" {
    run bash "$REPO/scripts/guest-watch.sh" start true
    grep -qF -- '-n nohup nice -n 10 sh /tmp/mavericks-vm-watch/loop.sh' "$STUB_LOG" || { cat "$STUB_LOG"; false; }
}

@test "a guest that cannot be watched warns and fails nothing" {
    SSH_FAIL=1 run bash "$REPO/scripts/guest-watch.sh" start
    [ "$status" -eq 0 ]
    [[ "$output" == *"mavericks-vm: guest: unreadable"* ]] || { echo "$output"; false; }
    [[ "$output" == *"::warning title=mavericks-vm::the guest's process sampler did not start"* ]] || { echo "$output"; false; }
    SSH_FAIL=1 run bash "$REPO/scripts/guest-watch.sh" collect "$BATS_TEST_TMPDIR/got"
    [ "$status" -eq 0 ]
}

@test "collect takes a ps and a spindump now, and brings back the loop's samples" {
    t="$BATS_TEST_TMPDIR/t"; mkdir -p "$t"; echo sample > "$t/ps.0"; echo stacks > "$t/spindump.1.txt"
    tar -C "$t" -cf "$BATS_TEST_TMPDIR/w.tar" ps.0 spindump.1.txt
    SSH_TAR="$BATS_TEST_TMPDIR/w.tar" run bash "$REPO/scripts/guest-watch.sh" collect "$BATS_TEST_TMPDIR/got"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ -s "$BATS_TEST_TMPDIR/got/ps-at-failure.txt" ]
    [ "$(cat "$BATS_TEST_TMPDIR/got/ps.0")" = sample ] && [ "$(cat "$BATS_TEST_TMPDIR/got/spindump.1.txt")" = stacks ]
    grep -qF 'sudo -n /usr/sbin/spindump -notarget 5 20 -file /tmp/mavericks-vm-watch/spindump-at-failure.txt' "$STUB_LOG"
}

# The loop itself, in the foreground, over a stand-in ps whose table is PS_TABLE's file, and a sudo that
# only records what it was asked
loop_stubs() {
    cat > "$B/ps" <<'P'
#!/bin/bash
echo "  PID  PPID STAT        F     ELAPSED      TIME  %CPU COMMAND"
cat "$PS_TABLE"
P
    printf '#!/bin/bash\necho "{ 1.00 1.00 1.00 }"\n' > "$B/sysctl"
    printf '#!/bin/bash\necho "sudo $*" >> "$STUB_LOG"\n' > "$B/sudo"
    chmod +x "$B/ps" "$B/sysctl" "$B/sudo"
    W="$BATS_TEST_TMPDIR/w"; mkdir -p "$W"
}
loop() {
    loop_stubs
    GUEST_WATCH_EVERY=0 GUEST_WATCH_SAMPLES="$1" timeout 30 sh "$REPO/scripts/guest-watch-loop.sh" "$W"
}

@test "the loop keeps the last 60 samples, each with the time, the load and every process" {
    export PS_TABLE="$BATS_TEST_TMPDIR/table"; echo "  101     1 Ss    4004  01:00  0:00.01   0.0 /sbin/launchd" > "$PS_TABLE"
    loop 63
    [ "$(ls "$W" | grep -c '^ps\.')" -eq 60 ]
    [ ! -e "$W/ps.60" ]
    grep -qx "load { 1.00 1.00 1.00 }" "$W/ps.2"
    grep -q '/sbin/launchd' "$W/ps.59"
}

@test "a zombie or exiting process seen twice is spindumped once; U, a daemon's idle state, never" {
    export PS_TABLE="$BATS_TEST_TMPDIR/table"
    printf '%s\n' "  201   200 U     4004  09:00  0:00.01   0.0 /usr/sbin/distnoted agent" \
                  "  301   300 Z     6006  00:30  0:00.00   0.0 (python)" > "$PS_TABLE"
    loop 1
    run grep -c spindump "$STUB_LOG"
    [ "$output" -eq 0 ]
    : > "$STUB_LOG"; rm -rf "$W"
    loop 4
    [ "$(grep -c 'spindump -notarget 5 20' "$STUB_LOG")" -eq 1 ] || { cat "$STUB_LOG"; false; }
    echo "  302   300 E     6006  00:30  0:00.00   0.0 (python)" >> "$PS_TABLE"
    : > "$STUB_LOG"; rm -rf "$W"
    loop 4
    [ "$(grep -c 'spindump' "$STUB_LOG")" -eq 1 ] || { cat "$STUB_LOG"; false; }
}

@test "the loop spindumps at most three times" {
    export PS_TABLE="$BATS_TEST_TMPDIR/table" n=0
    : > "$PS_TABLE"
    # each sample's table holds the zombies of every earlier one, so a new one persists every time
    for i in 1 2 3 4 5; do echo "  40$i   400 Z     6006  00:30  0:00.00   0.0 (sleep)" >> "$PS_TABLE"; done
    cat > "$B/ps" <<'P'
#!/bin/bash
n=$(cat "$PS_TABLE.n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$PS_TABLE.n"
echo "  PID  PPID STAT        F     ELAPSED      TIME  %CPU COMMAND"
head -n "$n" "$PS_TABLE"
P
    printf '#!/bin/bash\necho "{ 1.00 1.00 1.00 }"\n' > "$B/sysctl"
    printf '#!/bin/bash\necho "sudo $*" >> "$STUB_LOG"\n' > "$B/sudo"
    chmod +x "$B/ps" "$B/sysctl" "$B/sudo"
    W="$BATS_TEST_TMPDIR/w"; mkdir -p "$W"
    GUEST_WATCH_EVERY=0 GUEST_WATCH_SAMPLES=6 timeout 30 sh "$REPO/scripts/guest-watch-loop.sh" "$W"
    [ "$(grep -c spindump "$STUB_LOG")" -eq 3 ] || { cat "$STUB_LOG"; false; }
}

# spec: it runs in every product's guest and must never change a product's outcome: a spindump that is not
#       there, or a sudo that refuses, is logged, and the loop samples on
@test "a missing spindump or a refusing sudo is logged, and the loop samples on" {
    export PS_TABLE="$BATS_TEST_TMPDIR/table"
    echo "  301   300 Z     6006  00:30  0:00.00   0.0 (python)" > "$PS_TABLE"
    for sudo in 'shift; exec "$@"' 'echo "sudo: a password is required" >&2; exit 1'; do
        loop_stubs
        printf '#!/bin/bash\n%s\n' "$sudo" > "$B/sudo"; chmod +x "$B/sudo"
        rm -rf "$W"; mkdir -p "$W"
        run env GUEST_WATCH_EVERY=0 GUEST_WATCH_SAMPLES=5 timeout 30 sh "$REPO/scripts/guest-watch-loop.sh" "$W"
        [ "$status" -eq 0 ] || { echo "$sudo: $output"; false; }
        [ "$(ls "$W" | grep -c '^ps\.')" -eq 5 ] || { echo "$sudo: $(ls "$W")"; false; }
        grep -qE '^[0-9TZ:-]* spindump 1 exited [1-9][0-9]* for pids 301 $' "$W/loop.log" || { echo "$sudo:"; cat "$W/loop.log"; false; }
    done
}
