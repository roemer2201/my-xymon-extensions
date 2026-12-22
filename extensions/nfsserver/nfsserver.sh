#!/bin/sh
# Monitor a local Linux kernel NFS server without root privileges.
# 1. Snapshot readable kernel and export data. 2. Compare with requirements.
# 3. Send the status and rate graphs, then publish the new counter baseline.
# On kernels with 32-bit byte counters (before 5.12) the byte rates come
# from the totals of nfsserver-sampler.sh, if that task runs.
# Usage: nfsserver.sh [--help]
# Version: 1.2.2 (2026-12-22)
set -u
export LC_ALL=C

case "$#:${1:-}" in
    0:) ;;
    1:-h|1:--help)
        cat <<'HELP'
Usage: nfsserver.sh [--help]
Read Linux nfsd statistics and send a status and native trends to Xymon.
NFSSERVER_CFG selects the shell config in etc/my-xymon-extensions.
NFSSERVER_REQUIRED_EXPORTS, NFSSERVER_REQUIRED_LISTENERS,
NFSSERVER_CHECK_CONFIGURED and NFSSERVER_GLOBAL_BYTES override its settings.
NFSSERVER_PROC, NFSSERVER_ETC and NFSSERVER_ETAB override the input paths.
GLOBAL_BYTES=auto uses the 64-bit kernel counters (Linux 5.12+) or, before
that, the totals of the nfsserver-sampler task when it runs, found through
SAMPLER_DIR (NFSSERVER_SAMPLER_DIR).
Example: NFSSERVER_REQUIRED_EXPORTS=/home nfsserver.sh
HELP
        exit 0 ;;
    *) printf 'Usage: nfsserver.sh [--help]\n' >&2; exit 2 ;;
esac

