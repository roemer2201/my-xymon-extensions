#!/bin/sh
# Drive nfsserver-sampler.sh through scripted samples. A fake sleep moves
# a fixture /proc forward one line of a scenario per pass:
#   "uptime_cs io_read io_write rpc_calls [reads writes [nov2]]", or "-"
#   for nfsd being absent. reads/writes go into proc2, proc3 and proc4ops
#   alike (proc2 left out with "nov2"), so the totals grow by three (two)
#   times their increments.
set -u
here=$(cd "$(dirname "$0")/../.." && pwd) || exit 1
tmp=$(mktemp -d) || exit 1
pid=
trap 'if [ -n "$pid" ]; then kill "$pid" 2>/dev/null; fi; rm -rf "$tmp"' EXIT
trap 'exit 1' INT TERM
sampler="$here/extensions/nfsserver/nfsserver-sampler.sh"
# The sleep binary itself: BusyBox's "command -v sleep" names its builtin.
FAKE_REALSLEEP=
oldifs=$IFS; IFS=:
for dir in $PATH; do
    if [ -z "$FAKE_REALSLEEP" ] && [ -x "$dir/sleep" ]; then FAKE_REALSLEEP=$dir/sleep; fi
done
IFS=$oldifs
[ -n "$FAKE_REALSLEEP" ] || { echo 'no sleep binary in PATH' >&2; exit 1; }
export FAKE_DIR="$tmp" FAKE_REALSLEEP FAKE_KERNEL=4.18.0-553.el8_10.x86_64
export MACHINE=nfstest XYMONTMP="$tmp" NFSSERVER_PROC="$tmp/proc"
export NFSSERVER_CFG="$tmp/monitor.cfg" NFSSERVER_SAMPLER_ANYPARENT=yes
# statfs sees the real /dev/shm: run as root, SAMPLER_DIR=auto would pick
# it. Only the tmpfs cases below point NFSSERVER_SHM at a stand-in.
export NFSSERVER_SHM="$tmp/no-shm"
# Not through PATH: BusyBox ash runs its sleep builtin.
export NFSSERVER_SAMPLER_SLEEP="$tmp/bin/sleep"
# Save on every 1 s sample unless a test says otherwise.
export NFSSERVER_SAMPLER_SAVE=1
: > "$NFSSERVER_CFG"
mkdir -p "$tmp/bin" "$tmp/proc/net/rpc" "$tmp/proc/sys/kernel/random" || exit 1
printf 'sampler-boot\n' > "$tmp/proc/sys/kernel/random/boot_id"
cat > "$tmp/bin/uname" <<'EOF'
#!/bin/sh
case "$1" in -r) printf '%s\n' "$FAKE_KERNEL" ;; -n) echo nfstest ;; *) echo Linux ;; esac
EOF
cat > "$tmp/bin/sleep" <<'EOF'
#!/bin/sh
# The probe for fractions of a second.
case "$1" in 0.01) exit "${FAKE_FRACTION_RC:-0}" ;; esac
pos=$(cat "$FAKE_DIR/pos") || exit 1
pos=$((pos + 1))
line=$(sed -n "${pos}p" "$FAKE_DIR/scenario")
# Scenario done: wait for real, so a running sampler does not spin.
[ -n "$line" ] || exec "$FAKE_REALSLEEP" 0.1
printf '%s\n' "$pos" > "$FAKE_DIR/pos"
if [ "$line" = - ]; then rm -f "$FAKE_DIR/proc/net/rpc/nfsd"; exit 0; fi
set -- $line
# nfsd FIELDS... - the file as the kernel prints it, with READ/WRITE at
# NFSv2 procedures 6/8, NFSv3 6/7 and NFSv4 operations 25/38.
nfsd() {
    printf 'rc 0 0 0\nfh 0 0 0 0 0\nio %s %s\nth 8 0\nrpc %s 0 0 0 0\n' "$2" "$3" "$4"
    awk -v r="${5:-0}" -v w="${6:-0}" -v v2="${7:-}" 'BEGIN {
        if (v2 != "nov2") {
            printf "proc2 18"; for (i = 0; i < 18; i++) printf " %s", (i == 6 ? r : i == 8 ? w : 0); print ""
        }
        printf "proc3 22"; for (i = 0; i < (v2 == "shortv3" ? 9 : 22); i++) printf " %s", (i == 6 ? r : i == 7 ? w : 0); print ""
        printf "proc4ops 76"; for (i = 0; i < 76; i++) printf " %s", (i == 25 ? r : i == 38 ? w : 0); print ""
    }'
}
printf '%d.%02d 1.00\n' $(($1 / 100)) $(($1 % 100)) > "$FAKE_DIR/proc/uptime"
# On the second sample the FIFO rendezvous advances uptime after the
# sampler has read its opening timestamp but before it gets the counters.
if [ "$pos" -eq 2 ] && [ -n "${FAKE_RPC_DELAY_CS:-}" ]; then
    rpc="$FAKE_DIR/proc/net/rpc/nfsd"
    rm -f "$rpc" && mkfifo "$rpc" || exit 1
    (
        exec 3>"$rpc" || exit 1
        late=$(($1 + FAKE_RPC_DELAY_CS))
        printf '%d.%02d 1.00\n' $((late / 100)) $((late % 100)) > "$FAKE_DIR/proc/uptime"
        nfsd "$@" >&3
    ) </dev/null >/dev/null 2>&1 &
    exit 0
