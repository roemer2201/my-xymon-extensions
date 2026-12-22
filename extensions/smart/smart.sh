#!/bin/sh
#
# smart.sh -- Xymon client extension: S.M.A.R.T. disk health monitoring
#
# Collects SMART data for all local disks (SATA/ATA, NVMe, basic SAS)
# using smartctl(8), plus eMMC health data (Linux) using mmc(1) from
# mmc-utils, maps the vendor-specific attributes to a small set
# of canonical metrics and reports:
#
#   - one "smart" status column (green/yellow/red/clear), and
#   - a "data" message with "NAME : VALUE" lines for RRD graphing
#     (split-NCV on the Xymon server, see server/README.md).
#
# Disk names follow serials or configured aliases. Name collisions omit
# duplicate graph data but never suppress a device's health checks.
# Program flow:
#   1. Load configuration and discover SMART/eMMC devices.
#   2. Collect health metrics and resolve unique graph names.
#   3. Update DWPD history for disks with an available graph name.
#   4. Apply per-disk accepted values and report health and RRD data.
#
# Runs unmodified on Ubuntu, Rocky Linux (EL) and FreeBSD.
# Configuration: $XYMONHOME/etc/my-xymon-extensions/smart.cfg (see the shipped smart.cfg).

# Version: 1.1.3 (2026-12-22)

set -u

# Every number in a Xymon message must use a decimal point. awk formats
# floating point numbers according to LC_NUMERIC, so under a locale
# like de_DE the metrics would come out as "14,9" - which the server's
# NCV parser silently drops.
LC_ALL=C
export LC_ALL

COLUMN="smart"

# ----------------------------------------------------------------------
# Xymon environment (xymonlaunch provides these; fallbacks allow running
# the script manually for testing: output then goes to stdout)
# ----------------------------------------------------------------------
XYMONHOME="${XYMONHOME:-${XYMONCLIENTHOME:-}}"
XYMONTMP="${XYMONTMP:-${TMPDIR:-/tmp}}"
MACHINE="${MACHINE:-$(uname -n | tr '.' ',')}"

# ----------------------------------------------------------------------
# Defaults -- every value can be overridden in smart.cfg
# ----------------------------------------------------------------------
SMARTCTL=""            # path to smartctl; empty = search $PATH
USE_SUDO="auto"        # auto | yes | no
NOSPINUP="yes"         # yes = do not wake up disks in standby
EXCLUDE=""             # ERE of devices to skip, e.g. '^/dev/da[5-9]'
MMC_UTILS=""           # path to mmc(1) from mmc-utils; empty = search $PATH
MMC_DEVICES=""         # eMMC devices; empty = auto-scan, "none" = disable
DEVICE_NAMING="serial" # serial | path - how a disk is named in graphs

# Thresholds; setting a value to 0 disables that check.
TEMP_WARN=55       TEMP_CRIT=65       # degrees Celsius
WEAR_WARN=80       WEAR_CRIT=90       # percent of rated life used
REALLOC_WARN=1     REALLOC_CRIT=50    # reallocated sectors
PENDING_WARN=1     PENDING_CRIT=10    # current pending sectors
UNCORR_WARN=1      UNCORR_CRIT=10     # offline uncorrectable sectors
CRC_WARN=1         CRC_CRIT=100       # interface CRC errors (cabling!)
MEDIAERR_WARN=1    MEDIAERR_CRIT=10   # NVMe media/data integrity errors
SPARE_WARN=50      SPARE_CRIT=10      # NVMe available spare, percent LEFT

# DWPD (disk writes per day). Both metrics are graph-only (no thresholds).
DWPD_MIN_HOURS=24      # dwpd: minimum power-on hours before reporting
DWPD_WINDOW_HOURS=24   # dwpdrecent: rolling window length in hours
DWPD_WARMUP_HOURS=6    # dwpdrecent: report over a shorter span from here
DWPD_SAMPLE_HOURS=1    # dwpdrecent: minimum spacing between stored samples

DEVLIST=""             # filled by device() from smart.cfg, else auto-scan
USERMAP=""             # filled by attrmap() from smart.cfg
ALIASES=""             # filled by diskalias() from smart.cfg
ACCEPTS=""             # filled by diskaccept() from smart.cfg
ACCEPT_ERRORS=""       # invalid diskaccept() lines, reported in the status

# sysfs block directory; overridable for the test suite only.
SYS_BLOCK="${SMART_SYS_BLOCK:-/sys/block}"

# device <path> [smartctl-options] [alias]
# Explicitly declare a device to check (disables auto-discovery).
# shellcheck disable=SC2317,SC2329  # called indirectly from the sourced config
device() {
    DEVLIST="${DEVLIST}${1}|${2:-}|${3:-}
"
}

# diskalias <serial> <alias>
# Name the disk with this serial number <alias> in graphs and on the
# status page, wherever it is attached. Spaces in the serial are
# ignored, like in the serial smartctl reports.
# shellcheck disable=SC2317,SC2329  # called indirectly from the sourced config
diskalias() {
    ALIASES="${ALIASES}$(printf '%s' "${1:-}" | tr -d ' \t') ${2:-}
"
}

# diskaccept <serial> <metric> <value>
# Accept a known value of one metric on the disk with this serial
# number: up to that value (spare: down to it) the metric is green; a
# worse value is checked against the normal thresholds again. Spaces in
# the serial are ignored, like in diskalias(). Invalid lines are
# ignored and named in the status, so the metric keeps its normal check.
# shellcheck disable=SC2317,SC2329  # called indirectly from the sourced config
diskaccept() {
    da_serial=$(printf '%s' "${1:-}" | tr -d ' \t')
    da_err=""
    case "${2:-}" in
        temp|wear|realloc|pending|uncorr|crc|mediaerr|spare) ;;
        *) da_err="unknown metric \"${2:-}\"" ;;
    esac
    case "${3:-}" in
        ''|*[!0-9]*) da_err="${da_err:+${da_err}, }value \"${3:-}\" is not a whole number" ;;
        *)
            # Use the same integer parser as the threshold checks. Report
            # its range error in the Xymon status instead of shell stderr.
            if ! [ "${3}" -ge 0 ] 2>/dev/null; then
                da_err="${da_err:+${da_err}, }value \"${3}\" is outside the supported integer range"
            fi
            ;;
    esac
    case "${da_serial}" in
        ''|-) da_err="no serial number" ;;
        *[[:cntrl:]]*) da_err="serial number contains control characters" ;;
    esac
    if [ "$#" -ne 3 ]; then
        da_err="expected 3 arguments (serial metric value), got $#"
    fi
    if [ -n "${da_err}" ]; then
        da_note=$(printf '%s' "diskaccept ${*}: ${da_err}" | tr -d '[:cntrl:]')
        ACCEPT_ERRORS="${ACCEPT_ERRORS}${da_note}
"
        return 0
    fi
    ACCEPTS="${ACCEPTS}${da_serial} ${2} ${3}
"
}

# attrmap <model-glob> <attr-id-or-name-glob> <metric|none> [raw|norm|invnorm|gib|lba|mib32]
# Map an ATA SMART attribute to a canonical metric, overriding the
# built-in map below. Matched before the built-in map, first hit wins.
# shellcheck disable=SC2317,SC2329  # called indirectly from the sourced config
attrmap() {
    USERMAP="${USERMAP}${1}|${2}|${3}|${4:-raw}
"
}

