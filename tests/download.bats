#!/usr/bin/env bats
# platform: host-agnostic -- Linux action and test harness; GNU tools where documented.
# Exercise both bootstrap entry points: curl is external, everything after it is real.
setup() {
    REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    export MVM_ROOT="$REPO" MVM_SKIP_APT=1 MVM_TOOLS_DIR="$BATS_TEST_TMPDIR/tools"
    export SHIPYARD_FETCH_BACKOFF=0 DOWNLOAD_STATE="$BATS_TEST_TMPDIR/attempts"
    export DOWNLOAD_FAILURE=618 DOWNLOAD_FAILS=1
    export DOWNLOAD_BODY=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
    cat > "$BATS_TEST_TMPDIR/bin/curl" <<'CURL'
#!/bin/bash
out=; write=; url=; no_cache=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) out=$2; shift 2 ;;
        -w) write=$2; shift 2 ;;
        -H) [ "$2" != 'Cache-Control: no-cache' ] || no_cache=1; shift 2 ;;
        --connect-timeout|--max-time|--speed-limit|--speed-time|--retry) shift 2 ;;
        -*) shift ;;
        *) url=$1; shift ;;
    esac
done
n=$(cat "$DOWNLOAD_STATE" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$DOWNLOAD_STATE"
body=$DOWNLOAD_BODY; code=200; rc=0
if [ "$n" -le "$DOWNLOAD_FAILS" ] || [ "$no_cache" -ne 1 ]; then body=partial-failed-body; code=$DOWNLOAD_FAILURE; rc=22; fi
if [ -n "$out" ]; then printf '%s\n' "$body" > "$out"; else printf '%s\n' "$body"; fi
[ -z "$write" ] || printf '%s %s' "$code" "$url"
exit "$rc"
CURL
    chmod +x "$BATS_TEST_TMPDIR/bin/curl"
}

@test "recipe retries 618 without mixing failed bodies into recipe identity" {
    run bash "$REPO/scripts/key.sh" --recipe
    [ "$status" -eq 0 ]
    [ "${lines[-1]}" = "$DOWNLOAD_BODY" ]
    [ "$(cat "$DOWNLOAD_STATE")" = 2 ]
}

@test "recipe stops at five transient failures and produces no key" {
    export DOWNLOAD_FAILS=10
    run bash "$REPO/scripts/key.sh" --base
    [ "$status" -ne 0 ]
    [ "$(cat "$DOWNLOAD_STATE")" = 5 ]
    [[ "$output" != *"partial-failed-body"* ]] || false
}

@test "recipe never retries a permanent 404 or invalid recipe" {
    for failure in 404 0; do
        rm -f "$DOWNLOAD_STATE"
        export DOWNLOAD_FAILURE=$failure DOWNLOAD_FAILS=1
        [ "$failure" != 0 ] || export DOWNLOAD_FAILS=0 DOWNLOAD_BODY=invalid
        run bash "$REPO/scripts/key.sh" --base
        [ "$status" -ne 0 ]
        [ "$(cat "$DOWNLOAD_STATE")" = 1 ]
    done
}

@test "tools retry 618 then enforce the pinned checksum before extracting" {
    run bash "$REPO/scripts/install-tools.sh"
    [ "$status" -ne 0 ]
    [ "$(cat "$DOWNLOAD_STATE")" = 2 ]
    [[ "$output" == *"not the pinned"* ]] || false
    [ ! -e "$MVM_TOOLS_DIR/bin/age" ]
}

@test "tools leave no partial archive when transient retries exhaust" {
    export DOWNLOAD_FAILS=10
    run bash "$REPO/scripts/install-tools.sh"
    [ "$status" -ne 0 ]
    [ "$(cat "$DOWNLOAD_STATE")" = 5 ]
    [ ! -e "$MVM_TOOLS_DIR/age.tgz" ]
    [ "$(find "$MVM_TOOLS_DIR" -name '*.part.*' | wc -l)" -eq 0 ]
}

@test "base build retries 618 before validating the template release checksum" {
    export MVM_DATA_DIR="$BATS_TEST_TMPDIR/data" MVM_CACHE_DIR="$BATS_TEST_TMPDIR/cache"
    run bash "$REPO/scripts/build.sh" mavericks "$BATS_TEST_TMPDIR/box"
    [ "$status" -ne 0 ]
    [ "$(cat "$DOWNLOAD_STATE")" = 3 ]
    [[ "$output" == *"not in the release's SHA256SUMS"* ]] || false
}

@test "tools never retry a permanent 404 or extract its body" {
    export DOWNLOAD_FAILURE=404
    run bash "$REPO/scripts/install-tools.sh"
    [ "$status" -ne 0 ]
    [ "$(cat "$DOWNLOAD_STATE")" = 1 ]
    [ ! -e "$MVM_TOOLS_DIR/age.tgz" ]
    [ ! -e "$MVM_TOOLS_DIR/bin/age" ]
}