fi
nfsd "$@" > "$FAKE_DIR/proc/net/rpc/nfsd"
EOF
chmod +x "$tmp/bin/uname" "$tmp/bin/sleep" || exit 1
PATH="$tmp/bin:$PATH"
state="$tmp/nfsserver-nfstest"

fail() { echo "FAIL: nfsserver sampler: $1" >&2; cat "$tmp/log" >&2; exit 1; }
scenario() { # scenario LINE... - the first line is the state at the start
    rm -rf "$state"
    rm -f "$tmp/proc/net/rpc/nfsd"
    printf '%s\n' "$@" > "$tmp/scenario"
    printf '0\n' > "$tmp/pos"
    FAKE_FRACTION_RC=0 "$tmp/bin/sleep" 1
}
run() { # run PASSES [VAR=VALUE...] - take PASSES samples, then stop
    passes=$1; shift
    # shellcheck disable=SC2086 # CI supplies "busybox sh".
    env "$@" NFSSERVER_SAMPLER_LIMIT="$passes" ${TESTSH:-sh} "$sampler" > "$tmp/log" 2>&1
}
field() { awk -v k="$1" '$1 == k {print $2}' "$state/sampler"; }
expect() { # expect KEY VALUE
    [ "$(field "$1")" = "$2" ] || fail "$1 is '$(field "$1")', expected '$2'"
}
logs() { grep -q "$1" "$tmp/log" || fail "log lacks: $1"; }

# Increments and a wrap of the read counter between two 1 s samples.
scenario '100000 1000 2000 10' '100100 2000001000 2000002000 20' \
    '100200 1000 3000 30' '100300 1000 3000 40'
run 4 || fail 'exit status'
expect epoch 100000; expect gen 0; expect time 100300
expect read 4294967296; expect write 4294968296; expect step 1; expect boot sampler-boot
# The format nfsserver.awk reads (pinned there with the same keys).
expect version 1
expect rops 0; expect wops 0

# READ/WRITE counts of the same snapshots: NFSv2, v3 and v4 added up,
# each counter wrapping on its own (3 x 396 and 3 x 30).
scenario '100000 0 0 1 4294967000 10' '100100 4096 8192 2 100 40'
run 2 || fail 'exit status'
expect rops 1188; expect wops 90
# Without NFSv2 (newer kernels): v3 and v4 only.
scenario '100000 0 0 1 10 10 nov2' '100100 1 1 2 20 30 nov2'
run 2 || fail 'exit status'
expect rops 20; expect wops 40
# A changed set starts a new operation window without dropping bytes.
scenario '100000 0 0 1 10 10' '100100 1234 5678 2 20 20 nov2'
run 2 || fail 'exit status'
expect epoch 100000; expect opstart 100100; expect rops 0; expect read 1234

# Truncated and unrecognized operation counters leave byte totals intact.
# The same operation totals must not be used across a missed sample,
# even when only the last snapshot is published.
scenario '100000 0 0 1 10 10' '100100 1024 2048 2 20 20 shortv3'
run 2 || fail 'truncated operation row'
expect read 1024; expect write 2048; expect rops ''
scenario '100000 0 0 1 10 10' '100100 1024 2048 2 4294967296 20' '100200 2048 4096 3 30 30'
run 3 NFSSERVER_SAMPLER_SAVE=2 || fail 'unexpected operation counter width'
expect read 2048; expect write 4096; expect opstart 100200; expect rops 0