# Own subdirectory since 0.20.0 ($XYMONHOME/etc is shared with the
# Xymon server and hobbit-plugins); the old place is the fallback.
CFGFILE="${SMART_CFG:-}"
if [ -z "$CFGFILE" ] && [ -n "$XYMONHOME" ]; then
    CFGFILE="$XYMONHOME/etc/my-xymon-extensions/smart.cfg"
    [ -f "$CFGFILE" ] || CFGFILE="$XYMONHOME/etc/smart.cfg"
fi
if [ -n "$CFGFILE" ] && [ -r "$CFGFILE" ]; then
    # shellcheck disable=SC1090  # user config, sourced on purpose
    . "$CFGFILE"
fi

# The DWPD settings end up in shell arithmetic, so a non-numeric value
# from the config file must not reach it. Fall back to the default and
# keep the window large enough that the poll interval does not become
# the dominating noise source.
case "$DWPD_MIN_HOURS"    in ''|*[!0-9]*) DWPD_MIN_HOURS=24    ;; esac
case "$DWPD_WINDOW_HOURS" in ''|*[!0-9]*) DWPD_WINDOW_HOURS=24 ;; esac
case "$DWPD_WARMUP_HOURS" in ''|*[!0-9]*) DWPD_WARMUP_HOURS=6  ;; esac
case "$DWPD_SAMPLE_HOURS" in ''|*[!0-9]*) DWPD_SAMPLE_HOURS=1  ;; esac
[ "$DWPD_WINDOW_HOURS" -ge 6 ] || DWPD_WINDOW_HOURS=6
[ "$DWPD_SAMPLE_HOURS" -ge 1 ] || DWPD_SAMPLE_HOURS=1
[ "$DWPD_WARMUP_HOURS" -ge 1 ] || DWPD_WARMUP_HOURS=1
# Warming up longer than the window itself would only delay the first
# value without making it any smoother.
[ "$DWPD_WARMUP_HOURS" -le "$DWPD_WINDOW_HOURS" ] || \
    DWPD_WARMUP_HOURS="$DWPD_WINDOW_HOURS"

# ----------------------------------------------------------------------
# Built-in attribute map: <model-glob>|<id-or-name-glob>|<metric>|<source>
#
# smartmontools' drive database already translates most vendor-specific
# attribute IDs into meaningful names, so matching on the *name* gives
# us vendor normalization for free. Drives that still deviate are
# handled with attrmap overrides in smart.cfg (matched first).
#
# When a drive is NOT in smartctl's drive database (common on OpenWrt/
# TurrisOS, whose smartmontools build ships without drivedb updates),
# smartctl falls back to generic names: vendor attributes show up as
# Unknown_Attribute, and 241/242 get the generic Total_LBAs_Written/
# _Read labels even on drives that count in other units. The
# model-specific entries at the top of the map recover the correct
# interpretation for known drive families by attribute *ID*; they are
# listed first so they win over the generic name matches.
#
# source: raw     = first number of the RAW_VALUE column
#         norm    = normalized VALUE column
#         invnorm = 100 - VALUE (for "percent life left" style values)
#         gib     = RAW_VALUE already in GiB
#         lba     = RAW_VALUE in 512-byte sectors, converted to GiB
#         mib32   = RAW_VALUE in 32-MiB units, converted to GiB
# ----------------------------------------------------------------------
DEFAULTMAP="\
KINGSTON SKC600*|231|wear|invnorm
KINGSTON SKC600*|241|written|mib32
KINGSTON SKC600*|242|read|mib32
*|Temperature_Celsius|temp|raw
*|Temperature_Cel*|temp|raw
*|Airflow_Temperature_Cel|temp|raw
*|Drive_Temperature|temp|raw
*|Reallocated_Sector_Ct|realloc|raw
*|Retired_Block_Count|realloc|raw
*|Current_Pending_Sector|pending|raw
*|Offline_Uncorrectable|uncorr|raw
*|UDMA_CRC_Error_Count|crc|raw
*|CRC_Error_Count|crc|raw
*|SATA_CRC_Error_Count|crc|raw
*|Power_On_Hours|hours|raw
*|Power_Cycle_Count|cycles|raw
*|Wear_Leveling_Count|wear|invnorm
*|Media_Wearout_Indicator|wear|invnorm
*|SSD_Life_Left|wear|invnorm
*|Remaining_Lifetime_Perc|wear|invnorm
*|Percent_Lifetime_Remain|wear|invnorm
*|Percent_Life_Remaining|wear|invnorm
*|Percentage_Used|wear|raw
*|Perc_Rated_Life_Used|wear|raw
*|Host_Writes_GiB|written|gib
*|Lifetime_Writes_GiB|written|gib
*|Total_Writes_GiB|written|gib
*|Host_Writes_32MiB|written|mib32
*|Total_LBAs_Written|written|lba
*|Host_Reads_GiB|read|gib
*|Lifetime_Reads_GiB|read|gib
*|Total_Reads_GiB|read|gib
*|Host_Reads_32MiB|read|mib32
*|Total_LBAs_Read|read|lba"

# ----------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------

# resolve_metric <model> <attr-id> <attr-name>
# Prints "metric source" for the first matching map entry (user map
# first, then built-in map); prints nothing for unmapped attributes.
resolve_metric() {
    printf '%s\n%s\n' "$USERMAP" "$DEFAULTMAP" | \
    while IFS='|' read -r r_mglob r_aglob r_metric r_src; do
        [ -n "$r_metric" ] || continue
        # shellcheck disable=SC2254  # globs must stay unquoted here
        case "$1" in
            $r_mglob) ;;
            *) continue ;;
        esac
        # shellcheck disable=SC2254
        case "$2" in
            $r_aglob) ;;
            *)  case "$3" in
                    $r_aglob) ;;
                    *) continue ;;
                esac ;;
        esac
        printf '%s %s\n' "$r_metric" "$r_src"
        break
    done
}

# worst <color1> <color2> -> prints the more severe of the two
worst() {
    for w_c in red yellow green clear; do
        if [ "$1" = "$w_c" ] || [ "$2" = "$w_c" ]; then
            echo "$w_c"
            return
        fi
    done
    echo green
}

# check_hi <value> <warn> <crit>  (higher is worse)
check_hi() {
    if [ "$3" -gt 0 ] && [ "$1" -ge "$3" ]; then echo red
    elif [ "$2" -gt 0 ] && [ "$1" -ge "$2" ]; then echo yellow
    else echo green
    fi
}

# check_lo <value> <warn> <crit>  (lower is worse)
check_lo() {
    if [ "$3" -gt 0 ] && [ "$1" -le "$3" ]; then echo red
    elif [ "$2" -gt 0 ] && [ "$1" -le "$2" ]; then echo yellow
    else echo green
    fi
}

