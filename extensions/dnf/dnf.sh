#!/bin/sh
#
# dnf.sh -- Xymon client extension: dnf package update status
#
# Reports whether a dnf-managed host (Rocky Linux, RHEL, AlmaLinux,
# ...) has package updates pending - the dnf counterpart of the "apt"
# check from Debian's hobbit-plugins. It reads the system's package
# metadata cache instead of refreshing it.
#
#   * no enabled package repository                        -> yellow
#   * repository metadata missing or older than DNF_MAXAGE -> yellow
#   * security updates, by the severity of their advisories:
#     critical/important -> red, moderate/low/unknown -> yellow
#   * other updates                                        -> yellow
#   * the running kernel is older than an installed kernel
#     security update (reboot pending)                     -> yellow
#
# Every color can be changed in dnf.cfg. The status text starts with
# an overview of all findings, so that a Xymon alert mail shows them
# in its first lines; the package lists follow below.
#
# Program flow:
#   1. defaults -> config file -> dnf binary (none: report clear)
#   2. dnf -C --version               -> dnf5 is not supported: clear
#   3. dnf -C repolist --enabled      -> enabled repositories
#      (none: report yellow)
#   4. mtime of the cached primary metadata per repository, straight
#      from the cache directory -> age, compared with DNF_MAXAGE; a
#      repository without it makes the result incomplete
#   5. rpm -qa                        -> newest package installation
#      dnf -C check-update            -> packages with updates, and
#      dnf's own "Security: kernel ..." lines (reboot pending) -
#      or, while nothing they depend on has changed, the answers of
#      steps 5 and 6 from a run at most DNF_REUSE minutes ago
#   6. only if there are updates:
#      dnf -C updateinfo summary --updates --security
#                                     -> advisory counts per severity
#      dnf -C updateinfo list --updates --security
#                                     -> advisories per package
#      dnf -C updateinfo list --updates --security --with-cve
#                                     -> CVEs per package
#   7. status message (worst color wins; overview first) that ends
#      with the graphed values in a hidden block - the update counts
#      only if every repository has cached metadata (SPLITNCV on the
#      server, see server/README.md)
#
# Why "-C" (cache only) on every call: dnf keeps one metadata cache
# per user. Without -C the xymon user would download its own copy of
# all repository metadata into /var/tmp/dnf-<user>-*, on every host
# and again whenever it expires. With -C an unprivileged user reads
# the system cache in /var/cache/dnf instead (dnf(8), "--cacheonly"),
# which root keeps current - on EL through dnf-makecache.timer.
# Step 4 notices when nobody refreshes that cache any more.
#
# With repo_gpgcheck=1 dnf verifies the cached metadata again on every
# load. If this user has no access to the key root imported, dnf
# downloads the key in spite of -C and asks whether to trust it.
# --assumeno declines, but the repository stays unusable, and a key
# server that does not answer still blocks dnf until DNF_TIMEOUT. For
# the repositories the admin lists in DNF_NO_REPO_GPGCHECK the check is
# therefore left to root's dnf, which made it when it filled the cache.
# All other signature checks stay as configured. A repository that dnf
# cannot load is reported and left out: it must neither disappear from
# the counts without a word nor hide the updates of the others.
#
# Why the mtime in step 4: libdnf takes the age of a repository from
# the mtime of its cached primary metadata and touches that file - and
# only that one - on every successful refresh, also when the metadata
# did not change (verified with dnf 4.20 on Rocky Linux 10). That is
# the value behind dnf's "Last metadata expiration check" line - which
# only reports the freshest repository, so a single repository that
# stopped refreshing would stay hidden behind it.
#
# Hosts without dnf (Debian/Ubuntu, FreeBSD, OpenWrt) report "clear".
#
# Configuration: environment variables and/or
# $XYMONHOME/etc/my-xymon-extensions/dnf.cfg (see the shipped dnf.cfg;
# the config file wins over the environment).

# Version: 1.3.2 (2026-12-24)

set -u

# dnf's output is parsed below and must not depend on the locale; the
# graphed values need a decimal point in every locale.
LC_ALL=C
export LC_ALL
START=$(date +%s)

# ----------------------------------------------------------------------
# Xymon environment (xymonlaunch or standalone/xymon-run.sh provide
# these; fallbacks allow running the script manually for testing:
# output then goes to stdout)
# ----------------------------------------------------------------------
XYMONHOME="${XYMONHOME:-${XYMONCLIENTHOME:-}}"
XYMONTMP="${XYMONTMP:-${TMPDIR:-/tmp}}"
MACHINE="${MACHINE:-$(uname -n | tr '.' ',')}"

# ----------------------------------------------------------------------
# Defaults -- every value can be set in the environment or in dnf.cfg
# ----------------------------------------------------------------------
DNF_COLUMN="${DNF_COLUMN:-dnf}"                 # Xymon column name
DNF_BIN="${DNF_BIN:-}"                          # empty: command -v dnf
DNF_CACHEDIR="${DNF_CACHEDIR:-/var/cache/dnf}"  # dnf's system cache
DNF_MAXAGE="${DNF_MAXAGE:-72}"                  # hours; 0 = no age check
DNF_TIMEOUT="${DNF_TIMEOUT:-120}"               # seconds per dnf call
DNF_LIFETIME="${DNF_LIFETIME:-30}"              # status validity, minutes
DNF_NO_REPO_GPGCHECK="${DNF_NO_REPO_GPGCHECK:-}"  # repo ids: repo_gpgcheck=0
DNF_RETRY_DELAY="${DNF_RETRY_DELAY:-5}"         # seconds; 0 = no second try
DNF_UPDATES_COLOR="${DNF_UPDATES_COLOR:-yellow}"  # non-security updates
DNF_SEC_CRITICAL_COLOR="${DNF_SEC_CRITICAL_COLOR:-red}"
DNF_SEC_IMPORTANT_COLOR="${DNF_SEC_IMPORTANT_COLOR:-red}"
DNF_SEC_MODERATE_COLOR="${DNF_SEC_MODERATE_COLOR:-yellow}"
DNF_SEC_LOW_COLOR="${DNF_SEC_LOW_COLOR:-yellow}"
DNF_SEC_UNKNOWN_COLOR="${DNF_SEC_UNKNOWN_COLOR:-yellow}"
DNF_REBOOT_COLOR="${DNF_REBOOT_COLOR:-yellow}"  # or "off": no check
DNF_SHOW_CVES="${DNF_SHOW_CVES:-no}"            # yes: list every CVE id
DNF_OSRELEASE="${DNF_OSRELEASE:-/etc/os-release}"
DNF_REUSE="${DNF_REUSE:-60}"                    # minutes; 0 = always ask dnf
DNF_REUSE_WATCH="${DNF_REUSE_WATCH:-/etc/dnf /etc/yum.repos.d /etc/distro.repos.d /var/lib/rpm /usr/lib/sysimage/rpm}"
DNF_BOOTID="${DNF_BOOTID:-/proc/sys/kernel/random/boot_id}"
DNF_INSTALL_AGE="${DNF_INSTALL_AGE:-yes}"       # days since the last installation
DNF_RPM_BIN="${DNF_RPM_BIN:-}"                  # empty: command -v rpm

# Own subdirectory since 0.20.0 ($XYMONHOME/etc is shared with the
# Xymon server and hobbit-plugins); the old place is the fallback all
# extensions share, although dnf.cfg itself never lived there.
CFGFILE="${DNF_CFG:-}"
if [ -z "$CFGFILE" ] && [ -n "$XYMONHOME" ]; then
    CFGFILE="$XYMONHOME/etc/my-xymon-extensions/dnf.cfg"
    [ -f "$CFGFILE" ] || CFGFILE="$XYMONHOME/etc/dnf.cfg"
fi
if [ -n "$CFGFILE" ] && [ -r "$CFGFILE" ]; then
    # shellcheck disable=SC1090  # user config, sourced on purpose
    . "$CFGFILE"