# 1.5 s between two samples at 25 Gbit/s: one more wrap would have fitted.
scenario '100000 0 0 1' '100150 100 100 2'
run 2 || fail 'exit status'
expect gen 1; expect read 100

# A delay inside a sample can hide a wrap even when the opening
# timestamps are only a second apart.
scenario '100000 0 0 1' '100100 100 100 2'
run 2 FAKE_RPC_DELAY_CS=50 || fail 'exit status'
expect gen 1; expect time 100150

# Faster than SAMPLER_MAX_GBIT: the limit is too low to rule out a wrap.
scenario '100000 0 0 1' '100100 4000000000 0 2'
run 2 || fail 'exit status'
expect gen 1; logs 'traffic above SAMPLER_MAX_GBIT=25'

# Module reload: every counter back near 0, the RPC count far from 2^32.
scenario '100000 5000000 5000000 1000000' '100100 10 10 5'
run 2 || fail 'exit status'
expect epoch 100100; expect read 0; logs 'nfsd statistics were reset'

# The RPC call counter itself wraps: no reset.
scenario '100000 0 0 4294967000' '100100 10 20 100'
run 2 || fail 'exit status'
expect epoch 100000; expect read 10; expect write 20

# nfsd unloaded for a while: the totals are dropped, then start again.
scenario '100000 0 0 1' - '100200 50 50 3'
run 3 || fail 'exit status'
expect epoch 100200; expect read 0; logs 'totals dropped'

# A killed predecessor may leave state. A new owner must remove it
# even if its very first sample cannot read nfsd.
scenario -
mkdir -m 700 "$state" || exit 1
printf 'old state\n' > "$state/sampler"
run 1 || fail 'exit status after interrupted sampler'
[ ! -e "$state/sampler" ] || fail 'stale state survived sampler startup'

# Every SAMPLER_SAVE seconds, not on every sample.
scenario '100000 0 0 1' '100100 1 1 2' '100200 2 2 3'
run 3 NFSSERVER_SAMPLER_SAVE=2 || fail 'exit status'
expect time 100200; expect save 2
scenario '100000 0 0 1' '100100 1 1 2'
run 2 NFSSERVER_SAMPLER_SAVE=2 || fail 'exit status'
expect time 100000

# Half a second, and the fallback where sleep has no fractions.
scenario '100000 0 0 1' '100050 1 1 2'
run 2 NFSSERVER_SAMPLER_STEP=0.5 || fail 'exit status'
expect step 0.5; expect gen 0
scenario '100000 0 0 1'
run 1 FAKE_FRACTION_RC=1 NFSSERVER_SAMPLER_STEP=0.5 || fail 'exit status'
expect step 1; logs 'no fractions of a second'
scenario '100000 0 0 1'
if run 1 NFSSERVER_SAMPLER_STEP=2; then fail 'SAMPLER_STEP=2 accepted'; fi
logs 'SAMPLER_STEP must be 1 or 0.5'
if run 1 NFSSERVER_SAMPLER_MAX_GBIT=0; then fail 'SAMPLER_MAX_GBIT=0 accepted'; fi

# 64-bit kernel counters: nothing to sample, no state, no exit.
scenario '100000 0 0 1'
run 2 FAKE_KERNEL=5.14.0-503.el9.x86_64 || fail 'exit status'
logs 'nothing to sample'
[ ! -e "$state/sampler" ] || fail 'state written on a 64-bit kernel'

# Started by anything but xymonlaunch.
scenario '100000 0 0 1'
if run 1 NFSSERVER_SAMPLER_ANYPARENT=no; then fail 'ran without xymonlaunch'; fi
logs 'not started by xymonlaunch'

# A second sampler leaves the running one alone.
scenario '100000 0 0 1'
mkdir -m 700 "$state" || exit 1
(
    exec 8> "$state/sampler.lock" || exit 1
    flock -n 8 || exit 1
    run 1
) || fail 'exit status with the lock taken'
logs 'another sampler is running'