# accept_for <serial> <metric> -> the value accepted with diskaccept(),
# if any; the last matching line wins
accept_for() {
    [ -n "${ACCEPTS}" ] && [ "${1}" != "-" ] || return 0
    # awk -v interprets backslash escapes, which can change disk identity.
    printf '%s' "${ACCEPTS}" | DISK_ACCEPT_SERIAL="${1}" awk -v m="${2}" '
        BEGIN { s = "x" ENVIRON["DISK_ACCEPT_SERIAL"] }
        ("x" $1) == s && $2 == m { v = $3 }
        END { if (v != "") print v }'
}

# is_accepted <metric> <value> <accepted value> -> true if the value is
# no worse than the accepted one
is_accepted() {
    [ -n "${3}" ] || return 1
    case "${1}" in
        spare) [ "${2}" -ge "${3}" ] ;;
        *)     [ "${2}" -le "${3}" ] ;;
    esac
}

# metric_color <metric> <value> [accepted value]
metric_color() {
    if is_accepted "$1" "$2" "${3:-}"; then
        echo green
        return 0
    fi
    case "$1" in
        temp)     check_hi "$2" "$TEMP_WARN" "$TEMP_CRIT" ;;
        wear)     check_hi "$2" "$WEAR_WARN" "$WEAR_CRIT" ;;
        realloc)  check_hi "$2" "$REALLOC_WARN" "$REALLOC_CRIT" ;;
        pending)  check_hi "$2" "$PENDING_WARN" "$PENDING_CRIT" ;;
        uncorr)   check_hi "$2" "$UNCORR_WARN" "$UNCORR_CRIT" ;;
        crc)      check_hi "$2" "$CRC_WARN" "$CRC_CRIT" ;;
        mediaerr) check_hi "$2" "$MEDIAERR_WARN" "$MEDIAERR_CRIT" ;;
        spare)    check_lo "$2" "$SPARE_WARN" "$SPARE_CRIT" ;;
        *)        echo green ;;
    esac
}

# send_report <color> <status-body-file> [data-body-file]
send_report() {
    # The server's NCV parser reads the status of this column as well and
    # takes "=" for a separator (xymond/rrd/do_ncv.c): without the
    # markers a line like "crc=0 temp=35 ..." creates a bogus
    # smart,crc.rrd that mixes all disks. The graphs come from the data
    # message only.
    if [ -n "${XYMON:-}" ] && [ -n "${XYMSRV:-}" ]; then
        "$XYMON" "$XYMSRV" "status ${MACHINE}.${COLUMN} $1 $(date) - SMART is $1

<!-- ncv_skipstart -->
$(cat "$2")
<!-- ncv_skipend -->" || return 1
        if [ -n "${3:-}" ] && [ -s "${3:-}" ]; then
            "$XYMON" "$XYMSRV" "data ${MACHINE}.${COLUMN}
$(cat "$3")" || return 1
        fi
    else
        # No Xymon environment: print the messages (manual test run)
        echo "status ${MACHINE}.${COLUMN} $1 $(date) - SMART is $1"
        echo ""
        echo "<!-- ncv_skipstart -->"
        cat "$2"
        echo "<!-- ncv_skipend -->"
        if [ -n "${3:-}" ] && [ -s "${3:-}" ]; then
            echo ""
            echo "data ${MACHINE}.${COLUMN}"
            cat "$3"
        fi
    fi
}

# is_uint <value> -> true if the value is a non-negative integer
is_uint() {
    case "${1:-}" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

# is_num <value> -> true if the value is a non-negative decimal number
is_num() {
    case "${1:-}" in
        ''|*[!0-9.]*) return 1 ;;
        *.*.*)        return 1 ;;
        .|*.)         return 1 ;;
    esac
    return 0
}

# safe_name <string> -> the string as xymond_rrd names its split-NCV
# file: every run of characters outside [A-Za-z0-9] becomes one "_",
# a trailing "_" is dropped (xymond/rrd/do_ncv.c). Matching it exactly
# keeps the data line and the RRD file name the same.
safe_name() {
    printf '%s' "$1" | tr -cs 'A-Za-z0-9' '_' | sed -e 's/_$//'
}

# alias_for <serial> -> the alias declared with diskalias(), if any
alias_for() {
    [ "${1}" != "-" ] || return 0
    printf '%s' "${ALIASES}" | awk -v s="${1}" \
        '("x" $1) == ("x" s) && NF > 1 { print $2; exit }'
}

# disk_name <device path> <device() alias> <serial> -> name of the disk
# in the data message, hence in the RRD file names and graph legends.
# An explicit alias wins; then, with DEVICE_NAMING=serial, the serial
# number, which follows the disk across reboots, port and slot changes;
# the device path's basename (sda, nvme0) is the last resort.
# SPLITNCV limits the entire key to 200 characters. Reserve 11 for the
# longest built-in suffix (_dwpdrecent) before detecting collisions.
disk_name() {
    dn=""
    [ -n "${2}" ] && dn=$(safe_name "${2}")
    [ -n "${dn}" ] || dn=$(safe_name "$(alias_for "${3}")")
    if [ -z "${dn}" ] && [ "${DEVICE_NAMING}" != "path" ] && [ "${3}" != "-" ]; then
        dn=$(safe_name "${3}")
    fi
    [ -n "${dn}" ] || dn=$(safe_name "$(basename "${1}")")
    safe_name "$(printf '%s' "${dn}" | cut -c 1-189)"
}

# claim_name <name> <device path> <serial> -> true if the name was free
# in this run, and claims it. Fails, printing device|serial of its owner
# so genuine multipath duplicates can be distinguished from conflicts.
# Numeric names must compare as strings: 001 and 1 are different disks.
# This covers one disk seen twice (multipath, two device() lines) or
# two disks sharing a name (DEVICE_NAMING=path behind a RAID controller,
# a duplicate alias): either way one RRD file would be fed twice per run.
claim_name() {
    awk -v n="${1}" '
        ("x" $1) == ("x" n) { print $2 "|" $3; found = 1; exit }
        END { exit !found }' "${WORKDIR}/names" && return 1
    printf '%s %s %s\n' "${1}" "${2}" "${3}" >> "${WORKDIR}/names"
    return 0
}

# report_name_conflict <name> <device path> <serial> <owner device|serial>
# Only a matching, known serial is a harmless duplicate. Other name
# conflicts warn about missing graph coverage while health still runs.
report_name_conflict() {
    nc_owner="${4%%|*}"
    nc_serial="${4#*|}"
    nc_color=clear
    if [ "${3}" = "-" ] || [ "${3}" != "${nc_serial}" ]; then
        nc_color=yellow
        OVERALL=$(worst "${OVERALL}" yellow)
    fi
    printf '&%s %s: RRD data omitted - name "%s" is already used by %s (health still checked; use a unique alias for different disks)\n' \
        "${nc_color}" "${2}" "${1}" "${nc_owner}" >> "${NOTES}"
}

