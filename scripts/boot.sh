#!/bin/bash
# platform: host-agnostic -- Linux action and test harness; GNU tools where documented.
# platform: GitHub's Linux runners only (bash, QEMU from apt, OpenSSH) -- this Action runs nowhere else
#   usage: boot.sh <dir>     <dir> holds the box: box_0.img, OVMF_CODE.fd, OVMF_VARS.fd, opencore.img
#          env in:  MVM_DATA_DIR, MVM_MEM, MVM_CPU, MVM_CPU_MODEL, MVM_NAT, MVM_USB_DISK_MB (and MVM_RUN_BOOT=true, the boot that runs the user's commands); MVM_KVM, MVM_SSH_PORT, MVM_SSH_CONFIG,
#                   MVM_SSH_TIMEOUT, MVM_SSH_INTERVAL (defaults: /dev/kvm, 2222, ~/.ssh/config, 600, 5)
#          out:     the guest running, and "ssh mavericks" reaching it; on failure, exit 1 after the
#                   one ::error naming the image (<dir>'s name: layer, prepared; box is the base)
set -euo pipefail

[ $# -eq 1 ] || { echo "boot.sh: booting an image takes the one dir that holds it; usage: boot.sh <dir>" >&2; exit 2; }
box="$1"
# spec: tests/boot.bats -- one ::error per failure, naming the image and the step; main.sh adds
#       none, so a failure not foreseen here is named on the way out
case "$(basename "$box")" in box) step="booting the base image" ;; *) step="booting the $(basename "$box") image" ;; esac
named=false
err() {  # $1 = what went wrong; a workflow command is one line, so % CR LF are encoded
  local m="${1//'%'/%25}"; m="${m//$'\r'/%0D}"; m="${m//$'\n'/%0A}"
  named=true
  echo "::error title=mavericks-vm::$step: $m"
}
unforeseen() { local rc=$?; [ "$rc" -eq 0 ] || [ "$named" = true ] || echo "::error title=mavericks-vm::$step failed"; }
trap unforeseen EXIT
root="$(cd "$(dirname "$0")/.." && pwd)"
data="${MVM_DATA_DIR:?boot.sh: MVM_DATA_DIR is unset}"
kvm="${MVM_KVM:-/dev/kvm}"
port="${MVM_SSH_PORT:-2222}"
mkdir -p "$data"

[ -w "$kvm" ] || { err "$kvm is not writable: this runner cannot run KVM, and Mavericks under plain emulation is too slow to be worth waiting for"; exit 1; }
for f in box_0.img OVMF_CODE.fd OVMF_VARS.fd opencore.img; do
  [ -f "$box/$f" ] || { err "the cached guest has no $f"; exit 1; }
done

# spec: tests/boot.bats -- a layer or prepared image is a delta over the image below it; one whose
#       chain has a missing link is refused here, before QEMU starts, rather than failing in the guest
if ! chain="$(qemu-img info --backing-chain "$box/box_0.img" 2>&1)"; then
  err "the cached guest's backing chain is broken: $chain"
  exit 1
fi

# spec: tests/boot.bats -- the block is found by its two marker lines, so the file must hold them
#       in pairs: an opening line with no closing one would make the rewrite below drop everything after
#       it, and that file may be someone's own ~/.ssh/config. Refused here, before QEMU starts.
cfg="${MVM_SSH_CONFIG:-$HOME/.ssh/config}"
if [ -f "$cfg" ] && ! awk '/^# >>> mavericks-vm$/ { if (open) bad = 1; open = 1 }
                         /^# <<< mavericks-vm$/ { if (!open) bad = 1; open = 0 }
                         END { exit bad || open }' "$cfg"; then
  err "$cfg holds a \"# >>> mavericks-vm\" or \"# <<< mavericks-vm\" line without its partner, so the block cannot be replaced without losing what follows it: fix the file, or point MVM_SSH_CONFIG at another"
  exit 1
fi
if [ "$cfg" = "$HOME/.ssh/config" ]; then mkdir -p "$HOME/.ssh"; chmod 0700 "$HOME/.ssh"; else mkdir -p "$(dirname "$cfg")"; fi

overlay="$data/overlay.qcow2"
qemu-img create -f qcow2 -F qcow2 -b "$box/box_0.img" "$overlay" > /dev/null

fwd="hostfwd=tcp:127.0.0.1:$port-:22"
for n in ${MVM_NAT:-}; do
  IFS=: read -r proto hp gp <<< "$n"
  fwd="$fwd,hostfwd=$proto::$hp-:$gp"
done

# spec: tests/boot.bats -- usb-disk-mb: a blank sparse scratch disk made afresh at each boot, a file
#       under data-dir (never a host device), on the same EHCI bus as OpenCore but with its own
#       serial; main.sh deletes it when the step ends, as QEMU outlives this script. Only the boot
#       that runs the user's commands gets one (main.sh sets MVM_RUN_BOOT=true there): the base,
#       layer and prepared image-build boots do not
scratch=()
if [ -n "${MVM_USB_DISK_MB:-}" ] && [ "${MVM_RUN_BOOT:-}" = true ]; then
  usb_img="$data/scratch-usb.img"
  rm -f -- "$usb_img"
  truncate -s "${MVM_USB_DISK_MB}M" "$usb_img"
  scratch=(-drive "id=scratchusb,if=none,format=raw,file=$usb_img"
           -device "usb-storage,bus=ehci.0,drive=scratchusb,serial=MVM-SCRATCH-USB")
fi

