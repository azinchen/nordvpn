#!/bin/sh
# Tests for update-apk-versions.sh. Builds a small Alpine mirror in a temporary
# directory, serves it on localhost and runs the updater against fixture
# Dockerfiles. Needs python3, curl and tar. Usage: sh scripts/test-update-apk-versions.sh
# shellcheck disable=SC1003,SC2015,SC2016
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
UPDATER="$HERE/update-apk-versions.sh"
T=$(mktemp -d)
SERVER_PID=""
cleanup() { [ -z "$SERVER_PID" ] || kill "$SERVER_PID" 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT

FAILED=0
ok()   { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; FAILED=$((FAILED + 1)); }
# has <file> <fixed string> <test name>
has()  { if grep -qF -- "$2" "$1"; then ok "$3"; else fail "$3 (no line '$2')"; sed 's/^/       | /' "$1"; fi; }

# index <repo> <arch> <name=version>...
index() {
    _d="$T/mirror/v9.9/$1/$2"; mkdir -p "$_d"
    _repo=$1; shift 2
    : > "$T/APKINDEX"
    for _p in "$@"; do printf 'C:Q1x\nP:%s\nV:%s\nA:any\n\n' "${_p%%=*}" "${_p#*=}" >> "$T/APKINDEX"; done
    tar -czf "$_d/APKINDEX.tar.gz" -C "$T" APKINDEX
}
for a in x86_64 aarch64 armv7; do
    index main "$a" same=2.0-r0 uptodate=1.0-r0 fuzzy=3.0-r0 var=1.0-r0 "merge=5.0-r0"
    index community "$a" comm=0.2-r1
done
# one architecture lags behind for "lag"; "split" has three versions; "partial" is missing on armv7
index main x86_64  same=2.0-r0 uptodate=1.0-r0 fuzzy=3.0-r0 var=1.0-r0 merge=5.0-r0 lag=1.1.7-r1 split=3-r0 partial=1.0-r1
index main aarch64 same=2.0-r0 uptodate=1.0-r0 fuzzy=3.0-r0 var=1.0-r0 merge=5.0-r0 lag=1.1.7-r1 split=2-r0 partial=1.0-r1
index main armv7   same=2.0-r0 uptodate=1.0-r0 fuzzy=3.0-r0 var=1.0-r0 merge=5.0-r0 lag=1.1.6-r1 split=1-r0

PORT=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$T/mirror" >/dev/null 2>&1 &
SERVER_PID=$!
i=0; until curl -fs -o /dev/null "http://127.0.0.1:$PORT/v9.9/main/" || [ "$i" -ge 50 ]; do i=$((i + 1)); sleep 0.1; done
export APK_MIRROR="http://127.0.0.1:$PORT"
unset APK_ARCHES GITHUB_ENV GITHUB_OUTPUT

dockerfile() {
    cat > "$T/Dockerfile" <<'D'
ARG ALPINE_VERSION=9.9.1
FROM alpine:${ALPINE_VERSION}
ARG VAR_VERSION=1.0-r0
RUN apk --no-cache --no-progress add \
        same=1.0-r0 \
        uptodate=1.0-r0 \
        comm=0.1-r0 \
        lag=1.1.6-r0 \
        split=1-r0 \
        partial=1.0-r0 \
        merge="$(case "$(apk --print-arch)" in armv7) echo 4.0-r0 ;; *) echo 5.0-r0 ;; esac)" \
        fuzzy~3 \
        var=${VAR_VERSION} \
        gone=1.0-r0 \
        last=0.1-r0 \
    && echo done
RUN apk --no-cache --no-progress add \
        chained=1.0-r0 && \
    echo done
RUN echo untouched=1.0-r0
D
}

# --- 1. a normal run: architectures from the mirror's listing ---
dockerfile
index main x86_64  same=2.0-r0 uptodate=1.0-r0 fuzzy=3.0-r0 var=1.0-r0 merge=5.0-r0 lag=1.1.7-r1 split=3-r0 partial=1.0-r1 last=0.2-r0
out=$(sh "$UPDATER" "$T/Dockerfile" 2>&1); rc=$?
[ "$rc" = 0 ] && ok "a run with updates exits 0" || { fail "a run with updates exits 0 (rc=$rc)"; echo "$out" | tail -15; }
case "$out" in *"Architectures: aarch64 armv7 x86_64"*) ok "architectures are read from the mirror's listing" ;; *) fail "architectures are read from the mirror's listing"; echo "$out" | head -5 ;; esac
has "$T/Dockerfile" '        same=2.0-r0 \' "one pin when every architecture agrees"
has "$T/Dockerfile" '        uptodate=1.0-r0 \' "a current pin is left as it is"
has "$T/Dockerfile" '        comm=0.2-r1 \' "a package from community is found"
has "$T/Dockerfile" '        lag="$(case "$(apk --print-arch)" in armv7) echo 1.1.6-r1 ;; *) echo 1.1.7-r1 ;; esac)" \' "a lagging architecture gets its own pin, the rest the common one"
has "$T/Dockerfile" '        split="$(case "$(apk --print-arch)" in aarch64) echo 2-r0 ;; armv7) echo 1-r0 ;; *) echo 3-r0 ;; esac)" \' "three versions: the highest is the rest pin on a tie"
has "$T/Dockerfile" '        partial=1.0-r1 \' "a package missing on one architecture is pinned from the others"
case "$out" in *"Warning: 'partial' is not in the package index of: armv7."*) ok "a package missing on one architecture is reported" ;; *) fail "a package missing on one architecture is reported" ;; esac
case "$out" in *"Warning: 'same'"*|*"Warning: 'lag'"*) fail "no warning for a package every architecture has" ;; *) ok "no warning for a package every architecture has" ;; esac
has "$T/Dockerfile" '        merge=5.0-r0 \' "a per-architecture pin collapses to one when they agree again"
has "$T/Dockerfile" '        fuzzy~3 \' "a fuzzy pin is not touched"
has "$T/Dockerfile" '        var=${VAR_VERSION} \' "a pin through a variable is not touched"
has "$T/Dockerfile" '        gone=1.0-r0 \' "a package no architecture has is not touched"
has "$T/Dockerfile" '        last=0.2-r0 \' "the last line of the list is updated"
has "$T/Dockerfile" '        chained=1.0-r0 && \' "a pin followed by a command on the same line is not touched"
has "$T/Dockerfile" 'RUN echo untouched=1.0-r0' "lines outside the apk list are not touched"
for msg in "Skipping 'fuzzy'" "Skipping 'var'" "Skipping 'gone'" "Skipping 'chained'" "Total packages checked: 12" "Packages updated: 7"; do
    case "$out" in *"$msg"*) ok "the report says: $msg" ;; *) fail "the report says: $msg"; echo "$out" | tail -25 ;; esac