fi
COLUMN="${DNF_COLUMN}"

# decimal_or_default <value> <default> -- normalize leading zeroes so
# the shell does not treat decimal settings as octal. Reject values
# outside the range of a signed 32-bit integer.
decimal_or_default() {
    case "${1}" in
        ''|*[!0-9]*) printf '%s' "${2}"; return ;;
    esac
    dd_value=$(printf '%s\n' "${1}" | sed 's/^0*//; s/^$/0/')
    if [ "${dd_value}" -le 2147483647 ] 2>/dev/null; then
        printf '%s' "${dd_value}"
    else
        printf '%s' "${2}"
    fi
}
DNF_MAXAGE=$(decimal_or_default "${DNF_MAXAGE}" 72)
DNF_TIMEOUT=$(decimal_or_default "${DNF_TIMEOUT}" 120)
DNF_LIFETIME=$(decimal_or_default "${DNF_LIFETIME}" 30)
DNF_REUSE=$(decimal_or_default "${DNF_REUSE}" 60)
DNF_RETRY_DELAY=$(decimal_or_default "${DNF_RETRY_DELAY}" 5)
[ "${DNF_LIFETIME}" -ne 0 ] || DNF_LIFETIME=30

# valid_color <value> <default> -> the value if it is a color a finding
# may have, else the default. "green" keeps a finding in the report
# without changing the column.
valid_color() {
    case "${1}" in
        red|yellow|green) printf '%s' "${1}" ;;
        *) printf '%s' "${2}" ;;
    esac
}
DNF_UPDATES_COLOR=$(valid_color "${DNF_UPDATES_COLOR}" yellow)
DNF_SEC_CRITICAL_COLOR=$(valid_color "${DNF_SEC_CRITICAL_COLOR}" red)
DNF_SEC_IMPORTANT_COLOR=$(valid_color "${DNF_SEC_IMPORTANT_COLOR}" red)
DNF_SEC_MODERATE_COLOR=$(valid_color "${DNF_SEC_MODERATE_COLOR}" yellow)
DNF_SEC_LOW_COLOR=$(valid_color "${DNF_SEC_LOW_COLOR}" yellow)
DNF_SEC_UNKNOWN_COLOR=$(valid_color "${DNF_SEC_UNKNOWN_COLOR}" yellow)
case "${DNF_REBOOT_COLOR}" in
    off) ;;
    *) DNF_REBOOT_COLOR=$(valid_color "${DNF_REBOOT_COLOR}" yellow) ;;
esac

# The whole status travels as ONE command line argument to $XYMON, and
# Linux limits a single argument to 128 KiB (MAX_ARG_STRLEN). A host
# that is hundreds of updates behind must not lose its report to that,
# so the text is cut at this many bytes - the overview comes first and
# always survives.
MAXBYTES=100000

# ----------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------

# is_yes <value> -> true for the usual affirmative config spellings
is_yes() {
    case "${1:-}" in
        1|y|Y|yes|Yes|YES|true|True|TRUE|on|On|ON) return 0 ;;
    esac
    return 1
}

# raise <color> -- make <color> the column color if it is worse
raise() {
    case "${1}" in
        red) WORST=red ;;
        yellow) [ "${WORST}" = red ] || WORST=yellow ;;
    esac
}

# send_report <color> <status-body-file> -- the status, followed by
# the hidden block with the graphed values (none for "clear": the test
# does not apply, so there is nothing to graph)
send_report() {
    {
        cat "${2}"
        [ "${1}" = clear ] || metrics_block
    } > "${WORKDIR}/message" || return 1
    if [ -n "${XYMON:-}" ] && [ -n "${XYMSRV:-}" ]; then
        "${XYMON}" "${XYMSRV}" "status+${DNF_LIFETIME} ${MACHINE}.${COLUMN} ${1} $(date) - dnf: ${SUMMARY:-${1}}

$(cat "${WORKDIR}/message")" || return 1
    else
        # No Xymon environment: print the message (manual test run)
        echo "status+${DNF_LIFETIME} ${MACHINE}.${COLUMN} ${1} $(date) - dnf: ${SUMMARY:-${1}}"
        echo ""
        cat "${WORKDIR}/message"
    fi
}

# hours <seconds> -> hours with one decimal, in integer arithmetic
hours() {
    h_tenths=$(( ${1} * 10 / 3600 ))
    printf '%s.%s' "$(( h_tenths / 10 ))" "$(( h_tenths % 10 ))"
}

# metric <name> <value> -- one "name : value" line, nothing if the
# value is unknown (empty)
metric() {
    [ -z "${2}" ] || printf '%s : %s\n' "${1}" "${2}"
}

# metrics_block -- the graphed values as "name : value" lines inside an
# HTML comment: invisible on the status page, but read by xymond_rrd's
# NCV parser (xymond/rrd/do_ncv.c); "<!-- ncv_end -->" stops parsing.
# The server stores each name in its own RRD file (SPLITNCV_dnf).
# Unknowns are not sent as zero. A missing update makes a graph gap
# only when the interval between known values exceeds the heartbeat.
metrics_block() {
    mb_now=$(date +%s)
    mb_run=$((mb_now - START))
    [ "${mb_run}" -ge 0 ] || mb_run=0
    mb_install=""
    if [ -n "${INSTALLTIME}" ]; then
        mb_install=$(awk -v n="${mb_now}" -v t="${INSTALLTIME}" \
            'BEGIN { d = (n - t) / 86400; if (d < 0) d = 0; printf "%.2f", d }')
    fi
    printf '<!--\n'
    if [ "${M_COUNTS}" = yes ]; then
        metric updates "${NUPDATES}"
        metric security "${NSEC}"
        metric other "${NOTHER}"
        metric critical "${N_CRITICAL}"
        metric important "${N_IMPORTANT}"
        metric moderate "${N_MODERATE}"
        metric low "${N_LOW}"
        metric unknown "${N_UNKNOWN}"
        metric cves "${NCVES}"
        metric pkgcritical "${P_CRITICAL}"
        metric pkgimportant "${P_IMPORTANT}"
        metric pkgmoderate "${P_MODERATE}"
        metric pkglow "${P_LOW}"
        metric pkgunknown "${P_UNKNOWN}"
    fi
    metric reboot "${M_REBOOT}"
    metric repos "${M_REPOS}"
    metric repoproblems "${M_REPOPROBLEMS}"
    metric agemin "${M_AGEMIN}"
    metric agemax "${M_AGEMAX}"
    metric maxage "${M_MAXAGE}"
    metric installage "${mb_install}"
    metric reused "${M_REUSED}"
    metric runtime "${mb_run}"
    printf '%s\n' '-->' '<!-- ncv_end -->'
}

# ----------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------

# One spelling for the awk program that prints the package list.
if is_yes "${DNF_SHOW_CVES}"; then DNF_SHOW_CVES=yes; else DNF_SHOW_CVES=no; fi
if is_yes "${DNF_INSTALL_AGE}"; then DNF_INSTALL_AGE=yes; else DNF_INSTALL_AGE=no; fi
if [ "${DNF_INSTALL_AGE}" = yes ] && [ -z "${DNF_RPM_BIN}" ]; then
    DNF_RPM_BIN=$(command -v rpm || true)
fi

WORKDIR=$(mktemp -d "${XYMONTMP}/dnf.XXXXXX") || exit 1
trap 'rm -rf "${WORKDIR}"' EXIT INT TERM

STATUS="${WORKDIR}/status"
REPOTXT="${WORKDIR}/repotxt"      # one line per repository
PROBLEMS="${WORKDIR}/problems"    # overview lines about repositories
: > "${REPOTXT}"
: > "${PROBLEMS}"
SUMMARY=""
WORST=green

