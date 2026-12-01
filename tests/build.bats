#!/usr/bin/env bats
# platform: host-agnostic -- Linux action and test harness; GNU tools where documented.
#
# A miss builds the guest with the pinned plugin release's own Mavericks template.

setup() {
    REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    export PATH="$REPO/tests/stubs:$PATH" STUB_LOG="$BATS_TEST_TMPDIR/stub.log"
    : > "$STUB_LOG"
    export MVM_DATA_DIR="$BATS_TEST_TMPDIR/data" MVM_CACHE_DIR="$BATS_TEST_TMPDIR/data/cache"
    # A template zip shaped like the release's: templates/mavericks/...
    mkdir -p "$BATS_TEST_TMPDIR/z/templates/mavericks" "$BATS_TEST_TMPDIR/z/templates/mavericks-aquatransport"
    printf 'source "qemu" "mavericks" {}\n' > "$BATS_TEST_TMPDIR/z/templates/mavericks/mavericks.pkr.hcl"
    printf 'source "qemu" "aquatransport" {}\n' > "$BATS_TEST_TMPDIR/z/templates/mavericks-aquatransport/mavericks-aquatransport.pkr.hcl"
    (cd "$BATS_TEST_TMPDIR/z" && zip -qr ../template.zip templates)
    export STUB_TEMPLATE_ZIP="$BATS_TEST_TMPDIR/template.zip"
    PIN="$(tr -d '[:space:]' < "$REPO/components/packer-plugin-macosx/version")"
}

build() { bash "$REPO/scripts/build.sh" mavericks "$@"; }
build_layer() { bash "$REPO/scripts/build.sh" mavericks-aquatransport "$@"; }

@test "the template comes from the pinned release, by its exact asset name" {
    run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -qxF "curl https://github.com/Mavergreen/packer-plugin-macosx/releases/download/$PIN/packer-plugin-macosx_${PIN}_mavericks_template.zip" "$STUB_LOG"
}

# spec: every failure is bounded in time: a download that stalls fails instead of holding the job
@test "the template download is bounded in time" {
    run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -q '^curl-args -fL -sS --connect-timeout 20 --speed-limit 1024 --speed-time 60 .*_mavericks_template.zip$' "$STUB_LOG" \
        || { cat "$STUB_LOG"; false; }
}

# spec: owner ruling R70, 2026-11-02 -- the reader comes out of this zip and runs on a host that holds the image key,
#       so the zip is held to the SHA256SUMS the same release publishes, and fails closed
@test "the template zip is checked against the same release's SHA256SUMS" {
    run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -qxF "curl https://github.com/Mavergreen/packer-plugin-macosx/releases/download/$PIN/packer-plugin-macosx_${PIN}_SHA256SUMS" "$STUB_LOG"
}

@test "a template zip that is not the sum the release lists is refused before packer runs" {
    STUB_SUMS=bad run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 1 ]
    [[ "$output" == *"build.sh: packer-plugin-macosx_${PIN}_mavericks_template.zip does not match the release's SHA256SUMS"* ]] || { echo "$output"; false; }
    run grep -q '^packer' "$STUB_LOG"
    [ "$status" -ne 0 ]
}

@test "a template zip the release's SHA256SUMS does not list is refused" {
    STUB_SUMS=unlisted run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 1 ]
    [[ "$output" == *"build.sh: packer-plugin-macosx_${PIN}_mavericks_template.zip is not in the release's SHA256SUMS"* ]] || { echo "$output"; false; }
}

@test "SHA256SUMS that cannot be downloaded fail the build, saying which download" {
    STUB_SUMS=fail run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 1 ]
    [[ "$output" == *"build.sh: downloading packer-plugin-macosx_${PIN}_SHA256SUMS failed"* ]] || { echo "$output"; false; }
}