# cap_gib <smartctl output> -> drive capacity in GiB, empty if unknown
#
# ATA prints "User Capacity: 512,110,190,592 bytes [512 GB]", NVMe
# "Namespace 1 Size/Capacity: 1,000,204,886,016 [1.00 TB]" (preferred:
# that is the OS-visible size, matching ATA's User Capacity) and
# "Total NVM Capacity:" (controller-wide, used as a fallback).
cap_gib() {
    c_bytes=$(printf '%s\n' "$1" | sed -n \
        -e 's/^User Capacity: *\([0-9,]*\) bytes.*/\1/p' | head -n 1)
    [ -n "$c_bytes" ] || c_bytes=$(printf '%s\n' "$1" | sed -n \
        -e 's#^Namespace 1 Size/Capacity: *\([0-9,]*\).*#\1#p' | head -n 1)
    [ -n "$c_bytes" ] || c_bytes=$(printf '%s\n' "$1" | sed -n \
        -e 's/^Total NVM Capacity: *\([0-9,]*\).*/\1/p' | head -n 1)

    c_bytes=$(printf '%s' "$c_bytes" | tr -d ',')
    is_uint "$c_bytes" || return 0
    awk -v b="$c_bytes" 'BEGIN { if (b > 0) printf "%.1f", b / 1073741824 }'
}

# dwpd_lifetime <written GiB> <capacity GiB> <power-on hours>
# Lifetime average writes per day. Both inputs are counters kept by the
# drive firmware, so this needs no state and survives host reboots.
dwpd_lifetime() {
    awk -v w="$1" -v c="$2" -v h="$3" 'BEGIN {
        if (c <= 0 || h <= 0) exit 1
        printf "%.5f", w / c / (h / 24)
    }'
}

# dwpd_rate <written now> <written before> <capacity GiB> <elapsed s>
# Writes per day over the sampling window. Fails on a shrinking counter
# (disk replaced, firmware counter reset) so the caller can start over.
dwpd_rate() {
    awk -v c="$1" -v p="$2" -v cap="$3" -v e="$4" 'BEGIN {
        d = c - p
        if (d < 0 || cap <= 0 || e <= 0) exit 1
        printf "%.5f", d / cap / (e / 86400)
    }'
}

# ----------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------

WORKDIR=$(mktemp -d "${XYMONTMP}/smart.XXXXXX") || exit 1
trap 'rm -rf "$WORKDIR"' EXIT INT TERM

STATUS="$WORKDIR/status"
DATA="$WORKDIR/data"
NOTES="$WORKDIR/notes"
: > "$STATUS"
: > "$DATA"
: > "$NOTES"
: > "$WORKDIR/names"

# Preserve config warnings even if discovery ends before the disk loop.
if [ -n "${ACCEPT_ERRORS}" ]; then
    printf '%s' "${ACCEPT_ERRORS}" | while IFS= read -r line; do
        printf '&yellow smart.cfg: ignored %s\n' "${line}"
    done >> "${NOTES}"
fi

# dwpdrecent keeps a few samples per device between runs. Losing this
# file (reboot with a tmpfs $XYMONTMP, first run, fresh install) only
# costs one window of history - it is re-seeded silently and never
# produces a wrong value, see README.md.
STATEFILE="${XYMONTMP}/smart.${MACHINE}.state"
OLDSTATE="$WORKDIR/oldstate"
NEWSTATE="$WORKDIR/newstate"
SEEN="$WORKDIR/seen"
cp "$STATEFILE" "$OLDSTATE" 2>/dev/null || : > "$OLDSTATE"
: > "$NEWSTATE"
: > "$SEEN"
NOW=$(date +%s)

clear_report() {
    if [ -s "${NOTES}" ]; then
        { cat "${NOTES}"; printf '\n%s\n' "${1}"; } > "${STATUS}"
        send_report yellow "${STATUS}"
    else
        printf '%s\n' "${1}" > "${STATUS}"
        send_report clear "${STATUS}"
    fi
    exit "$?"
}

# --- locate smartctl and mmc --------------------------------------------
if [ -z "$SMARTCTL" ]; then
    SMARTCTL=$(command -v smartctl || true)
fi
if [ -n "$SMARTCTL" ] && [ ! -x "$SMARTCTL" ]; then
    SMARTCTL=""
fi
if [ -z "$MMC_UTILS" ]; then
    MMC_UTILS=$(command -v mmc || true)
fi
if [ -n "$MMC_UTILS" ] && [ ! -x "$MMC_UTILS" ]; then
    MMC_UTILS=""
fi

# --- eMMC discovery ------------------------------------------------------
# eMMC health is not covered by smartctl; it lives in the EXT_CSD
# register, read with mmc(1) from mmc-utils. Only whole eMMC devices
# qualify (sysfs type "MMC"); SD cards ("SD") have no EXT_CSD and are
# skipped. Linux only - other platforms expose no such interface.
MMCLIST=""
if [ "$MMC_DEVICES" = "none" ]; then
    :
elif [ -n "$MMC_DEVICES" ]; then
    MMCLIST=$MMC_DEVICES
elif [ "$(uname -s)" = "Linux" ]; then
    for d in /dev/mmcblk[0-9] /dev/mmcblk[0-9][0-9]; do
        [ -e "$d" ] || continue
        mtype=$(cat "$SYS_BLOCK/${d#/dev/}/device/type" 2>/dev/null)
        [ "$mtype" = "MMC" ] || continue
        MMCLIST="$MMCLIST $d"
    done
    MMCLIST=${MMCLIST# }
fi
if [ -n "$MMCLIST" ] && [ -n "$EXCLUDE" ]; then
    mkeep=""
    for d in $MMCLIST; do
        printf '%s\n' "$d" | grep -Eq -e "$EXCLUDE" && continue
        mkeep="$mkeep $d"
    done
    MMCLIST=${mkeep# }
fi

if [ -z "$SMARTCTL" ]; then
    if [ -z "$MMCLIST" ]; then
        clear_report "smartctl not found - install smartmontools to enable this test"
    fi
    if [ -z "$MMC_UTILS" ]; then
        clear_report "eMMC device present but mmc-utils is not installed (OpenWrt: opkg install mmc-utils), and smartctl not found - install smartmontools; nothing can be checked"
    fi
fi

# --- privileges ---------------------------------------------------------
SUDO=""
MMC_FAIL=yellow     # color of an unreadable eMMC device
if [ "$(id -u)" -ne 0 ]; then
    case "$USE_SUDO" in
        no)
            ;;  # try without sudo (works in test setups / with caps)
        yes)
            SUDO="sudo -n"
            ;;
        *)
            if [ -z "$SMARTCTL" ]; then
                # eMMC only: try without sudo; failures show as clear
                MMC_FAIL=clear
            elif sudo -n "$SMARTCTL" --version >/dev/null 2>&1; then
                SUDO="sudo -n"
            else
                clear_report "not running as root and passwordless sudo for smartctl is not configured (see sudoers.example)"
            fi
            ;;
    esac
fi

smartrun() {
    # shellcheck disable=SC2086  # $SUDO is intentionally word-split
    $SUDO "$SMARTCTL" "$@" </dev/null 2>&1
}

# --- device discovery ---------------------------------------------------
if [ -z "$SMARTCTL" ]; then
    # eMMC-only mode: no smartctl, so no SMART devices can be checked.
    # Hint if disk device nodes exist that would need smartmontools
    # (same logic as the mmc-utils hint for eMMC devices below).
    : > "$WORKDIR/devices"
    ndisk=0
    for d in /dev/sd[a-z] /dev/sd[a-z][a-z] /dev/nvme[0-9] \
             /dev/ada[0-9] /dev/da[0-9]; do
        [ -e "$d" ] && ndisk=$((ndisk + 1))
    done
    if [ "$ndisk" -gt 0 ]; then
        printf '&clear %s disk device(s) present but smartctl is not installed - install smartmontools to enable SMART checks\n\n' \
            "$ndisk" >> "$STATUS"
    fi