machine=${MACHINE:-$(uname -n | tr '.' ',')}
work=$(mktemp -d "${XYMONTMP:-${TMPDIR:-/tmp}}/nfsserver.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT
trap 'exit 1' INT TERM
proc=${NFSSERVER_PROC:-/proc}
etc=${NFSSERVER_ETC:-/etc}
etab=${NFSSERVER_ETAB:-/var/lib/nfs/etab}
config=${NFSSERVER_CFG:-${XYMONHOME:-${XYMONCLIENTHOME:-}}/etc/my-xymon-extensions/nfsserver.cfg}

send() {
    if [ -n "${XYMON:-}" ] && [ -n "${XYMSRV:-}" ]; then
        "$XYMON" "$XYMSRV" @ < "$1"
    else
        cat "$1"
    fi
}
status() {
    printf 'status %s.nfsserver %s %s - %s\n' "$machine" "$1" "$(date)" "$2" > "$work/message" || return 1
    [ ! -f "$work/details" ] || cat "$work/details" >> "$work/message" || return 1
    send "$work/message"
}
if [ "$(uname -s)" != Linux ]; then
    status clear 'Linux kernel NFS statistics unavailable on this platform'
    exit "$?"
fi

if [ -f "$config" ] && [ -r "$config" ]; then
    case "$config" in */*) ;; *) config=./$config ;; esac
    # shellcheck disable=SC1090
    . "$config"
elif [ -e "$config" ] || [ -n "${NFSSERVER_CFG:-}" ]; then
    status yellow 'Cannot read NFS monitoring configuration'
    exit "$?"
fi
exports=${NFSSERVER_REQUIRED_EXPORTS-${REQUIRED_EXPORTS:-}}
listeners=${NFSSERVER_REQUIRED_LISTENERS-${REQUIRED_LISTENERS:-}}
compare=${NFSSERVER_CHECK_CONFIGURED-${CHECK_CONFIGURED:-yes}}
bytes=${NFSSERVER_GLOBAL_BYTES-${GLOBAL_BYTES:-auto}}
dirset=${NFSSERVER_SAMPLER_DIR-${SAMPLER_DIR:-auto}}
case "$compare:$bytes" in
    yes:auto|no:auto|yes:yes|no:yes|yes:no|no:no) ;;
    *) status yellow 'Invalid CHECK_CONFIGURED or GLOBAL_BYTES setting'; exit "$?" ;;
esac
case "$dirset" in
    auto|/*) ;;
    *) status yellow 'Invalid SAMPLER_DIR setting'; exit "$?" ;;
esac
if [ "$bytes" = auto ]; then
    # Upstream nfsd prints the "io" byte counters as 64 bit since Linux
    # 5.12 (fs/nfsd/stats.c: "%u" up to 5.11, "%lld" from 5.12 on).
    # Before that, the totals of nfsserver-sampler.sh are used if it runs.
    kernel=$(uname -r)
    major=${kernel%%.*}
    minor=${kernel#*.}
    minor=${minor%%[!0-9]*}
    bytes=auto32
    if [ "$major" -gt 5 ] 2>/dev/null ||
       { [ "$major" -eq 5 ] 2>/dev/null && [ "${minor:-0}" -ge 12 ] 2>/dev/null; }; then
        bytes=yes
    fi
fi

# Serialize the baseline and both sends. Use private state even when the
# manual diagnostic mode falls back to a shared temp directory.
case "$machine" in ''|*[!a-zA-Z0-9._,-]*) status yellow 'Invalid machine name'; exit "$?" ;; esac
state="${XYMONTMP:-${TMPDIR:-/tmp}}/nfsserver-$machine"
umask 077
# find instead of stat: the BusyBox of OpenWrt is built without stat.
if ! mkdir -m 700 "$state" 2>/dev/null; then
    if [ -L "$state" ] || [ ! -d "$state" ] ||
       [ -z "$(find "$state" -prune -type d -user "$(id -u)" -perm 700 -print)" ]; then
        status yellow 'Cannot use private counter state directory'
        exit "$?"
    fi
fi
if ! command -v flock >/dev/null 2>&1; then
    status yellow 'flock is required for counter snapshots'
    exit "$?"
fi
exec 9< "$state" || exit 1
# Reading portlist and filecache takes the kernel's nfsd_mutex, so a run
# can hang while nfsd is stuck. Never queue behind it: every later run
# would wait as well and no status would arrive at all.
if ! flock -n 9; then
    status yellow 'A previous nfsserver run is still active (nfsd interfaces blocked?)'
    exit "$?"
fi
# Stage complete reads: a failed read must never look like an empty table.
# Diagnostics use controlled labels (export filenames can contain HTML).
: > "$work/problems"
snapshot() { # SOURCE NAME required|optional
    if [ -e "$1" ] && cat "$1" > "$work/$2"; then return 0; fi
    : > "$work/$2" || exit 1
    if [ "$3" = required ] || [ -e "$1" ]; then
        printf '%s\n' "$2" >> "$work/problems" || exit 1
    fi
}
if [ ! -e "$proc/net/rpc/nfsd" ] && [ ! -e "$proc/fs/nfsd/portlist" ]; then
    status red 'Kernel NFS server interfaces are absent on this monitored host'
    exit "$?"
fi
snapshot "$proc/net/rpc/nfsd" rpc required
snapshot "$proc/fs/nfsd/portlist" ports required
snapshot "$etab" etab required
snapshot "$proc/fs/nfsd/export_stats" perexport optional
snapshot "$proc/fs/nfsd/reply_cache_stats" cache optional
snapshot "$proc/fs/nfsd/filecache" filecache optional
: > "$work/configured"
if [ "$compare" = yes ]; then
    if [ -d "$etc/exports.d" ] && { [ ! -r "$etc/exports.d" ] || [ ! -x "$etc/exports.d" ]; }; then
        printf 'configured\n' >> "$work/problems"
    fi
    for file in "$etc/exports" "$etc"/exports.d/*.exports; do
        [ -f "$file" ] || continue
        case "${file##*/}" in .*) continue ;; esac
        if cat "$file" >> "$work/configured"; then
            printf '\n' >> "$work/configured"
        else
            printf 'configured\n' >> "$work/problems"
        fi
    done
fi
: > "$work/rdma"
if grep -Eq '^rdma[[:space:]]' "$work/ports"; then
    for counter in recv read write sq_starve; do
        snapshot "$proc/sys/sunrpc/svc_rdma/rdma_stat_$counter" transport optional
        if IFS= read -r value < "$work/transport"; then
            printf '%s %s\n' "$counter" "$value" >> "$work/rdma"
        fi
    done
fi

