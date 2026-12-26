#!/bin/bash
# platform: host-agnostic -- Linux action and test harness; GNU tools where documented.
# platform: GitHub's Linux runners only (bash, rsync, OpenSSH, GNU tar) -- this Action runs nowhere else
#   usage: sync.sh in|out
#          env in:  GITHUB_WORKSPACE, MVM_SYNC (rsync|scp|tar|no), MVM_COPYBACK (for out)
#          out:     the workspace in the guest at the same path (in), or back on the runner (out)
set -euo pipefail

case "${1:-}" in in|out) ;; *) echo "usage: sync.sh in|out" >&2; exit 2 ;; esac
mode="$1"
ws="${GITHUB_WORKSPACE:?sync.sh: GITHUB_WORKSPACE is unset}"
cfg="${MVM_SSH_CONFIG:-$HOME/.ssh/config}"
# spec: tests/run.bats "a failing guest command or copy is named, with its status" -- set -e alone
#       ended the step on a bare exit (vintagefs 49196434160, prospero 49225771745)
trap 'rc=$?; echo "sync.sh $mode: ${BASH_COMMAND%% *} (line $LINENO) exited $rc" >&2' ERR
ssh_() {
  local rc=0
  ssh -F "$cfg" mavericks "$@" || rc=$?
  [ "$rc" -eq 0 ] || echo "sync.sh $mode: the guest's command exited $rc: ${1%%$'\n'*}" >&2
  return "$rc"
}
wsq="$(printf '%q' "$ws")"

if [ "$1" = in ]; then
  # spec: tests/run.bats -- vmactions runs in the guest at the runner's own workspace path, so
  #       the path is made whatever sync is; sync: no only leaves it empty
  # platform: 10.9 mounts auto_home on /home, where mkdir fails "Operation not supported", and
  #           GitHub's workspaces live under /home/runner/work; switching the map off and
  #           re-reading it frees /home (MEASURED 2026-10-06 on a 10.9.5 guest). Only the
  #           throwaway overlay changes.
  # platform: 10.9's automount -vc fails with exit 1 and prints nothing (MEASURED 2026-12-14 on 10.9.5, without root),
  #           and just after boot it did (vintagefs 49196434160, prospero 49225771745), so /home
  #           itself is what is checked, and re-read again while it stays mounted
  ssh_ "$(cat <<'GUEST'
if grep -q '^/home' /etc/auto_master 2>/dev/null; then sudo sed -i '' 's|^/home|#/home|' /etc/auto_master || exit 1; fi
i=0
while mount | grep -q ' on /home (autofs'; do
  if [ "$i" -ge 5 ]; then echo "sync.sh: /home is still auto_home's after $i runs of automount -vc; the last exited $s, saying: $o" >&2; exit 1; fi
  [ "$i" -eq 0 ] || sleep 2
  o="$(sudo automount -vc 2>&1)"; s=$?; i=$((i + 1))
done
GUEST
)"
  ssh_ "sudo mkdir -p $wsq && sudo chown vagrant $wsq"
  case "${MVM_SYNC:-rsync}" in
    no) ;;
    rsync) rsync -a --delete -e "ssh -F $cfg" "$ws/" "mavericks:$ws/" ;;
    # spec: tests/run.bats -- a custom-shell step syncs in again over the guest's copy, whose git
    #       objects are read-only, and scp writes into existing files in place; so it lands in an
    #       empty directory, and the guest's cp -f, which replaces a file it cannot open, copies on
    scp) gstage="$(ssh_ "mktemp -d /tmp/mavericks-vm-sync.XXXXXX")"
         scp -F "$cfg" -r -q "$ws/." "mavericks:$gstage/"
         # platform: 10.9's find refuses -delete on an absolute path ("relative path potentially
         #           not safe", Actions run 37556570541), so the guest's copy goes with rm -R
         ssh_ "cp -Rf $(printf '%q' "$gstage")/. $wsq/ && rm -R -f $(printf '%q' "$gstage")" ;;
    # platform: 10.9's bsdtar reads pax, which carries names longer than ustar's 100 bytes
    tar) tar -C "$ws" --format=pax -cf - . | ssh_ "tar -C $wsq -xf -" ;;
  esac
else
  [ "${MVM_COPYBACK:-true}" = true ] || exit 0
  case "${MVM_SYNC:-rsync}" in
    rsync) rsync -a -e "ssh -F $cfg" "mavericks:$ws/" "$ws/" ;;
    # spec: tests/run.bats -- scp writes into each existing file in place, which a read-only one
    #       (every git object) refuses, so it lands in an empty directory first and replaces the
    #       workspace's files from there
    scp) base="${MVM_DATA_DIR:-${RUNNER_TEMP:-/tmp}}"; mkdir -p "$base"
         stage="$(mktemp -d "$base/copyback.XXXXXX")"
         scp -F "$cfg" -r -q "mavericks:$ws/." "$stage/"
         cp -R --remove-destination "$stage/." "$ws/"
         find "$stage" -delete ;;
    tar) ssh_ "tar -C $wsq -cf - ." | tar -C "$ws" -xf - ;;
    no) ;;
  esac
fi