# spec: packer-plugin-macosx docs/decisions/0024 -- a host UUID of its own, fresh at every boot (each
#       boot is a new guest on a new overlay): QEMU's -uuid, which OpenCore makes the guest's
#       system-id, there before its first daemon asks. Without it the boot waits 26-28 s at
#       "Waiting for DSMOS..." (shipyard QUEUE 413).
# spec: packer-plugin-macosx bin/gate-vm.sh derived_mac -- the NIC's address derives from the UUID,
#       as the plugin's launchers derive theirs: 52:54:00 and the first three bytes of its SHA-256
#       whose first two are not 12 34, so never QEMU's one default
uuid="$( (cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen 2>/dev/null) | tr A-F a-f)" || true
[[ "$uuid" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] \
  || { err "could not make a UUID for the guest (no /proc/sys/kernel/random/uuid, no uuidgen)"; exit 1; }
h="$(printf '%s' "$uuid" | sha256sum | cut -c1-64)"
i=0; while [ "${h:i:4}" = 1234 ]; do i=$((i + 6)); done
mac="52:54:00:${h:i:2}:${h:i+2:2}:${h:i+4:2}"

# spec: packer-plugin-macosx docs/decisions/0035 -- the plugin's one machine shape: q35, OpenCore's
#       disk on virtio-blk in slot 0x10, booted first (neither OVMF nor 10.9 needs it on USB, and 10.9
#       has no virtio driver, so the guest never sees it), the OS disk on AHCI port 0, one EHCI
#       controller for the keyboard and a tablet (10.9 cannot drive XHCI), e1000, VGA; the disk here
#       is an overlay, so the cached image never changes
# spec: tests/boot.bats -- QEMU daemonizes and outlives this step, and a later step can read its
#       environment from /proc: it starts without the image key or the registry token
env -u MVM_IMAGE_KEY -u MVM_TOKEN qemu-system-x86_64 \
  -name mavericks-vm -uuid "$uuid" -machine q35,vmport=off,accel=kvm \
  -cpu "${MVM_CPU_MODEL:?}" -m "${MVM_MEM:?}M" -smp "${MVM_CPU:?}" -parallel none \
  -drive "if=pflash,format=raw,unit=0,readonly=on,file=$box/OVMF_CODE.fd" \
  -drive "if=pflash,format=raw,unit=1,snapshot=on,file=$box/OVMF_VARS.fd" \
  -drive "id=target,if=none,format=qcow2,detect-zeroes=unmap,discard=unmap,file=$overlay" \
  -device ide-hd,bus=ide.0,drive=target \
  -drive "id=opencore,if=none,format=raw,snapshot=on,file=$box/opencore.img" \
  -device virtio-blk-pci,drive=opencore,bootindex=0,bus=pcie.0,addr=0x10 \
  -netdev "user,id=net0,$fwd" -device "e1000-82545em,netdev=net0,mac=$mac" \
  -device ich9-usb-ehci1,id=ehci,bus=pcie.0,addr=0x1d.0 -device usb-kbd,bus=ehci.0 -device usb-tablet,bus=ehci.0 \
  ${scratch[@]+"${scratch[@]}"} \
  -device VGA,vgamem_mb=64 \
  -display none -serial "file:$data/serial.log" -daemonize -pidfile "$data/qemu.pid"

install -m 0600 "$root/scripts/vagrant-insecure.key" "$data/ssh-key"
# spec: tests/boot.bats -- keepalives: a session to a guest that dies fails within about two
#       minutes, named by ssh, instead of waiting forever
# spec: tests/boot.bats -- the Host block is written once (shipyard QUEUE 413): each boot replaces the
#       block between its marker lines, which an earlier boot wrote, and leaves the rest of the file
#       as it was, rewriting it in place so a link or the file's mode survives. MVM_SSH_CONFIG names
#       another file instead, so a developer's own ~/.ssh/config need not be touched at all.
kept=""
[ ! -f "$cfg" ] || kept="$(awk '/^# >>> mavericks-vm$/ { skip = 1 } !skip { print } /^# <<< mavericks-vm$/ { skip = 0 }' "$cfg")"
{
  [ -z "$kept" ] || printf '%s\n' "$kept"
  cat <<SSHCONFIG
# >>> mavericks-vm
Host mavericks
  HostName 127.0.0.1
  Port $port
  User vagrant
  IdentityFile $data/ssh-key
  IdentitiesOnly yes
  StrictHostKeyChecking no
  UserKnownHostsFile /dev/null
  LogLevel ERROR
  ConnectTimeout 10
  ServerAliveInterval 15
  ServerAliveCountMax 8
# <<< mavericks-vm
SSHCONFIG
} > "$data/ssh-config.new"
cat "$data/ssh-config.new" > "$cfg"
rm -f "$data/ssh-config.new"

limit="${MVM_SSH_TIMEOUT:-600}"; every="${MVM_SSH_INTERVAL:-5}"
# spec: tests/boot.bats -- the timeout is wall-clock time: an attempt against a guest whose sshd
#       never answers itself takes up to ConnectTimeout, so counting only the sleeps between
#       attempts made a 600 s timeout take 30 minutes (Actions run 37539764898)
start=$SECONDS
# platform: OpenSSH reads ~/.ssh/config from the passwd entry's home, not $HOME, so every ssh
#           this Action runs names the file it wrote (measured 2026-10-06: with HOME elsewhere, a
#           bare "ssh mavericks" never found the host)
until ssh -F "$cfg" mavericks true 2>/dev/null; do
  if [ $((SECONDS - start)) -ge "$limit" ]; then
    err "the guest did not answer SSH within ${limit}s; the end of its serial log follows"
    tail -n 40 "$data/serial.log" 2>/dev/null || echo "(no serial log)"
    exit 1
  fi
  sleep "$every"
done
echo "boot.sh: the guest answered SSH after $((SECONDS - start))s"