elif [ -z "$DEVLIST" ]; then
    # Take only the device path from "smartctl --scan" and let smartctl
    # autodetect the type; exotic setups (RAID controllers, USB bridges)
    # are declared explicitly with device() in smart.cfg. smartrun merges
    # stderr. A diagnostic may also begin with /dev, so require the
    # scan record's "device -d TYPE" fields (smartctl.cpp).
    smartrun --scan | awk '$1 ~ /^\/dev\// && $2 == "-d" && NF >= 3 { print $1 "||" }' \
        > "$WORKDIR/devices"
else
    printf '%s' "$DEVLIST" > "$WORKDIR/devices"
fi

# Match the bare path, as for the eMMC devices above: the list holds
# "path|options|alias", which no pattern anchored with "$" can match.
if [ -n "$EXCLUDE" ]; then
    while IFS= read -r line; do
        printf '%s\n' "${line%%|*}" | grep -Eq -e "$EXCLUDE" && continue
        printf '%s\n' "$line"
    done < "$WORKDIR/devices" > "$WORKDIR/devices.tmp"
    mv "$WORKDIR/devices.tmp" "$WORKDIR/devices"
fi

if [ ! -s "$WORKDIR/devices" ] && [ -z "$MMCLIST" ]; then
    clear_report "no SMART-capable devices found (smartctl --scan returned nothing)"
fi

# --- per-device checks --------------------------------------------------
OVERALL=clear
[ ! -s "${NOTES}" ] || OVERALL=yellow
NDEV=0
ANY_ACCEPTED=no

