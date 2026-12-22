#!/bin/sh
#
# opkg.sh -- Xymon client extension: opkg package update status
#
# Reports whether opkg-managed packages (OpenWrt/TurrisOS) have
# updates available - the opkg counterpart of the Debian
# hobbit-plugins "apt" check. Updates are yellow; an update matching
# a configurable list of security-relevant package patterns is red.
# The status text carries "updates : N" and "critical : N" lines
# (hidden in an HTML comment) for NCV graphing - see README.md.
#
# The package lists live in RAM on OpenWrt (/tmp) and are gone after
# every reboot, so by default this extension runs "opkg update"
# itself whenever the lists are missing or older than OPKG_MAXAGE
# hours (set OPKG_UPDATE=never to leave that to somebody else). A small
# state file remembers when that last worked.
#
# Hosts without opkg (Debian/EL/FreeBSD) report "clear".
#
# Configuration: environment variables and/or $XYMONHOME/etc/my-xymon-extensions/opkg.cfg
# (see the shipped opkg.cfg; the config file wins over the
# environment).

# Version: 1.2.0 (2026-12-22)

set -u

# Every number in a Xymon message must use a decimal point. awk formats
# floating point numbers according to LC_NUMERIC, so under a locale
# like de_DE the metrics would come out as "14,9" - which the server's
# NCV parser silently drops.
LC_ALL=C
export LC_ALL

# ----------------------------------------------------------------------
# Xymon environment (xymonlaunch or standalone/xymon-run.sh provide
# these; fallbacks allow running the script manually for testing:
# output then goes to stdout)
# ----------------------------------------------------------------------
XYMONHOME="${XYMONHOME:-${XYMONCLIENTHOME:-}}"
XYMONTMP="${XYMONTMP:-${TMPDIR:-/tmp}}"
MACHINE="${MACHINE:-$(uname -n | tr '.' ',')}"

# ----------------------------------------------------------------------
# Defaults -- every value can be set in the environment or in opkg.cfg
# ----------------------------------------------------------------------
OPKG_COLUMN="${OPKG_COLUMN:-opkg}"  # Xymon column name
OPKG_BIN="${OPKG_BIN:-}"            # empty: found via command -v
OPKG_UPDATE="${OPKG_UPDATE:-auto}"  # auto|never: run "opkg update"?
OPKG_MAXAGE="${OPKG_MAXAGE:-24}"    # hours before lists count as stale
OPKG_CRITICAL="${OPKG_CRITICAL:-dropbear* *openssl* *ssl* *tls* wpad* hostapd* dnsmasq* firewall* odhcpd* uhttpd* busybox* wireguard* curl* libcurl* wget*}"
OPKG_CONF="${OPKG_CONF:-/etc/opkg.conf}"
OPKG_LISTSDIR="${OPKG_LISTSDIR:-}"  # empty: lists_dir from OPKG_CONF
OPKG_TIMEOUT="${OPKG_TIMEOUT:-180}" # seconds for "opkg update", 0 = off
OPKG_RETRY="${OPKG_RETRY:-60}"      # longest wait after failed updates, minutes
OPKG_LIFETIME="${OPKG_LIFETIME:-30}" # minutes the status stays valid

# Own subdirectory since 0.20.0 ($XYMONHOME/etc is shared with the
# Xymon server and hobbit-plugins); the old place is the fallback.
CFGFILE="${OPKG_CFG:-}"
if [ -z "$CFGFILE" ] && [ -n "$XYMONHOME" ]; then
    CFGFILE="$XYMONHOME/etc/my-xymon-extensions/opkg.cfg"
    [ -f "$CFGFILE" ] || CFGFILE="$XYMONHOME/etc/opkg.cfg"
fi
if [ -n "$CFGFILE" ] && [ -r "$CFGFILE" ]; then
    # shellcheck disable=SC1090  # user config, sourced on purpose
    . "$CFGFILE"
fi
COLUMN="$OPKG_COLUMN"