@test "a failed template download exits 1 saying which download failed" {
    STUB_TEMPLATE_ZIP="$BATS_TEST_TMPDIR/absent.zip" run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 1 ]
    [[ "$output" == *"build.sh: downloading packer-plugin-macosx_${PIN}_mavericks_template.zip failed"* ]] || { echo "$output"; false; }
}

@test "the plugin is installed at exactly the pinned version, before init" {
    run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
    first=$(grep -n '^packer plugins install github.com/mavergreen/macosx '"$PIN"'$' "$STUB_LOG" | cut -d: -f1)
    init=$(grep -n '^packer init' "$STUB_LOG" | cut -d: -f1)
    [ -n "$first" ] && [ -n "$init" ] && [ "$first" -lt "$init" ]
}

@test "the build is given exactly box.pkrvars.hcl, and the cache under data-dir" {
    run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
    grep -q "^packer build .*-var-file=$REPO/box.pkrvars.hcl" "$STUB_LOG"
    grep -qxF "PACKER_CACHE_DIR=$MVM_CACHE_DIR" "$STUB_LOG"
}

@test "the box's contents land in the target directory" {
    run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
    for f in box_0.img OVMF_CODE.fd OVMF_VARS.fd opencore.img; do
        [ -f "$BATS_TEST_TMPDIR/out/$f" ] || { echo "missing $f"; false; }
    done
}

@test "a failed build fails the step with the end of packer's output" {
    STUB_PACKER_FAIL=1 run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -ne 0 ]
    [[ "$output" == *"the host check refused"* ]] || false
    [[ "$output" != *"packer line 1"$'\n'* ]] || false
}

# spec: docs/superpowers/specs/2026-10-06-mavericks-vm-design.md "Safety" (in packer-plugin-macosx)
#       -- the decrypted guest leaves the disk when the step ends; a miss left packer's own output,
#       the box and the image it was made from, under data-dir/build (final review, I5)
@test "once the box is unpacked, packer's output is gone from data-dir" {
    run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ -f "$BATS_TEST_TMPDIR/out/box_0.img" ]
    run find "$MVM_DATA_DIR/build" -name '*.box' -o -name 'box_0.img' -o -name 'output*'
    [ -z "$output" ] || { echo "left behind: $output"; false; }
}

# spec: packer reports a failed plugin install on stdout, which build.sh threw away: a repo-cache
#       job failed in 0.6 s with no word of why (Actions run 37635562340)
@test "a plugin install that fails says why, in packer's own words" {
    STUB_PACKER_INSTALL_FAIL=1 run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -ne 0 ]
    [[ "$output" == *"API rate limit exceeded"* ]] || false
}

# spec: packer asks GitHub's API for a plugin unauthenticated unless given a token, and a shared
#       runner's address runs out of unauthenticated requests: install and init get the job's own
#       token; packer build, which starts QEMU, never does
@test "plugin install and init are authenticated with the job's token, and the build is not" {
    MVM_TOKEN=ghp_buildtoken run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -qxF 'packer-token plugins set' "$STUB_LOG"
    grep -qxF 'packer-token init set' "$STUB_LOG"
    grep -qxF 'packer-token build ' "$STUB_LOG"
    run grep -F ghp_buildtoken "$STUB_LOG"
    [ "$status" -ne 0 ]
}

# spec: the template name picks the release asset, and the layer's template is given the base box
@test "the layer template comes from its own asset, and is given the base box" {
    mkdir -p "$BATS_TEST_TMPDIR/base"
    run build_layer "$BATS_TEST_TMPDIR/out" "$BATS_TEST_TMPDIR/base"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -qxF "curl https://github.com/Mavergreen/packer-plugin-macosx/releases/download/$PIN/packer-plugin-macosx_${PIN}_mavericks-aquatransport_template.zip" "$STUB_LOG"
    grep -q "^packer build .*-var-file=$REPO/box.pkrvars.hcl .*-var base_box=$BATS_TEST_TMPDIR/base" "$STUB_LOG"
    [ -f "$BATS_TEST_TMPDIR/out/box_0.img" ]
}