while IFS='|' read -r dev opts alias <&3; do
    [ -n "$dev" ] || continue
    NDEV=$((NDEV + 1))

    nsopt=""
    [ "$NOSPINUP" = "yes" ] && nsopt="-n standby"

    # shellcheck disable=SC2086  # $nsopt/$opts are intentionally word-split
    out=$(smartrun -i -H -A $nsopt $opts "$dev")
    smart_rc=$?

    case "$out" in
        *"Device is in STANDBY"*|*"Device is in SLEEP"*)
            printf '&clear %s: in standby, skipped (NOSPINUP=yes)\n\n' "$dev" >> "$STATUS"
            continue
            ;;
    esac

    # Without any "=== START OF" section the device could not be opened
    # or identified (exit bits 0/1). smartctl runs with root or sudo
    # here (auto mode verifies that above), so this is a failure, not a
    # missing prerequisite.
    if ! printf '%s\n' "$out" | grep -q "=== START OF"; then
        OVERALL=$(worst "${OVERALL}" yellow)
        # The summary must name the reason for the yellow column.
        printf '&yellow %s: cannot read SMART data\n' "${dev}" >> "${NOTES}"
        {
            printf '&yellow %s: cannot read SMART data:\n' "$dev"
            printf '%s\n' "$out" | tail -n 2 | sed -e 's/^/    /'
            printf '\n'
        } >> "$STATUS"
        continue
    fi

    model=$(printf '%s\n' "$out" | sed -n -e 's/^Device Model: *//p' | head -n 1)
    [ -n "$model" ] || model=$(printf '%s\n' "$out" | sed -n -e 's/^Model Number: *//p' | head -n 1)
    [ -n "$model" ] || model=$(printf '%s\n' "$out" | sed -n -e 's/^Product: *//p' | head -n 1)
    [ -n "$model" ] || model="unknown model"

    health=$(printf '%s\n' "$out" | sed -n \
        -e 's/^SMART overall-health self-assessment test result: *//p' \
        -e 's/^SMART Health Status: *//p' | head -n 1)

    # The serial names the disk (DEVICE_NAMING=serial, diskalias) and
    # detects a disk swap behind an unchanged name for the DWPD window.
    # ATA and NVMe print "Serial Number:", SCSI/SAS "Serial number:".
    serial=$(printf '%s\n' "$out" | sed -n -e 's/^Serial [Nn]umber: *//p' \
        | head -n 1 | tr -d ' \t')
    [ -n "$serial" ] || serial="-"

    name=$(disk_name "$dev" "$alias" "$serial")
    devlabel=$dev
    [ "$name" != "$(safe_name "$serial")" ] \
        && [ "$name" != "$(safe_name "$(basename "$dev")")" ] \
        && devlabel="$dev [$name]"
    cap=$(cap_gib "$out")

    # Unknown to smartctl's drive database: vendor attributes keep their
    # generic (sometimes wrong) default names, so mappings may be
    # incomplete for models the built-in map does not cover by ID.
    dbnote=""
    case "$out" in
        *"Not in smartctl database"*) dbnote=" (not in smartctl drive database)" ;;
    esac

    critwarn=""
    : > "$WORKDIR/metrics.raw"
    : > "$WORKDIR/written.precise"

    # ATA/SATA: attribute table lines look like
    # ID# ATTRIBUTE_NAME FLAG VALUE WORST THRESH TYPE UPDATED WHEN_FAILED RAW
    printf '%s\n' "$out" | awk '
        $1 ~ /^[0-9]+$/ && $3 ~ /^0x/ && NF >= 10 {
            printf "%d %s %d %.0f\n", $1, $2, $4, $10
        }' > "$WORKDIR/attrs"

    if [ -s "$WORKDIR/attrs" ]; then
        while read -r a_id a_name a_value a_raw; do
            ms=$(resolve_metric "$model" "$a_id" "$a_name")
            [ -n "$ms" ] || continue
            m=${ms% *}
            src=${ms#* }
            [ "$m" = "none" ] && continue
            case "$src" in
                norm)    v=$a_value ;;
                invnorm) v=$((100 - a_value)); [ "$v" -lt 0 ] && v=0 ;;
                # totals can exceed 32-bit shell arithmetic - use awk
                lba)     v=$(awk -v r="$a_raw" 'BEGIN { printf "%.0f", r * 512 / 1073741824 }') ;;
                mib32)   v=$(awk -v r="$a_raw" 'BEGIN { printf "%.0f", r / 32 }') ;;
                *)       v=$a_raw ;;   # raw and gib
            esac
            # The displayed "written" metric is whole GiB, but the
            # rolling DWPD window must not inherit that rounding: at a
            # low write rate a 1-GiB step is hours or days wide and the
            # graph would turn into a square wave. Keep the unrounded
            # value where the drive's own counter is finer than 1 GiB.
            if [ "$m" = "written" ]; then
                case "$src" in
                    lba)   awk -v r="$a_raw" \
                        'BEGIN { printf "%.6f\n", r * 512 / 1073741824 }' \
                        > "$WORKDIR/written.precise" ;;
                    mib32) awk -v r="$a_raw" \
                        'BEGIN { printf "%.6f\n", r / 32 }' \
                        > "$WORKDIR/written.precise" ;;
                    *)     printf '%s\n' "$v" > "$WORKDIR/written.precise" ;;
                esac
            fi
            printf '%s %s\n' "$m" "$v" >> "$WORKDIR/metrics.raw"
        done < "$WORKDIR/attrs"
    elif printf '%s\n' "$out" | grep -q "NVMe Log"; then
        # NVMe: SMART/Health Information log, already vendor-neutral
        printf '%s\n' "$out" | awk -F': *' '
            function num(s) { gsub(/[ ,%]/, "", s); return s + 0 }
            /^Temperature:/                     { printf "temp %.0f\n", num($2) }
            /^Percentage Used:/                 { printf "wear %.0f\n", num($2) }
            /^Available Spare:/                 { printf "spare %.0f\n", num($2) }
            /^Power On Hours:/                  { printf "hours %.0f\n", num($2) }
            /^Power Cycles:/                    { printf "cycles %.0f\n", num($2) }
            /^Unsafe Shutdowns:/                { printf "unsafeshut %.0f\n", num($2) }
            /^Media and Data Integrity Errors:/ { printf "mediaerr %.0f\n", num($2) }
            # data units are 1000x 512 bytes each; report GiB
            /^Data Units Written:/              { printf "written %.0f\n", num($2) * 512000 / 1073741824 }
            /^Data Units Read:/                 { printf "read %.0f\n", num($2) * 512000 / 1073741824 }
        ' > "$WORKDIR/metrics.raw"
        # Unrounded writes for the DWPD window (see the ATA branch):
        # NVMe counts in 512000-byte units, far finer than 1 GiB.
        printf '%s\n' "$out" | awk -F': *' '
            /^Data Units Written:/ {
                gsub(/[ ,]/, "", $2)
                printf "%.6f\n", $2 * 512000 / 1073741824
            }' > "$WORKDIR/written.precise"
        critwarn=$(printf '%s\n' "$out" | sed -n -e 's/^Critical Warning: *//p' | head -n 1)
    else
        # SCSI/SAS: no attribute table; grab what is there
        printf '%s\n' "$out" | awk -F': *' '
            /^Current Drive Temperature:/     { printf "temp %.0f\n", $2 + 0 }
            /^Elements in grown defect list:/ { printf "realloc %.0f\n", $2 + 0 }
        ' > "$WORKDIR/metrics.raw"
    fi

    # Deduplicate: when several attributes map to the same metric, the
    # worst value wins (highest; lowest for spare). Vendors misuse
    # attributes: Kingston's Media_Wearout_Indicator sits at VALUE 100
    # (wear 0) forever while SSD_Life_Left carries the real wear - the
    # optimistic reading must not mask the real one. Use attrmap in
    # smart.cfg to ignore an attribute that reports garbage.
    awk '
        $1 == "spare" { if (!($1 in v) || $2 + 0 < v[$1] + 0) v[$1] = $2; next }
                      { if (!($1 in v) || $2 + 0 > v[$1] + 0) v[$1] = $2 }
        END { for (m in v) print m, v[m] }' \
        "$WORKDIR/metrics.raw" | sort > "$WORKDIR/metrics"

    # Exit bit 2: a SMART command failed. smartctl sets it for optional
    # commands too, e.g. "Read SMART Thresholds failed" still prints the
    # attributes (ataprint.cpp), so it only counts when data this check
    # needs is missing: the health verdict or every metric ("Read SMART
    # Data failed" next to a PASSED verdict). A device without SMART
    # support is not applicable, not incomplete.
    s_incomplete=""
    s_diag=""
    if [ "$((smart_rc & 4))" -ne 0 ] \
        && { [ -z "$health" ] || [ ! -s "$WORKDIR/metrics" ]; } \
        && ! printf '%s\n' "$out" | grep -Eq '^SMART support is: +Unavailable'; then
        s_incomplete=yes
        s_diag=$(printf '%s\n' "$out" | grep 'failed' | head -n 3)
    fi

    if [ ! -s "$WORKDIR/metrics" ] && [ -z "$health" ]; then
        if [ -n "${s_incomplete}" ]; then
            OVERALL=$(worst "${OVERALL}" yellow)
            printf '&yellow %s: SMART query failed (smartctl exit %s)\n' \
                "${devlabel}" "${smart_rc}" >> "${NOTES}"
            {
                printf '&yellow %s (%s): no usable SMART data, smartctl exit %s:\n' \
                    "${devlabel}" "${model}" "${smart_rc}"
                [ -n "${s_diag}" ] && printf '%s\n' "${s_diag}" | sed -e 's/^/    /'
                printf '\n'
            } >> "${STATUS}"
        else
            printf '&clear %s (%s): no usable SMART data\n\n' "$devlabel" "$model" >> "$STATUS"
        fi
        continue
    fi

    # A name is claimed only after a usable result. Even when occupied,
    # parse every health check; omit only graph data and DWPD state.
    emit_data=yes
    if ! prev=$(claim_name "${name}" "${dev}" "${serial}"); then
        emit_data=no
        report_name_conflict "${name}" "${dev}" "${serial}" "${prev}"
    fi

    devcolor=green
    case "$health" in
        ""|PASSED|OK)
            ;;
        *)
            devcolor=red
            printf '&red %s: SMART health reports "%s"\n' "$devlabel" "$health" >> "$NOTES"
            ;;
    esac
    if [ -n "$critwarn" ] && [ "$critwarn" != "0x00" ] && [ "$critwarn" != "0" ]; then
        devcolor=$(worst "$devcolor" yellow)
        printf '&yellow %s: NVMe critical warning flags set (%s)\n' "$devlabel" "$critwarn" >> "$NOTES"
    fi
    if [ -n "${s_incomplete}" ]; then
        devcolor=$(worst "${devcolor}" yellow)
        printf '&yellow %s: SMART query incomplete (smartctl exit %s)\n' \
            "${devlabel}" "${smart_rc}" >> "${NOTES}"
    fi

    # --- DWPD -------------------------------------------------------
    # Needs the deduplicated metrics, so this runs after the awk above
    # and appends to the same file: the loop below then turns the two
    # values into NCV lines and status pairs like any other metric.
    w_gib=$(awk '$1 == "written" { print $2; exit }' "$WORKDIR/metrics")
    h_hrs=$(awk '$1 == "hours"   { print $2; exit }' "$WORKDIR/metrics")

    # Prefer the unrounded writes counter; fall back to the displayed
    # whole-GiB value if this device did not provide one.
    w_prec=$(head -n 1 "$WORKDIR/written.precise" 2>/dev/null)
    is_num "$w_prec" || w_prec="$w_gib"

    if [ "${emit_data}" = yes ] && is_num "$w_gib" && is_num "$cap"; then
        # Lifetime average - no state involved, hence reboot-proof.
        # Below DWPD_MIN_HOURS the ratio is meaningless (dividing by a
        # handful of hours), so it is withheld rather than reported.
        if is_uint "$h_hrs" && [ "$h_hrs" -ge "$DWPD_MIN_HOURS" ]; then
            dwpd_v=$(dwpd_lifetime "$w_prec" "$cap" "$h_hrs")
            [ -n "$dwpd_v" ] && \
                printf 'dwpd %s\n' "$dwpd_v" >> "$WORKDIR/metrics"
        fi

        printf '%s\n' "$name" >> "$SEEN"

        # Rolling window: pick the newest sample that is at least one
        # window old, prune anything older than two windows, and drop
        # the whole history when the serial changed (disk replaced).
        awk -v alias="${name}" -v serial="${serial}" -v now="${NOW}" \
            -v win="$((DWPD_WINDOW_HOURS * 3600))" \
            -v ret="$((DWPD_WINDOW_HOURS * 7200))" '
            $1 == "S" && ("x" $2) == ("x" alias) {
                if ($3 != "-" && serial != "-" && ("x" $3) != ("x" serial)) {
                    swapped = 1
                    next
                }
                if ($4 !~ /^[0-9]+$/) next
                if ($5 !~ /^[0-9]+(\.[0-9]+)?$/) next
                age = now - $4
                if (age < 0 || age > ret) next
                n++; st[n] = $4; sw[n] = $5
                if (age >= win && (reft == "" || $4 + 0 > reft + 0)) {
                    reft = $4; refw = $5
                }
                # Oldest sample overall - used while warming up, so the
                # averaged span grows towards the full window.
                if (oldt == "" || $4 + 0 < oldt + 0) {
                    oldt = $4; oldw = $5
                }
            }
            END {
                if (swapped) { print "REF - - - -"; exit }
                printf "REF %s %s %s %s\n", (reft == "" ? "-" : reft), \
                                            (refw == "" ? "-" : refw), \
                                            (oldt == "" ? "-" : oldt), \
                                            (oldw == "" ? "-" : oldw)
                for (i = 1; i <= n; i++) printf "K %s %s\n", st[i], sw[i]
            }' "$OLDSTATE" > "$WORKDIR/dwpd.state"

        ref_tag=""; ref_t="-"; ref_w="-"; old_t="-"; old_w="-"
        read -r ref_tag ref_t ref_w old_t old_w < "$WORKDIR/dwpd.state" || true
        [ "$ref_tag" = "REF" ] || { ref_t="-"; ref_w="-"; old_t="-"; old_w="-"; }

        # Warm-up: with no sample old enough for the full window yet,
        # average over the oldest one available instead of leaving the
        # graph empty for a whole window. The span grows run by run
        # until it reaches DWPD_WINDOW_HOURS and the branch above takes
        # over. The value is a true average either way - just measured
        # over a shorter time, and correspondingly less smooth.
        if ! is_uint "$ref_t" && is_uint "$old_t" && is_num "$old_w" \
            && [ "$NOW" -gt "$old_t" ] \
            && [ $((NOW - old_t)) -ge $((DWPD_WARMUP_HOURS * 3600)) ]; then
            ref_t="$old_t"; ref_w="$old_w"
        fi

        keep=1
        if is_uint "$ref_t" && is_num "$ref_w" && [ "$NOW" -gt "$ref_t" ]; then
            dr_v=$(dwpd_rate "$w_prec" "$ref_w" "$cap" "$((NOW - ref_t))")
            if [ -n "$dr_v" ]; then
                printf 'dwpdrecent %s\n' "$dr_v" >> "$WORKDIR/metrics"
            else
                # Counter went backwards - the history is not comparable
                # to the current reading any more, so start over.
                keep=0
            fi
        fi

        newest=0
        if [ "$keep" -eq 1 ]; then
            while read -r k_tag k_t k_w; do
                [ "$k_tag" = "K" ] || continue
                printf 'S %s %s %s %s\n' "$name" "$serial" "$k_t" "$k_w" \
                    >> "$NEWSTATE"
                [ "$k_t" -gt "$newest" ] && newest="$k_t"
            done < "$WORKDIR/dwpd.state"
        fi
        if [ $((NOW - newest)) -ge $((DWPD_SAMPLE_HOURS * 3600)) ]; then
            printf 'S %s %s %s %s\n' "$name" "$serial" "$NOW" "$w_prec" \
                >> "$NEWSTATE"
        fi
    fi

    pairs=""
    accepted=""
    while read -r m v; do
        [ -n "$m" ] || continue
        acc=""
        [ -z "${ACCEPTS}" ] || acc=$(accept_for "${serial}" "${m}")
        c=$(metric_color "$m" "$v" "$acc")
        if [ "$c" != "green" ]; then
            devcolor=$(worst "$devcolor" "$c")
            printf '&%s %s: %s=%s%s\n' "$c" "$devlabel" "$m" "$v" \
                "${acc:+ (accepted: ${acc})}" >> "$NOTES"
        fi
        [ -n "$acc" ] && accepted="$accepted $m=$acc"
        pairs="$pairs $m=$v"
        if [ "${emit_data}" = yes ]; then
            printf '%s_%s : %s\n' "${name}" "${m}" "${v}" >> "${DATA}"
        fi
    done < "$WORKDIR/metrics"

    {
        printf '&%s %s - %s' "$devcolor" "$devlabel" "$model"
        [ "$serial" != "-" ] && printf ' - S/N %s' "$serial"
        [ -n "$health" ] && printf ' - health: %s' "$health"
        printf '%s\n' "$dbnote"
        [ -n "$pairs" ] && printf '    %s\n' "${pairs# }"
        [ -n "$accepted" ] && ANY_ACCEPTED=yes \
            && printf '    accepted (diskaccept): %s\n' "${accepted# }"
        [ -n "${s_diag}" ] && printf '%s\n' "${s_diag}" | sed -e 's/^/    /'
        printf '\n'
    } >> "$STATUS"

    OVERALL=$(worst "$OVERALL" "$devcolor")