# Non-numeric values would blow up the arithmetic below; fall back to
# the built-in defaults instead.
case "$OPKG_MAXAGE" in ''|*[!0-9]*) OPKG_MAXAGE=24 ;; esac
case "$OPKG_TIMEOUT" in ''|*[!0-9]*) OPKG_TIMEOUT=180 ;; esac
case "$OPKG_RETRY" in ''|*[!0-9]*) OPKG_RETRY=60 ;; esac
# 30 minutes is Xymon's own default: a plain "status" then.
case "$OPKG_LIFETIME" in
    ''|*[!0-9]*|0|30) LIFE="" ;;
    *) LIFE="+$OPKG_LIFETIME" ;;
esac

# ----------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------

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

# send_report <color> <summary> <body-file>
send_report() {
    if [ -n "${XYMON:-}" ] && [ -n "${XYMSRV:-}" ]; then
        "$XYMON" "$XYMSRV" "status${LIFE} ${MACHINE}.${COLUMN} $1 $(date) - $2

$(cat "$3")" || return 1
    else
        # No Xymon environment: print the message (manual test run)
        echo "status${LIFE} ${MACHINE}.${COLUMN} $1 $(date) - $2"
        echo ""
        cat "$3"
    fi
}

# ----------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------

WORKDIR=$(mktemp -d "${XYMONTMP}/opkg.XXXXXX") || exit 1
trap 'rm -rf "$WORKDIR"' EXIT INT TERM

clear_report() {
    printf '%s\n' "$1" > "$WORKDIR/status"
    send_report clear "update check not applicable" "$WORKDIR/status"
    exit "$?"
}

if [ -z "$OPKG_BIN" ]; then
    OPKG_BIN=$(command -v opkg || true)
fi
if [ -z "$OPKG_BIN" ] || [ ! -x "$OPKG_BIN" ]; then
    clear_report "opkg not found - this test monitors opkg package updates and only applies to opkg-based systems (OpenWrt/TurrisOS)."
fi

# Where opkg keeps the downloaded package lists: explicit setting,
# else the lists_dir option from opkg.conf ("lists_dir ext /path"),
# else the OpenWrt default, else the upstream opkg default.
if [ -z "$OPKG_LISTSDIR" ] && [ -r "$OPKG_CONF" ]; then
    OPKG_LISTSDIR=$(awk '$1 == "lists_dir" { d = $3 } END { if (d != "") print d }' "$OPKG_CONF")
fi
if [ -z "$OPKG_LISTSDIR" ]; then
    if [ -d /var/opkg-lists ]; then
        OPKG_LISTSDIR=/var/opkg-lists
    else
        OPKG_LISTSDIR=/var/lib/opkg/lists
    fi
fi

lists_present() {
    find "$OPKG_LISTSDIR" -type f -print 2>/dev/null | grep -q .
}

