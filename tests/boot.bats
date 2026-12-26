#!/usr/bin/env bats
# platform: host-agnostic -- Linux action and test harness; GNU tools where documented.
#
# Booting the cached guest the way the box's own Vagrantfile does, from a
# throwaway overlay, and refusing a runner without room before starting.

setup() {
    REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    export PATH="$REPO/tests/stubs:$PATH" STUB_LOG="$BATS_TEST_TMPDIR/stub.log"
    export STUB_QEMU_ARGV="$BATS_TEST_TMPDIR/qemu.argv" HOME="$BATS_TEST_TMPDIR/home"
    mkdir -p "$HOME"; : > "$STUB_LOG"
    export MVM_DATA_DIR="$BATS_TEST_TMPDIR/data" MVM_MEM=4096 MVM_CPU=2 \
        MVM_CPU_MODEL='Penryn,+ssse3,+sse4.1,+sse4.2' MVM_NAT='tcp:8080:80 udp:8081:80' \
        MVM_KVM=/dev/null MVM_SSH_TIMEOUT=2 MVM_SSH_INTERVAL=1
    BOX="$BATS_TEST_TMPDIR/layer"; mkdir -p "$BOX"
    for f in box_0.img OVMF_CODE.fd OVMF_VARS.fd opencore.img; do : > "$BOX/$f"; done
}

boot() { bash "$REPO/scripts/boot.sh" "$@"; }
argv_has() { grep -qxF -- "$1" "$STUB_QEMU_ARGV"; }

@test "QEMU gets the box's machine, CPU, memory, cores and devices" {
    STUB_SSH_UP=1 run boot "$BOX"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    argv_has q35,vmport=off,accel=kvm
    argv_has 'Penryn,+ssse3,+sse4.1,+sse4.2'
    argv_has 4096M
    argv_has 2
    argv_has "if=pflash,format=raw,unit=0,readonly=on,file=$BOX/OVMF_CODE.fd"
    argv_has "id=opencore,if=none,format=raw,snapshot=on,file=$BOX/opencore.img"
    argv_has 'ide-hd,bus=ide.0,drive=target'
}

# spec: packer-plugin-macosx docs/decisions/0035 -- the plugin's one machine shape (shipyard QUEUE 413):
#       OpenCore's disk on virtio-blk in slot 0x10, booted first; one EHCI controller, with no UHCI
#       companions, for a keyboard and a tablet; nothing else on USB
@test "the machine is the plugin's: OpenCore on virtio-blk, booted first; one EHCI for a keyboard and a tablet" {
    STUB_SSH_UP=1 run boot "$BOX"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    argv_has 'virtio-blk-pci,drive=opencore,bootindex=0,bus=pcie.0,addr=0x10'
    argv_has 'ich9-usb-ehci1,id=ehci,bus=pcie.0,addr=0x1d.0'
    argv_has 'usb-kbd,bus=ehci.0'
    argv_has 'usb-tablet,bus=ehci.0'
    ! grep -qE 'uhci|usb-storage|usb-mouse|bus=usb\.0' "$STUB_QEMU_ARGV" || { cat "$STUB_QEMU_ARGV"; false; }
}

