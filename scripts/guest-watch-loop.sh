#!/bin/sh
# platform: macOS-only -- runs ps, sysctl and spindump inside the Mavericks guest.
# platform: Mac OS X 10.9's /bin/sh, as the guest's user (guest-watch.sh copies it in and starts it with nohup)
#   usage: guest-watch-loop.sh <dir>
#          env in:  GUEST_WATCH_EVERY (seconds between samples, default 30), GUEST_WATCH_SAMPLES (tests: stop after that many)
#          out:     <dir>/ps.<0-59>: the last 60 samples, each the UTC time, the load and every process with its
#                   state, flags and CPU; <dir>/spindump.<1-3>.txt: every thread's kernel and user stacks, taken
#                   when a process stays a zombie (Z) or exiting (E) from one sample to the next, once for each
#                   such process (not U: 10.9's daemons idle in that state, waiting on a Mach message);
#                   <dir>/loop.log: each spindump that failed, and its status
# spec: tests/guest_watch.bats -- it runs in every product's guest, so nothing it does can change a product's
#       outcome: no set -e, every command's failure is logged or ignored and the loop goes on; its only cost
#       is a ps every 30 s, niced, and at most three spindumps
# spec: tests/guest_watch.bats -- QUEUE 241: a signalled child that is never reaped hangs a test for its whole
#       timeout, and by the time the step fails the test has killed what it was waiting on; the samples are what
#       the guest looked like while it hung. 10.9's ps leaves wchan empty, so the kernel side comes from spindump.
d="${1:?usage: guest-watch-loop.sh <dir>}"
every="${GUEST_WATCH_EVERY:-30}"
n=0 dumps=0
: > "$d/stuck.prev"; : > "$d/stuck.dumped"
while :; do
  f="$d/ps.$((n % 60))"
  n=$((n + 1))
  {
    date -u '+%Y-%m-%dT%H:%M:%SZ'
    echo "load $(sysctl -n vm.loadavg)"
    ps -axo pid,ppid,stat,flags,etime,time,%cpu,command
  } > "$f.tmp" 2>&1 && mv "$f.tmp" "$f"
  awk '$1 ~ /^[0-9]+$/ && $3 ~ /^[ZE]/ { print $1 }' "$f" | sort > "$d/stuck.now"
  comm -12 "$d/stuck.prev" "$d/stuck.now" | comm -23 - "$d/stuck.dumped" > "$d/stuck.new"
  if [ "$dumps" -lt 3 ] && [ -s "$d/stuck.new" ]; then
    dumps=$((dumps + 1))
    sort -o "$d/stuck.dumped" "$d/stuck.dumped" "$d/stuck.new"
    sudo -n /usr/sbin/spindump -notarget 5 20 -file "$d/spindump.$dumps.txt" > /dev/null 2>&1
    s=$?
    [ "$s" -eq 0 ] || echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') spindump $dumps exited $s for pids $(tr '\n' ' ' < "$d/stuck.new")" >> "$d/loop.log"
  fi
  mv "$d/stuck.now" "$d/stuck.prev"
  [ "$n" != "${GUEST_WATCH_SAMPLES:-}" ] || exit 0
  sleep "$every"
done
