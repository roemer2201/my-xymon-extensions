#!/bin/sh
# nfsclient.sh -- Xymon client extension: Linux NFS client statistics
#
# Reports the NFS mounts of this host as the client sees them: for every
# mount and every NFS operation it has used since it was mounted, the
# calls per second, the round trip time, the total time per call and the
# time waiting in the client's queue, errors, retransmissions and
# timeouts; READ and WRITE also as throughput and size per call; the
# bytes the applications read and wrote against what went over the wire;
# and per RPC transport the sends, requests in flight, backlog and
# reconnects.
#
# Program flow:
#   1. defaults -> config file; not Linux: report clear
#   2. read /proc/self/mountstats once (it never touches a mount point,
#      so a hanging server cannot block this test) and the boot id
#   3. nfsclient.awk compares it with the snapshot of the previous run
#      in a private state directory: rates over the actual interval,
#      times per call from the counter deltas. Uncomparable samples
#      give unknown values.
#   4. status (problems first), bounded native trends messages, new snapshot
#
# The kernel counters are 64 bit on 64-bit kernels (unsigned long and
# unsigned long long, kernel sources v4.18 and v6.12), so no sampler is
# needed: one run every 4 minutes sees every change.
#
# Configuration: environment variables and/or
# $XYMONHOME/etc/my-xymon-extensions/nfsclient.cfg (the config file wins
# over the environment); see the shipped nfsclient.cfg.
#
# Usage: nfsclient.sh [--help]
# Version: 1.0.5 (2026-12-22)
set -u
LC_ALL=C
export LC_ALL

case "$#:${1:-}" in
    0:) ;;
    1:-h|1:--help)
        cat <<'HELP'
Usage: nfsclient.sh [--help]
Read the NFS client statistics of every NFS mount from /proc/self/mountstats
and send a status and native trends to Xymon. Settings (environment or
etc/my-xymon-extensions/nfsclient.cfg, see there): NFSCLIENT_MOUNTS,
NFSCLIENT_EXCLUDE, NFSCLIENT_REQUIRED, NFSCLIENT_RETRANS_COLOR,
NFSCLIENT_TIMEOUT_COLOR, NFSCLIENT_RECONNECT_COLOR, NFSCLIENT_READ_WARN_MS,
NFSCLIENT_READ_CRIT_MS, NFSCLIENT_WRITE_WARN_MS, NFSCLIENT_WRITE_CRIT_MS.
NFSCLIENT_CFG selects another config file.
Example: NFSCLIENT_REQUIRED="/home" nfsclient.sh
HELP
        exit 0 ;;
    *) printf 'Usage: nfsclient.sh [--help]\n' >&2; exit 2 ;;
esac

XYMONHOME="${XYMONHOME:-${XYMONCLIENTHOME:-}}"
machine=${MACHINE:-$(uname -n | tr '.' ',')}
# A machine name must be safe both in the protocol header and in a path.
case "${machine}" in ''|*[!a-zA-Z0-9._,-]*)
    printf '%s\n' 'nfsclient: Invalid machine name' >&2
    exit 1 ;;
esac

NFSCLIENT_MOUNTS="${NFSCLIENT_MOUNTS:-}"            # globs; empty = all
NFSCLIENT_EXCLUDE="${NFSCLIENT_EXCLUDE:-}"          # globs
NFSCLIENT_REQUIRED="${NFSCLIENT_REQUIRED:-}"        # mount points
NFSCLIENT_RETRANS_COLOR="${NFSCLIENT_RETRANS_COLOR:-yellow}"
NFSCLIENT_TIMEOUT_COLOR="${NFSCLIENT_TIMEOUT_COLOR:-yellow}"
# Reconnects are graphed only: the kernel closes idle TCP connections
# after 5 minutes and reopens them on the next call (see nfsclient.cfg).
NFSCLIENT_RECONNECT_COLOR="${NFSCLIENT_RECONNECT_COLOR:-green}"
NFSCLIENT_READ_WARN_MS="${NFSCLIENT_READ_WARN_MS:-0}"    # 0 = off
NFSCLIENT_READ_CRIT_MS="${NFSCLIENT_READ_CRIT_MS:-0}"
NFSCLIENT_WRITE_WARN_MS="${NFSCLIENT_WRITE_WARN_MS:-0}"
NFSCLIENT_WRITE_CRIT_MS="${NFSCLIENT_WRITE_CRIT_MS:-0}"
# Input paths, for tests only.
NFSCLIENT_MOUNTSTATS="${NFSCLIENT_MOUNTSTATS:-/proc/self/mountstats}"
NFSCLIENT_BOOTID="${NFSCLIENT_BOOTID:-/proc/sys/kernel/random/boot_id}"

