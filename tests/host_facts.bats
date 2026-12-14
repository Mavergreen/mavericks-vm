#!/usr/bin/env bats
# platform: host-agnostic -- Linux action and test harness; GNU tools where documented.
#
# QUEUE 241: every run names its host, so a guest flake can be laid against GitHub's host classes.

setup() {
    REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    B="$BATS_TEST_TMPDIR/bin"; mkdir -p "$B"
    printf '#!/bin/bash\necho "QEMU emulator version 10.2.1 (Debian 1:10.2.1+ds-1)"\n' > "$B/qemu-system-x86_64"
    chmod +x "$B/qemu-system-x86_64"
    export PATH="$B:$PATH" MVM_PROC="$BATS_TEST_TMPDIR/proc" MVM_SYS="$BATS_TEST_TMPDIR/sys"
    mkdir -p "$MVM_PROC" "$MVM_SYS/module/kvm" "$MVM_SYS/module/kvm_amd"
    for i in 0 1 2 3; do printf 'processor\t: %s\nmodel name\t: AMD EPYC 7763 64-Core Processor\nmicrocode\t: 0xa0011d5\n\n' "$i"; done > "$MVM_PROC/cpuinfo"
}

@test "the host's CPU, microcode, CPUs, kernel, QEMU, KVM module and image are one line" {
    ImageOS=ubuntu24 ImageVersion=20261111.635 run bash "$REPO/scripts/host-facts.sh"
    [ "$status" -eq 0 ]
    [ "$output" = "mavericks-vm: host: AMD EPYC 7763 64-Core Processor (microcode 0xa0011d5), 4 CPUs, kernel $(uname -r), QEMU 10.2.1, KVM module kvm_amd, image ubuntu24 20261111.635" ] || { echo "$output"; false; }
}

@test "what cannot be read is named unknown, and fails nothing" {
    rm -rf "$MVM_PROC" "$MVM_SYS"; printf '#!/bin/bash\nexit 127\n' > "$B/qemu-system-x86_64"
    run env -u ImageOS -u ImageVersion bash "$REPO/scripts/host-facts.sh"
    [ "$status" -eq 0 ]
    [[ "$output" == "mavericks-vm: host: unknown CPU (microcode unknown), "* ]] || { echo "$output"; false; }
    [[ "$output" == *"QEMU unknown, KVM module none, image unknown unknown" ]] || { echo "$output"; false; }
}