# feeds -> the configured feed names. OpenWrt opkg also honors the
# OPKG_CONF_DIR environment variable for its *.conf files.
feeds() {
    for f_conf in "${OPKG_CONF}" "${OPKG_CONF_DIR:-${OPKG_CONF%.conf}}"/*.conf; do
        if [ ! -f "${f_conf}" ] || [ ! -r "${f_conf}" ]; then
            continue
        fi
        awk 'NF >= 3 && ($1 == "src" || $1 == "src/gz") {
            gsub(/"/, "", $2); if ($2 != "") print $2
        }' "${f_conf}" || return 1
    done
}
feeds > "${WORKDIR}/feeds" || exit 1

# any_stale REF -> true if a list is not newer than REF. The list of a
# feed that is no longer configured does not count: "opkg update" never
# touches it again. Without configuration all files count as before.
any_stale() {
    find "$OPKG_LISTSDIR" -type f ! -newer "$1" -print > "$WORKDIR/old" 2>/dev/null || return 0
    awk '
        FILENAME == feedfile { feed[$0] = 1; known = 1; next }
        { name = $0; sub(/.*\//, "", name); sub(/\.sig$/, "", name) }
        !known || (name in feed) { stale = 1 }
        END { exit !stale }
    ' feedfile="$WORKDIR/feeds" "$WORKDIR/feeds" "$WORKDIR/old"
}

# What earlier runs did, in $XYMONTMP/opkg.<host>.state:
#   ok EPOCH     last successful "opkg update"
#   try EPOCH N  last failed one, and how many failed in a row
#   msg TEXT     its last lines
# The time of the download cannot be read from the lists: opkg fetches
# them with "wget", and GNU wget sets the date the file has on the
# server - for a release feed that is months ago, i.e. the lists would
# be stale right after the update, in every run. (The ctime would do,
# but OpenWrt's BusyBox has neither find -ctime nor stat.)
STATEFILE="${XYMONTMP}/opkg.${MACHINE}.state"
NOW=$(date +%s)

# state_time KEY -> its time, or 0. A time in the future (a router has no
# clock until NTP sets it) is as good as none.
state_time() {
    st_t=$(awk -v k="$1" '$1 == k && $2 ~ /^[0-9]+$/ { print $2; exit }' "$STATEFILE" 2>/dev/null)
    if [ -n "$st_t" ] && [ "$st_t" -le "$NOW" ]; then echo "$st_t"; else echo 0; fi
}
LAST_OK=$(state_time ok)
LAST_TRY=$(state_time try)
FAILS=0
: > "$WORKDIR/update.msg"
if [ "$LAST_TRY" -gt 0 ]; then
    FAILS=$(awk '$1 == "try" && $3 ~ /^[0-9]+$/ { print $3; exit }' "$STATEFILE")
    FAILS=${FAILS:-1}
    awk '/^msg / { print substr($0, 5) }' "$STATEFILE" > "$WORKDIR/update.msg"
fi

# save_state - best effort: without it only the waiting time is lost.
save_state() {
    ss_tmp=$(umask 077; mktemp "${STATEFILE}.XXXXXX") || return 0
    if ! {
        [ "$LAST_OK" -eq 0 ] || printf 'ok %s\n' "$LAST_OK"
        if [ "$LAST_TRY" -gt 0 ]; then
            printf 'try %s %s\n' "$LAST_TRY" "$FAILS"
            sed 's/^/msg /' "$WORKDIR/update.msg"
        fi
    } > "$ss_tmp" || ! mv "$ss_tmp" "$STATEFILE"; then
        rm -f -- "$ss_tmp"
    fi
}

# lists_state -> missing|incomplete|stale|fresh: no list at all, none for
# some of the configured feeds, too old, or fine. Age check without
# stat(1) (not portable): create a reference file OPKG_MAXAGE hours old
# and ask find -newer. Both date variants are tried - GNU and BusyBox
# take -d @epoch, FreeBSD takes -r epoch (in that order on purpose: GNU
# date -r means "mtime of file"). If no variant works, "stale" is the
# conservative answer.
lists_state() {
    if [ -s "${WORKDIR}/feeds" ]; then
        : > "${WORKDIR}/missing"
        ls_have=no
        while IFS= read -r ls_feed; do
            # A leftover signature is not a package list.
            if [ -f "${OPKG_LISTSDIR}/${ls_feed}" ] && [ -r "${OPKG_LISTSDIR}/${ls_feed}" ]; then
                ls_have=yes
            else
                printf '%s\n' "${ls_feed}" >> "${WORKDIR}/missing"
            fi
        done < "${WORKDIR}/feeds"
        if [ "$ls_have" = no ]; then
            echo missing
            return
        elif [ -s "${WORKDIR}/missing" ]; then
            echo incomplete
            return
        fi
    elif ! lists_present; then
        echo missing
        return
    fi
    # Every feed was downloaded by an "opkg update" of this extension less
    # than OPKG_MAXAGE hours ago, whatever date the files carry.
    if [ "$OPKG_MAXAGE" -eq 0 ] || [ $((LAST_OK + OPKG_MAXAGE * 3600)) -gt "$NOW" ]; then
        echo fresh
        return
    fi
    ls_cutoff=$((NOW - OPKG_MAXAGE * 3600))
    ls_stamp=$(date -d "@$ls_cutoff" +%Y%m%d%H%M.%S 2>/dev/null) \
        || ls_stamp=$(date -r "$ls_cutoff" +%Y%m%d%H%M.%S 2>/dev/null) \
        || ls_stamp=""
    if [ -z "$ls_stamp" ] || ! touch -t "$ls_stamp" "$WORKDIR/ref" 2>/dev/null; then
        echo stale
        return
    fi
    if any_stale "$WORKDIR/ref"; then
        echo stale
    else
        echo fresh
    fi
}

run_update() {
    if [ "$OPKG_TIMEOUT" -gt 0 ] && command -v timeout >/dev/null 2>&1; then
        timeout "$OPKG_TIMEOUT" "$OPKG_BIN" update
    else
        "$OPKG_BIN" update
    fi
}

# retry_minutes - how long to wait after FAILS failed updates in a row:
# 5, 10, 20 ... up to OPKG_RETRY minutes. "opkg update" always loads the
# lists of all feeds, so a feed that is gone for good must not make it
# run every 4 minutes; the short start is for a router whose uplink
# comes up after the first run.
retry_minutes() {
    rm_n=$FAILS
    rm_min=5
    while [ "$rm_n" -gt 1 ] && [ "$rm_min" -lt "$OPKG_RETRY" ]; do
        rm_min=$((rm_min * 2))
        rm_n=$((rm_n - 1))
    done
    [ "$rm_min" -le "$OPKG_RETRY" ] || rm_min=$OPKG_RETRY
    echo "$rm_min"
}

STATE=$(lists_state)
UPDATE_RAN=no

if [ "$STATE" != "fresh" ] && [ "$OPKG_UPDATE" = "auto" ] &&
   { [ "$FAILS" -eq 0 ] || [ $((LAST_TRY + $(retry_minutes) * 60)) -le "$NOW" ]; }; then
    UPDATE_RAN=yes
    fails_before=$FAILS
    run_update > "$WORKDIR/update.out" 2>&1
    rc=$?
    NOW=$(date +%s)
    if [ "$rc" -eq 0 ]; then
        LAST_OK=$NOW
        LAST_TRY=0
        FAILS=0
        : > "$WORKDIR/update.msg"
    else
        LAST_TRY=$NOW
        FAILS=$((FAILS + 1))
        tail -n 3 "$WORKDIR/update.out" > "$WORKDIR/update.msg"
        [ -s "$WORKDIR/update.msg" ] || echo "exit code $rc, no output" > "$WORKDIR/update.msg"
    fi
    STATE=$(lists_state)
    # Successful, but a list is not there: wait before the next try, too.
    if [ "$rc" -eq 0 ]; then
        case "$STATE" in missing|incomplete)
            LAST_TRY=$NOW
            FAILS=$((fails_before + 1))
            echo "exit code 0, but not all package lists are there" > "$WORKDIR/update.msg" ;;
        esac
    fi
    save_state
fi

NOTES="$WORKDIR/notes"
: > "$NOTES"
NOTECOLOR=green

if [ "$STATE" != "fresh" ] && [ "$OPKG_UPDATE" = "auto" ] && [ "$FAILS" -gt 0 ]; then
    un_age=$(((NOW - LAST_TRY) / 60))
    un_next=$(($(retry_minutes) - un_age))
    {
        printf '&yellow opkg update failed (%s time(s), last try %s minute(s) ago, next one in %s minute(s)) - the reported state may be outdated. Last lines:\n' \
            "$FAILS" "$un_age" "$un_next"
        sed 's/^/    /' "$WORKDIR/update.msg"
        printf '\n'
    } >> "$NOTES"
    NOTECOLOR=yellow
elif [ "$STATE" = "stale" ]; then
    printf '&yellow package lists are older than %s hour(s) and OPKG_UPDATE=never - the reported state may be outdated.\n\n' \
        "${OPKG_MAXAGE}" >> "${NOTES}"
    NOTECOLOR=yellow
fi

NEVERHINT='OPKG_UPDATE=never is set, so this extension does not download them itself.
Run "opkg update" (e.g. from cron) or set OPKG_UPDATE=auto.'

if [ "${STATE}" = missing ]; then
    {
        cat "$NOTES"
        printf '&yellow no opkg package lists found in %s - update status unknown.\n' "${OPKG_LISTSDIR}"
        [ "$OPKG_UPDATE" = "auto" ] || printf '\n%s\n' "$NEVERHINT"
    } > "$WORKDIR/final"
    send_report yellow "update status unknown" "$WORKDIR/final"
    exit "$?"
fi

# One feed without a list must not hide the updates of the others - a
# pending security update stays red. But "no updates" is no longer true.
if [ "${STATE}" = incomplete ]; then
    {
        printf '&yellow no package list for these configured feeds, their updates are missing below:\n'
        sort -u "${WORKDIR}/missing" | sed 's/^/    /'
        [ "$OPKG_UPDATE" = "auto" ] || printf '%s\n' "$NEVERHINT"
        printf '\n'
    } >> "$NOTES"
    NOTECOLOR=yellow
fi

if ! "$OPKG_BIN" list-upgradable > "$WORKDIR/raw" 2> "$WORKDIR/raw.err"; then
    {
        cat "$NOTES"
        printf '&yellow "opkg list-upgradable" failed - update status unknown. Last lines:\n'
        cat "$WORKDIR/raw" "$WORKDIR/raw.err" 2>/dev/null | tail -n 3 | sed 's/^/    /'
    } > "$WORKDIR/final"
    send_report yellow "update status unknown" "$WORKDIR/final"
    exit "$?"
fi

# Package lines look like "name - oldversion - newversion"; opkg mixes
# in noise like "Collected errors:" on stderr and informational lines
# that do not match the three-field format.
awk -F' - ' 'NF >= 3 { print $1 "|" $2 "|" $3 }' "$WORKDIR/raw" \
    | sort > "$WORKDIR/pkgs"

COUNT=0
CRIT=0
PKGLINES="$WORKDIR/pkglines"
: > "$PKGLINES"

while IFS='|' read -r p_name p_old p_new; do
    [ -n "$p_name" ] || continue
    COUNT=$((COUNT + 1))
    p_hit=""
    # Glob matching: expand OPKG_CRITICAL into words without pathname
    # expansion (patterns like *ssl* must not match files in $PWD).
    set -f
    # shellcheck disable=SC2086  # word splitting is intended
    for p_pat in $OPKG_CRITICAL; do
        # shellcheck disable=SC2254  # unquoted on purpose: glob match
        case "$p_name" in
            $p_pat) p_hit="$p_pat"; break ;;
        esac
    done
    set +f
    if [ -n "$p_hit" ]; then
        CRIT=$((CRIT + 1))
        printf '&red %s %s -> %s (matches critical pattern "%s")\n' \
            "$p_name" "$p_old" "$p_new" "$p_hit" >> "$PKGLINES"
    else
        printf '&yellow %s %s -> %s\n' \
            "$p_name" "$p_old" "$p_new" >> "$PKGLINES"
    fi
done < "$WORKDIR/pkgs"

if [ "$CRIT" -gt 0 ]; then
    COLOR=red
elif [ "$COUNT" -gt 0 ]; then
    COLOR=yellow
else
    COLOR=green
fi
COLOR=$(worst "$COLOR" "$NOTECOLOR")

if [ "$COUNT" -gt 0 ]; then
    SUMMARY="$COUNT update(s) available ($CRIT critical)"
elif [ "$STATE" = incomplete ]; then
    SUMMARY="no updates found"
else
    SUMMARY="packages up to date"
fi
[ "$STATE" != incomplete ] || SUMMARY="$SUMMARY, package lists incomplete"

if [ "$STATE" = incomplete ]; then
    LISTSNOTE="incomplete"
elif [ "$UPDATE_RAN" = "yes" ] && [ "$FAILS" -eq 0 ]; then
    LISTSNOTE="refreshed by this run"
elif [ "$OPKG_MAXAGE" -eq 0 ]; then
    LISTSNOTE="age check disabled"
elif [ "$STATE" = "stale" ]; then
    LISTSNOTE="possibly stale"
else
    LISTSNOTE="updated within the last $OPKG_MAXAGE hour(s)"
fi

{
    cat "$NOTES"
    if [ "$COUNT" -gt 0 ]; then
        cat "$PKGLINES"
        printf '\n%s package(s) can be upgraded, %s security-relevant.\n' \
            "$COUNT" "$CRIT"
    elif [ "$STATE" = incomplete ]; then
        printf '&clear no updates in the package lists that are there\n'
    else
        printf '&green all packages are up to date\n'
    fi
    printf '\nPackage lists: %s (%s)\n' "$OPKG_LISTSDIR" "$LISTSNOTE"
    printf 'Critical patterns: %s\n' "$OPKG_CRITICAL"
    # A count without some of the feeds is no value for the graph.
    if [ "$STATE" != incomplete ]; then
        printf '\n<!--\n'
        printf 'updates : %s\n' "$COUNT"
        printf 'critical : %s\n' "$CRIT"
        printf '%s\n' '-->'
    fi
} > "$WORKDIR/final"

send_report "$COLOR" "$SUMMARY" "$WORKDIR/final"
exit "$?"