done 3< "$WORKDIR/devices"

# --- per-eMMC-device checks ----------------------------------------------
# JEDEC eMMC 5.0+ exposes three standardized health fields in EXT_CSD:
#   DEVICE_LIFE_TIME_EST_TYP_A/B: rated life used in 10% steps
#     (0x01 = 0-10% ... 0x0A = 90-100%, 0x0B = exceeded; 0x00 = not
#     reported). Mapped to the "wear" metric as the upper bound of the
#     worse of the two estimates (A and B cover different flash regions,
#     typically SLC and MLC).
#   PRE_EOL_INFO: reserved-block based end-of-life verdict
#     (0x01 Normal, 0x02 Warning = 80% of reserved blocks consumed,
#     0x03 Urgent = 90%). Treated like the SMART overall-health verdict.

mmcrun() {
    # shellcheck disable=SC2086  # $SUDO is intentionally word-split
    $SUDO "$MMC_UTILS" "$@" </dev/null 2>&1
}

# hexval <0xNN> -- prints the decimal value, nothing if unparsable
hexval() {
    case "${1:-}" in
        0x[0-9a-fA-F]|0x[0-9a-fA-F][0-9a-fA-F]) printf '%d\n' "$(($1))" ;;
    esac
}

for dev in $MMCLIST; do
    NDEV=$((NDEV + 1))

    # The kernel exposes the CID serial number ("0x1a2b3c4d"); naming
    # follows the same rules as for the SMART devices above.
    serial=""
    sfile="$SYS_BLOCK/${dev#/dev/}/device/serial"
    [ -r "$sfile" ] && serial=$(tr -d ' \t' < "$sfile")
    [ -n "$serial" ] || serial="-"
    name=$(disk_name "$dev" "" "$serial")
    devlabel=$dev
    [ "$name" != "$(safe_name "$serial")" ] \
        && [ "$name" != "$(safe_name "$(basename "$dev")")" ] \
        && devlabel="$dev [$name]"
    if [ -z "$MMC_UTILS" ]; then
        printf '&clear %s: eMMC device present but mmc-utils is not installed (OpenWrt: opkg install mmc-utils) - eMMC health not checked\n\n' \
            "$dev" >> "$STATUS"
        continue
    fi

    out=$(mmcrun extcsd read "$dev")

    if ! printf '%s\n' "$out" | grep -q "Extended CSD rev"; then
        OVERALL=$(worst "${OVERALL}" "${MMC_FAIL}")
        if [ "${MMC_FAIL}" != clear ]; then
            printf '&%s %s: cannot read eMMC EXT_CSD\n' "${MMC_FAIL}" "${dev}" >> "${NOTES}"
        fi
        {
            printf '&%s %s: cannot read eMMC EXT_CSD:\n' "${MMC_FAIL}" "$dev"
            printf '%s\n' "$out" | tail -n 2 | sed -e 's/^/    /'
            printf '\n'
        } >> "$STATUS"
        continue
    fi

    mname=$(cat "$SYS_BLOCK/${dev#/dev/}/device/name" 2>/dev/null)
    csdver=$(printf '%s\n' "$out" | sed -n \
        -e 's/.*Extended CSD rev [0-9.]* (\(MMC [0-9.]*\)).*/\1/p' | head -n 1)
    model="eMMC${mname:+ $mname}${csdver:+, $csdver}"

    lifea=$(hexval "$(printf '%s\n' "$out" | sed -n \
        -e 's/.*\[EXT_CSD_DEVICE_LIFE_TIME_EST_TYP_A\]: *//p' | head -n 1)")
    lifeb=$(hexval "$(printf '%s\n' "$out" | sed -n \
        -e 's/.*\[EXT_CSD_DEVICE_LIFE_TIME_EST_TYP_B\]: *//p' | head -n 1)")
    preeol=$(hexval "$(printf '%s\n' "$out" | sed -n \
        -e 's/.*\[EXT_CSD_PRE_EOL_INFO\]: *//p' | head -n 1)")

    devcolor=green
    health=""
    case "${preeol:-0}" in
        1)  health="Normal" ;;
        2)  health="Warning"
            devcolor=yellow
            printf '&yellow %s: eMMC pre-EOL: Warning - 80%% of reserved blocks consumed\n' \
                "$devlabel" >> "$NOTES"
            ;;
        3)  health="Urgent"
            devcolor=red
            printf '&red %s: eMMC pre-EOL: Urgent - 90%% of reserved blocks consumed\n' \
                "$devlabel" >> "$NOTES"
            ;;
    esac

    wear=""
    w=0
    [ -n "$lifea" ] && [ "$lifea" -gt "$w" ] && w=$lifea
    [ -n "$lifeb" ] && [ "$lifeb" -gt "$w" ] && w=$lifeb
    if [ "$w" -gt 0 ]; then
        wear=$((w * 10))
        [ "$wear" -gt 100 ] && wear=100
    fi

    if [ -z "$wear" ] && [ -z "$health" ]; then
        printf '&clear %s (%s): no usable eMMC health data\n\n' \
            "$devlabel" "$model" >> "$STATUS"
        continue
    fi

    # Share the graph namespace with SMART disks, retaining eMMC health
    # checks even when an alias or serial has already claimed the name.
    emit_data=yes
    if ! prev=$(claim_name "${name}" "${dev}" "${serial}"); then
        emit_data=no
        report_name_conflict "${name}" "${dev}" "${serial}" "${prev}"
    fi

    pairs=""
    accepted=""
    if [ -n "$wear" ]; then
        acc=""
        [ -z "${ACCEPTS}" ] || acc=$(accept_for "${serial}" wear)
        c=$(metric_color wear "$wear" "$acc")
        if [ "$c" != "green" ]; then
            devcolor=$(worst "$devcolor" "$c")
            printf '&%s %s: wear=%s%s\n' "$c" "$devlabel" "$wear" \
                "${acc:+ (accepted: ${acc})}" >> "$NOTES"
        fi
        [ -n "$acc" ] && accepted=" wear=$acc"
        pairs=" wear=$wear"
        if [ "${emit_data}" = yes ]; then
            printf '%s_wear : %s\n' "${name}" "${wear}" >> "${DATA}"
        fi
    fi

    {
        printf '&%s %s - %s' "$devcolor" "$devlabel" "$model"
        [ "$serial" != "-" ] && printf ' - S/N %s' "$serial"
        [ -n "$health" ] && printf ' - health: %s' "$health"
        printf '\n'
        [ -n "$pairs" ] && printf '    %s\n' "${pairs# }"
        [ -n "$accepted" ] && ANY_ACCEPTED=yes \
            && printf '    accepted (diskaccept): %s\n' "${accepted# }"
        printf '\n'
    } >> "$STATUS"

    OVERALL=$(worst "$OVERALL" "$devcolor")
