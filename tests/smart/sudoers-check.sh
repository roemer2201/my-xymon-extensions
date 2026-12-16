#!/bin/sh
# Check the variants of extensions/smart/sudoers.example against one
# visudo, the way an admin would install them.
# 1. Build one file per variant (A: regular expressions, B: exact
#    arguments, C: bare command) with its rules uncommented.
# 2. Read the sudo version from "visudo -V".
# 3. Expect: classic sudo 1.9.10 or later accepts A, B and C; older
#    classic sudo (EL 8/9: 1.9.5p2) accepts B and C and rejects A, whose
#    "," separates commands there; any other visudo (sudo-rs) accepts B.
# Usage: sudoers-check.sh [VISUDO]   (default: visudo)
# Prints ok/FAIL lines; exits 1 if any expectation fails, 2 on misuse.
set -u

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

# "visudo version 1.9.5p2" -> kind and comparable version of classic sudo
version=$("$visudo" -V 2>/dev/null | awk '$1 ~ /^visudo([.]ws)?$/ && $2 == "version" { print $3; exit }')
if [ -n "$version" ]; then
    if printf '%s\n' "$version" | awk '{ split($1, v, "[.p]")
            exit !(v[1] > 1 || (v[1] == 1 && (v[2] > 9 || (v[2] == 9 && v[3] >= 10)))) }'; then
        expect_a=accept kind="classic sudo $version"
    else
        expect_a=reject kind="classic sudo $version"
    fi
    expect_c=accept
else
    # sudo-rs: neither regular expressions nor wildcards in arguments.
    expect_a=skip expect_c=skip kind="non-classic $visudo"
fi

fail=0
check() { # check NAME EXPECTATION FILE
    [ "$2" != skip ] || { echo "skip: $kind: variant $1 not checked"; return; }
    if "$visudo" -c -f "$3" >/dev/null 2>&1; then got=accept; else got=reject; fi
    if [ "$got" = "$2" ]; then
        echo "ok:   $kind: variant $1 is ${got}ed"
    else
        echo "FAIL: $kind: variant $1 is ${got}ed, expected ${2}ed"
        fail=1
    fi
}
check shipped accept "$example"
check A "$expect_a" "$tmp/A"
check B accept "$tmp/B"
check C "$expect_c" "$tmp/C"
exit "$fail"
