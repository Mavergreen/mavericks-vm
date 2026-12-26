#!/bin/bash
# platform: host-agnostic -- Linux action and test harness; GNU tools where documented.
# platform: GitHub's Linux runners only (bash, OpenSSH, GNU tar) -- this Action runs nowhere else
#   usage: guest-watch.sh start [true|false]  print the guest's facts and, unless false (the watch-processes
#                                             input), start guest-watch-loop.sh in it, niced
#          guest-watch.sh collect <dir>  the loop's samples, and a ps and a spindump taken now, into <dir>
#          out:     exit 0 always: what this gathers is evidence, and a guest that cannot give it fails no step
# spec: tests/guest_watch.bats -- QUEUE 241: a test that hangs on a child never reaped is killed by its own
#       timeout long before the step fails, so the guest is watched from the boot on, not only asked at the end
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
w=/tmp/mavericks-vm-watch
g() { ssh -F "${MVM_SSH_CONFIG:-$HOME/.ssh/config}" -o ConnectTimeout=5 -o BatchMode=yes mavericks "$@"; }

case "${1:-}" in
  start)
    # spec: tests/guest_watch.bats -- the guest's CPUs against the jobs a test runner starts (python-315's
    #       load 9.08, then 17.53, at -j2) needs the guest's own count in the log
    # shellcheck disable=SC2016  # expanded in the guest
    facts="$(g -n 'echo "$(sysctl -n hw.ncpu) CPUs, $(( $(sysctl -n hw.memsize) / 1048576 )) MB, Mac OS X $(sw_vers -productVersion) ($(sysctl -n kern.osversion))"' 2>/dev/null)" || facts="unreadable"
    echo "mavericks-vm: guest: $facts"
    [ "${2:-true}" = true ] || { echo "mavericks-vm: watch-processes is false: the guest's processes are not sampled"; exit 0; }
    if ! g "rm -rf $w && mkdir -p $w && cat > $w/loop.sh" < "$here/guest-watch-loop.sh" \
       || ! g -n "nohup nice -n 10 sh $w/loop.sh $w > /dev/null 2>&1 < /dev/null &"; then
      echo "::warning title=mavericks-vm::the guest's process sampler did not start; a hang in this run will have no samples"
    fi
    exit 0 ;;
  collect)
    d="${2:?usage: guest-watch.sh collect <dir>}"
    mkdir -p "$d"
    timeout 60 ssh -F "${MVM_SSH_CONFIG:-$HOME/.ssh/config}" -o ConnectTimeout=5 -o BatchMode=yes -n mavericks \
      'date -u; sysctl -n vm.loadavg; ps -axo pid,ppid,stat,flags,etime,time,%cpu,command' > "$d/ps-at-failure.txt" 2>/dev/null || true
    timeout 60 ssh -F "${MVM_SSH_CONFIG:-$HOME/.ssh/config}" -o ConnectTimeout=5 -o BatchMode=yes -n mavericks \
      "sudo -n /usr/sbin/spindump -notarget 5 20 -file $w/spindump-at-failure.txt > /dev/null 2>&1" || true
    timeout 60 ssh -F "${MVM_SSH_CONFIG:-$HOME/.ssh/config}" -o ConnectTimeout=5 -o BatchMode=yes -n mavericks \
      "cd $w 2>/dev/null && tar cf - ps.* spindump*.txt loop.log 2>/dev/null" | tar xf - -C "$d" 2>/dev/null || true
    exit 0 ;;
  *) echo "usage: guest-watch.sh start | collect <dir>" >&2; exit 2 ;;
esac
