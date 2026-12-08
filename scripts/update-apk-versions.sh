#!/bin/sh
# shellcheck shell=sh
# scripts/update-apk-versions.sh
# This script refreshes the package pins of the `apk add` steps in a Dockerfile.
#
# Versions come from Alpine's own package index (APKINDEX.tar.gz, the file apk
# reads), downloaded from the main and the community repository of the
# Dockerfile's Alpine branch, for every architecture that branch has on the
# mirror at the time of the run. Nothing lists the architectures: not this
# script, and it does not look at what the workflows build.
#
# A package with the same version on every architecture gets one plain pin:
#     nftables=1.1.7-r1 \
# A package whose version differs gets one pin for the architectures that
# differ and one for the rest, chosen at build time by Alpine's own name for
# the architecture being built:
#     nftables="$(case "$(apk --print-arch)" in riscv64) echo 1.1.6-r1 ;; *) echo 1.1.7-r1 ;; esac)" \
# So the Dockerfile always builds on every architecture, also while one of
# Alpine's builders is behind the others.
#
# A pin line is a line after `apk --no-cache --no-progress add` that holds one
# package in one of the two forms above. A package line in any other form
# (`name~version`, `name=${variable}`) is left alone.
#
# Security fixes for packages that come with the base image (busybox, OpenSSL,
# zlib, ...) are pinned in a section of their own inside a RUN step, so they
# cost no extra layer:
#     RUN echo "**** install security fix packages ****" && \
#         apk --no-cache --no-progress add \
#             busybox=1.38.0-r10 \
#             && \
#         echo "**** install mandatory packages ****" && \
# The section is everything between that first echo line and the next
# `echo "**** ..."` line. Its pins are kept current like any other. A new base
# image already contains the fixes: with --drop-security-fixes the section is
# emptied (the echo line stays) before the pins are refreshed. The workflow
# that raises the Alpine version calls the script that way; the script itself
# never changes the Alpine version, it works with the one in the Dockerfile.
#
# Usage: ./scripts/update-apk-versions.sh [--drop-security-fixes] <path/to/Dockerfile>
# If no path is provided, it defaults to "Dockerfile" in the current directory.
# Environment:
#   APK_MIRROR  Alpine mirror. Default: https://dl-cdn.alpinelinux.org/alpine
#   APK_ARCHES  Architectures to use instead of the mirror's list, space
#               separated. For tests and for mirrors without a directory listing.

set -eu

DROP_SECURITY_FIXES=0
DOCKERFILE=""
for arg in "$@"; do
    case "$arg" in
        --drop-security-fixes) DROP_SECURITY_FIXES=1 ;;
        -*) echo "Error: unknown option '$arg'"; exit 2 ;;
        *)  if [ -n "$DOCKERFILE" ]; then echo "Error: more than one Dockerfile given"; exit 2; fi
            DOCKERFILE="$arg" ;;
    esac
done
DOCKERFILE="${DOCKERFILE:-Dockerfile}"
APK_MIRROR="${APK_MIRROR:-https://dl-cdn.alpinelinux.org/alpine}"

if [ ! -f "$DOCKERFILE" ]; then
  echo "Error: Dockerfile not found at '$DOCKERFILE'"
  exit 1
fi

# --- 1. Extract Alpine Version from Dockerfile ---
# Either an ALPINE_VERSION ARG (the FROM lines then reference alpine:${ALPINE_VERSION})
# or, without one, the version written in the first `FROM alpine:<version>` line.
ALPINE_VERSION_FULL=$(grep -E '^ARG[[:space:]]+ALPINE_VERSION=' "$DOCKERFILE" | head -n1 | sed -E 's/.*ALPINE_VERSION=([^[:space:]]+).*/\1/')
if [ -z "$ALPINE_VERSION_FULL" ]; then
    ALPINE_VERSION_FULL=$(grep -E '^FROM[[:space:]]+alpine:[0-9]' "$DOCKERFILE" | head -n1 | sed -E 's/^FROM[[:space:]]+alpine:([^[:space:]]+).*/\1/')
fi
if [ -z "$ALPINE_VERSION_FULL" ]; then
  echo "Error: could not determine ALPINE_VERSION from '$DOCKERFILE'"
  exit 1
fi
ALPINE_BRANCH=$(echo "$ALPINE_VERSION_FULL" | cut -d. -f1,2)
echo "Using Alpine branch version: $ALPINE_BRANCH"