done

# --- 2. a second run changes nothing ---
cp "$T/Dockerfile" "$T/before"
: > "$T/gh_output"
out=$(GITHUB_OUTPUT="$T/gh_output" GITHUB_ENV="$T/gh_env" sh "$UPDATER" "$T/Dockerfile" 2>&1); rc=$?
[ "$rc" = 0 ] && cmp -s "$T/Dockerfile" "$T/before" && ok "a second run changes nothing" || { fail "a second run changes nothing (rc=$rc)"; diff "$T/before" "$T/Dockerfile"; }
has "$T/gh_output" 'has_updates=false' "the workflow output says there is nothing to update"

# --- 3. APK_ARCHES limits the architectures ---
dockerfile
out=$(APK_ARCHES="x86_64 aarch64" sh "$UPDATER" "$T/Dockerfile" 2>&1)
has "$T/Dockerfile" '        lag=1.1.7-r1 \' "APK_ARCHES limits the architectures that are compared"

# --- 4. a missing index stops the run and leaves the Dockerfile alone ---
dockerfile; cp "$T/Dockerfile" "$T/before"
out=$(APK_ARCHES="x86_64 riscv64" sh "$UPDATER" "$T/Dockerfile" 2>&1); rc=$?
[ "$rc" != 0 ] && cmp -s "$T/Dockerfile" "$T/before" && ok "a missing index fails the run and changes nothing" || fail "a missing index fails the run and changes nothing (rc=$rc)"

# --- 5. the Alpine version may come from the FROM line ---
printf 'FROM alpine:9.9.3\nRUN apk --no-cache --no-progress add \\\n    same=1.0-r0\n' > "$T/Dockerfile"
out=$(sh "$UPDATER" "$T/Dockerfile" 2>&1)
has "$T/Dockerfile" '    same=2.0-r0' "the Alpine version is taken from FROM when there is no ARG"

# --- 6. a Dockerfile without pins is an error ---
printf 'FROM alpine:9.9.3\nRUN echo hello\n' > "$T/Dockerfile"
out=$(sh "$UPDATER" "$T/Dockerfile" 2>&1); rc=$?
[ "$rc" != 0 ] && ok "a Dockerfile without pinned packages is an error" || fail "a Dockerfile without pinned packages is an error"

