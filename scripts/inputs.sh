#!/bin/bash
# platform: host-agnostic -- Linux action and test harness; GNU tools where documented.
# platform: GitHub's Linux runners only (bash, GNU coreutils) -- this Action runs nowhere else
#   usage: inputs.sh
#          env in:  MVM_IN_* (action.yml passes every input; MVM_IN_HAS_IMAGE_KEY is whether
#                   image-key was given, never the key itself)
#          out:     MVM_* lines appended to $GITHUB_ENV, or an ::error:: and exit 1, writing nothing
set -euo pipefail

die() { echo "::error title=mavericks-vm::$*"; exit 1; }

# spec: tests/inputs.bats -- an empty image-key is a fork's pull request (or a repo without the
#       org secret), and must fail before anything is downloaded, built or pushed
[ "${MVM_IN_HAS_IMAGE_KEY:-false}" = true ] \
  || die "image-key is empty. It encrypts and decrypts the cached guest, from a secret (MAVERICKS_VM_KEY: make one with age-keygen); a pull request from a fork never receives secrets, so a fork cannot run Mavericks tests here"

case "${MVM_IN_OSNAME:-mavericks}" in mavericks) ;; *) die "osname: only mavericks is supported (got '${MVM_IN_OSNAME}')" ;; esac
case "${MVM_IN_RELEASE:-10.9}" in 10.9) ;; *) die "release: only 10.9 is supported (got '${MVM_IN_RELEASE}')" ;; esac
case "${MVM_IN_ARCH:-x86_64}" in x86_64) ;; *) die "arch: only x86_64 is supported (got '${MVM_IN_ARCH}')" ;; esac

posint() {  # $1 = input name, $2 = value
  case "$2" in ''|*[!0-9]*|0*) die "$1: want a positive whole number (got '$2')" ;; esac
}
posint mem "${MVM_IN_MEM:-}"
posint cpu "${MVM_IN_CPU:-}"

# spec: tests/inputs.bats -- checked here, not inside $(...): there die's ::error went into the
#       variable, and a bad value failed the step with nothing said
boolean() {  # $1 = input name, $2 = its value, with its default for empty
  case "$2" in true|false) ;; *) die "$1: want true or false (got '$2')" ;; esac
}
copyback="${MVM_IN_COPYBACK:-true}"; boolean copyback "$copyback"
disable_cache="${MVM_IN_DISABLE_CACHE:-false}"; boolean disable-cache "$disable_cache"
after_prepare="${MVM_IN_CACHE_AFTER_PREPARE:-false}"; boolean cache-after-prepare "$after_prepare"
debug="${MVM_IN_DEBUG:-false}"; boolean debug "$debug"
sync_time="${MVM_IN_SYNC_TIME:-false}"; boolean sync-time "$sync_time"
debug_on_error="${MVM_IN_DEBUG_ON_ERROR:-false}"; boolean debug-on-error "$debug_on_error"
aqua_session="${MVM_IN_AQUA_SESSION:-false}"; boolean aqua-session "$aqua_session"
base_only="${MVM_IN_BASE_ONLY:-false}"; boolean base-only "$base_only"
if [ "$base_only" = true ]; then after_prepare=false; fi
watch_processes="${MVM_IN_WATCH_PROCESSES:-true}"; boolean watch-processes "$watch_processes"

# spec: tests/inputs.bats -- usb-disk-mb is a scratch disk's size in MiB, 1 to 16384, or empty for none
usb_disk_mb="${MVM_IN_USB_DISK_MB:-}"
if [ -n "$usb_disk_mb" ]; then
  case "$usb_disk_mb" in *[!0-9]*|0*) die "usb-disk-mb: want a whole number of MiB, 1 to 16384, or empty (got '$usb_disk_mb')" ;; esac
  [ "${#usb_disk_mb}" -le 5 ] && [ "$usb_disk_mb" -le 16384 ] || die "usb-disk-mb: want a whole number of MiB, 1 to 16384, or empty (got '$usb_disk_mb')"
fi

sync="${MVM_IN_SYNC:-rsync}"
case "$sync" in
  rsync|scp|tar|no) ;;
  # platform: stock 10.9 has no FUSE, so the guest cannot mount anything over sshfs
  sshfs) die "sync: sshfs is not supported -- stock Mac OS X 10.9 has no FUSE; use rsync (the default), scp, tar or no" ;;
  nfs) die "sync: nfs is not yet supported; use rsync (the default), scp, tar or no" ;;
  *) die "sync: want rsync, scp, tar or no (got '$sync')" ;;
esac

safe() {  # $1 = input name, $2 = value: one argv word, no shell metacharacters
  case "$2" in ''|*[!A-Za-z0-9.,+=_:-]*) die "$1: '$2' may hold only letters, digits and . , + = _ : -" ;; esac
}
# spec: tests/inputs.bats; packer-plugin-macosx docs/decisions/0009, "The instruction-set levels"
#       -- cpu-isa asks for the guest by what it can run, each level a line measured on this image;
#       keep this table equal to 0009's. enforce makes QEMU refuse a runner that lacks a feature
#       rather than boot a guest that quietly tests as a lower level
cpu_isa="${MVM_IN_CPU_ISA:-}" cpu_model="${MVM_IN_CPU_MODEL:-}"
[ -n "$cpu_isa" ] && [ -n "$cpu_model" ] && die "cpu-isa and cpu-model: set one, not both"
[ -n "$cpu_model" ] || case "${cpu_isa:-none}" in
  none) cpu_model="Penryn,vendor=GenuineIntel,+ssse3,+sse4.1,+sse4.2" ;;
  avx) cpu_model="SandyBridge,vendor=GenuineIntel,-x2apic,-tsc-deadline,enforce" ;;
  avx2) cpu_model="IvyBridge,vendor=GenuineIntel,-x2apic,-tsc-deadline,+avx2,+fma,+bmi1,+bmi2,+movbe,+abm,enforce" ;;
  *) die "cpu-isa: want none, avx or avx2 (got '$cpu_isa')" ;;