# The graphed values (metrics_block): empty means not known (yet).
M_COUNTS=no         # yes: NUPDATES ... P_UNKNOWN are complete
M_REBOOT=""
M_REPOS=""
M_REPOPROBLEMS=""
M_AGEMIN=""
M_AGEMAX=""
M_MAXAGE=""
M_REUSED=""
INSTALLTIME=""      # epoch of the newest package installation
NOGPG_OPTS=""       # dnf options built from DNF_NO_REPO_GPGCHECK
NOGPG_IDS=""        # its valid entries
KEY_IDS=""          # repositories whose metadata could not be verified

# The text of the status is for people only and sits between the
# ncv_skip markers: xymond_rrd's NCV parser treats both ":" and "=" as
# a name/value separator, so a line like "Security updates: 3" would
# otherwise end up in an RRD. The values for the graphs follow it in a
# hidden block (metrics_block).

# short_report <color> <summary> <text> -- a report without package
# lists, for "not applicable" (clear: no values at all) and "no
# repository" (only the values known by then).
short_report() {
    SUMMARY="${2}"
    {
        printf '<!-- ncv_skipstart -->\n'
        printf '%s\n' "${3}"
        printf '<!-- ncv_skipend -->\n'
    } > "${STATUS}"
    send_report "${1}" "${STATUS}"
    exit "$?"
}

# call_dnf <name> <dnf arguments...> -- run one cache-only dnf command;
# stdout goes to $WORKDIR/<name>.out, stderr to $WORKDIR/<name>.err, the
# command line to $WORKDIR/<name>.cmd. Returns dnf's exit code (124:
# timeout(1) killed it). No question is ever answered, so stdin is
# closed in addition to --assumeno.
call_dnf() {
    cd_name=${1}
    shift
    case "${cd_name}" in
        check|summary|list|cve)
            # These load repositories. Only the ones already reported as
            # unusable are left out; with skip_if_unavailable=1 dnf would
            # drop any other without a word.
            set -- '--setopt=*.skip_if_unavailable=0' "$@"
            set -f    # a repository pattern is for dnf, not for the shell
            # shellcheck disable=SC2086  # the options contain no blanks
            set -- ${NOGPG_OPTS} "$@"
            set +f
            while IFS= read -r cd_repo; do
                set -- "--disablerepo=${cd_repo}" "$@"
            done < "${WORKDIR}/missing"
            ;;
    esac
    [ "${cd_name}" = version ] || set -- --assumeno "$@"
    set -- -C "$@"
    printf 'dnf %s\n' "$*" > "${WORKDIR}/${cd_name}.cmd"
    if [ "${DNF_TIMEOUT}" -gt 0 ] && command -v timeout >/dev/null 2>&1; then
        timeout "${DNF_TIMEOUT}" "${DNF_BIN}" "$@" < /dev/null \
            > "${WORKDIR}/${cd_name}.out" 2> "${WORKDIR}/${cd_name}.err"
    else
        "${DNF_BIN}" "$@" < /dev/null \
            > "${WORKDIR}/${cd_name}.out" 2> "${WORKDIR}/${cd_name}.err"
    fi
}

# key_problem <name> -> true if dnf tried to import a key or reported a
# signature verification error.
key_problem() {
    grep -Eiq '^[[:space:]]*Importing GPG key |GPG signature verification (error|failed)' \
        "${WORKDIR}/${1}.err" 2>/dev/null
}

# no_cache <name> -> true if dnf found no cache for a repository
no_cache() {
    grep -q "Cache-only enabled but no cache for '" "${WORKDIR}/${1}.err" 2>/dev/null
}

# failed_repo <name> -> the repository dnf could not load (messages of
# libdnf, Repo::Impl::load(), and dnf/base.py)
failed_repo() {
    sed -n -e "s/.*no cache for '\([^']*\)'.*/\1/p" \
        -e "s/.*metadata for repo '\([^']*\)'.*/\1/p" \
        -e "s/.*oading repository '\([^']*\)'.*/\1/p" \
        -e "s/.*oading repo '\([^']*\)'.*/\1/p" "${WORKDIR}/${1}.err" | head -n 1
}

# key_hint -- what to do about the repositories in KEY_IDS, whose
# metadata this user cannot verify
key_hint() {
    printf '\nThe metadata of %s is signed (repo_gpgcheck=1). Without access to the\n' "${KEY_IDS}"
    printf 'key root imported, dnf downloads it on every run and asks whether to trust it.\n'
    printf 'Either let this user read the key ring (%s/REPOSITORY-*/pubring),\n' "${DNF_CACHEDIR}"
    printf 'or let this test read the metadata without checking it again, in dnf.cfg:\n'
    printf '    DNF_NO_REPO_GPGCHECK="%s"\n' "${NOGPG_IDS:+${NOGPG_IDS} }${KEY_IDS}"
}

# exclude_repo <repository> <name> -- go on without a repository dnf
# could not load during query <name>, and say so: its updates are
# unknown, but it must not hide the updates of all the others.
exclude_repo() {
    printf '%s\n' "${1}" >> "${WORKDIR}/missing"
    grep -Fxv -e "${1}" "${WORKDIR}/present" > "${WORKDIR}/present.new" || :
    mv "${WORKDIR}/present.new" "${WORKDIR}/present"
    awk -v id="${1}" '$2 == id { sub(/^&[a-z]+/, "\\&yellow"); $0 = $0 " - cannot be loaded" } { print }' \
        "${REPOTXT}" > "${REPOTXT}.new" && mv "${REPOTXT}.new" "${REPOTXT}"
    {
        printf '&yellow Repository %s: dnf cannot load its cached metadata - its updates are unknown\n' "${1}"
        if key_problem "${2}"; then
            KEY_IDS="${KEY_IDS:+${KEY_IDS} }${1}"
            printf '    signed metadata (repo_gpgcheck=1), and this user has no access to the key\n'
        else
            grep -v '^[[:space:]]*$' "${WORKDIR}/${2}.err" | tail -n 1 | sed 's/^/    /'
        fi
    } >> "${PROBLEMS}"
    raise yellow
    NNOCACHE=$((NNOCACHE + 1))
    NREPOPROBLEMS=$((NREPOPROBLEMS + 1))
    M_REPOPROBLEMS=${NREPOPROBLEMS}
    # Nothing that the reuse key covers changes when the reason is gone.
    DNF_REUSE=0
}

# run_dnf <name> <dnf arguments...> -- call_dnf until it succeeds or
# fails for a reason that is not one repository:
# - no cache for a repository whose files step 4 had just seen: a refresh
#   by root deletes the old metadata before it moves the new files into
#   place (libdnf, Repo::Impl::fetch()). Wait and try again, once per
#   repository.
# - otherwise leave that repository out. The last one stays, so that the
#   report shows dnf's error.
run_dnf() {
    while :; do
        call_dnf "$@"
        rd_rc=$?
        case "${rd_rc}" in 0|100|124) return "${rd_rc}" ;; esac
        [ -f "${WORKDIR}/present" ] || return "${rd_rc}"
        rd_repo=$(failed_repo "${1}")
        if [ -z "${rd_repo}" ] || ! grep -Fxq -e "${rd_repo}" "${WORKDIR}/present"; then
            return "${rd_rc}"
        fi
        if [ "${DNF_RETRY_DELAY}" -gt 0 ] && no_cache "${1}" && ! key_problem "${1}" &&
           ! grep -Fxq -e "${rd_repo}" "${WORKDIR}/waited"; then
            printf '%s\n' "${rd_repo}" >> "${WORKDIR}/waited"
            sleep "${DNF_RETRY_DELAY}" || return "${rd_rc}"
            continue
        fi
        [ "$(wc -l < "${WORKDIR}/present" | tr -d ' ')" -gt 1 ] || return "${rd_rc}"
        exclude_repo "${rd_repo}" "${1}"
    done
}