# Exercise auto selection with controlled UID and statfs values regardless
# of who runs the tests. Directory mode and owner checks are still real.
shm="$tmp/shm with spaces"
mkdir -m 1777 "$shm" && mkdir "$tmp/custom" || exit 1
REAL_UID=$(id -u) && REAL_STAT=$(command -v stat) || exit 1
export REAL_UID REAL_STAT
run_shm() { # run_shm PASSES UID FS_MAGIC
    run "$1" NFSSERVER_SHM="$shm" PATH="$here/tests/nfsserver/bin:$PATH" \
        FAKE_UID="$2" FAKE_SHM_MAGIC="$3"
}
scenario '100000 0 0 1' '100100 5 5 2'
run_shm 2 999 1021994 || fail 'exit status on tmpfs'
shm_state="$shm/nfsserver-nfstest"
[ -f "$shm_state/sampler" ] || fail 'no totals on tmpfs'
[ ! -e "$state/sampler" ] || fail 'totals on disk although tmpfs is there'
logs "totals in $shm_state\$"
scenario '100000 0 0 1'
run_shm 1 999 858458f6 || fail 'exit status on ramfs'
logs "totals in $shm_state\$"
rm -rf "$shm_state"
for magic in 58465342 ''; do
    scenario '100000 0 0 1'
    run_shm 1 999 "$magic" || fail 'exit status without memory filesystem'
    logs "totals in $state\$"
done
scenario '100000 0 0 1'
run_shm 1 1000 1021994 || fail 'exit status as UID 1000'
logs "totals in $state\$"
[ ! -e "$shm_state" ] || fail 'a non-system user used tmpfs'

# Shared writable directories need the sticky bit. Do not use an unsafe
# mount even if it is otherwise the correct filesystem and UID.
chmod 0777 "$shm" || exit 1
scenario '100000 0 0 1'
run_shm 1 999 1021994 || fail 'exit status on non-sticky shared tmpfs'
logs "totals in $state\$"

# An existing, non-private child of an eligible mount is refused.
chmod 1777 "$shm" && mkdir -m 755 "$shm_state" || exit 1
scenario '100000 0 0 1'
if run_shm 1 999 1021994; then fail 'used a non-private directory'; fi
logs "cannot use the private state directory $shm_state\$"
rm -rf "$shm_state"
# An explicit directory, and one that is not absolute.
scenario '100000 0 0 1'
run 1 NFSSERVER_SAMPLER_DIR="$tmp/custom/" || fail 'exit status with SAMPLER_DIR'
[ -e "$tmp/custom/nfsserver-nfstest/sampler" ] || fail 'SAMPLER_DIR not used'
scenario '100000 0 0 1'
if run 1 NFSSERVER_SAMPLER_DIR=relative; then fail 'relative SAMPLER_DIR accepted'; fi
logs 'SAMPLER_DIR must be auto or an absolute path'

# TERM: the totals are only valid while the sampler runs.
scenario '100000 0 0 1'
# shellcheck disable=SC2086 # CI supplies "busybox sh".
${TESTSH:-sh} "$sampler" > "$tmp/log" 2>&1 &
pid=$!
n=0
while [ ! -e "$state/sampler" ] && [ "$n" -lt 100 ]; do "$FAKE_REALSLEEP" 0.1; n=$((n + 1)); done
[ -e "$state/sampler" ] || fail 'no state while running'
kill -TERM "$pid"
wait "$pid"
[ ! -e "$state/sampler" ] || fail 'state left behind after TERM'
logs 'terminated - stopping'

# The parent (xymonlaunch) goes away: the sampler stops by itself.
scenario '100000 0 0 1'
# shellcheck disable=SC2016 # expanded by the inner shell
${TESTSH:-sh} -c '$1 "$2" > "$3" 2>&1 & "$4" 1' parent "${TESTSH:-sh}" "$sampler" \
    "$tmp/log" "$FAKE_REALSLEEP"
n=0
while ! grep -q 'stopping' "$tmp/log" && [ "$n" -lt 100 ]; do "$FAKE_REALSLEEP" 0.1; n=$((n + 1)); done
logs 'xymonlaunch is gone - stopping'
[ ! -e "$state/sampler" ] || fail 'state left behind without a parent'

echo 'ok: nfsserver sampler: wraps, ambiguity, resets, parent, lock and TERM'