@test "the base guest's build is given no base box" {
    run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
    run grep -F base_box "$STUB_LOG"
    [ "$status" -ne 0 ]
}

@test "the layer template needs a base directory" {
    run build_layer "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 2 ]
    [[ "$output" == *"mavericks-aquatransport needs <base-dir>"* ]] || false
}

@test "an unknown template is refused with a usage line naming the two templates" {
    run bash "$REPO/scripts/build.sh" bogus "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 2 ]
    [[ "$output" == *"unknown template: bogus"* ]] || false
    [[ "$output" == *"mavericks"* && "$output" == *"mavericks-aquatransport"* ]] || false
}

@test "the base guest's template takes no base directory" {
    run bash "$REPO/scripts/build.sh" mavericks "$BATS_TEST_TMPDIR/out" "$BATS_TEST_TMPDIR/base"
    [ "$status" -eq 2 ]
    [[ "$output" == *"takes no <base-dir>"* ]] || false
}

# spec: packer runs in the template dir, so a relative base would resolve against that instead
@test "a relative base directory reaches packer as an absolute path" {
    mkdir -p "$BATS_TEST_TMPDIR/rel/base"
    cd "$BATS_TEST_TMPDIR/rel"
    run build_layer "$BATS_TEST_TMPDIR/out" base
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -q " -var base_box=$BATS_TEST_TMPDIR/rel/base " "$STUB_LOG"
}

# spec: one ::error per failure, naming the image: build.sh builds the base for main.sh and the
#       layer's full image for layer.sh, and each of those names what failed; build.sh's own lines
#       are plain, so a failure is never annotated twice
@test "a failed build or plugin install says why in plain lines, and leaves the ::error to its caller" {
    STUB_PACKER_FAIL=1 run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -ne 0 ]
    [[ "$output" == *"the host check refused"* ]] || false
    [[ "$output" != *"::error"* ]] || false
    STUB_PACKER_INSTALL_FAIL=1 run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -ne 0 ]
    [[ "$output" == *"API rate limit exceeded"* ]] || false
    [[ "$output" != *"::error"* ]] || false
}

# spec: tests/guest_logs.bats -- Actions run 41250564922 failed a base build at "Error uploading
#       script: Process exited with status 1" with nothing to say why: packer printed no times,
#       its debug log (scp's stderr) was not written, and packer deleted the disk and the serial
#       console went with the job. A failed build now keeps them, under MVM_LOG_DIR/<template>.
@test "packer builds with a debug log and -on-error=abort, so a failure's timeline and disk survive it" {
    run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -q '^packer build -on-error=abort ' "$STUB_LOG" || { cat "$STUB_LOG"; false; }
    grep -qxF "packer-debug PACKER_LOG=1 PACKER_LOG_PATH=$MVM_DATA_DIR/build/packer-debug.log" "$STUB_LOG" \
        || { cat "$STUB_LOG"; false; }
}

@test "a failed build keeps packer's output and debug log and the serial console, under the log dir" {
    export MVM_LOG_DIR="$BATS_TEST_TMPDIR/logs"
    STUB_PACKER_FAIL=1 run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 1 ]
    grep -q 'the host check refused' "$MVM_LOG_DIR/mavericks/packer-build.log"
    grep -q 'Started Qemu' "$MVM_LOG_DIR/mavericks/packer-debug.log"
    grep -q 'serial from the stub' "$MVM_LOG_DIR/mavericks/serial-output-mavericks-install.log"
    [ -f "$MVM_LOG_DIR/mavericks/summary.txt" ]
    [[ "$output" == *"kept in $MVM_LOG_DIR/mavericks"* ]] || { echo "$output"; false; }
    run find "$MVM_LOG_DIR" -name '*.qcow2' -o -name '*.img' -o -name '*.box'
    [ -z "$output" ] || { echo "kept: $output"; false; }
}