# query_install_time -- set INSTALLTIME to the newest installation time
# in the rpm database (epoch seconds), or leave it empty. "gpg-pubkey"
# entries are imported signing keys, not packages. Any failure only
# costs this one value.
query_install_time() {
    INSTALLTIME=""
    [ "${DNF_INSTALL_AGE}" = yes ] || return 0
    [ -n "${DNF_RPM_BIN}" ] && [ -x "${DNF_RPM_BIN}" ] || return 0
    if [ "${DNF_TIMEOUT}" -gt 0 ] && command -v timeout >/dev/null 2>&1; then
        timeout "${DNF_TIMEOUT}" "${DNF_RPM_BIN}" -qa --qf '%{NAME} %{INSTALLTIME}\n' \
            > "${WORKDIR}/rpm.out" 2>/dev/null
    else
        "${DNF_RPM_BIN}" -qa --qf '%{NAME} %{INSTALLTIME}\n' \
            > "${WORKDIR}/rpm.out" 2>/dev/null
    fi || return 0
    INSTALLTIME=$(awk '$1 != "gpg-pubkey" && NF == 2 && $2 ~ /^[0-9]+$/ && $2 + 0 > max { max = $2 + 0 }
        END { if (max > 0) printf "%.0f\n", max }' "${WORKDIR}/rpm.out")
}

# fail_report <name> <exit-code> <command> [reason] -- dnf output is unusable, so
# what is pending is unknown: yellow, with dnf's own error message and
# whatever is already known about the repositories.
fail_report() {
    SUMMARY="update status unknown"
    {
        printf '<!-- ncv_skipstart -->\n'
        fr_cmd="dnf ${3}"
        if [ -n "${4:-}" ]; then
            printf '&yellow "%s": %s - update status unknown. Last lines:\n' "${fr_cmd}" "${4}"
        elif [ "${2}" -eq 124 ]; then
            printf '&yellow "%s" did not finish within %s second(s) - update status unknown.\n' \
                "${fr_cmd}" "${DNF_TIMEOUT}"
        else
            printf '&yellow "%s" failed (exit code %s) - update status unknown. Last lines:\n' \
                "${fr_cmd}" "${2}"
        fi
        cat "${WORKDIR}/${1}.err" "${WORKDIR}/${1}.out" 2>/dev/null \
            | grep -v '^[[:space:]]*$' | tail -n 5 | sed 's/^/    /'
        [ ! -s "${WORKDIR}/${1}.cmd" ] || sed 's/^/    Command: /' "${WORKDIR}/${1}.cmd"
        cat "${PROBLEMS}"
        [ ! -s "${WORKDIR}/cfgproblems" ] || cat "${WORKDIR}/cfgproblems"
        if key_problem "${1}"; then
            fr_repo=$(failed_repo "${1}")
            KEY_IDS="${KEY_IDS:+${KEY_IDS} }${fr_repo:-REPOSITORY}"
            key_hint
        else
            printf '\nThis test reads dnf'"'"'s system cache in %s. If a repository cache is missing, run\n' "${DNF_CACHEDIR}"
            printf '"dnf makecache" as root and check that dnf-makecache.timer is enabled.\n'
            if [ "${2}" -eq 124 ]; then
                printf 'DNF may also be waiting to retrieve the signing key of a repository with\n'
                printf 'repo_gpgcheck=1: see DNF_NO_REPO_GPGCHECK in dnf.cfg.\n'
            fi
        fi
        if [ -s "${REPOTXT}" ]; then
            printf '\nRepositories:\n'
            cat "${REPOTXT}"
        fi
        printf '<!-- ncv_skipend -->\n'
    } > "${STATUS}"
    send_report yellow "${STATUS}"
    exit "$?"
}

# --- 1. the dnf binary -------------------------------------------------
if [ -z "${DNF_BIN}" ]; then
    DNF_BIN=$(command -v dnf || true)
fi
if [ -z "${DNF_BIN}" ] || [ ! -x "${DNF_BIN}" ]; then
    short_report clear "update check not applicable" \
        "dnf not found - this test monitors dnf package updates and only applies to dnf-based systems (Rocky Linux, RHEL, AlmaLinux, ...)."
fi

# --- 2. dnf generation -------------------------------------------------
# dnf5 (Fedora 41 and later) is a rewrite with other commands
# ("advisory" instead of "updateinfo") and another cache layout; its
# output would be misread here, so say so instead of guessing.
run_dnf version --version
RC=$?
[ "${RC}" -eq 0 ] || fail_report version "${RC}" "--version"
DNF_VERSION=$(head -n 1 "${WORKDIR}/version.out")
case "${DNF_VERSION}" in
    dnf5*|[5-9].*|[1-9][0-9].*)
        short_report clear "update check not applicable" \
            "This test supports dnf 4 (EL8, EL9, EL10); found: ${DNF_VERSION}. dnf5 is not supported yet."
        ;;
esac

# The repositories whose metadata signature is not checked again. An
# unknown one is no error (one dnf.cfg can serve hosts with different
# repositories); dnf ignores it.
set -f
for o_repo in ${DNF_NO_REPO_GPGCHECK}; do
    case "${o_repo}" in
        *[!A-Za-z0-9_.:*?-]*)
            raise yellow
            printf '&yellow dnf.cfg: ignored "%s" in DNF_NO_REPO_GPGCHECK - expected repository ids separated by blanks\n' \
                "${o_repo}" >> "${WORKDIR}/cfgproblems" ;;
        *)
            NOGPG_OPTS="${NOGPG_OPTS:+${NOGPG_OPTS} }--setopt=${o_repo}.repo_gpgcheck=0"
            NOGPG_IDS="${NOGPG_IDS:+${NOGPG_IDS} }${o_repo}" ;;
    esac
done
set +f