# Both the sampler and the reader must select the same directory.
sampler_dir() { # sampler_dir SETTING FALLBACK - prints the directory
    case "$1" in
        auto)
            shm=${NFSSERVER_SHM:-/dev/shm}
            # Avoid logind's RemoveIPC cleanup on hosts with the usual
            # system UID range. An explicit path can override this policy.
            uid=$(id -u) || return 1
            if [ "$uid" -le 999 ] && [ ! -L "$shm" ] &&
               [ -d "$shm" ] && [ -w "$shm" ] && [ -x "$shm" ]; then
                # statfs sees the file system actually at this path,
                # even if an older tmpfs mount is covered by another mount.
                fs=$(stat -f -c '%t' "$shm" 2>/dev/null) || fs=
                case "$fs" in
                    1021994|858458f6) # TMPFS_MAGIC and RAMFS_MAGIC (Linux)
                        mode=$(stat -c '%u:%a' "$shm" 2>/dev/null) || mode=
                        # Use a trusted parent: group/world write access is
                        # fine only with the sticky bit, as on stock /dev/shm.
                        case "${mode%:*}" in
                            0|"$uid")
                                case "${mode#*:}" in
                                    [1357][0-7][0-7][0-7]|[0-7][0145][0145]|[0246][0-7][0145][0145])
                                        printf '%s\n' "${shm%/}/nfsserver-$machine"
                                        return ;;
                                esac ;;
                        esac ;;
                esac
            fi
            printf '%s\n' "$2" ;;
        *) printf '%s\n' "${1%/}/nfsserver-$machine" ;;
    esac
}
# 32-bit byte counters: nfsserver-sampler.sh publishes 64-bit totals with
# the time of its last sample on the uptime clock (1/100 s).
: > "$work/sampler"
uptime=
if [ "$bytes" = auto32 ]; then
    sdir=$(sampler_dir "$dirset" "$state") || exit 1
    # Outside this private directory (tmpfs is writable for everybody):
    # read totals only from a directory nobody else can write to.
    if [ "$sdir" != "$state" ] && { [ -e "$sdir" ] || [ -L "$sdir" ]; } &&
       { [ -L "$sdir" ] || [ ! -d "$sdir" ] ||
         [ "$(stat -c '%u:%a' "$sdir")" != "$(id -u):700" ]; }; then
        # One word: the problem list keeps the first field of a line.
        printf 'SAMPLER_DIR\n' >> "$work/problems"
    elif [ -e "$sdir/sampler" ] || [ -L "$sdir/sampler" ]; then
        bytes=sampler
        # Accept only the regular state file the sampler publishes.
        if [ ! -L "$sdir/sampler" ] && [ -f "$sdir/sampler" ]; then
            cat "$sdir/sampler" > "$work/sampler" || : > "$work/sampler"
        fi
        up=
        read -r up _ < "$proc/uptime" || up=
        case "$up" in
            [0-9]*.[0-9][0-9])
                case "${up%.*}" in *[!0-9]*) ;; *) uptime=${up%.*}${up#*.} ;; esac ;;
        esac
    fi
fi

# Compare consecutive samples only within the same kernel boot.
previous="$state/previous"
[ -f "$previous" ] || previous=/dev/null
boot=$(cat "$proc/sys/kernel/random/boot_id") || exit 1
now=$(date +%s) || exit 1
export NFS_REQUIRED_PATHS="$exports" NFS_REQUIRED_PORTS="$listeners"
awk -v machine="$machine" -v out="$work" -v now="$now" -v boot="$boot" -v bytes="$bytes" \
    -v uptime="$uptime" -f "$(dirname "$0")/nfsserver.awk" \
    source=previous "$previous" source=problems "$work/problems" \
    source=sampler "$work/sampler" \
    source=configured "$work/configured" source=etab "$work/etab" \
    source=ports "$work/ports" source=rpc "$work/rpc" \
    source=cache "$work/cache" source=filecache "$work/filecache" \
    source=perexport "$work/perexport" source=rdma "$work/rdma" || exit 1
IFS= read -r color < "$work/color" || exit 1
IFS= read -r summary < "$work/summary" || exit 1
status "$color" "$summary" || exit 1
send "$work/trends" || exit 1
mv -f "$work/next" "$state/previous"