config=${NFSCLIENT_CFG:-${XYMONHOME:+$XYMONHOME/etc/my-xymon-extensions/nfsclient.cfg}}

work=$(mktemp -d "${XYMONTMP:-${TMPDIR:-/tmp}}/nfsclient.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT
trap 'exit 1' INT TERM

send() {
    if [ -n "${XYMON:-}" ] && [ -n "${XYMSRV:-}" ]; then
        "$XYMON" "$XYMSRV" @ < "$1"
    else
        cat "$1"
    fi
}
status() { # status COLOR SUMMARY - the details file follows, if any
    printf 'status %s.nfsclient %s %s - %s\n' "$machine" "$1" "$(date)" "$2" > "$work/message" || return 1
    [ ! -f "$work/details" ] || cat "$work/details" >> "$work/message" || return 1
    send "$work/message"
}

if [ "$(uname -s)" != Linux ]; then
    status clear 'NFS client statistics (/proc/self/mountstats) are Linux only'
    exit "$?"
fi

if [ -n "$config" ] && [ -f "$config" ] && [ -r "$config" ]; then
    case "$config" in */*) ;; *) config=./$config ;; esac
    # shellcheck disable=SC1090  # user config, sourced on purpose
    . "$config"
elif [ -n "${NFSCLIENT_CFG:-}" ]; then
    status yellow 'Cannot read the NFS client monitoring configuration'
    exit "$?"
fi

for c in "$NFSCLIENT_RETRANS_COLOR" "$NFSCLIENT_TIMEOUT_COLOR" "$NFSCLIENT_RECONNECT_COLOR"; do
    case "$c" in
        red|yellow|green) ;;
        *) status yellow 'Invalid color setting (red, yellow or green)'; exit "$?" ;;
    esac
done
for v in "$NFSCLIENT_READ_WARN_MS" "$NFSCLIENT_READ_CRIT_MS" \
         "$NFSCLIENT_WRITE_WARN_MS" "$NFSCLIENT_WRITE_CRIT_MS"; do
    case "$v" in
        ''|*[!0-9.]*|*.*.*|.*|*.) status yellow 'Invalid time threshold (milliseconds, 0 = off)'; exit "$?" ;;
    esac
done

# Private state: counters of the previous run. A shared temporary
# directory (a manual run in /tmp) must not supply them.
state="${XYMONTMP:-${TMPDIR:-/tmp}}/nfsclient-$machine"
umask 077
# find instead of stat: the BusyBox of OpenWrt is built without stat.
if ! mkdir -m 700 "$state" 2>/dev/null; then
    if [ -L "$state" ] || [ ! -d "$state" ] ||
       [ -z "$(find "$state" -prune -type d -user "$(id -u)" -perm 700 -print)" ]; then
        status yellow 'Cannot use the private counter state directory'
        exit "$?"
    fi
fi

# One complete read: a failed read must never look like "no mounts".
if ! cat "$NFSCLIENT_MOUNTSTATS" > "$work/stats" 2>/dev/null; then
    status yellow "Cannot read $NFSCLIENT_MOUNTSTATS"
    exit "$?"
fi
boot=
read -r boot 2>/dev/null < "${NFSCLIENT_BOOTID}" || boot=
now=$(date +%s) || exit 1
previous="$state/previous"
[ -f "$previous" ] || previous=/dev/null

# Pass mount names verbatim, including procfs's literal \040 escapes.
# awk decodes backslashes in -v assignments but leaves ENVIRON intact.
export NFSCLIENT_MOUNTS NFSCLIENT_EXCLUDE NFSCLIENT_REQUIRED
awk -v machine="$machine" -v out="$work" -v now="$now" -v boot="${boot:-unknown}" \
    -v retranscolor="$NFSCLIENT_RETRANS_COLOR" -v timeoutcolor="$NFSCLIENT_TIMEOUT_COLOR" \
    -v reconnectcolor="$NFSCLIENT_RECONNECT_COLOR" \
    -v readwarn="$NFSCLIENT_READ_WARN_MS" -v readcrit="$NFSCLIENT_READ_CRIT_MS" \
    -v writewarn="$NFSCLIENT_WRITE_WARN_MS" -v writecrit="$NFSCLIENT_WRITE_CRIT_MS" \
    -f "$(dirname "$0")/nfsclient.awk" \
    source=previous "$previous" source=stats "$work/stats" || exit 1
IFS= read -r color < "$work/color" || exit 1
IFS= read -r summary < "$work/summary" || exit 1
status "$color" "$summary" || exit 1
# Each batch starts with its own Xymon header and contains whole RRD sections.
for batch in "${work}"/trends.*; do
    [ -f "${batch}" ] || break
    send "${batch}" || exit 1
done
mv -f "$work/next" "$state/previous"