# --- 2. Architectures of that branch ---
if [ -z "${APK_ARCHES:-}" ]; then
    listing_url="${APK_MIRROR}/v${ALPINE_BRANCH}/main/"
    if ! listing=$(curl -fsS --retry 3 --max-time 60 "$listing_url"); then
        echo "Error: cannot read $listing_url"
        exit 1
    fi
    APK_ARCHES=$(echo "$listing" | grep -oE 'href="[a-z0-9_]+/"' | sed -E 's/^href="//; s/\/"$//' | sort -u | tr '\n' ' ')
    APK_ARCHES=${APK_ARCHES% }
    if [ -z "$APK_ARCHES" ]; then
        echo "Error: no architectures listed at $listing_url"
        exit 1
    fi
fi
echo "Architectures: $APK_ARCHES"
echo

# --- 3. Download the package indexes ---
# One table for all architectures, lines "<arch> <name> <version>", main before
# community. A missing index is an error: carrying on would write pins that
# ignore an architecture, or leave them as they are and report success.
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

: > "$WORK_DIR/versions"
for arch in $APK_ARCHES; do
    for repo in main community; do
        url="${APK_MIRROR}/v${ALPINE_BRANCH}/${repo}/${arch}/APKINDEX.tar.gz"
        if ! curl -fsS --retry 3 --max-time 120 -o "$WORK_DIR/index.tar.gz" "$url"; then
            echo "Error: cannot download $url"
            exit 1
        fi
        tar -xzOf "$WORK_DIR/index.tar.gz" APKINDEX \
            | awk -F: -v a="$arch" '$1 == "P" { p = substr($0, 3) } $1 == "V" { print a, p, substr($0, 3) }' >> "$WORK_DIR/versions"
    done
    echo "Index for $arch: $(grep -c "^$arch " "$WORK_DIR/versions") packages"
done
echo