OSNAME=""
if [ -r "${DNF_OSRELEASE}" ]; then
    OSNAME=$(sed -n 's/^PRETTY_NAME="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "${DNF_OSRELEASE}" | head -n 1)
fi

# --- 3. enabled repositories -------------------------------------------
# "repolist" does not load any metadata, so it also works when the
# cache of a repository is missing - which step 4 then reports by name.
run_dnf repolist -q repolist --enabled
RC=$?
[ "${RC}" -eq 0 ] || fail_report repolist "${RC}" "repolist --enabled"

# "repo id   repo name" header, then one line per repository
awk '$1 == "repo" && $2 == "id" { next }
     NF >= 1 { id = $1; name = $0; sub(/^[^ \t]+[ \t]*/, "", name)
               print id "|" name }' \
    "${WORKDIR}/repolist.out" > "${WORKDIR}/repos"

NREPOS=$(wc -l < "${WORKDIR}/repos" | tr -d ' ')
M_REPOS=${NREPOS}
M_MAXAGE=${DNF_MAXAGE}
if [ "${NREPOS}" -eq 0 ]; then
    short_report yellow "no enabled package repository" \
        "&yellow No package repository is enabled on this host, so no update can be found - neither a security update nor any other.
Check the files in /etc/yum.repos.d (\"dnf repolist --all\" lists the disabled repositories)."
fi

# --- 4. age of the cached metadata -------------------------------------
# Cache directories are named <repo id>-<16 hex digits>; a repository
# whose URL changed leaves an older directory behind, so the freshest
# of all matching directories counts. Within a directory only the
# primary metadata counts, as for libdnf: other files are fetched on
# demand ("dnf provides" downloads the file lists) and would make a
# cache look fresh that no refresh has touched for weeks.
# "date -r FILE" prints the mtime with GNU coreutils, BusyBox and
# FreeBSD alike.
NOW=$(date +%s)
NSTALE=0
NNOCACHE=0
AGEMIN=""
AGEMAX=""

# The manual fallback may be a shared /tmp. Only keep persistent
# answers in a directory owned by this uid and writable by it alone.
if [ "${DNF_REUSE}" -gt 0 ]; then
    if [ -z "$(find -H "${XYMONTMP}" -prune -type d -user "$(id -u)" ! -perm -0020 ! -perm -0002 -print 2>/dev/null)" ] ||
       ! reuse_boot=$(cat "${DNF_BOOTID}" 2>/dev/null) || [ -z "${reuse_boot}" ]; then
        DNF_REUSE=0
    fi
fi
: > "${WORKDIR}/fingerprint"
: > "${WORKDIR}/missing"
: > "${WORKDIR}/present"
: > "${WORKDIR}/waited"
while IFS='|' read -r r_id r_name; do
    [ -n "${r_id}" ] || continue
    r_newest=""
    for r_dir in "${DNF_CACHEDIR}/${r_id}"-*; do
        [ -d "${r_dir}/repodata" ] || continue
        r_suffix=${r_dir#"${DNF_CACHEDIR}/${r_id}-"}
        case "${r_suffix}" in ''|*[!0-9a-f]*) continue ;; esac
        [ "${#r_suffix}" -eq 16 ] || continue
        # The small repository index also covers updateinfo: an advisory
        # can change without replacing the primary package list. Requery
        # if the index's detached signature changes or disappears, too.
        if [ "${DNF_REUSE}" -gt 0 ]; then
            for r_index in "${r_dir}/repodata/repomd.xml" "${r_dir}/repodata/repomd.xml.asc"; do
                [ -f "${r_index}" ] || continue
                cksum "${r_index}" >> "${WORKDIR}/fingerprint" || DNF_REUSE=0
            done
        fi
        for r_file in "${r_dir}"/repodata/*primary.xml*; do
            [ -f "${r_file}" ] || continue
            r_mtime=$(date -r "${r_file}" +%s 2>/dev/null) || continue
            case "${r_mtime}" in ''|*[!0-9]*) continue ;; esac
            printf '%s %s\n' "${r_file}" "${r_mtime}" >> "${WORKDIR}/fingerprint"
            if [ -z "${r_newest}" ] || [ "${r_mtime}" -gt "${r_newest}" ]; then
                r_newest=${r_mtime}
            fi
        done
    done

    if [ -z "${r_newest}" ]; then
        NNOCACHE=$((NNOCACHE + 1))
        # DNF repository IDs cannot contain commas or glob characters.
        # Do not translate unrecognized output into a repository selector.
        case "${r_id}" in
            *[!A-Za-z0-9_.:-]*) ;;
            *) printf '%s\n' "${r_id}" >> "${WORKDIR}/missing" ;;
        esac
        printf '&yellow %s (%s): no cached metadata\n' "${r_id}" "${r_name}" >> "${REPOTXT}"
        printf '&yellow Repository %s: no cached metadata in %s - its updates are unknown\n' \
            "${r_id}" "${DNF_CACHEDIR}" >> "${PROBLEMS}"
        continue
    fi
    printf '%s\n' "${r_id}" >> "${WORKDIR}/present"

    # A file from the future (clock stepped back) is as fresh as it gets.
    r_age=$((NOW - r_newest))
    [ "${r_age}" -ge 0 ] || r_age=0
    if [ -z "${AGEMIN}" ] || [ "${r_age}" -lt "${AGEMIN}" ]; then AGEMIN=${r_age}; fi
    if [ -z "${AGEMAX}" ] || [ "${r_age}" -gt "${AGEMAX}" ]; then AGEMAX=${r_age}; fi

    # Compare in hours to avoid overflowing the configured limit in seconds.
    r_hours=$((r_age / 3600))
    if [ "${DNF_MAXAGE}" -gt 0 ] &&
       { [ "${r_hours}" -gt "${DNF_MAXAGE}" ] ||
         { [ "${r_hours}" -eq "${DNF_MAXAGE}" ] && [ $((r_age % 3600)) -gt 0 ]; }; }; then
        NSTALE=$((NSTALE + 1))
        printf '&yellow %s (%s): metadata %s hour(s) old\n' \
            "${r_id}" "${r_name}" "$(hours "${r_age}")" >> "${REPOTXT}"
        printf '&yellow Repository %s: metadata is %s hour(s) old (limit: %s) - newer updates are not seen\n' \
            "${r_id}" "$(hours "${r_age}")" "${DNF_MAXAGE}" >> "${PROBLEMS}"
    else
        printf '&green %s (%s): metadata %s hour(s) old\n' \
            "${r_id}" "${r_name}" "$(hours "${r_age}")" >> "${REPOTXT}"
    fi
done < "${WORKDIR}/repos"

NREPOPROBLEMS=$((NSTALE + NNOCACHE))
[ "${NREPOPROBLEMS}" -eq 0 ] || raise yellow
M_REPOPROBLEMS=${NREPOPROBLEMS}
[ -z "${AGEMIN}" ] || M_AGEMIN=$(hours "${AGEMIN}")
[ -z "${AGEMAX}" ] || M_AGEMAX=$(hours "${AGEMAX}")

# --- reuse of dnf's answers --------------------------------------------
# Steps 5 and 6 load the metadata of every enabled repository, several
# seconds of CPU per run, although their answers only change when root
# refreshes the cache, a package is installed or removed, the
# configuration changes or the host reboots (dnf's running-kernel
# check). So the answers - not the report, which is built anew every
# time - are kept in one file and reused while all of this holds:
#   - the key matches: dnf version, DNF_NO_REPO_GPGCHECK, enabled
#     repositories (one without cache has no files listed), the mtime of
#     each primary metadata file (step 4), repomd.xml and its signature,
#     the boot id, and the
#     dnf binary and cache directory used;
#   - nothing below DNF_REUSE_WATCH (dnf configuration, repo files, rpm
#     database) is newer than the file - a new or deleted file changes
#     its directory's mtime;
#   - the file is younger than DNF_REUSE minutes.
# The file is written to a temporary name and renamed, so a reader
# never sees half of it; answers of a failed dnf call are never kept.
# The newest installation time from the rpm database travels with the
# answers: it only changes with that database, which DNF_REUSE_WATCH
# covers.
REUSEFILE="${XYMONTMP}/dnf-reuse.${COLUMN}"
REUSED=no
REUSE_AGE=0
if [ "${DNF_REUSE}" -gt 0 ]; then
    REUSEKEY=$({
        printf '%s\n' "${DNF_VERSION}" "${DNF_BIN}" "${NOGPG_OPTS}" "${DNF_CACHEDIR}" "${DNF_REUSE_WATCH}" "${reuse_boot}" \
            "${DNF_INSTALL_AGE}" "${DNF_RPM_BIN}"
        cat "${WORKDIR}/repos" "${WORKDIR}/fingerprint"
    } | cksum)
fi

# reuse_load -> true if the answers of a recent run were restored
reuse_load() {
    [ "${DNF_REUSE}" -gt 0 ] && [ -f "${REUSEFILE}" ] || return 1
    rl_mtime=$(date -r "${REUSEFILE}" +%s 2>/dev/null) || return 1
    case "${rl_mtime}" in ''|*[!0-9]*) return 1 ;; esac
    REUSE_AGE=$((NOW - rl_mtime))
    [ "${REUSE_AGE}" -ge 0 ] && [ "${REUSE_AGE}" -lt $((DNF_REUSE * 60)) ] || return 1
    for rl_path in ${DNF_REUSE_WATCH}; do
        [ -e "${rl_path}" ] || continue
        # Follow linked .repo files and rpmdb directories. An unreadable
        # subtree is not evidence that the inputs are unchanged.
        # RPM queries can touch SQLite's shared-memory WAL index without
        # changing packages. The database and its -wal still count.
        rl_new=$(find -L "${rl_path}" -newer "${REUSEFILE}" \
            ! \( -type f -name '*-shm' \) -print -quit 2>/dev/null) || return 1
        [ -z "${rl_new}" ] || return 1
    done
    mkdir "${WORKDIR}/reuse" || return 1
    awk -v key="${REUSEKEY}" -v dir="${WORKDIR}/reuse" '
        NR == 1 { if ($0 != "dnf-reuse 3") { bad = 1; exit } next }
        NR == 2 { if ($0 != "key " key) { bad = 1; exit } next }
        NR == 3 {
            if ($1 != "install" || NF != 2 || $2 !~ /^([0-9]+|-)$/) { bad = 1; exit }
            print $2 > (dir "/install")
            next
        }
        left > 0 { print > (dir "/" name ".out"); left--; next }
        $1 == "file" && NF == 4 && $2 ~ /^(check|summary|list|cve)$/ &&
        $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ {
            name = $2; left = $4; seen[name] = 1
            print $3 > (dir "/" name ".rc")
            printf "" > (dir "/" name ".out")
            next
        }
        $1 == "end" && NF == 1 { complete = 1; exit }
        { bad = 1; exit }
        END {
            if (bad || !complete || left > 0) exit 1
            if (!("check" in seen) || !("summary" in seen) || !("list" in seen) || !("cve" in seen)) exit 1
        }' "${REUSEFILE}" || return 1
    for rl_name in check summary list cve; do
        cp "${WORKDIR}/reuse/${rl_name}.out" "${WORKDIR}/${rl_name}.out" || return 1
    done
    CHECK_RC=$(cat "${WORKDIR}/reuse/check.rc") || return 1
    case "${CHECK_RC}" in 0|100) ;; *) return 1 ;; esac
    INSTALLTIME=$(cat "${WORKDIR}/reuse/install") || return 1
    [ "${INSTALLTIME}" != "-" ] || INSTALLTIME=""
    return 0
}

# reuse_save -- keep the answers of this run for the next ones
reuse_save() {
    [ "${DNF_REUSE}" -gt 0 ] || return 0
    # WORKDIR is private and on the same filesystem as REUSEFILE.
    rs_tmp="${WORKDIR}/answers"
    write_answers > "${rs_tmp}" && chmod 600 "${rs_tmp}" &&
        touch -r "${WORKDIR}/query-start" "${rs_tmp}" &&
        mv -f "${rs_tmp}" "${REUSEFILE}"
}

write_answers() {
    printf 'dnf-reuse 3\nkey %s\ninstall %s\n' "${REUSEKEY}" "${INSTALLTIME:--}" || return 1
    for rs_name in check summary list cve; do
        rs_rc=0
        [ "${rs_name}" = check ] && rs_rc=${CHECK_RC}
        rs_count=$(awk 'END { print NR }' "${WORKDIR}/${rs_name}.out") || return 1
        printf 'file %s %s %s\n' "${rs_name}" "${rs_rc}" "${rs_count}" || return 1
        awk '{ print }' "${WORKDIR}/${rs_name}.out" || return 1
    done
    printf 'end\n'
}

# --- 6. advisories (called from step 5) --------------------------------
# Without a pending update there is no advisory "--updates" could
# list, so the three calls are only made when check-update found some.
query_advisories() {
    : > "${WORKDIR}/summary.out"
    : > "${WORKDIR}/list.out"
    : > "${WORKDIR}/cve.out"
    [ "${CHECK_RC}" -eq 100 ] || return 0
    run_dnf summary -q updateinfo summary --updates --security
    RC=$?
    [ "${RC}" -eq 0 ] || fail_report summary "${RC}" "updateinfo summary --updates --security"
    run_dnf list -q updateinfo list --updates --security
    RC=$?
    [ "${RC}" -eq 0 ] || fail_report list "${RC}" "updateinfo list --updates --security"
    run_dnf cve -q updateinfo list --updates --security --with-cve
    RC=$?
    [ "${RC}" -eq 0 ] || fail_report cve "${RC}" "updateinfo list --updates --security --with-cve"
}

# --- 5. pending updates ------------------------------------------------
# Exit code 100: updates available, 0: none, anything else: error
# (dnf(8), "check-update"). The queries leave out the repositories
# without a cache, which step 4 has reported, and run_dnf adds any other
# one that dnf cannot load.
if reuse_load; then
    REUSED=yes
    M_REUSED=1
else
    M_REUSED=0
    # Both queries belong to the same cache entry. A package change
    # after rpm starts must invalidate its install time, even if it
    # happened before check-update. reuse_load ignores SQLite *-shm
    # writes from read-only RPM queries.
    if ! : > "${WORKDIR}/query-start"; then DNF_REUSE=0; fi
    query_install_time
    # A repository that fails only in one of the advisory queries is left
    # out of all four: with its packages but without its advisories a
    # security update would be listed as an ordinary one.
    while :; do
        run_dnf check -q check-update
        CHECK_RC=$?
        case "${CHECK_RC}" in
            0|100) ;;
            *) fail_report check "${CHECK_RC}" "check-update" ;;
        esac
        NLOADED=${NNOCACHE}
        query_advisories
        [ "${NNOCACHE}" -ne "${NLOADED}" ] || break
    done
    reuse_save
fi

# dnf prints these two lines itself when the running kernel is older
# than an installed kernel that fixes a security issue
# (autocheck_running_kernel, dnf.conf(5)).
: > "${WORKDIR}/reboot"
if [ "${DNF_REBOOT_COLOR}" != off ]; then
    grep '^Security: ' "${WORKDIR}/check.out" > "${WORKDIR}/reboot" || true
fi

# Join the three lists per package.
#
# check-update: "name.arch  [epoch:]version-release  repo". Old dnf
# versions wrap a line that does not fit the terminal width and
# continue it indented, so the fields are collected across lines. The
# "Obsoleting Packages" section at the end lists pairs: a package with
# an "Obsoletes:" that matches an installed one, and indented below it
# the installed package it matches. The head line repeats for every
# pair. Usually that is a package replacing another one under a new
# name - an update (dnf exits with 100 for it alone). But a package
# that obsoletes older builds of its own name (seen with kmod packages
# of the CentOS Kmods SIG) is paired with itself, and with installed
# builds as heads (repo "@..."), although "dnf upgrade" has nothing to
# do. So each pair is decided on its own: no update if the head is
# installed already or identical to the package below it (same
# name.arch and [epoch:]version-release). A head counts once as soon
# as one of its pairs is an update; the indented packages never count.
# DNF indents the start of the installed row by four spaces, and
# continued fields start further to the right.
#
# updateinfo list: "ID  Severity/Sec.  name-[epoch:]version-release.arch",
# one line per advisory and package build - a package that is several
# updates behind appears once per advisory in between. Neither version
# nor release can contain a "-", so the name ends at the second "-"
# from the right.
#
# --with-cve replaces the advisory id by its references. Rocky Linux
# lists more than CVEs there (the RLSA/RHSA ids and the license of the
# advisory text), hence the match on "CVE-".
awk -v secfile="${WORKDIR}/sec.raw" -v otherfile="${WORKDIR}/other.raw" \
    -v countfile="${WORKDIR}/counts" '
function pkgkey(n,   arch) {
    arch = n
    sub(/^.*\./, "", arch)
    sub(/\.[^.]*$/, "", n)
    if (match(n, /-[^-]*-[^-]*$/)) n = substr(n, 1, RSTART - 1)
    return n "." arch
}
function sevrank(s) {
    if (s == "Critical") return 5
    if (s == "Important") return 4
    if (s == "Moderate") return 3
    if (s == "Low") return 2
    return 1
}
function sevname(s) {
    if (s == "Critical" || s == "Important" || s == "Moderate" || s == "Low") return s
    return "Unknown"
}
# isrow <name.arch> <version> -> true if the two look like a package row
function isrow(na, v) {
    return na ~ /\./ && v ~ /^([0-9]+:)?[[:alnum:]_.+~^]+-[[:alnum:]_.+~^]+$/
}
# addupd <name.arch> <version> <repo> -- one pending update; a package
# listed twice (in both sections of check-update) is counted once
function addupd(na, v, r) {
    if (na in ver) return
    order[++npkg] = na
    ver[na] = v
    repo[na] = r
}
# obsflush -- finish a head without a readable installed row. Keep
# the candidate unless the head itself is already installed.
function obsflush() {
    if (ohead && orepo !~ /^@/) addupd(ona, over, orepo)
    ohead = 0
}
# checkrow -- handle a complete logical row from check-update.
function checkrow(na, v, r) {
    if (!obsoleting) {
        addupd(na, v, r)
    } else if (!installed_row) {
        ohead = 1; ona = na; over = v; orepo = r
    } else if (ohead) {
        if (orepo ~ /^@/ || (na == ona && v == over)) nnoupd++
        else addupd(ona, over, orepo)
        ohead = 0
    }
}
kind == "check" {
    if ($0 ~ /^Obsoleting Packages/) { obsoleting = 1; nbuf = 0; next }
    if ($0 ~ /^Security: /) next
    if ($0 ~ /^[ \t]*$/) { obsflush(); nbuf = 0; next }
    if ($0 !~ /^[ \t]/) {
        obsflush()
        nbuf = 0
        installed_row = 0
    } else if (obsoleting && $0 ~ /^    [^ \t]/) {
        nbuf = 0
        installed_row = 1
    } else if (nbuf == 0) {
        next
    }
    for (i = 1; i <= NF; i++) buf[++nbuf] = $i
    if (nbuf < 3) next
    if (nbuf == 3 && isrow(buf[1], buf[2])) checkrow(buf[1], buf[2], buf[3])
    nbuf = 0
    next
}
kind == "list" && NF == 3 && $2 ~ /\/Sec\.$/ {
    k = pkgkey($3)
    sev = $2
    sub(/\/Sec\.$/, "", sev)
    sev = sevname(sev)
    r = sevrank(sev)
    if (!(k in rank) || r > rank[k]) { rank[k] = r; psev[k] = sev }
    if (!((k, $1) in seenid)) {
        seenid[k, $1] = 1
        nids[k]++
        ids[k] = ids[k] (ids[k] == "" ? "" : " ") $1
    }
    if (!($1 in notice)) { notice[$1] = 1; nnotice[sev]++; nnotices++ }
    next
}
kind == "cve" && NF == 3 && $1 ~ /^CVE-/ {
    k = pkgkey($3)
    if (!((k, $1) in seencve)) {
        seencve[k, $1] = 1
        ncve[k]++
        cves[k] = cves[k] (cves[k] == "" ? "" : " ") $1
    }
    if (!($1 in allcve)) { allcve[$1] = 1; ncves++ }
    next
}
END {
    obsflush()
    for (i = 1; i <= npkg; i++) {
        k = order[i]
        if (k in rank) {
            print rank[k] "|" k "|" ver[k] "|" repo[k] "|" psev[k] "|" nids[k] "|" (ncve[k] + 0) "|" ids[k] "|" cves[k] > secfile
            done[k] = 1
            nsec++
            npsev[psev[k]]++
        } else {
            print k "|" ver[k] "|" repo[k] > otherfile
            nother++
        }
    }
    # Keep advisories even when check-update does not list their package.
    for (k in rank) {
        if (k in done) continue
        print rank[k] "|" k "|-|-|" psev[k] "|" nids[k] "|" (ncve[k] + 0) "|" ids[k] "|" cves[k] > secfile
        nsec++
        npsev[psev[k]]++
    }
    print "updates", npkg + 0 > countfile
    print "noupdate", nnoupd + 0 > countfile
    print "security", nsec + 0 > countfile
    print "other", nother + 0 > countfile
    print "cves", ncves + 0 > countfile
    print "notices", nnotices + 0 > countfile
    print "n_critical", nnotice["Critical"] + 0 > countfile
    print "n_important", nnotice["Important"] + 0 > countfile
    print "n_moderate", nnotice["Moderate"] + 0 > countfile
    print "n_low", nnotice["Low"] + 0 > countfile
    print "n_unknown", nnotice["Unknown"] + 0 > countfile
    print "p_critical", npsev["Critical"] + 0 > countfile
    print "p_important", npsev["Important"] + 0 > countfile
    print "p_moderate", npsev["Moderate"] + 0 > countfile
    print "p_low", npsev["Low"] + 0 > countfile
    print "p_unknown", npsev["Unknown"] + 0 > countfile
}' kind=check "${WORKDIR}/check.out" \
   kind=list "${WORKDIR}/list.out" \
   kind=cve "${WORKDIR}/cve.out" ||
    fail_report check "${CHECK_RC}" "check-update" "could not process package and advisory lists"

# count <name> -> the number the join stored under that name
count() {
    awk -v n="${1}" '$1 == n { print $2; found = 1; exit } END { if (!found) print 0 }' \
        "${WORKDIR}/counts"
}
NUPDATES=$(count updates)
# Exit code 100 for "Obsoleting Packages" pairs that install nothing new
# is no update; without even such a pair the output was not understood.
if [ "${CHECK_RC}" -eq 100 ] && [ "${NUPDATES}" -eq 0 ] && [ "$(count noupdate)" -eq 0 ]; then
    fail_report check "${CHECK_RC}" "check-update" "reported updates, but no package rows could be read"
fi
NSEC=$(count security)
NOTHER=$(count other)
NCVES=$(count cves)
NNOTICES=$(count notices)
N_CRITICAL=$(count n_critical)
N_IMPORTANT=$(count n_important)
N_MODERATE=$(count n_moderate)
N_LOW=$(count n_low)
N_UNKNOWN=$(count n_unknown)
P_CRITICAL=$(count p_critical)
P_IMPORTANT=$(count p_important)
P_MODERATE=$(count p_moderate)
P_LOW=$(count p_low)
P_UNKNOWN=$(count p_unknown)

# dnf's own summary is the authority for the notice counts; the values
# counted from the list above only stand in if a future dnf words the
# summary differently.
# summary_count <word> -> the count in front of "<word> Security notice(s)"
summary_count() {
    awk -v w="${1}" '$2 == w && $3 == "Security" && $4 == "notice(s)" && $1 ~ /^[0-9]+$/ { print $1; exit }' \
        "${WORKDIR}/summary.out"
}
S_TOTAL=$(awk '$2 == "Security" && $3 == "notice(s)" && $1 ~ /^[0-9]+$/ { print $1; exit }' \
    "${WORKDIR}/summary.out")
if [ -n "${S_TOTAL}" ]; then
    NNOTICES=${S_TOTAL}
    S_VAL=$(summary_count Critical);  N_CRITICAL=${S_VAL:-0}
    S_VAL=$(summary_count Important); N_IMPORTANT=${S_VAL:-0}
    S_VAL=$(summary_count Moderate);  N_MODERATE=${S_VAL:-0}
    S_VAL=$(summary_count Low);       N_LOW=${S_VAL:-0}
    S_VAL=$(summary_count Unknown);   N_UNKNOWN=${S_VAL:-0}
fi

# --- 7. the report -----------------------------------------------------
OVERVIEW="${WORKDIR}/overview"
: > "${OVERVIEW}"

# sev_line <label> <notices> <packages> <color> -- one overview line
# per severity that has something pending, and its color for the column
sev_line() {
    [ "${2}" -gt 0 ] || [ "${3}" -gt 0 ] || return 0
    raise "${4}"
    printf '&%s %5s %s security notice(s) - %s package(s)\n' \
        "${4}" "${2}" "${1}" "${3}" >> "${OVERVIEW}"
}

if [ "${NSEC}" -gt 0 ] || [ "${NNOTICES}" -gt 0 ]; then
    printf 'Security updates pending: %s package(s), %s notice(s), %s CVE(s)\n' \
        "${NSEC}" "${NNOTICES}" "${NCVES}" >> "${OVERVIEW}"
    sev_line critical "${N_CRITICAL}" "${P_CRITICAL}" "${DNF_SEC_CRITICAL_COLOR}"
    sev_line important "${N_IMPORTANT}" "${P_IMPORTANT}" "${DNF_SEC_IMPORTANT_COLOR}"
    sev_line moderate "${N_MODERATE}" "${P_MODERATE}" "${DNF_SEC_MODERATE_COLOR}"
    sev_line low "${N_LOW}" "${P_LOW}" "${DNF_SEC_LOW_COLOR}"
    sev_line unknown "${N_UNKNOWN}" "${P_UNKNOWN}" "${DNF_SEC_UNKNOWN_COLOR}"
elif [ "${NNOCACHE}" -eq 0 ]; then
    printf '&green No security update pending\n' >> "${OVERVIEW}"
else
    printf '&yellow Security update status incomplete: no updates found in the available cache\n' >> "${OVERVIEW}"
fi

if [ "${NOTHER}" -gt 0 ]; then
    raise "${DNF_UPDATES_COLOR}"
    printf '&%s Other updates pending: %s package(s)\n' \
        "${DNF_UPDATES_COLOR}" "${NOTHER}" >> "${OVERVIEW}"
elif [ "${NNOCACHE}" -eq 0 ]; then
    printf '&green No other update pending\n' >> "${OVERVIEW}"
else
    printf '&yellow Other update status incomplete: no updates found in the available cache\n' >> "${OVERVIEW}"
fi

REBOOT=no
if [ -s "${WORKDIR}/reboot" ]; then
    REBOOT=yes
    raise "${DNF_REBOOT_COLOR}"
    printf '&%s Reboot pending: the running kernel is older than an installed kernel security update\n' \
        "${DNF_REBOOT_COLOR}" >> "${OVERVIEW}"
fi

[ ! -s "${WORKDIR}/cfgproblems" ] || cat "${WORKDIR}/cfgproblems" >> "${OVERVIEW}"
if [ "${NREPOPROBLEMS}" -gt 0 ]; then
    cat "${PROBLEMS}" >> "${OVERVIEW}"
elif [ "${DNF_MAXAGE}" -gt 0 ]; then
    printf '&green Repository metadata current: %s enabled, %s to %s hour(s) old (limit: %s)\n' \
        "${NREPOS}" "$(hours "${AGEMIN:-0}")" "$(hours "${AGEMAX:-0}")" "${DNF_MAXAGE}" >> "${OVERVIEW}"
else
    printf '&green Repository metadata: %s enabled, %s to %s hour(s) old (age check disabled)\n' \
        "${NREPOS}" "$(hours "${AGEMIN:-0}")" "$(hours "${AGEMAX:-0}")" >> "${OVERVIEW}"
fi

# First line of the status (and the subject of an alert mail)
if [ "${NUPDATES}" -eq 0 ] && [ "${NSEC}" -eq 0 ] && [ "${NNOTICES}" -eq 0 ]; then
    if [ "${NNOCACHE}" -eq 0 ]; then
        SUMMARY="packages up to date"
    else
        SUMMARY="update status incomplete"
    fi
else
    SUMMARY="${NSEC} security update(s)"
    S_DETAIL=""
    [ "${N_CRITICAL}" -gt 0 ] && S_DETAIL="${N_CRITICAL} critical"
    if [ "${N_IMPORTANT}" -gt 0 ]; then
        S_DETAIL="${S_DETAIL:+${S_DETAIL}, }${N_IMPORTANT} important"
    fi
    [ -n "${S_DETAIL}" ] && SUMMARY="${SUMMARY} (${S_DETAIL} notice(s))"
    SUMMARY="${SUMMARY}, ${NOTHER} other update(s)"
    [ "${NNOCACHE}" -gt 0 ] && SUMMARY="${SUMMARY} (partial results)"
fi
[ "${REBOOT}" = yes ] && SUMMARY="${SUMMARY}, reboot pending"
[ "${NREPOPROBLEMS}" -gt 0 ] && SUMMARY="${SUMMARY}, ${NREPOPROBLEMS} repository problem(s)"

{
    [ -n "${OSNAME}" ] && printf '%s\n\n' "${OSNAME}"
    cat "${OVERVIEW}"
    [ -z "${KEY_IDS}" ] || key_hint

    if [ "${NSEC}" -gt 0 ]; then
        printf '\nSecurity updates (%s package(s), most severe first) - install with "dnf upgrade --security":\n' \
            "${NSEC}"
        # Each package with the worst severity among its advisories
        sort -t '|' -k 1,1nr -k 2,2 "${WORKDIR}/sec.raw" | awk -F '|' \
            -v c5="${DNF_SEC_CRITICAL_COLOR}" -v c4="${DNF_SEC_IMPORTANT_COLOR}" \
            -v c3="${DNF_SEC_MODERATE_COLOR}" -v c2="${DNF_SEC_LOW_COLOR}" \
            -v c1="${DNF_SEC_UNKNOWN_COLOR}" -v showcves="${DNF_SHOW_CVES}" '
            BEGIN { color[5] = c5; color[4] = c4; color[3] = c3; color[2] = c2; color[1] = c1 }
            {
                target = ($3 == "-") ? "not offered by check-update" : $3 " (" $4 ")"
                printf "&%s %-9s %s %s - %s notice(s), %s CVE(s): %s\n",
                    color[$1], $5, $2, target, $6, $7, $8
                if (showcves == "yes" && $9 != "") printf "        %s\n", $9
            }'
    fi

    if [ "${NOTHER}" -gt 0 ]; then
        printf '\nOther updates (%s package(s)) - install with "dnf upgrade":\n' "${NOTHER}"
        sort -t '|' -k 1,1 "${WORKDIR}/other.raw" \
            | awk -F '|' '{ printf "    %s %s (%s)\n", $1, $2, $3 }'
    fi

    if [ "${REBOOT}" = yes ]; then
        printf '\nReboot pending (reported by dnf):\n'
        sed 's/^Security: /    /' "${WORKDIR}/reboot"
    fi

    printf '\nRepositories (%s enabled). Metadata is read from the system cache %s,\n' \
        "${NREPOS}" "${DNF_CACHEDIR}"
    printf 'which root keeps current (dnf-makecache.timer).\n'
    cat "${REPOTXT}"
    [ -z "${NOGPG_IDS}" ] ||
        printf 'Read without checking the metadata signature again (DNF_NO_REPO_GPGCHECK): %s\n' "${NOGPG_IDS}"

    if [ "${REUSED}" = yes ]; then
        printf '\nPackage and advisory lists: dnf'"'"'s answers from %s minute(s) ago, reused -\n' \
            "$((REUSE_AGE / 60))"
        printf 'no repository refresh, package, configuration or boot since (DNF_REUSE=%s).\n' \
            "${DNF_REUSE}"
    fi
} > "${WORKDIR}/body"

{
    printf '<!-- ncv_skipstart -->\n'
    awk -v max="${MAXBYTES}" '
        { bytes += length($0) + 1 }
        bytes > max {
            print ""
            print "[report cut here: it exceeds " max " bytes - run \"dnf check-update\" on the host for the full list]"
            exit
        }
        { print }' "${WORKDIR}/body"
    printf '<!-- ncv_skipend -->\n'
} > "${STATUS}"

# A skipped repository can hide updates. Keep the status findings, but
# do not send partial counts to the graphs; a pending reboot dnf did
# report is a fact all the same.
if [ "${NNOCACHE}" -eq 0 ]; then
    M_COUNTS=yes
    if [ "${DNF_REBOOT_COLOR}" != off ]; then
        if [ "${REBOOT}" = yes ]; then M_REBOOT=1; else M_REBOOT=0; fi
    fi
elif [ "${REBOOT}" = yes ]; then
    M_REBOOT=1
fi

send_report "${WORST}" "${STATUS}"
exit "$?"
