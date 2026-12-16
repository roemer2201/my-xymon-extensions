#!/bin/sh
# Check the variants of extensions/smart/sudoers.example against one
# visudo, the way an admin would install them.
# 1. Build one file per variant (A: regular expressions, B: exact
#    arguments, C: bare command) with its rules uncommented.
# 2. Read the sudo version from "visudo -V".
# 3. Expect: classic sudo 1.9.10 or later accepts A, B and C; older
#    classic sudo (EL 8: 1.9.5p2) accepts B and C and rejects A, whose
#    "," separates commands there; any other visudo (sudo-rs) accepts B.
# Usage: sudoers-check.sh [VISUDO]   (default: visudo)
# Prints ok/FAIL lines; exits 1 if any expectation fails, 2 on misuse.
set -u
export LC_ALL=C

if [ "$#" -gt 1 ]; then
    printf 'Usage: %s [VISUDO]\n' "$0" >&2
    exit 2
fi
case "${1:-}" in
    -h|--help)
        sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'
        exit 0 ;;
esac

visudo=${1:-visudo}
here=$(cd "$(dirname "$0")/../.." && pwd) || exit 2
example="$here/extensions/smart/sudoers.example"
command -v "$visudo" >/dev/null 2>&1 || { echo "FAIL: $visudo not found" >&2; exit 2; }
[ -r "$example" ] || { echo "FAIL: $example not readable" >&2; exit 2; }

tmp=$(mktemp -d) || exit 2
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' INT TERM

# variant FIRST NEXT FILE - the rules between two section headers.
variant() {
    sed -n "/^# --- Variant $1:/,/^# --- Variant $2:/s/^#xymon /xymon /p" "$example" > "$3"
    [ -s "$3" ]
}
if ! variant A B "$tmp/A" || ! variant B C "$tmp/B"; then
    echo "FAIL: variants A/B not found" >&2; exit 2
fi
sed -n '/^# --- Variant C:/,$s/^#xymon /xymon /p' "$example" > "$tmp/C"
[ -s "$tmp/C" ] || { echo "FAIL: variant C not found" >&2; exit 2; }

# Modern sudo-rs identifies itself; older releases printed
# "visudo version 0.x". Fail closed on an unknown version banner.
banner=$("$visudo" -V 2>&1) ||
    { printf 'FAIL: %s -V: %s\n' "$visudo" "$banner" >&2; exit 2; }
parser=$(printf '%s\n' "$banner" | awk '
    NR == 1 && $1 ~ /^visudo([.]ws)?$/ && $2 == "version" &&
        $3 ~ /^[0-9]+[.][0-9]+([.][0-9]+)?(p[0-9]+)?$/ {
        split($3,v,/[.p]/)
        if (v[1] == 0) print "rs"
        else if (v[1] > 1 || v[2] > 9 || (v[2] == 9 && v[3] >= 10)) print "modern"
        else print "classic"
    }
    NR == 1 && $1 == "visudo-rs" && $2 ~ /^[0-9]+[.][0-9]+[.][0-9]+$/ { print "rs" }')
case "$parser" in
    modern) expect_a=accept expect_c=accept ;;
    classic) expect_a=reject expect_c=accept ;;
    rs) expect_a=skip expect_c=skip ;;
    *) printf 'FAIL: unrecognized version of %s: %s\n' "$visudo" "$banner" >&2; exit 2 ;;
esac
kind=$(printf '%s\n' "$banner" | head -n 1)

fail=0
check() { # check NAME EXPECTATION FILE
    [ "$2" != skip ] || { echo "skip: $kind: variant $1 not checked"; return; }
    if output=$("$visudo" -c -f "$3" 2>&1); then got=accept; else got=reject; fi
    if [ "$got" = "$2" ]; then
        echo "ok:   $kind: variant $1 is ${got}ed"
    else
        echo "FAIL: $kind: variant $1 is ${got}ed, expected ${2}ed"
        [ -z "$output" ] || printf '%s\n' "$output" >&2
        fail=1
    fi
}
check shipped accept "$example"
check A "$expect_a" "$tmp/A"
check B accept "$tmp/B"
check C "$expect_c" "$tmp/C"
exit "$fail"