# spec: packer-plugin-macosx docs/decisions/0024 -- a fresh -uuid at every boot, which OpenCore makes the
#       guest's system-id (without it, 26-28 s at "Waiting for DSMOS..."), and the NIC's address derived
#       from it as the plugin derives it: 52:54:00 and the SHA-256's first three bytes
@test "each boot has a UUID of its own, and a NIC address derived from it" {
    STUB_SSH_UP=1 run boot "$BOX"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    u1="$(grep -A1 -xF -- -uuid "$STUB_QEMU_ARGV" | sed -n 2p)"
    [[ "$u1" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || { echo "uuid: '$u1'"; false; }
    h="$(printf '%s' "$u1" | sha256sum | cut -c1-64)"
    [ "${h:0:4}" != 1234 ] || skip "this UUID's hash starts 1234; the next three bytes are used"
    argv_has "e1000-82545em,netdev=net0,mac=52:54:00:${h:0:2}:${h:2:2}:${h:4:2}"
    STUB_SSH_UP=1 run boot "$BOX"
    u2="$(grep -A1 -xF -- -uuid "$STUB_QEMU_ARGV" | sed -n 2p)"
    [ -n "$u2" ] && [ "$u1" != "$u2" ] || { echo "$u1 / $u2"; false; }
}

# spec: a scratch USB disk for tests that need a removable disk (Mavergreen/linuxfs's Erase): a
#       throwaway sparse file under data-dir, its own serial, never a host device, and nothing of
#       the guest's own disk or OpenCore
@test "usb-disk-mb attaches a sparse scratch usb-storage disk with its own serial" {
    MVM_USB_DISK_MB=640 MVM_RUN_BOOT=true STUB_SSH_UP=1 run boot "$BOX"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    argv_has "id=scratchusb,if=none,format=raw,file=$MVM_DATA_DIR/scratch-usb.img"
    argv_has 'usb-storage,bus=ehci.0,drive=scratchusb,serial=MVM-SCRATCH-USB'
    [ "$(wc -c < "$MVM_DATA_DIR/scratch-usb.img")" -eq $((640 * 1024 * 1024)) ]
    # sparse, where this filesystem has holes at all (HFS+ does not: a probe file tells)
    truncate -s 64M "$BATS_TEST_TMPDIR/probe"
    if [ "$(du -k "$BATS_TEST_TMPDIR/probe" | cut -f1)" -lt 1024 ]; then
        [ "$(du -k "$MVM_DATA_DIR/scratch-usb.img" | cut -f1)" -lt 1024 ] || { echo "not sparse"; false; }
    fi
}

@test "without usb-disk-mb, no scratch disk is made or attached" {
    MVM_USB_DISK_MB= STUB_SSH_UP=1 run boot "$BOX"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    ! grep -q scratchusb "$STUB_QEMU_ARGV" || false
    ! grep -q MVM-SCRATCH-USB "$STUB_QEMU_ARGV" || false
    [ ! -e "$MVM_DATA_DIR/scratch-usb.img" ]
}

# spec: the scratch disk belongs to the boot that runs the user's run: commands; a base, layer or
#       prepared image-build boot (main.sh sets MVM_RUN_BOOT=true only on the run boot) gets none
@test "a build boot gets no scratch disk even with usb-disk-mb set" {
    MVM_USB_DISK_MB=640 MVM_RUN_BOOT= STUB_SSH_UP=1 run boot "$BOX"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    ! grep -q scratchusb "$STUB_QEMU_ARGV" || false
    ! grep -q MVM-SCRATCH-USB "$STUB_QEMU_ARGV" || false
    [ ! -e "$MVM_DATA_DIR/scratch-usb.img" ]
}

@test "a second boot starts from a fresh, blank scratch disk" {
    mkdir -p "$MVM_DATA_DIR"; echo stale > "$MVM_DATA_DIR/scratch-usb.img"
    MVM_USB_DISK_MB=8 MVM_RUN_BOOT=true STUB_SSH_UP=1 run boot "$BOX"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$(wc -c < "$MVM_DATA_DIR/scratch-usb.img")" -eq $((8 * 1024 * 1024)) ]
    ! grep -q stale "$MVM_DATA_DIR/scratch-usb.img" || false
}

@test "the cached disk is a read-only backing file; writes go to an overlay under data-dir" {
    STUB_SSH_UP=1 run boot "$BOX"
    [ "$status" -eq 0 ]
    grep -q "^qemu-img create -f qcow2 -F qcow2 -b $BOX/box_0.img $MVM_DATA_DIR/" "$STUB_LOG"
    # spec: zeros a guest writes (diskutil secureErase, a test's dd) become holes, not stored
    #       blocks: a zero-fill grew an overlay by 51.7 GB without it and by 344 MB with it
    #       (packer-plugin-macosx TestTheTargetDriveStoresZerosAsHoles, measured 2026-10-07)
    grep -q "^id=target,if=none,format=qcow2,detect-zeroes=unmap,discard=unmap,file=$MVM_DATA_DIR/" "$STUB_QEMU_ARGV"
}

# spec: a layer or prepared image is a delta over the image below it; booting one whose chain has a
#       missing link fails late and obscurely inside the guest, so the chain is checked first
@test "the backing chain is checked before the overlay is made" {
    STUB_SSH_UP=1 run boot "$BOX"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    ci=$(grep -nxF "qemu-img info --backing-chain $BOX/box_0.img" "$STUB_LOG" | cut -d: -f1)
    cc=$(grep -n '^qemu-img create' "$STUB_LOG" | cut -d: -f1)
    [ -n "$ci" ] && [ -n "$cc" ] && [ "$ci" -lt "$cc" ] || { cat "$STUB_LOG"; false; }
}

@test "a broken backing chain fails, by name and with qemu-img's words, before QEMU starts" {
    STUB_QEMU_IMG_INFO_FAIL="qemu-img: Could not open '../box/box_0.img': No such file or directory" \
        STUB_SSH_UP=1 run boot "$BOX"
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error title=mavericks-vm::booting the layer image: the cached guest's backing chain is broken: qemu-img: Could not open '../box/box_0.img': No such file or directory"* ]] || false
    [ ! -e "$STUB_QEMU_ARGV" ]
    run grep -q '^qemu-img create' "$STUB_LOG"
    [ "$status" -ne 0 ]
}

# spec: a workflow command is one line, so qemu-img's lines are joined as GitHub's annotations
#       want them: % as %25, CR as %0D, LF as %0A (task 3 review, minor 3)
@test "a broken chain's multi-line error is one annotation, its newlines encoded" {
    STUB_QEMU_IMG_INFO_FAIL=$'qemu-img: first line\n50% of the second' run boot "$BOX"
    [ "$status" -eq 1 ]
    [[ "$output" == *"backing chain is broken: qemu-img: first line%0A50%25 of the second"* ]] || false
    [ "$(grep -c '::error' <<< "$output")" -eq 1 ] || { echo "$output"; false; }
    [[ "$output" != *$'\n50% of the second'* ]] || false
}

# spec: one ::error per failure, naming the image and the step; boot.sh names its own, so main.sh
#       does not, and a failure boot.sh did not foresee is still named once
@test "a failure boot.sh does not foresee is named once, with the image" {
    fake="$BATS_TEST_TMPDIR/fake"; mkdir -p "$fake"
    printf '#!/bin/bash\nexit 1\n' > "$fake/qemu-system-x86_64"; chmod +x "$fake/qemu-system-x86_64"
    PATH="$fake:$PATH" STUB_SSH_UP=1 run boot "$BOX"
    [ "$status" -ne 0 ]
    [ "$(grep -c '::error' <<< "$output")" -eq 1 ] || { echo "$output"; false; }
    [[ "$output" == *"::error title=mavericks-vm::booting the layer image failed"* ]] || false
}

@test "the prepared image's boot is named for the prepared image" {
    P="$BATS_TEST_TMPDIR/prepared"; mkdir -p "$P"
    for f in box_0.img OVMF_CODE.fd OVMF_VARS.fd; do : > "$P/$f"; done
    run boot "$P"
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error title=mavericks-vm::booting the prepared image: the cached guest has no opencore.img"* ]] || false
}

@test "cpu-model reaches -cpu unchanged" {
    MVM_CPU_MODEL=Nehalem STUB_SSH_UP=1 run boot "$BOX"
    [ "$status" -eq 0 ]
    argv_has Nehalem
}

@test "nat lines become hostfwd rules beside the SSH forward" {
    STUB_SSH_UP=1 run boot "$BOX"
    grep -q 'hostfwd=tcp::8080-:80' "$STUB_QEMU_ARGV"
    grep -q 'hostfwd=udp::8081-:80' "$STUB_QEMU_ARGV"
    grep -q 'hostfwd=tcp:127.0.0.1:[0-9]*-:22' "$STUB_QEMU_ARGV"
}

@test "after boot, ssh mavericks reaches the guest" {
    STUB_SSH_UP=1 run boot "$BOX"
    [ "$status" -eq 0 ]
    grep -q '^Host mavericks$' "$HOME/.ssh/config"
    grep -q 'User vagrant' "$HOME/.ssh/config"
    grep -q "IdentityFile $MVM_DATA_DIR/" "$HOME/.ssh/config"
}

# spec: shipyard QUEUE 413 -- a boot replaces the block an earlier boot wrote, between its markers, and
#       keeps the rest of the file; it writes through a link rather than replacing it
@test "the Host block is written once, however many boots, and the rest of the file is kept" {
    mkdir -p "$HOME/.ssh" "$HOME/dotfiles"
    printf 'Host other\n  User me\n' > "$HOME/dotfiles/ssh-config"
    ln -s "$HOME/dotfiles/ssh-config" "$HOME/.ssh/config"
    for port in 2222 2223 2224; do
        MVM_SSH_PORT=$port STUB_SSH_UP=1 run boot "$BOX"
        [ "$status" -eq 0 ] || { echo "$output"; false; }
    done
    [ -L "$HOME/.ssh/config" ] || { echo "the link was replaced"; false; }
    [ "$(grep -c '^Host mavericks$' "$HOME/.ssh/config")" -eq 1 ] || { cat "$HOME/.ssh/config"; false; }
    grep -qx '  Port 2224' "$HOME/.ssh/config" && ! grep -qE '^  Port 222[23]$' "$HOME/.ssh/config" || { cat "$HOME/.ssh/config"; false; }
    [ "$(sed -n 1,2p "$HOME/.ssh/config")" = "$(printf 'Host other\n  User me')" ] || { cat "$HOME/.ssh/config"; false; }
}

# spec: scripts/boot.sh -- markers that do not pair up are refused before QEMU starts, and the file is
#       left byte for byte as it was
@test "an unpaired marker in the ssh config is refused, naming the file, and the file is left alone" {
    mkdir -p "$HOME/.ssh"
    for body in '# >>> mavericks-vm\nHost mavericks\nHost mine\n  User me\n' \
                'Host mine\n# <<< mavericks-vm\n  User me\n' \
                '# >>> mavericks-vm\n# >>> mavericks-vm\n# <<< mavericks-vm\nHost mine\n'; do
        printf "$body" > "$HOME/.ssh/config"
        cp "$HOME/.ssh/config" "$BATS_TEST_TMPDIR/before"
        : > "$STUB_LOG"
        STUB_SSH_UP=1 run boot "$BOX"
        [ "$status" -ne 0 ] || { echo "$output"; false; }
        [[ "$output" == *"$HOME/.ssh/config holds a"*"without its partner"* ]] || { echo "$output"; false; }
        cmp -s "$HOME/.ssh/config" "$BATS_TEST_TMPDIR/before" || { cat "$HOME/.ssh/config"; false; }
        ! grep -qE '^(qemu-img create|qemu-system)' "$STUB_LOG" || { cat "$STUB_LOG"; false; }
    done
}

# spec: shipyard QUEUE 413 -- MVM_SSH_CONFIG, for a developer's own machine: the block goes there, ssh is
#       pointed there, and ~/.ssh/config is never touched
@test "MVM_SSH_CONFIG puts the Host block in another file and leaves ~/.ssh/config alone" {
    MVM_SSH_CONFIG="$BATS_TEST_TMPDIR/mvm-ssh/config" STUB_SSH_UP=1 run boot "$BOX"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -q '^Host mavericks$' "$BATS_TEST_TMPDIR/mvm-ssh/config"
    [ ! -e "$HOME/.ssh/config" ] || { cat "$HOME/.ssh/config"; false; }
    grep -qxF "ssh -F $BATS_TEST_TMPDIR/mvm-ssh/config mavericks true" "$STUB_LOG"
}

@test "the SSH wait names the config it wrote: ssh reads the passwd home, not \$HOME" {
    STUB_SSH_UP=1 run boot "$BOX"
    [ "$status" -eq 0 ]
    grep -qxF "ssh -F $HOME/.ssh/config mavericks true" "$STUB_LOG"
}

@test "no SSH within the timeout fails, with the serial log's tail" {
    mkdir -p "$MVM_DATA_DIR"; printf 'panic(cpu 0 caller ...)\n' > "$MVM_DATA_DIR/serial.log"
    run boot "$BOX"
    [ "$status" -ne 0 ]
    [[ "$output" == *"panic(cpu 0"* ]] || false
}

# spec: the timeout is wall-clock time: each attempt against an unanswering guest can itself take
#       ConnectTimeout, so counting only the sleeps between attempts tripled it on GitHub (Actions
#       run 37539764898: a 600 s timeout took 30 minutes)
@test "the SSH timeout counts the attempts' own time, not only the sleeps between them" {
    start=$SECONDS
    STUB_SSH_HANG=2 run boot "$BOX"
    [ "$status" -ne 0 ]
    [ $((SECONDS - start)) -le 5 ] || { echo "took $((SECONDS - start))s for a 2s timeout"; false; }
}

# spec: QEMU daemonizes and outlives the step, so whatever is in its environment any later step
#       can read from /proc/<pid>/environ: neither the image key nor the token may be there
#       (final review, I2)
@test "QEMU never inherits the image key or the registry token" {
    MVM_IMAGE_KEY='AGE-SECRET-KEY-1NEVERINQEMU' MVM_TOKEN='ghp_neverinqemu' STUB_SSH_UP=1 run boot "$BOX"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    run grep -E 'NEVERINQEMU|neverinqemu' "$STUB_QEMU_ARGV.env"
    [ "$status" -ne 0 ]
}

# spec: an ssh session to a guest that dies waits forever without keepalives; with them a dead
#       guest fails the step within about two minutes, named by ssh
@test "the ssh config notices a dead guest instead of waiting forever" {
    STUB_SSH_UP=1 run boot "$BOX"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -qE '^ *ServerAliveInterval [0-9]+$' "$HOME/.ssh/config"
    grep -qE '^ *ServerAliveCountMax [0-9]+$' "$HOME/.ssh/config"
}

@test "a runner without /dev/kvm is refused, by name" {
    MVM_KVM=/nonexistent run boot "$BOX"
    [ "$status" -ne 0 ]
    [[ "$output" == *"::error title=mavericks-vm::booting the layer image: /nonexistent"* ]] || false
    [ "$(grep -c '::error' <<< "$output")" -eq 1 ] || { echo "$output"; false; }
}

@test "space: a data-dir with less room than needed is refused, naming both numbers" {
    mkdir -p "$MVM_DATA_DIR"
    MVM_SPACE_AVAILABLE_KIB=1048576 run bash "$REPO/scripts/space.sh" hit
    [ "$status" -ne 0 ]
    [[ "$output" == *"1 GiB"* ]] || false
    [[ "$output" == *"$MVM_DATA_DIR"* ]] || false
    MVM_SPACE_AVAILABLE_KIB=$((100*1024*1024)) run bash "$REPO/scripts/space.sh" miss
    [ "$status" -eq 0 ]
    # spec: cache-after-prepare's snapshot writes a whole new image and encrypts it, which no check
    #       covered (final review, I5)
    MVM_SPACE_AVAILABLE_KIB=1048576 run bash "$REPO/scripts/space.sh" prepare
    [ "$status" -ne 0 ]
    [[ "$output" == *"prepare"* ]] || false
}

# spec: one ::error per failure, naming the image and the step it was checked for (task 3 review,
#       minor 2); main.sh adds none of its own
@test "space: each check names the image and the step it makes room for" {
    mkdir -p "$MVM_DATA_DIR"
    while IFS='|' read -r what want; do
        MVM_SPACE_AVAILABLE_KIB=1048576 run bash "$REPO/scripts/space.sh" "$what"
        [ "$status" -eq 1 ]
        [[ "$output" == "::error title=mavericks-vm::$want: $MVM_DATA_DIR has 1 GiB free"* ]] || { echo "$what: $output"; false; }
    done <<'TABLE'
hit|pulling the cached images
miss|building the base image and the layer over it
layer|building the layer image
prepare|snapshotting the prepared image
TABLE
}

@test "a usage error names what boot.sh does" {
    run boot
    [ "$status" -eq 2 ]
    [[ "$output" == *"booting"* ]] || false
}
