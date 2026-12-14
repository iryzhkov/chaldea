#!/bin/sh
# Model-check the TLA+ specifications under specs/ with TLC.
#
# Each model has an expected result: "pass", or the name of the invariant
# that must be violated (models of known-bad designs keep the checker honest:
# if one of them stops failing, the specification no longer captures the bug).
#
# Java 11 or newer on PATH is used when present. Otherwise a pinned Temurin
# JRE is downloaded, like tla2tools.jar, into CHALDEA_SPEC_CACHE (default
# $XDG_CACHE_HOME/chaldea-specs or ~/.cache/chaldea-specs). Downloads are
# verified against pinned SHA-256 digests.
set -eu

TLA_URL=https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar
TLA_SHA256=936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88
JRE_BASE=https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2

root=$(cd "$(dirname "$0")/.." && pwd)
cache=${CHALDEA_SPEC_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/chaldea-specs}
mkdir -p "$cache"

fetch() { # url sha256 destination
    if [ -f "$3" ] && echo "$2  $3" | sha256sum -c --status; then return 0; fi
    curl -fsSL --retry 3 -o "$3.part" "$1"
    echo "$2  $3.part" | sha256sum -c --status || { echo "checksum mismatch: $1" >&2; rm -f "$3.part"; exit 1; }
    mv "$3.part" "$3"
}

java_ok() {
    command -v java >/dev/null 2>&1 || return 1
    major=$(java -XshowSettings:properties -version 2>&1 | sed -n 's/^ *java.specification.version = \([0-9]*\).*/\1/p')
    [ -n "$major" ] && [ "$major" -ge 11 ]
}

if java_ok; then
    java=java
else
    case $(uname -m) in
        x86_64) jre=OpenJDK21U-jre_x64_linux_hotspot_21.0.13.1_2.tar.gz
                jre_sha=18f44fab9065217f3ba61d0eef8a7b5f3c3713aa7293001b0d4ac10ede3850f0 ;;
        aarch64) jre=OpenJDK21U-jre_aarch64_linux_hotspot_21.0.13.1_2.tar.gz
                 jre_sha=52bc58323d9266538a6361a3cf8365fc1186dd9510d7f33f623681c4aabb7e72 ;;
        *) echo "no pinned JRE for $(uname -m); install Java 11+" >&2; exit 1 ;;
    esac
    fetch "$JRE_BASE/$jre" "$jre_sha" "$cache/$jre"
    if [ ! -x "$cache/jre-$jre_sha/bin/java" ]; then
        rm -rf "$cache/jre-$jre_sha" && mkdir -p "$cache/jre-$jre_sha"
        tar -xzf "$cache/$jre" -C "$cache/jre-$jre_sha" --strip-components=1
    fi
    java=$cache/jre-$jre_sha/bin/java
fi
fetch "$TLA_URL" "$TLA_SHA256" "$cache/tla2tools.jar"

work=$(mktemp -d "${TMPDIR:-/tmp}/chaldea-specs.XXXXXX")
trap 'rm -rf "$work"' EXIT
failed=0

check() { # directory module config expected
    log=$work/$(basename "$1")-$3.log
    printf '%s %s (expect %s): ' "$1" "$3" "$4"
    (cd "$root/specs/$1" && "$java" -XX:+UseParallelGC -cp "$cache/tla2tools.jar" tlc2.TLC \
        -workers auto -metadir "$work/states-$3" -config "$3" "$2") >"$log" 2>&1 || true
    if [ "$4" = pass ]; then
        if grep -q 'Model checking completed. No error has been found.' "$log"; then
            sed -n 's/.* \([0-9,]*\) distinct states found.*/\1 distinct states, no error/p' "$log" | tail -n 1
            return
        fi
    elif grep -q "Invariant $4 is violated" "$log"; then
        echo "violated as expected"
        # SPEC_TRACES=1 prints the counterexample, which documents the bug.
        if [ "${SPEC_TRACES:-0}" = 1 ]; then sed -n '/is violated/,/^[0-9,]* states generated/p' "$log"; fi
        return
    fi
    echo FAILED
    tail -n 60 "$log"
    failed=1
}

check exec-dispatch MCExecDispatch Fixed.cfg pass
check exec-dispatch MCExecDispatch PreFix.cfg AtMostOnce
check exec-dispatch MCExecDispatch UnreliableMarker.cfg AtMostOnce

exit $failed