# --- 4. Empty the security fix sections (only with --drop-security-fixes) ---
# Prints the Dockerfile without the lines between the "install security fix
# packages" echo and the next `echo "**** ..."` line, and one line per removed
# pin, "<pkg> TAB <pin>", to $WORK_DIR/removed. A section that runs to the end
# of its RUN step takes the echo line's trailing `&& \` with it.
: > "$WORK_DIR/removed"
if [ "$DROP_SECURITY_FIXES" = 1 ]; then
    awk -v removed="$WORK_DIR/removed" '
    {
        if (insec) {
            if ($0 ~ /echo "\*\*\*\* /) { insec = 0; print held; held = ""; print; next }
            line = $0
            if (match(line, /^[ \t]+[a-z0-9][a-z0-9+._-]*[=~]/)) {
                sub(/^[ \t]+/, "", line); sub(/[ \t]*(&&)?[ \t]*\\?[ \t]*$/, "", line)
                pkg = line; sub(/[=~].*$/, "", pkg)
                print pkg "\t" line >> removed
            }
            if ($0 !~ /\\[ \t]*$/) {
                sub(/[ \t]*&&[ \t]*\\[ \t]*$/, "", held); print held; held = ""; insec = 0
            }
            next
        }
        if ($0 ~ /echo "\*\*\*\* install security fix packages \*\*\*\*"/ && $0 ~ /\\[ \t]*$/) { insec = 1; held = $0; next }
        print
    }
    END { if (held != "") print held }' "$DOCKERFILE" > "$WORK_DIR/Dockerfile.in"
else
    cat "$DOCKERFILE" > "$WORK_DIR/Dockerfile.in"
fi

# --- 5. Rewrite the pin lines ---
# awk reads the version table, then the Dockerfile. It prints the new
# Dockerfile and writes one report line per package to $WORK_DIR/report:
#   "U <pkg> TAB <old> TAB <new>"  updated      "S <pkg> TAB <why>"  skipped
#   "K <pkg> TAB <pins>"           up to date
#   "W <pkg> TAB <architectures>"  also: the package is missing on these architectures
awk -v arches="$APK_ARCHES" -v report="$WORK_DIR/report" '
function describe(val,    s) {
    # A plain version as it is; a case expression as "riscv64: 1 ; rest: 2".
    if (val !~ /^"/) return val
    s = val
    sub(/^"\$\(case "\$\(apk --print-arch\)" in /, "", s)
    sub(/ ;; esac\)"$/, "", s)
    gsub(/\) echo /, ": ", s)
    gsub(/ ;; /, ", ", s)
    sub(/\*: /, "rest: ", s)
    return s
}
function pins_for(pkg,    i, a, v, have, nv, vers, cnt, rest, groups, order, ng, out) {
    # The value to pin pkg to, or "" when no architecture has the package.
    have = 0; nv = 0; missing = ""
    for (i = 1; i <= na; i++) {
        a = arch[i]
        if (!((a, pkg) in ver)) { missing = missing (missing == "" ? "" : " ") a; continue }
        v = ver[a, pkg]; have++
        if (!(v in cnt)) { cnt[v] = 0; vers[++nv] = v }
        cnt[v]++
    }
    if (have == 0) return ""
    if (nv == 1) return vers[1]
    # The rest pin is the version most architectures have (the higher string on a tie).
    rest = vers[1]
    for (i = 2; i <= nv; i++)
        if (cnt[vers[i]] > cnt[rest] || (cnt[vers[i]] == cnt[rest] && vers[i] > rest)) rest = vers[i]
    ng = 0
    for (i = 1; i <= na; i++) {
        a = arch[i]
        if (!((a, pkg) in ver)) continue
        v = ver[a, pkg]
        if (v == rest) continue
        if (!(v in groups)) { groups[v] = a; order[++ng] = v } else groups[v] = groups[v] "|" a
    }
    out = "\"$(case \"$(apk --print-arch)\" in "
    for (i = 1; i <= ng; i++) out = out groups[order[i]] ") echo " order[i] " ;; "
    return out "*) echo " rest " ;; esac)\""
}
BEGIN { na = split(arches, arch, " "); printf "" > report }
FNR == NR { if (!(($1, $2) in ver)) ver[$1, $2] = $3; next }
{
    line = $0
    if (inlist && match(line, /^[ \t]+[a-z0-9][a-z0-9+._-]*[=~]/)) {
        match(line, /^[ \t]+/); indent = substr(line, 1, RLENGTH); body = substr(line, RLENGTH + 1)
        match(body, /^[a-z0-9][a-z0-9+._-]*/); pkg = substr(body, 1, RLENGTH)
        op = substr(body, RLENGTH + 1, 1); val = substr(body, RLENGTH + 2)
        tail = ""
        if (val ~ /[ \t]*\\[ \t]*$/) { tail = " \\"; sub(/[ \t]*\\[ \t]*$/, "", val) }
        sub(/[ \t]+$/, "", val)
        if (op == "~") {
            print "S " pkg "\tno exact pin (" pkg "~" val ")" >> report
        } else if (val ~ /^[0-9][A-Za-z0-9._]*-r[0-9]+$/ || val ~ /^"\$\(case "\$\(apk --print-arch\)" in .* esac\)"$/) {
            new = pins_for(pkg)
            # The pin is still written from the architectures that have the package, but an image
            # for one that does not cannot be built: say so instead of leaving it to the build.
            if (new != "" && missing != "") print "W " pkg "\t" missing >> report
            if (new == "") {
                print "S " pkg "\tno architecture has this package" >> report
            } else if (new != val) {
                print "U " pkg "\t" describe(val) "\t" describe(new) >> report
                line = indent pkg "=" new tail
            } else {
                print "K " pkg "\t" describe(val) >> report
            }
        } else {
            print "S " pkg "\tnot an exact pin (" pkg "=" val ")" >> report
        }
    } else if (inlist) {
        inlist = 0
    }
    if (line ~ /apk --no-cache --no-progress add/) inlist = 1
    print line
}' "$WORK_DIR/versions" "$WORK_DIR/Dockerfile.in" > "$WORK_DIR/Dockerfile"

# --- 6. Report and count ---
UPDATED_PACKAGES=""
TOTAL_PACKAGES=0
UPDATED_COUNT=0
MISSING_PACKAGES=""
TAB=$(printf '\t')

REMOVED_FIXES=""
REMOVED_COUNT=0
while IFS= read -r entry; do
    echo "Removing security fix '${entry#*"$TAB"}': the new base image contains it"
    REMOVED_COUNT=$((REMOVED_COUNT + 1))
    REMOVED_FIXES="${REMOVED_FIXES:+$REMOVED_FIXES
}- ${entry#*"$TAB"}"
done < "$WORK_DIR/removed"

while IFS= read -r entry; do
    kind=${entry%% *}
    rest=${entry#* }
    pkg=${rest%%"$TAB"*}
    info=${rest#*"$TAB"}
    if [ "$kind" = W ]; then
        echo "Warning: '$pkg' is not in the package index of: $info. An image for that architecture cannot be built until it is."
        [ -z "${GITHUB_ACTIONS:-}" ] || echo "::warning::APK package '$pkg' is missing on: $info - the image cannot be built for that architecture"
        MISSING_PACKAGES="${MISSING_PACKAGES:+$MISSING_PACKAGES
}- $pkg (missing on: $info)"
        continue
    fi
    TOTAL_PACKAGES=$((TOTAL_PACKAGES + 1))
    case "$kind" in
        K)  echo "'$pkg' is up-to-date ($info)." ;;
        S)  echo "Skipping '$pkg': $info." ;;
        U)  old=${info%%"$TAB"*}
            new=${info#*"$TAB"}
            echo "Updating '$pkg' from $old to $new"
            UPDATED_COUNT=$((UPDATED_COUNT + 1))
            if [ -z "$UPDATED_PACKAGES" ]; then
                UPDATED_PACKAGES="- $pkg ($old → $new)"
            else
                UPDATED_PACKAGES="$UPDATED_PACKAGES
- $pkg ($old → $new)"
            fi ;;
    esac
done < "$WORK_DIR/report"
echo

if [ "$TOTAL_PACKAGES" -eq 0 ]; then
    echo "Error: no pinned packages found in '$DOCKERFILE'"
    exit 1
fi

# --- 7. Write the Dockerfile ---
if ! cmp -s "$WORK_DIR/Dockerfile" "$DOCKERFILE"; then
    cat "$WORK_DIR/Dockerfile" > "$DOCKERFILE"
fi

# --- 8. Output summary ---
echo "=== UPDATE SUMMARY ==="
echo "Total packages checked: $TOTAL_PACKAGES"
echo "Packages updated: $UPDATED_COUNT"
if [ "$DROP_SECURITY_FIXES" = 1 ]; then
    echo "Security fixes removed: $REMOVED_COUNT"
    [ "$REMOVED_COUNT" -eq 0 ] || echo "$REMOVED_FIXES"
fi

if [ $UPDATED_COUNT -gt 0 ]; then
    echo "Updated packages:"
    echo "$UPDATED_PACKAGES"
    echo "✅ SUCCESS: $UPDATED_COUNT package(s) were updated."
    UPDATE_EXIT_CODE=0
else
    echo "No packages were updated."
    echo "✅ All packages are up-to-date."
    UPDATE_EXIT_CODE=0
fi

if [ -n "$MISSING_PACKAGES" ]; then
    echo "Packages missing on an architecture:"
    echo "$MISSING_PACKAGES"
fi

# Set GitHub Actions environment variables and outputs (only if running in GitHub Actions)
if [ -n "${GITHUB_ENV:-}" ]; then
    {
        echo "TOTAL_PACKAGES=$TOTAL_PACKAGES"
        echo "UPDATED_COUNT=$UPDATED_COUNT"
        
        if [ $UPDATED_COUNT -gt 0 ]; then
            echo "PACKAGES_UPDATED<<EOF"
            echo "$UPDATED_PACKAGES"
            echo "EOF"
            echo "HAS_UPDATES=true"
        else
            echo "PACKAGES_UPDATED=No packages needed updates"
            echo "HAS_UPDATES=false"
        fi
    } >> "$GITHUB_ENV"
fi

if [ -n "${GITHUB_OUTPUT:-}" ]; then
    {
        echo "total_packages=$TOTAL_PACKAGES"
        echo "updated_count=$UPDATED_COUNT"
        echo "security_fixes_removed_count=$REMOVED_COUNT"
        echo "security_fixes_removed<<EOF"
        echo "${REMOVED_FIXES:-None}"
        echo "EOF"
        echo "packages_missing<<EOF"
        echo "${MISSING_PACKAGES:-None}"
        echo "EOF"
        
        if [ $UPDATED_COUNT -gt 0 ]; then
            echo "packages_updated<<EOF"
            echo "$UPDATED_PACKAGES"
            echo "EOF"
            echo "has_updates=true"
        else
            echo "packages_updated=No packages needed updates"
            echo "has_updates=false"
        fi
    } >> "$GITHUB_OUTPUT"
fi

# Exit with appropriate code
exit $UPDATE_EXIT_CODE

