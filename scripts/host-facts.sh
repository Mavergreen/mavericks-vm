#!/bin/bash
# platform: host-agnostic -- Linux action and test harness; GNU tools where documented.
# platform: GitHub's Linux runners only (bash, /proc, /sys) -- this Action runs nowhere else
#   usage: host-facts.sh
#          env in:  ImageOS, ImageVersion (GitHub's runner image), MVM_PROC (tests: a directory standing for /proc),
#                   MVM_SYS (tests: one standing for /sys)
#          out:     one line naming the host: its CPU model and microcode, CPUs, kernel, QEMU and KVM module
# spec: tests/host_facts.bats -- QUEUE 241: GitHub's ubuntu runners land on several host CPUs (AMD EPYC 7763,
#       9V45, 9V74 seen), and a guest hang that comes and goes could not be laid against them, since no run said
#       which it had
set -uo pipefail
proc="${MVM_PROC:-/proc}" sys="${MVM_SYS:-/sys}"
cpu="$(sed -n 's/^model name[[:space:]]*: //p' "$proc/cpuinfo" 2>/dev/null | sed -n 1p)"
mc="$(sed -n 's/^microcode[[:space:]]*: //p' "$proc/cpuinfo" 2>/dev/null | sed -n 1p)"
n="$(grep -c '^processor' "$proc/cpuinfo" 2>/dev/null)"
kvm=none
for m in kvm_amd kvm_intel; do [ ! -d "$sys/module/$m" ] || kvm="$m"; done
qemu="$(qemu-system-x86_64 --version 2>/dev/null | sed -n 's/^QEMU emulator version \([^ ]*\).*/\1/p')"
echo "mavericks-vm: host: ${cpu:-unknown CPU} (microcode ${mc:-unknown}), ${n:-?} CPUs, kernel $(uname -r), QEMU ${qemu:-unknown}, KVM module $kvm, image ${ImageOS:-unknown} ${ImageVersion:-unknown}"