done

# Carry forward the samples of devices that were not processed this run
# (standby, a transient smartctl error): a single miss must not throw
# away a whole window of history.
awk -v now="$NOW" -v ret="$((DWPD_WINDOW_HOURS * 7200))" '
    FILENAME == seenfile { seen[$1] = 1; next }
    $1 == "S" && !($2 in seen) {
        if ($4 !~ /^[0-9]+$/) next
        if (now - $4 < 0 || now - $4 > ret) next
        print
    }' seenfile="$SEEN" "$SEEN" "$OLDSTATE" >> "$NEWSTATE"

# Persist the samples (best effort - a read-only or missing $XYMONTMP
# only disables dwpdrecent, it must not break the report).
if [ -s "$NEWSTATE" ]; then
    # Reserve the temporary path exclusively; never follow a pre-created symlink.
    STATE_TMP=$(umask 077; mktemp "${STATEFILE}.XXXXXX") || STATE_TMP=""
    if [ -n "${STATE_TMP}" ]; then
        if ! cat "${NEWSTATE}" > "${STATE_TMP}" || ! mv "${STATE_TMP}" "${STATEFILE}"; then
            rm -f -- "${STATE_TMP}"
        fi
    fi
fi

{
    if [ -s "$NOTES" ]; then
        cat "$NOTES"
    else
        if [ "${OVERALL}" = clear ]; then
            printf 'No usable disk health measurements this poll\n'
        else
            printf 'All monitored disks are healthy'
            [ "${ANY_ACCEPTED}" = yes ] && printf ' or within accepted values'
            printf '\n'
        fi
    fi
    printf '\n'
    cat "$STATUS"
    printf 'Checked %s device(s), smartctl: %s' "$NDEV" "${SMARTCTL:-not found}"
    [ -n "$MMCLIST" ] && printf ', mmc: %s' "${MMC_UTILS:-not found}"
    printf '\n'
} > "$WORKDIR/final"

send_report "$OVERALL" "$WORKDIR/final" "$DATA"
exit "$?"