@test "the layer's failed build keeps its logs under its own name" {
    export MVM_LOG_DIR="$BATS_TEST_TMPDIR/logs"
    mkdir -p "$BATS_TEST_TMPDIR/base"
    STUB_PACKER_FAIL=1 run build_layer "$BATS_TEST_TMPDIR/out" "$BATS_TEST_TMPDIR/base"
    [ "$status" -eq 1 ]
    grep -q 'the host check refused' "$MVM_LOG_DIR/mavericks-aquatransport/packer-build.log"
}

@test "a good build keeps no logs, and a failed one with no log dir fails as before" {
    export MVM_LOG_DIR="$BATS_TEST_TMPDIR/logs"
    run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ ! -e "$MVM_LOG_DIR" ]
    unset MVM_LOG_DIR
    STUB_PACKER_FAIL=1 run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 1 ]
    [[ "$output" == *"the host check refused"* ]] || false
}

# spec: what packer writes reaches a job artifact, so the image key and the job's token never
#       enter its environment
@test "packer build never sees the image key or the job's token" {
    MVM_IMAGE_KEY=AGE-SECRET-KEY-1BUILDTEST MVM_TOKEN=ghp_buildtoken run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    grep -qxF 'packer-secrets build none' "$STUB_LOG" || { cat "$STUB_LOG"; false; }
}

# spec: Actions run 41501371727 (PR #15) -- the layer build hung for 5 h 18 m, past every timeout packer
#       has of its own, with QEMU alive, until the job's 6 h limit cancelled the step and kept nothing.
#       A build has a wall-clock bound below the job's; at it, the build is read while it still runs
#       (guest-logs.sh: packer's logs, QMP, the live guest), then stopped, and fails.
@test "a build that outlives its bound is read while it runs, then stopped, and fails saying so" {
    export MVM_LOG_DIR="$BATS_TEST_TMPDIR/logs"
    STUB_PACKER_HANG="$BATS_TEST_TMPDIR/packer.pid" MVM_BUILD_TIMEOUT=2 run timeout 60 bash "$REPO/scripts/build.sh" mavericks "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 1 ] || { echo "status $status: $output"; false; }
    [[ "$output" == *"build.sh: building the guest (mavericks) with packer-plugin-macosx $PIN outlived its bound of 2 s; read it, then stopped it"* ]] \
        || { echo "$output"; false; }
    grep -q 'Uploading the stub' "$MVM_LOG_DIR/mavericks/packer-build.log"
    grep -q 'Started Qemu' "$MVM_LOG_DIR/mavericks/packer-debug.log"
    [ -f "$MVM_LOG_DIR/mavericks/summary.txt" ]
    run kill -0 "$(cat "$BATS_TEST_TMPDIR/packer.pid")"
    [ "$status" -ne 0 ] || { echo "packer still runs"; false; }
}

@test "a bound that is not a whole number of seconds is refused before anything runs" {
    MVM_BUILD_TIMEOUT=2h run build "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 2 ]
    [[ "$output" == *"MVM_BUILD_TIMEOUT"* ]] || { echo "$output"; false; }
    [ ! -s "$STUB_LOG" ] || { cat "$STUB_LOG"; false; }
}

# spec: the base and the layer are built in one job, under GitHub's 6 h job limit, with time to spare for
#       the boot and the run: 3 h and 2.5 h, each above its template's own timeouts summed
@test "the default bounds, 3 h for the base and 2.5 h for the layer, fit together in a 6 h job" {
    run grep -A1 -E '^  mavericks\)$' "$REPO/scripts/build.sh"
    [[ "$output" == *"bound=10800"* ]] || { echo "$output"; false; }
    run grep -A1 -E '^  mavericks-aquatransport\)$' "$REPO/scripts/build.sh"
    [[ "$output" == *"bound=9000"* ]] || { echo "$output"; false; }
    (( 10800 + 9000 <= 6 * 3600 - 30 * 60 ))
}