# --- 7. security fix sections: kept current, emptied only with --drop-security-fixes ---
secfile() {
    cat > "$T/Dockerfile" <<'D'
ARG ALPINE_VERSION=9.9.1
FROM alpine:${ALPINE_VERSION} AS build
RUN echo "**** install security fix packages ****" && \
    apk --no-cache --no-progress add \
        same=1.0-r0
FROM alpine:${ALPINE_VERSION}
RUN echo "**** install security fix packages ****" && \
    apk --no-cache --no-progress add \
        same=1.0-r0 \
        lag="$(case "$(apk --print-arch)" in armv7) echo 1.1.6-r1 ;; *) echo 1.1.7-r1 ;; esac)" \
        && \
    echo "**** install mandatory packages ****" && \
    apk --no-cache --no-progress add \
        comm=0.1-r0 \
        && \
    echo "**** cleanup ****"
D
}
secfile
out=$(sh "$UPDATER" "$T/Dockerfile" 2>&1); rc=$?
[ "$rc" = 0 ] && ok "a run without the option exits 0" || { fail "a run without the option exits 0 (rc=$rc)"; echo "$out" | tail -15; }
has "$T/Dockerfile" '        same=2.0-r0 \' "a pin in the security fix section is kept current"
has "$T/Dockerfile" '        same=2.0-r0' "a security fix section at the end of a RUN step is kept current"
[ "$(grep -c 'apk --no-cache --no-progress add' "$T/Dockerfile")" = 3 ] && ok "without the option no section is removed" || fail "without the option no section is removed"

secfile
: > "$T/gh_output"
out=$(GITHUB_OUTPUT="$T/gh_output" GITHUB_ENV="$T/gh_env" sh "$UPDATER" --drop-security-fixes "$T/Dockerfile" 2>&1); rc=$?
[ "$rc" = 0 ] && ok "a run with --drop-security-fixes exits 0" || { fail "a run with --drop-security-fixes exits 0 (rc=$rc)"; echo "$out" | tail -15; }
cat > "$T/expected" <<'D'
ARG ALPINE_VERSION=9.9.1
FROM alpine:${ALPINE_VERSION} AS build
RUN echo "**** install security fix packages ****"
FROM alpine:${ALPINE_VERSION}
RUN echo "**** install security fix packages ****" && \
    echo "**** install mandatory packages ****" && \
    apk --no-cache --no-progress add \
        comm=0.2-r1 \
        && \
    echo "**** cleanup ****"
D
cmp -s "$T/Dockerfile" "$T/expected" && ok "the sections are emptied, the echo lines stay, the other pins are refreshed" || { fail "the sections are emptied, the echo lines stay, the other pins are refreshed"; diff "$T/expected" "$T/Dockerfile"; }
for msg in "Removing security fix 'same=1.0-r0'" "Removing security fix 'lag=" "Security fixes removed: 3" "Total packages checked: 1"; do
    case "$out" in *"$msg"*) ok "the report says: $msg" ;; *) fail "the report says: $msg"; echo "$out" | tail -25 ;; esac
done
has "$T/gh_output" 'security_fixes_removed_count=3' "the workflow output counts the removed security fixes"

# --- 8. --drop-security-fixes with an empty section, and with none, changes nothing else ---
cp "$T/Dockerfile" "$T/before"
out=$(sh "$UPDATER" --drop-security-fixes "$T/Dockerfile" 2>&1); rc=$?
[ "$rc" = 0 ] && cmp -s "$T/Dockerfile" "$T/before" && ok "an empty security fix section is left as it is" || { fail "an empty security fix section is left as it is (rc=$rc)"; diff "$T/before" "$T/Dockerfile"; }
dockerfile; sh "$UPDATER" "$T/Dockerfile" >/dev/null 2>&1; cp "$T/Dockerfile" "$T/before"
out=$(sh "$UPDATER" --drop-security-fixes "$T/Dockerfile" 2>&1); rc=$?
[ "$rc" = 0 ] && cmp -s "$T/Dockerfile" "$T/before" && ok "a Dockerfile without the section is left as it is" || { fail "a Dockerfile without the section is left as it is (rc=$rc)"; diff "$T/before" "$T/Dockerfile"; }

# --- 9. options ---
out=$(sh "$UPDATER" --nonsense "$T/Dockerfile" 2>&1); rc=$?
[ "$rc" = 2 ] && cmp -s "$T/Dockerfile" "$T/before" && ok "an unknown option is refused" || fail "an unknown option is refused (rc=$rc)"

echo
if [ "$FAILED" -gt 0 ]; then echo "$FAILED test(s) failed"; exit 1; fi
echo "all tests passed"