esac
safe cpu-model "$cpu_model"
# spec: tests/inputs.bats -- a runner is AMD or Intel by chance, and 10.9 hangs on AMD unless the
#       guest's CPU says GenuineIntel (packer-plugin-macosx docs/host-profile.md G2), so a cpu-model
#       naming no vendor gets that one, right after its model name
case ",$cpu_model," in
  *,vendor=*) ;;
  *) model="${cpu_model%%,*}"; cpu_model="$model,vendor=GenuineIntel${cpu_model#"$model"}" ;;
esac
safe custom-shell-name "${MVM_IN_CUSTOM_SHELL_NAME:-mavericks}"

envs=""
for name in ${MVM_IN_ENVS:-}; do
  case "$name" in [A-Za-z_]*) ;; *) die "envs: '$name' is not a variable name" ;; esac
  case "$name" in *[!A-Za-z0-9_]*) die "envs: '$name' is not a variable name" ;; esac
  envs="${envs:+$envs }$name"
done

# spec: tests/inputs.bats -- vmactions' nat lines, '"8080": "80"' or 'udp:"8081": "80"', become
#       proto:host:guest words, the shape QEMU's hostfwd wants
nat=""
while IFS= read -r line; do
  line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
  [ -n "$line" ] || continue
  if [[ "$line" =~ ^(udp:|tcp:)?\"([0-9]+)\":[[:space:]]*\"([0-9]+)\"$ ]]; then
    proto="${BASH_REMATCH[1]%:}"; nat="${nat:+$nat }${proto:-tcp}:${BASH_REMATCH[2]}:${BASH_REMATCH[3]}"
  else
    die "nat: '$line' is not a \"host\": \"guest\" port line (vmactions' shape; udp: allowed)"
  fi
done <<< "${MVM_IN_NAT:-}"

# spec: docs/superpowers/specs/2026-10-06-mavericks-vm-design.md "Two tiers" (in
#       packer-plugin-macosx) -- Mavergreen's repos share the private registry; any other repo keeps
#       its own encrypted guest in its own actions/cache
case "${MVM_IN_CACHE_STORE:-auto}" in
  auto) if [ "${GITHUB_REPOSITORY_OWNER:-}" = Mavergreen ]; then store="registry"; else store="file"; fi ;;
  shared) store="registry" ;;
  repo) store="file" ;;
  *) die "cache-store: want auto, shared or repo (got '${MVM_IN_CACHE_STORE}')" ;;
esac

data_dir="${MVM_IN_DATA_DIR:-/mnt/mavericks-vm}"
cache_dir="${MVM_IN_CACHE_DIR:-$data_dir/cache}"
case "$data_dir$cache_dir" in *[[:space:]]*) die "data-dir and cache-dir may not contain whitespace" ;; esac
# spec: tests/inputs.bats -- the scripts change directory (packer runs in the template's dir, the
#       deltas are written from their own), so a relative directory would name a different place in each
case "$data_dir" in /*) ;; *) die "data-dir: want an absolute path (got '$data_dir')" ;; esac
case "$cache_dir" in /*) ;; *) die "cache-dir: want an absolute path (got '$cache_dir')" ;; esac

# spec: tests/inputs.bats -- usesh is accepted and ignored, as vmactions does; it writes nothing
{
  echo "MVM_MEM=$MVM_IN_MEM"
  echo "MVM_CPU=$MVM_IN_CPU"
  echo "MVM_CPU_MODEL=$cpu_model"
  echo "MVM_SYNC=$sync"
  echo "MVM_COPYBACK=$copyback"
  echo "MVM_ENVS=$envs"
  echo "MVM_NAT=$nat"
  echo "MVM_DISABLE_CACHE=$disable_cache"
  echo "MVM_CACHE_AFTER_PREPARE=$after_prepare"
  echo "MVM_CACHE_AFTER_PREPARE_SUFFIX=${MVM_IN_CACHE_AFTER_PREPARE_KEY_SUFFIX:-}"
  echo "MVM_SHELL_NAME=${MVM_IN_CUSTOM_SHELL_NAME:-mavericks}"
  echo "MVM_DATA_DIR=$data_dir"
  echo "MVM_CACHE_DIR=$cache_dir"
  echo "MVM_DEBUG=$debug"
  echo "MVM_SYNC_TIME=$sync_time"
  echo "MVM_DEBUG_ON_ERROR=$debug_on_error"
  echo "MVM_AQUA_SESSION=$aqua_session"
  echo "MVM_BASE_ONLY=$base_only"
  echo "MVM_WATCH_PROCESSES=$watch_processes"
  echo "MVM_USB_DISK_MB=$usb_disk_mb"
  echo "MVM_STORE=$store"
  echo "MVM_BLOB_DIR=$data_dir/blob"
} >> "$GITHUB_ENV"
