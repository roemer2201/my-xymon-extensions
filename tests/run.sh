#!/bin/sh
# Unit tests for the extensions and the standalone runner in this
# repository. Runs everything against canned command output - no real
# hardware, no Xymon server needed. Exit code 0 = all tests passed.
#
# TESTSH selects the shell used to run the scripts under test
# (default "sh"); CI also runs the suite with TESTSH="busybox sh".
set -u

TESTDIR=$(cd "$(dirname "$0")" && pwd)
REPO=$(dirname "$TESTDIR")
TESTSH="${TESTSH:-sh}"
TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT INT TERM

FAIL=0

expect() {
    # expect <haystack> <ERE> <description>
    if printf '%s\n' "$1" | grep -Eq "$2"; then
        echo "ok:   $3"
    else
        echo "FAIL: $3 (pattern not found: $2)"
        FAIL=1
    fi
}

expect_not() {
    if printf '%s\n' "$1" | grep -Eq "$2"; then
        echo "FAIL: $3 (unexpected pattern found: $2)"
        FAIL=1
    else
        echo "ok:   $3"
    fi
}

expect_rate() {
    # expect_rate <output> <metric-name> <expected> <label>
    # Asserts that an NCV line "<metric-name> : <value>" exists and that
    # <value> is within 3 % of <expected>.
    #
    # Use this instead of expect() for every metric an extension derives
    # by dividing through the elapsed time. Those divide by the gap
    # between the timestamp a test writes into the state file and the
    # script's own date(1) call - two separate date(1) calls in two
    # processes, so under load they land one or more seconds apart. With
    # a 300 s fixture one single second already moves 800.0 kbit/s to
    # 797.3 and 10.0 % airtime to 9.9, which made exact assertions flake
    # on loaded CI runners. 3 % absorbs a skew of up to ~9 s and still
    # catches a wrong scale factor or a miscomputed delta, which are off
    # by much more. Counter differences that are not divided by time
    # (if_link) stay on plain expect().
    er_line=$(printf '%s\n' "$1" | grep -E "^$2 : " | head -1)
    if [ -z "$er_line" ]; then
        echo "FAIL: $4 (no \"$2\" line at all)"
        FAIL=1
        return
    fi
    er_val=${er_line#* : }
    if awk -v v="$er_val" -v e="$3" 'BEGIN {
            if (e == 0 || v !~ /^[0-9]+(\.[0-9]+)?$/) exit 1
            d = (v > e) ? v - e : e - v
            exit !(d / e <= 0.03)
        }'; then
        echo "ok:   $4"
    else
        echo "FAIL: $4 ($2 is $er_val, expected about $3)"
        FAIL=1
    fi
}

ncv_view() {
    # ncv_view <status-message> -> the part of the message that the
    # Xymon server's NCV parser (xymond_rrd) actually looks at: the
    # first line carries the date and is skipped, and everything
    # between <!-- ncv_skipstart --> and <!-- ncv_skipend --> is
    # dropped. Anything left that looks like "NAME : VALUE" or
    # "NAME = VALUE" ends up in an RRD.
    printf '%s\n' "$1" | awk '
        NR == 1                  { next }
        /<!-- ncv_skipstart -->/ { skip = 1; next }
        /<!-- ncv_skipend -->/   { skip = 0; next }
        !skip'
}

# ----------------------------------------------------------------------
echo "--- smart ---"
export FAKESMARTCTL="$TESTDIR/smart/fakesmartctl"
export FAKEMMC="$TESTDIR/smart/fakemmc"
export SMART_CFG="$TESTDIR/smart/smart_test.cfg"
export XYMONTMP="$TMP"
export MACHINE="testhost"
unset XYMON XYMSRV XYMONHOME 2>/dev/null || true
rm -f "$TMP"/smart.*.state

# shellcheck disable=SC2086  # TESTSH may be multi-word ("busybox sh")
out=$($TESTSH "$REPO/extensions/smart/smart.sh")
rc=$?
if [ "$rc" -ne 0 ]; then
    echo "FAIL: smart.sh exited with $rc"
    printf '%s\n' "$out"
    exit 1
fi

# Overall color: tsda has 8 pending sectors and 3 CRC errors -> yellow
expect "$out" '^status testhost\.smart yellow ' \
    "overall status is yellow (bad sectors on tsda)"
expect "$out" '&yellow /dev/tsda: pending=8' \
    "pending sectors flagged on tsda"
expect "$out" '&yellow /dev/tsda: crc=3' \
    "CRC errors flagged on tsda"
expect "$out" '&green /dev/tssd - Samsung SSD 860 EVO 1TB - S/N S3Z8TEST - health: PASSED' \
    "tssd device line green with model and health"
expect "$out" '&green /dev/tnvme0 - Samsung SSD 980 PRO 1TB' \
    "NVMe device line green"

# Data (NCV) values - ATA disk
expect "$out" '^ZFN1TEST_temp : 39$' \
    "attrmap override works: garbage 77 in 194 ignored, temp from 190 (39)"
expect "$out" '^ZFN1TEST_pending : 8$'  "tsda pending extracted"
expect "$out" '^ZFN1TEST_realloc : 0$'  "tsda realloc extracted"
expect "$out" '^ZFN1TEST_hours : 20573$' "tsda power-on hours extracted"

# Data (NCV) values - SATA SSD (name-based mapping via drivedb names)
expect "$out" '^S3Z8TEST_wear : 9$' \
    "SSD wear from Wear_Leveling_Count normalized value (100-91)"
expect "$out" '^S3Z8TEST_temp : 31$'    "SSD temp from Airflow_Temperature_Cel"
expect "$out" '^S3Z8TEST_written : 23288$' \
    "written normalized to GiB from Total_LBAs_Written (512-byte LBAs)"
expect_not "$out" 'S3Z8TEST_[a-z]*ECC'  "unmapped attributes are not reported"

# Data (NCV) values - Kingston SSD: three attributes map to "wear"
# (177 Wear_Leveling_Count -> 9, 231 SSD_Life_Left -> 10,
# 233 Media_Wearout_Indicator -> 0, stuck at VALUE 100 on Kingston).
# The worst value must win; the optimistic reading must not mask it.
expect "$out" '&green /dev/tsdk - KINGSTON SUV500MS480G - S/N 50026B7TEST - health: PASSED' \
    "Kingston device line green with model and health"
expect "$out" '^50026B7TEST_wear : 10$' \
    "wear is the worst of all wear-mapped attributes"
expect "$out" '^50026B7TEST_temp : 41$'     "Kingston temp from 194"
expect "$out" '^50026B7TEST_hours : 47708$' "Kingston power-on hours extracted"
expect "$out" '^50026B7TEST_written : 21543$' "written from Host_Writes_GiB (already GiB)"
expect "$out" '^50026B7TEST_read : 7410$'     "read from Host_Reads_GiB (already GiB)"

# Data (NCV) values - Kingston KC600: not in smartctl's drive database,
# so vendor attributes carry generic default names. 241/242 are labelled
# Total_LBAs_Written/_Read but actually count 32-MiB units (Silicon
# Motion controller); the real wear sits in 231 (VALUE 99 -> 1% used)
# while 177 Wear_Leveling_Count is stuck at VALUE 100. The built-in
# model-specific ID map must recover all of that.
expect "$out" '&green /dev/tsdc - KINGSTON SKC600MS512G - S/N 50026B7TEST2 - health: PASSED \(not in smartctl drive database\)' \
    "KC600 device line notes the missing drivedb entry"
expect "$out" '^50026B7TEST2_written : 2549$' \
    "KC600 written in GiB from 241 as 32-MiB units (81572/32)"
expect "$out" '^50026B7TEST2_read : 1191$' \
    "KC600 read in GiB from 242 as 32-MiB units (38109/32)"
expect_not "$out" '^50026B7TEST2_written : 0$' \
    "KC600 written not misread as 512-byte LBAs"
expect "$out" '^50026B7TEST2_wear : 1$' \
    "KC600 wear from attribute 231 by ID (100-99), not stuck 177"
expect "$out" '^50026B7TEST2_temp : 41$'    "KC600 temperature extracted"
expect "$out" '^50026B7TEST2_hours : 1754$' "KC600 power-on hours extracted"
expect "$out" '^50026B7TEST2_cycles : 39$'  "KC600 power cycles extracted"

# Data (NCV) values - NVMe
expect "$out" '^S5GXTEST_temp : 41$'      "NVMe composite temperature"
expect "$out" '^S5GXTEST_wear : 3$'       "NVMe Percentage Used"
expect "$out" '^S5GXTEST_spare : 100$'    "NVMe Available Spare"
expect "$out" '^S5GXTEST_hours : 8760$'   "NVMe hours (comma separator removed)"
expect "$out" '^S5GXTEST_mediaerr : 0$'   "NVMe media errors"
expect "$out" '^S5GXTEST_unsafeshut : 42$' "NVMe unsafe shutdowns"
expect "$out" '^S5GXTEST_written : 15784$' \
    "NVMe written in GiB from Data Units Written (1000x512 bytes)"
expect "$out" '^S5GXTEST_read : 22733$' \
    "NVMe read in GiB from Data Units Read"

# eMMC devices (queried with mmc-utils, not smartctl)
expect "$out" '&green /dev/tmmc0 - eMMC, MMC 5\.1 - health: Normal' \
    "healthy eMMC device line green with pre-EOL verdict"
expect "$out" '^tmmc0_wear : 10$' \
    "eMMC wear from LIFE_TIME_EST_TYP_A (0x01 -> up to 10% used)"
expect "$out" '&yellow /dev/tmmc1: eMMC pre-EOL: Warning' \
    "worn eMMC pre-EOL 0x02 flagged yellow"
expect "$out" '&yellow /dev/tmmc1: wear=80' \
    "worn eMMC wear 80 hits the WEAR_WARN threshold"
expect "$out" '^tmmc1_wear : 80$' \
    "eMMC wear is the worst of estimates A (0x08) and B (0x02)"

# DWPD - lifetime average: written / capacity / (hours/24), computed
# from drive-firmware counters only, so no state file is involved.
# tssd: 23288 GiB / 931.5 GiB / 730 d, tsdk: 21543 / 447.1 / 1987.8,
# tsdc: 2549 / 476.9 / 73.1, tnvme0: 15784 / 931.5 / 365.
expect "$out" '^S3Z8TEST_dwpd : 0\.03425$' \
    "lifetime dwpd (ATA, 512-byte LBA writes, User Capacity)"
expect "$out" '^50026B7TEST_dwpd : 0\.02424$' \
    "lifetime dwpd (ATA, GiB-native writes)"
expect "$out" '^50026B7TEST2_dwpd : 0\.07314$' \
    "lifetime dwpd (32-MiB write units, drive not in smartctl database)"
expect "$out" '^S5GXTEST_dwpd : 0\.04642$' \
    "lifetime dwpd (NVMe Data Units Written, namespace capacity)"
expect_not "$out" '^ZFN1TEST_dwpd' \
    "no dwpd for a disk without a host-writes attribute (HDD)"
expect "$out" 'dwpd=0\.03425' "dwpd also shown in the status section"

# dwpdrecent needs a previous sample - the first run only seeds one.
expect_not "$out" '_dwpdrecent' \
    "no dwpdrecent on the first run (state file was just created)"
expect "$(cat "$TMP/smart.testhost.state" 2>/dev/null)" \
    '^S S3Z8TEST S3Z8TEST [0-9]+ 23288\.4[0-9]+$' \
    "sample keeps the drive's sub-GiB write resolution (512-byte LBAs)"
expect "$(cat "$TMP/smart.testhost.state" 2>/dev/null)" \
    '^S 50026B7TEST2 50026B7TEST2 [0-9]+ 2549\.125' \
    "sample keeps sub-GiB resolution for 32-MiB write units too"
expect "$(cat "$TMP/smart.testhost.state" 2>/dev/null)" \
    '^S 50026B7TEST 50026B7TEST [0-9]+ 21543$' \
    "GiB-native counter stays whole GiB - that is the drive's own limit"
expect_not "$(cat "$TMP/smart.testhost.state" 2>/dev/null)" '^S ZFN1TEST ' \
    "no sample seeded for a disk without writes/capacity data"

# Status display must not contain NCV-style "name : value" lines other
# than in the data section (they would pollute the RRDs).
expect "$out" 'pending=8' "status section uses key=value, not key : value"
# "=" is a separator for the NCV parser too, so the status is fenced off:
# "crc=3 pending=8 ..." would become a smart,crc.rrd shared by all disks.
# smart_status <output> -> the status message without the data message.
smart_status() {
    printf '%s\n' "$1" | awk '/^data / { exit } { print }'
}
expect_not "$(ncv_view "$(smart_status "$out")")" '[^ ]' \
    "nothing of the smart status reaches the NCV parser"
expect "$(ncv_view "$out")" '^ZFN1TEST_temp : 39$' \
    "the smart data message stays visible to the NCV parser"

# EXCLUDE matches the device path, also with a pattern anchored at its end.
for sm_ex in '^/dev/tsda$' '/dev/tsd[a]$|^/dev/tmmc1$'; do
    { cat "$TESTDIR/smart/smart_test.cfg"; printf "EXCLUDE='%s'\n" "$sm_ex"; } > "$TMP/smart-exclude.cfg"
    # shellcheck disable=SC2086
    out=$(SMART_CFG="$TMP/smart-exclude.cfg" $TESTSH "$REPO/extensions/smart/smart.sh")
    expect_not "$out" '/dev/tsda' "EXCLUDE='$sm_ex' leaves tsda out"
    expect "$out" '&green /dev/tsdc - ' "EXCLUDE='$sm_ex' keeps the other disks"
done
expect_not "$out" '/dev/tmmc1' "EXCLUDE covers the eMMC device in the same pattern"
rm -f "$TMP/smart-exclude.cfg"

# Auto-discovery takes device paths only, not the words of a warning.
cat > "$TMP/smart-scan" <<'EOF'
#!/bin/sh
case "$*" in
    *--scan*)
        echo "/dev/tsdc -d scsi # /dev/tsdc, SCSI device"
        echo "smartctl: a warning on stderr" >&2
        echo "/dev/tsda: a diagnostic prefixed by a device name" >&2 ;;
    *) exec "$FAKESMARTCTL" "$@" ;;
esac
EOF
chmod +x "$TMP/smart-scan"
printf 'SMARTCTL="%s"\nUSE_SUDO="no"\nMMC_DEVICES="none"\n' "$TMP/smart-scan" > "$TMP/smart-scan.cfg"
# shellcheck disable=SC2086
out=$(SMART_CFG="$TMP/smart-scan.cfg" $TESTSH "$REPO/extensions/smart/smart.sh")
expect "$out" '^status testhost\.smart green ' "a scan warning is no unreadable disk"
expect "$out" '^Checked 1 device\(s\)' "only the device path of the scan is checked"
rm -f "$TMP/smart-scan" "$TMP/smart-scan.cfg"

# eMMC present but mmc-utils not installed: per-device clear hint,
# the column itself keeps the color of the checkable devices.
# shellcheck disable=SC2086
out=$(SMART_CFG="$TESTDIR/smart/smart_test_nommc.cfg" \
    $TESTSH "$REPO/extensions/smart/smart.sh")
expect "$out" '^status testhost\.smart green ' \
    "missing mmc-utils does not degrade the column color"
expect "$out" '&clear /dev/tmmc0: eMMC device present but mmc-utils is not installed' \
    "missing mmc-utils yields a clear hint for the eMMC device"
expect_not "$out" '^tmmc0_wear' \
    "no eMMC data without mmc-utils"

# No smartctl at all, but an eMMC device with mmc-utils (typical
# OpenWrt/TurrisOS router): the eMMC is still monitored.
# shellcheck disable=SC2086
out=$(SMART_CFG="$TESTDIR/smart/smart_test_mmconly.cfg" \
    $TESTSH "$REPO/extensions/smart/smart.sh")
expect "$out" '^status testhost\.smart green ' \
    "eMMC-only mode (no smartctl) reports green"
expect "$out" '&green /dev/tmmc0 - eMMC, MMC 5\.1 - health: Normal' \
    "eMMC checked although smartctl is missing"
expect "$out" '^tmmc0_wear : 10$' \
    "eMMC-only mode still delivers the wear metric"

# An unreadable eMMC device warns - except in eMMC-only auto mode
# without root, which runs mmc unprivileged on purpose (clear).
cat > "${TMP}/smart-mmc.cfg" <<'EOF'
SMARTCTL="/nonexistent/smartctl"
USE_SUDO="no"
MMC_UTILS="${FAKEMMC}"
MMC_DEVICES="/dev/tmmc9"
EOF
# shellcheck disable=SC2086
out=$(SMART_CFG="${TMP}/smart-mmc.cfg" ${TESTSH} "${REPO}/extensions/smart/smart.sh")
expect "${out}" '^status testhost\.smart yellow ' "unreadable eMMC device warns"
expect "${out}" '&yellow /dev/tmmc9: cannot read eMMC EXT_CSD' \
    "unreadable eMMC device is named"
expect_not "${out}" 'All monitored disks are healthy' \
    "a yellow column does not claim healthy disks"
if [ "$(id -u)" -ne 0 ]; then
    sed 's/^USE_SUDO=.*/USE_SUDO="auto"/' "${TMP}/smart-mmc.cfg" > "${TMP}/smart-mmc.new"
    mv "${TMP}/smart-mmc.new" "${TMP}/smart-mmc.cfg"
    # shellcheck disable=SC2086
    out=$(SMART_CFG="${TMP}/smart-mmc.cfg" ${TESTSH} "${REPO}/extensions/smart/smart.sh")
    expect "${out}" '^status testhost\.smart clear ' \
        "unprivileged eMMC-only auto mode stays clear"
    expect "${out}" '&clear /dev/tmmc9: cannot read eMMC EXT_CSD' \
        "unprivileged eMMC read failure is a clear note"
fi
rm -f "${TMP}/smart-mmc.cfg"

# --- diskaccept: accept a known value per disk (serial number) -------
# tsda (ZFN1TEST) has pending=8 and crc=3. Accepted at exactly these
# values the disk is green; the accepted values are shown. The serial
# may contain spaces like in diskalias. NVMe spare is "lower is worse":
# accepted 49 keeps 49 green despite the usual spare warning at 50.
sed 's|^device /dev/tnvme0$|device /dev/tnvme-low-spare|' \
    "${TESTDIR}/smart/smart_test.cfg" > "${TMP}/smart-accept.cfg"
cat >> "${TMP}/smart-accept.cfg" <<'EOF'
MMC_DEVICES="/dev/tmmc0"
diskaccept ZFN1TEST pending 8
diskaccept "ZFN1 TEST" crc 3
diskaccept S5GXTEST spare 49
EOF
# shellcheck disable=SC2086
out=$(SMART_CFG="${TMP}/smart-accept.cfg" ${TESTSH} "${REPO}/extensions/smart/smart.sh")
expect "${out}" '^status testhost\.smart green ' \
    "accepted values turn the column green"
expect "${out}" '&green /dev/tsda - ST4000DM004-2CV104 - S/N ZFN1TEST' \
    "disk with accepted values is green"
expect "${out}" '^    accepted \(diskaccept\): crc=3 pending=8$' \
    "accepted values are listed under the disk"
expect "${out}" '^    accepted \(diskaccept\): spare=49$' \
    "accepted spare (lower is worse) is listed"
expect "${out}" '^ZFN1TEST_pending : 8$' \
    "diskaccept does not change the graph data"
expect "${out}" '^All monitored disks are healthy or within accepted values$' \
    "the summary mentions accepted values"

# A value worse than the accepted one is checked against the normal
# thresholds again, and the note names the accepted value. Lines for
# another serial do not apply.
cat "${TESTDIR}/smart/smart_test.cfg" > "${TMP}/smart-accept.cfg"
cat >> "${TMP}/smart-accept.cfg" <<'EOF'
MMC_DEVICES="/dev/tmmc0"
diskaccept ZFN1TEST pending 7
diskaccept ZFN1TEST crc 3
diskaccept OTHERDISK pending 100
EOF
# shellcheck disable=SC2086
out=$(SMART_CFG="${TMP}/smart-accept.cfg" ${TESTSH} "${REPO}/extensions/smart/smart.sh")
expect "${out}" '^status testhost\.smart yellow ' \
    "a value above the accepted one warns again"
expect "${out}" '^&yellow /dev/tsda: pending=8 \(accepted: 7\)$' \
    "the note shows the accepted value"
expect_not "${out}" '&yellow /dev/tsda: crc=' \
    "the other accepted metric stays green"

# Above the accepted value the CRIT threshold still turns it red.
cat "${TESTDIR}/smart/smart_test.cfg" > "${TMP}/smart-accept.cfg"
cat >> "${TMP}/smart-accept.cfg" <<'EOF'
MMC_DEVICES="/dev/tmmc0"
PENDING_CRIT=8
diskaccept ZFN1TEST pending 5
diskaccept ZFN1TEST crc 3
EOF
# shellcheck disable=SC2086
out=$(SMART_CFG="${TMP}/smart-accept.cfg" ${TESTSH} "${REPO}/extensions/smart/smart.sh")
expect "${out}" '^&red /dev/tsda: pending=8 \(accepted: 5\)$' \
    "above the accepted value the CRIT threshold applies"

# eMMC: the serial comes from sysfs (CID), wear is the only metric.
cat > "${TMP}/smart-accept.cfg" <<'EOF'
SMARTCTL="/nonexistent/smartctl"
USE_SUDO="no"
MMC_UTILS="${FAKEMMC}"
MMC_DEVICES="/dev/tmmc0"
WEAR_WARN=10
diskaccept 0x1a2b3c4d wear 10
EOF
# shellcheck disable=SC2086
out=$(SMART_CFG="${TMP}/smart-accept.cfg" SMART_SYS_BLOCK="${TESTDIR}/smart/sys" \
    ${TESTSH} "${REPO}/extensions/smart/smart.sh")
expect "${out}" '^status testhost\.smart green ' "accepted eMMC wear is green"
expect "${out}" '^    accepted \(diskaccept\): wear=10$' \
    "accepted eMMC wear is listed"
sed 's/^diskaccept .*/diskaccept 0x1a2b3c4d wear 5/' "${TMP}/smart-accept.cfg" \
    > "${TMP}/smart-accept.new"
mv "${TMP}/smart-accept.new" "${TMP}/smart-accept.cfg"
# shellcheck disable=SC2086
out=$(SMART_CFG="${TMP}/smart-accept.cfg" SMART_SYS_BLOCK="${TESTDIR}/smart/sys" \
    ${TESTSH} "${REPO}/extensions/smart/smart.sh")
expect "${out}" '^&yellow /dev/tmmc0: wear=10 \(accepted: 5\)$' \
    "eMMC wear above the accepted value warns"

# Invalid lines are ignored (the metric keeps its normal check) and
# named in a yellow note.
cat "${TESTDIR}/smart/smart_test.cfg" > "${TMP}/smart-accept.cfg"
cat >> "${TMP}/smart-accept.cfg" <<'EOF'
MMC_DEVICES="/dev/tmmc0"
diskaccept ZFN1TEST pending 8
diskaccept ZFN1TEST crc 3
diskaccept ZFN1TEST hours 100
diskaccept ZFN1TEST realloc 1.5
diskaccept ZFN1TEST realloc
diskaccept ZFN1TEST pending 9999999999999999999999999999999999999999
diskaccept - pending 8
EOF
# shellcheck disable=SC2086
out=$(SMART_CFG="${TMP}/smart-accept.cfg" ${TESTSH} "${REPO}/extensions/smart/smart.sh")
expect "${out}" '^status testhost\.smart yellow ' "invalid diskaccept lines warn"
expect "${out}" '^&yellow smart\.cfg: ignored diskaccept ZFN1TEST hours 100: unknown metric "hours"$' \
    "unknown metric is named"
expect "${out}" '^&yellow smart\.cfg: ignored diskaccept ZFN1TEST realloc 1\.5: value "1\.5" is not a whole number$' \
    "non-integer value is named"
expect "${out}" '^&yellow smart\.cfg: ignored diskaccept ZFN1TEST realloc: expected 3 arguments' \
    "missing value is named"
expect "${out}" '^&yellow smart\.cfg: ignored diskaccept ZFN1TEST pending .*outside the supported integer range' \
    "an overflowing value is rejected without replacing a valid rule"
expect "${out}" '^&yellow smart\.cfg: ignored diskaccept - pending 8: no serial number' \
    "the unknown serial placeholder is rejected"
expect "${out}" '&green /dev/tsda - ST4000DM004' \
    "valid lines still apply next to invalid ones"

# The detected serial must not be unescaped by awk before matching.
cat > "${TMP}/smart-accept.cfg" <<'EOF'
SMARTCTL="${FAKESMARTCTL}"
USE_SUDO=no
MMC_DEVICES=none
device /dev/tsda-literal
diskaccept ZFN1TEST pending 8
diskaccept 'ZFN1\124EST' crc 3
EOF
# shellcheck disable=SC2086
out=$(SMART_CFG="${TMP}/smart-accept.cfg" ${TESTSH} "${REPO}/extensions/smart/smart.sh")
expect "${out}" '^&yellow /dev/tsda-literal: pending=8$' \
    "a look-alike serial cannot suppress a disk fault"
expect_not "${out}" '^&yellow /dev/tsda-literal: crc=' \
    "a literal backslash in the exact serial matches"

# Report an invalid rule even when hardware discovery has nothing to check.
cat > "${TMP}/smart-accept.cfg" <<'EOF'
SMARTCTL="${FAKESMARTCTL}"
USE_SUDO=no
MMC_DEVICES=none
diskaccept ZFN1TEST invalid 8
EOF
# shellcheck disable=SC2086
out=$(SMART_CFG="${TMP}/smart-accept.cfg" ${TESTSH} "${REPO}/extensions/smart/smart.sh")
expect "${out}" '^status testhost\.smart yellow ' "invalid rule warns without devices"
expect "${out}" '^&yellow smart\.cfg: ignored diskaccept ZFN1TEST invalid 8:' \
    "configuration warning survives early exit"
rm -f "${TMP}/smart-accept.cfg"

# --- dwpdrecent: rolling window over a persisted sample ---------------
# A usable reference sample is between one and two windows old (default
# 24h/48h). 30h back with 22788 GiB written means 500 GiB over 1.25
# days on a 931.5 GiB disk -> 0.429 writes per day.
smart_state="$TMP/smart.testhost.state"
now=$(date +%s)
# dwpdrecent divides by the time actually elapsed, which includes the
# script's own runtime, so the trailing decimals of these values drift
# by a digit or two between runs. The assertions pin three decimals -
# enough to prove the arithmetic, loose enough not to flap on a busy
# machine.

rm -f "$TMP"/smart.*.state
printf 'S S3Z8TEST S3Z8TEST %s 22788\n' "$((now - 108000))" > "$smart_state"
# shellcheck disable=SC2086
out=$($TESTSH "$REPO/extensions/smart/smart.sh")
expect "$out" '^S3Z8TEST_dwpdrecent : 0\.429[0-9][0-9]$' \
    "dwpdrecent over the rolling window (500 GiB in 30h)"
expect "$(cat "$smart_state")" '^S S3Z8TEST S3Z8TEST [0-9]+ 23288\.4[0-9]+$' \
    "a new sample is appended after the sample interval"
expect "$(cat "$smart_state")" '^S S3Z8TEST S3Z8TEST [0-9]+ 22788$' \
    "the reference sample is kept until it ages out of the window"

# Warm-up: no sample old enough for the full 24h window yet, but the
# oldest one is past DWPD_WARMUP_HOURS, so the average is taken over
# that shorter span instead of leaving the graph empty for a whole day.
# 100.413 GiB over 7h on a 931.5 GiB disk -> 0.36959 writes per day.
rm -f "$TMP"/smart.*.state
printf 'S S3Z8TEST S3Z8TEST %s 23188\n' "$((now - 25200))" > "$smart_state"
# shellcheck disable=SC2086
out=$($TESTSH "$REPO/extensions/smart/smart.sh")
expect "$out" '^S3Z8TEST_dwpdrecent : 0\.369[0-9][0-9]$' \
    "dwpdrecent reported during warm-up over the oldest sample"

# Below the warm-up threshold nothing is reported yet.
rm -f "$TMP"/smart.*.state
printf 'S S3Z8TEST S3Z8TEST %s 23188\n' "$((now - 10800))" > "$smart_state"
# shellcheck disable=SC2086
out=$($TESTSH "$REPO/extensions/smart/smart.sh")
expect_not "$out" '^S3Z8TEST_dwpdrecent' \
    "no dwpdrecent before DWPD_WARMUP_HOURS has elapsed"

# A full-window reference wins over the warm-up fallback: with samples
# at 30h and 7h the 30h one must be used (0.08624, not 0.36959).
rm -f "$TMP"/smart.*.state
{
    printf 'S S3Z8TEST S3Z8TEST %s 23188\n' "$((now - 108000))"
    printf 'S S3Z8TEST S3Z8TEST %s 23188\n' "$((now - 25200))"
} > "$smart_state"
# shellcheck disable=SC2086
out=$($TESTSH "$REPO/extensions/smart/smart.sh")
expect "$out" '^S3Z8TEST_dwpdrecent : 0\.086[0-9][0-9]$' \
    "full window takes precedence over the warm-up fallback"

# Reference younger than the window: no value yet, sample untouched.
rm -f "$TMP"/smart.*.state
printf 'S S3Z8TEST S3Z8TEST %s 23000\n' "$((now - 60))" > "$smart_state"
# shellcheck disable=SC2086
out=$($TESTSH "$REPO/extensions/smart/smart.sh")
expect_not "$out" '^S3Z8TEST_dwpdrecent' \
    "no dwpdrecent before the window has elapsed"
expect "$(cat "$smart_state")" "^S S3Z8TEST S3Z8TEST $((now - 60)) 23000\$" \
    "sample kept unchanged while the window is still filling"

# Losing or corrupting the state must never yield a wrong value: each
# of these silently re-seeds and simply reports nothing this round.
for c in "corrupt:S tssd" \
         "swapped:S S3Z8TEST OLDSERIAL $((now - 108000)) 100" \
         "reset:S S3Z8TEST S3Z8TEST $((now - 108000)) 99999" \
         "stale:S S3Z8TEST S3Z8TEST $((now - 999999)) 100"; do
    rm -f "$TMP"/smart.*.state
    printf '%s\n' "${c#*:}" > "$smart_state"
    # shellcheck disable=SC2086
    out=$($TESTSH "$REPO/extensions/smart/smart.sh")
    rc=$?
    [ "$rc" -eq 0 ] || { echo "FAIL: smart.sh exited $rc on ${c%%:*} state"; FAIL=1; }
    expect_not "$out" '^S3Z8TEST_dwpdrecent' \
        "no dwpdrecent value from ${c%%:*} state"
    expect "$(cat "$smart_state")" '^S S3Z8TEST S3Z8TEST [0-9]+ 23288\.4[0-9]+$' \
        "${c%%:*} state is silently re-seeded"
done

# A device missing for one run keeps its history (transient smartctl
# failure, disk in standby); samples older than two windows are pruned.
rm -f "$TMP"/smart.*.state
{
    printf 'S tabsent ABSENTSERIAL %s 500\n' "$((now - 3600))"
    printf 'S tabsent ABSENTSERIAL %s 100\n' "$((now - 999999))"
} > "$smart_state"
# shellcheck disable=SC2086
$TESTSH "$REPO/extensions/smart/smart.sh" > /dev/null
expect "$(cat "$smart_state")" "^S tabsent ABSENTSERIAL $((now - 3600)) 500\$" \
    "samples of a device not seen this run are carried forward"
expect_not "$(cat "$smart_state")" '^S tabsent ABSENTSERIAL [0-9]+ 100$' \
    "samples older than two windows are pruned"

# DWPD_MIN_HOURS guard: raised above every fixture's power-on hours.
rm -f "$TMP"/smart.*.state
# shellcheck disable=SC2086
out=$(SMART_CFG="$TESTDIR/smart/smart_test_dwpd.cfg" \
    $TESTSH "$REPO/extensions/smart/smart.sh")
expect_not "$out" '_dwpd :' \
    "no lifetime dwpd below DWPD_MIN_HOURS power-on hours"
rm -f "$TMP"/smart.*.state

# --- device naming ----------------------------------------------------
# Default DEVICE_NAMING=serial: the serial names the disk, so its RRD
# files follow it across reboots and slot changes. diskalias() replaces
# the serial, a disk seen twice (multipath) emits data once, SAS
# prints "Serial number:" and eMMC takes its serial from sysfs.
# shellcheck disable=SC2086
out=$(SMART_CFG="$TESTDIR/smart/smart_test_naming.cfg" \
    SMART_SYS_BLOCK="$TESTDIR/smart/sys" \
    $TESTSH "$REPO/extensions/smart/smart.sh")
expect "$out" '^S3Z8TEST_temp : 31$' "serial naming: data line named by serial"
expect "$out" '&green /dev/tssd - Samsung SSD 860 EVO 1TB - S/N S3Z8TEST - health: PASSED' \
    "serial naming: status line shows device path and serial"
expect "$(printf '%s\n' "$out" | grep -c '^S3Z8TEST_temp ')" '^1$' \
    "a disk seen twice (multipath) is reported once"
expect "$out" '&clear /dev/tssd2: RRD data omitted - name "S3Z8TEST" is already used by /dev/tssd' \
    "the second path to the same disk is named in the status"
expect "$out" '^Z1Z0_TEST_0000_temp : 34$' \
    "SAS \"Serial number:\" read; runs of odd characters become one _"
expect "$out" '^Z1Z0_TEST_0000_realloc : 2$' "SAS grown defect list"
expect "$out" 'ST4000NM0023 - S/N Z1Z0-TEST--0000 - health: OK' \
    "status line shows the serial as the drive reports it"
expect "$out" '^bay3_temp : 41$' "diskalias replaces the serial in data lines"
expect_not "$out" '^S5GXTEST_' "no data under the serial once aliased"
expect "$out" '&green /dev/tnvme0 \[bay3\] - Samsung SSD 980 PRO 1TB - S/N S5GXTEST' \
    "status line shows the alias next to the device path"
expect "$out" '^0x1a2b3c4d_wear : 10$' "eMMC named by its sysfs serial"
expect "$out" '&green /dev/tmmc0 - eMMC, MMC 5\.1 - S/N 0x1a2b3c4d - health: Normal' \
    "eMMC status line shows its serial"
expect "$(cat "$TMP/smart.testhost.state" 2>/dev/null)" \
    '^S S3Z8TEST S3Z8TEST [0-9]+ 23288\.4[0-9]+$' \
    "DWPD state is keyed by the serial name"
rm -f "$TMP"/smart.*.state

# DEVICE_NAMING=path: the old behaviour (sda, nvme0); an alias still wins.
# shellcheck disable=SC2086
out=$(SMART_CFG="$TESTDIR/smart/smart_test_naming.cfg" \
    SMART_SYS_BLOCK="$TESTDIR/smart/sys" SMART_TEST_NAMING=path \
    $TESTSH "$REPO/extensions/smart/smart.sh")
expect "$out" '^tssd_temp : 31$' "path naming: data line named by device"
expect "$out" '^tsas_temp : 34$' "path naming: SAS disk named by device"
expect "$out" '^tmmc0_wear : 10$' "path naming: eMMC named by device"
expect "$out" '^bay3_temp : 41$' "path naming: diskalias still applies"
expect_not "$out" '^S3Z8TEST_' "path naming: no serial names"
rm -f "$TMP"/smart.*.state

# Naming regressions: name collisions must suppress only duplicate
# RRD writes, never the SMART/eMMC health checks of another device.
cat > "${TMP}/smart-naming.cfg" <<'EOF'
SMARTCTL="${FAKESMARTCTL}"
USE_SUDO="no"
MMC_DEVICES="none"
device /dev/tssd "" shared
device /dev/tsda "" shared
attrmap "ST4000DM004*" 194 none
EOF
# shellcheck disable=SC2086
out=$(SMART_CFG="${TMP}/smart-naming.cfg" ${TESTSH} "${REPO}/extensions/smart/smart.sh")
expect "${out}" '^status testhost\.smart yellow ' "alias collision does not hide a warning"
expect "${out}" '&yellow /dev/tsda \[shared\]: pending=8' "colliding disk still checked"
expect "${out}" 'RRD data omitted - name "shared" is already used by /dev/tssd' \
    "name conflict explains the omitted graph data"
expect "$(printf '%s\n' "${out}" | grep -c '^shared_temp : ')" '^1$' \
    "alias collision produces only one RRD update"
expect_not "${out}" '^shared_pending :' "different disks do not share an RRD series"

cat > "${TMP}/smart-naming.cfg" <<'EOF'
SMARTCTL="${FAKESMARTCTL}"
USE_SUDO="no"
MMC_DEVICES="none"
device /dev/tssd
device /dev/tssd-failed
EOF
# shellcheck disable=SC2086
out=$(SMART_CFG="${TMP}/smart-naming.cfg" ${TESTSH} "${REPO}/extensions/smart/smart.sh")
expect "${out}" '^status testhost\.smart red ' "second path cannot hide a failed SMART verdict"
expect "${out}" '&red /dev/tssd-failed: SMART health reports "FAILED"' \
    "failure through a second path remains visible"
expect "$(printf '%s\n' "${out}" | grep -c '^S3Z8TEST_temp : ')" '^1$' \
    "second path still produces only one RRD update"

cat > "${TMP}/smart-naming.cfg" <<'EOF'
SMARTCTL="${FAKESMARTCTL}"
USE_SUDO="no"
MMC_DEVICES="none"
device /dev/tssd-unusable
device /dev/tssd
EOF
# shellcheck disable=SC2086
out=$(SMART_CFG="${TMP}/smart-naming.cfg" ${TESTSH} "${REPO}/extensions/smart/smart.sh")
expect "${out}" '^S3Z8TEST_temp : 31$' "unusable first path does not reserve the graph name"
expect_not "${out}" 'RRD data omitted' "first usable response owns the graph name"
expect "${out}" '&clear /dev/tssd-unusable.*: no usable SMART data' \
    "a device answering without SMART data stays clear"
expect "${out}" '^status testhost\.smart green ' \
    "a device without SMART data does not degrade the column"

# smartctl sets exit bit 2 for failed optional commands as well; usable
# output must still be evaluated, not flagged as a failed query.
cat > "${TMP}/smart-naming.cfg" <<'EOF'
SMARTCTL="${FAKESMARTCTL}"
USE_SUDO="no"
MMC_DEVICES="none"
device /dev/tssd-rc4
EOF
# shellcheck disable=SC2086
out=$(SMART_CFG="${TMP}/smart-naming.cfg" ${TESTSH} "${REPO}/extensions/smart/smart.sh")
expect "${out}" '^status testhost\.smart green ' "exit bit 2 with usable output stays green"
expect "${out}" '^S3Z8TEST_temp : 31$' "exit bit 2 with usable output is evaluated"
rm -f "${TMP}"/smart.*.state

# Exit bit 2 with data missing is a failed query: the attributes could
# not be read although the separate health command passed.
cat > "${TMP}/smart-naming.cfg" <<'EOF'
SMARTCTL="${FAKESMARTCTL}"
USE_SUDO="no"
MMC_DEVICES="none"
device /dev/tssd-readfail
EOF
# shellcheck disable=SC2086
out=$(SMART_CFG="${TMP}/smart-naming.cfg" ${TESTSH} "${REPO}/extensions/smart/smart.sh")
expect "${out}" '^status testhost\.smart yellow ' "failed attribute read with PASSED verdict warns"
expect "${out}" '&yellow /dev/tssd-readfail: SMART query incomplete \(smartctl exit 4\)' \
    "incomplete SMART query is named in the summary"
expect "${out}" '^    Read SMART Data failed: Input/output error$' \
    "smartctl's failure message is shown"
expect_not "${out}" 'All monitored disks are healthy' \
    "an incomplete query does not claim healthy disks"
rm -f "${TMP}"/smart.*.state

# Neither data nor verdict, but SMART capable: a failure, not "not applicable".
cat > "${TMP}/smart-naming.cfg" <<'EOF'
SMARTCTL="${FAKESMARTCTL}"
USE_SUDO="no"
MMC_DEVICES="none"
device /dev/tssd-allfail
EOF
# shellcheck disable=SC2086
out=$(SMART_CFG="${TMP}/smart-naming.cfg" ${TESTSH} "${REPO}/extensions/smart/smart.sh")
expect "${out}" '^status testhost\.smart yellow ' "SMART capable device without any data warns"
expect "${out}" '&yellow /dev/tssd-allfail: SMART query failed \(smartctl exit 4\)' \
    "failed SMART query is named in the summary"
rm -f "${TMP}"/smart.*.state

cat > "${TMP}/smart-naming.cfg" <<'EOF'
SMARTCTL="${FAKESMARTCTL}"
USE_SUDO="no"
device /dev/tssd "" tmmc1
MMC_UTILS="${FAKEMMC}"
MMC_DEVICES="/dev/tmmc1"
EOF
# shellcheck disable=SC2086
out=$(SMART_CFG="${TMP}/smart-naming.cfg" ${TESTSH} "${REPO}/extensions/smart/smart.sh")
expect "${out}" '^status testhost\.smart yellow ' "SMART/eMMC collision does not hide wear"
expect "${out}" '&yellow /dev/tmmc1: wear=80' "colliding eMMC is still checked"
expect_not "${out}" '^tmmc1_wear : 80$' "colliding eMMC does not update another disk RRD"
rm -f "${TMP}"/smart.*.state

# Numeric names must neither collide nor mix their DWPD histories.
cat > "${TMP}/smart-naming.cfg" <<'EOF'
SMARTCTL="${FAKESMARTCTL}"
USE_SUDO="no"
MMC_DEVICES="none"
device /dev/tnumeric0
device /dev/tnumeric1
EOF
now=$(date +%s)
{
    printf 'S 001 001 %s 23188\n' "$((now - 25200))"
    printf 'S 1 1 %s 21443\n' "$((now - 25200))"
} > "${smart_state}"
# shellcheck disable=SC2086
out=$(SMART_CFG="${TMP}/smart-naming.cfg" ${TESTSH} "${REPO}/extensions/smart/smart.sh")
expect "${out}" '^001_temp : 31$' "numeric serial keeps its leading zeroes"
expect "${out}" '^1_temp : 41$' "numeric serial 1 is distinct from 001"
expect_rate "${out}" 001_dwpdrecent 0.36959 "001 uses only its own DWPD history"
expect_rate "${out}" 1_dwpdrecent 0.76685 "1 uses only its own DWPD history"
expect "$(printf '%s\n' "${out}" | grep -c '^001_dwpdrecent : ')" '^1$' \
    "numeric serial produces one recent DWPD sample"
cat >> "${TMP}/smart-naming.cfg" <<'EOF'
diskalias 001 padded
diskalias 1 short
EOF
# shellcheck disable=SC2086
out=$(SMART_CFG="${TMP}/smart-naming.cfg" ${TESTSH} "${REPO}/extensions/smart/smart.sh")
expect "${out}" '^padded_temp : 31$' "diskalias matches 001 literally"
expect "${out}" '^short_temp : 41$' "diskalias does not equate 1 with 001"
rm -f "${TMP}"/smart.*.state

# SPLITNCV truncates the whole dataset name at 200 characters. Reserve
# space for _dwpdrecent so even long aliases retain every metric suffix.
long_name=$(awk 'BEGIN { for (i = 0; i < 210; i++) printf "a" }')
short_name=$(printf '%s' "${long_name}" | cut -c 1-189)
cat > "${TMP}/smart-naming.cfg" <<'EOF'
SMARTCTL="${FAKESMARTCTL}"
USE_SUDO="no"
MMC_DEVICES="none"
EOF
printf 'device /dev/tssd "" %s\ndevice /dev/tsdk "" %sb\n' \
    "${long_name}" "${long_name}" >> "${TMP}/smart-naming.cfg"
# shellcheck disable=SC2086
out=$(SMART_CFG="${TMP}/smart-naming.cfg" ${TESTSH} "${REPO}/extensions/smart/smart.sh")
expect "${out}" '^status testhost\.smart yellow ' "healthy disks with a name conflict still warn"
expect "${out}" "^${short_name}_temp : 31$" "long name leaves room for the metric suffix"
expect "${out}" "^${short_name}_wear : 9$" "long name preserves separate metric RRDs"
expect "${out}" "RRD data omitted - name \"${short_name}\" is already used" \
    "names colliding after truncation are detected"
rm -f "${TMP}"/smart.*.state

# sudoers.example: every variant ships commented out and parses, also
# once uncommented. The regular expressions of variant A are checked
# the way sudo applies them (sudoers(5): the arguments joined by single
# spaces, matched as one POSIX ERE) - with grep -E, not with sudo, which
# would need root. The smartctl calls smart.sh really makes must fit.
SMSUDO="$REPO/extensions/smart/sudoers.example"
if grep -Eq '^[[:space:]]*xymon[[:space:]]' "$SMSUDO"; then
    echo "FAIL: smart sudoers.example ships an active rule"
    FAIL=1
else
    echo "ok:   smart sudoers.example ships every rule commented out"
fi
sed 's/^#xymon /xymon /' "$SMSUDO" > "$TMP/smart-sudoers-active"
# Each variant against every visudo found here: classic sudo 1.9.10+
# accepts A, B and C, older classic sudo (EL 8/9) must reject A, sudo-rs
# (Ubuntu 26.04) accepts B. CI runs the same check on Rocky 8, 9 and 10.
for parser in visudo visudo.ws; do
    command -v "$parser" >/dev/null 2>&1 || continue
    if sh "$TESTDIR/smart/sudoers-check.sh" "$parser"; then
        echo "ok:   $parser: smart sudoers.example variants as expected"
    else
        echo "FAIL: $parser: smart sudoers.example variants"
        FAIL=1
    fi
done
# smart_re <command path> -> the argument regexes of variant A for it
smart_re() {
    awk -v cmd="$1" '$1 == "xymon" && $4 == cmd && $5 ~ /^\^/ {
        sub(/^[^^]*/, ""); print }' "$TMP/smart-sudoers-active"
}
smart_re /usr/sbin/smartctl > "$TMP/smart-re-linux"
smart_re /usr/local/sbin/smartctl > "$TMP/smart-re-bsd"
smart_re /usr/bin/mmc > "$TMP/smart-re-mmc"
# smart_allows <regex file> <arguments> -> true if one regex matches
smart_allows() {
    printf '%s\n' "$2" | grep -Eq -f "$1"
}
if [ "$(wc -l < "$TMP/smart-re-linux")" -eq 2 ] &&
   [ "$(wc -l < "$TMP/smart-re-bsd")" -eq 2 ] &&
   [ "$(wc -l < "$TMP/smart-re-mmc")" -eq 1 ]; then
    echo "ok:   variant A has its regular expressions for Linux, FreeBSD and mmc"
else
    echo "FAIL: variant A regular expressions not found in smart sudoers.example"
    FAIL=1
fi
for args in '--version' '--scan' '-i -H -A /dev/sda' '-i -H -A -n standby /dev/sda' \
    '-i -H -A -n standby -d sat /dev/sdb' '-i -H -A -n standby /dev/nvme0' \
    '-i -H -A -d megaraid,0 /dev/sdc' '-i -H -A -n standby /dev/nvme0n1'; do
    if smart_allows "$TMP/smart-re-linux" "$args"; then
        echo "ok:   smart sudo regex allows: smartctl $args"
    else
        echo "FAIL: smart sudo regex rejects: smartctl $args"
        FAIL=1
    fi
done
for args in '-s off /dev/sda' '-t long /dev/sda' '-i -H -A -s off /dev/sda' \
    '-i -H -A /dev/sda /dev/sdb' '-i -H -A -d sat -s off /dev/sda' '-X /dev/sda' \
    '--scan -s off /dev/sda' '-i -H -A /dev/sda1' '-i -H -A --set=standby,now /dev/sda'; do
    if smart_allows "$TMP/smart-re-linux" "$args"; then
        echo "FAIL: smart sudo regex allows: smartctl $args"
        FAIL=1
    else
        echo "ok:   smart sudo regex rejects: smartctl $args"
    fi
done
if smart_allows "$TMP/smart-re-bsd" '-i -H -A -n standby /dev/ada0' &&
   smart_allows "$TMP/smart-re-bsd" '-i -H -A -n standby /dev/nda0' &&
   ! smart_allows "$TMP/smart-re-bsd" '-i -H -A -s off /dev/ada0'; then
    echo "ok:   FreeBSD sudo regex: ada/nda devices yes, -s off no"
else
    echo "FAIL: FreeBSD sudo regex"
    FAIL=1
fi
if smart_allows "$TMP/smart-re-mmc" 'extcsd read /dev/mmcblk0' &&
   ! smart_allows "$TMP/smart-re-mmc" 'extcsd read /dev/mmcblk0 /dev/sda' &&
   ! smart_allows "$TMP/smart-re-mmc" 'extcsd write 0 1 /dev/mmcblk0'; then
    echo "ok:   mmc sudo regex: one eMMC device, read only"
else
    echo "FAIL: mmc sudo regex"
    FAIL=1
fi
# The calls smart.sh makes (fixture device names replaced by a real one).
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s"\nexec "%s" "$@"\n' \
    "$TMP/smartctl-args" "$FAKESMARTCTL" > "$TMP/smartctl-log"
chmod 0755 "$TMP/smartctl-log"
: > "$TMP/smartctl-args"
printf 'SMARTCTL="%s"\nUSE_SUDO=no\nMMC_DEVICES=none\n' "$TMP/smartctl-log" > "$TMP/smart-args.cfg"
printf 'device /dev/tsda "-d sat"\ndevice /dev/tnvme0\n' >> "$TMP/smart-args.cfg"
# shellcheck disable=SC2086
SMART_CFG="$TMP/smart-args.cfg" ${TESTSH} "$REPO/extensions/smart/smart.sh" > /dev/null
echo 'NOSPINUP="no"' >> "$TMP/smart-args.cfg"
# shellcheck disable=SC2086
SMART_CFG="$TMP/smart-args.cfg" ${TESTSH} "$REPO/extensions/smart/smart.sh" > /dev/null
printf 'SMARTCTL="%s"\nUSE_SUDO=no\nMMC_DEVICES=none\n' "$TMP/smartctl-log" > "$TMP/smart-args.cfg"
# shellcheck disable=SC2086
SMART_CFG="$TMP/smart-args.cfg" ${TESTSH} "$REPO/extensions/smart/smart.sh" > /dev/null
sed 's| /dev/[^ ]*$| /dev/sda|' "$TMP/smartctl-args" > "$TMP/smartctl-args-sda"
if grep -q -- '^-i -H -A -n standby -d sat /dev/sda$' "$TMP/smartctl-args-sda" &&
   grep -q -- '^-i -H -A /dev/sda$' "$TMP/smartctl-args-sda" &&
   grep -q -- '^--scan$' "$TMP/smartctl-args-sda" &&
   ! grep -Ev -f "$TMP/smart-re-linux" "$TMP/smartctl-args-sda" | grep -q .; then
    echo "ok:   every smartctl call of smart.sh fits the regular expressions of variant A"
else
    echo "FAIL: smartctl calls of smart.sh outside variant A:"
    grep -Ev -f "$TMP/smart-re-linux" "$TMP/smartctl-args-sda" | sed 's/^/      /'
    FAIL=1
fi
rm -f "${TMP}"/smart.*.state

# ----------------------------------------------------------------------
echo "--- temp ---"
TEMPFIX="$TESTDIR/temp"
EMPTYDIR="$TMP/empty"
mkdir -p "$EMPTYDIR"

# shellcheck disable=SC2086
out=$(TEMP_HWMON_DIR="$TEMPFIX/sys/class/hwmon" TEMP_THERMAL_DIR="$EMPTYDIR" \
    $TESTSH "$REPO/extensions/temp/temp.sh")
expect "$out" '^status testhost\.temp yellow ' \
    "overall temp status is yellow (switch sensor at 85.4 C)"
expect "$out" '&green armada_thermal_temp1 = 78\.1 C' \
    "unlabelled sensor named <chip>_tempN, millidegrees converted"
expect "$out" '&yellow mv88e6xxx_internal = 85\.4 C' \
    "labelled sensor named <chip>_<label>, flagged yellow at TEMP_WARN"
expect "$out" '&green mv88e6xxx_temp2 = 45\.2 C' \
    "second sensor of the same chip reported separately"
expect "$out" '&green mv88e6xxx_internal_2 = 44\.1 C' \
    "duplicate chip/label pair gets a numeric suffix"
expect "$out" '^armada_thermal_temp1 : 78\.1$' "temp NCV line (CPU sensor)"
expect "$out" '^mv88e6xxx_internal : 85\.4$'   "temp NCV line (switch sensor)"
expect "$out" '^mv88e6xxx_internal_2 : 44\.1$' "temp NCV line (deduplicated name)"

# The NCV parser treats "=" like ":", so the human-readable sensor
# lines must be fenced off - otherwise every one of them would become
# an RRD dataset of its own.
view=$(ncv_view "$out")
expect "$view" '^armada_thermal_temp1 : 78\.1$' \
    "NCV block stays visible to the server's parser"
expect_not "$view" '=' \
    "no '=' line reaches the NCV parser (display lines are fenced off)"

# shellcheck disable=SC2086
out=$(TEMP_HWMON_DIR="$TEMPFIX/sys/class/hwmon" TEMP_THERMAL_DIR="$EMPTYDIR" \
    TEMP_CRIT=85 $TESTSH "$REPO/extensions/temp/temp.sh")
expect "$out" '^status testhost\.temp red ' \
    "TEMP_CRIT from the environment turns the column red"

# shellcheck disable=SC2086
out=$(TEMP_HWMON_DIR="$TEMPFIX/sys/class/hwmon" TEMP_THERMAL_DIR="$EMPTYDIR" \
    TEMP_WARN=86 $TESTSH "$REPO/extensions/temp/temp.sh")
expect "$out" '^status testhost\.temp green ' \
    "raised TEMP_WARN turns the column green"

# shellcheck disable=SC2086
out=$(TEMP_HWMON_DIR="$TEMPFIX/sys/class/hwmon" TEMP_THERMAL_DIR="$EMPTYDIR" \
    TEMP_COLUMN=cputemp $TESTSH "$REPO/extensions/temp/temp.sh")
expect "$out" '^status testhost\.cputemp yellow ' \
    "column name is overridable via TEMP_COLUMN"

# shellcheck disable=SC2086
out=$(TEMP_HWMON_DIR="$EMPTYDIR" TEMP_THERMAL_DIR="$TEMPFIX/thermal" \
    $TESTSH "$REPO/extensions/temp/temp.sh")
expect "$out" '^status testhost\.temp green ' \
    "thermal_zone fallback used when no hwmon sensors exist"
expect "$out" '^cpu_thermal : 55\.5$' \
    "thermal zone named after its type, NCV line present"

# shellcheck disable=SC2086
out=$(TEMP_HWMON_DIR="$EMPTYDIR" TEMP_THERMAL_DIR="$EMPTYDIR" \
    $TESTSH "$REPO/extensions/temp/temp.sh")
expect "$out" '^status testhost\.temp clear ' \
    "no sensors at all reports clear, not red"

# Stuck/invalid sensor (e.g. mt7915/mt76 wifi radio hwmon on
# OpenWrt/TurrisOS): a fixed bogus reading of several hundred degrees
# must not turn the column red - it is ignored instead.
# shellcheck disable=SC2086
out=$(TEMP_HWMON_DIR="$TESTDIR/temp/mt7915boot/sys/class/hwmon" \
    TEMP_THERMAL_DIR="$EMPTYDIR" $TESTSH "$REPO/extensions/temp/temp.sh")
expect "$out" '^status testhost\.temp green ' \
    "implausible reading does not turn the column red"
expect "$out" '&clear mt7915_wifi0 = 491\.0 C \(ignored: outside plausible range -40\.\.150 C' \
    "implausible sensor reported as clear with an explanatory note"
expect "$out" '&green cwl_thermal_temp1 = 62\.2 C' \
    "a normal sensor alongside the glitching one is still scored"
expect_not "$out" '^mt7915_wifi0 : ' \
    "implausible reading is excluded from the NCV data"
expect "$out" '^cwl_thermal_temp1 : 62\.2$' \
    "the normal sensor still gets an NCV line"
view=$(ncv_view "$out")
expect_not "$view" '491' \
    "implausible value is invisible to the NCV parser (never hits the RRD)"
expect_not "$view" 'mt7915' \
    "no dataset is created for the stuck sensor at all"
expect "$view" '^cwl_thermal_temp1 : 62\.2$' \
    "the plausible sensor is still graphed"

# Only garbage from hwmon: it must neither hide the thermal zone nor
# pass for a healthy host.
mkdir -p "$TMP/temp-stuck/hwmon0" "$TMP/temp-zone/thermal_zone0"
echo mt7915_wifi0 > "$TMP/temp-stuck/hwmon0/name"
echo 491000 > "$TMP/temp-stuck/hwmon0/temp1_input"
echo cpu_thermal > "$TMP/temp-zone/thermal_zone0/type"
echo 97000 > "$TMP/temp-zone/thermal_zone0/temp"
# shellcheck disable=SC2086
out=$(TEMP_HWMON_DIR="$TMP/temp-stuck" TEMP_THERMAL_DIR="$TMP/temp-zone" \
    $TESTSH "$REPO/extensions/temp/temp.sh")
expect "$out" '^status testhost\.temp red ' \
    "thermal zone is used when hwmon delivers only implausible values"
expect "$out" '^cpu_thermal : 97\.0$' "that thermal zone is graphed"
expect "$out" '&clear mt7915_wifi0_temp1 = 491\.0 C \(ignored' \
    "the implausible hwmon sensor is still listed"
# shellcheck disable=SC2086
out=$(TEMP_HWMON_DIR="$TMP/temp-stuck" TEMP_THERMAL_DIR="$EMPTYDIR" \
    $TESTSH "$REPO/extensions/temp/temp.sh")
expect "$out" '^status testhost\.temp clear ' \
    "no plausible value at all reports clear, not green"
expect "$out" 'temperature of this host is unknown' "the clear status says why"
rm -rf "$TMP/temp-stuck" "$TMP/temp-zone"

# ----------------------------------------------------------------------
echo "--- la ---"
LAFIX="$TESTDIR/la/loadavg"

# shellcheck disable=SC2086
out=$(LA_LOADAVG="$LAFIX" LA_NCPU=4 $TESTSH "$REPO/extensions/la/la.sh")
expect "$out" '^status testhost\.la green ' \
    "la status green (5-min load per core 0.30 below default 1.5)"
expect "$out" '&green load average \(1/5/15 min\)  0\.42  1\.20  0\.30' \
    "all three load values displayed"
expect "$out" '4 CPU core\(s\); the 5-min load per core is 0\.30' \
    "per-core load computed from LA_NCPU"
expect "$out" '^la1 : 0\.42$'  "la NCV line la1"
expect "$out" '^la5 : 1\.20$'  "la NCV line la5"
expect "$out" '^la15 : 0\.30$' "la NCV line la15"

# shellcheck disable=SC2086
out=$(LA_LOADAVG="$LAFIX" LA_NCPU=4 LA_WARN=0.30 \
    $TESTSH "$REPO/extensions/la/la.sh")
expect "$out" '^status testhost\.la yellow ' \
    "LA_WARN from the environment turns the column yellow (0.30 >= 0.30)"

# shellcheck disable=SC2086
out=$(LA_LOADAVG="$LAFIX" LA_NCPU=4 LA_CRIT=0.25 \
    $TESTSH "$REPO/extensions/la/la.sh")
expect "$out" '^status testhost\.la red ' \
    "LA_CRIT from the environment turns the column red"

# shellcheck disable=SC2086
out=$(LA_LOADAVG="$LAFIX" LA_NCPU=4 LA_COLUMN=load \
    $TESTSH "$REPO/extensions/la/la.sh")
expect "$out" '^status testhost\.load green ' \
    "column name is overridable via LA_COLUMN"

# shellcheck disable=SC2086
out=$(LA_LOADAVG="$TMP/no-such-loadavg" $TESTSH "$REPO/extensions/la/la.sh")
expect "$out" '^status testhost\.la clear ' \
    "unreadable load source reports clear, not red"

# ----------------------------------------------------------------------
echo "--- memory ---"
MEMFIX="$TESTDIR/memory/meminfo"

# shellcheck disable=SC2086
out=$(MEM_MEMINFO="$MEMFIX" $TESTSH "$REPO/extensions/memory/memory.sh")
expect "$out" '^status testhost\.mem green ' \
    "memory status green (50% used below default 80), default column \"mem\""
expect "$out" '&green memory used 50\.0% \(1000 MB of 2000 MB, 1000 MB available\)' \
    "used percent and MB summary computed from MemTotal/MemAvailable"
expect "$out" '^used : 50\.0$' "memory NCV line"
expect_not "$out" 'estimated as MemFree' \
    "no estimation note when the kernel provides MemAvailable"

# shellcheck disable=SC2086
out=$(MEM_MEMINFO="$MEMFIX" MEM_WARN=50 \
    $TESTSH "$REPO/extensions/memory/memory.sh")
expect "$out" '^status testhost\.mem yellow ' \
    "MEM_WARN from the environment turns the column yellow (50.0 >= 50)"

# shellcheck disable=SC2086
out=$(MEM_MEMINFO="$MEMFIX" MEM_CRIT=45 \
    $TESTSH "$REPO/extensions/memory/memory.sh")
expect "$out" '^status testhost\.mem red ' \
    "MEM_CRIT from the environment turns the column red"

# shellcheck disable=SC2086
out=$(MEM_MEMINFO="$TESTDIR/memory/meminfo-noavail" \
    $TESTSH "$REPO/extensions/memory/memory.sh")
expect "$out" '^status testhost\.mem green ' \
    "kernel without MemAvailable still reports"
expect "$out" '^used : 65\.6$' \
    "fallback estimate MemFree+Buffers+Cached used"
expect "$out" 'estimated as MemFree \+ Buffers \+ Cached' \
    "estimation note shown when MemAvailable is missing"

# shellcheck disable=SC2086
out=$(MEM_MEMINFO="$TMP/no-such-meminfo" \
    $TESTSH "$REPO/extensions/memory/memory.sh")
expect "$out" '^status testhost\.mem clear ' \
    "missing /proc/meminfo reports clear, not red"

# shellcheck disable=SC2086
out=$(MEM_MEMINFO="$MEMFIX" MEM_COLUMN=memory \
    $TESTSH "$REPO/extensions/memory/memory.sh")
expect "$out" '^status testhost\.memory green ' \
    "column name is overridable via MEM_COLUMN (e.g. back to the stock name)"

# ----------------------------------------------------------------------
echo "--- disk ---"
FAKEDF="$TESTDIR/disk/fakedf"

# Turris data (GNU df): /dev hidden by default, everything below the
# default thresholds -> green
# shellcheck disable=SC2086
out=$(DISK_DF="$FAKEDF" FAKEDF_OUTPUT="$TESTDIR/disk/data/df-turris.txt" \
    $TESTSH "$REPO/extensions/disk/disk.sh")
rc=$?
if [ "$rc" -ne 0 ]; then
    echo "FAIL: disk.sh exited with $rc"
    printf '%s\n' "$out"
    exit 1
fi
expect "$out" '^status testhost\.disk green ' \
    "disk status green (all filesystems below the default 90/95)"
expect "$out" '&green / 40% used \(2\.8G of 7\.3G, 4\.3G free\)' \
    "root filesystem line with human-readable sizes"
expect "$out" '&green /srv 81% used \(356\.3G of 447\.1G, 88\.6G free\)' \
    "81% used stays green below the default thresholds"
expect "$out" '&green /tmp 11% used' \
    "tmpfs mounts other than /dev are reported"
expect "$out" '^/dev/sda +468851544 +373607712 +92898704 +81% /srv$' \
    "df-style table line for the server's disk RRD parser"
expect "$out" '^Device +1024-blocks +Used +Available +Use% Mounted on$' \
    "df-style table header present (\"Device\", never \"Filesystem\")"
expect_not "$out" '% /dev$' \
    "default DISK_EXCLUDE hides /dev from the table"
expect_not "$out" '&(green|yellow|red) /dev ' \
    "default DISK_EXCLUDE hides /dev from the details"
expect "$out" '^&clear 1 filesystem\(s\) hidden \(DISK_EXCLUDE=/dev,/rom\)$' \
    "exclusion note counts the hidden filesystems"
expect_not "$out" ': [0-9.]+ *$' \
    "no \"text : number\" lines that would trigger the server's NCV parser"

# Emulate the server's disk RRD handler (xymond_rrd, do_disk.c) for
# the Unix format: it skips the first line, every line without a "/",
# every line starting with "&" and every line containing " red " or
# " yellow " - and turns EVERY other line into a filesystem RRD named
# after its 6th field ("/" -> ",", a bare "/" -> ",root"). A line with
# fewer than six fields yields an empty name, i.e. a bogus "disk.rrd".
do_disk_rrds() { # do_disk_rrds <output>
    printf '%s\n' "$1" | awk '
        NR == 1                                     { next }
        index($0, "/") == 0                         { next }
        substr($0, 1, 1) == "&"                     { next }
        index($0, " red ") || index($0, " yellow ") { next }
        {
            name = (NF >= 6) ? $6 : ""
            gsub(/\//, ",", name)
            if (name == ",") name = ",root"
            print "disk" name ".rrd"
        }'
}

check_disk_rrds() { # check_disk_rrds <output> <expected list> <description>
    c_got=$(do_disk_rrds "$1" | tr '\n' ' ' | sed 's/  *$//')
    if [ "$c_got" = "$2" ]; then
        echo "ok:   $3"
    else
        echo "FAIL: $3"
        echo "      expected RRDs: $2"
        echo "      got RRDs:      $c_got"
        FAIL=1
    fi
}

# The handler guesses the message format from magic words anywhere in
# the message. "Filesystem" selects the Windows format, which names
# the RRD after the device column instead of the mount point (that is
# how "disk,tmpfs.rrd" gets created); the others pick even more exotic
# formats. None of them may appear in our message.
check_disk_format() { # check_disk_format <output> <description>
    c_bad=""
    for c_w in Filesystem DASD NetAPP "NetWare Volumes" Summary \
               " xfs " " efs " " cxfs " netapp.pl dbcheck.pl; do
        case "$1" in
            *"$c_w"*) c_bad="${c_bad}${c_bad:+, }'${c_w}'" ;;
        esac
    done
    if [ -n "$c_bad" ]; then
        echo "FAIL: $2 (message triggers a non-Unix format guess: $c_bad)"
        FAIL=1
    else
        echo "ok:   $2"
    fi
}

check_disk_format "$out" "no magic word switches the parser off the Unix format"
check_disk_rrds "$out" "disk,root.rrd disk,tmp.rrd disk,srv.rrd" \
    "the parser sees exactly the reported mount points, no bogus RRD"

# BusyBox df from a Zyxel NWA50AX Pro: /rom is 100% full by design
# and must be hidden by default, the overlay is reported
# shellcheck disable=SC2086
out=$(DISK_DF="$FAKEDF" FAKEDF_OUTPUT="$TESTDIR/disk/data/df-nwa.txt" \
    $TESTSH "$REPO/extensions/disk/disk.sh")
expect "$out" '^status testhost\.disk green ' \
    "BusyBox df output parses, 100% /rom does not turn anything red"
expect_not "$out" '&(green|yellow|red) /rom ' \
    "default DISK_EXCLUDE hides the always-full /rom from the details"
expect_not "$out" '% /rom$' \
    "default DISK_EXCLUDE hides /rom from the table"
expect "$out" '&green /overlay 54% used \(15\.8M of 31\.0M, 13\.6M free\)' \
    "overlay partition reported with M-range sizes"
expect "$out" '&green / 54% used' \
    "overlayfs root mount reported separately"
# The regression this guards: with "tmpfs" (no slash) as the first
# device column the server used to name the first RRD after the
# device - "disk,tmpfs.rrd" instead of "disk,tmp.rrd" - and the
# footer note produced an extra, nameless "disk.rrd".
check_disk_format "$out" "BusyBox df output keeps the parser on the Unix format"
check_disk_rrds "$out" "disk,tmp.rrd disk,overlay.rrd disk,root.rrd" \
    "a slash-less first device column still yields mount-point RRDs"

# Global thresholds from the environment
# shellcheck disable=SC2086
out=$(DISK_DF="$FAKEDF" FAKEDF_OUTPUT="$TESTDIR/disk/data/df-nwa.txt" \
    DISK_WARN=50 $TESTSH "$REPO/extensions/disk/disk.sh")
expect "$out" '^status testhost\.disk yellow ' \
    "DISK_WARN from the environment turns the column yellow"
expect "$out" '&yellow /overlay 54% used .*reached the yellow threshold \(50%\)' \
    "yellow filesystem line names the threshold"
expect "$out" '&green /tmp 1% used' \
    "filesystems below the threshold stay green in a yellow report"

# shellcheck disable=SC2086
out=$(DISK_DF="$FAKEDF" FAKEDF_OUTPUT="$TESTDIR/disk/data/df-nwa.txt" \
    DISK_CRIT=54 $TESTSH "$REPO/extensions/disk/disk.sh")
expect "$out" '^status testhost\.disk red ' \
    "DISK_CRIT from the environment turns the column red"
expect "$out" '&red /overlay 54% used .*reached the red threshold \(54%\)' \
    "red filesystem line names the threshold"

# Per-mount thresholds: /srv gets 80/90, the rest keeps the defaults
# shellcheck disable=SC2086
out=$(DISK_DF="$FAKEDF" FAKEDF_OUTPUT="$TESTDIR/disk/data/df-turris.txt" \
    DISK_THRESHOLDS="/srv:80:90" $TESTSH "$REPO/extensions/disk/disk.sh")
expect "$out" '^status testhost\.disk yellow ' \
    "DISK_THRESHOLDS pattern turns /srv yellow"
expect "$out" '&yellow /srv 81% used .*reached the yellow threshold \(80%\)' \
    "per-mount threshold applied to the matching mount"
expect "$out" '&green / 40% used' \
    "non-matching mounts keep the global thresholds"
expect "$out" '^&clear Per-mount thresholds apply \(DISK_THRESHOLDS=/srv:80:90\)$' \
    "per-mount thresholds noted in the footer"
check_disk_rrds "$out" "disk,root.rrd disk,tmp.rrd disk,srv.rrd" \
    "the DISK_THRESHOLDS note feeds no bogus RRD to the disk parser"

# Many patterns: the comma-joined footer lists must stay single
# fields, or the disk parser would read a pattern as a mount point
# shellcheck disable=SC2086
out=$(DISK_DF="$FAKEDF" FAKEDF_OUTPUT="$TESTDIR/disk/data/df-turris.txt" \
    DISK_THRESHOLDS="/a:1:2 /b:3:4 /srv:80:90" \
    DISK_EXCLUDE="/dev /rom /nosuch /other*" \
    $TESTSH "$REPO/extensions/disk/disk.sh")
expect "$out" '^status testhost\.disk yellow ' \
    "long pattern lists still evaluate correctly"
check_disk_rrds "$out" "disk,root.rrd disk,tmp.rrd disk,srv.rrd" \
    "long pattern lists feed no bogus RRD to the disk parser"

# DISK_EXCLUDE patterns also match the device column
# shellcheck disable=SC2086
out=$(DISK_DF="$FAKEDF" FAKEDF_OUTPUT="$TESTDIR/disk/data/df-turris.txt" \
    DISK_EXCLUDE="tmpfs /rom" $TESTSH "$REPO/extensions/disk/disk.sh")
expect_not "$out" '/tmp' \
    "DISK_EXCLUDE matches the device column (tmpfs hides /tmp)"
expect "$out" '^&clear 2 filesystem\(s\) hidden \(DISK_EXCLUDE=tmpfs,/rom\)$' \
    "both tmpfs mounts counted as hidden"
expect "$out" '&green /srv 81% used' \
    "real filesystems survive a device-column exclude"

# Column name override
# shellcheck disable=SC2086
out=$(DISK_DF="$FAKEDF" FAKEDF_OUTPUT="$TESTDIR/disk/data/df-nwa.txt" \
    DISK_COLUMN=df $TESTSH "$REPO/extensions/disk/disk.sh")
expect "$out" '^status testhost\.df green ' \
    "column name is overridable via DISK_COLUMN"

# Blanks in the device name (CIFS share) must not shift the columns; the
# table keeps six fields, or the server names the RRD after the wrong one.
cat > "$TMP/df-blank.txt" <<'EOF'
Filesystem           1024-blocks      Used Available Capacity Mounted on
/dev/sda1               10000000   5000000   5000000      50% /
//nas/My Share          10000000   9900000    100000      99% /mnt/nas
//nas/A 1 B 2            1000000    100000    900000      10% /mnt/a
EOF
# shellcheck disable=SC2086
out=$(DISK_DF="$FAKEDF" FAKEDF_OUTPUT="$TMP/df-blank.txt" \
    $TESTSH "$REPO/extensions/disk/disk.sh")
expect "$out" '^status testhost\.disk red ' \
    "a full filesystem with a blank in its device name is reported"
expect "$out" '^&red /mnt/nas 99% used ' "its detail line names the mount point"
expect "$out" '^//nas/My_Share +10000000 +9900000 +100000 +99% /mnt/nas$' \
    "blanks in the device become underscores in the table"
expect "$out" '^&green /mnt/a 10% used ' "numbers in the device name are no columns"
check_disk_rrds "$out" "disk,root.rrd disk,mnt,nas.rrd disk,mnt,a.rrd" \
    "devices with blanks feed the right RRDs"
# shellcheck disable=SC2086
out=$(DISK_DF="$FAKEDF" FAKEDF_OUTPUT="$TMP/df-blank.txt" DISK_EXCLUDE="//nas/My_*" \
    $TESTSH "$REPO/extensions/disk/disk.sh")
expect_not "$out" '/mnt/nas' "DISK_EXCLUDE matches the device with underscores"
rm -f "$TMP/df-blank.txt"

# df produces nothing usable -> clear
# shellcheck disable=SC2086
out=$(DISK_DF="$FAKEDF" FAKEDF_OUTPUT=/dev/null FAKEDF_RC=1 \
    $TESTSH "$REPO/extensions/disk/disk.sh")
expect "$out" '^status testhost\.disk clear ' \
    "unusable df output reports clear, not red"
expect "$out" 'no usable filesystem lines' "unusable-output note present"
check_disk_rrds "$out" "" \
    "the unusable-output note feeds no RRD to the disk parser"

# No df at all -> clear
# shellcheck disable=SC2086
out=$(DISK_DF="$TMP/no-such-df" $TESTSH "$REPO/extensions/disk/disk.sh")
expect "$out" '^status testhost\.disk clear ' \
    "missing df reports clear, not red"
expect "$out" 'df not found' "missing df hint present"
check_disk_rrds "$out" "" \
    "an absolute DISK_DF path in the note feeds no RRD to the disk parser"

# ----------------------------------------------------------------------
echo "--- procs ---"
FAKEPS="$TESTDIR/procs/fakeps"
PROCSH="$REPO/extensions/procs/procs.sh"
unset PROCS_MODE PROCS_RULES PROCS_COLUMN PROCS_OSTYPE PROCS_CLASS \
    PROCS_PSLIST PROCS_PSFORMAT PROCS_CFG 2>/dev/null || true

procs_run() { # procs_run <fakeps kind> [VAR=value ...] - run procs.sh
    pr_kind=$1
    shift
    # shellcheck disable=SC2086  # TESTSH may be multi-word ("busybox sh")
    env PROCS_PS="$FAKEPS" FAKEPS_KIND="$pr_kind" "$@" $TESTSH "$PROCSH"
}

# ps_section <client message> -> the [ps] section, as xymond_client's
# splitmsg() cuts it out.
ps_section() {
    printf '%s\n' "$1" | awk '/^\[/ { on = ($0 == "[ps]"); next } on'
}

# ps_cmds <ps listing> <header word> -> the command of every line the
# way unix_procs_report() (xymond_client.c) sees it: from the offset of
# the header word in the FIRST line, header included, lines not longer
# than that offset skipped.
ps_cmds() {
    printf '%s\n' "$1" | awk -v h="$2" '
        NR == 1 { ofs = index($0, h) - 1; if (ofs < 0) exit 1 }
        length($0) > ofs { print substr($0, ofs + 1) }'
}

# expect_cmd <commands> <exact command> <description>
expect_cmd() {
    if printf '%s\n' "$1" | grep -Fxq -- "$2"; then
        echo "ok:   $3"
    else
        echo "FAIL: $3 (no command line \"$2\")"
        FAIL=1
    fi
}

# --- server mode: the client message -------------------------------------
out=$(procs_run procps)
expect "$out" '^client testhost\.linux$' \
    "server mode sends a client message for the linux backend"
expect "$out" '^\[date\]$' "client message has a [date] section"
psout=$(ps_section "$out")
if [ "$psout" = "$(cat "$TESTDIR/procs/ps-procps.txt")" ]; then
    echo "ok:   procps output goes to the server unchanged"
else
    echo "FAIL: procps output was altered"
    FAIL=1
fi
expect_not "$out" '^\[(df|uptime|free|msgs|ports|inode)\]$' \
    "no other client sections (cpu, disk, memory, msgs columns stay untouched)"
cmds=$(ps_cmds "$psout" CMD)
expect_cmd "$cmds" ' \_ /usr/sbin/hostapd -s -g /var/run/hostapd/global' \
    "procps: the server finds the command after the CMD offset"

out=$(procs_run procps-noforest)
psout=$(ps_section "$out")
expect "$psout" ' CMD$' "procps without the forest option still delivers the full format"

out=$(procs_run procps PROCS_CLASS=router PROCS_OSTYPE=linux)
expect "$out" '^client testhost\.linux router$' "PROCS_CLASS is sent as the client class"

# BusyBox without CONFIG_DESKTOP: "ps ww", rewritten into fixed columns.
out=$(procs_run busybox)
psout=$(ps_section "$out")
expect "$psout" '^ +PID +PPID +USER +STAT +VSZ +RSS CMD$' \
    "busybox: header rewritten with a CMD column"
cmds=$(ps_cmds "$psout" CMD)
expect_cmd "$cmds" '/usr/sbin/hostapd -s -g /var/run/hostapd/global' \
    "busybox: STAT with a blank (\"S <\") does not shift the command"
expect_cmd "$cmds" '/bin/sh /usr/lib/xymon-standalone/xymon-run.sh all' \
    "busybox: a PID wider than 5 digits does not shift the command"
expect_cmd "$cmds" '/usr/sbin/dnsmasq -C /var/etc/dnsmasq.conf.cfg01411c -k -x /var/run/dnsmasq/dnsmasq.cfg01411c.pid' \
    "busybox: long command lines are complete (ps ww)"
expect_cmd "$cmds" '[zombie]' "busybox: numeric user and zombie line parsed"
if [ "$(printf '%s\n' "$cmds" | sed -n '$=')" -eq 13 ]; then
    echo "ok:   busybox: every process line is kept"
else
    echo "FAIL: busybox: process lines lost or added"
    FAIL=1
fi
expect "$psout" ' 2873 +- root +S< ' "busybox: STAT blanks removed, missing PPID shown as -"
expect "$psout" ' longuser ' "busybox: user name kept as BusyBox prints it"

# BusyBox with CONFIG_DESKTOP: "ps -o ...", columns grow past their width.
out=$(procs_run busybox-desktop)
psout=$(ps_section "$out")
cmds=$(ps_cmds "$psout" CMD)
expect_cmd "$cmds" 'ps -o stat,pid,ppid,user,vsz,rss,args' \
    "busybox -o: columns grown past their width do not shift the command"
expect_cmd "$cmds" '/usr/sbin/hostapd -s -g /var/run/hostapd/global' \
    "busybox -o: STAT with a blank does not shift the command"
expect "$psout" '^ 123457  123456 root +R +1992 +700 ' "busybox -o: PPID and RSS kept"

# FreeBSD: the FreeBSD client's command, COMMAND header, freebsd backend.
out=$(procs_run freebsd PROCS_PSFORMAT=freebsd)
expect "$out" '^client testhost\.freebsd$' "FreeBSD format is sent to the freebsd backend"
psout=$(ps_section "$out")
if [ "$psout" = "$(cat "$TESTDIR/procs/ps-freebsd.txt")" ]; then
    echo "ok:   FreeBSD ps output goes to the server unchanged"
else
    echo "FAIL: FreeBSD ps output was altered"
    FAIL=1
fi

# A fixed PROCS_PSFORMAT skips the other attempts.
out=$(procs_run busybox PROCS_PSFORMAT=procps)
expect "$out" '^status testhost\.procs clear ' "PROCS_PSFORMAT=procps does not fall back to BusyBox"

# Sending: the message is the second argument of $XYMON, the server's
# answer (client-local.cfg) is discarded, a failed send is an error.
cat > "$TMP/fakexymon" <<'XEOF'
#!/bin/sh
printf '%s\n' "$1" > "$FAKEXYMON_DIR/server"
case "${2}" in
    @) cat > "${FAKEXYMON_DIR}/message" ;;
    *) printf '%s\n' "${2}" > "${FAKEXYMON_DIR}/message" ;;
esac
echo "[clientconfig from the server]"
exit "${FAKEXYMON_RC:-0}"
XEOF
chmod +x "$TMP/fakexymon"
mkdir -p "$TMP/fx"
out=$(procs_run procps XYMON="$TMP/fakexymon" XYMSRV=xymon.example \
    FAKEXYMON_DIR="$TMP/fx")
rc=$?
expect "$(cat "$TMP/fx/message")" '^client testhost\.linux$' "client message handed to \$XYMON"
expect "$(cat "$TMP/fx/server")" '^xymon\.example$' "client message sent to \$XYMSRV"
if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
    echo "ok:   the server's answer to the client message is discarded"
else
    echo "FAIL: procs.sh printed the server's answer or failed (rc $rc)"
    FAIL=1
fi
if procs_run procps XYMON="$TMP/fakexymon" XYMSRV=xymon.example \
    FAKEXYMON_DIR="$TMP/fx" FAKEXYMON_RC=1 >/dev/null 2>&1; then
    echo "FAIL: a failed send went unnoticed"
    FAIL=1
else
    echo "ok:   a failed send is reported by the exit code"
fi

# Large reports must not be passed as an exec argument: Linux limits
# each argument to 128 KiB even where ARG_MAX is much higher.
for mode in server local; do
    out=$(procs_run procps-large PROCS_MODE="${mode}" XYMON="$TMP/fakexymon" \
        XYMSRV=xymon.example FAKEXYMON_DIR="$TMP/fx")
    rc=$?
    bytes=$(wc -c < "$TMP/fx/message")
    if [ "${rc}" -eq 0 ] && [ "${bytes}" -gt 131072 ] && [ -z "${out}" ]; then
        echo "ok:   large ${mode} report is delivered completely through stdin"
    else
        echo "FAIL: large ${mode} report was not delivered (rc ${rc}, ${bytes} bytes)"
        FAIL=1
    fi
    # Check the tail as well as size, to catch truncated streaming.
    expect "$(tail -n 1 "$TMP/fx/message")" 'ps -Aww f -o' \
        "large ${mode} report retains its final process"
done

# Transport failures must reach the runner in local mode and on clear
# prerequisite reports, just as they already do for a client message.
for scenario in local clear; do
    kind=procps
    mode=local
    if [ "${scenario}" = clear ]; then kind=broken; mode=server; fi
    if procs_run "${kind}" PROCS_MODE="${mode}" XYMON="$TMP/fakexymon" \
        XYMSRV=xymon.example FAKEXYMON_DIR="$TMP/fx" FAKEXYMON_RC=1 \
        >"$TMP/procs-send.out" 2>"$TMP/procs-send.err"; then
        echo "FAIL: failed ${scenario} send went unnoticed"
        FAIL=1
    else
        echo "ok:   failed ${scenario} send returns an error"
    fi
    expect "$(cat "$TMP/procs-send.err")" 'sending the process report failed' \
        "failed ${scenario} send explains the error"
done

# --- local mode: the rules checked like xymond_client ----------------------
# xymond-<kind>.txt were produced by the real xymond_client (Xymon
# 4.3.30, --local) from the client messages above and the rules in
# rules.txt (see there): the local mode must come to the same result.
RULES=$(cat "$TESTDIR/procs/rules.txt")
for kind in procps busybox-desktop busybox busybox-noopts freebsd; do
    fmt=auto
    [ "$kind" = freebsd ] && fmt=freebsd
    out=$(procs_run "$kind" PROCS_MODE=local PROCS_RULES="$RULES" PROCS_PSFORMAT="$fmt")
    got=$(printf '%s\n' "$out" | awk '
        NR == 1 { sub(/ [A-Z][a-z][a-z] [A-Z][a-z][a-z] .* - /, " - "); print; next }
        /^&/ { print; next } { exit }')
    if [ "$got" = "$(cat "$TESTDIR/procs/xymond-$kind.txt")" ]; then
        echo "ok:   local mode ($kind) matches xymond_client"
    else
        echo "FAIL: local mode ($kind) differs from xymond_client:"
        printf '%s\n' "$got" | diff "$TESTDIR/procs/xymond-$kind.txt" - | sed 's/^/      /'
        FAIL=1
    fi
done

out=$(procs_run procps PROCS_MODE=local PROCS_RULES="$RULES")
expect "$out" '^$' "local mode: blank line between the checks and the listing"
expect "$out" ' CMD$' "local mode: the process list is appended"
expect "$out" 'logger -t cron "a&amp;b &lt;done&gt;"$' \
    "local mode: the listing is HTML-quoted like prehtmlquoted()"
if [ "$(printf '%s\n' "$out" | grep -c ' CMD$')" -eq 1 ]; then
    echo "ok:   local mode: the listing appears once"
else
    echo "FAIL: local mode: the listing is missing or repeated"
    FAIL=1
fi

out=$(procs_run procps PROCS_MODE=local PROCS_RULES="$RULES" PROCS_PSLIST=no)
expect_not "$out" ' CMD$' "PROCS_PSLIST=no leaves the listing out"

out=$(procs_run procps PROCS_MODE=local)
expect "$out" '^status testhost\.procs clear .* - Processes ok$' \
    "local mode without rules: clear, like the server"
expect "$out" '^&clear No process checks defined$' "no-rules text as on the server"

out=$(procs_run procps PROCS_MODE=local PROCS_RULES='
# only the router daemons
dnsmasq 1 1
hostapd')
expect "$out" '^status testhost\.procs green .* - Processes ok$' "local mode: all rules met is green"
expect_not "$out" 'only the router' "comment lines in PROCS_RULES are ignored"

out=$(procs_run procps PROCS_MODE=local PROCS_COLUMN=psx PROCS_RULES='dnsmasq')
expect "$out" '^status testhost\.psx green ' "PROCS_COLUMN names the local mode column"

out=$(procs_run busybox-noopts PROCS_MODE=local PROCS_RULES='dnsmasq')
expect "$out" 'may cut command lines' "busybox without wide output: the cut lines are noted"
out=$(procs_run busybox PROCS_MODE=local PROCS_RULES='dnsmasq')
expect_not "$out" 'may cut command lines' "busybox with ps ww: no note"

out=$(procs_run procps PROCS_MODE=local PROCS_RULES='"%(" 1')
expect "$out" '^status testhost\.procs clear ' "an invalid regex reports clear, not a wrong color"
expect "$out" 'could not be evaluated' "invalid-rule note present"

# ERE matching uses Xymon's case-insensitive default. Plain substring
# rules remain case-sensitive; (?-i) explicitly opts out for regexes.
out=$(procs_run procps PROCS_MODE=local PROCS_RULES='"%^/USR/SBIN/HOSTAPD" 1 1
"%(?-i)^/USR/SBIN/HOSTAPD" 0 0
"%(?-i)^/usr/sbin/hostapd" 1 1
HOSTAPD 0 0
"%[[:upper:]]*HOSTAPD" 1 1')
expect "$out" '^status testhost\.procs green ' \
    "local regex case handling matches Xymon, including explicit case sensitivity"
expect "$out" '^&green %\^/USR/SBIN/HOSTAPD \(found 1,' \
    "uppercase regex finds the lower-case daemon"

# Inline comments must not become positional min/max parameters.
# Quoted hash signs are part of the pattern or label.
out=$(procs_run procps PROCS_MODE=local PROCS_RULES='dnsmasq # required daemon
"%hostapd" 1 1 "TEXT=WiFi # daemon" # explanation
"%#not-a-command" 0 0
"%[" 0 0 # invalid regex must still be rejected')
expect "$out" '^status testhost\.procs clear ' "invalid regex after commented rules still fails validation"
out=$(procs_run procps PROCS_MODE=local PROCS_RULES='dnsmasq # required daemon
"%hostapd" 1 1 "TEXT=WiFi # daemon" # explanation
"%#not-a-command" 0 0')
expect "$out" '^status testhost\.procs green ' "inline comments preserve default process limits"
expect "$out" '^&green WiFi # daemon \(found 1,' "quoted TEXT retains spaces and hash signs"
expect "$out" '^&green %#not-a-command \(found 0,' "quoted regex retains its hash sign"

out=$($TESTSH "$PROCSH" --help)
expect "$out" '^Usage: procs\.sh' "procs help is available without collecting data"
expect_not "$out" '^client |^status ' "help sends no report"

# Config file
printf 'PROCS_MODE="local"\nPROCS_RULES="dnsmasq 2"\n' > "$TMP/procs.cfg"
out=$(procs_run procps PROCS_CFG="$TMP/procs.cfg")
expect "$out" '^&red dnsmasq \(found 1, req\. 2 or more\)$' "procs.cfg is read"

# --- no usable ps ------------------------------------------------------------
out=$(procs_run broken)
expect "$out" '^status testhost\.procs clear ' "unusable ps reports clear, not red"
expect "$out" 'no usable process list' "unusable-ps note present"
out=$(procs_run procps PROCS_PS="$TMP/no-such-ps")
expect "$out" '^status testhost\.procs clear ' "missing ps reports clear"
expect "$out" 'ps not found' "missing ps hint present"
out=$(procs_run procps PROCS_MODE=nonsense)
expect "$out" '^&clear Unknown PROCS_MODE' "an unknown PROCS_MODE reports clear"

# ----------------------------------------------------------------------
echo "--- opkg ---"
export FAKEOPKG="$TESTDIR/opkg/fakeopkg"
export FAKEOPKG_LISTSDIR="$TMP/opkg-lists"
export FAKEOPKG_LOG="$TMP/opkg-calls"
export OPKG_CFG="$TESTDIR/opkg/opkg_test.cfg"
unset FAKEOPKG_UPDATE_RC FAKEOPKG_LIST_RC FAKEOPKG_UPGRADABLE FAKEOPKG_DATE 2>/dev/null || true
OPKG_STATE="$TMP/opkg.testhost.state"
rm -f "$OPKG_STATE"
# opkg_ago SECONDS -> move the times in the state file back
opkg_ago() {
    awk -v s="$1" '$1 == "ok" || $1 == "try" { $2 -= s } { print }' "$OPKG_STATE" > "$OPKG_STATE.new" &&
        mv "$OPKG_STATE.new" "$OPKG_STATE"
}
# opkg_updates -> how often the runs since the last reset called "opkg update"
opkg_updates() { grep -c '^update$' "$FAKEOPKG_LOG" || true; }

# Missing lists + OPKG_UPDATE=auto (default): the extension must run
# "opkg update" itself (the fake creates the lists), then report green
rm -rf "$FAKEOPKG_LISTSDIR"
: > "$FAKEOPKG_LOG"
# shellcheck disable=SC2086
out=$($TESTSH "$REPO/extensions/opkg/opkg.sh")
rc=$?
if [ "$rc" -ne 0 ]; then
    echo "FAIL: opkg.sh exited with $rc"
    printf '%s\n' "$out"
    exit 1
fi
expect "$out" '^status testhost\.opkg green ' \
    "no upgradable packages reports green"
expect "$(cat "$FAKEOPKG_LOG")" '^update$' \
    "missing package lists trigger opkg update"
expect "$out" 'refreshed by this run' \
    "status notes that this run refreshed the lists"
expect "$out" '&green all packages are up to date' \
    "up-to-date detail line present"
expect "$out" '^updates : 0$'  "opkg NCV line updates"
expect "$out" '^critical : 0$' "opkg NCV line critical"

# Fresh lists (just created by the fake): no update call
: > "$FAKEOPKG_LOG"
# shellcheck disable=SC2086
out=$($TESTSH "$REPO/extensions/opkg/opkg.sh")
expect_not "$(cat "$FAKEOPKG_LOG")" '^update$' \
    "fresh lists do not trigger opkg update"
expect "$out" '^status testhost\.opkg green ' \
    "fresh lists still report green"

# Stale lists (mtime far in the past): update runs again
rm -f "$OPKG_STATE"
touch -t 202001010000 "$FAKEOPKG_LISTSDIR/base"
: > "$FAKEOPKG_LOG"
# shellcheck disable=SC2086
out=$($TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$(cat "$FAKEOPKG_LOG")" '^update$' \
    "stale lists trigger opkg update"
expect "$out" '^status testhost\.opkg green ' \
    "refreshed stale lists report green"

# The list of a removed feed is never refreshed again: it must not
# trigger "opkg update" in every run until the next reboot.
mkdir -p "$TMP/opkgconf/opkg"
echo 'lists_dir ext /var/opkg-lists' > "$TMP/opkgconf/opkg.conf"
printf 'src/gz base https://feeds.example.org/base\n#src/gz gone https://feeds.example.org/gone\n' \
    > "$TMP/opkgconf/opkg/distfeeds.conf"
touch -t 202001010000 "$FAKEOPKG_LISTSDIR/gone" "$FAKEOPKG_LISTSDIR/gone.sig"
: > "$FAKEOPKG_LOG"
# shellcheck disable=SC2086
out=$(OPKG_CONF="$TMP/opkgconf/opkg.conf" $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect_not "$(cat "$FAKEOPKG_LOG")" '^update$' \
    "the old list of a removed feed does not trigger opkg update"
# shellcheck disable=SC2086
out=$(OPKG_CONF="$TMP/opkgconf/opkg.conf" OPKG_UPDATE=never $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$out" '^status testhost\.opkg green ' \
    "nor does it warn with OPKG_UPDATE=never"
# One stale list of a configured feed is enough, also its signature.
for ol in base base.sig; do
    rm -f "$OPKG_STATE"
    touch "$FAKEOPKG_LISTSDIR/base" "$FAKEOPKG_LISTSDIR/base.sig"
    touch -t 202001010000 "$FAKEOPKG_LISTSDIR/$ol"
    : > "$FAKEOPKG_LOG"
    # shellcheck disable=SC2086
    out=$(OPKG_CONF="$TMP/opkgconf/opkg.conf" $TESTSH "$REPO/extensions/opkg/opkg.sh")
    expect "$(cat "$FAKEOPKG_LOG")" '^update$' \
        "a stale $ol of a configured feed triggers opkg update"
done
rm -f "$FAKEOPKG_LISTSDIR/base.sig"
# Fresh lists for other feeds and a signature for the missing one
# cannot make an incomplete package view look up to date. Check an
# explicit opkg.conf.d layout too.
mkdir -p "$TMP/opkgconf/custom"
printf 'src/gz base https://feeds.example.org/base\nsrc/gz extra https://feeds.example.org/extra\n' \
    > "$TMP/opkgconf/custom/distfeeds.conf"
touch "$FAKEOPKG_LISTSDIR/extra.sig"
rm -f "$OPKG_STATE"
: > "$FAKEOPKG_LOG"
# shellcheck disable=SC2086
out=$(OPKG_CONF="$TMP/opkgconf/opkg.conf" OPKG_CONF_DIR="$TMP/opkgconf/custom" \
    OPKG_MAXAGE=0 $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$(cat "$FAKEOPKG_LOG")" '^update$' "a missing configured feed triggers refresh even with age checks off"
expect "$out" '^status testhost\.opkg yellow .* - no updates found, package lists incomplete$' \
    "a refresh that leaves a feed missing cannot report green"
expect "$out" '^    extra$' "the missing feed is named even when its signature exists"
expect_not "$out" 'up to date|^updates :' "incomplete lists claim no up-to-date host and no graph value"
: > "$FAKEOPKG_LOG"
# shellcheck disable=SC2086
out=$(OPKG_CONF="$TMP/opkgconf/opkg.conf" OPKG_CONF_DIR="$TMP/opkgconf/custom" \
    OPKG_UPDATE=never $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$out" '^status testhost\.opkg yellow .*package lists incomplete' "external refresh mode still reports missing feeds"
expect_not "$(cat "$FAKEOPKG_LOG")" '^update$' "external refresh mode leaves downloads to the scheduler"
rm -f "$FAKEOPKG_LISTSDIR/extra.sig"

# A feed that is gone for good (update fails, no list) must not hide a
# security update of the others, nor load all lists every 4 minutes.
rm -f "$OPKG_STATE"
: > "$FAKEOPKG_LOG"
ol_red=0
for ol in 1 2 3 4; do
    # shellcheck disable=SC2086
    out=$(OPKG_CONF="$TMP/opkgconf/opkg.conf" OPKG_CONF_DIR="$TMP/opkgconf/custom" \
        FAKEOPKG_UPDATE_RC=1 FAKEOPKG_UPGRADABLE="$TESTDIR/opkg/data/upgradable-critical.txt" \
        $TESTSH "$REPO/extensions/opkg/opkg.sh")
    if printf '%s\n' "$out" | grep -q '^status testhost\.opkg red .*(2 critical), package lists incomplete$'; then
        ol_red=$((ol_red + 1))
    fi
    [ "$ol" -ne 3 ] || opkg_ago 301
done
expect "$ol_red" '^4$' "critical updates stay red while one feed has no list"
expect "$(opkg_updates)" '^2$' "a failed update is repeated after 5 minutes, not in every run"
expect "$out" '^&yellow opkg update failed \(2 time\(s\), last try 0 minute\(s\) ago, next one in 10 minute\(s\)\)' \
    "the status says when the next try is due"
opkg_ago 301
# shellcheck disable=SC2086
out=$(OPKG_CONF="$TMP/opkgconf/opkg.conf" OPKG_CONF_DIR="$TMP/opkgconf/custom" \
    FAKEOPKG_UPDATE_RC=1 $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$(opkg_updates)" '^2$' "the wait doubles with every failure"
expect "$out" 'last try 5 minute\(s\) ago, next one in 5 minute' "a run without a try shows the time left"
expect "$out" '^    .*opkg_download: Failed to download' "and still shows why the last one failed"
printf 'try %s 40\n' "$(($(date +%s) - 3601))" > "$OPKG_STATE"
# shellcheck disable=SC2086
out=$(OPKG_CONF="$TMP/opkgconf/opkg.conf" OPKG_CONF_DIR="$TMP/opkgconf/custom" \
    FAKEOPKG_UPDATE_RC=1 $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$(opkg_updates)" '^3$' "the wait never exceeds OPKG_RETRY (60 minutes)"
printf 'try %s 3\n' "$(($(date +%s) + 9999))" > "$OPKG_STATE"
# shellcheck disable=SC2086
out=$(OPKG_CONF="$TMP/opkgconf/opkg.conf" OPKG_CONF_DIR="$TMP/opkgconf/custom" \
    FAKEOPKG_UPDATE_RC=1 $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$(opkg_updates)" '^4$' "a time in the future (clock set back) does not block the update"

# GNU wget gives the lists the date they have on the server, so they look
# months old right after "opkg update": one update a day all the same.
touch "$FAKEOPKG_LISTSDIR/extra"
rm -f "$OPKG_STATE"
: > "$FAKEOPKG_LOG"
touch -t 202001010000 "$FAKEOPKG_LISTSDIR/base" "$FAKEOPKG_LISTSDIR/extra"
for ol in 1 2 3; do
    # shellcheck disable=SC2086
    out=$(OPKG_CONF="$TMP/opkgconf/opkg.conf" OPKG_CONF_DIR="$TMP/opkgconf/custom" \
        FAKEOPKG_DATE=202001010000 $TESTSH "$REPO/extensions/opkg/opkg.sh")
done
expect "$(opkg_updates)" '^1$' "lists dated by the server are not refreshed in every run"
expect "$out" '^status testhost\.opkg green ' "and do not count as stale after a successful update"
opkg_ago 86401
# shellcheck disable=SC2086
out=$(OPKG_CONF="$TMP/opkgconf/opkg.conf" OPKG_CONF_DIR="$TMP/opkgconf/custom" \
    FAKEOPKG_DATE=202001010000 $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$(opkg_updates)" '^2$' "they are refreshed again after OPKG_MAXAGE hours"
rm -f "$FAKEOPKG_LISTSDIR/extra" "$OPKG_STATE"

# An inventory with no matching list is incomplete even if old files
# from previously configured feeds still exist.
printf 'src/gz other https://feeds.example.org/other\n' > "$TMP/opkgconf/opkg/distfeeds.conf"
: > "$FAKEOPKG_LOG"
# shellcheck disable=SC2086
out=$(OPKG_CONF="$TMP/opkgconf/opkg.conf" $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$(cat "$FAKEOPKG_LOG")" '^update$' \
    "leftover lists cannot substitute for any configured feed"
rm -rf "$TMP/opkgconf"
rm -f "$FAKEOPKG_LISTSDIR/gone" "$FAKEOPKG_LISTSDIR/gone.sig"

# A longer task interval needs a longer status lifetime.
# shellcheck disable=SC2086
out=$(OPKG_LIFETIME=420 $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$out" '^status\+420 testhost\.opkg green ' "OPKG_LIFETIME sets the status lifetime"

# Upgradable packages, none critical -> yellow
# shellcheck disable=SC2086
out=$(FAKEOPKG_UPGRADABLE="$TESTDIR/opkg/data/upgradable-plain.txt" \
    $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$out" '^status testhost\.opkg yellow ' \
    "upgradable packages report yellow"
expect "$out" '&yellow luci-base git-24\.086\.45142-09d5a38 -> git-24\.114\.85298-1c4b2a9' \
    "per-package line carries old and new version"
expect "$out" '2 package\(s\) can be upgraded, 0 security-relevant' \
    "summary counts the upgradable packages"
expect "$out" '^updates : 2$'  "updates NCV counts the packages"
expect "$out" '^critical : 0$' "critical NCV stays 0 without a match"

# Upgradable packages matching OPKG_CRITICAL -> red
# shellcheck disable=SC2086
out=$(FAKEOPKG_UPGRADABLE="$TESTDIR/opkg/data/upgradable-critical.txt" \
    $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$out" '^status testhost\.opkg red ' \
    "security-relevant upgradable package reports red"
expect "$out" '&red dropbear 2022\.82-2 -> 2022\.82-6 \(matches critical pattern "dropbear\*"\)' \
    "critical package line names the matching pattern"
expect "$out" '&red libopenssl3 .*matches critical pattern' \
    "wildcard pattern \\*openssl\\* matches libopenssl3"
expect "$out" '&yellow luci-base ' \
    "non-critical packages stay yellow in a red report"
expect "$out" '^updates : 4$'  "updates NCV counts all packages"
expect "$out" '^critical : 2$' "critical NCV counts the matches"

# OPKG_CRITICAL is overridable through the environment
# shellcheck disable=SC2086
out=$(FAKEOPKG_UPGRADABLE="$TESTDIR/opkg/data/upgradable-plain.txt" \
    OPKG_CRITICAL="luci-*" $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$out" '^status testhost\.opkg red ' \
    "OPKG_CRITICAL from the environment turns the column red"

# "opkg update" fails but old (stale) lists exist: warn, but still
# evaluate the old lists
rm -f "$OPKG_STATE"
touch -t 202001010000 "$FAKEOPKG_LISTSDIR/base"
# shellcheck disable=SC2086
out=$(FAKEOPKG_UPDATE_RC=1 \
    FAKEOPKG_UPGRADABLE="$TESTDIR/opkg/data/upgradable-plain.txt" \
    $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$out" '^status testhost\.opkg yellow ' \
    "failed opkg update reports yellow"
expect "$out" '&yellow opkg update failed' \
    "failed update note present"
expect "$out" '&yellow luci-base ' \
    "old lists are still evaluated after a failed update"

# A failed refresh can lose a list, so check the files again rather
# than evaluating the inventory that was usable before the attempt.
rm -f "$OPKG_STATE"
: > "$FAKEOPKG_LOG"
# shellcheck disable=SC2086
out=$(FAKEOPKG_UPDATE_RC=1 FAKEOPKG_DROP_LIST=base $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$out" '^status testhost\.opkg yellow .*update status unknown' "a list lost during a failed refresh leaves update status unknown"
expect_not "$(cat "$FAKEOPKG_LOG")" '^list-upgradable$' "lists lost during refresh are not evaluated"

# "opkg update" fails and there are no lists at all: status unknown
rm -rf "$FAKEOPKG_LISTSDIR"
# shellcheck disable=SC2086
out=$(FAKEOPKG_UPDATE_RC=1 $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$out" '^status testhost\.opkg yellow ' \
    "no lists and failed update reports yellow"
expect "$out" 'update status unknown' \
    "unknown-status note present"
expect_not "$out" '^updates :' \
    "no NCV lines when the update status is unknown"

# OPKG_UPDATE=never + missing lists: yellow, and no update call
rm -rf "$FAKEOPKG_LISTSDIR"
: > "$FAKEOPKG_LOG"
# shellcheck disable=SC2086
out=$(OPKG_UPDATE=never $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$out" '^status testhost\.opkg yellow ' \
    "OPKG_UPDATE=never with missing lists reports yellow"
expect "$out" 'update status unknown' \
    "missing lists yield the unknown-status note"
expect_not "$(cat "$FAKEOPKG_LOG")" '^update$' \
    "OPKG_UPDATE=never never calls opkg update"

# OPKG_UPDATE=never + stale lists: warn about the age, evaluate anyway
rm -f "$OPKG_STATE"
mkdir -p "$FAKEOPKG_LISTSDIR"
touch -t 202001010000 "$FAKEOPKG_LISTSDIR/base"
# shellcheck disable=SC2086
out=$(OPKG_UPDATE=never \
    FAKEOPKG_UPGRADABLE="$TESTDIR/opkg/data/upgradable-plain.txt" \
    $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$out" '^status testhost\.opkg yellow ' \
    "OPKG_UPDATE=never with stale lists reports yellow"
expect "$out" '&yellow package lists are older than 24 hour\(s\)' \
    "staleness note present with OPKG_UPDATE=never"
expect "$out" '&yellow luci-base ' \
    "stale lists are still evaluated with OPKG_UPDATE=never"

# OPKG_MAXAGE=0 disables the age check: stale lists count as fresh
: > "$FAKEOPKG_LOG"
# shellcheck disable=SC2086
out=$(OPKG_MAXAGE=0 $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$out" '^status testhost\.opkg green ' \
    "OPKG_MAXAGE=0 reports green from old lists"
expect "$out" 'age check disabled' \
    "OPKG_MAXAGE=0 notes the disabled age check"
expect_not "$(cat "$FAKEOPKG_LOG")" '^update$' \
    "OPKG_MAXAGE=0 does not trigger opkg update"

# Column name override
# shellcheck disable=SC2086
out=$(OPKG_COLUMN=pkg $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$out" '^status testhost\.pkg ' \
    "column name is overridable via OPKG_COLUMN"

# "opkg list-upgradable" fails -> yellow
# shellcheck disable=SC2086
out=$(FAKEOPKG_LIST_RC=1 $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$out" '^status testhost\.opkg yellow ' \
    "failed list-upgradable reports yellow"
expect "$out" 'list-upgradable" failed' \
    "failed list-upgradable note present"

# No opkg binary at all -> clear
# shellcheck disable=SC2086
out=$(OPKG_CFG="$TESTDIR/opkg/opkg_test_noopkg.cfg" \
    $TESTSH "$REPO/extensions/opkg/opkg.sh")
expect "$out" '^status testhost\.opkg clear ' \
    "missing opkg reports clear, not red"
expect "$out" 'opkg not found' "missing opkg hint present"

rm -f "$OPKG_STATE"
unset OPKG_CFG FAKEOPKG_LOG OPKG_STATE

# ----------------------------------------------------------------------
echo "--- dnf ---"
# Fixtures: "updates" is trimmed from a Rocky Linux 10 host that was
# months behind (dnf 4.20), "unknown" was captured from dnf 4.20 against
# a hand-made repository; the others are the same formats cut down to
# one case each. fakednf refuses every call without -C, so a passing
# test also proves that nothing would have been downloaded.
export FAKEDNF="$TESTDIR/dnf/fakednf"
export FAKEDNF_CACHE="$TMP/dnf-cache"
export FAKEDNF_LOG="$TMP/dnf-calls"
export FAKEDNF_OSRELEASE="$TESTDIR/dnf/os-release"
export FAKERPM="$TESTDIR/dnf/fakerpm"
export FAKERPM_LOG="$TMP/dnf-rpm-calls"
export DNF_CFG="$TESTDIR/dnf/dnf_test.cfg"
unset DNF_COLUMN DNF_MAXAGE DNF_TIMEOUT DNF_LIFETIME DNF_UPDATES_COLOR \
    DNF_SEC_CRITICAL_COLOR DNF_SEC_IMPORTANT_COLOR DNF_SEC_MODERATE_COLOR \
    DNF_SEC_LOW_COLOR DNF_SEC_UNKNOWN_COLOR DNF_REBOOT_COLOR DNF_SHOW_CVES \
    DNF_REUSE_WATCH DNF_BOOTID DNF_INSTALL_AGE FAKEDNF_VERSION \
    DNF_NO_REPO_GPGCHECK DNF_RETRY_DELAY FAKEDNF_KEYREPO FAKEDNF_KEYSKIP FAKEDNF_KEY_QUERY FAKEDNF_BAD_SIGNATURE FAKEDNF_RACE \
    FAKERPM_DAYS FAKERPM_RC 2>/dev/null || true
# The scenarios share $XYMONTMP and repository lists, so reusing dnf's
# answers would mix them up: off here, tested on its own below.
export DNF_REUSE=0

# dnf_cache <scenario> -- a fresh fake system cache: one directory per
# repository of the scenario, named like libdnf names them
dnf_cache() {
    rm -rf "$FAKEDNF_CACHE"
    mkdir -p "$FAKEDNF_CACHE"
    awk 'NR > 1 { print $1 }' "$TESTDIR/dnf/data/$1/repolist.out" > "$TMP/dnf-repoids"
    while read -r dc_id; do
        mkdir -p "$FAKEDNF_CACHE/$dc_id-0123456789abcdef/repodata"
        : > "$FAKEDNF_CACHE/$dc_id-0123456789abcdef/repodata/repomd.xml"
        : > "$FAKEDNF_CACHE/$dc_id-0123456789abcdef/repodata/primary.xml.gz"
    done < "$TMP/dnf-repoids"
}
# dnf_run <scenario> [VAR=value ...] -- run dnf.sh against a scenario
dnf_run() {
    dr_data="$TESTDIR/dnf/data/$1"
    [ -d "$1" ] && dr_data=$1
    shift
    : > "$FAKEDNF_LOG"
    : > "$FAKERPM_LOG"
    # shellcheck disable=SC2086  # TESTSH may be multi-word ("busybox sh")
    env FAKEDNF_DATA="$dr_data" "$@" $TESTSH "$REPO/extensions/dnf/dnf.sh"
}
# The names dnf.sh may send in its hidden block, one RRD file each
# (dnf,<name>.rrd) through SPLITNCV_dnf on the server.
DNF_NAMES="updates security other critical important moderate low unknown cves
pkgcritical pkgimportant pkgmoderate pkglow pkgunknown reboot repos
repoproblems agemin agemax maxage installage reused runtime"
# dnf_ncv <output> -> what xymond_rrd's NCV parser takes from the
# status, as "name value" lines: the hidden block up to
# "<!-- ncv_end -->". Any other line outside the skip block comes out
# as "STRAY <line>", a name dnf.sh is not meant to send as
# "UNKNOWN <name>".
dnf_ncv() {
    ncv_view "$1" | awk -v names="$DNF_NAMES" '
        BEGIN { n = split(names, a, /[ \n]+/); for (i = 1; i <= n; i++) known[a[i]] = 1 }
        /^<!-- ncv_end -->$/ { exit }
        /^(<!--|-->)$/ || /^$/ { next }
        /^[a-z]+ : -?[0-9]+(\.[0-9]+)?$/ {
            if ($1 in known) print $1, $3; else print "UNKNOWN " $1
            next
        }
        { print "STRAY " $0 }'
}
# dnf_line <output> <ERE> -> number of the first line matching
dnf_line() {
    printf '%s\n' "$1" | grep -En "$2" | head -n 1 | cut -d: -f1
}

# --- a host with security and other updates pending --------------------
dnf_cache updates
out=$(dnf_run updates)
rc=$?
if [ "$rc" -ne 0 ]; then
    echo "FAIL: dnf.sh exited with $rc"
    printf '%s\n' "$out"
    exit 1
fi
expect "$out" '^status\+30 testhost\.dnf red .* - dnf: 12 security update\(s\) \(1 critical, 11 important notice\(s\)\), 8 other update\(s\), reboot pending$' \
    "critical/important security updates report red, summary names them"
expect "$out" '^Rocky Linux 10\.2 \(Red Quartz\)$' "status names the OS release"
expect "$out" '^Security updates pending: 12 package\(s\), 19 notice\(s\), 24 CVE\(s\)$' \
    "overview counts security packages, notices and distinct CVEs"
expect "$out" '^&red +1 critical security notice\(s\) - 1 package\(s\)$' \
    "overview: critical notices are red"
expect "$out" '^&red +11 important security notice\(s\) - 6 package\(s\)$' \
    "overview: important notices are red"
expect "$out" '^&yellow +6 moderate security notice\(s\) - 5 package\(s\)$' \
    "overview: moderate notices are yellow"
expect "$out" '^&yellow +1 low security notice\(s\) - 0 package\(s\)$' \
    "overview: a low notice on a package with a worse one still shows"
expect_not "$out" 'unknown security notice' \
    "overview: a severity without notices is left out"
expect "$out" '^&yellow Other updates pending: 8 package\(s\)$' \
    "overview: other updates are yellow"
expect "$out" '^&yellow Reboot pending: the running kernel is older' \
    "overview: dnf's running-kernel check reports a pending reboot"
expect "$out" '^&green Repository metadata current: 7 enabled, 0\.0 to 0\.0 hour\(s\) old \(limit: 72\)$' \
    "overview: fresh metadata of all repositories is green"

# The overview has to come first: an alert mail shows the top of the status.
l_over=$(dnf_line "$out" '^&yellow Reboot pending')
l_list=$(dnf_line "$out" '^Security updates \(12 package')
l_repos=$(dnf_line "$out" '^Repositories \(7 enabled\)')
if [ -n "$l_over" ] && [ -n "$l_list" ] && [ -n "$l_repos" ] &&
   [ "$l_over" -le 15 ] && [ "$l_over" -lt "$l_list" ] && [ "$l_list" -lt "$l_repos" ]; then
    echo "ok:   the overview is in the first lines, the package lists follow"
else
    echo "FAIL: overview not at the top (overview line ${l_over:-?}, list ${l_list:-?}, repositories ${l_repos:-?})"
    FAIL=1
fi

expect "$out" '^&red Critical +ca-certificates\.noarch 2026\.2\.92_v9\.0\.319-100\.3\.el10_2 \(baseos\) - 1 notice\(s\), 1 CVE\(s\): RLSA-2026:88455$' \
    "security list: package, target version, repository, notices and CVEs"
expect "$out" '^&red Important +buildah\.x86_64 2:1\.43\.1-7\.el10_2 \(appstream\) - 3 notice\(s\), 4 CVE\(s\): RLSA-2026:63332 RLSA-2026:64777 RLSA-2026:88262$' \
    "security list: three advisories of one package are joined, CVEs counted once"
expect "$out" '^&red Important +httpd-filesystem\.noarch 2\.4\.63-13\.el10_2\.8 \(appstream\) - 2 notice\(s\), 3 CVE\(s\): ' \
    "security list: the worst severity of a package's advisories counts"
expect "$out" '^&yellow Moderate +perl-Locale-Maketext-Simple\.noarch 1:0\.21-515\.el10_2 \(appstream\) - 1 notice\(s\), 1 CVE\(s\): RLSA-2026:67156$' \
    "security list: name with dashes and an epoch is split correctly"
expect "$out" '^&red Important +sudo\.x86_64 1\.9\.17-10\.p2\.el10_2\.7 \(baseos\) - 2 notice' \
    "security list: a release with dots and letters is split correctly"
expect "$out" '^&red Important +kernel-core\.x86_64 6\.12\.0-211\.74\.1\.el10_2 \(baseos\) - 2 notice\(s\), 3 CVE' \
    "security list: kernel-core"
l_crit=$(dnf_line "$out" '^&red Critical ')
l_imp=$(dnf_line "$out" '^&red Important ')
l_mod=$(dnf_line "$out" '^&yellow Moderate ')
if [ -n "$l_crit" ] && [ -n "$l_imp" ] && [ -n "$l_mod" ] &&
   [ "$l_crit" -lt "$l_imp" ] && [ "$l_imp" -lt "$l_mod" ]; then
    echo "ok:   security list is sorted most severe first"
else
    echo "FAIL: security list is not sorted by severity"
    FAIL=1
fi
expect "$out" '^    passt\.x86_64 0\^20251210\.gd04c480-7\.el10_2 \(appstream\)$' \
    "other updates: package, version and repository"
expect "$out" '^    site-motd\.noarch 1\.5\.0-1\.el10 \(site\)$' \
    "other updates: package from a local repository without advisories"
expect "$out" '^    libcurl-devel\.x86_64 ' \
    "other updates: a subpackage no advisory names is not a security update"
expect_not "$out" '^    (curl|libcurl|sudo)\.x86_64 ' \
    "a security update is not repeated among the other updates"
expect "$out" '^    kernel-core-6\.12\.0-211\.18\.1\.el10_2\.x86_64 is the currently running version$' \
    "reboot section quotes dnf's kernel lines"
expect_not "$out" 'CC-BY|RHSA-' \
    "non-CVE references of the --with-cve list are ignored"
expect_not "$out" 'CVE-2026-114406' "CVE ids are only counted by default"
expect "$out" '^&green baseos \(Rocky Linux 10 - BaseOS\): metadata 0\.0 hour\(s\) old$' \
    "repository list: id, name and metadata age"
expect "$out" '^&green install_repos_site_el10 \(created by dnf config-manager from file:///install/repos/site/el10\): ' \
    "repository list: a name with spaces and a URL survives"
expect_not "$out" '^data ' "no separate data message: the values travel in the status"
expect "$out" '^<!-- ncv_skipend -->$' "the text for people ends the skip block"
expect "$(printf '%s\n' "$out" | tail -n 1)" '^<!-- ncv_end -->$' \
    "the hidden block ends the status and stops the NCV parser"
ncv=$(dnf_ncv "$out")
expect_not "$ncv" '^(STRAY|UNKNOWN) ' \
    "only the hidden block reaches the NCV parser, with known names only"
expect "$ncv" '^updates 20$'     "values: all pending updates"
expect "$ncv" '^security 12$'    "values: packages with security updates"
expect "$ncv" '^other 8$'        "values: packages with other updates"
expect "$ncv" '^critical 1$'     "values: critical notices"
expect "$ncv" '^important 11$'   "values: important notices"
expect "$ncv" '^moderate 6$'     "values: moderate notices"
expect "$ncv" '^low 1$'          "values: low notices"
expect "$ncv" '^unknown 0$'      "values: notices without severity"
expect "$ncv" '^cves 24$'        "values: distinct CVEs"
expect "$ncv" '^pkgcritical 1$'  "values: packages whose worst advisory is critical"
expect "$ncv" '^pkgimportant 6$' "values: ... important"
expect "$ncv" '^pkgmoderate 5$'  "values: ... moderate"
expect "$ncv" '^pkglow 0$'       "values: ... low (a low notice on a worse package does not count)"
expect "$ncv" '^pkgunknown 0$'   "values: ... without severity"
expect "$ncv" '^reboot 1$'       "values: reboot pending"
expect "$ncv" '^repos 7$'        "values: enabled repositories"
expect "$ncv" '^repoproblems 0$' "values: repositories with missing or stale metadata"
expect "$ncv" '^agemin 0\.0$'    "values: age of the freshest metadata in hours"
expect "$ncv" '^agemax 0\.0$'    "values: age of the oldest metadata in hours"
expect "$ncv" '^maxage 72$'      "values: the configured age limit"
expect "$ncv" '^installage 3\.00$' \
    "values: days since the last package installation (an imported key does not count)"
expect "$ncv" '^reused 0$'       "values: dnf was asked"
expect "$ncv" '^runtime [0-9]+$' "values: run time in seconds"
expect "$(cat "$FAKERPM_LOG")" '^-qa --qf %\{NAME\} %\{INSTALLTIME\}\\n$' \
    "the installation time comes from one rpm query"
calls=$(cat "$FAKEDNF_LOG")
expect_not "$(printf '%s\n' "$calls" | grep -v '^-C ')" '.' \
    "every dnf query is cache-only (-C)"
expect_not "$(printf '%s\n' "$calls" | grep -Ev '^-C (--version$|--assumeno )')" '.' \
    "every dnf query answers questions with no (--assumeno)"
expect "$calls" '^-C --assumeno --setopt=\*\.skip_if_unavailable=0 -q updateinfo summary --updates --security$' \
    "dnf updateinfo summary --updates --security is evaluated"
expect "$calls" '^-C --assumeno --setopt=\*\.skip_if_unavailable=0 -q updateinfo list --updates --security --with-cve$' \
    "dnf updateinfo list --updates --security --with-cve is evaluated"
expect_not "$calls" 'refresh|makecache|upgrade|install' \
    "nothing is refreshed, downloaded or installed"

# DNF_SHOW_CVES lists the ids below each package
out=$(dnf_run updates DNF_SHOW_CVES=yes)
expect "$out" '^        CVE-2026-33810 CVE-2026-33818 CVE-2026-56853 CVE-2025-11395$' \
    "DNF_SHOW_CVES=yes lists a package's distinct CVE ids"

# Colors are configurable; green keeps a finding without coloring
out=$(dnf_run updates DNF_SEC_CRITICAL_COLOR=yellow DNF_SEC_IMPORTANT_COLOR=yellow)
expect "$out" '^status\+30 testhost\.dnf yellow ' \
    "security severities downgraded to yellow report yellow"
expect "$out" '^&yellow Critical +ca-certificates' "the package line follows its severity color"
out=$(dnf_run updates DNF_SEC_CRITICAL_COLOR=green DNF_SEC_IMPORTANT_COLOR=green \
    DNF_SEC_MODERATE_COLOR=green DNF_SEC_LOW_COLOR=green DNF_UPDATES_COLOR=green \
    DNF_REBOOT_COLOR=green)
expect "$out" '^status\+30 testhost\.dnf green ' \
    "all findings set to green: the column stays green"
expect "$out" '^&green Reboot pending' "a green finding is still reported"
out=$(dnf_run updates DNF_SEC_CRITICAL_COLOR=purple DNF_SEC_IMPORTANT_COLOR=yellow)
expect "$out" '^status\+30 testhost\.dnf red ' \
    "an invalid color falls back to the default"

# The reboot check can be switched off
out=$(dnf_run updates DNF_REBOOT_COLOR=off)
expect_not "$out" '[Rr]eboot' "DNF_REBOOT_COLOR=off drops the reboot check"
out=$(dnf_run updates DNF_REBOOT_COLOR=red DNF_SEC_CRITICAL_COLOR=yellow \
    DNF_SEC_IMPORTANT_COLOR=yellow)
expect "$out" '^status\+30 testhost\.dnf red ' "DNF_REBOOT_COLOR=red is honored"

# Column name and status lifetime
out=$(dnf_run updates DNF_COLUMN=pkg DNF_LIFETIME=120)
expect "$out" '^status\+120 testhost\.pkg red ' "DNF_COLUMN and DNF_LIFETIME are honored"
expect "$out" '^updates : 20$' "the values travel with the renamed column"

# The days since the last installation are optional
out=$(dnf_run updates FAKERPM_DAYS=40)
expect "$out" '^installage : 40\.00$' "the installation age follows the rpm database"
out=$(dnf_run updates FAKERPM_RC=1)
expect_not "$out" '^installage : ' "a failing rpm query leaves the value out"
expect "$out" '^updates : 20$' "... and nothing else"
out=$(dnf_run updates DNF_INSTALL_AGE=no)
expect_not "$out" '^installage : ' "DNF_INSTALL_AGE=no leaves the value out"
expect_not "$(cat "$FAKERPM_LOG")" '.' "... and does not ask rpm"
out=$(dnf_run updates DNF_LIFETIME=00)
expect "$out" '^status\+30 testhost\.dnf ' "a zero DNF_LIFETIME falls back to 30"
out=$(dnf_run updates DNF_LIFETIME=soon)
expect "$out" '^status\+30 testhost\.dnf ' "an invalid DNF_LIFETIME falls back to 30"

# --- nothing pending ---------------------------------------------------
dnf_cache clean
out=$(dnf_run clean)
expect "$out" '^status\+30 testhost\.dnf green .* - dnf: packages up to date$' \
    "no pending update reports green"
expect "$out" '^&green No security update pending$' "green overview line for security"
expect "$out" '^&green No other update pending$' "green overview line for other updates"
expect "$out" '^updates : 0$' "values: zero updates are still reported"
expect "$out" '^cves : 0$' "values: the set of values is complete without updates"
expect "$out" '^reboot : 0$' "values: no reboot pending"
expect_not "$(cat "$FAKEDNF_LOG")" 'updateinfo' \
    "without updates the advisory queries are skipped"

# --- stale and missing metadata ---------------------------------------
# An old cache: nobody refreshes the metadata any more.
touch -t 202001010000 "$FAKEDNF_CACHE"/baseos-0123456789abcdef/repodata/*
# A fresh cache of ANOTHER repository whose id starts the same way must
# not be mistaken for it.
mkdir -p "$FAKEDNF_CACHE/baseos-debuginfo-0123456789abcdef/repodata"
: > "$FAKEDNF_CACHE/baseos-debuginfo-0123456789abcdef/repodata/primary.xml.gz"
out=$(dnf_run clean)
expect "$out" '^status\+30 testhost\.dnf yellow .* - dnf: packages up to date, 1 repository problem\(s\)$' \
    "stale repository metadata reports yellow"
expect "$out" '^&yellow Repository baseos: metadata is [0-9]+\.[0-9] hour\(s\) old \(limit: 72\) - newer updates are not seen$' \
    "overview names the stale repository and its age"
expect "$out" '^&green appstream \(Rocky Linux 10 - AppStream\): metadata 0\.0 hour' \
    "the other repository stays green"
expect "$out" '^updates : 0$' "stale metadata still delivers the values"
expect "$out" '^repoproblems : 1$' "values: the stale repository is counted"
expect "$out" '^agemax : [0-9]+\.[0-9]$' "values: the age of the stale metadata"
# Only the primary metadata tells when a repository was refreshed: the
# file lists are downloaded on demand, long after the last refresh.
: > "$FAKEDNF_CACHE/baseos-0123456789abcdef/repodata/filelists.xml.gz"
out=$(dnf_run clean)
expect "$out" '^&yellow Repository baseos: metadata is [0-9]+\.[0-9] hour' \
    "a file downloaded on demand does not make a stale repository fresh"
out=$(dnf_run clean DNF_MAXAGE=0)
expect "$out" '^status\+30 testhost\.dnf green ' "DNF_MAXAGE=0 disables the age check"
expect "$out" 'age check disabled' "status says that the age check is off"
expect "$out" '^maxage : 0$' "values: the graphs learn that there is no limit"
out=$(dnf_run clean DNF_MAXAGE=9999999)
expect "$out" '^status\+30 testhost\.dnf green ' "a larger DNF_MAXAGE accepts the old cache"
out=$(dnf_run clean DNF_MAXAGE=08)
expect "$out" '^&yellow Repository baseos: .* \(limit: 8\)' "DNF_MAXAGE with a leading zero is decimal"
out=$(dnf_run clean DNF_MAXAGE=99999999999999999999)
expect "$out" '^&yellow Repository baseos: .* \(limit: 72\)' "an out-of-range DNF_MAXAGE falls back to 72"
# A repository whose URL changed leaves its old cache directory behind;
# the fresh one counts.
mkdir -p "$FAKEDNF_CACHE/baseos-fedcba9876543210/repodata"
: > "$FAKEDNF_CACHE/baseos-fedcba9876543210/repodata/primary.xml.gz"
out=$(dnf_run clean)
expect "$out" '^status\+30 testhost\.dnf green ' \
    "the freshest cache directory of a repository counts"

# Only file lists and repomd.xml remain, but dnf carries on
# (skip_if_unavailable).
dnf_cache clean
rm "$FAKEDNF_CACHE/baseos-0123456789abcdef/repodata/primary.xml.gz"
: > "$FAKEDNF_CACHE/baseos-0123456789abcdef/repodata/filelists.xml.gz"
out=$(dnf_run clean)
expect "$out" '^status\+30 testhost\.dnf yellow .* - dnf: update status incomplete, 1 repository problem\(s\)$' \
    "missing primary metadata makes a clean result incomplete"
expect "$out" '^&yellow Repository baseos: no cached metadata in .* - its updates are unknown$' \
    "overview names the repository without cache"
expect_not "$out" '^&green No (security|other) update pending$' \
    "an incomplete check does not report clean results"
expect_not "$out" '^(updates|security|other|critical|cves|pkgcritical|reboot) : ' \
    "an incomplete check sends no counts and no reboot flag"
expect "$out" '^repoproblems : 1$' "... but the repository values"
expect "$out" '^repos : 2$' "... all of them"
expect "$(cat "$FAKEDNF_LOG")" '^-C --assumeno --disablerepo=baseos --setopt=\*\.skip_if_unavailable=0 -q check-update$' \
    "only the repository already reported missing is omitted from the query"

# No cache and dnf refuses to work: status unknown, no values
rm -rf "$FAKEDNF_CACHE/baseos-0123456789abcdef"
out=$(dnf_run nocache)
expect "$out" '^status\+30 testhost\.dnf yellow .* - dnf: update status unknown$' \
    "a failing dnf reports yellow, status unknown"
expect "$out" "Cache-only enabled but no cache for 'baseos'" "dnf's own error message is shown"
expect "$out" 'dnf makecache' "the hint names the fix"
expect "$out" '^&yellow Repository baseos: no cached metadata' \
    "the failure report names the repository without cache"
expect_not "$out" '^(updates|security|cves|reboot) : ' "no counts when the status is unknown"
expect "$out" '^repoproblems : 1$' "the repository values are still sent"
expect "$out" '^reused : 0$' "the failed run asked dnf"
expect "$out" '^installage : 3\.00$' "the installation age does not depend on dnf"
expect_not "$(dnf_ncv "$out")" '^(STRAY|UNKNOWN) ' \
    "the failure report is hidden from the NCV parser, the values are not"

dnf_cache updates
rm -rf "$FAKEDNF_CACHE/crb-0123456789abcdef"
out=$(dnf_run updates)
expect "$out" '^status\+30 testhost\.dnf red .*partial results.*1 repository problem\(s\)$' \
    "an incomplete check still reports known severe updates"
expect_not "$out" '^(updates|security|cves) : ' "an incomplete check with known updates sends no partial counts"
expect "$out" '^reboot : 1$' "a reboot dnf reported is sent all the same"

dnf_cache timeout
out=$(dnf_run timeout)
expect "$out" 'did not finish within 120 second' "a dnf call killed by timeout(1) is reported as such"
expect "$out" 'waiting to retrieve the signing key of a repository' "... with a hint at the key retrieval"

# --- signed metadata (repo_gpgcheck=1) ---------------------------------
# The user has no access to the key: dnf downloads it and asks. The
# messages are those of dnf 4.14 (reproduced with a signed repository).
# One such repository is named and left out; the updates of the others,
# critical ones included, are still reported.
dnf_cache updates
for dnf_skip in no yes; do    # skip_if_unavailable
    out=$(dnf_run updates FAKEDNF_KEYREPO=epel FAKEDNF_KEYSKIP="$dnf_skip")
    expect "$out" '^status\+30 testhost\.dnf red .* - dnf: 12 security update.* \(partial results\), reboot pending, 1 repository problem\(s\)$' \
        "an unverifiable repository does not hide the others (skip_if_unavailable=$dnf_skip)"
    expect "$out" '^&yellow Repository epel: dnf cannot load its cached metadata - its updates are unknown$' \
        "... it is named"
    expect_not "$out" '^(updates|security|cves) : ' "... and no partial counts go to the graphs"
done
expect "$out" '^    DNF_NO_REPO_GPGCHECK="epel"$' "the setting that helps is spelled out"
expect "$out" '^&yellow epel \(Extra Packages.*\): metadata 0\.0 hour\(s\) old - cannot be loaded$' \
    "the repository list agrees with it"
expect "$out" '^&green baseos ' "the other repositories stay green"
expect "$(grep -c 'check-update$' "$FAKEDNF_LOG")" '^2$' "a key error is not retried, only the query without that repository"
expect "$(cat "$FAKEDNF_LOG")" '^-C --assumeno --disablerepo=epel --setopt=\*\.skip_if_unavailable=0 -q updateinfo list --updates --security$' \
    "the advisory queries leave it out as well"
expect_not "$(dnf_ncv "$out")" '^(STRAY|UNKNOWN) ' "that report is hidden from the NCV parser too"
out=$(dnf_run updates FAKEDNF_KEYREPO="epel site" DNF_NO_REPO_GPGCHECK=extras)
expect "$out" ' 2 repository problem\(s\)$' "several unverifiable repositories are found one by one"
expect "$out" '^    DNF_NO_REPO_GPGCHECK="extras epel site"$' \
    "one line to copy: the repositories already listed and all new ones"

# DNF_NO_REPO_GPGCHECK: the cached metadata is read without the check.
out=$(dnf_run updates FAKEDNF_KEYREPO="epel site" DNF_NO_REPO_GPGCHECK="epel site")
expect "$out" '^status\+30 testhost\.dnf red .* - dnf: 12 security update\(s\) \(1 critical, 11 important notice\(s\)\), 8 other update\(s\), reboot pending$' \
    "DNF_NO_REPO_GPGCHECK: complete results, no repository problem"
expect "$out" '^updates : 20$' "... and the counts for the graphs"
calls=$(cat "$FAKEDNF_LOG")
expect "$calls" '^-C --assumeno --setopt=epel\.repo_gpgcheck=0 --setopt=site\.repo_gpgcheck=0 --setopt=\*\.skip_if_unavailable=0 -q check-update$' \
    "one --setopt per repository is built from it"
expect "$(printf '%s\n' "$calls" | grep -c -e '--setopt=epel\.repo_gpgcheck=0')" '^4$' \
    "all four queries that load repositories get the options"
expect "$out" '^Read without checking the metadata signature again \(DNF_NO_REPO_GPGCHECK\): epel site$' \
    "the status names those repositories"
out=$(dnf_run updates)
expect_not "$(cat "$FAKEDNF_LOG")" 'gpgcheck' "without the setting no signature check is switched off"
# A pattern is matched by dnf, never expanded by the shell.
mkdir -p "$TMP/dnf-glob"
: > "$TMP/dnf-glob/--setopt=epxx.repo_gpgcheck=0"
: > "$TMP/dnf-glob/epxx"
out=$(cd "$TMP/dnf-glob" && dnf_run updates FAKEDNF_KEYREPO=epel DNF_NO_REPO_GPGCHECK='ep*')
expect_not "$out" 'repository problem' "a pattern matches the repository"
expect "$(cat "$FAKEDNF_LOG")" '^-C --assumeno --setopt=ep\*\.repo_gpgcheck=0 --setopt=\*\.skip_if_unavailable=0 -q check-update$' \
    "the pattern reaches dnf unchanged"
rm -rf "$TMP/dnf-glob"
out=$(dnf_run updates DNF_NO_REPO_GPGCHECK='epel.repo_gpgcheck=0 extras')
expect "$out" '^&yellow dnf\.cfg: ignored "epel\.repo_gpgcheck=0" in DNF_NO_REPO_GPGCHECK' \
    "an entry that is no repository id is reported"
expect "$(cat "$FAKEDNF_LOG")" ' --setopt=extras\.repo_gpgcheck=0 .*check-update$' "the other entries still count"

# A repository can fail only in an advisory query. Then all four are
# repeated without it: its security updates must not be listed as
# ordinary ones.
for dnf_query in check summary list cve; do
    out=$(dnf_run updates FAKEDNF_KEYREPO=epel FAKEDNF_KEYSKIP=yes FAKEDNF_KEY_QUERY="$dnf_query")
    expect "$out" '^status\+30 testhost\.dnf red .*partial results.*1 repository problem\(s\)$' \
        "an unverifiable repository in $dnf_query is reported"
    expect "$(grep -c -e '--disablerepo=epel .*check-update$' "$FAKEDNF_LOG")" '^1$' \
        "... and left out of check-update as well"
    expect_not "$out" '^(updates|security|cves) : ' "no complete counts after failure of $dnf_query"
done
out=$(dnf_run updates FAKEDNF_BAD_SIGNATURE=epel)
expect "$out" '^status\+30 testhost\.dnf red .*partial results.*1 repository problem\(s\)$' \
    "a bad signature without a key import is also reported"
expect "$out" '^&yellow Repository epel: dnf cannot load' "... with the repository"
# The only usable repository: there is nothing left to ask.
dnf_cache clean
rm -rf "$FAKEDNF_CACHE/baseos-0123456789abcdef"
out=$(dnf_run clean FAKEDNF_KEYREPO=appstream)
expect "$out" '^status\+30 testhost\.dnf yellow .* - dnf: update status unknown$' \
    "without any usable repository the status is unknown"
expect "$out" '^&yellow "dnf check-update" failed \(exit code 1\)' "the failed query is named"
expect "$out" '^    Command: dnf -C --assumeno --disablerepo=baseos --setopt=\*\.skip_if_unavailable=0 -q check-update$' \
    "the command can be repeated by hand"
expect "$out" '^The metadata of appstream is signed \(repo_gpgcheck=1\)' "the reason is given"
expect "$out" '^    DNF_NO_REPO_GPGCHECK="appstream"$' "... with the setting"
expect_not "$out" 'dnf makecache' "makecache is not suggested, it would not help"
dnf_cache clean

# --- refresh by root during the check ----------------------------------
# libdnf deletes the old metadata before the new files are in place.
: > "$TMP/dnf-race"
out=$(dnf_run clean FAKEDNF_RACE="$TMP/dnf-race" DNF_RETRY_DELAY=1)
expect "$out" '^status\+30 testhost\.dnf green ' "a cache that is back a moment later is no failure"
: > "$TMP/dnf-race"
out=$(dnf_run clean FAKEDNF_RACE="$TMP/dnf-race" DNF_RETRY_DELAY=0)
expect "$out" '^&yellow Repository appstream: dnf cannot load its cached metadata' "DNF_RETRY_DELAY=0 reports it at once"
expect "$out" "^    Error: Cache-only enabled but no cache for 'appstream'$" "... with dnf's message"
rm -f "$TMP/dnf-race"
rm -rf "$FAKEDNF_CACHE/baseos-0123456789abcdef"
: > "$TMP/dnf-race"
out=$(dnf_run clean FAKEDNF_RACE="$TMP/dnf-race" DNF_RETRY_DELAY=1)
expect "$(grep -c 'check-update$' "$FAKEDNF_LOG")" '^2$' \
    "retry only depends on the cache of the repository named in the error"
expect "$out" '^status\+30 testhost\.dnf yellow .*update status incomplete' \
    "a pre-existing missing cache is still reported after another repository recovers"
out=$(dnf_run nocache DNF_RETRY_DELAY=1)
expect "$(grep -c 'check-update$' "$FAKEDNF_LOG")" '^1$' "no second try when the cache was missing before"

# --- no enabled repository ---------------------------------------------
out=$(dnf_run norepos)
expect "$out" '^status\+30 testhost\.dnf yellow .* - dnf: no enabled package repository$' \
    "no enabled repository reports yellow"
expect "$out" '^&yellow No package repository is enabled' "the status explains it"
expect_not "$out" '^updates : ' "no counts without repositories"
expect "$out" '^repos : 0$' "the number of repositories is known"
expect_not "$(cat "$FAKEDNF_LOG")" 'check-update' "without repositories nothing else is queried"

# --- output formats ----------------------------------------------------
# Old dnf versions wrap long lines. "Obsoleting Packages" lists pairs:
# the replacing package is an update, the installed one it replaces is not.
dnf_cache wrapped
out=$(dnf_run wrapped)
expect "$out" '^    python3-a-very-long-package-name-that-does-not-fit\.noarch 3\.12\.15-1\.el10_2\.with\.a\.very\.long\.release\.tag \(appstream\)$' \
    "a wrapped check-update line is put together again"
expect "$out" '^    grub2-tools-minimal\.x86_64 1:2\.12-30\.el10_2 \(baseos\)$' \
    "a package that obsoletes an installed one is an update"
expect_not "$out" '@System|tzdata-java|grub2-tools\.x86_64' \
    "the installed package it replaces is not listed"
expect "$out" '^updates : 4$' \
    "wrapped output: four updates, one listed in both sections counted once"
expect "$out" '^status\+30 testhost\.dnf yellow ' "updates without advisories report yellow"

# A package that obsoletes older builds of its own name (CentOS Kmods
# SIG, dnf 4.20 on Rocky Linux 10.3) is paired with itself under
# "Obsoleting Packages", also with installed builds as head lines.
# "dnf upgrade" does nothing for it, so it is no update.
dnf_cache selfobsolete
out=$(dnf_run selfobsolete)
expect "$out" '^status\+30 testhost\.dnf yellow .* - dnf: 0 security update\(s\), 3 other update\(s\), reboot pending$' \
    "self-obsoleting package: three other updates, reboot pending"
expect_not "$out" 'kmod-vbox' "a package that obsoletes only itself is not an update"
expect_not "$out" '@centos-kmods' "an installed package is never listed as an update"
for p in slurm slurm-perlapi slurm-slurmctld; do
    expect "$out" "^    $p\\.x86_64 26\\.05\\.5-1\\.el10_3 \\(epel\\)\$" \
        "self-obsoleting package: $p is still an update"
done
expect "$out" '^updates : 3$' "self-obsoleting package: not counted for the graphs"
expect "$out" '^&yellow Reboot pending' "self-obsoleting package: reboot hint kept"

# The same pairs alone: dnf exits with 100, but nothing is pending.
mkdir -p "$TMP/dnf-selfobs"
cp "$TESTDIR/dnf/data/selfobsolete/repolist.out" "$TMP/dnf-selfobs/"
grep -Ev '^(slurm|Security: )' "$TESTDIR/dnf/data/selfobsolete/check.out" \
    > "$TMP/dnf-selfobs/check.out"
echo 100 > "$TMP/dnf-selfobs/check.rc"
out=$(dnf_run "$TMP/dnf-selfobs")
expect "$out" '^status\+30 testhost\.dnf green .* - dnf: packages up to date$' \
    "only self-obsoleting pairs: up to date, not unknown"
expect "$out" '^updates : 0$' "only self-obsoleting pairs: zero updates for the graphs"

# Decided pair by pair: a head counts once as soon as one of its pairs
# is an update, and a newer build obsoleting an older one of its own
# name is an update.
{
    echo 'Obsoleting Packages'
    echo 'newpkg.x86_64        2.0-1.el10      baseos'
    echo '    newpkg.x86_64    2.0-1.el10      @System'
    echo 'newpkg.x86_64        2.0-1.el10      baseos'
    echo '    oldpkg.x86_64    1.0-1.el10      @System'
    echo 'kmod-x.x86_64        1:2.0-1.el10    centos-kmods'
    echo '    kmod-x.x86_64    1:1.0-1.el10    @centos-kmods'
} > "$TMP/dnf-selfobs/check.out"
out=$(dnf_run "$TMP/dnf-selfobs")
expect "$out" '^    newpkg\.x86_64 2\.0-1\.el10 \(baseos\)$' \
    "a head with one real pair is an update"
expect "$out" '^    kmod-x\.x86_64 1:2\.0-1\.el10 \(centos-kmods\)$' \
    "a newer build obsoleting an older one of its own name is an update"
expect "$out" '^updates : 2$' "a head listed in several pairs is counted once"

# DNF can start version and repository on continuation lines. Only the
# first line of the installed package starts at the four-space indent.
{
    echo 'Obsoleting Packages'
    echo 'newpkg-with-a-long-name.x86_64'
    echo '                               2.0-1.el10'
    echo '                                                  baseos'
    echo '    oldpkg.x86_64             1.0-1.el10          @System'
    echo 'kmod-x.x86_64                 1:2.0-1.el10        centos-kmods'
    echo '    kmod-x.x86_64             1:2.0-1.el10'
    echo '                                                  @centos-kmods'
} > "$TMP/dnf-selfobs/check.out"
out=$(dnf_run "$TMP/dnf-selfobs")
expect "$out" '^    newpkg-with-a-long-name\.x86_64 2\.0-1\.el10 \(baseos\)$' \
    "a wrapped obsoleting package is still reported as an update"
expect_not "$out" '^    (kmod-x|oldpkg)\.x86_64' \
    "a wrapped self pair and the replaced package are excluded"
expect "$out" '^updates : 1$' "wrapped pairs produce the same count as unwrapped pairs"

mkdir -p "$TMP/dnf-output"
cp "$TESTDIR/dnf/data/clean/repolist.out" "$TMP/dnf-output/repolist.out"
dnf_cache clean
printf '%s\n' 'example.noarch  a1~beta-2.el10  baseos' > "$TMP/dnf-output/check.out"
printf '%s\n' 100 > "$TMP/dnf-output/check.rc"
out=$(dnf_run "$TMP/dnf-output")
expect "$out" '^    example\.noarch a1~beta-2\.el10 \(baseos\)$' \
    "an RPM version can start with a letter"
printf '%s\n' 'unexpected update output' > "$TMP/dnf-output/check.out"
out=$(dnf_run "$TMP/dnf-output")
expect "$out" '^status\+30 testhost\.dnf yellow .* - dnf: update status unknown$' \
    "exit 100 without readable package rows is unknown"
expect_not "$out" '^updates : ' "unreadable package output sends no zero counts"

# Real dnf 4.20 output, with a security advisory without severity (EPEL)
dnf_cache unknown
out=$(dnf_run unknown)
expect "$out" '^status\+30 testhost\.dnf red ' "captured dnf 4.20 output: red"
expect "$out" '^&yellow +1 unknown security notice\(s\) - 1 package\(s\)$' \
    "an advisory without severity is counted as unknown"
expect "$out" '^&yellow Unknown +gawk\.x86_64 5\.3\.0-6\.el10_2\.1 \(baseos\) - 1 notice\(s\), 0 CVE\(s\): FEDORA-EPEL-2026-0a1b2c3d4e$' \
    "an advisory id of another length and without CVE is listed"
expect "$out" '^&red Important +python3-libs\.x86_64 3\.12\.15-1\.el10_2\.with\.a\.very\.long\.release\.tag\.that\.forces\.wrapping \(baseos\) - 1 notice\(s\), 2 CVE' \
    "a very long release tag is split correctly"
expect "$out" '^    sed\.x86_64 4\.9-6\.el10_2 \(baseos\)$' \
    "a bugfix advisory does not make a security update"
expect "$out" '^security : 8$' "captured output: security packages"
expect "$out" '^unknown : 1$'  "captured output: unknown notices"
expect "$out" '^cves : 10$'    "captured output: distinct CVEs"

# An advisory for a package check-update does not list is still a
# known security issue.
dnf_cache locked
out=$(dnf_run locked)
expect "$out" '^&red Important +sudo\.x86_64 not offered by check-update - 1 notice\(s\), 1 CVE\(s\): RLSA-2026:75579$' \
    "a security advisory for a package without offered update is listed"
expect "$out" '^security : 1$' "it counts as a security update"
expect "$out" '^updates : 1$' "it is not counted among the offered updates"

# A host that is very far behind: the report is cut, the overview stays,
# and the status fits into one command line argument (128 KiB on Linux).
mkdir -p "$TMP/dnf-huge"
cp "$TESTDIR/dnf/data/clean/repolist.out" "$TMP/dnf-huge/repolist.out"
awk 'BEGIN { for (i = 1; i <= 3000; i++)
    printf "package-with-a-rather-long-name-%04d.x86_64  1.0-%d.el10_2  baseos\n", i, i }' \
    > "$TMP/dnf-huge/check.out"
echo 100 > "$TMP/dnf-huge/check.rc"
dnf_cache clean
out=$(dnf_run "$TMP/dnf-huge")
expect "$out" '^&yellow Other updates pending: 3000 package\(s\)$' "3000 updates: overview is complete"
expect "$out" '^\[report cut here: it exceeds 100000 bytes' "3000 updates: the list is cut"
expect "$out" '^updates : 3000$' "3000 updates: the values are complete"
expect "$(printf '%s\n' "$out" | tail -n 1)" '^<!-- ncv_end -->$' \
    "3000 updates: the hidden block survives the cut"
dnf_bytes=$(printf '%s\n' "$out" | wc -c | tr -d ' ')
if [ "$dnf_bytes" -lt 131072 ]; then
    echo "ok:   the cut status fits into one argument ($dnf_bytes bytes)"
else
    echo "FAIL: status is $dnf_bytes bytes, more than one argument may hold"
    FAIL=1
fi

# --- not applicable ----------------------------------------------------
out=$(dnf_run clean FAKEDNF_VERSION="dnf5 version 5.2.6.2")
expect "$out" '^status\+30 testhost\.dnf clear ' "dnf5 reports clear"
expect "$out" 'dnf5 is not supported' "dnf5 hint present"
expect_not "$out" '^<!--$' "a clear report carries no values"
expect_not "$(grep -v '^-C --version$' "$FAKEDNF_LOG")" '.' "dnf5 is not queried any further"

printf '%s\n' 124 > "$TMP/dnf-output/version.rc"
out=$(dnf_run "$TMP/dnf-output")
expect "$out" '^&yellow "dnf --version" did not finish within 120 second' \
    "the dnf version probe is also subject to the timeout"
expect_not "$out" '^(updates|repos) : ' "a failed version probe sends no counts"
expect "$out" '^runtime : [0-9]+$' "... only its run time"

# --- reuse of dnf's answers --------------------------------------------
# The answers of check-update and updateinfo are reused while the key
# (repositories, primary metadata mtimes, boot id, ...) is unchanged,
# nothing below DNF_REUSE_WATCH is newer than the saved file and that
# file is younger than DNF_REUSE minutes. Changes are made with
# "touch -t" into the future or the past: comparisons by the second
# (BusyBox find -newer) must not decide a test.
RW="$TMP/dnf-reuse-watch"
rm -rf "$RW"; mkdir -p "$RW/w1" "$RW/w2"
printf 'boot-1\n' > "$TMP/dnf-bootid"
rm -f "$TMP"/dnf-reuse.*
dnf_cache updates
# dnf_reuse_run [VAR=value ...] -> dnf.sh on "updates" with reuse on
dnf_reuse_run() {
    dnf_run updates DNF_REUSE=60 DNF_REUSE_WATCH="$RW/w1" DNF_BOOTID="$TMP/dnf-bootid" "$@"
}
# dnf_asked -> true if the last run called check-update
dnf_asked() {
    grep -q 'check-update' "$FAKEDNF_LOG"
}
# dnf_expect_asked yes|no <description> -- did the last run ask dnf?
dnf_expect_asked() {
    if dnf_asked; then dea_got=yes; else dea_got=no; fi
    if [ "$dea_got" = "$1" ]; then
        echo "ok:   $2"
    else
        echo "FAIL: $2 (dnf asked: $dea_got)"
        FAIL=1
    fi
}
# dnf_comparable <output> -> the message without date, reuse note, run
# time and reuse flag
dnf_comparable() {
    printf '%s\n' "$1" | sed -e 's/^\(status+[0-9]* [^ ]* [a-z]*\) .* - dnf:/\1 - dnf:/' \
        -e '/^Package and advisory lists: /,/^no repository refresh/d' -e '/^$/d' \
        -e '/^runtime : /d' -e '/^reused : /d'
}
out1=$(dnf_reuse_run)
dnf_expect_asked yes "reuse: the first run asks dnf"
if [ -f "$TMP/dnf-reuse.dnf" ]; then
    echo "ok:   reuse: the answers are saved in \$XYMONTMP/dnf-reuse.<column>"
else
    echo "FAIL: reuse: no saved answers"; FAIL=1
fi
out2=$(dnf_reuse_run)
if ! dnf_asked && ! grep -q 'updateinfo' "$FAKEDNF_LOG" && grep -q 'repolist' "$FAKEDNF_LOG"; then
    echo "ok:   reuse: the second run lists the repositories but asks nothing else"
else
    echo "FAIL: reuse: the second run asked dnf again"; FAIL=1
fi
expect_not "$(cat "$FAKERPM_LOG")" '.' "reuse: rpm is not asked either"
if [ "$(dnf_comparable "$out1")" = "$(dnf_comparable "$out2")" ]; then
    echo "ok:   reuse: status and values are the same as from dnf itself"
else
    echo "FAIL: reuse: the reused result differs"; FAIL=1
fi
expect "$out2" "^Package and advisory lists: dnf's answers from 0 minute\\(s\\) ago, reused" \
    "reuse: the status says that the answers were reused"
expect_not "$out1" '^Package and advisory lists:' "reuse: no such note after asking dnf"
expect "$out2" '^updates : 20$' "reuse: the graphs get the same values"
expect "$out2" '^installage : 3\.00$' "reuse: the installation time travels with the answers"
expect "$out1" '^reused : 0$' "reuse: the first run says it asked dnf"
expect "$out2" '^reused : 1$' "reuse: the second run says it reused the answers"

sed '1s/^dnf-reuse 3$/dnf-reuse 2/' "$TMP/dnf-reuse.dnf" > "$TMP/dnf-reuse.old"
mv "$TMP/dnf-reuse.old" "$TMP/dnf-reuse.dnf"
dnf_reuse_run > /dev/null
dnf_expect_asked yes "reuse: answers from before strict repository checks are discarded"
dnf_reuse_run DNF_NO_REPO_GPGCHECK=extras > /dev/null
dnf_expect_asked yes "reuse: a change of DNF_NO_REPO_GPGCHECK asks dnf again"
# A repository that has no cache at all is part of the key: asking dnf
# in every run would not find it either.
mv "$FAKEDNF_CACHE/crb-0123456789abcdef" "$TMP/dnf-crb"
dnf_reuse_run > /dev/null
dnf_expect_asked yes "reuse: a cache that disappeared asks dnf again"
out=$(dnf_reuse_run)
dnf_expect_asked no "reuse: ... but not in every run"
expect "$out" 'partial results.*1 repository problem' "reuse: ... and the result stays partial"
mv "$TMP/dnf-crb" "$FAKEDNF_CACHE/crb-0123456789abcdef"
dnf_reuse_run > /dev/null
dnf_expect_asked yes "reuse: the cache is back, dnf is asked again"
rm -f "$TMP"/dnf-reuse.*
dnf_reuse_run FAKEDNF_KEYREPO=epel FAKEDNF_KEYSKIP=yes FAKEDNF_KEY_QUERY=list > /dev/null
dnf_reuse_run FAKEDNF_KEYREPO=epel FAKEDNF_KEYSKIP=yes FAKEDNF_KEY_QUERY=list > /dev/null
dnf_expect_asked yes "reuse: answers with unavailable advisory data are not saved"
rm -f "$TMP"/dnf-reuse.*
printf 'boot-2\n' > "$TMP/dnf-bootid"
dnf_reuse_run > /dev/null
dnf_expect_asked yes "reuse: a reboot (new boot id) asks dnf again"
dnf_reuse_run > /dev/null
dnf_expect_asked no "reuse: ... and reuses that run's answers afterwards"

touch -t 209912312359 "$FAKEDNF_CACHE/baseos-0123456789abcdef/repodata/primary.xml.gz"
dnf_reuse_run > /dev/null
dnf_expect_asked yes "reuse: refreshed repository metadata asks dnf again"

# A repository can publish new advisory data for the same packages.
index="$FAKEDNF_CACHE/baseos-0123456789abcdef/repodata/repomd.xml"
echo index-before > "$index"
dnf_reuse_run > /dev/null
echo index-after > "$index"
dnf_reuse_run > /dev/null
dnf_expect_asked yes "reuse: changed advisory index with unchanged primary asks dnf again"
printf 'signature\n' > "$index.asc"
dnf_reuse_run > /dev/null
rm "$index.asc"
dnf_reuse_run > /dev/null
dnf_expect_asked yes "reuse: a missing detached signature forces a new query"

# A shared temporary directory must not be a source of saved answers.
mkdir -p "$TMP/shared"
chmod 1777 "$TMP/shared"
dnf_reuse_run XYMONTMP="$TMP/shared" > /dev/null
dnf_reuse_run XYMONTMP="$TMP/shared" > /dev/null
dnf_expect_asked yes "reuse: shared temporary directory always queries dnf"
[ ! -e "$TMP/shared/dnf-reuse.dnf" ] || { echo "FAIL: shared cache written"; FAIL=1; }

# Create all three files before saving the answers: creating a new file
# changes the directory mtime, independently of the file's own mtime.
touch "$RW/w2/rpmdb.sqlite" "$RW/w2/rpmdb.sqlite-wal" "$RW/w2/rpmdb.sqlite-shm"
dnf_reuse_run DNF_REUSE_WATCH="$RW/w2" > /dev/null
touch -t 209912312359 "$RW/w2/rpmdb.sqlite-shm"
dnf_reuse_run DNF_REUSE_WATCH="$RW/w2" > /dev/null
dnf_expect_asked no "reuse: an RPM read touching only SQLite shared memory reuses the answers"
for dbpart in rpmdb.sqlite-wal rpmdb.sqlite; do
    touch -t 209912312359 "$RW/w2/$dbpart"
    dnf_reuse_run DNF_REUSE_WATCH="$RW/w2" > /dev/null
    dnf_expect_asked yes "reuse: a change to $dbpart asks dnf again"
    touch -t 200001010000 "$RW/w2/$dbpart"
done
dnf_reuse_run DNF_REUSE_WATCH="$RW/w2" > /dev/null
touch -t 209912312359 "$RW/w2/updated.repo"
dnf_reuse_run DNF_REUSE_WATCH="$RW/w2" > /dev/null
dnf_expect_asked yes "reuse: a change below DNF_REUSE_WATCH asks dnf again"

# Commit an RPM database change while the installation-time query is
# still running. Timestamping the cache after rpm would hide the change.
mkdir -p "$RW/during-rpm"
rpmdb="$RW/during-rpm/rpmdb.sqlite"
touch "$rpmdb"
dnf_reuse_run DNF_REUSE_WATCH="$RW/during-rpm" FAKERPM_CHANGE="$rpmdb" FAKERPM_DAYS=40 > /dev/null
dnf_expect_asked yes "reuse: the initial RPM snapshot asks dnf"
out=$(dnf_reuse_run DNF_REUSE_WATCH="$RW/during-rpm" FAKERPM_DAYS=3)
dnf_expect_asked yes "reuse: a change during the RPM query invalidates its saved answer"
expect "$out" '^installage : 3\.00$' "reuse: the fresh RPM query replaces the cached installation time"

touch -t 200001010000 "$TMP/dnf-reuse.dnf"
dnf_reuse_run > /dev/null
dnf_expect_asked yes "reuse: answers older than DNF_REUSE minutes are not reused"

printf 'dnf-reuse 3\nkey garbage\n' > "$TMP/dnf-reuse.dnf"
out=$(dnf_reuse_run)
dnf_expect_asked yes "reuse: a damaged file asks dnf again"
expect "$out" '^updates : 20$' "reuse: ... and reports normally"

# A file written by dnf.sh before 1.2.0 has no installation time.
dnf_reuse_run > /dev/null
sed -e '1s/^dnf-reuse 3$/dnf-reuse 1/' -e '3d' "$TMP/dnf-reuse.dnf" > "$TMP/dnf-reuse.old"
mv "$TMP/dnf-reuse.old" "$TMP/dnf-reuse.dnf"
dnf_reuse_run > /dev/null
dnf_expect_asked yes "reuse: answers in the format before 1.2.0 are not reused"
dnf_reuse_run > /dev/null
dnf_expect_asked no "reuse: ... the new ones are"

dnf_reuse_run DNF_REUSE=0 > /dev/null
dnf_expect_asked yes "reuse: DNF_REUSE=0 always asks dnf"

# A failing dnf leaves no answers to reuse.
rm -f "$TMP"/dnf-reuse.*
dnf_cache nocache
dnf_run nocache DNF_REUSE=60 DNF_REUSE_WATCH="$RW/w1" DNF_BOOTID="$TMP/dnf-bootid" > /dev/null
if [ -e "$TMP/dnf-reuse.dnf" ]; then
    echo "FAIL: reuse: the answers of a failed dnf call were saved"; FAIL=1
else
    echo "ok:   reuse: the answers of a failed dnf call are not saved"
fi
rm -f "$TMP"/dnf-reuse.*

# --- client names and server files -------------------------------------
# One RRD file per name (SPLITNCV_dnf), drawn under fixed file names:
# a name the client sends but no graph draws, or a graph file the
# client never writes, drifts apart silently.
dnf_srv="$REPO/extensions/dnf/server"
dnf_sorted() { tr ' ' '\n' | grep -v '^$' | sort -u; }
dnf_words() { printf '%s' "$1" | tr '\n' ' '; }
dnf_sent=$(sed -n 's/^ *metric \([a-z]*\) .*/\1/p' "$REPO/extensions/dnf/dnf.sh" | dnf_sorted)
if [ "$dnf_sent" = "$(printf '%s\n' "$DNF_NAMES" | tr '\n' ' ' | dnf_sorted)" ]; then
    echo "ok:   dnf.sh sends exactly the names the tests know"
else
    echo "FAIL: dnf.sh names differ from DNF_NAMES: $(dnf_words "$dnf_sent")"; FAIL=1
fi
dnf_drawn=$({
    sed -n 's/.*=dnf,\([a-z]*\)\.rrd:.*/\1/p' "$dnf_srv/graphs.d/dnf.cfg"
    sed -n 's/^ *FNPATTERN \^dnf,(\([a-z|]*\)).*/\1/p' "$dnf_srv/graphs.d/dnf.cfg" | tr '|' ' '
} | tr '\n' ' ' | dnf_sorted)
if [ "$dnf_drawn" = "$dnf_sent" ]; then
    echo "ok:   every value dnf.sh sends is drawn, every graph file is one it writes"
else
    echo "FAIL: graphs.d/dnf.cfg draws [$(dnf_words "$dnf_drawn")], dnf.sh sends [$(dnf_words "$dnf_sent")]"; FAIL=1
fi
dnf_sections=$(sed -n 's/^\[\([a-z]*\)\]$/\1/p' "$dnf_srv/graphs.d/dnf.cfg" | dnf_sorted)
dnf_graphs=$(sed -n 's/^GRAPHS+=",\(.*\)"$/\1/p' "$dnf_srv/xymonserver.d/dnf.cfg" |
    tr ',' ' ' | sed 's/::[0-9]*//g' | dnf_sorted)
if [ "$dnf_graphs" = "$dnf_sections" ]; then
    echo "ok:   GRAPHS lists every dnf graph section"
else
    echo "FAIL: GRAPHS [$(dnf_words "$dnf_graphs")] vs. sections [$(dnf_words "$dnf_sections")]"; FAIL=1
fi
dnf_status_graphs=$(sed -n 's/^GRAPHS_dnf="\(.*\)"$/\1/p' "$dnf_srv/xymonserver.d/dnf.cfg" | tr ',' ' ' | dnf_sorted)
if [ "$dnf_status_graphs" = "$(printf '%s\n' "$dnf_sections" | grep -vx dnf)" ]; then
    echo "ok:   the status page draws every graph but the trends overview"
else
    echo "FAIL: GRAPHS_dnf [$(dnf_words "$dnf_status_graphs")] does not match the sections"; FAIL=1
fi
if grep -q '^SPLITNCV_dnf="\*:GAUGE"$' "$dnf_srv/xymonserver.d/dnf.cfg" &&
   ! grep -q '^NCV_dnf=' "$dnf_srv/xymonserver.d/dnf.cfg"; then
    echo "ok:   the server stores one file per value (SPLITNCV_dnf)"
else
    echo "FAIL: xymonserver.d/dnf.cfg must use SPLITNCV_dnf and no NCV_dnf"; FAIL=1
fi

out=$(dnf_run clean DNF_CFG="$TESTDIR/dnf/dnf_test_nodnf.cfg")
expect "$out" '^status\+30 testhost\.dnf clear ' "missing dnf reports clear, not red"
expect "$out" 'dnf not found' "missing dnf hint present"
expect_not "$out" '^<!--$' "missing dnf: no values"

dnf_left=""
for dnf_dir in "$TMP"/dnf.??????; do
    [ -e "$dnf_dir" ] && dnf_left="$dnf_left $dnf_dir"
done
if [ -z "$dnf_left" ]; then
    echo "ok:   dnf.sh cleans up its work directory"
else
    echo "FAIL: dnf.sh left a work directory behind in XYMONTMP:$dnf_left"
    FAIL=1
fi

# ----------------------------------------------------------------------
echo "--- wifi ---"
export FAKEIW="$TESTDIR/wifi/fakeiw"
export FAKEUBUS="$TESTDIR/wifi/fakeubus"
export FAKEIWINFO="$TESTDIR/wifi/fakeiwinfo"
export FAKESYSNET="$TESTDIR/wifi/sysnet"
export WIFI_CFG="$TESTDIR/wifi/wifi_test.cfg"
unset FAKEIW_DEV FAKEIW_SURVEY FAKEIW_STATION FAKEIW_FAIL \
    FAKEUBUS_JSON FAKEUBUS_FAIL 2>/dev/null || true
rm -f "$TMP"/wifi.*.state

# First poll: gauges only - the rates need two polls
# shellcheck disable=SC2086
out=$($TESTSH "$REPO/extensions/wifi/wifi.sh")
rc=$?
if [ "$rc" -ne 0 ]; then
    echo "FAIL: wifi.sh exited with $rc"
    printf '%s\n' "$out"
    exit 1
fi
expect "$out" '^status testhost\.wifi green ' \
    "first poll reports green (info-only extension)"
expect "$out" 'wifi: 8 client\(s\) on 4 AP interface\(s\)' \
    "summary line carries the client and interface count"
expect "$out" '^data testhost\.wifi$' "data message for the RRDs is sent"
# xymond_rrd feeds the status text of the (NCV) wifi column to the NCV
# parser too, which takes "=" like ":". Outside the ncv_skip markers no
# status line may look like one ("channel=36" made wifi,phy1_channel.rrd).
expect "$out" '^<!-- ncv_skipstart -->$' "status details start an NCV skip block"
expect "$out" '^<!-- ncv_skipend -->$' "status details end the NCV skip block"
if printf '%s\n' "$out" | awk '/^status/ { s = 1; next } /^data / { s = 0 } !s { next }
        /^<!-- ncv_skipstart -->$/ { k = 1; next } /^<!-- ncv_skipend -->$/ { k = 0; next }
        !k && /[:=]/ { bad = 1 } END { exit bad }'; then
    echo "ok:   no wifi status line outside the skip block reaches the NCV parser"
else
    echo "FAIL: a wifi status line outside the skip block would create a stray RRD"
    FAIL=1
fi
expect "$out" '^clients_phy0_ap0 : 5$' \
    "client count from hostapd get_clients (authorized only)"
expect "$out" 'clients=5 \[hostapd\]' \
    "status names hostapd as the client source (key=value style)"
expect "$out" '^clients_phy1_ap0 : 3$' \
    "iwinfo assoclist fallback when hostapd has no such interface"
expect "$out" '^clients_phy1_ap1 : 0$' \
    "\"No station connected\" counts as zero clients"
expect "$out" '^clients_total : 8$' "total client count summed"
expect "$out" '^channel_phy0 : 36$' "channel per radio extracted from iw dev"
expect "$out" '^channel_phy1 : 6$'  "second radio channel extracted"
expect "$out" '^noise_phy0 : -99$' \
    "noise floor from the in-use survey block"
expect_not "$out" '^(rxkbps|txkbps|airrx|airtx|retries|failed|busy|rxpct|txpct)_' \
    "no rate metrics on the first poll"
expect_not "$out" 'phy0-ap0 :' \
    "NCV names are sanitized (no raw interface names with dashes)"
if grep -q '^IF phy0-ap0 ' "$TMP/wifi.testhost.state" 2>/dev/null \
    && grep -q '^PHY phy0 ' "$TMP/wifi.testhost.state" 2>/dev/null; then
    echo "ok:   state file primed with IF and PHY counter lines"
else
    echo "FAIL: state file missing or incomplete ($TMP/wifi.testhost.state)"
    FAIL=1
fi

# Second poll: state from ~5 minutes ago with counters chosen for
# round deltas - 30 MB rx / 3 MB tx in 300 s, 30 s airtime rx /
# 15 s tx, 3 retries / 30 failures, and a survey delta of
# 300000/60000/3000/30000 ms (active/busy/rx/tx).
T0=$(($(date +%s) - 300))
{
    printf 'PHY phy0 %s 976570758 15899425 545578 12063957\n' "$T0"
    printf 'IF phy0-ap0 %s 2370000000 11997000000 87570512 416557494 24361 165\n' "$T0"
} > "$TMP/wifi.testhost.state"
# shellcheck disable=SC2086
out=$($TESTSH "$REPO/extensions/wifi/wifi.sh")
expect_rate "$out" rxkbps_phy0_ap0 800.0 \
    "rx throughput from the sysfs byte counter delta"
expect_rate "$out" txkbps_phy0_ap0 80.0 \
    "tx throughput from the sysfs byte counter delta"
expect_rate "$out" airrx_phy0_ap0 10.0 \
    "rx airtime percent from the summed hostapd airtime delta"
expect_rate "$out" airtx_phy0_ap0 5.0 \
    "tx airtime percent from the summed hostapd airtime delta"
expect_rate "$out" retries_phy0_ap0 0.01 \
    "tx retry rate from the station dump delta"
expect_rate "$out" failed_phy0_ap0 0.10 \
    "tx failure rate from the station dump delta"
expect "$out" '^busy_phy0 : 20\.0$' \
    "channel busy percent from the survey delta"
expect "$out" '^rxpct_phy0 : 1\.0$'  "channel receive percent"
expect "$out" '^txpct_phy0 : 10\.0$' "channel transmit percent"
expect "$out" 'rx=[0-9]+\.[0-9] tx=[0-9]+\.[0-9] kbit/s' \
    "status shows the throughput (key=value style)"

# Counter reset (reboot): every previous counter is larger than the
# current one - the rates must be skipped, never reported negative
{
    printf 'PHY phy0 %s 976870759 99999999999 999999999 999999999\n' "$T0"
    printf 'IF phy0-ap0 %s 9999999999999 99999999999999 999999999 999999999 9999999 99999\n' "$T0"
} > "$TMP/wifi.testhost.state"
# shellcheck disable=SC2086
out=$($TESTSH "$REPO/extensions/wifi/wifi.sh")
expect "$out" '^status testhost\.wifi green ' \
    "counter reset does not degrade the column"
expect_not "$out" '^(rxkbps|txkbps|airrx|airtx|retries|failed)_phy0_ap0' \
    "no interface rates after a counter reset"
expect_not "$out" '^(busy|rxpct|txpct)_phy0' \
    "no channel utilization after a survey counter reset"
expect_not "$out" 'implausible' \
    "a counter reset/wrap is skipped silently, not called out"
expect_not "$out" '^(rxkbps|txkbps|airrx|airtx|retries|failed|busy|rxpct|txpct|clients|channel)[a-z0-9_]* : -' \
    "no negative values in any rate or count metric"
expect "$out" '^clients_total : 8$' \
    "gauge metrics survive a counter reset"

# Garbage absolute survey counters (seen on a Zyxel NWA50AX Pro,
# mt798x: busy/rx/tx carry a huge constant offset while the deltas are
# fine) and a client with auth=true but authorized=false - it must not
# be counted. First poll: primes the state, no complaint, no metrics.
rm -f "$TMP"/wifi.*.state
# shellcheck disable=SC2086
out=$(FAKEIW_DEV="$TESTDIR/wifi/data/iw_dev.nwa.txt" \
    FAKEIW_SURVEY="$TESTDIR/wifi/data/survey.garbage.txt" \
    FAKEUBUS_JSON="$TESTDIR/wifi/data/hostapd.badclient.json" \
    $TESTSH "$REPO/extensions/wifi/wifi.sh")
expect "$out" '^status testhost\.wifi green ' \
    "garbage absolute survey counters do not degrade the column"
expect_not "$out" 'implausible' \
    "no implausible complaint while priming the state"
expect_not "$out" '^(busy|rxpct|txpct)_' \
    "no channel utilization on the first poll"
expect "$out" '^noise_phy0 : -91$' \
    "noise floor is still reported (that value is sane)"
expect "$out" '^channel_phy0 : 1$' "NWA 2.4 GHz radio channel extracted"
expect "$out" '^clients_phy0_ap0 : 0$' \
    "auth=true but authorized=false client is not counted"
expect "$out" '^clients_total : 0$' "total is zero on the idle NWA"

# Second poll on the NWA: previous counters = current garbage values
# minus round deltas (active/busy/rx/tx = 300000/60000/3000/30000 ms)
# - the utilization must come out of the deltas despite the absolute
# garbage (busy/rx/tx way beyond the active time, rx/tx beyond 2^53)
T0=$(($(date +%s) - 300))
printf 'PHY phy0 %s 3635159991 2685914092659807 12142113357313468 16980392843074179\n' \
    "$T0" > "$TMP/wifi.testhost.state"
# shellcheck disable=SC2086
out=$(FAKEIW_DEV="$TESTDIR/wifi/data/iw_dev.nwa.txt" \
    FAKEIW_SURVEY="$TESTDIR/wifi/data/survey.garbage.txt" \
    FAKEUBUS_JSON="$TESTDIR/wifi/data/hostapd.badclient.json" \
    $TESTSH "$REPO/extensions/wifi/wifi.sh")
expect "$out" '^busy_phy0 : 20\.0$' \
    "channel busy percent from deltas of garbage absolute counters"
expect "$out" '^rxpct_phy0 : 1\.0$' \
    "channel receive percent despite counters beyond 2^53"
expect "$out" '^txpct_phy0 : 10\.0$' \
    "channel transmit percent despite counters beyond 2^53"
expect "$out" 'busy=20\.0% rx=1\.0% tx=10\.0%' \
    "status shows the utilization on the NWA"
expect_not "$out" 'implausible' \
    "plausible deltas silence the implausible complaint"

# Implausible deltas (busy grew by 400000 ms in 300000 ms of active
# time): utilization suppressed and called out, column stays green
printf 'PHY phy0 %s 3635159991 2685914092319807 12142113357313468 16980392843074179\n' \
    "$T0" > "$TMP/wifi.testhost.state"
# shellcheck disable=SC2086
out=$(FAKEIW_DEV="$TESTDIR/wifi/data/iw_dev.nwa.txt" \
    FAKEIW_SURVEY="$TESTDIR/wifi/data/survey.garbage.txt" \
    FAKEUBUS_JSON="$TESTDIR/wifi/data/hostapd.badclient.json" \
    $TESTSH "$REPO/extensions/wifi/wifi.sh")
expect "$out" '^status testhost\.wifi green ' \
    "implausible survey deltas do not degrade the column"
expect "$out" 'survey counter deltas implausible' \
    "implausible survey deltas are called out in the status"
expect_not "$out" '^(busy|rxpct|txpct)_' \
    "no channel utilization from implausible deltas"

# ubus/hostapd unavailable: client counts fall back to iwinfo,
# airtime is unavailable, sysfs throughput keeps working
T0=$(($(date +%s) - 300))
{
    printf 'PHY phy0 %s 976570758 15899425 545578 12063957\n' "$T0"
    printf 'IF phy0-ap0 %s 2370000000 11997000000 87570512 416557494 24361 165\n' "$T0"
} > "$TMP/wifi.testhost.state"
# shellcheck disable=SC2086
out=$(FAKEUBUS_FAIL=1 $TESTSH "$REPO/extensions/wifi/wifi.sh")
expect "$out" '^clients_phy0_ap0 : 5$' \
    "client count via the iwinfo fallback"
expect "$out" 'clients=5 \[iwinfo\]' \
    "status names iwinfo as the client source"
expect_not "$out" '^air(rx|tx)_' \
    "no airtime metrics without hostapd"
expect_rate "$out" rxkbps_phy0_ap0 800.0 \
    "sysfs throughput unaffected by the missing ubus"

# Interface whitelist
rm -f "$TMP"/wifi.*.state
# shellcheck disable=SC2086
out=$(WIFI_INTERFACES="phy0-ap0" $TESTSH "$REPO/extensions/wifi/wifi.sh")
expect "$out" '^clients_total : 5$' \
    "WIFI_INTERFACES limits the monitored interfaces"
expect_not "$out" 'clients_phy1' \
    "unlisted interfaces are skipped entirely"

# No iw installed -> clear
# shellcheck disable=SC2086
out=$(WIFI_CFG="$TESTDIR/wifi/wifi_test_noiw.cfg" \
    $TESTSH "$REPO/extensions/wifi/wifi.sh")
expect "$out" '^status testhost\.wifi clear ' "missing iw reports clear"
expect "$out" 'iw not found'                  "missing iw hint present"

# No AP-mode interfaces -> clear
# shellcheck disable=SC2086
out=$(FAKEIW_DEV=/dev/null $TESTSH "$REPO/extensions/wifi/wifi.sh")
expect "$out" '^status testhost\.wifi clear ' \
    "no AP interfaces reports clear, not red"
expect "$out" 'no AP-mode wireless interfaces' "no-AP hint present"

# Column name override
rm -f "$TMP"/wifi.*.state
# shellcheck disable=SC2086
out=$(WIFI_COLUMN=wlan $TESTSH "$REPO/extensions/wifi/wifi.sh")
expect "$out" '^status testhost\.wlan green ' \
    "column name is overridable via WIFI_COLUMN"

unset WIFI_CFG

# ----------------------------------------------------------------------
# Give the two rate collectors exact poll intervals, independent of
# wall-clock changes and command execution time.
POLL_CLOCK="${TMP}/poll-clock"
POLL_ORIG_PATH="${PATH}"
export XYMON_TEST_DATE
XYMON_TEST_DATE=$(command -v date)
mkdir -p "${POLL_CLOCK}"
cat > "${POLL_CLOCK}/date" <<'EOF'
#!/bin/sh
if [ "${1:-}" = +%s ]; then
    printf '%s\n' "${XYMON_TEST_NOW}"
else
    exec "${XYMON_TEST_DATE}" "$@"
fi
EOF
chmod +x "${POLL_CLOCK}/date"
export XYMON_TEST_NOW=1800000000
PATH="${POLL_CLOCK}:${PATH}"

echo "--- if_link ---"
# The fake sysfs tree mirrors a Turris Omnia (mvebu, DSA switch ports
# lan0..lan4, unused SFP eth0 administratively down) plus a wireless
# AP, bridges, a docker veth and the usual non-Ethernet devices.
export FAKESYSNET_LINK="$TESTDIR/if_link/sysnet"
export IF_LINK_CFG="$TESTDIR/if_link/if_link_test.cfg"
unset IF_LINK_INTERFACES IF_LINK_EXCLUDE IF_LINK_WIRELESS \
    IF_LINK_VIRTUAL IF_LINK_YELLOW IF_LINK_RED IF_LINK_THRESHOLDS \
    2>/dev/null || true
LINKSTATE="$TMP/if_link.testhost.state"
rm -f "$LINKSTATE"

# First poll: primes the state, no deltas yet
# shellcheck disable=SC2086
out=$($TESTSH "$REPO/extensions/if_link/if_link.sh")
rc=$?
if [ "$rc" -ne 0 ]; then
    echo "FAIL: if_link.sh exited with $rc"
    printf '%s\n' "$out"
    exit 1
fi
expect "$out" '^status testhost\.if_link green ' \
    "first poll reports green (no thresholds configured)"
expect "$out" 'if_link: 9 interface\(s\) monitored' \
    "auto-detection finds the nine physical Ethernet ports"
expect_not "$out" '^data testhost\.if_link$' \
    "no data message on the first poll - there is no delta yet"
expect "$out" '&green lan3  link=up  speed=1000Mb/full  master=br-iot .*total=161' \
    "port line carries link state, speed/duplex, bridge and the cumulative counter"
expect "$out" '&clear eth0  link=admin-down' \
    "administratively down port is marked, not counted as a fault"
expect "$out" '&green eth3 .*total=5' \
    "carrier_up_count + carrier_down_count fallback for kernels without carrier_changes"
expect "$out" '&green lan2  link=down  operstate=lowerlayerdown' \
    "a port that never had a link shows its operstate"
expect_not "$out" '^&[a-z]+ (lo|sit0|ip6tnl0) ' \
    "loopback and tunnel devices are not monitored"
expect_not "$out" '^&[a-z]+ (br-lan|br-iot|docker0|vethpVH4oZ) ' \
    "bridges and veth pairs are not monitored by default"
expect_not "$out" '^&[a-z]+ phy[01]-ap' \
    "wireless interfaces are not monitored by default"
expect_not "$out" '^&[a-z]+ eth9 ' \
    "a port without any link change counter is skipped silently"
if grep -q '^IF lan3 [0-9][0-9]* 161$' "$LINKSTATE" 2>/dev/null; then
    echo "ok:   state file primed with the cumulative counters"
else
    echo "FAIL: state file missing or incomplete ($LINKSTATE)"
    FAIL=1
fi

# Previous poll, 5 minutes ago: lan0 has gained 4 changes (two flaps)
# since then, everything else is unchanged, and lan3's counter went
# backwards (reboot). Every run below rewrites this state first - the
# extension replaces it with the current counters on each poll.
link_prev_state() {
    lps_t0=$(($(date +%s) - ${1:-300}))
    {
        printf 'IF eth0 %s 0\n'   "$lps_t0"
        printf 'IF eth1 %s 1\n'   "$lps_t0"
        printf 'IF eth2 %s 0\n'   "$lps_t0"
        printf 'IF eth3 %s 5\n'   "$lps_t0"
        printf 'IF lan0 %s 4\n'   "$lps_t0"
        printf 'IF lan1 %s 1\n'   "$lps_t0"
        printf 'IF lan2 %s 0\n'   "$lps_t0"
        printf 'IF lan3 %s 999\n' "$lps_t0"
        printf 'IF lan4 %s 1\n'   "$lps_t0"
    } > "$LINKSTATE"
}

link_prev_state
# shellcheck disable=SC2086
out=$($TESTSH "$REPO/extensions/if_link/if_link.sh")
expect "$out" '^status testhost\.if_link green ' \
    "link changes alone do not color the column"
expect "$out" 'if_link: 4 link change\(s\) on 1 of 9 interface\(s\)' \
    "summary counts the changes and the affected interfaces"
expect "$out" '^data testhost\.if_link$' "data message for the RRDs is sent"
expect "$out" '^changes_lan0 : 4\.000000$' \
    "delta of the kernel counter reaches the RRD"
expect "$out" '^changes_lan1 : 0\.000000$' \
    "a stable port reports zero, so the graph has a value"
expect "$out" 'changes=\+4  total=8' \
    "status shows delta and cumulative counter (key=value style)"
expect "$out" '\(300 s ago\)' "footer names the age of the previous poll"
expect_not "$out" '^changes_[a-z0-9_]* : -' \
    "no negative value ever reaches the RRD"
expect "$out" 'lan3 .*changes=n/a\(counter reset\)' \
    "a counter that went backwards (reboot) is skipped for one poll"
expect_not "$out" '^changes_lan3 : ' \
    "no metric for the interface whose counter was reset"
expect_not "$out" '^changes_(lo|br_lan|docker0|phy0_ap0) : ' \
    "only the monitored interfaces produce metrics"

# The NCV parser treats "=" like ":", so the human-readable port lines
# must be fenced off - otherwise every "link=up" would become an RRD
# dataset of its own.
view=$(ncv_view "$out")
expect "$view" '^changes_lan0 : 4\.000000$' \
    "the data message stays visible to the server's parser"
expect_not "$view" '=' \
    "no '=' line reaches the NCV parser (display lines are fenced off)"

# The graph sees a rate; the alert sees the four observed changes.
link_prev_state 240
# shellcheck disable=SC2086
out=$(IF_LINK_RED=5 $TESTSH "$REPO/extensions/if_link/if_link.sh")
expect "$out" '^changes_lan0 : 5\.000000$' "four-minute link count is normalized for the graph"
expect "$out" '^status testhost\.if_link green .*4 link change' "alert uses the observed count, not the normalized rate"

for elapsed in 0 -60 601; do
    link_prev_state "${elapsed}"
    # shellcheck disable=SC2086
    out=$($TESTSH "$REPO/extensions/if_link/if_link.sh")
    expect_not "$out" '^data testhost\.if_link$' "if_link sends no graph rate for ${elapsed}s"
done

# Thresholds: global yellow, per-interface red, and an override that
# switches alerting off again for a single port
link_prev_state
# shellcheck disable=SC2086
out=$(IF_LINK_YELLOW=2 $TESTSH "$REPO/extensions/if_link/if_link.sh")
expect "$out" '^status testhost\.if_link yellow ' \
    "IF_LINK_YELLOW turns the column yellow above the limit"
expect "$out" '&yellow lan0 .*\[yellow at >=2\]' \
    "the offending port names the threshold it crossed"
expect "$out" '&green lan1 ' \
    "ports below the threshold stay green"
link_prev_state
# shellcheck disable=SC2086
out=$(IF_LINK_YELLOW=2 IF_LINK_THRESHOLDS="lan0:1:3" \
    $TESTSH "$REPO/extensions/if_link/if_link.sh")
expect "$out" '^status testhost\.if_link red ' \
    "IF_LINK_THRESHOLDS raises the per-interface limit to red"
expect "$out" '&red lan0 .*\[red at >=3\]' "red limit named on the port line"
link_prev_state
# shellcheck disable=SC2086
out=$(IF_LINK_YELLOW=2 IF_LINK_THRESHOLDS="lan*::" \
    $TESTSH "$REPO/extensions/if_link/if_link.sh")
expect "$out" '^status testhost\.if_link green ' \
    "an empty per-interface entry switches alerting off for those ports"
link_prev_state
# shellcheck disable=SC2086
out=$(IF_LINK_YELLOW=2 IF_LINK_EXCLUDE="lan0" \
    $TESTSH "$REPO/extensions/if_link/if_link.sh")
expect "$out" '^status testhost\.if_link green ' \
    "IF_LINK_EXCLUDE keeps a known-flapping port out entirely"
expect_not "$out" '^changes_lan0 : ' "excluded port produces no metric"

# Explicit interface list: patterns allowed, kind filters bypassed,
# and a named port without a counter is reported instead of dropped
rm -f "$LINKSTATE"
# shellcheck disable=SC2086
out=$(IF_LINK_INTERFACES="lan* eth9 br-lan" \
    $TESTSH "$REPO/extensions/if_link/if_link.sh")
expect "$out" 'if_link: 6 interface\(s\) monitored' \
    "IF_LINK_INTERFACES limits and expands the list by glob"
expect "$out" '&green br-lan ' \
    "a bridge named explicitly is monitored despite the virtual filter"
expect "$out" '&clear eth9  no link change counter' \
    "a named port without a counter is called out"
expect_not "$out" '^&[a-z]+ eth1 ' "unlisted ports are skipped"

# Wireless and virtual interfaces can be switched on
rm -f "$LINKSTATE"
# shellcheck disable=SC2086
out=$(IF_LINK_WIRELESS=yes IF_LINK_VIRTUAL=yes IF_LINK_EXCLUDE="veth* docker*" \
    $TESTSH "$REPO/extensions/if_link/if_link.sh")
expect "$out" '&green phy0-ap0 ' "IF_LINK_WIRELESS includes the AP interfaces"
expect "$out" '&green br-lan '   "IF_LINK_VIRTUAL includes the bridges"
expect_not "$out" '^&[a-z]+ (vethpVH4oZ|docker0) ' \
    "container interfaces stay out via IF_LINK_EXCLUDE"
T0=$(($(date +%s) - 300))
printf 'IF phy0-ap0 %s 0\n' "$T0" > "$LINKSTATE"
# shellcheck disable=SC2086
out=$(IF_LINK_WIRELESS=yes $TESTSH "$REPO/extensions/if_link/if_link.sh")
expect "$out" '^changes_phy0_ap0 : 2\.000000$' \
    "NCV names are sanitized (no raw interface names with dashes)"
expect_not "$out" 'phy0-ap0 :' "no unsanitized metric name in the data message"

# No interface matches -> clear, not red
rm -f "$LINKSTATE"
# shellcheck disable=SC2086
out=$(IF_LINK_INTERFACES="nosuchif0" $TESTSH "$REPO/extensions/if_link/if_link.sh")
expect "$out" '^status testhost\.if_link clear ' \
    "an empty interface list reports clear, not red"
expect "$out" 'no interface matches IF_LINK_INTERFACES' "hint names the setting"

# No sysfs at all (FreeBSD) -> clear
# shellcheck disable=SC2086
out=$(FAKESYSNET_LINK="$TMP/no-such-sysfs" \
    $TESTSH "$REPO/extensions/if_link/if_link.sh")
expect "$out" '^status testhost\.if_link clear ' \
    "a host without the sysfs counters reports clear"

# Column name override
rm -f "$LINKSTATE"
# shellcheck disable=SC2086
out=$(IF_LINK_COLUMN=iflink $TESTSH "$REPO/extensions/if_link/if_link.sh")
expect "$out" '^status testhost\.iflink green ' \
    "column name is overridable via IF_LINK_COLUMN"

rm -f "$LINKSTATE"
PATH="${POLL_ORIG_PATH}"
unset IF_LINK_CFG FAKESYSNET_LINK XYMON_TEST_NOW

# ----------------------------------------------------------------------
echo "--- lxc ---"
# The fixtures mirror a Turris Omnia running LXC 6.0.5 on cgroup v2:
# four containers plus one whose name needs sanitizing, the memory
# controller not delegated to the container cgroups (so memory.current
# is missing for ca/web-01 and reads 0 for jd), and one container -
# sshproxy - with a working memory.current, to prove which source wins.
export FAKELXC_LS="$TESTDIR/lxc/fakelxc-ls"
export FAKELXC_INFO="$TESTDIR/lxc/fakelxc-info"
export FAKELXC_AUTOSTART="$TESTDIR/lxc/fakelxc-autostart"
export FAKELXC_UCI="$TESTDIR/lxc/lxc-auto"
export FAKELXC_CGROUP="$TESTDIR/lxc/cgroup"
export FAKELXC_PROC="$TESTDIR/lxc/proc"
export FAKELXC_DIR="$TESTDIR/lxc/data/normal"
export LXC_CFG="$TESTDIR/lxc/lxc_test.cfg"
unset LXC_REQUIRED LXC_OPTIONAL LXC_IGNORE LXC_DOWN_COLOR LXC_RAM \
    LXC_METRICS LXC_COLUMN LXC_RAM_YELLOW LXC_RAM_RED LXC_CPU_YELLOW \
    LXC_CPU_RED FAKELXC_NOF 2>/dev/null || true
LXCSTATE="$TMP/lxc.testhost.state"

# The RSS sums are in pages, so the expected MiB depend on the page
# size of the machine running the test suite (4 KiB on x86, 16 KiB on
# some arm64) - compute them the same way the extension does.
LXCPS=$(getconf PAGESIZE 2>/dev/null)
case "$LXCPS" in ''|*[!0-9]*) LXCPS=4096 ;; esac
mib() { LC_ALL=C awk -v p="$LXCPS" -v n="$1" 'BEGIN { printf "%.1f", n * p / 1048576 }'; }
CA_RAM=$(mib 3808)          # 2308 + 1000 + 500 pages
JD_RAM=$(mib 5000)          # 2000 + 3000 pages
WEB_RAM=$(mib 250)

rm -f "$LXCSTATE"
# shellcheck disable=SC2086
out=$($TESTSH "$REPO/extensions/lxc/lxc.sh")
rc=$?
if [ "$rc" -ne 0 ]; then
    echo "FAIL: lxc.sh exited with $rc"
    printf '%s\n' "$out"
    exit 1
fi
expect "$out" '^status testhost\.lxc green ' \
    "everything that should run is running"
expect "$out" 'lxc: 4 of 5 container\(s\) running' "summary counts the containers"
expect "$out" '&green jd  state=RUNNING  autostart=yes\(lxc\.start\.auto\+lxc-auto\)' \
    "the status line names every source that wants a container running"
expect "$out" '&green sshproxy  state=RUNNING  autostart=yes\(lxc-auto\)' \
    "a container started by OpenWrt's lxc-auto is expected to run, without lxc.start.auto"
expect "$out" '&green ca  state=RUNNING  autostart=no' \
    "a container nobody autostarts is still reported when it runs"
expect "$out" '&clear thunderbird-test  state=STOPPED  autostart=no  not autostarted' \
    "a stopped container nobody autostarts is not a fault"
expect "$out" "^ca_ram : $CA_RAM\$" \
    "RAM falls back to the RSS sum from /proc where the cgroup has no memory.current"
expect "$out" "^jd_ram : $JD_RAM\$" \
    "a memory.current of 0 (controller not accounting) counts as missing, not as 0 MiB"
expect "$out" '^sshproxy_ram : 256\.0$' \
    "a working memory.current wins over the /proc estimate"
expect "$out" "^web_01_ram : $WEB_RAM\$" \
    "metric names are sanitized (web-01 -> web_01)"
expect "$out" '^count_total : 5$'   "count_total counts every defined container"
expect "$out" '^count_running : 4$' "count_running counts the running ones"
expect "$out" '^count_down : 0$'    "count_down is 0 while nothing is missing"
expect_not "$out" '^[a-z0-9_]+_(cpu|netin|netout) : ' \
    "no rates on the first poll - there is nothing to compare against"
if grep -q '^CT ca [0-9][0-9]* 3246951260 47117625 555609848$' "$LXCSTATE" 2>/dev/null; then
    echo "ok:   state file primed with the cumulative counters"
else
    echo "FAIL: state file missing or incomplete ($LXCSTATE)"
    FAIL=1
fi

# Previous poll, 5 minutes ago: ca has used 15 s of CPU and moved 3/6 MB,
# jd's byte counters went backwards and sshproxy's CPU counter did -
# both of which is what a container restart looks like.
lxc_prev_state() {
    lps_t0=$(($(date +%s) - 300))
    {
        printf 'CT ca %s %s %s %s\n' "$lps_t0" 3231951260 44117625 549609848
        printf 'CT jd %s %s %s %s\n' "$lps_t0" 997000000 47117625 555609848
        printf 'CT sshproxy %s %s %s %s\n' "$lps_t0" 999999999999 0 0
        printf 'CT web-01 %s %s %s %s\n' "$lps_t0" 249700000 10000 20000
    } > "$LXCSTATE"
}

lxc_prev_state
# shellcheck disable=SC2086
out=$($TESTSH "$REPO/extensions/lxc/lxc.sh")
expect "$out" '^status testhost\.lxc green ' "rates alone do not color the column"
expect_rate "$out" "ca_cpu" 5.0 \
    "CPU percent from the cgroup's cpu.stat delta (15 s over 300 s)"
expect_rate "$out" "ca_netin" 80.0 \
    "netin is lxc-info's TX counter, i.e. traffic into the container"
expect_rate "$out" "ca_netout" 160.0 "netout is lxc-info's RX counter"
expect_rate "$out" "web_01_cpu" 0.1 "a small CPU delta still produces a value"
expect "$out" 'cpu=[0-9.]+%  net=[0-9.]+/[0-9.]+ kbit/s' \
    "status line shows the rates (key=value style)"
expect_not "$out" '^jd_(netin|netout) : ' \
    "byte counters that went backwards (container restart) are skipped for one poll"
expect_not "$out" '^sshproxy_cpu : ' \
    "a CPU counter that went backwards is skipped for one poll"
expect "$out" '^jd_cpu : ' \
    "the other metrics of that container are unaffected"
expect_not "$out" '^[a-z0-9_]+_(cpu|netin|netout) : -' \
    "no negative value ever reaches the RRD"
expect "$out" '\(30[01] s ago\)' "footer names the age of the previous poll"

# lxc-info sums all interfaces of a container and understands the
# human-readable units older versions print even with -H.
lxc_prev_state
# shellcheck disable=SC2086
out=$($TESTSH "$REPO/extensions/lxc/lxc.sh")
expect_rate "$out" "sshproxy_netin" 40.0 \
    "traffic is summed over all interfaces of a container (1000000+500000 bytes)"

# The NCV parser treats "=" like ":", so the human-readable lines must
# be fenced off - otherwise every "state=RUNNING" would become an RRD
# dataset of its own.
view=$(ncv_view "$out")
expect "$view" '^count_total : 5$' \
    "the data message stays visible to the server's parser"
expect_not "$view" '=' \
    "no '=' line reaches the NCV parser (display lines are fenced off)"

# The /proc scan must not pick up processes of the host or of a
# container whose name merely starts with the same characters.
expect "$out" "^ca_ram : $CA_RAM\$" \
    "the RSS scan stops at the cgroup path boundary (lxc.payload.cats is not ca)"

# --- containers that should run but do not ----------------------------
rm -f "$LXCSTATE"
# shellcheck disable=SC2086
out=$(FAKELXC_DIR="$TESTDIR/lxc/data/down" $TESTSH "$REPO/extensions/lxc/lxc.sh")
expect "$out" '^status testhost\.lxc red ' \
    "a container that should run and does not turns the column red"
expect "$out" 'lxc: 2 of 4 container\(s\) not running although they should: jd sshproxy' \
    "the summary names the missing containers"
expect "$out" '&red jd  state=STOPPED .*should be running' \
    "the container line says why it is red"
expect "$out" '&red sshproxy  state=STOPPED  autostart=yes\(lxc-auto\)' \
    "a container listed only in /etc/config/lxc-auto is caught too"
expect "$out" '&clear thunderbird-test ' \
    "the stopped container nobody wants stays uncolored"
expect "$out" '^count_down : 2$' "count_down counts them for the graph"
expect_not "$out" '^(jd|sshproxy)_(ram|cpu) : ' \
    "a stopped container produces no resource metrics"

# LXC_REQUIRED replaces the automatic detection completely
# shellcheck disable=SC2086
out=$(FAKELXC_DIR="$TESTDIR/lxc/data/down" LXC_REQUIRED="ca" \
    $TESTSH "$REPO/extensions/lxc/lxc.sh")
expect "$out" '^status testhost\.lxc green ' \
    "LXC_REQUIRED overrides lxc.start.auto and /etc/config/lxc-auto"
expect "$out" '&green ca .*autostart=yes\(required\)' "the required container is named as such"

# LXC_OPTIONAL takes single containers out of the expected set again
# shellcheck disable=SC2086
out=$(FAKELXC_DIR="$TESTDIR/lxc/data/down" LXC_OPTIONAL="jd*" \
    $TESTSH "$REPO/extensions/lxc/lxc.sh")
expect "$out" '&clear jd .*autostart=no' "LXC_OPTIONAL makes a stopped container harmless"
expect "$out" '&red sshproxy ' "the others stay red"

# LXC_DOWN_COLOR downgrades the alarm
# shellcheck disable=SC2086
out=$(FAKELXC_DIR="$TESTDIR/lxc/data/down" LXC_DOWN_COLOR=yellow \
    $TESTSH "$REPO/extensions/lxc/lxc.sh")
expect "$out" '^status testhost\.lxc yellow ' "LXC_DOWN_COLOR=yellow is honored"

# LXC_IGNORE drops a container entirely
rm -f "$LXCSTATE"
# shellcheck disable=SC2086
out=$(LXC_IGNORE="thunderbird*" $TESTSH "$REPO/extensions/lxc/lxc.sh")
expect_not "$out" 'thunderbird' "LXC_IGNORE removes the container from the report"
expect "$out" '^count_total : 4$' "and from the counts"

# --- the measurement switches -----------------------------------------
rm -f "$LXCSTATE"
# shellcheck disable=SC2086
out=$(LXC_RAM=off $TESTSH "$REPO/extensions/lxc/lxc.sh")
expect_not "$out" '_ram : ' "LXC_RAM=off switches the memory measurement off"
rm -f "$LXCSTATE"
# shellcheck disable=SC2086
out=$(LXC_RAM=cgroup $TESTSH "$REPO/extensions/lxc/lxc.sh")
expect "$out" '^sshproxy_ram : 256\.0$' "LXC_RAM=cgroup keeps the accounted container"
expect_not "$out" '^ca_ram : ' \
    "LXC_RAM=cgroup reports nothing where the controller does not account"
lxc_prev_state
# shellcheck disable=SC2086
out=$(LXC_METRICS="ram" $TESTSH "$REPO/extensions/lxc/lxc.sh")
expect "$out" '^ca_ram : ' "LXC_METRICS selects the metrics to graph"
expect_not "$out" '_(cpu|netin|netout) : ' "the unselected ones are not sent"

# --- optional resource thresholds -------------------------------------
lxc_prev_state
# shellcheck disable=SC2086
out=$(LXC_RAM_YELLOW=100 $TESTSH "$REPO/extensions/lxc/lxc.sh")
expect "$out" '^status testhost\.lxc yellow ' "LXC_RAM_YELLOW colors the column"
expect "$out" '&yellow sshproxy .*\[yellow at >=100 MiB\]' \
    "the offending container names the threshold it crossed"
expect "$out" '&green ca ' "containers below the threshold stay green"
lxc_prev_state
# shellcheck disable=SC2086
out=$(LXC_CPU_RED=4 $TESTSH "$REPO/extensions/lxc/lxc.sh")
expect "$out" '^status testhost\.lxc red ' "LXC_CPU_RED colors the column"
expect "$out" '&red ca .*red at >=4% CPU' "the CPU threshold is named on the line"

# --- degraded environments --------------------------------------------
# An lxc-ls too old for -F: the container list still works, the
# autostart flag then comes from the other two sources only.
rm -f "$LXCSTATE"
# shellcheck disable=SC2086
out=$(FAKELXC_DIR="$TESTDIR/lxc/data/down" FAKELXC_NOF=1 \
    $TESTSH "$REPO/extensions/lxc/lxc.sh")
expect "$out" '^status testhost\.lxc red ' \
    "an lxc-ls without -F still finds the containers that should run"
expect "$out" '&red jd  state=STOPPED  autostart=yes\(lxc-auto\+lxc-autostart\)' \
    "state and PID then come from lxc-info instead"

# No lxc-info (a separate package on OpenWrt): everything but the
# traffic metrics still works.
rm -f "$LXCSTATE"
# shellcheck disable=SC2086
out=$(FAKELXC_INFO="$TMP/no-such-lxc-info" $TESTSH "$REPO/extensions/lxc/lxc.sh")
expect "$out" '^status testhost\.lxc green ' "a missing lxc-info does not break the test"
expect "$out" '^ca_ram : ' "memory is still measured without lxc-info"
expect_not "$out" '_(netin|netout) : ' "only the traffic metrics are gone"

# No container at all, and no LXC at all -> clear, not red
# shellcheck disable=SC2086
out=$(FAKELXC_DIR="$TESTDIR/lxc/data/empty" $TESTSH "$REPO/extensions/lxc/lxc.sh")
expect "$out" '^status testhost\.lxc clear ' \
    "a host without containers reports clear, not red"
expect "$out" 'no LXC container defined' "the message says why"
# shellcheck disable=SC2086
out=$(LXC_CFG="$TESTDIR/lxc/lxc_test_nolxc.cfg" $TESTSH "$REPO/extensions/lxc/lxc.sh")
expect "$out" '^status testhost\.lxc clear ' "a host without LXC reports clear"
expect "$out" 'lxc-ls not found' "the message names the missing tool"

# Column name override
rm -f "$LXCSTATE"
# shellcheck disable=SC2086
out=$(LXC_COLUMN=container $TESTSH "$REPO/extensions/lxc/lxc.sh")
expect "$out" '^status testhost\.container green ' \
    "column name is overridable via LXC_COLUMN"

rm -f "$LXCSTATE"
unset LXC_CFG FAKELXC_DIR FAKELXC_LS FAKELXC_INFO FAKELXC_AUTOSTART \
    FAKELXC_UCI FAKELXC_CGROUP FAKELXC_PROC

# ----------------------------------------------------------------------
echo "--- systemd ---"
# The fixtures mirror a Rocky Linux HPC node: a failed timer service
# (dnf-makecache), a failed wait-online unit, a failed mount, a service
# with two automatic restarts on record (slurmd) and a unit that is
# referenced but not installed (plymouth-start, LOAD not-found). The
# fixture directory is copied, so the restart counters can be changed
# between the polls.
export FAKESYSTEMCTL="$TESTDIR/systemd/fakesystemctl"
export FAKESYSD_RUNDIR="$TMP/sysd-run"
export FAKESYSTEMCTL_DIR="$TMP/sysd-fx"
export SYSD_CFG="$TESTDIR/systemd/systemd_test.cfg"
unset SYSD_ENABLE SYSD_COLUMN SYSD_FAILED_COLOR SYSD_IGNORE SYSD_WARN \
    SYSD_REQUIRED SYSD_DOWN_COLOR SYSD_TRANSITION_COLOR SYSD_RESTART_COLOR \
    SYSD_RESTART_HOLD SYSD_RESTART_IGNORE FAKESYSTEMCTL_NONR 2>/dev/null || true
SYSDSTATE="$TMP/systemd.testhost.state"
rm -rf "$FAKESYSTEMCTL_DIR" "$SYSDSTATE"
cp -r "$TESTDIR/systemd/data" "$FAKESYSTEMCTL_DIR"
mkdir -p "$FAKESYSD_RUNDIR"

# Advance from the last successful snapshot by one poll (300s by default).
sysd_poll_time() {
    sysd_prev=1800000000
    if [ -r "${SYSDSTATE}" ]; then
        sysd_prev=$(awk '$1 == "T" { print $2; exit }' "${SYSDSTATE}")
    fi
    printf '%s\n' "$((sysd_prev + ${1:-300}))"
}
sysd_run() {
    # shellcheck disable=SC2086  # TESTSH may be multi-word ("busybox sh")
    PATH="${POLL_CLOCK}:${PATH}" XYMON_TEST_NOW="$(sysd_poll_time "${1:-300}")" \
        $TESTSH "$REPO/extensions/systemd/systemd.sh"
}
# sysd_status <output> -> the status message only, without a following
# "data" message
sysd_status() {
    printf '%s\n' "$1" | awk '/^data / { exit } { print }'
}
# sysd_age <unit> <seconds> -- pretend the last restart of <unit> was
# seen <seconds> ago (rewrites the state file)
sysd_age() {
    awk -v u="$1" -v t="$(( $(sysd_poll_time) - $2 ))" \
        '($1 == "R" || $1 == "H") && $2 == u { $4 = t } { print }' "$SYSDSTATE" \
        > "$SYSDSTATE.new" && mv "$SYSDSTATE.new" "$SYSDSTATE"
}

# First poll: failed units count, restart counters are only recorded
out=$(sysd_run)
rc=$?
if [ "$rc" -ne 0 ]; then
    echo "FAIL: systemd.sh exited with $rc"
    printf '%s\n' "$out"
    exit 1
fi
expect "$out" '^status testhost\.systemd red ' "failed units turn the column red"
expect "$out" 'systemd: degraded, 3 failed unit\(s\)$' \
    "summary names the system state and the number of failed units"
expect "$out" '^&red System state: degraded$' \
    "degraded is shown in the color of the failed units"
expect "$out" '^&red scratch\.mount  failed  /scratch$' \
    "failed units of every type are listed, not only services"
expect_not "$out" 'plymouth' "a not-found unit that is merely inactive is no failure"
expect "$out" 'first poll: the restart counters are recorded now' \
    "first poll explains why no restarts are shown yet"
expect_not "$out" '^data testhost\.systemd$' \
    "no data message on the first poll - restarts are not known yet"
expect "$(cat "$SYSDSTATE" 2>/dev/null)" '^R slurmd\.service 2 0 0$' \
    "state file records the restart counter of every loaded service"
expect_not "$(cat "$SYSDSTATE" 2>/dev/null)" 'plymouth|\.mount|\.timer' \
    "only loaded services are tracked for restarts"

# Second poll: slurmd restarted three more times
printf 'slurmd.service 5\n' > "$FAKESYSTEMCTL_DIR/nrestarts"
out=$(sysd_run 240)
expect "$out" '^&yellow slurmd\.service  3 restart\(s\), the last one 0 min ago \(NRestarts=5\)$' \
    "an automatic restart since the previous poll is listed in yellow"
expect "$out" ', 1 service\(s\) restarted$' "summary counts the restarted services"
expect "$out" '^data testhost\.systemd$' "data message for the RRD is sent from the second poll on"
expect "$out" '^failed : 3$' "data: number of failed units"
expect "$out" '^restarts : 3\.750000$' "three restarts in four minutes on the five-minute graph scale"
expect_not "$(ncv_view "$(sysd_status "$out")")" '.' \
    "the status message itself carries nothing the NCV parser would graph"

# Ignore every failed unit from here on, so only the restarts color it
export SYSD_IGNORE="*"
out=$(sysd_run)
expect "$out" '^status testhost\.systemd yellow ' \
    "the restart color is held at the next poll (default 30 min)"
expect "$out" 'slurmd\.service  3 restart\(s\)' "the held restart stays listed"
expect "$out" '^restarts : 0\.000000$' "a held restart is not counted again in the graph"
expect "$out" '^failed : 0$' "ignored failed units are not graphed"
expect "$out" 'degraded, 0 failed unit\(s\) \(\+3 ignored\)' \
    "summary mentions the ignored units"
expect "$out" '^&clear dnf-makecache\.service  failed - ignored \(SYSD_IGNORE\)' \
    "ignored failed units are still listed"
expect "$out" 'degraded only because of ignored units' \
    "a degraded state caused by ignored units is explained"

sysd_age slurmd.service 1700
out=$(sysd_run)
expect "$out" '^status testhost\.systemd yellow ' "still yellow 28 min after the restart"
sysd_age slurmd.service 1900
out=$(sysd_run)
expect "$out" '^status testhost\.systemd green ' "green again once the hold time is over"
expect_not "$out" 'slurmd' "an expired restart is no longer listed"

sysd_age slurmd.service 1900
out=$(SYSD_RESTART_HOLD=3600 sysd_run)
expect "$out" '^status testhost\.systemd yellow ' "SYSD_RESTART_HOLD extends the hold time"
expect "$out" 'last 60 min' "the restart list names the hold time"

sysd_age slurmd.service 60
out=$(SYSD_RESTART_HOLD=0 sysd_run)
expect "$out" '^status testhost\.systemd green ' \
    "SYSD_RESTART_HOLD=0 colors only the poll that saw the restart"

# A manual restart resets NRestarts; restarts after that still count
sysd_age slurmd.service 1900
printf 'slurmd.service 1\n' > "$FAKESYSTEMCTL_DIR/nrestarts"
out=$(sysd_run)
expect "$out" '^restarts : 1\.000000$' \
    "a counter below the previous value counts as reset, its value as new restarts"
expect "$out" 'slurmd\.service  1 restart\(s\)' \
    "the hold window starts over after an expired one"

printf 'slurmd.service 4\n' > "$FAKESYSTEMCTL_DIR/nrestarts"
out=$(SYSD_RESTART_COLOR=green sysd_run)
expect "$out" '^status testhost\.systemd green ' "SYSD_RESTART_COLOR=green never alarms"
expect "$out" '^&green slurmd\.service  4 restart\(s\)' \
    "... but restarts within the hold time add up and stay listed"
expect "$out" '^restarts : 3\.000000$' "... and are still graphed"

printf 'slurmd.service 6\n' > "$FAKESYSTEMCTL_DIR/nrestarts"
out=$(SYSD_RESTART_IGNORE="slurm*" sysd_run)
expect "$out" '^status testhost\.systemd green ' "SYSD_RESTART_IGNORE suppresses the alarm"
expect "$out" '^&clear slurmd\.service  6 restart\(s\) - ignored' \
    "an ignored restart is still listed"
expect "$out" '^restarts : 0\.000000$' "an ignored restart is not graphed"

# A service that appeared since the previous poll: all its restarts are new
printf 'newd.service loaded active running New daemon\n' >> "$FAKESYSTEMCTL_DIR/units.txt"
printf 'Id=newd.service\nLoadState=loaded\nActiveState=active\nSubState=running\nNRestarts=4\nDescription=New daemon\n' \
    > "$FAKESYSTEMCTL_DIR/show/newd.service"
out=$(SYSD_RESTART_IGNORE="slurm*" sysd_run)
expect "$out" '^&yellow newd\.service  4 restart\(s\)' \
    "a service loaded since the previous poll counts all its restarts"

# Required units
out=$(SYSD_REQUIRED="sshd nfs-server foo.service chronyd.service" sysd_run)
expect "$out" '^status testhost\.systemd red ' "a required unit that is down turns the column red"
expect "$out" '^&green sshd\.service  active \(running\)  OpenSSH server daemon$' \
    "a name without suffix means .service"
expect "$out" '^&red nfs-server\.service  inactive \(dead\)' "an inactive required unit is red"
expect "$out" '^&red foo\.service  not found - no such unit on this host$' \
    "a required unit that does not exist is red"
expect "$out" '2 required unit\(s\) down' "summary counts the required units that are down"
out=$(SYSD_REQUIRED="nfs-server" SYSD_DOWN_COLOR=yellow SYSD_RESTART_COLOR=green sysd_run)
expect "$out" '^status testhost\.systemd yellow ' "SYSD_DOWN_COLOR=yellow"
printf 'Id=ssh.service\nLoadState=loaded\nActiveState=activating\nSubState=auto-restart\nNRestarts=0\nDescription=OpenBSD Secure Shell server\n' \
    > "$FAKESYSTEMCTL_DIR/show/sshd.service"
out=$(SYSD_REQUIRED="sshd" SYSD_RESTART_COLOR=green sysd_run)
expect "$out" '^&red sshd\.service \(= ssh\.service\)  activating \(auto-restart\)' \
    "an alias shows the real unit, and waiting for an auto-restart counts as down"
cp "$TESTDIR/systemd/data/show/sshd.service" "$FAKESYSTEMCTL_DIR/show/sshd.service"
unset SYSD_IGNORE

# Failed unit colors
out=$(SYSD_IGNORE="NetworkManager* *.mount" SYSD_WARN="dnf-*" \
    SYSD_RESTART_COLOR=green sysd_run)
expect "$out" '^status testhost\.systemd yellow ' "SYSD_WARN turns a failed unit yellow only"
expect "$out" '^&yellow dnf-makecache\.service  failed' "the SYSD_WARN unit is listed in yellow"
out=$(SYSD_FAILED_COLOR=yellow SYSD_RESTART_COLOR=green sysd_run)
expect "$out" '^status testhost\.systemd yellow ' "SYSD_FAILED_COLOR=yellow"

# System states
echo running > "$FAKESYSTEMCTL_DIR/state"
out=$(SYSD_IGNORE="*" SYSD_RESTART_COLOR=green sysd_run)
expect "$out" '^&green System state: running$' "a running system is green"
echo starting > "$FAKESYSTEMCTL_DIR/state"
out=$(SYSD_IGNORE="*" SYSD_RESTART_COLOR=green sysd_run)
expect "$out" '^status testhost\.systemd yellow ' "a booting system is yellow"
expect "$out" 'still booting' "... and says so"
out=$(SYSD_IGNORE="*" SYSD_RESTART_COLOR=green SYSD_TRANSITION_COLOR=green sysd_run)
expect "$out" '^status testhost\.systemd green ' "SYSD_TRANSITION_COLOR=green"
echo maintenance > "$FAKESYSTEMCTL_DIR/state"
out=$(SYSD_IGNORE="*" SYSD_RESTART_COLOR=green sysd_run)
expect "$out" '^status testhost\.systemd red ' "maintenance mode is red"
echo offline > "$FAKESYSTEMCTL_DIR/state"
out=$(sysd_run)
expect "$out" '^status testhost\.systemd clear ' \
    "offline (another init system is PID 1) reports clear"

# Errors are reported with systemctl's own message
rm -f "$FAKESYSTEMCTL_DIR/state"
out=$(sysd_run)
expect "$out" '^status testhost\.systemd yellow .*cannot query systemd' \
    "a failing is-system-running reports yellow"
expect "$out" 'Failed to connect to bus' "... with the message of systemctl"
echo degraded > "$FAKESYSTEMCTL_DIR/state"
: > "$FAKESYSTEMCTL_DIR/units.fail"
out=$(sysd_run)
expect "$out" '^status testhost\.systemd yellow ' "a failing list-units reports yellow"
expect "$out" 'Failed to list units: Connection timed out' "... with the message of systemctl"
echo maintenance > "${FAKESYSTEMCTL_DIR}/state"
out=$(sysd_run)
expect "${out}" '^status testhost\.systemd red ' \
    "a list-units failure cannot downgrade maintenance to yellow"
expect "${out}" '^&red System state: maintenance$' \
    "the known critical system state remains visible on query failure"
echo degraded > "${FAKESYSTEMCTL_DIR}/state"
rm -f "$FAKESYSTEMCTL_DIR/units.fail"

# Restart holds survive unloading, including a snapshot with no services.
# Reappearing units must use a fresh baseline, while retaining the event.
export SYSD_IGNORE="*"
cp "${TESTDIR}/systemd/data/units.txt" "${FAKESYSTEMCTL_DIR}/units.txt"
rm -f "${SYSDSTATE}" "${FAKESYSTEMCTL_DIR}/nrestarts"
sysd_run > /dev/null
printf 'slurmd.service 3\n' > "${FAKESYSTEMCTL_DIR}/nrestarts"
out=$(sysd_run)
expect "${out}" '^&yellow slurmd\.service  1 restart\(s\)' \
    "record a restart before the service is unloaded"
awk '$1 != "slurmd.service"' "${FAKESYSTEMCTL_DIR}/units.txt" \
    > "${FAKESYSTEMCTL_DIR}/units.new"
mv "${FAKESYSTEMCTL_DIR}/units.new" "${FAKESYSTEMCTL_DIR}/units.txt"
out=$(sysd_run)
expect "${out}" '^status testhost\.systemd yellow ' \
    "an unloaded unit keeps the restart color during the hold"
expect "${out}" '^&yellow slurmd\.service  1 restart\(s\)' \
    "an unloaded unit keeps its detected restart in the report"
expect "${out}" '^restarts : 0\.000000$' "an unloaded held event is not graphed twice"
expect "$(cat "${SYSDSTATE}")" '^H slurmd\.service 3 [0-9]+ 1$' \
    "unloaded unit keeps its event without retaining the old baseline"
out=$(sysd_run)
expect "${out}" '^&yellow slurmd\.service  1 restart\(s\)' \
    "the unloaded event survives more than one poll"
cp "${TESTDIR}/systemd/data/units.txt" "${FAKESYSTEMCTL_DIR}/units.txt"
printf 'slurmd.service 1\n' > "${FAKESYSTEMCTL_DIR}/nrestarts"
out=$(sysd_run)
expect "${out}" '^restarts : 1\.000000$' "a reloaded unit starts a new counter baseline"
expect "${out}" '^&yellow slurmd\.service  2 restart\(s\)' \
    "a reloaded unit adds new restarts to the held event"
: > "${FAKESYSTEMCTL_DIR}/units.txt"
out=$(sysd_run)
expect "${out}" '^status testhost\.systemd yellow ' \
    "the hold survives a snapshot with no loaded services at all"
expect "${out}" '^restarts : 0\.000000$' "an empty service snapshot graphs no new restarts"
sysd_age slurmd.service 1900
out=$(sysd_run)
expect "${out}" '^status testhost\.systemd green ' \
    "an unloaded unit turns green once its hold expires"
expect_not "${out}" 'slurmd' "an expired unloaded event disappears from the report"
expect_not "$(cat "${SYSDSTATE}")" 'slurmd' \
    "an expired unloaded event is removed from the state"

# Query errors are warnings, not an unsupported property; preserve the
# snapshot and held alarms so recovery counts from the last good query.
cp "${TESTDIR}/systemd/data/units.txt" "${FAKESYSTEMCTL_DIR}/units.txt"
echo running > "${FAKESYSTEMCTL_DIR}/state"
rm -f "${SYSDSTATE}" "${FAKESYSTEMCTL_DIR}/nrestarts"
sysd_run > /dev/null
printf 'slurmd.service 3\n' > "${FAKESYSTEMCTL_DIR}/nrestarts"
sysd_run > /dev/null
cp "${SYSDSTATE}" "${SYSDSTATE}.saved"
: > "${FAKESYSTEMCTL_DIR}/show.fail"
out=$(SYSD_RESTART_COLOR=red sysd_run)
expect "${out}" '^status testhost\.systemd red ' \
    "a failed restart query preserves an unexpired critical restart alarm"
expect "${out}" '^&red slurmd\.service  1 restart\(s\)' \
    "a held event remains listed when querying counters fails"
expect "${out}" '^&yellow Automatic restarts: cannot query counters:' \
    "the failed restart query is explicitly marked as a warning"
expect "${out}" 'Failed to get properties: Connection timed out' \
    "the counter query keeps systemctl's diagnostic"
expect_not "${out}" '^data testhost\.systemd$' \
    "failed restart queries send no misleading metrics"
if ! cmp -s "${SYSDSTATE}" "${SYSDSTATE}.saved"; then
    echo "FAIL: a failed counter query changed the last successful snapshot"
    FAIL=1
fi
sysd_age slurmd.service 1900
out=$(sysd_run)
expect "${out}" '^status testhost\.systemd yellow ' \
    "a counter query failure warns even without any held alarm"
expect_not "${out}" 'slurmd' "held alarms still expire during query failures"
rm -f "${FAKESYSTEMCTL_DIR}/show.fail"
printf 'slurmd.service 5\n' > "${FAKESYSTEMCTL_DIR}/nrestarts"
out=$(sysd_run)
expect "${out}" '^restarts : 2\.000000$' \
    "recovery counts restarts since the last successful query"
rm -f "${SYSDSTATE}"
: > "${FAKESYSTEMCTL_DIR}/show.fail"
out=$(sysd_run)
expect "${out}" '^status testhost\.systemd yellow ' \
    "a failed first counter query also warns"
expect_not "${out}" '^data testhost\.systemd$' \
    "a failed first counter query cannot initialize the RRD"
if [ -e "${SYSDSTATE}" ]; then
    echo "FAIL: a failed first counter query created a snapshot"
    FAIL=1
fi
rm -f "${FAKESYSTEMCTL_DIR}/show.fail" "${SYSDSTATE}.saved"
unset SYSD_IGNORE
echo degraded > "${FAKESYSTEMCTL_DIR}/state"

# A bad clock interval or a missed polling window must not create
# a fake rate or an RRD containing only the failed-unit dataset.
sysd_run >/dev/null
for elapsed in 0 -60 601; do
    out=$(sysd_run "${elapsed}")
    expect "$out" '^status testhost\.systemd red ' "systemd still reports status for ${elapsed}s"
    expect_not "$out" '^data testhost\.systemd$' "systemd sends neither graph metric for ${elapsed}s"
done

# systemd older than 235: no NRestarts, no restart check and no graph
rm -f "$SYSDSTATE"
FAKESYSTEMCTL_NONR=1 sysd_run > /dev/null
out=$(FAKESYSTEMCTL_NONR=1 sysd_run)
expect "$out" 'Automatic restarts: not available' "without NRestarts the restart check is skipped"
expect "$out" '^status testhost\.systemd red ' "... and the rest of the test still works"
expect_not "$out" '^data testhost\.systemd$' \
    "... but no data message: the RRD needs both values from the start"
out=$(SYSD_IGNORE="*" FAKESYSTEMCTL_NONR=1 sysd_run)
expect "${out}" '^status testhost\.systemd green ' \
    "an unsupported NRestarts property is not a counter query failure"

# Not applicable / switched off
out=$(SYSD_ENABLE=no sysd_run)
expect "$out" '^status testhost\.systemd clear .*systemd: disabled' \
    "SYSD_ENABLE=no reports a clear column"
rmdir "$FAKESYSD_RUNDIR"
out=$(sysd_run)
expect "$out" '^status testhost\.systemd clear .*not applicable' \
    "a host not booted with systemd reports clear"
expect "$out" 'not managed by systemd' "... and says why"
mkdir -p "$FAKESYSD_RUNDIR"

out=$(SYSD_COLUMN=svc sysd_run)
expect "$out" '^status testhost\.svc ' "column name is overridable via SYSD_COLUMN"

rm -rf "$FAKESYSTEMCTL_DIR" "$FAKESYSD_RUNDIR" "$SYSDSTATE"
unset SYSD_CFG FAKESYSTEMCTL FAKESYSD_RUNDIR FAKESYSTEMCTL_DIR XYMON_TEST_DATE

# ----------------------------------------------------------------------
echo "--- bcache ---"
# The fixtures are recorded on an Ubuntu 24.04 host (kernel 6.8): one
# cache set on an NVMe partition, six HDD backing devices in writeback
# mode. bc_build turns the recorded "name:value" lines into a sysfs
# tree with one file per attribute and the symlinks the kernel creates
# (cache, dev, bdevN, cacheN, /sys/block/bcacheN/bcache). The five other
# backing devices are copies of sdf with the UUIDs of that host.
BCROOT="$TMP/bcsys"
BCSET=06912c73-4920-4fe7-9cec-cc398e17c092
BCSTATE="$TMP/bcache.testhost.state"
export BCACHE_SYSFS="$BCROOT"
unset BCACHE_CFG BCACHE_COLUMN BCACHE_STATEDIR BCACHE_FORGET \
    BCACHE_VANISHED_COLOR BCACHE_MIN_BDEVS BCACHE_MODE BCACHE_MODE_COLOR \
    BCACHE_NOCACHE_COLOR BCACHE_IOERR_COLOR BCACHE_CUTOFF_COLOR \
    BCACHE_CUTOFF_SYNC_COLOR BCACHE_HIT_YELLOW BCACHE_HIT_RED \
    BCACHE_HIT_MINREQ BCACHE_PRIO_STATS BCACHE_INTERNAL 2>/dev/null || true

# bc_attrs <dir> <fixture> -- one file per "name:value" line; lines of
# the same name (writeback_rate_debug, priority_stats) are appended
bc_attrs() {
    mkdir -p "$1"
    while IFS= read -r ba_line; do
        ba_name=${ba_line%%:*}
        mkdir -p "$1/$(dirname "$ba_name")"
        printf '%s\n' "${ba_line#*:}" >> "$1/$ba_name"
    done < "$2"
}

bc_build() {
    rm -rf "$BCROOT" "$BCSTATE"
    mkdir -p "$BCROOT/block" "$BCROOT/fs/bcache"
    bc_attrs "$BCROOT/fs/bcache/$BCSET" "$TESTDIR/bcache/cset.txt"
    mkdir -p "$BCROOT/block/nvme0n1/nvme0n1p1"
    bc_attrs "$BCROOT/block/nvme0n1/nvme0n1p1/bcache" "$TESTDIR/bcache/cache.txt"
    cp "$TESTDIR/bcache/cache.stat" "$BCROOT/block/nvme0n1/nvme0n1p1/stat"
    ln -s ../../../block/nvme0n1/nvme0n1p1/bcache "$BCROOT/fs/bcache/$BCSET/cache0"
    bb_n=0
    for bb_spec in sdf:17e640c6-7733-4b73-af9c-b76e237d5f1f \
        sda:5f42606b-1cbe-43ab-b712-d498bc8d18c9 \
        sdb:56f0b7f4-eeea-4f1a-88fd-4ae06c299bf1 \
        sdc:c0afb1ca-6149-4db2-89bb-bed49d7b999e \
        sdd:d9c49827-b8f6-4f8b-a940-e0b3ae1f400d \
        sde:d6770f1c-9d3a-4b6e-99d3-63a414762848; do
        bb_dev=${bb_spec%%:*}
        bb_uuid=${bb_spec#*:}
        sed -e "s/^backing_dev_name:.*/backing_dev_name:$bb_dev/" \
            -e "s/^backing_dev_uuid:.*/backing_dev_uuid:$bb_uuid/" \
            "$TESTDIR/bcache/bdev.txt" > "$TMP/bdev.txt"
        bc_attrs "$BCROOT/block/$bb_dev/bcache" "$TMP/bdev.txt"
        mkdir -p "$BCROOT/block/bcache$bb_n"
        cp "$TESTDIR/bcache/bcache0.stat" "$BCROOT/block/bcache$bb_n/stat"
        ln -s "../$bb_dev/bcache" "$BCROOT/block/bcache$bb_n/bcache"
        ln -s "../../bcache$bb_n" "$BCROOT/block/$bb_dev/bcache/dev"
        ln -s "../../../fs/bcache/$BCSET" "$BCROOT/block/$bb_dev/bcache/cache"
        ln -s "../../../block/$bb_dev/bcache" "$BCROOT/fs/bcache/$BCSET/bdev$bb_n"
        bb_n=$((bb_n + 1))
    done
    rm -f "$TMP/bdev.txt"
}

bc_run() {
    # shellcheck disable=SC2086  # TESTSH may be multi-word ("busybox sh")
    $TESTSH "$REPO/extensions/bcache/bcache.sh" "$@"
}
# bc_set <path below the sysfs root> <value>
bc_set() {
    printf '%s\n' "$2" > "$BCROOT/$1"
}
# bc_age <seconds> -- pretend the previous poll was <seconds> ago
bc_age() {
    awk -v t="$(( $(date +%s) - $1 ))" '$1 == "T" { $2 = t } { print }' \
        "$BCSTATE" > "$BCSTATE.new" && mv "$BCSTATE.new" "$BCSTATE"
}
# bc_status <output> -> the status message only
bc_status() {
    printf '%s\n' "$1" | awk '/^data / { exit } { print }'
}
# bc_allbdevs <attribute> <value> -- set it on all six backing devices
bc_allbdevs() {
    for bb_dev in sda sdb sdc sdd sde sdf; do
        bc_set "block/$bb_dev/bcache/$1" "$2"
    done
}

bc_build
out=$(bc_run)
rc=$?
if [ "$rc" -ne 0 ]; then
    echo "FAIL: bcache.sh exited with $rc"
    printf '%s\n' "$out"
    exit 1
fi
expect "$out" '^status testhost\.bcache green .*bcache: 1 cache set\(s\), 6 backing device\(s\), all OK$' \
    "a healthy host is green and summarized"
expect "$out" '^&green Cache set 06912c73-4920-4fe7-9cec-cc398e17c092  \(graphs: 06912c73\)$' \
    "the cache set is listed with its full UUID and graph id"
expect "$out" '15% in use \(normal writeback caching is reduced above 40% and stops above 70%\)' \
    "usage is 100 - cache_available_percent, cutoffs read from internal/"
expect "$out" '6 backing device\(s\) attached, on error: unregister, io_error_limit 8' \
    "attached devices counted from bdevN, the selected error action is shown"
expect "$out" '&green cache device nvme0n1p1, 409600 buckets, 2\.5T written' \
    "the cache device is named after its partition"
expect "$out" 'buckets: unused 0%, clean 85%, dirty 14%, metadata 0%' \
    "priority_stats are parsed from the multi-line attribute"
expect "$out" '^&green bcache0  sdf  17e640c6  writeback  dirty  dirty 9\.6G \(target 13\.3G\)  hits 91% total$' \
    "backing device line: bcacheN, sdX, UUID prefix, mode, state, dirty data and target"
expect "$(printf '%s\n' "$out" | grep '^&green bcache' | awk '{ print $2 }' | tr '\n' ' ')" \
    '^bcache0 bcache1 bcache2 bcache3 bcache4 bcache5 $' "backing devices are sorted by bcacheN"
expect "$out" 'First poll' "first poll explains why rates are missing"
expect "$out" '^17e640c6_dirty : 9\.60$' "data: dirty_data converted from 9.6G to GiB"
expect "$out" '^17e640c6_target : 13\.30$' "data: writeback target from writeback_rate_debug"
expect "$out" '^17e640c6_wbrate : 4\.0$' "data: writeback_rate converted from 4.0k to KiB/s"
expect "$out" '^06912c73_inuse : 15$' "data: cache set usage"
expect "$out" '^06912c73_cutwb : 40$' "data: cutoff_writeback"
expect "$out" '^06912c73_cutsync : 70$' "data: cutoff_writeback_sync"
expect "$out" '^06912c73_bkclean : 85$' "data: clean buckets from priority_stats"
expect "$out" '^06912c73_bkdirty : 14$' "data: dirty buckets from priority_stats"
expect_not "$out" '_hitpct|_rdbytes|_hits :' "no rates on the first poll"
expect_not "$out" '_btused' "no btree graph unless BCACHE_INTERNAL=yes"
expect_not "$(ncv_view "$(bc_status "$out")")" '.' \
    "the status message itself carries nothing the NCV parser would graph"
expect "$(cat "$BCSTATE" 2>/dev/null)" '^SEEN B 17e640c6-7733-4b73-af9c-b76e237d5f1f bcache0/sdf [0-9]+$' \
    "state file remembers the backing devices by UUID"
expect "$(cat "$BCSTATE" 2>/dev/null)" "^SEEN S $BCSET nvme0n1p1 [0-9]+\$" \
    "state file remembers the cache set by UUID"

# Second poll, 300 s later: sdf saw 900 hits and 100 misses, the cache
# set 3000 hits and 1000 misses; bcache0 read and wrote 3000 I/Os and
# 300 MiB each, the cache device wrote 300 MiB.
bc_age 300
bc_set block/sdf/bcache/stats_total/cache_hits 2571270
bc_set block/sdf/bcache/stats_total/cache_misses 233538
bc_set "fs/bcache/$BCSET/stats_total/cache_hits" 9013811
bc_set "fs/bcache/$BCSET/stats_total/cache_misses" 763378
bc_set block/bcache0/stat ' 2825680        0 134847212  6379674 15689081        0 679093872 50078422        0  8118051 56466778  3568585        0        0     8682        0        0'
bc_set block/nvme0n1/nvme0n1p1/stat '20324453   443014 1442335496 22360890 85122390 11473589 5478199420 199363241        0 20438125 229448205  1353785        0 5545103360  7724073        0        0'
out=$(bc_run)
expect "$out" '^17e640c6_hitpct : 90\.0$' "data: hit ratio of the poll from the stats_total differences"
expect "$out" '^06912c73_hitpct : 75\.0$' "data: hit ratio of the cache set"
expect "$out" '75\.0% since the previous poll' "the cache set's poll hit ratio is shown"
expect "$out" 'hits 91% total, 90\.0% last poll' "the device's poll hit ratio is shown"
expect_rate "$out" 06912c73_hits 10 "data: cache set hits per second"
expect_rate "$out" 06912c73_misses 3.33 "data: cache set misses per second"
expect "$out" '^06912c73_bphits : 0\.00$' "data: bypass hits per second"
expect_rate "$out" 17e640c6_rdops 10 "data: read I/Os per second from the bcacheN stat file"
expect_rate "$out" 17e640c6_wrops 10 "data: write I/Os per second"
expect_rate "$out" 17e640c6_rdbytes 1 "data: MiB/s read (stat sectors x 512)"
expect_rate "$out" 17e640c6_wrbytes 1 "data: MiB/s written"
expect_rate "$out" 06912c73_ssdwr 1 "data: MiB/s written to the cache device partition"
expect "$out" '^5f42606b_rdops : 0\.0$' "an idle device reports 0 I/Os"
expect_not "$out" '^5f42606b_hitpct' "no hit ratio without requests (a gap, not 0 %)"
expect_not "$out" 'First poll' "the first-poll note is gone"

# Hit ratio thresholds (cache set, 4000 requests in this poll)
bc_age 300
bc_set "fs/bcache/$BCSET/stats_total/cache_hits" 9016811
bc_set "fs/bcache/$BCSET/stats_total/cache_misses" 764378
out=$(BCACHE_HIT_YELLOW=80 bc_run)
expect "$out" '^status testhost\.bcache yellow .*cache set 06912c73 hit ratio 75\.0%' \
    "BCACHE_HIT_YELLOW colors a low hit ratio"
bc_age 300
bc_set "fs/bcache/$BCSET/stats_total/cache_hits" 9019811
bc_set "fs/bcache/$BCSET/stats_total/cache_misses" 765378
out=$(BCACHE_HIT_YELLOW=80 BCACHE_HIT_RED=76 bc_run)
expect "$out" '^status testhost\.bcache red ' "BCACHE_HIT_RED"
bc_age 300
bc_set "fs/bcache/$BCSET/stats_total/cache_hits" 9022811
bc_set "fs/bcache/$BCSET/stats_total/cache_misses" 766378
out=$(BCACHE_HIT_YELLOW=80 BCACHE_HIT_MINREQ=5000 bc_run)
expect "$out" '^status testhost\.bcache green ' "a poll with fewer than BCACHE_HIT_MINREQ requests is not judged"

# A counter that went backwards (reboot, clear_stats) skips the poll
bc_age 300
bc_set block/sdf/bcache/stats_total/cache_hits 100
out=$(bc_run)
expect_not "$out" '^17e640c6_hitpct' "a reset counter gives no hit ratio for that poll"
expect "$out" '^17e640c6_dirty : ' "... while the gauges are still reported"
bc_age 300
bc_set block/sdf/bcache/stats_total/cache_hits 190
bc_set block/sdf/bcache/stats_total/cache_misses 233548
out=$(bc_run)
expect "$out" '^17e640c6_hitpct : 90\.0$' "... and the next poll counts from the new value"

# Optional metrics
out=$(BCACHE_INTERNAL=yes bc_run)
expect "$out" '^06912c73_btused : 60$' "BCACHE_INTERNAL=yes: btree_used_percent"
expect "$out" '^06912c73_btroot : 2$' "BCACHE_INTERNAL=yes: root_usage_percent"
out=$(BCACHE_PRIO_STATS=no bc_run)
expect_not "$out" '_bk|buckets: unused' "BCACHE_PRIO_STATS=no skips priority_stats"

# Cache usage against the writeback cutoffs
bc_set "fs/bcache/$BCSET/cache_available_percent" 55
out=$(bc_run)
expect "$out" '^status testhost\.bcache yellow .*cache set 06912c73 45% in use' \
    "usage above cutoff_writeback is yellow"
expect "$out" 'above cutoff_writeback \(40%\): ordinary asynchronous writes normally use writethrough' "... and explained"
bc_set "fs/bcache/$BCSET/cache_available_percent" 25
out=$(bc_run)
expect "$out" '^status testhost\.bcache red .*writeback cutoff exceeded' \
    "usage above cutoff_writeback_sync is red"
out=$(BCACHE_CUTOFF_SYNC_COLOR=yellow bc_run)
expect "$out" '^status testhost\.bcache yellow ' "BCACHE_CUTOFF_SYNC_COLOR"
bc_allbdevs cache_mode 'writethrough [writearound] writeback none'
out=$(bc_run)
expect "$out" '^status testhost\.bcache green ' \
    "the cutoffs do not matter without a device in writeback mode"
expect "$out" '^&green bcache0  sdf  17e640c6  writearound  dirty' "the selected cache_mode is shown"
expect_not "$out" '_target|_wbrate' "no writeback graphs outside writeback mode"
out=$(BCACHE_MODE=writeback bc_run)
expect "$out" '^status testhost\.bcache yellow .*in writearound mode' \
    "a cache_mode other than BCACHE_MODE is yellow"
expect "$out" 'cache_mode is writearound, expected writeback \(BCACHE_MODE\)' "... and explained"
bc_allbdevs cache_mode 'writethrough [writeback] writearound none'
bc_set "fs/bcache/$BCSET/cache_available_percent" 85

# Errors and states
bc_set block/nvme0n1/nvme0n1p1/bcache/io_errors 3
out=$(bc_run)
expect "$out" '^status testhost\.bcache yellow .*cache device nvme0n1p1 I/O errors' \
    "io_errors on the cache device are yellow"
expect "$out" '3 I/O error\(s\) on the cache device' "... and counted"
bc_set block/nvme0n1/nvme0n1p1/bcache/io_errors 0
bc_set block/sda/bcache/io_errors 2
out=$(BCACHE_IOERR_COLOR=red bc_run)
expect "$out" '^status testhost\.bcache red .*bcache1 I/O errors' "io_errors on a backing device, BCACHE_IOERR_COLOR"
bc_set block/sda/bcache/io_errors 0
bc_set block/sdb/bcache/state inconsistent
out=$(bc_run)
expect "$out" '^status testhost\.bcache red .*bcache2 inconsistent' "an inconsistent backing device is red"
expect "$out" 'probably corrupted' "... and explained"
bc_set block/sdb/bcache/state dirty
bc_set block/sdc/bcache/writeback_running 0
out=$(bc_run)
expect "$out" '^status testhost\.bcache yellow .*bcache3 writeback stopped' \
    "writeback_running=0 in writeback mode is yellow"
bc_set block/sdc/bcache/writeback_running 1
bc_set "fs/bcache/$BCSET/internal/io_disable" 1
out=$(bc_run)
expect "$out" '^status testhost\.bcache red .*cache set 06912c73 disabled' "a disabled cache set is red"
bc_set "fs/bcache/$BCSET/internal/io_disable" 0
out=$(bc_run)
expect "$out" '^status testhost\.bcache green ' "green again"

# A backing device that is not attached at all
rm -f "$BCROOT/block/sdd/bcache/cache" "$BCROOT/fs/bcache/$BCSET/bdev4"
bc_set block/sdd/bcache/state 'no cache'
out=$(bc_run)
expect "$out" '^status testhost\.bcache yellow .*bcache4 not cached' "state \"no cache\" is yellow"
expect "$out" '^Backing devices without a cache set:$' "unattached devices get a section of their own"
out=$(BCACHE_NOCACHE_COLOR=green bc_run)
expect "$out" '^status testhost\.bcache green ' "BCACHE_NOCACHE_COLOR=green"

# Cache device failed at boot: the cache set does not exist, the
# backing devices are registered but not started - no bcacheN, no cache
# link. The cache set was seen at the previous poll.
bc_build
bc_run > /dev/null
rm -rf "${BCROOT:?}/fs/bcache/$BCSET" "$BCROOT"/block/bcache[0-9]
for bb_dev in sda sdb sdc sdd sde sdf; do
    rm -f "$BCROOT/block/$bb_dev/bcache/cache" "$BCROOT/block/$bb_dev/bcache/dev"
done
bc_allbdevs running 0
out=$(bc_run)
expect "$out" '^status testhost\.bcache red .*bcache: cache set 06912c73 \(nvme0n1p1\) vanished \(\+12 more\)$' \
    "backing devices without their cache device are red, the summary names the cache set first"
expect "$out" "^&red cache set $BCSET \\(last seen as nvme0n1p1\\) has vanished\$" \
    "the vanished cache set is reported with its cache device"
expect "$out" 'state "dirty" but not attached to any cache set - the cache device is missing and holds dirty data of this device' \
    "a dirty backing device without its cache set is explained"
expect "$out" 'not running: no /dev/bcacheN exists for it' "a backing device that is not running is explained"
expect "$out" '^&red \(no bcache device\)  sdf  17e640c6  writeback  dirty' \
    "a device without bcacheN is still listed under its UUID"
expect_not "$out" '_rdops' "no throughput without a bcacheN"

# A backing device vanishing at runtime (stopped by the kernel), then
# acknowledged with BCACHE_FORGET
bc_build
bc_run > /dev/null
rm -rf "${BCROOT:?}/block/sdc" "$BCROOT/block/bcache3" "$BCROOT/fs/bcache/$BCSET/bdev3"
out=$(bc_run)
expect "$out" '^status testhost\.bcache red .*bcache3/sdc \(c0afb1ca\) vanished' \
    "a backing device seen before that has vanished is red"
expect "$out" '^&red backing device c0afb1ca-6149-4db2-89bb-bed49d7b999e \(last seen as bcache3/sdc\) has vanished$' \
    "... with its full UUID and last name"
out=$(bc_run)
expect "$out" '^status testhost\.bcache red ' "the vanished device stays red at the next poll"
out=$(BCACHE_VANISHED_COLOR=yellow bc_run)
expect "$out" '^status testhost\.bcache yellow ' "BCACHE_VANISHED_COLOR"
out=$(BCACHE_FORGET="c0afb1ca" bc_run)
expect "$out" '^status testhost\.bcache green ' "BCACHE_FORGET acknowledges the device"
expect "$out" '^&clear backing device c0afb1ca-.* - forgotten \(BCACHE_FORGET\)$' "... and says so once"
out=$(bc_run)
expect "$out" '^status testhost\.bcache green ' "a forgotten device is dropped from the state file"
expect_not "$out" 'c0afb1ca' "... and not mentioned any more"
out=$(BCACHE_MIN_BDEVS=6 bc_run)
expect "$out" '^status testhost\.bcache red .*5 of 6 backing devices' "BCACHE_MIN_BDEVS"

# The state file location
bc_build
BCSTATEDIR="$TMP/bcstatedir"
mkdir -p "$BCSTATEDIR"
BCACHE_STATEDIR="$BCSTATEDIR" bc_run > /dev/null
if [ -f "$BCSTATEDIR/bcache.testhost.state" ] && [ ! -f "$BCSTATE" ]; then
    echo "ok:   BCACHE_STATEDIR moves the state file"
else
    echo "FAIL: BCACHE_STATEDIR moves the state file"
    FAIL=1
fi
rm -rf "$BCSTATEDIR"
out=$(BCACHE_STATEDIR="$TMP/no/such/dir" bc_run)
expect "$out" '^status testhost\.bcache yellow .*cannot write the state file' "an unwritable state directory is yellow and explains why in the summary"
expect "$out" 'cannot write the state file' "... and explained"

# Kernels without backing_dev_uuid: the device name instead, not tracked
bc_build
rm -f "$BCROOT/block/sdf/bcache/backing_dev_uuid"
out=$(bc_run)
expect "$out" '^dev_sdf_dirty : 9\.60$' "without backing_dev_uuid the device name names the RRD"
expect_not "$(cat "$BCSTATE" 2>/dev/null)" 'dev-sdf' "... and the device is not tracked for vanishing"

# Reboot with persistent state: counters may already exceed the old values;
# the boot identity, rather than only decreasing counters, starts a new poll.
bc_build
bc_run > /dev/null
awk '$1 == "BOOT" { $2 = "previous-boot" } { print }' "$BCSTATE" > "$BCSTATE.new"
mv "$BCSTATE.new" "$BCSTATE"
bc_age 300
bc_set block/sdf/bcache/stats_total/cache_hits 2571270
out=$(bc_run)
if [ -r /proc/sys/kernel/random/boot_id ]; then
    expect_not "$out" '_hitpct|_rdops|_ssdrd' "a new boot never mixes cumulative counters with persistent state"
fi
expect "$out" '^17e640c6_dirty : 9\.60$' "reboot still reports gauges"
if [ -r /proc/sys/kernel/random/boot_id ]; then
    expect "$out" 'First poll since a reboot' "the status page explains the missing rates after a reboot"
fi
expect "$(cat "$BCSTATE")" '^SEEN B 17e640c6-' "reboot preserves vanished-device memory"
bc_age 300
bc_set block/sdf/bcache/stats_total/cache_hits 2571360
bc_set block/sdf/bcache/stats_total/cache_misses 233448
out=$(bc_run)
expect "$out" '^17e640c6_hitpct : 90\.0$' "rates resume after the first poll of a new boot"

# Missing/malformed required attributes must never silently report healthy.
bc_build
rm -f "$BCROOT/block/sdf/bcache/state"
out=$(bc_run)
expect "$out" '^status testhost\.bcache yellow .*health attributes unavailable' "a device with no state attribute is still discovered"
bc_set block/sdf/bcache/state dirty
rm -f "$BCROOT/block/sdf/bcache/running"
out=$(bc_run)
expect "$out" '^status testhost\.bcache yellow .*health attributes unavailable' "missing running attribute warns"
bc_set block/sdf/bcache/running 1
bc_set block/sdf/bcache/state unknown
out=$(bc_run)
expect "$out" '^status testhost\.bcache yellow ' "an unknown device state warns"
bc_set block/sdf/bcache/state dirty
rm -f "$BCROOT/fs/bcache/$BCSET/cache_available_percent"
out=$(bc_run)
expect "$out" '^status testhost\.bcache yellow .*usage unavailable' "a set with no usage attribute is still discovered"
bc_set "fs/bcache/$BCSET/cache_available_percent" 101
out=$(bc_run)
expect "$out" '^status testhost\.bcache yellow .*usage unavailable' "invalid cache usage warns"
expect_not "$out" '^06912c73_inuse :' "invalid cache usage does not feed an RRD"

# Different full UUIDs sharing a short graph id must not overwrite counters
# or send duplicate NCV values; health checks still cover both devices.
bc_build
bc_set block/sda/bcache/backing_dev_uuid 17e640c6-1111-2222-3333-444444444444
bc_set block/sda/bcache/state inconsistent
out=$(bc_run)
expect "$out" '^status testhost\.bcache red ' "a graph id collision never suppresses health checks"
expect "$out" 'graph id 17e640c6 is shared by different devices' "short UUID collisions are explained"
expect_not "$out" '^17e640c6_.* :' "ambiguous backing device metrics are omitted"
expect_not "$(cat "$BCSTATE")" '^K 17e640c6_' "ambiguous counters do not contaminate history"
expect "$out" '^56f0b7f4_dirty :' "unrelated device metrics survive a graph id collision"
bc_build
bc_set block/sdf/bcache/backing_dev_uuid 06912c73-1111-2222-3333-444444444444
out=$(bc_run)
expect "$out" '^status testhost\.bcache yellow ' "set/backing graph id collisions also warn"
expect_not "$out" '^06912c73_.* :' "all ambiguous set/backing/cache metrics are omitted"

# Losing the sysfs mount must still evaluate remembered devices and minima.
bc_build
bc_run > /dev/null
out=$(BCACHE_SYSFS="$TMP/nosys" bc_run)
expect "$out" '^status testhost\.bcache red .*vanished' "missing sysfs does not clear remembered device alarms"
expect "$(cat "$BCSTATE")" '^SEEN B 17e640c6-' "missing sysfs retains remembered devices"
rm -f "$BCSTATE"
out=$(BCACHE_SYSFS="$TMP/nosys" BCACHE_MIN_BDEVS=1 bc_run)
expect "$out" '^status testhost\.bcache red .*0 of 1 backing devices' "minimum backing devices is enforced without sysfs"

# The saved state is private and publishing failures reach the caller.
bc_build
bc_run > /dev/null
expect "$(find "$BCSTATE" -type f -perm 0600 -print)" '.' "state files are private"
out=$(XYMON=false XYMSRV=127.0.0.1 bc_run)
rc=$?
expect "$rc" '^1$' "a failed status send returns failure"
expect_not "$out" '.' "a failed send does not fall back to stdout"
out=$(XYMON=false XYMSRV=127.0.0.1 bc_run --help)
expect "$out" '^Usage: bcache.sh' "help works without publishing a status"

# An evaluator that prints a plausible result and then fails must not
# publish green, write partial metrics or overwrite device memory.
bc_build
bc_run > /dev/null
cp "$BCSTATE" "$TMP/bcache.previous"
mkdir -p "$TMP/bcache-bin"
cat > "$TMP/bcache-bin/awk" <<'EOF'
#!/bin/sh
# Simulate a failed evaluator after partial stdout output.
cat > /dev/null
printf 'green partial evaluation\n'
exit 1
EOF
chmod +x "$TMP/bcache-bin/awk"
out=$(PATH="$TMP/bcache-bin:$PATH" bc_run)
expect "$out" '^status testhost\.bcache yellow .*evaluation failed' "failed evaluation discards even a plausible partial result"
expect_not "$out" '^data ' "failed evaluation never publishes partial graph data"
if cmp -s "$BCSTATE" "$TMP/bcache.previous"; then
    echo 'ok:   failed evaluation preserves the previous state'
else
    echo 'FAIL: failed evaluation preserves the previous state'
    FAIL=1
fi
rm -rf "$TMP/bcache-bin" "$TMP/bcache.previous"

# Not applicable
rm -rf "$BCROOT" "$BCSTATE"
mkdir -p "$BCROOT/block/sda"
out=$(bc_run)
expect "$out" '^status testhost\.bcache clear .*not applicable' "a host without bcache reports clear"
expect "$out" 'No bcache device on this host' "... and says why"
out=$(BCACHE_MIN_BDEVS=1 bc_run)
expect "$out" '^status testhost\.bcache red .*0 of 1 backing devices' \
    "BCACHE_MIN_BDEVS still alarms when no bcache device is left"
out=$(BCACHE_SYSFS="$TMP/nosys" bc_run)
expect "$out" '^status testhost\.bcache clear ' "no sysfs at all reports clear"
expect "$out" 'bcache is a Linux kernel feature' "... and says why"
bc_build
out=$(BCACHE_COLUMN="bc" bc_run)
expect "$out" '^status testhost\.bc ' "column name is overridable via BCACHE_COLUMN"

rm -rf "$BCROOT" "$BCSTATE"
unset BCACHE_SYSFS

# ----------------------------------------------------------------------
echo "--- btrfs ---"
# Fixtures recorded on two real hosts (values and file layout as found
# in /sys/fs/btrfs, /proc/mounts, /proc/diskstats and btrfs-progs
# output):
#   sysfs, mounts, diskstats, cmd/   Ubuntu 22.04 workstation, kernel 6.8,
#       btrfs-progs 5.16.2: "/" (+ /home) on two NVMe partitions in RAID1
#       with no unallocated space left, /media/raid on six bcache devices
#       in RAID1 with 2 historic read errors on devid 6
#   diskstats-later                  the same host 881 s later
#   sysfs-turris, mounts-turris, diskstats-turris, cmd-turris/
#       Turris Omnia, TurrisOS 9.1.3, kernel 6.6, btrfs-progs 6.11:
#       "/" on eMMC (single), /srv + /srv/docker on SATA (metadata DUP)
# The sysfs tree is copied, so single attributes can be changed.
BT="$TESTDIR/btrfs"
BSYS="$TMP/btrfs-sys"
BSTATE="$TMP/btrfs.testhost.state"
BSCRUB="$TMP/btrfs-scrub"
RAIDU=2221fe30-7ed7-4cee-9109-ed341b266b30
ROOTU=38065fdd-24e0-449b-9f6a-b778cba05bc3
unset BTRFS_ENABLE BTRFS_COLUMN BTRFS_NAMES BTRFS_EXCLUDE BTRFS_RO_OK \
    BTRFS_UNALLOC_WARN BTRFS_UNALLOC_CRIT BTRFS_META_WARN BTRFS_META_CRIT \
    BTRFS_ERR_COLOR BTRFS_ERR_NEW_COLOR BTRFS_ERR_HOLD BTRFS_SCRUB_MAXAGE \
    BTRFS_SCRUB_COLOR BTRFS_SUDO BTRFS_SUDOCMD FAKEBTRFS_USER 2>/dev/null || true
export BTRFS_CFG="$TMP/btrfs-none.cfg"
export BTRFS_SYSFS="$BSYS" BTRFS_MOUNTS="$BT/mounts" BTRFS_DISKSTATS="$BT/diskstats"
export BTRFS_CMD="$BT/fakebtrfs" FAKEBTRFS_DIR="$BT/cmd" BTRFS_SCRUBDIR="$BSCRUB"
export BTRFS_UID=1000 FAKEBTRFS_USER=yes
rm -rf "${BSYS:?}" "${BSCRUB:?}" "${BSTATE:?}"
cp -r "$BT/sysfs" "$BSYS"
mkdir -p "$BSCRUB"
# The scrub status file of /media/raid, last written when its scrub
# ended on 2026-07-23 (as on the real host); "/" was never scrubbed.
touch -t 202607232226 "$BSCRUB/scrub.status.$RAIDU"

btrfs_run() {
    # shellcheck disable=SC2086  # TESTSH may be multi-word ("busybox sh")
    $TESTSH "$REPO/extensions/btrfs/btrfs.sh"
}
# btrfs_status <output> -> the status message without the data message
btrfs_status() {
    printf '%s\n' "$1" | awk '/^data / { exit } { print }'
}
# btrfs_age <seconds> -- pretend the previous poll was <seconds> ago
btrfs_age() {
    awk -v t="$(( $(date +%s) - $1 ))" '$1 == "P" { $3 = t } { print }' \
        "$BSTATE" > "$BSTATE.new" && mv "$BSTATE.new" "$BSTATE"
}
# btrfs_errage <seconds> -- pretend the last error increase was <seconds> ago
btrfs_errage() {
    awk -v t="$(( $(date +%s) - $1 ))" '$1 == "E" && $5 > 0 { $5 = t } { print }' \
        "$BSTATE" > "$BSTATE.new" && mv "$BSTATE.new" "$BSTATE"
}
# btrfs_errs <uuid> <devid> <read_errs> -- set a read error counter
btrfs_errs() {
    printf 'write_errs 0\nread_errs %s\nflush_errs 0\ncorruption_errs 0\ngeneration_errs 0\n' \
        "$3" > "$BSYS/$1/devinfo/$2/error_stats"
}

# --- first poll, as user xymon (no root, no sudo) ---------------------
out=$(btrfs_run)
rc=$?
if [ "$rc" -ne 0 ]; then
    echo "FAIL: btrfs.sh exited with $rc"
    printf '%s\n' "$out"
    exit 1
fi
expect "$out" '^status testhost\.btrfs yellow ' \
    "first poll: yellow (no unallocated space, old scrub, errors on record)"
expect "$out" ' - btrfs: media_raid: device errors on devid 6, last scrub [0-9]+ days ago; root: unallocated 0\.0 %, metadata 84\.9 % full, never scrubbed$' \
    "summary names every issue per filesystem"
expect "$out" '^&yellow root  / /home  \(38065fdd-24e0-449b-9f6a-b778cba05bc3\)$' \
    "a filesystem mounted twice is reported once, named after its shortest mount point"
expect "$out" '^&yellow media_raid  /media/raid  \(2221fe30' "mount point /media/raid becomes media_raid"
expect "$out" 'Devices: 6 \(bcache0 bcache1 bcache2 bcache3 bcache4 bcache5\)   Profiles: data RAID1, metadata RAID1, system RAID1' \
    "member devices and RAID profiles are listed"
expect "$out" '^&yellow devid 6: read 2 \(counters since creation' "historic device errors are yellow"
expect "$out" 'Device errors: none on devid 1 2 3 4 7$' "devices without errors are summarized"
expect "$out" 'Size: 1\.81 TiB, allocated 1\.81 TiB, unallocated 2\.00 MiB \(0\.0 %\)   \[device size from btrfs filesystem usage\]' \
    "unallocated space: device size from btrfs-progs minus allocated chunks"
expect "$out" '^&yellow Unallocated space below 5 %' "no unallocated space is yellow"
expect "$out" '^&yellow Metadata: 8\.02 GiB used \+ 512\.00 MiB global reserve of 10\.03 GiB allocated \(84\.9 %\) - NO room for a new metadata chunk \(needs 2\.00 GiB unallocated\)  \[yellow &gt;= 75 %\]$' \
    "metadata incl. global reserve is checked when no new RAID1 chunk fits"
expect "$out" '^   Metadata: 6\.87 GiB used \+ 512\.00 MiB global reserve of 8\.00 GiB allocated \(92\.1 %\) - can grow into unallocated space$' \
    "full metadata chunks are fine while a new chunk fits"
expect "$out" 'btrfs balance start -dusage=10 /" \(then 25, 50\)' "the balance hint names the mount point"
expect "$out" '^&yellow Scrub: last activity [0-9]+ day\(s\) ago \(modification time of .*/scrub\.status\.&lt;uuid&gt;\), result unknown  \[yellow &gt; 35 days\]$' \
    "without root the scrub age comes from the status file"
expect "$out" '^&yellow Scrub: no record \(no status file in .*\), result unknown  \[yellow: never scrubbed\]$' \
    "no status file means never scrubbed"
expect "$out" 'scrub result not read \(needs root rights' "the footer says why the scrub result is missing"
expect "$out" 'I/O and commit rates: shown from the next poll on' "first poll: no rates yet"
expect "$out" '^root_unalloc : 2097152$' "data: unallocated bytes"
expect "$out" '^root_metapct : 84\.94$' "data: metadata usage incl. global reserve"
expect "$out" '^root_datapct : 74\.30$' "data: data chunk usage"
expect "$out" '^media_raid_free : 719655632896$' "data: free space estimate matches btrfs filesystem usage"
expect "$out" '^media_raid_errors : 2$' "data: sum of the device error counters"
expect_not "$out" '_bps : |_commits : ' "data: no rates on the first poll"
expect_not "$(ncv_view "$(btrfs_status "$out")")" '.' \
    "the status message itself carries nothing the NCV parser would graph"
expect "$(cat "$BSTATE")" "^P $ROOTU [0-9]+ 2126450 157830484 95489066 4355518736 76966 4076154\$" \
    "state: summed I/O counters and commit counters"
expect "$(cat "$BSTATE")" "^E $RAIDU 6 2 0\$" "state: error counter per devid"

# --- second poll: the real sample 881 s later, one more read error ----
btrfs_age 881
printf 'commits 43430\nlast_commit_ms 115\nmax_commit_ms 9286\ntotal_commit_ms 6686134\n' \
    > "$BSYS/$RAIDU/commit_stats"
printf 'commits 76995\nlast_commit_ms 71\nmax_commit_ms 4663\ntotal_commit_ms 4078232\n' \
    > "$BSYS/$ROOTU/commit_stats"
btrfs_errs "$RAIDU" 6 3
out=$(BTRFS_DISKSTATS="$BT/diskstats-later" btrfs_run)
expect "$out" '^status testhost\.btrfs red ' "a growing error counter turns the column red"
expect "$out" '^&red devid 6: read 3 - grew by 1 since the previous poll$' "... and says by how much"
expect "$out" 'device errors on devid 6 growing' "... in the summary too"
expect_rate "$out" root_write_bps 1150809 "write throughput summed over the member devices"
expect_rate "$out" media_raid_write_iops 73.90 "write IOPS on the RAID"
expect_rate "$out" root_busy 59.09 "utilisation of the busiest member device"
expect "$out" 'busiest device nvme2n1p3 [0-9.]+ %' "the busiest device is named"
expect_rate "$out" media_raid_commits 1.703 "commits per minute"
expect "$out" '^media_raid_commitms : 147\.7$' "average commit duration in the interval"
expect "$out" '^root_commitms : 71\.7$' "average commit duration, second filesystem"
expect "$out" ' ms on average since the previous poll; last 71 ms, longest 4663 ms since mount' \
    "commit statistics in the status"

# --- error hold ---------------------------------------------------------
out=$(btrfs_run)
expect "$out" '^&red devid 6: read 3 - grew [0-9]+ min ago$' "the red color is held after the increase"
btrfs_errage 1900
out=$(btrfs_run)
expect "$out" '^&yellow devid 6: read 3 \(counters since creation' \
    "... and falls back to yellow after BTRFS_ERR_HOLD"
btrfs_errs "$RAIDU" 6 0
out=$(btrfs_run)
expect "$out" 'Device errors: none on devid 1 2 3 4 6 7$' \
    "a reset counter (btrfs device stats -z) is green again"
btrfs_errs "$RAIDU" 6 2
out=$(BTRFS_ERR_HOLD=0 BTRFS_ERR_NEW_COLOR=yellow btrfs_run)
expect "$out" '^&yellow devid 6: read 2 - grew by 2' "BTRFS_ERR_NEW_COLOR"
btrfs_errage 5
out=$(BTRFS_ERR_HOLD=0 btrfs_run)
expect "$out" '^&yellow devid 6: read 2 \(counters' \
    "BTRFS_ERR_HOLD=0 colors only the poll that saw the increase"
btrfs_errage 1900
out=$(BTRFS_ERR_COLOR=green btrfs_run)
expect "$out" '^&green devid 6: read 2' "BTRFS_ERR_COLOR=green only lists the errors"
expect_not "$out" 'device errors on devid' "... and keeps them out of the summary"

# --- scrub result with root rights --------------------------------------
out=$(FAKEBTRFS_USER="" BTRFS_SUDO=yes BTRFS_SUDOCMD=env btrfs_run)
expect "$out" '^&yellow Scrub: last started [0-9]+ day\(s\) ago \(Jul 23 2026 16:05:59\), finished after 6:20:53, no errors  \[yellow &gt; 35 days\]$' \
    "via sudo: start, status, duration and result of the last scrub"
expect "$out" '^&yellow Scrub: never run \(btrfs scrub status: no stats available\)  \[yellow: never scrubbed\]$' \
    "via sudo: no stats available means never scrubbed"
expect "$out" 'scrub result read via sudo' "the footer names the way the scrub result was read"
printf '#!/bin/sh\necho "sudo: a password is required" >&2\nexit 1\n' > "$TMP/fakesudo"
chmod 0755 "$TMP/fakesudo"
out=$(BTRFS_SUDO=yes BTRFS_SUDOCMD="$TMP/fakesudo" btrfs_run)
expect "$out" 'modification time of .*\(btrfs scrub status via sudo failed: sudo: a password is required\)' \
    "a failing sudo falls back to the status file and says why"
mkdir -p "$TMP/btrfs-cmd"
cp "$BT/cmd/"* "$TMP/btrfs-cmd/"
sed -e 's/uncorrectable_errors: 0/uncorrectable_errors: 3/' -e 's/csum_errors: 0/csum_errors: 5/' \
    -e 's/corrected_errors: 0/corrected_errors: 2/' "$BT/cmd/scrub._media_raid" \
    > "$TMP/btrfs-cmd/scrub._media_raid"
out=$(FAKEBTRFS_DIR="$TMP/btrfs-cmd" FAKEBTRFS_USER="" BTRFS_UID=0 btrfs_run)
expect "$out" '^&red Scrub: last started .*, 3 UNCORRECTABLE error\(s\)' "uncorrectable scrub errors are red"
expect "$out" 'scrub found uncorrectable errors' "... and named in the summary"
expect "$out" 'scrub result read as root' "as root the scrub result is read directly"
sed -e 's/csum_errors: 0/csum_errors: 5/' -e 's/corrected_errors: 0/corrected_errors: 5/' \
    -e 's/^Status: .*/Status:           aborted/' "$BT/cmd/scrub._media_raid" \
    > "$TMP/btrfs-cmd/scrub._media_raid"
out=$(FAKEBTRFS_DIR="$TMP/btrfs-cmd" FAKEBTRFS_USER="" BTRFS_UID=0 btrfs_run)
expect "$out" '^&yellow Scrub: last started .*, aborted after 6:20:53, 5 error\(s\), 5 corrected - did not finish' \
    "corrected scrub errors and an aborted scrub are yellow"
touch "$BSCRUB/scrub.status.$RAIDU" "$BSCRUB/scrub.status.$ROOTU"
out=$(btrfs_run)
expect "$out" '^   Scrub: last activity 0 day\(s\) ago' "a recent scrub is green"
out=$(BTRFS_SCRUB_MAXAGE=0 BTRFS_SCRUBDIR="$TMP/nowhere" btrfs_run)
expect "$out" '^   Scrub: no record' "BTRFS_SCRUB_MAXAGE=0 switches the age check off"
touch -t 202607232226 "$BSCRUB/scrub.status.$RAIDU"
rm -f "${BSCRUB:?}/scrub.status.$ROOTU"

# --- thresholds -------------------------------------------------------------
out=$(BTRFS_META_CRIT=80 btrfs_run)
expect "$out" '^&red Metadata: .*\[red &gt;= 80 %\]$' "BTRFS_META_CRIT"
out=$(BTRFS_UNALLOC_WARN="" BTRFS_META_WARN="" btrfs_run)
expect_not "$out" 'Unallocated space below|\[yellow &gt;= ' "empty thresholds switch the space checks off"
out=$(BTRFS_UNALLOC_CRIT=1 btrfs_run)
expect "$out" '^&red Unallocated space below 1 %' "BTRFS_UNALLOC_CRIT"

# --- device and mount state -------------------------------------------------
echo 1 > "$BSYS/$RAIDU/devinfo/3/missing"
sed 's|/media/raid btrfs rw,|/media/raid btrfs rw,degraded,|' "$BT/mounts" > "$TMP/btrfs-mounts"
out=$(BTRFS_MOUNTS="$TMP/btrfs-mounts" btrfs_run)
expect "$out" '^status testhost\.btrfs red ' "a missing device turns the column red"
expect "$out" '^&red devid 3: device missing$' "... naming the devid"
expect "$out" '^&red Mounted degraded' "a degraded mount is red"
echo 0 > "$BSYS/$RAIDU/devinfo/3/missing"
echo 0 > "$BSYS/$RAIDU/devinfo/4/writeable"
out=$(btrfs_run)
expect "$out" '^&red devid 4: device not writeable$' "a device that is not writeable is red"
echo 1 > "$BSYS/$RAIDU/devinfo/4/writeable"
sed 's|/media/raid btrfs rw,|/media/raid btrfs ro,|' "$BT/mounts" > "$TMP/btrfs-mounts"
out=$(BTRFS_MOUNTS="$TMP/btrfs-mounts" btrfs_run)
expect "$out" '^&red Read-only: every mount of this filesystem is read-only' "a read-only filesystem is red"
out=$(BTRFS_MOUNTS="$TMP/btrfs-mounts" BTRFS_RO_OK="media_*" btrfs_run)
expect "$out" 'Mounted read-only \(allowed by BTRFS_RO_OK\)' \
    "BTRFS_RO_OK accepts an intentionally read-only filesystem"
sed 's|^/dev/nvme1n1p3 / btrfs rw,|/dev/nvme1n1p3 / btrfs ro,|' "$BT/mounts" > "$TMP/btrfs-mounts"
out=$(BTRFS_MOUNTS="$TMP/btrfs-mounts" btrfs_run)
expect_not "$out" 'Read-only:' "one read-only mount of several is no read-only filesystem"
echo balance > "$BSYS/$RAIDU/exclusive_operation"
mkdir -p "$BSYS/$RAIDU/allocation/data/single"
out=$(btrfs_run)
expect "$out" 'Running exclusive operation: balance' "a running balance is shown"
expect_not "$out" 'Multiple data profiles' "two profiles during a balance are expected"
echo none > "$BSYS/$RAIDU/exclusive_operation"
out=$(btrfs_run)
expect "$out" '^&yellow Multiple data profiles \(RAID1\+SINGLE\)' "two profiles without a balance are yellow"
rmdir "${BSYS:?}/$RAIDU/allocation/data/single"

# --- names and selection ----------------------------------------------------
out=$(BTRFS_NAMES="$RAIDU=Raid-6x $ROOTU=system" btrfs_run)
expect "$out" '^raid_6x_unalloc : ' "BTRFS_NAMES renames a filesystem (sanitized)"
expect "$out" '^&yellow system  / /home' "... in the status as well"
out=$(BTRFS_EXCLUDE="media_raid" btrfs_run)
expect_not "$out" '^media_raid|&[a-z]+ media_raid' "BTRFS_EXCLUDE skips a filesystem"
expect "$out" 'excluded media_raid \(2221fe30' "... and lists it as excluded"
out=$(BTRFS_EXCLUDE="$RAIDU $ROOTU" btrfs_run)
expect "$out" '^status testhost\.btrfs clear ' "excluding everything reports clear"
out=$(BTRFS_COLUMN=fs btrfs_run)
expect "$out" '^status testhost\.fs ' "column name is overridable via BTRFS_COLUMN"

# Help never needs a valid sysfs/config path or a writable temporary directory.
out=$(BTRFS_CFG="${TMP}/nonexistent" XYMONTMP="${TMP}/nonexistent" \
    sh "${REPO}/extensions/btrfs/btrfs.sh" --help)
expect "${out}" '^Usage: btrfs.sh' "btrfs help works before collecting data"
expect "${out}" 'BTRFS_ERR_HOLD' "btrfs help documents the configuration interface"

# --- review regressions: resets, glob patterns and invalid samples -----------
# A new write error must be red even if a reset read counter lowers the sum.
btrfs_errs "${RAIDU}" 6 10
out=$(btrfs_run)
printf 'write_errs 1\nread_errs 0\nflush_errs 0\ncorruption_errs 0\ngeneration_errs 0\n' \
    > "${BSYS}/${RAIDU}/devinfo/6/error_stats"
out=$(btrfs_run)
expect "${out}" '^&red devid 6: write 1 - grew by 1 since the previous poll$' \
    "a counter increase is detected even while another counter resets"
btrfs_errs "${RAIDU}" 6 2
out=$(btrfs_run)
btrfs_errage 1900

# A wildcard must not expand to repository files in the caller's cwd.
out=$(BTRFS_EXCLUDE='*' btrfs_run)
expect "${out}" '^status testhost\.btrfs clear ' "a wildcard excludes all filesystems in any cwd"

# A deliberately read-only block device is expected for an allowed ro mount.
echo 0 > "${BSYS}/${RAIDU}/devinfo/4/writeable"
sed 's|/media/raid btrfs rw,|/media/raid btrfs ro,|' "${BT}/mounts" > "${TMP}/btrfs-mounts"
out=$(BTRFS_MOUNTS="${TMP}/btrfs-mounts" BTRFS_RO_OK='media_*' btrfs_run)
expect_not "${out}" 'device not writeable|Read-only:' "allowed read-only devices do not raise a state alarm"
echo 1 > "${BSYS}/${RAIDU}/devinfo/4/writeable"

# Unknown allocation is neither zero use nor a division by zero.
mv "${BSYS}/${ROOTU}/allocation/data/disk_total" "${TMP}/btrfs-disk-total"
out=$(btrfs_run)
expect "${out}" 'Space: not available' "missing allocation attributes report unavailable space"
expect_not "${out}" '^root_(free|unalloc|datapct|metapct) : ' "unknown space is not sent as zero-valued metrics"
mv "${TMP}/btrfs-disk-total" "${BSYS}/${ROOTU}/allocation/data/disk_total"

# Replacing a device with a larger counter must skip the first rate sample.
out=$(btrfs_run)
btrfs_age 300
mv "${BSYS}/${ROOTU}/devices/nvme2n1p3" "${BSYS}/${ROOTU}/devices/replacement"
awk '$3 == "nvme2n1p3" { $3 = "replacement"; $4 += 1000; $6 += 1000; $8 += 1000; $10 += 1000; $13 += 1000 } { print }' \
    "${BT}/diskstats" > "${TMP}/btrfs-diskstats"
out=$(BTRFS_DISKSTATS="${TMP}/btrfs-diskstats" btrfs_run)
expect_not "${out}" '^root_(read_bps|write_bps|read_iops|write_iops|busy) : ' \
    "a changed device set does not produce bogus throughput or utilisation"
mv "${BSYS}/${ROOTU}/devices/replacement" "${BSYS}/${ROOTU}/devices/nvme2n1p3"

# Per-device resets can be hidden by aggregate growth on another device.
out=$(btrfs_run)
btrfs_age 300
awk '$3 == "nvme1n1p3" { $4 = 0; $6 = 0; $8 = 0; $10 = 0 }
     $3 == "nvme2n1p3" { $4 += 10000000; $6 += 1000000000; $8 += 1000000000; $10 += 10000000000 }
     { print }' "${BT}/diskstats" > "${TMP}/btrfs-diskstats"
out=$(BTRFS_DISKSTATS="${TMP}/btrfs-diskstats" btrfs_run)
expect_not "${out}" '^root_(read_bps|write_bps|read_iops|write_iops|busy) : ' \
    "a member counter reset is detected even if summed counters grow"

# Names must remain distinct after Xymon's 200-character split-NCV cutoff.
longname=$(awk 'BEGIN { for (i = 0; i < 230; i++) printf "x" }')
out=$(BTRFS_NAMES="${RAIDU}=${longname}a ${ROOTU}=${longname}b" btrfs_run)
metriccount=$(printf '%s\n' "${out}" | awk '/_unalloc : / { seen[$1] = 1 } END { for (n in seen) c++; print c + 0 }')
expect "${metriccount}" '^2$' "long filesystem names retain separate metrics"
longmetrics=$(printf '%s\n' "${out}" | awk '/^[a-z0-9_]+ : / && length($1) > 200 { print }')
expect_not "${longmetrics}" '.' "all metric names fit split-NCV's 200-character limit"

# Equal labels use UUID suffixes for both filesystems, even with an exclusion.
out=$(BTRFS_NAMES="${RAIDU}=same ${ROOTU}=same" btrfs_run)
rootname="same_$(printf '%s' "${ROOTU}" | tr '-' '_')"
expect "${out}" "^${rootname}_unalloc : " "duplicate labels use an unambiguous UUID suffix"
out=$(BTRFS_NAMES="${RAIDU}=same ${ROOTU}=same" BTRFS_EXCLUDE="${RAIDU}" btrfs_run)
expect "${out}" "^${rootname}_unalloc : " "excluding another filesystem does not rename the graph"

# Mount escapes stay one record, while command arguments use the actual path.
sed 's|/media/raid |/media/raid\\011tab\\012line\\040space |' "${BT}/mounts" > "${TMP}/btrfs-mounts"
out=$(BTRFS_MOUNTS="${TMP}/btrfs-mounts" BTRFS_NAMES="${RAIDU}=escaped" FAKEBTRFS_LOG="${TMP}/btrfs-calls" btrfs_run)
expect "${out}" '^&yellow escaped  /media/raid' "escaped tabs and newlines do not break mount mapping"
expect_not "${out}" 'no mount point found' "escaped mounts remain attached to their filesystem"

# Labels and mount points must not become executable HTML on the Xymon page.
printf '<img src=x onerror=alert(1)>\n' > "${BSYS}/${RAIDU}/label"
out=$(btrfs_run)
expect "${out}" 'label &lt;img src=x onerror=alert\(1\)&gt;' "filesystem labels are escaped for HTML display"
expect_not "${out}" '<img' "no executable HTML reaches the status page"
printf '\n' > "${BSYS}/${RAIDU}/label"
rm -f "${TMP}/btrfs-diskstats" "${TMP}/btrfs-calls"

# --- older kernels and missing btrfs-progs ----------------------------------
rm -f "${BSYS:?}/$ROOTU/commit_stats" "${BSYS:?}/$ROOTU/devinfo/1/error_stats" \
    "${BSYS:?}/$ROOTU/devinfo/2/error_stats"
out=$(BTRFS_CMD="$TMP/no-such-btrfs" btrfs_run)
expect "$out" 'Device errors: not available \(devinfo/&lt;devid&gt;/error_stats needs kernel 5\.14\)' \
    "without error_stats (kernel < 5.14) the counters are reported as not available"
expect_not "$out" '^root_errors : ' "... and not graphed"
expect_not "$out" '^root_commits : ' "without commit_stats (kernel < 6.0) no commit rates"
expect "$out" 'unallocated 2\.00 MiB \(0\.0 %\)   \[device size from block devices\]' \
    "without btrfs-progs the device size comes from the block devices"
expect "$out" 'btrfs-progs not found' "... which the status says"

# --- Turris Omnia: standalone runner as root, btrfs-progs 6.11 ----------------
rm -f "${BSTATE:?}"
turris_run() {
    BTRFS_SYSFS="$BT/sysfs-turris" BTRFS_DISKSTATS="$BT/diskstats-turris" \
        FAKEBTRFS_DIR="$BT/cmd-turris" FAKEBTRFS_USER="" BTRFS_UID=0 \
        BTRFS_SCRUBDIR="$TMP/nowhere" btrfs_run
}
out=$(BTRFS_MOUNTS="$BT/mounts-turris" turris_run)
expect "$out" '^&yellow root  /  \(0ba0d8bf' "Turris: the root filesystem"
expect "$out" '^&yellow srv  /srv /srv/docker  \(12f22e38' \
    "Turris: the label names a filesystem, both mounts are listed"
expect "$out" 'Profiles: data SINGLE, metadata DUP, system DUP' "Turris: DUP metadata"
expect "$out" 'Size: 7\.28 GiB, allocated 4\.93 GiB, unallocated 2\.36 GiB \(32\.3 %\)   \[device size from btrfs filesystem usage\]' \
    "Turris: btrfs-progs 6.11 output (with Device slack) is parsed"
expect "$out" '^root_free : 4556865536$' "Turris: free space estimate matches btrfs filesystem usage"
expect "$out" '^&yellow Scrub: never run \(btrfs scrub status: no stats available\)' \
    "Turris: as root the scrub status comes from btrfs-progs, even without /var/lib/btrfs"
expect "$out" 'NO room for a new metadata chunk \(needs 2\.00 GiB unallocated\)$' \
    "Turris: srv has no room for a new DUP metadata chunk but stays below the threshold"
sed 's|^/dev/mmcblk0p1 |/dev/root |' "$BT/mounts-turris" > "$TMP/btrfs-mounts"
out=$(BTRFS_MOUNTS="$TMP/btrfs-mounts" turris_run)
expect "$out" '^&yellow root  /  \(0ba0d8bf' \
    "a /dev/root mount is assigned to the only filesystem without a mount"

# --- not applicable ---------------------------------------------------------
mkdir -p "$TMP/btrfs-empty/features"
out=$(BTRFS_SYSFS="$TMP/btrfs-empty" btrfs_run)
expect "$out" '^status testhost\.btrfs clear .*not applicable' "no mounted btrfs reports clear"
expect "$out" 'No btrfs filesystem is mounted' "... and says why"
out=$(BTRFS_ENABLE=no btrfs_run)
expect "$out" '^status testhost\.btrfs clear .*btrfs: disabled' "BTRFS_ENABLE=no reports a clear column"

rm -rf "${BSYS:?}" "${BSCRUB:?}" "${TMP:?}/btrfs-cmd" "${TMP:?}/btrfs-empty"
rm -f "${BSTATE:?}" "${TMP:?}/btrfs-mounts" "${TMP:?}/fakesudo"
unset BTRFS_CFG BTRFS_SYSFS BTRFS_MOUNTS BTRFS_DISKSTATS BTRFS_CMD FAKEBTRFS_DIR \
    BTRFS_SCRUBDIR BTRFS_UID FAKEBTRFS_USER

# ----------------------------------------------------------------------
echo "--- xymonext ---"

# Install tree for the measurement wrapper plus fake extensions that
# behave like a real one (report through $XYMON, burn a little CPU,
# return an exit code) - the wrapper must run them unchanged.
XEDIR="$TMP/xymonext"
mkdir -p "$XEDIR/ext" "$XEDIR/etc" "$XEDIR/tmp"
cp "$REPO/extensions/xymonext/xymonext.sh" "$XEDIR/ext/"
cp "$REPO/extensions/xymonext/xymonext-send.sh" "$XEDIR/ext/"

cat > "$XEDIR/ext/fake.sh" <<'EOF'
#!/bin/sh
awk 'BEGIN { for (i = 0; i < 500000; i++) x += i }'
if [ -n "${XYMON:-}" ] && [ -n "${XYMSRV:-}" ]; then
    "$XYMON" "$XYMSRV" "status ${MACHINE}.fake green fake report"
else
    echo "status ${MACHINE}.fake green fake report"
fi
exit "${FAKE_RC:-0}"
EOF

# Sends its message on stdin, the other calling convention of the
# xymon client ("-" for xymon-send.sh, "@" for the xymon binary).
cat > "$XEDIR/ext/fakein.sh" <<'EOF'
#!/bin/sh
printf 'status %s.fakein green via stdin\n' "$MACHINE" | "$XYMON" "$XYMSRV" -
EOF

# Takes a full second, so the wall clock really has something to see.
cat > "$XEDIR/ext/slowfake.sh" <<'EOF'
#!/bin/sh
sleep 1
"$XYMON" "$XYMSRV" "status ${MACHINE}.slowfake green slow"
EOF

# Fake xymon client: records every message instead of sending it.
cat > "$XEDIR/fakexymon" <<'EOF'
#!/bin/sh
if [ "${2:-}" = "-" ] || [ "${2:-}" = "@" ]; then
    cat >> "${XE_CAPTURE:?}"
else
    printf '%s\n' "$2" >> "${XE_CAPTURE:?}"
fi
EOF
chmod +x "$XEDIR/ext/fake.sh" "$XEDIR/ext/fakein.sh" \
    "$XEDIR/ext/slowfake.sh" "$XEDIR/fakexymon"

XE_OLDTMP="$XYMONTMP"
export XYMONHOME="$XEDIR"
export XYMONTMP="$XEDIR/tmp"
export XYMON="$XEDIR/fakexymon"
export XYMSRV="127.0.0.1"
export XE_CAPTURE="$XEDIR/capture"

# --- a normal measured run --------------------------------------------
: > "$XE_CAPTURE"
# shellcheck disable=SC2086
$TESTSH "$XEDIR/ext/xymonext.sh" fake
rc=$?
if [ "$rc" -eq 0 ]; then
    echo "ok:   xymonext.sh exits 0 when the extension does"
else
    echo "FAIL: xymonext.sh exited with $rc"
    FAIL=1
fi
captured=$(cat "$XE_CAPTURE")
expect "$captured" '^status testhost\.fake green fake report$' \
    "the measured extension runs and reports unchanged"
expect "$captured" '^status testhost\.xymonext green ' \
    "xymonext sends its own status column"
expect "$captured" '^data testhost\.xymonext$' \
    "data message for the RRD graphs is sent"
expect "$captured" '^wall_fake : [0-9]+\.[0-9][0-9]$' \
    "wall clock time is reported for the measured extension"
expect "$captured" '^cpu_fake : [0-9]+\.[0-9][0-9]$' \
    "CPU time is reported for the measured extension"
expect "$captured" '&green fake +wall +[0-9]+\.[0-9][0-9]s' \
    "the status table has a line for the measured extension"
expect "$captured" '<!-- ncv_skipstart -->' \
    "the human-readable table is fenced off from the NCV parser"

# The byte count must be the real length of what the extension sent.
xe_msg="status testhost.fake green fake report"
expect "$captured" "^bytes_fake : $(( ${#xe_msg} + 1 ))\$" \
    "byte count matches the length of the message sent"
expect "$captured" '&green fake .* msgs +1 ' \
    "the number of messages is counted"

# --- messages sent on stdin -------------------------------------------
: > "$XE_CAPTURE"
# shellcheck disable=SC2086
$TESTSH "$XEDIR/ext/xymonext.sh" fakein
captured=$(cat "$XE_CAPTURE")
expect "$captured" '^status testhost\.fakein green via stdin$' \
    "the shim passes a message read from stdin through"
xe_msg="status testhost.fakein green via stdin"
expect "$captured" "^bytes_fakein : $(( ${#xe_msg} + 1 ))\$" \
    "a message sent on stdin is counted too"

# --- wall clock ---------------------------------------------------------
: > "$XE_CAPTURE"
# shellcheck disable=SC2086
$TESTSH "$XEDIR/ext/xymonext.sh" slowfake
expect "$(cat "$XE_CAPTURE")" '^wall_slowfake : [12]\.[0-9][0-9]$' \
    "a one second extension is measured as one second of wall clock"

# --- the other wall clock sources ---------------------------------------
# XYMONEXT_WALLSRC pins the source, so the paths for hosts without a
# readable /proc/uptime (FreeBSD) are covered here as well.
: > "$XE_CAPTURE"
# shellcheck disable=SC2086
XYMONEXT_WALLSRC="date" $TESTSH "$XEDIR/ext/xymonext.sh" slowfake
captured=$(cat "$XE_CAPTURE")
expect "$captured" '^wall_slowfake : [12]\.00$' \
    "the date fallback measures the wall clock in whole seconds"
expect "$captured" 'date \+%s \(1 s resolution only\)' \
    "the status names the coarse timing source"

if [ -x /usr/bin/time ]; then
    : > "$XE_CAPTURE"
    # shellcheck disable=SC2086
    XYMONEXT_WALLSRC="time" FAKE_RC=5 $TESTSH "$XEDIR/ext/xymonext.sh" fake
    rc=$?
    captured=$(cat "$XE_CAPTURE")
    expect "$captured" '^wall_fake : [0-9]+\.[0-9][0-9]$' \
        "/usr/bin/time -p delivers the wall clock (the FreeBSD path)"
    expect "$captured" '^cpu_fake : [0-9]+\.[0-9][0-9]$' \
        "/usr/bin/time -p delivers the CPU time"
    expect "$captured" '^status testhost\.fake green fake report$' \
        "the extension reports normally under /usr/bin/time"
    if [ "$rc" -eq 5 ]; then
        echo "ok:   the exit code survives the /usr/bin/time path"
    else
        echo "FAIL: expected exit code 5 through /usr/bin/time, got $rc"
        FAIL=1
    fi
else
    echo "ok:   (skipped) /usr/bin/time is not installed on this host"
fi

# --- exit code and thresholds -------------------------------------------
: > "$XE_CAPTURE"
# shellcheck disable=SC2086
FAKE_RC=3 $TESTSH "$XEDIR/ext/xymonext.sh" fake
rc=$?
if [ "$rc" -eq 3 ]; then
    echo "ok:   the exit code of the measured extension is passed back"
else
    echo "FAIL: expected exit code 3 from the measured extension, got $rc"
    FAIL=1
fi
captured=$(cat "$XE_CAPTURE")
expect "$captured" '^status testhost\.xymonext yellow ' \
    "a failing extension turns the column yellow"
expect "$captured" 'exit 3' "the failed run is marked in the table"

: > "$XE_CAPTURE"
# shellcheck disable=SC2086
XYMONEXT_WALL_WARN=0.01 XYMONEXT_WALL_CRIT=0.02 \
    $TESTSH "$XEDIR/ext/xymonext.sh" slowfake
expect "$(cat "$XE_CAPTURE")" '^status testhost\.xymonext red ' \
    "a run above XYMONEXT_WALL_CRIT turns the column red"

# --- ageing of the table ------------------------------------------------
printf '%s 0 0.10 0.05 1 100\n' "$(( $(date +%s) - 99999 ))" \
    > "$XYMONTMP/xymonext.d/oldext"
: > "$XE_CAPTURE"
# shellcheck disable=SC2086
$TESTSH "$XEDIR/ext/xymonext.sh" fake
captured=$(cat "$XE_CAPTURE")
expect_not "$captured" '&[a-z]+ oldext ' \
    "an extension that has not run for a long time drops out of the table"
expect "$captured" '&green fake ' "recent extensions stay in the table"
: > "$XE_CAPTURE"
# shellcheck disable=SC2086
XYMONEXT_MAXAGE=0 $TESTSH "$XEDIR/ext/xymonext.sh" fake
expect "$(cat "$XE_CAPTURE")" '&green oldext ' \
    "XYMONEXT_MAXAGE=0 keeps every entry in the table"
rm -f "$XYMONTMP/xymonext.d/oldext"

# --- switches -----------------------------------------------------------
: > "$XE_CAPTURE"
# shellcheck disable=SC2086
XYMONEXT_ENABLE=no $TESTSH "$XEDIR/ext/xymonext.sh" fake
captured=$(cat "$XE_CAPTURE")
expect "$captured" '^status testhost\.fake green fake report$' \
    "XYMONEXT_ENABLE=no still runs the extension"
expect_not "$captured" 'xymonext' \
    "XYMONEXT_ENABLE=no reports nothing of its own"

: > "$XE_CAPTURE"
# shellcheck disable=SC2086
XYMONEXT_COUNT_BYTES=no $TESTSH "$XEDIR/ext/xymonext.sh" fake
captured=$(cat "$XE_CAPTURE")
expect "$captured" '^wall_fake : ' \
    "XYMONEXT_COUNT_BYTES=no still measures the times"
expect_not "$captured" '^bytes_fake : ' \
    "XYMONEXT_COUNT_BYTES=no reports no traffic"

# A state file this user cannot read (left by a manual run as root) must
# not empty the table. root reads everything, so a dangling link stands
# in for it there: awk cannot open that either.
xe_state=$(find "$XYMONTMP" -name fake -type f | head -n 1)
xe_state=${xe_state%/*}
printf '%s 1 0.10 0.10 1 100\n' "$(date +%s)" > "$xe_state/zfailed"
printf '%s 0 0.10 0.10 1 100\n' "$(date +%s)" > "$xe_state/aroot"
chmod 000 "$xe_state/aroot"
if [ -r "$xe_state/aroot" ]; then
    rm -f "$xe_state/aroot"
    ln -s /nonexistent/file "$xe_state/aroot"
else
    xe_note=yes
fi
: > "$XE_CAPTURE"
# shellcheck disable=SC2086
$TESTSH "$XEDIR/ext/xymonext.sh" fake
captured=$(cat "$XE_CAPTURE")
expect "$captured" '^status testhost\.xymonext yellow ' \
    "an unreadable state file does not hide a failed extension"
expect "$captured" '^&yellow zfailed .* exit 1$' \
    "the table is complete next to an unreadable state file"
if [ "${xe_note:-no}" = yes ]; then
    expect "$captured" '^&clear Not readable, left out: aroot \(in ' \
        "the unreadable state file is named"
else
    echo "skip: naming the unreadable state file (running as root)"
fi
rm -f "$xe_state/aroot" "$xe_state/zfailed"

: > "$XE_CAPTURE"
# shellcheck disable=SC2086
XYMONEXT_COLUMN=extcost $TESTSH "$XEDIR/ext/xymonext.sh" fake
expect "$(cat "$XE_CAPTURE")" '^status testhost\.extcost green ' \
    "column name is overridable via XYMONEXT_COLUMN"

# --- configuration file -------------------------------------------------
cat > "$XEDIR/etc/xymonext.cfg" <<'EOF'
XYMONEXT_COLUMN="fromcfg"
EOF
: > "$XE_CAPTURE"
# shellcheck disable=SC2086
$TESTSH "$XEDIR/ext/xymonext.sh" fake
expect "$(cat "$XE_CAPTURE")" '^status testhost\.fromcfg green ' \
    "settings are read from \$XYMONHOME/etc/xymonext.cfg"
rm -f "$XEDIR/etc/xymonext.cfg"

# --- usage errors -------------------------------------------------------
# shellcheck disable=SC2086
out=$($TESTSH "$XEDIR/ext/xymonext.sh" --help)
rc=$?
if [ "$rc" -eq 0 ]; then
    echo "ok:   --help exits 0"
else
    echo "FAIL: --help exited with $rc"
    FAIL=1
fi
expect "$out" 'usage: .*EXTENSION' "--help prints the usage"

# shellcheck disable=SC2086
if $TESTSH "$XEDIR/ext/xymonext.sh" nosuchext 2>/dev/null; then
    echo "FAIL: an unknown extension should fail"
    FAIL=1
else
    echo "ok:   an unknown extension reports an error"
fi

# shellcheck disable=SC2086
if $TESTSH "$XEDIR/ext/xymonext.sh" "../../etc/passwd" 2>/dev/null; then
    echo "FAIL: an extension name with a path should be rejected"
    FAIL=1
else
    echo "ok:   an extension name with a path is rejected"
fi

unset XE_CAPTURE XYMONHOME XYMON XYMSRV 2>/dev/null || true
export XYMONTMP="$XE_OLDTMP"

# ----------------------------------------------------------------------
echo "--- standalone: xymon-send.sh ---"

# Fake "nc" that records its arguments and stdin instead of connecting.
SBIN="$TMP/sbin"
mkdir -p "$SBIN"
cat > "$SBIN/nc" <<'EOF'
#!/bin/sh
case "${1:-}" in -h) exit 0 ;; esac
{ echo "ARGS: $*"; cat; echo "---EOM---"; } >> "${NC_CAPTURE:?}"
EOF
chmod +x "$SBIN/nc"

export NC_CAPTURE="$TMP/capture-send"
: > "$NC_CAPTURE"
# shellcheck disable=SC2086
PATH="$SBIN:$PATH" $TESTSH "$REPO/standalone/xymon-send.sh" \
    192.0.2.1 "status foo.bar green hello"
expect "$(cat "$NC_CAPTURE")" '^ARGS: 192\.0\.2\.1 1984$' \
    "sender connects to the server on default port 1984"
expect "$(cat "$NC_CAPTURE")" '^status foo\.bar green hello$' \
    "sender delivers the message verbatim"

: > "$NC_CAPTURE"
# shellcheck disable=SC2086
PATH="$SBIN:$PATH" $TESTSH "$REPO/standalone/xymon-send.sh" \
    192.0.2.1:2984 "ping"
expect "$(cat "$NC_CAPTURE")" '^ARGS: 192\.0\.2\.1 2984$' \
    "host:port syntax overrides the port"

: > "$NC_CAPTURE"
# shellcheck disable=SC2086
printf 'line1\nline2\n' | PATH="$SBIN:$PATH" $TESTSH \
    "$REPO/standalone/xymon-send.sh" 192.0.2.1 -
expect "$(cat "$NC_CAPTURE")" '^line2$' "message on stdin works ('-')"
# The native xymon(1) stdin convention must work through standalone too.
# shellcheck disable=SC2086
printf 'client testhost.linux\n[ps]\nline-at\n' | PATH="$SBIN:$PATH" $TESTSH \
    "$REPO/standalone/xymon-send.sh" 127.0.0.1 @
expect "$(cat "$NC_CAPTURE")" '^line-at$' "message on stdin works ('@')"


: > "$NC_CAPTURE"
# shellcheck disable=SC2086
PATH="$SBIN:$PATH" $TESTSH "$REPO/standalone/xymon-send.sh" \
    "192.0.2.1 192.0.2.2:3984" "multi"
expect "$(cat "$NC_CAPTURE")" '^ARGS: 192\.0\.2\.2 3984$' \
    "space-separated server list reaches every server"

# ----------------------------------------------------------------------
echo "--- standalone: xymon-run.sh + extensions ---"

# Simulated install tree, as the opkg package would lay it out.
STAGE="$TMP/xymon-standalone"
mkdir -p "$STAGE/ext" "$STAGE/etc" "$STAGE/etc/my-xymon-extensions"
cp "$REPO/standalone/xymon-run.sh" "$REPO/standalone/xymon-send.sh" "$STAGE/"
cp "$REPO/extensions/smart/smart.sh" "$STAGE/ext/smart.sh"
cp "$REPO/extensions/temp/temp.sh" "$STAGE/ext/temp.sh"
cp "$REPO/extensions/la/la.sh" "$STAGE/ext/la.sh"
cp "$REPO/extensions/memory/memory.sh" "$STAGE/ext/memory.sh"
cp "$REPO/extensions/disk/disk.sh" "$STAGE/ext/disk.sh"
cp "$REPO/extensions/opkg/opkg.sh" "$STAGE/ext/opkg.sh"
cp "$REPO/extensions/lxc/lxc.sh" "$STAGE/ext/lxc.sh"
# The measurement wrapper is installed like an extension, but the
# runner must call it instead of running it as a test of its own.
cp "$REPO/extensions/xymonext/xymonext.sh" "$STAGE/ext/xymonext.sh"
cp "$REPO/extensions/xymonext/xymonext-send.sh" "$STAGE/ext/xymonext-send.sh"
# The privileged reader of the claude extension is installed into ext/
# as well, and with no TESTS list the runner runs everything it finds
# there - it has to skip this one. (claude.sh itself is left out of
# this tree on purpose: it would read the credentials of a real
# account on the machine running the tests.)
cp "$REPO/extensions/claude/claude-expiry.sh" "$STAGE/ext/claude-expiry.sh"
# The long-running nfsserver sampler sits in ext/ too and would never
# return: the runner has to skip it as well.
cp "$REPO/extensions/nfsserver/nfsserver-sampler.sh" "$STAGE/ext/nfsserver-sampler.sh"
cp "$TESTDIR/smart/smart_test.cfg" "$STAGE/etc/my-xymon-extensions/smart.cfg"
# The extensions must pick these up via
# $XYMONHOME/etc/my-xymon-extensions/<name>.cfg
cat > "$STAGE/etc/my-xymon-extensions/temp.cfg" <<EOF
TEMP_HWMON_DIR="$TEMPFIX/sys/class/hwmon"
TEMP_THERMAL_DIR="$EMPTYDIR"
EOF
cat > "$STAGE/etc/my-xymon-extensions/la.cfg" <<EOF
LA_LOADAVG="$LAFIX"
LA_NCPU=4
EOF
cat > "$STAGE/etc/my-xymon-extensions/memory.cfg" <<EOF
MEM_MEMINFO="$MEMFIX"
EOF
cat > "$STAGE/etc/my-xymon-extensions/disk.cfg" <<EOF
DISK_DF="$FAKEDF"
export FAKEDF_OUTPUT="$TESTDIR/disk/data/df-turris.txt"
EOF
# Fresh lists so opkg.sh neither calls "opkg update" nor warns
mkdir -p "$FAKEOPKG_LISTSDIR"
touch "$FAKEOPKG_LISTSDIR/base"
cat > "$STAGE/etc/my-xymon-extensions/opkg.cfg" <<EOF
OPKG_BIN="$FAKEOPKG"
OPKG_LISTSDIR="$FAKEOPKG_LISTSDIR"
EOF
cat > "$STAGE/etc/my-xymon-extensions/lxc.cfg" <<EOF
LXC_LS="$TESTDIR/lxc/fakelxc-ls"
LXC_INFO="$TESTDIR/lxc/fakelxc-info"
LXC_AUTOSTART="$TESTDIR/lxc/fakelxc-autostart"
LXC_UCI_AUTO="$TESTDIR/lxc/lxc-auto"
LXC_CGROUPFS="$TESTDIR/lxc/cgroup"
LXC_PROC="$TESTDIR/lxc/proc"
export FAKELXC_DIR="$TESTDIR/lxc/data/normal"
EOF
# XYMONTMP/XYMONCLIENTLOGS deliberately do not exist yet: the runner
# must create them (on OpenWrt /tmp is a RAM disk, configured
# subdirectories are gone after every reboot).
cat > "$STAGE/etc/standalone.cfg" <<EOF
XYMSRV="127.0.0.1"
MACHINEDOTS="turris.example.org"
XYMONTMP="$TMP/work/tmp"
XYMONCLIENTLOGS="$TMP/work/logs"
EOF

# The extension must find its config in the package config dir under
# $XYMONHOME/etc, not through SMART_CFG.
unset SMART_CFG 2>/dev/null || true
export STANDALONE_CFG="$STAGE/etc/standalone.cfg"
export NC_CAPTURE="$TMP/capture-run"
: > "$NC_CAPTURE"

# shellcheck disable=SC2086
PATH="$SBIN:$PATH" $TESTSH "$STAGE/xymon-run.sh" all
rc=$?
if [ "$rc" -eq 0 ]; then
    echo "ok:   xymon-run.sh all exits 0"
else
    echo "FAIL: xymon-run.sh all exited with $rc"
    FAIL=1
fi

captured=$(cat "$NC_CAPTURE")
expect "$captured" '^ARGS: 127\.0\.0\.1 1984$' \
    "runner sends to the configured XYMSRV"
expect_not "$captured" 'claude-expiry' \
    "the claude helper is not run as an extension of its own"
expect_not "$captured" 'nfsserver-sampler' \
    "the nfsserver sampler is not run as an extension of its own"
expect "$captured" '^status turris,example,org\.smart yellow ' \
    "status message with comma-encoded FQDN from MACHINEDOTS"
expect "$captured" '^data turris,example,org\.smart$' \
    "data message for the RRD graphs is sent too"
expect "$captured" '^ZFN1TEST_pending : 8$' \
    "NCV payload arrives through the standalone transport"
expect "$captured" '^status turris,example,org\.temp yellow ' \
    "temp extension runs under the standalone runner"
expect "$captured" '^mv88e6xxx_internal : 85\.4$' \
    "temp NCV payload arrives, config read from the package config dir"
expect "$captured" '^status turris,example,org\.la green ' \
    "la extension runs under the standalone runner"
expect "$captured" '^la5 : 1\.20$' \
    "la NCV payload arrives, config read from the package config dir"
expect "$captured" '^status turris,example,org\.mem green ' \
    "memory extension runs under the standalone runner, defaulted to column \"mem\""
expect "$captured" '^used : 50\.0$' \
    "memory NCV payload arrives, config read from the package config dir"
expect "$captured" '^status turris,example,org\.disk green ' \
    "disk extension runs under the standalone runner"
expect "$captured" '% /srv$' \
    "disk df table arrives, config read from the package config dir"
expect "$captured" '^status turris,example,org\.opkg green ' \
    "opkg extension runs under the standalone runner"
expect "$captured" '^updates : 0$' \
    "opkg NCV payload arrives, config read from the package config dir"
expect "$captured" '^status turris,example,org\.lxc green ' \
    "lxc extension runs under the standalone runner"
expect "$captured" '^count_running : 4$' \
    "lxc NCV payload arrives, config read from the package config dir"
expect "$captured" '^status turris,example,org\.xymonext ' \
    "the runner measures the extensions and reports the xymonext column"
expect "$captured" '^wall_smart : [0-9]+\.[0-9][0-9]$' \
    "xymonext graphs the runtime of an extension run by the runner"
expect "$captured" '^bytes_smart : [0-9]+$' \
    "xymonext counts the bytes sent through the standalone transport"
expect_not "$captured" '^wall_xymonext : ' \
    "the wrapper is not run as a test of its own"
if [ -f "$TMP/work/logs/smart.log" ]; then
    echo "ok:   extension run log written to auto-created \$XYMONCLIENTLOGS"
else
    echo "FAIL: extension run log missing ($TMP/work/logs/smart.log)"
    FAIL=1
fi

# Dry run: nothing sent, report on stdout
: > "$NC_CAPTURE"
# shellcheck disable=SC2086
dryout=$(PATH="$SBIN:$PATH" $TESTSH "$STAGE/xymon-run.sh" -n smart)
expect "$dryout" '^status turris,example,org\.smart yellow ' \
    "dry run (-n) prints the report to stdout"
if [ -s "$NC_CAPTURE" ]; then
    echo "FAIL: dry run must not send anything"
    FAIL=1
else
    echo "ok:   dry run sends nothing"
fi

# Unknown extension -> error
# shellcheck disable=SC2086
if PATH="$SBIN:$PATH" $TESTSH "$STAGE/xymon-run.sh" nosuchext 2>/dev/null; then
    echo "FAIL: unknown extension should fail"
    FAIL=1
else
    echo "ok:   unknown extension reports an error"
fi

# TESTS directive: "all" runs exactly the configured selection
cat >> "$STAGE/etc/standalone.cfg" <<EOF
TESTS="temp la"
EOF
: > "$NC_CAPTURE"
# shellcheck disable=SC2086
PATH="$SBIN:$PATH" $TESTSH "$STAGE/xymon-run.sh" all
rc=$?
if [ "$rc" -eq 0 ]; then
    echo "ok:   xymon-run.sh all with TESTS exits 0"
else
    echo "FAIL: xymon-run.sh all with TESTS exited with $rc"
    FAIL=1
fi
captured=$(cat "$NC_CAPTURE")
expect "$captured" '^status turris,example,org\.temp ' \
    "TESTS: listed extension temp runs"
expect "$captured" '^status turris,example,org\.la ' \
    "TESTS: listed extension la runs"
expect_not "$captured" '^status turris,example,org\.(smart|mem|disk|opkg|lxc) ' \
    "TESTS: unlisted extensions do not run"

# Extensions named explicitly run even when not in TESTS
: > "$NC_CAPTURE"
# shellcheck disable=SC2086
PATH="$SBIN:$PATH" $TESTSH "$STAGE/xymon-run.sh" memory
expect "$(cat "$NC_CAPTURE")" '^status turris,example,org\.mem ' \
    "explicit extension runs regardless of TESTS"

# Hold the same lock as a slow scheduled run, without waiting for cron.
if command -v flock >/dev/null 2>&1; then
    : > "${NC_CAPTURE}"
    if (
        flock -n 9 || exit 2
        # shellcheck disable=SC2086
        PATH="${SBIN}:${PATH}" $TESTSH "${STAGE}/xymon-run.sh" all 9<&-
        # Keep the holder alive; do not let the shell exec the last command.
        lock_rc=$?
        exit "${lock_rc}"
    ) 9< "${STAGE}" > "${TMP}/standalone-overlap" 2>&1; then
        echo "FAIL: a second standalone batch should be skipped"
        FAIL=1
    fi
    expect "$(cat "${TMP}/standalone-overlap")" 'could not lock .*skipping this run' \
        "standalone runner detects an overlapping batch"
    expect_not "$(cat "${NC_CAPTURE}")" '.' "overlapping batch sends no data"
    # shellcheck disable=SC2086
    PATH="${SBIN}:${PATH}" $TESTSH "${STAGE}/xymon-run.sh" memory || FAIL=1
    expect "$(cat "${NC_CAPTURE}")" '^status turris,example,org\.mem ' \
        "the next invocation runs after the lock is released"
fi

# A TESTS entry without an installed script -> error
cat >> "$STAGE/etc/standalone.cfg" <<EOF
TESTS="temp nosuchext"
EOF
# shellcheck disable=SC2086
if PATH="$SBIN:$PATH" $TESTSH "$STAGE/xymon-run.sh" all 2>/dev/null; then
    echo "FAIL: unknown extension in TESTS should fail"
    FAIL=1
else
    echo "ok:   unknown extension in TESTS reports an error"
fi

# ----------------------------------------------------------------------
echo "--- claude ---"

# The extension is driven against generated home directories: the
# helper looks the account up in CLAUDE_PASSWD instead of /etc/passwd,
# so no real account and no sudo are needed here. Every timestamp is
# computed from "now" - the whole point of the test is the remaining
# lifetime, which cannot come from a static fixture.
CLAUDEHOME="$TMP/claudehome"
CLAUDEPW="$TMP/claude-passwd"
NOWMS=$(( $(date +%s) * 1000 ))
DAY=86400000
HALFDAY=43200000

claude_account() {
    # claude_account <user> [<refresh-ms> <access-ms>]
    # Creates the home directory, the passwd entry and - with
    # timestamps given - a credentials file in the real format.
    mkdir -p "$CLAUDEHOME/$1/.claude"
    echo "$1:x:4711:4711::$CLAUDEHOME/$1:/bin/sh" >> "$CLAUDEPW"
    [ $# -eq 3 ] || return 0
    cat > "$CLAUDEHOME/$1/.claude/.credentials.json" <<EOF
{"claudeAiOauth":{"accessToken":"FAKE-ACCESS-TOKEN","refreshToken":"FAKE-REFRESH-TOKEN","expiresAt":$3,"scopes":["user:inference","user:profile"],"subscriptionType":"pro","rateLimitTier":"default_claude_ai","refreshTokenExpiresAt":$2}}
EOF
}

rm -f "$CLAUDEPW"
# 27 days left, access token expired half a day ago (the normal state
# of an idle host: the access token renews itself on the next run)
claude_account cgreen $(( NOWMS + 27 * DAY + HALFDAY )) $(( NOWMS - HALFDAY ))
claude_account cwarn  $(( NOWMS + 8 * DAY + HALFDAY ))  $(( NOWMS + 3600000 ))
claude_account ccrit  $(( NOWMS + 3 * DAY + HALFDAY ))  $(( NOWMS + 3600000 ))
claude_account cexp   $(( NOWMS - 2 * DAY - HALFDAY ))  $(( NOWMS - 2 * DAY ))
claude_account cnone
claude_account cbad
# A login that was never completed: the file exists, but the refresh
# token expiry is missing (also what a file caught mid-rewrite looks
# like).
cat > "$CLAUDEHOME/cbad/.claude/.credentials.json" <<'EOF'
{"claudeAiOauth":{"accessToken":"FAKE-ACCESS-TOKEN","scopes":["user:inference"]}}
EOF
# Pretty-printed instead of one line - both forms must parse.
claude_account cpretty $(( NOWMS + 20 * DAY + HALFDAY )) $(( NOWMS + 3600000 ))
cat > "$CLAUDEHOME/cpretty/.claude/.credentials.json" <<EOF
{
  "claudeAiOauth": {
    "accessToken": "FAKE-ACCESS-TOKEN",
    "expiresAt": $(( NOWMS + 3600000 )),
    "subscriptionType": "max",
    "refreshTokenExpiresAt": $(( NOWMS + 20 * DAY + HALFDAY ))
  }
}
EOF

export CLAUDE_PASSWD="$CLAUDEPW"
export CLAUDE_HELPER="$REPO/extensions/claude/claude-expiry.sh"
export CLAUDE_SUDO="no"
export XYMONTMP="$TMP"
export MACHINE="testhost"
unset XYMON XYMSRV XYMONHOME CLAUDE_CFG CLAUDE_WARN CLAUDE_CRIT 2>/dev/null || true

claude_run() {
    # claude_run <accounts> -> status message
    # shellcheck disable=SC2086  # TESTSH may be multi-word ("busybox sh")
    CLAUDE_ACCOUNTS="$1" $TESTSH "$REPO/extensions/claude/claude.sh"
}

out=$(claude_run cgreen)
rc=$?
if [ "$rc" -ne 0 ]; then
    echo "FAIL: claude.sh exited with $rc"
    printf '%s\n' "$out"
    exit 1
fi
expect "$out" '^status testhost\.claude green ' \
    "27 days left is green"
expect "$out" '&green cgreen - login valid for 27 more day\(s\)' \
    "remaining days counted from refreshTokenExpiresAt"
expect "$out" '\[pro\]' "subscription type shown"
expect "$out" 'access token expired .*renewed at the next Claude run' \
    "an expired access token is information, not an alarm"
expect_not "$out" 'FAKE-(ACCESS|REFRESH)-TOKEN' \
    "no token material in the status message"

out=$(claude_run cwarn)
expect "$out" '^status testhost\.claude yellow ' "8 days left is yellow"
expect "$out" '&yellow cwarn - login valid for 8 more day\(s\)' \
    "yellow line names the account and the days left"

out=$(claude_run ccrit)
expect "$out" '^status testhost\.claude red ' "3 days left is red"

out=$(claude_run cexp)
expect "$out" '^status testhost\.claude red ' "an expired login is red"
expect "$out" '&red cexp - login EXPIRED 2 day\(s\) ago' \
    "expired login reports how long ago"
expect "$out" 'claude /login' "the red status says how to fix it"

out=$(claude_run cnone)
expect "$out" '^status testhost\.claude clear ' \
    "an account without a login is clear, not red"
expect "$out" '&clear cnone - no Claude Code login' \
    "clear line names the missing credentials file"

out=$(claude_run cbad)
expect "$out" '^status testhost\.claude yellow ' \
    "credentials without refreshTokenExpiresAt are yellow"
expect "$out" 'carries no refreshTokenExpiresAt field' \
    "yellow line says what is wrong with the file"

out=$(claude_run nosuchaccount)
expect "$out" '^status testhost\.claude yellow ' \
    "an account that does not exist is yellow"
expect "$out" 'no such account on this host' \
    "misconfigured CLAUDE_ACCOUNTS is named as such"

out=$(claude_run cpretty)
expect "$out" '^status testhost\.claude green ' \
    "pretty printed credentials parse as well"
expect "$out" '&green cpretty - login valid for 20 more day\(s\).*\[max\]' \
    "pretty printed values are read correctly"

# Several accounts in one column: every account gets a line, the worst
# one sets the color.
out=$(claude_run "cgreen ccrit cnone")
expect "$out" '^status testhost\.claude red ' \
    "worst account determines the column color"
expect "$out" '&green cgreen - login valid' "green account still listed"
expect "$out" '&red ccrit - login valid for 3 more day' "red account listed"
expect "$out" '&clear cnone - no Claude Code login' "account without login listed"
expect "$out" 'Checked account\(s\): cgreen ccrit cnone' \
    "footer lists the checked accounts"

# Thresholds from the config file win over the built-in defaults.
cat > "$TMP/claude_test.cfg" <<'EOF'
CLAUDE_WARN=40
CLAUDE_CRIT=10
EOF
CLAUDE_CFG="$TMP/claude_test.cfg"
export CLAUDE_CFG
out=$(claude_run cgreen)
unset CLAUDE_CFG
expect "$out" '^status testhost\.claude yellow ' \
    "CLAUDE_WARN from the config file is applied"
expect "$out" 'Thresholds: yellow at 40 day\(s\) left, red at 10' \
    "configured thresholds are documented in the status"

# Garbage thresholds must not break the arithmetic.
CLAUDE_WARN="ten"
CLAUDE_CRIT=""
export CLAUDE_WARN CLAUDE_CRIT
out=$(claude_run cgreen)
unset CLAUDE_WARN CLAUDE_CRIT
expect "$out" 'Thresholds: yellow at 10 day\(s\) left, red at 5' \
    "non-numeric thresholds fall back to the defaults"

# The privileged helper on its own.
out=$("$REPO/extensions/claude/claude-expiry.sh" cgreen)
expect "$out" '^status=ok$' "helper reports status=ok"
expect "$out" '^refreshexpires=[0-9]+$' "helper prints the refresh token expiry"
expect "$out" '^subscription=pro$' "helper prints the subscription type"
expect_not "$out" 'FAKE-(ACCESS|REFRESH)-TOKEN' \
    "helper never prints token material"
expect_not "$out" '^(accessToken|refreshToken)' \
    "helper prints no token fields at all"

out=$("$REPO/extensions/claude/claude-expiry.sh" cnone)
expect "$out" '^status=nofile$' "helper reports a missing credentials file"

out=$("$REPO/extensions/claude/claude-expiry.sh" nosuchaccount)
expect "$out" '^status=nouser$' "helper reports an unknown account"

# The user name is the only argument, and it must look like one: the
# sudoers rule pins the accounts, so anything path-shaped is refused
# before a file is touched.
for arg in "../../etc/passwd" "/etc/passwd" "root;id" ".ssh"; do
    if "$REPO/extensions/claude/claude-expiry.sh" "$arg" >/dev/null 2>&1; then
        echo "FAIL: helper accepted the argument \"$arg\""
        FAIL=1
    else
        echo "ok:   helper refuses the argument \"$arg\""
    fi
done
if "$REPO/extensions/claude/claude-expiry.sh" >/dev/null 2>&1; then
    echo "FAIL: helper accepted a call without an account"
    FAIL=1
else
    echo "ok:   helper refuses a call without an account"
fi

unset CLAUDE_PASSWD CLAUDE_HELPER CLAUDE_SUDO CLAUDE_ACCOUNTS 2>/dev/null || true

# ----------------------------------------------------------------------
echo "--- config file lookup ---"

# Since 0.20.0: $XYMONHOME/etc/my-xymon-extensions/<name>.cfg, falling
# back to $XYMONHOME/etc/<name>.cfg when the new file is missing (tarball
# installs; packages migrate, see "config migration"). Driven through
# "la", whose thresholds show in the status.
CFGHOME="$TMP/cfghome"
mkdir -p "$CFGHOME/etc/my-xymon-extensions"
unset LA_CFG LA_WARN LA_CRIT LA_LOADAVG 2>/dev/null || true

cfg_write() { # cfg_write <file> <warn>
    cat > "$1" <<EOF
LA_WARN=$2
LA_CRIT=99
LA_LOADAVG="$TESTDIR/la/loadavg"
EOF
}

cfg_run() {
    # shellcheck disable=SC2086  # TESTSH may be multi-word ("busybox sh")
    XYMONHOME="$CFGHOME" $TESTSH "$REPO/extensions/la/la.sh"
}

rm -f "$CFGHOME/etc/la.cfg" "$CFGHOME/etc/my-xymon-extensions/la.cfg"
cfg_write "$CFGHOME/etc/my-xymon-extensions/la.cfg" 7.5
out=$(cfg_run)
expect "$out" 'yellow >= 7\.5' "config is read from etc/my-xymon-extensions"

rm -f "$CFGHOME/etc/my-xymon-extensions/la.cfg"
cfg_write "$CFGHOME/etc/la.cfg" 6.5
out=$(cfg_run)
expect "$out" 'yellow >= 6\.5' "a config left in the pre-0.20.0 place is still read"

cfg_write "$CFGHOME/etc/my-xymon-extensions/la.cfg" 7.5
out=$(cfg_run)
expect "$out" 'yellow >= 7\.5' "the new location wins when both files exist"

rm -f "$CFGHOME/etc/la.cfg" "$CFGHOME/etc/my-xymon-extensions/la.cfg"
out=$(cfg_run)
expect "$out" 'yellow >= 1\.5' "without any config file the built-in defaults apply"

# Extensions with legacy configs must look in both places.
for script in "$REPO"/extensions/*/*.sh; do
    ext=$(basename "$script" .sh)
    # libvirt has always used the package-specific config directory.
    case "$ext" in libvirt|nfsserver) continue ;; esac
    grep -q 'CFGFILE=' "$script" || continue
    if grep -q "etc/my-xymon-extensions/$ext.cfg" "$script" &&
       grep -q "CFGFILE=\"\$XYMONHOME/etc/$ext.cfg\"" "$script"; then
        echo "ok:   $ext reads the new location and falls back to the old one"
    else
        echo "FAIL: $ext does not implement the 0.20.0 config lookup"
        FAIL=1
    fi
done

# ----------------------------------------------------------------------
echo "--- packaging ---"

# The server-side drop-in files (server/xymonserver.d, server/graphs.d,
# server/rrddefinitions.d) are shipped as documentation. Two things can
# drift apart silently, so pin both: stage.sh must install every one of
# them, and the FreeBSD pkg-plist must list exactly what stage.sh
# installs - pkg(8) fails the build on a plist/stage mismatch, but only
# on FreeBSD, i.e. long after the change was made.

PKGSTAGE="$TMP/pkgstage"
DOCROOT=/usr/share/doc/my-xymon-extensions

if (cd "$REPO" && sh packaging/common/stage.sh "$PKGSTAGE" \
        /ext /etc /etc/clientlaunch.d "$DOCROOT" >/dev/null); then
    echo "ok:   stage.sh runs"
else
    echo "FAIL: stage.sh failed"
    FAIL=1
fi

# Every extension with a server/ directory ships a README and the
# xymonserver.d snippet, and every one of its files is staged.
for srvdir in "$REPO"/extensions/*/server; do
    [ -d "$srvdir" ] || continue
    ext=$(basename "$(dirname "$srvdir")")
    wants="README.md xymonserver.d/$ext.cfg"
    # fritz-wifi reports into the wifi column and reuses its drop-ins;
    # fritzbox ships one xymonserver.d file per column group.
    [ "$ext" != fritz-wifi ] || wants="README.md"
    [ "$ext" != fritzbox ] || wants="README.md xymonserver.d/fritzbox.cfg xymonserver.d/fritzdsl.cfg xymonserver.d/fritzwan.cfg"
    for want in $wants; do
        if [ -f "$srvdir/$want" ]; then
            echo "ok:   $ext ships server/$want"
        else
            echo "FAIL: $ext has no server/$want"
            FAIL=1
        fi
    done
done

(cd "$REPO" && find extensions -type f) | grep '/server/' \
    | sed 's|^extensions/||' | sort > "$TMP/server-files"
while read -r rel; do
    # Server-only collectors do not ship in any client package.
    case "$rel" in powerline/*|fritz-wifi/*|fritzbox/*) continue ;; esac
    if [ -f "$PKGSTAGE$DOCROOT/$rel" ]; then
        echo "ok:   stage.sh installs $rel"
    else
        echo "FAIL: stage.sh does not install extensions/$rel"
        FAIL=1
    fi
done < "$TMP/server-files"

# libucl, which pkg(8) parses the manifest with, allows neither a line
# break nor a plain quote inside "...": long texts are here-documents.
if awk '/<<EOD$/ { doc = 1; next } /^EOD$/ { doc = 0; next }
        !doc && gsub(/"/, "") % 2 { bad = 1 } END { exit (bad || doc) }' \
    "$REPO/packaging/freebsd/MANIFEST.in"; then
    echo "ok:   no quoted string of the FreeBSD manifest spans lines"
else
    echo "FAIL: packaging/freebsd/MANIFEST.in: unbalanced quotes or an open here-document"
    FAIL=1
fi

# stage.sh <-> pkg-plist, both directions.
(cd "$PKGSTAGE$DOCROOT" && find . -type f) | sed 's|^\./||' | sort > "$TMP/staged-docs"
grep "^share/doc/my-xymon-extensions/" "$REPO/packaging/freebsd/pkg-plist" \
    | sed 's|^share/doc/my-xymon-extensions/||' | sort > "$TMP/plist-docs"
if cmp -s "$TMP/staged-docs" "$TMP/plist-docs"; then
    echo "ok:   pkg-plist lists exactly the staged documentation files"
else
    echo "FAIL: pkg-plist and stage.sh disagree about the documentation files"
    echo "      only staged:    $(grep -Fxv -f "$TMP/plist-docs" "$TMP/staged-docs" | tr '\n' ' ')"
    echo "      only in plist:  $(grep -Fxv -f "$TMP/staged-docs" "$TMP/plist-docs" | tr '\n' ' ')"
    FAIL=1
fi

# --- the server package ------------------------------------------------
# Run the source-install recipe itself against a disposable server tree.
# Only its example installation path changes; the commands come from README.
recipe="$TMP/source-install"
export RECIPE_SERVER="$TMP/source server"
awk '/^#### Recipe: a server without the Debian package$/ { section = 1 }
     section && /^```sh$/ { code = 1; next }
     code && /^```$/ { exit }
     code && /^    SRV=/ { print "    SRV=\"$RECIPE_SERVER\""; next }
     code { print }' "$REPO/README.md" > "$recipe"
run_server_recipe() {
    # shellcheck disable=SC2086  # TESTSH may be multi-word
    (cd "$REPO" && $TESTSH "$recipe")
}
check_server_recipe() {
    rs_etc="$RECIPE_SERVER/etc"
    rs_graph="$rs_etc/graphs.d/smart.cfg"
    rs_task="$rs_etc/tasks.d/powerline.cfg"
    mkdir -p "$rs_etc" && touch "$rs_etc/tasks.cfg" || return 1
    run_server_recipe >/dev/null || return 1
    [ -s "$rs_graph" ] && [ -s "$rs_task" ] || return 1
    cp "$rs_graph" "$TMP/stock-graph" && cp "$rs_task" "$TMP/stock-task" || return 1
    find "$rs_etc" -type f > "$TMP/recipe-expected" || return 1
    printf '%s\n' "$rs_graph.rpmnew" >> "$TMP/recipe-expected"
    rm "$rs_task" && printf 'local graph\n' > "$rs_graph" || return 1
    # Simulate pasting the recipe into a shell with interactive RHEL
    # aliases. With stdin closed, a prompt could silently skip an update.
    {
        printf '%s\n' "alias rm='rm -i'" "alias mv='mv -i'" "alias cp='cp -i'"
        cat "$recipe"
    } > "$recipe.aliases" || return 1
    recipe="$recipe.aliases"
    printf 'outdated program\n' > "$RECIPE_SERVER/ext/powerline.sh" || return 1
    printf 'outdated documentation\n' > "$RECIPE_SERVER/share/doc/my-xymon-extensions-server/README.md" || return 1
    printf 'older candidate\n' > "$rs_graph.rpmnew" || return 1
    run_server_recipe </dev/null > "$TMP/recipe-output" 2> "$TMP/recipe-errors" || return 1
    if [ -s "$TMP/recipe-errors" ]; then cat "$TMP/recipe-errors" >&2; return 1; fi
    cmp -s "$REPO/extensions/powerline/powerline.sh" "$RECIPE_SERVER/ext/powerline.sh" &&
        cmp -s "$REPO/README.md" "$RECIPE_SERVER/share/doc/my-xymon-extensions-server/README.md" || return 1
    # All other configurations were identical. Only the changed graph
    # gets a sibling, and its exact suffix must be one stackio ignores.
    find "$rs_etc" -type f | sort > "$TMP/recipe-files"
    sort "$TMP/recipe-expected" > "$TMP/recipe-sorted"
    cmp -s "$TMP/recipe-sorted" "$TMP/recipe-files" &&
        cmp -s "$TMP/stock-task" "$rs_task" &&
        cmp -s "$TMP/stock-graph" "$rs_graph.rpmnew" &&
        grep -Fxq 'local graph' "$rs_graph" &&
        grep -Fq "$rs_graph.rpmnew" "$TMP/recipe-output"
}
if check_server_recipe; then
    echo "ok:   README server update installs missing files and offers only changed configs as .rpmnew"
else
    echo "FAIL: README server update"; FAIL=1
fi

# Same idea for stage-server.sh: it must install every drop-in file, and
# the deb conffiles list must name exactly the installed config files.

SRVSTAGE="$TMP/srvstage"
SRVBIN=/usr/lib/xymon/server/ext
SRVETC=/etc/xymon
SRVDOC=/usr/share/doc/my-xymon-extensions-server

SRVSUDOERS=/etc/sudoers.d
if (cd "$REPO" && sh packaging/common/stage-server.sh "$SRVSTAGE" \
        "$SRVBIN" "$SRVETC" "$SRVDOC" "$SRVSUDOERS" >/dev/null); then
    echo "ok:   stage-server.sh runs"
else
    echo "FAIL: stage-server.sh failed"
    FAIL=1
fi

# Every drop-in file in the repo must be installed into the drop-in
# directory of the same name. (The server READMEs are documentation and
# are checked through the conffiles comparison below, not here.)
grep '/server/.*\.d/' "$TMP/server-files" | grep -v '^temp/' | while read -r rel; do
    # rel = <ext>/server/<dropin>/<ext>.cfg -> <dropin>/<ext>.cfg
    dropin=${rel#*/server/}
    if [ -f "$SRVSTAGE$SRVETC/$dropin" ]; then
        echo "ok:   stage-server.sh installs $SRVETC/$dropin"
    else
        echo "FAIL: stage-server.sh does not install $SRVETC/$dropin"
        echo "$rel" >> "$TMP/srv-missing"
    fi
done
[ -f "$TMP/srv-missing" ] && FAIL=1

# The server package alone owns both executables, private AWK modules and
# configuration; no duplicate client scheduler/program is allowed.
for file in powerline.sh powerline-read.sh; do
    if [ ! -x "$SRVSTAGE$SRVBIN/$file" ]; then
        echo "FAIL: missing server executable $file"; FAIL=1
    fi
done
for file in powerline-parse.awk powerline-state.awk; do
    if [ ! -f "$SRVSTAGE$SRVBIN/$file" ]; then
        echo "FAIL: missing server module $file"; FAIL=1
    fi
done

# BINDIR and ETCDIR are arguments, so nothing installed may still name a
# path of its own: an unresolved placeholder or a second, hardcoded copy of
# the Debian layout would both silently ignore what the packaging asked for.
altstage="$TMP/srvstage-alt"
if (cd "$REPO" && sh packaging/common/stage-server.sh "$altstage" \
        /opt/xymon/ext /opt/xymon/etc /opt/xymon/doc /opt/sudoers.d >/dev/null) &&
        [ -x "$altstage/opt/xymon/ext/powerline.sh" ] &&
        grep -q '^    CMD /opt/xymon/ext/powerline\.sh --config /opt/xymon/etc/my-xymon-extensions-server/powerline\.cfg$' \
            "$altstage/opt/xymon/etc/tasks.d/powerline.cfg"; then
    echo "ok:   stage-server.sh honours BINDIR/ETCDIR in the files it installs"
else
    echo "FAIL: stage-server.sh ignores BINDIR/ETCDIR somewhere"
    FAIL=1
fi
if (cd "$altstage" && find . -type f -exec grep -l '@BINDIR@\|@ETCDIR@' {} +) \
        | grep -q .; then
    echo "FAIL: unresolved path placeholder in the staged server package"
    FAIL=1
else
    echo "ok:   no unresolved path placeholders are installed"
fi
# The collector config must not reach the server environment: exported
# POWERLINE_* would override the task's --config (and every manual one).
if grep -q '^[[:space:]]*\(optional[[:space:]]*\)\{0,1\}include' \
        "$REPO/extensions/powerline/server/xymonserver.d/powerline.cfg"; then
    echo "FAIL: xymonserver.d/powerline.cfg includes a file into the server environment"
    FAIL=1
else
    echo "ok:   powerline config stays out of the server environment"
fi
if [ -f "$PKGSTAGE/ext/powerline.sh" ] || [ -f "$PKGSTAGE/etc/clientlaunch.d/powerline.cfg" ]; then
    echo "FAIL: server-only powerline was installed in the client package"; FAIL=1
fi
for file in README.md powerline.sudoers; do
    if [ ! -f "$SRVSTAGE$SRVDOC/powerline/$file" ]; then
        echo "FAIL: missing server-only Powerline documentation $file"; FAIL=1
    fi
done

# fritz-wifi: server package only, disabled, and never a password file -
# that one holds secrets and must belong to xymon with mode 600.
if [ -x "$SRVSTAGE$SRVBIN/fritz-wifi.sh" ]; then
    echo "ok:   stage-server.sh installs the fritz-wifi collector"
else
    echo "FAIL: missing server executable fritz-wifi.sh"; FAIL=1
fi
if [ -f "$PKGSTAGE/ext/fritz-wifi.sh" ] || [ -f "$PKGSTAGE/etc/clientlaunch.d/fritz-wifi.cfg" ]; then
    echo "FAIL: server-only fritz-wifi was installed in the client package"; FAIL=1
fi
if grep -q '^FRITZ_WIFI_ENABLED=0$' "$SRVSTAGE$SRVETC/my-xymon-extensions-server/fritz-wifi.cfg" 2>/dev/null &&
        grep -q "^FRITZ_WIFI_PASSFILE=$SRVETC/my-xymon-extensions-server/fritz\.passwd\$" \
            "$SRVSTAGE$SRVETC/my-xymon-extensions-server/fritz-wifi.cfg"; then
    echo "ok:   fritz-wifi ships disabled, pointing at the password file"
else
    echo "FAIL: fritz-wifi.cfg is not disabled or names no password file"; FAIL=1
fi
if find "$SRVSTAGE" -name 'fritz.passwd' | grep -q .; then
    echo "FAIL: a fritz-wifi password file is installed"; FAIL=1
else
    echo "ok:   no fritz-wifi password file is installed"
fi
for file in README.md fritz.passwd.example; do
    if [ ! -f "$SRVSTAGE$SRVDOC/fritz-wifi/$file" ]; then
        echo "FAIL: missing fritz-wifi documentation $file"; FAIL=1
    fi
done
if [ -x "$altstage/opt/xymon/ext/fritz-wifi.sh" ] &&
        grep -q '^    CMD /opt/xymon/ext/fritz-wifi\.sh --config /opt/xymon/etc/my-xymon-extensions-server/fritz-wifi\.cfg$' \
            "$altstage/opt/xymon/etc/tasks.d/fritz-wifi.cfg"; then
    echo "ok:   the fritz-wifi task honours BINDIR/ETCDIR"
else
    echo "FAIL: the fritz-wifi task ignores BINDIR/ETCDIR"; FAIL=1
fi

# --- the sudo rule -----------------------------------------------------
# A broken file in sudoers.d does not break this package, it breaks sudo
# for the whole machine, so everything about this one is pinned - and
# pinned against the name stage-server.sh actually staged. Repeating the
# expected name here and then checking that string would only ever test
# itself; it has to be read back out of the staging tree.
if [ -d "$SRVSTAGE$SRVSUDOERS" ]; then
    (cd "$SRVSTAGE$SRVSUDOERS" && find . -type f) | sed 's|^\./||' | sort \
        > "$TMP/sudoers-staged"
else
    : > "$TMP/sudoers-staged"
fi
sudocount=$(wc -l < "$TMP/sudoers-staged" | tr -d ' ')
sudoname=$(head -1 "$TMP/sudoers-staged")
SUDOFILE="$SRVSTAGE$SRVSUDOERS/$sudoname"

if [ "$sudocount" -eq 1 ]; then
    echo "ok:   stage-server.sh stages one file into $SRVSUDOERS"
else
    echo "FAIL: $sudocount files staged into $SRVSUDOERS, expected exactly 1"
    FAIL=1
fi

# Named after the package. hobbit-plugins owns "xymon" in that directory
# (the collision list further down pins that), so a generic name is how
# the dpkg conflict of 0.16.0 would come back.
if [ "$sudoname" = "my-xymon-extensions-server" ]; then
    echo "ok:   the sudo rule is named after the package"
else
    echo "FAIL: the sudoers.d file is called '$sudoname', expected my-xymon-extensions-server"
    FAIL=1
fi

# sudo skips any name in sudoers.d containing "." or ending in "~", which
# fails silently - the admin sees a file that is simply never read.
case "$sudoname" in
    ""|*.*|*~) echo "FAIL: '$sudoname' is a name sudo ignores in sudoers.d"; FAIL=1 ;;
    *)         echo "ok:   the sudoers.d file name is one sudo reads" ;;
esac

# sudo refuses to read a file in sudoers.d that is group- or
# world-writable, so 0440 is not cosmetic.
if [ -f "$SUDOFILE" ]; then
    if [ -n "$(find "$SUDOFILE" -perm 0440 2>/dev/null)" ]; then
        echo "ok:   the sudo rule is installed mode 0440"
    else
        echo "FAIL: the sudo rule is not mode 0440, which sudo requires"
        FAIL=1
    fi
fi

# Shipped with the rule disabled: powerline itself ships disabled, so the
# package must not hand out the privilege before the admin asks for it.
if [ -f "$SUDOFILE" ]; then
    if grep -Eq '^[[:space:]]*xymon[[:space:]]+ALL' "$SUDOFILE"; then
        echo "FAIL: the sudo rule ships ACTIVE - it must be commented out"
        FAIL=1
    else
        echo "ok:   the sudo rule ships commented out"
    fi
    # ... but the commented-out line must still be a complete, correct rule,
    # otherwise "remove the #" produces a file that breaks sudo.
    if grep -q "^#xymon ALL=(root) NOPASSWD: $SRVBIN/powerline-read\.sh$" "$SUDOFILE"; then
        echo "ok:   the disabled rule names the staged helper path"
    else
        echo "FAIL: no disabled rule naming $SRVBIN/powerline-read.sh"
        FAIL=1
    fi
fi

# Syntax, checked by sudo's own parser - both as shipped and with the rule
# uncommented, which is the state that ends up on the machine. Skipped
# where visudo is absent (BusyBox/OpenWrt runs of this suite).
if command -v visudo >/dev/null 2>&1 && [ -f "$SUDOFILE" ]; then
    if visudo -c -f "$SUDOFILE" >/dev/null 2>&1; then
        echo "ok:   visudo accepts the shipped sudo rule"
    else
        echo "FAIL: visudo rejects the shipped sudo rule"
        FAIL=1
    fi
    sed 's/^#xymon /xymon /' "$SUDOFILE" > "$TMP/sudoers-active"
    if visudo -c -f "$TMP/sudoers-active" >/dev/null 2>&1; then
        echo "ok:   visudo accepts the rule once uncommented"
    else
        echo "FAIL: visudo rejects the rule after uncommenting it"
        FAIL=1
    fi
else
    echo "skip: visudo not available - sudo rule syntax not checked"
fi

# svcstatus.cgi reads GRAPHS_<column> only after find_xymon_rrd() resolved the
# column, and that one knows nothing but TEST2RRD (lib/xymonrrd.c,
# lib/htmllog.c). Without this entry the status page stays graphless even
# though the RRD files are written and the trends page works.
if grep -q '^TEST2RRD+=",powerline"$' \
        "$SRVSTAGE$SRVETC/xymonserver.d/powerline.cfg"; then
    echo "ok:   powerline registers its column in TEST2RRD"
else
    echo "FAIL: powerline drop-in does not add the column to TEST2RRD -"
    echo "      GRAPHS_powerline is then never read by svcstatus.cgi"
    FAIL=1
fi

# Every /etc path, not just $SRVETC: the sudo rule lives in /etc/sudoers.d
# and is a conffile too, and scoping this to /etc/xymon would silently stop
# checking it.
(cd "$SRVSTAGE" && find . -type f) | sed 's|^\.||' | grep "^/etc/" \
    | sort > "$TMP/srv-etc"
sort < "$REPO/packaging/deb-server/conffiles" > "$TMP/srv-conffiles"
if cmp -s "$TMP/srv-etc" "$TMP/srv-conffiles"; then
    echo "ok:   deb-server conffiles lists exactly the installed config files"
else
    echo "FAIL: deb-server conffiles and stage-server.sh disagree"
    echo "      only staged:      $(grep -Fxv -f "$TMP/srv-conffiles" "$TMP/srv-etc" | tr '\n' ' ')"
    echo "      only in conffiles:$(grep -Fxv -f "$TMP/srv-etc" "$TMP/srv-conffiles" | tr '\n' ' ')"
    FAIL=1
fi

# On Debian/Ubuntu the client and the server both keep their config in
# /etc/xymon, so the two packages must not claim the same path - dpkg
# refuses to install packages that do. Stage both with the Debian paths
# and compare.
CLIENTSTAGE="$TMP/pkgstage-deb"
(cd "$REPO" && sh packaging/common/stage.sh "$CLIENTSTAGE" \
    /usr/lib/xymon/client/ext /etc/xymon /etc/xymon/clientlaunch.d - >/dev/null)
(cd "$CLIENTSTAGE" && find . -type f) | sed 's|^\.||' | sort > "$TMP/client-paths"
# Built here, not further down: the collision check below needs it too, and
# used to run against a file that did not exist yet - so it never looked at
# the server package at all.
(cd "$SRVSTAGE" && find . -type f) | sed 's|^\.||' | sort > "$TMP/server-paths"

# The deb conffiles list must name exactly the config files the client
# package installs - the same guard the server package already has. It
# is hand-maintained, and a config file missing from it is not a
# conffile: dpkg would overwrite the admin's edits without asking.
grep "^/etc/" "$TMP/client-paths" | sort > "$TMP/client-etc"
sort < "$REPO/packaging/deb/conffiles" > "$TMP/client-conffiles"
if cmp -s "$TMP/client-etc" "$TMP/client-conffiles"; then
    echo "ok:   deb conffiles lists exactly the installed config files"
else
    echo "FAIL: deb conffiles and stage.sh disagree"
    echo "      only staged:      $(grep -Fxv -f "$TMP/client-conffiles" "$TMP/client-etc" | tr '\n' ' ')"
    echo "      only in conffiles:$(grep -Fxv -f "$TMP/client-etc" "$TMP/client-conffiles" | tr '\n' ' ')"
    FAIL=1
fi

# The launch snippets belong to the CLIENT's drop-in directory. tasks.d
# is the server's (Debian's tasks.cfg reads it, and reads the client's
# list too), so a snippet there runs twice on a combined host - that is
# what this guards against.
# temp is missing on purpose - see the collision check further down.
for snippet in smart la memory disk opkg wifi if_link lxc claude systemd bcache btrfs procs dnf; do
    grep -qx "/etc/xymon/clientlaunch.d/$snippet.cfg" "$TMP/client-paths" || {
        echo "FAIL: $snippet snippet is not staged into clientlaunch.d"
        FAIL=1
    }
done
if grep -q "^/etc/xymon/tasks\.d/" "$TMP/client-paths"; then
    echo "FAIL: client package still installs into the server's tasks.d"
    FAIL=1
else
    echo "ok:   launch snippets go to clientlaunch.d, nothing into tasks.d"
fi

# dpkg refuses two packages claiming one path, so neither package may ship
# a drop-in name a stock package owns (temp ships as documentation). Names
# from Ubuntu 24.04 (hobbit-plugins 20230301, xymon/xymon-client
# 4.3.30-2ubuntu0.1); update them for a newer hobbit-plugins. tasks.d ships
# empty and nobody ships rrddefinitions.d.
CLIENTLAUNCH_TAKEN="apt backuppc cciss cntrk dirtyetc dirtyvcs dnsq entropy
ipmi kern libs mailman mdstat megaraid misc mq net netstats ntpq postgres
sftbnc temp yum"
GRAPHS_TAKEN="entropy mq netstats ntpq pgbouncer postgres temp"
XYMONSERVER_TAKEN="conn6 entropy ircbot netstats ntpq pgbouncer postgres temp"
RRDDEFINITIONS_TAKEN=""
TASKS_TAKEN=""

# /etc/sudoers.d is shared in exactly the same way, and it is not one of
# Xymon's drop-in directories, so it gets its own list. hobbit-plugins
# ships /etc/sudoers.d/xymon there (lsof, debsums, smartctl, backuppc,
# mailman, ...) - which is why our file is named after the package.
SUDOERS_TAKEN="xymon"

cat "$TMP/client-paths" "$TMP/server-paths" > "$TMP/all-paths"
if [ ! -s "$TMP/client-paths" ] || [ ! -s "$TMP/server-paths" ]; then
    echo "FAIL: staged path lists are empty - the collision check below is vacuous"
    FAIL=1
fi
collisions=0
for name in $SUDOERS_TAKEN; do
    if grep -qx "/etc/sudoers.d/$name" "$TMP/all-paths"; then
        echo "FAIL: ships /etc/sudoers.d/$name, which a stock package owns"
        FAIL=1
    fi
done
for dropin in clientlaunch.d graphs.d xymonserver.d rrddefinitions.d tasks.d; do
    case "$dropin" in
        clientlaunch.d)    names=$CLIENTLAUNCH_TAKEN ;;
        graphs.d)          names=$GRAPHS_TAKEN ;;
        xymonserver.d)     names=$XYMONSERVER_TAKEN ;;
        rrddefinitions.d)  names=$RRDDEFINITIONS_TAKEN ;;
        tasks.d)           names=$TASKS_TAKEN ;;
    esac
    for name in $names; do
        if grep -qx "/etc/xymon/$dropin/$name.cfg" "$TMP/all-paths"; then
            echo "FAIL: ships /etc/xymon/$dropin/$name.cfg, which a stock package owns"
            FAIL=1
            collisions=1
        fi
    done
done
[ "$collisions" -eq 0 ] &&
    echo "ok:   claims no drop-in file name a stock Ubuntu/Debian package owns"

# ... and the files it does not install must still be shipped as docs,
# otherwise the manual step in the README has nothing to copy.
doc=temp/clientlaunch.d/temp.cfg
if [ -f "$PKGSTAGE$DOCROOT/$doc" ]; then
    echo "ok:   client package documents $doc"
else
    echo "FAIL: client package does not ship $doc as documentation"
    FAIL=1
fi
for doc in "temp/xymonserver.d/temp.cfg" "temp/graphs.d/temp.cfg"; do
    if [ -f "$SRVSTAGE$SRVDOC/$doc" ]; then
        echo "ok:   server package documents $doc"
    else
        echo "FAIL: server package does not ship $doc as documentation"
        FAIL=1
    fi
done

# The deb migrates the old tasks.d conffiles; all three maintainer
# scripts must carry the same mv_conffile calls or dpkg leaves the file
# behind (dpkg-maintscript-helper requires the call in each of them).
for script in preinst postinst postrm; do
    n=$(grep -c "mv_conffile" "$REPO/packaging/deb/$script" || true)
    if [ "$n" -ge 1 ]; then
        echo "ok:   deb $script migrates the tasks.d conffiles"
    else
        echo "FAIL: deb $script has no mv_conffile call"
        FAIL=1
    fi
done
overlap=$(grep -Fxf "$TMP/client-paths" "$TMP/server-paths" || true)
if [ -z "$overlap" ]; then
    echo "ok:   client and server package share no file path in /etc/xymon"
else
    echo "FAIL: client and server package both ship: $(echo "$overlap" | tr '\n' ' ')"
    FAIL=1
fi

# The server package does not edit the stock Xymon configs; its
# post-install tells the admin which drop-in directory is not read yet.
# Debian wires up xymonserver.d and graphs.d (via the include files its
# init script regenerates in /var/run/xymon), but its rrddefinitions.cfg
# reads no rrddefinitions.d - so exactly one TODO is the expected outcome there.
SRVPOSTINST="$REPO/packaging/deb-server/postinst"

XYMONETC="$TMP/xymonetc-debian"
mkdir -p "$XYMONETC"
printf 'TEST2RRD="x"\ninclude /var/run/xymon/xymonserver-include.cfg\n' \
    > "$XYMONETC/xymonserver.cfg"
printf '[la]\ninclude /var/run/xymon/graphs-include.cfg\n' > "$XYMONETC/graphs.cfg"
printf '[default]\n\tRRA:AVERAGE:0.5:1:576\n' > "$XYMONETC/rrddefinitions.cfg"
out=$(XYMONETCDIR="$XYMONETC" $TESTSH "$SRVPOSTINST" configure)
expect "$out" 'ok: +xymonserver\.cfg reads' "postinst: Debian xymonserver.d wiring detected"
expect "$out" 'ok: +graphs\.cfg reads' "postinst: Debian graphs.d wiring detected"
expect "$out" 'TODO: +rrddefinitions\.cfg does not read' \
    "postinst: missing rrddefinitions.d reported"
expect "$out" 'optional directory .*/rrddefinitions\.d' \
    "postinst: prints the line to add for rrddefinitions.d"
expect "$out" 'BEFORE their first data arrives' \
    "postinst: rrddefinitions.d must precede the first RRD file"
expect "$out" 'service xymon restart' "postinst: asks for a restart"

# The client post-install reports the 0.20.0 config move only on an
# upgrade from before it: on a first install ($2 empty) nothing moved.
CLIPOSTINST="$REPO/packaging/deb/postinst"
out=$(DPKG_MAINTSCRIPT_NAME="" $TESTSH "$CLIPOSTINST" configure "")
expect_not "$out" 'has moved your files' \
    "deb postinst: no move notice on a first install"
expect "$out" 'configuration in /etc/xymon/my-xymon-extensions/' \
    "deb postinst: first install names the config directory"
# BusyBox has a dpkg applet without --compare-versions; probe the feature.
if dpkg --compare-versions 1 lt 2 >/dev/null 2>&1; then
    out=$(DPKG_MAINTSCRIPT_NAME="" $TESTSH "$CLIPOSTINST" configure 0.19.0-1)
    expect "$out" 'has moved your files' \
        "deb postinst: move notice on an upgrade from 0.19.0"
    out=$(DPKG_MAINTSCRIPT_NAME="" $TESTSH "$CLIPOSTINST" configure 0.24.1-1)
    expect_not "$out" 'has moved your files' \
        "deb postinst: no move notice on an upgrade from 0.20.0 or later"
else
    echo "skip: deb postinst upgrade notice (no dpkg --compare-versions)"
fi

# A Xymon that reads none of the three: three TODOs, no crash.
XYMONETC="$TMP/xymonetc-bare"
mkdir -p "$XYMONETC"
printf 'TEST2RRD="x"\n' > "$XYMONETC/xymonserver.cfg"
out=$(XYMONETCDIR="$XYMONETC" $TESTSH "$SRVPOSTINST" configure)
expect "$out" 'TODO: +xymonserver\.cfg does not read' \
    "postinst: unwired xymonserver.d reported"
expect "$out" 'TODO: +graphs\.cfg does not read' \
    "postinst: missing graphs.cfg reported"
expect_not "$out" ' ok: ' "postinst: nothing reported as wired up"

# The sudo rule the package now installs is only as safe as the helper's
# path: if xymon can write the helper or any directory above it, the rule
# is a root shell rather than a read-only PLC query. The walk necessarily
# reports $TMP's own world-writable parent (/tmp is 1777), so assert on
# the fixture paths themselves, never on the presence of a warning.
mkdir -p "$TMP/helper-safe" "$TMP/helper-unsafe"
: > "$TMP/helper-safe/powerline-read.sh"
: > "$TMP/helper-unsafe/powerline-read.sh"
chmod 0755 "$TMP/helper-safe" "$TMP/helper-safe/powerline-read.sh"
chmod 0757 "$TMP/helper-unsafe/powerline-read.sh"

out=$(XYMONETCDIR="$TMP/xymonetc-debian" \
    POWERLINEHELPER="$TMP/helper-unsafe/powerline-read.sh" \
    $TESTSH "$SRVPOSTINST" configure)
# Anchored on the indented LIST entries: the WARN header names the helper
# too, whether or not the helper itself is the offending component.
expect "$out" "^ +.*helper-unsafe/powerline-read\.sh$" \
    "postinst: a world-writable helper is listed"
expect "$out" 'turns a' "postinst: says what the consequence is"

out=$(XYMONETCDIR="$TMP/xymonetc-debian" \
    POWERLINEHELPER="$TMP/helper-safe/powerline-read.sh" \
    $TESTSH "$SRVPOSTINST" configure)
expect_not "$out" "^ +.*helper-safe/powerline-read\.sh$" \
    "postinst: a correctly owned helper is not listed"

# Whatever the helper looks like, the rule's own state is always stated:
# the file exists after install, and it does nothing until uncommented.
expect "$out" '/etc/sudoers\.d/my-xymon-extensions-server' \
    "postinst: names the installed sudo rule"
expect "$out" 'COMMENTED OUT' "postinst: says the rule is not granted yet"

# Any other dpkg action must be a no-op.
out=$(XYMONETCDIR="$TMP/xymonetc-bare" $TESTSH "$SRVPOSTINST" abort-upgrade 1.0)
expect_not "$out" '.' "postinst: silent for actions other than configure"

# --- config migration on upgrade --------------------------------------
# 0.20.0 moved the config files into etc/my-xymon-extensions/. The runtime
# fallback to etc/<name>.cfg never helps a package upgrade: the package also
# installs the new default, and the new file wins. So rpm, FreeBSD and opkg
# move an edited old file in their install scripts (the deb uses
# mv_conffile). Each script is run here against a fake root.
echo "--- config migration ---"
# libvirt, nfsserver and nfsclient have no pre-0.20.0 config to migrate.
sed -n '/\/libvirt\.cfg$/d; /\/nfsserver\.cfg$/d; /\/nfsclient\.cfg$/d; s|^/etc/xymon/my-xymon-extensions/\(.*\)\.cfg$|\1|p' "$TMP/client-etc" \
    | sort > "$TMP/cfg-names"
cfglist() { # cfglist FILE - config names of every "for cfg in" loop in FILE
    awk '/for cfg in/ { on = 1; sub(/.*for cfg in/, "") }
         on { line = $0; sub(/;.*/, "", line); gsub(/\\/, "", line)
              n = split(line, w, " "); for (i = 1; i <= n; i++) print w[i] }
         on && /; do/ { on = 0 }' "$1" | sort | uniq
}
for f in packaging/rpm/my-xymon-extensions.spec packaging/freebsd/post-install \
    packaging/opkg/preinst packaging/opkg/postinst; do
    if cfglist "$REPO/$f" | cmp -s - "$TMP/cfg-names"; then
        echo "ok:   $f migrates exactly the installed config files"
    else
        echo "FAIL: $f and stage.sh disagree about the config files"
        FAIL=1
    fi
done

# opkg: preinst stashes, opkg unpacks, postinst moves.
OPKGROOT="$TMP/opkgroot"
OE="$OPKGROOT/etc/xymon-standalone"
opkg_unpack() { mkdir -p "$OE/my-xymon-extensions" && echo default > "$OE/my-xymon-extensions/la.cfg"; }
rm -rf "$OPKGROOT"; mkdir -p "$OE"
echo edited > "$OE/la.cfg"
IPKG_INSTROOT="$OPKGROOT" $TESTSH "$REPO/packaging/opkg/preinst"
opkg_unpack
out=$(IPKG_INSTROOT="$OPKGROOT" $TESTSH "$REPO/packaging/opkg/postinst")
if [ "$(cat "$OE/my-xymon-extensions/la.cfg")" = edited ] &&
   [ "$(cat "$OE/my-xymon-extensions/la.cfg-opkg")" = default ] &&
   [ ! -e "$OE/la.cfg" ] && [ ! -e "$OE/.cfg-migrate" ]; then
    echo "ok:   opkg: an edited pre-0.20.0 config replaces the new default"
else
    echo "FAIL: opkg: edited config not migrated"
    FAIL=1
fi
expect "$out" 'moved your .*la\.cfg' "opkg: postinst reports the move"
# An old file opkg's status still records as installed unchanged is not
# stashed: opkg deletes it and the new default stays without -opkg.
# One whose checksum differs is migrated as before.
if command -v sha256sum >/dev/null 2>&1; then
    rm -rf "$OPKGROOT"; mkdir -p "$OE" "$OPKGROOT/usr/lib/opkg"
    echo olddefault > "$OE/la.cfg"
    echo edited > "$OE/memory.cfg"
    sum=$(echo olddefault | sha256sum); sum=${sum%% *}
    other=$(echo edited | sha256sum); other=${other%% *}
    {
        # another package's entry must not count for ours
        printf 'Package: other\nConffiles:\n /etc/xymon-standalone/memory.cfg %s\n\n' "$other"
        printf 'Package: my-xymon-extensions\nVersion: 0.18.0-1\nConffiles:\n'
        printf ' /etc/xymon-standalone/la.cfg %s\n' "$sum"
        printf ' /etc/xymon-standalone/memory.cfg %s\n\n' "$sum"
    } > "$OPKGROOT/usr/lib/opkg/status"
    IPKG_INSTROOT="$OPKGROOT" $TESTSH "$REPO/packaging/opkg/preinst"
    rm -f "$OE/la.cfg" "$OE/memory.cfg"     # opkg: obsolete files
    opkg_unpack; echo default > "$OE/my-xymon-extensions/memory.cfg"
    out=$(IPKG_INSTROOT="$OPKGROOT" $TESTSH "$REPO/packaging/opkg/postinst")
    if [ "$(cat "$OE/my-xymon-extensions/la.cfg")" = default ] &&
       [ ! -e "$OE/my-xymon-extensions/la.cfg-opkg" ] &&
       [ "$(cat "$OE/my-xymon-extensions/memory.cfg")" = edited ] &&
       [ "$(cat "$OE/my-xymon-extensions/memory.cfg-opkg")" = default ]; then
        echo "ok:   opkg: an unchanged old default gives way to the new one"
    else
        echo "FAIL: opkg: unchanged old default not told apart from an edited one"
        FAIL=1
    fi
    expect_not "$out" 'moved your .*la\.cfg' "opkg: no move reported for an unchanged default"
    expect "$out" 'moved your .*memory\.cfg' "opkg: an edited file is still moved"
else
    echo "skip: opkg unchanged-default detection (no sha256sum)"
fi
# Already upgraded to 0.20.0-0.23.0 and the new file edited since: keep both.
rm -rf "$OPKGROOT"; mkdir -p "$OE/my-xymon-extensions"
echo edited > "$OE/la.cfg"; echo mine > "$OE/my-xymon-extensions/la.cfg"
IPKG_INSTROOT="$OPKGROOT" $TESTSH "$REPO/packaging/opkg/preinst"
out=$(IPKG_INSTROOT="$OPKGROOT" $TESTSH "$REPO/packaging/opkg/postinst")
if [ "$(cat "$OE/my-xymon-extensions/la.cfg")" = mine ] && [ -f "$OE/la.cfg" ]; then
    echo "ok:   opkg: an existing new config is never overwritten"
else
    echo "FAIL: opkg: existing new config overwritten"
    FAIL=1
fi
expect "$out" 'WARNING: .*la\.cfg' "opkg: both files present is reported"

# FreeBSD: the new file may be replaced while it equals its .sample.
BSDROOT="$TMP/bsdroot"
BE="$BSDROOT/www/xymon/client/etc"
rm -rf "$BSDROOT"; mkdir -p "$BE/my-xymon-extensions"
echo edited > "$BE/la.cfg"
echo default > "$BE/my-xymon-extensions/la.cfg"
echo default > "$BE/my-xymon-extensions/la.cfg.sample"
echo default > "$BE/memory.cfg"; echo default > "$BE/memory.cfg.sample"
out=$(PKG_PREFIX="$BSDROOT" $TESTSH "$REPO/packaging/freebsd/post-install")
if [ "$(cat "$BE/my-xymon-extensions/la.cfg")" = edited ] && [ ! -e "$BE/la.cfg" ] &&
   [ ! -e "$BE/memory.cfg" ] && [ ! -e "$BE/my-xymon-extensions/memory.cfg" ]; then
    echo "ok:   FreeBSD: edited config migrated, unmodified one removed"
else
    echo "FAIL: FreeBSD: config migration"
    FAIL=1
fi
echo edited > "$BE/la.cfg"; echo mine > "$BE/my-xymon-extensions/la.cfg"
out=$(PKG_PREFIX="$BSDROOT" $TESTSH "$REPO/packaging/freebsd/post-install")
expect "$out" 'WARNING: .*la\.cfg' "FreeBSD: an edited new config is kept"
[ "$(cat "$BE/my-xymon-extensions/la.cfg")" = mine ] || {
    echo "FAIL: FreeBSD: edited new config overwritten"; FAIL=1; }

# rpm: the scriptlets, extracted from the spec with its macros resolved.
# rpm itself is replaced by a stub that prints the "rpm -V" answer.
RPMROOT="$TMP/rpmroot"
RE="$RPMROOT/client/etc"
scriptlet() { # scriptlet NAME OUT
    awk -v want="%$1" '/^%/ { on = ($1 == want); next } on' "$SPEC_FILE" \
        | sed -e "s|%{xymonhome}|$RPMROOT/client|g" \
              -e "s|%{_localstatedir}|$RPMROOT/var|g" \
              -e "s|%{_sysconfdir}|$RPMROOT/etc|g" \
              -e "s|%{_libexecdir}|/usr/libexec|g" \
              -e "s|%{name}|my-xymon-extensions|g" > "$2"
}
SPEC_FILE="$REPO/packaging/rpm/my-xymon-extensions.spec"
scriptlet pre "$TMP/rpm-pre"
scriptlet posttrans "$TMP/rpm-posttrans"
mkdir -p "$TMP/rpmstub"
printf '#!/bin/sh\ncat "%s" 2>/dev/null\n' "$TMP/rpm-verify" > "$TMP/rpmstub/rpm"
chmod 0755 "$TMP/rpmstub/rpm"
rpm_upgrade() { # rpm_upgrade - pre, then what rpm does to la.cfg, then posttrans
    PATH="$TMP/rpmstub:$PATH" $TESTSH "$TMP/rpm-pre" 2
    if [ -f "$RE/la.cfg" ]; then mv "$RE/la.cfg" "$RE/la.cfg.rpmsave"; fi
    [ -f "$RE/my-xymon-extensions/la.cfg" ] || echo default > "$RE/my-xymon-extensions/la.cfg"
    PATH="$TMP/rpmstub:$PATH" $TESTSH "$TMP/rpm-posttrans" 2
}
# Upgrade from 0.19.0: the edited old file becomes la.cfg.rpmsave.
rm -rf "$RPMROOT"; mkdir -p "$RE/my-xymon-extensions"; : > "$TMP/rpm-verify"
echo edited > "$RE/la.cfg"
out=$(rpm_upgrade)
if [ "$(cat "$RE/my-xymon-extensions/la.cfg")" = edited ] &&
   [ "$(cat "$RE/my-xymon-extensions/la.cfg.rpmnew")" = default ] &&
   [ ! -e "$RE/la.cfg.rpmsave" ] && [ ! -e "$RPMROOT/var/lib/rpm-state/my-xymon-extensions" ]; then
    echo "ok:   rpm: the .rpmsave of an edited config replaces the new default"
else
    echo "FAIL: rpm: edited config not migrated"
    FAIL=1
fi
# Upgrade from 0.20.0-0.23.0, new file untouched according to rpm -V.
rm -rf "$RPMROOT"; mkdir -p "$RE/my-xymon-extensions"; : > "$TMP/rpm-verify"
echo edited > "$RE/la.cfg.rpmsave"; echo default > "$RE/my-xymon-extensions/la.cfg"
out=$(rpm_upgrade)
if [ "$(cat "$RE/my-xymon-extensions/la.cfg")" = edited ]; then
    echo "ok:   rpm: a host already on 0.20.0+ is repaired"
else
    echo "FAIL: rpm: host already on 0.20.0+ not repaired"
    FAIL=1
fi
# Same, but rpm -V reports the new file as modified: never overwrite it.
rm -rf "$RPMROOT"; mkdir -p "$RE/my-xymon-extensions"
echo "S.5....T.  c $RE/my-xymon-extensions/la.cfg" > "$TMP/rpm-verify"
echo edited > "$RE/la.cfg.rpmsave"; echo mine > "$RE/my-xymon-extensions/la.cfg"
out=$(rpm_upgrade)
expect "$out" 'WARNING: .*la\.cfg' "rpm: both files edited is reported"
[ "$(cat "$RE/my-xymon-extensions/la.cfg")" = mine ] || {
    echo "FAIL: rpm: edited new config overwritten"; FAIL=1; }

# rpm post: the launch snippets are dead weight until clientlaunch.cfg
# reads the drop-in directory - and a Xymon client compiled by hand
# ships a clientlaunch.cfg without that line. The scriptlet must say so
# (it never edits the file) and stay quiet once the line is there.
scriptlet post "$TMP/rpm-post"
rm -rf "$RPMROOT"; mkdir -p "$RE/clientlaunch.d"
# shellcheck disable=SC2016  # the literal text of a clientlaunch.cfg
printf '[client]\n\tCMD $XYMONCLIENTHOME/bin/xymonclient.sh\n\tINTERVAL 5m\n' \
    > "$RE/clientlaunch.cfg"
cp "$RE/clientlaunch.cfg" "$TMP/clientlaunch.before"
out=$($TESTSH "$TMP/rpm-post" 1)
expect "$out" '^ TODO: clientlaunch\.cfg does not read the drop-in directory' \
    "rpm post: a clientlaunch.cfg without the directory line is reported"
expect "$out" "^   directory $RE/clientlaunch\\.d\$" \
    "rpm post: prints the line to add, with the real path"
if cmp -s "$RE/clientlaunch.cfg" "$TMP/clientlaunch.before"; then
    echo "ok:   rpm post: clientlaunch.cfg itself is left alone"
else
    echo "FAIL: rpm post edited clientlaunch.cfg"
    FAIL=1
fi
echo "directory $RE/clientlaunch.d" >> "$RE/clientlaunch.cfg"
out=$($TESTSH "$TMP/rpm-post" 1)
expect_not "$out" 'TODO' "rpm post: quiet once clientlaunch.cfg reads the directory"
expect "$out" 'The "dnf" extension is active out of the box' \
    "rpm post: announces the dnf extension"
rm -f "$RE/clientlaunch.cfg"
out=$($TESTSH "$TMP/rpm-post" 1)
expect_not "$out" 'TODO' "rpm post: no claim about a clientlaunch.cfg that does not exist"

# Server and client from one source build ($XYMONTOPDIR/server and
# $XYMONTOPDIR/client): the server's tasks.cfg starts the client, and
# clientlaunch.cfg is never read. The line belongs into tasks.cfg.
RS="$RPMROOT/server/etc"
mkdir -p "$RS" "$RPMROOT/client/bin"
rs_real=$(cd "$RS" && pwd -P)
# shellcheck disable=SC2016  # the literal text of a clientlaunch.cfg
printf '[client]\n\tCMD $XYMONCLIENTHOME/bin/xymonclient.sh\n' > "$RE/clientlaunch.cfg"
printf 'XYMONSERVERROOT="%s"\nXYMONCLIENTHOME="%s/client"\t\t# client\n' \
    "$RPMROOT" "$RPMROOT" > "$RS/xymonserver.cfg"
rpm_tasks() { # rpm_tasks CMD [extra line] - a tasks.cfg like the source build's
    printf '[xymond]\n\tCMD xymond\n\n[xymonclient]\n\tENVFILE %s/client/etc/xymonclient.cfg\n\tNEEDS xymond\n\tCMD %s\n\tINTERVAL 5m\n%s\n\n# Include add-on modules.\ndirectory %s/server/etc/tasks.d\n' \
        "$RPMROOT" "$1" "${2:-}" "$RPMROOT" > "$RS/tasks.cfg"
}
rpm_tasks "$RPMROOT/client/bin/xymonclient.sh"
cp "$RS/tasks.cfg" "$TMP/tasks.before"
cp "$RE/clientlaunch.cfg" "$TMP/clientlaunch.before"
out=$($TESTSH "$TMP/rpm-post" 1)
expect "$out" '^ TODO: on this host the Xymon SERVER starts the client' \
    "rpm post: a server tasks.cfg that starts this client is detected"
expect "$out" "^   $rs_real/tasks\\.cfg\$" "rpm post: names tasks.cfg with its real path"
expect "$out" "^   directory $RE/clientlaunch\\.d\$" \
    "rpm post: the line for tasks.cfg points at the client's clientlaunch.d"
expect "$out" 'not into both files' "rpm post: warns against the line in both files"
expect_not "$out" 'TODO: clientlaunch\.cfg' \
    "rpm post: no advice for a clientlaunch.cfg nothing reads"
if cmp -s "$RS/tasks.cfg" "$TMP/tasks.before" &&
   cmp -s "$RE/clientlaunch.cfg" "$TMP/clientlaunch.before"; then
    echo "ok:   rpm post: tasks.cfg and clientlaunch.cfg are left alone"
else
    echo "FAIL: rpm post edited tasks.cfg or clientlaunch.cfg"
    FAIL=1
fi
echo "directory $RE/clientlaunch.d" >> "$RE/clientlaunch.cfg"
out=$($TESTSH "$TMP/rpm-post" 1)
expect "$out" '^ TODO: on this host the Xymon SERVER' \
    "rpm post: the line in clientlaunch.cfg does not help on a combined host"
expect "$out" '^ NOTE: .*clientlaunch\.cfg$' "rpm post: the line in clientlaunch.cfg is pointed out"
# stackio treats variables literally; a similarly named directory is
# not the packaged one either, even if it exists.
mkdir -p "$RE/clientlaunch.d.old"
# shellcheck disable=SC2016
printf 'directory $XYMONCLIENTHOME/etc/clientlaunch.d\ndirectory %s/clientlaunch.d.old\n' "$RE" >> "$RS/tasks.cfg"
out=$($TESTSH "$TMP/rpm-post" 1)
expect "$out" '^ TODO: on this host the Xymon SERVER' "rpm post: wrong drop-in paths still need a TODO"
echo "optional directory ../../client/etc/clientlaunch.d/" >> "$RS/tasks.cfg"
out=$($TESTSH "$TMP/rpm-post" 1)
expect_not "$out" 'TODO' "rpm post: quiet once tasks.cfg reads the directory"
expect "$out" '^ NOTE: ' "rpm post: still asks to drop the second copy of the line"
cp "$TMP/clientlaunch.before" "$RE/clientlaunch.cfg"
out=$($TESTSH "$TMP/rpm-post" 1)
expect_not "$out" '^ (TODO|NOTE): ' "rpm post: silent with the line in tasks.cfg only"
# shellcheck disable=SC2016  # $XYMONCLIENTHOME as written in tasks.cfg
rpm_tasks '$XYMONCLIENTHOME/bin/xymonclient.sh'
out=$($TESTSH "$TMP/rpm-post" 1)
expect "$out" '^ TODO: on this host the Xymon SERVER' \
    "rpm post: \$XYMONCLIENTHOME in tasks.cfg is resolved through xymonserver.cfg"
rpm_tasks "$RPMROOT/client/bin/xymonclient.sh" '	DISABLED'
out=$($TESTSH "$TMP/rpm-post" 1)
expect "$out" '^ TODO: clientlaunch\.cfg does not read' \
    "rpm post: a disabled client task leaves clientlaunch.cfg in charge"
rpm_tasks "$RPMROOT/client/bin/xymonclient.sh"
printf '[xymonclient]\nDISABLED # managed by a separate launcher\n' >> "$RS/tasks.cfg"
out=$($TESTSH "$TMP/rpm-post" 1)
expect "$out" '^ TODO: clientlaunch\.cfg does not read' \
    "rpm post: a later section can disable the same server task"
rpm_tasks "/opt/other/client/bin/xymonclient.sh"
out=$($TESTSH "$TMP/rpm-post" 1)
expect "$out" '^ TODO: clientlaunch\.cfg does not read' \
    "rpm post: a server that starts another client changes nothing here"
expect_not "$out" 'Xymon SERVER starts' "rpm post: ... and is not mentioned"
rm -rf "$RPMROOT/server"

# dnf: the shared snippet ships disabled (deb and FreeBSD hosts have no
# dnf), and the rpm - the one package whose hosts all have dnf - enables
# it at build time. Run that step of the spec against the staged file.
DNFSNIPPET="$REPO/packaging/common/clientlaunch.d/dnf.cfg"
if grep -q '^    DISABLED$' "$DNFSNIPPET"; then
    echo "ok:   the shared dnf snippet ships disabled"
else
    echo "FAIL: packaging/common/clientlaunch.d/dnf.cfg is not disabled"
    FAIL=1
fi
mkdir -p "$TMP/rpm-buildroot$RPMROOT/client/etc/clientlaunch.d"
cp "$DNFSNIPPET" "$TMP/rpm-buildroot$RPMROOT/client/etc/clientlaunch.d/dnf.cfg"
awk '/^%install/ { on = 1; next } /^%/ { on = 0 } on && /^dnfsnippet=/ { take = 1 } on && take' \
    "$SPEC_FILE" | sed -e "s|%{buildroot}|$TMP/rpm-buildroot|g" \
        -e "s|%{xymonhome}|$RPMROOT/client|g" > "$TMP/rpm-install-dnf"
if $TESTSH -e "$TMP/rpm-install-dnf" &&
   grep -q '^\[dnf\]$' "$TMP/rpm-buildroot$RPMROOT/client/etc/clientlaunch.d/dnf.cfg" &&
   ! grep -q 'DISABLED$' "$TMP/rpm-buildroot$RPMROOT/client/etc/clientlaunch.d/dnf.cfg"; then
    echo "ok:   the rpm build enables the dnf task"
else
    echo "FAIL: the rpm build does not enable the dnf task"
    FAIL=1
fi
# A second run finds no DISABLED line and has to fail the build rather
# than ship whatever is there.
if $TESTSH -e "$TMP/rpm-install-dnf" 2>/dev/null; then
    echo "FAIL: the rpm build step accepts a snippet without DISABLED line"
    FAIL=1
else
    echo "ok:   the rpm build fails if the snippet has no DISABLED line"
fi

# claude: the rpm moves the sudo helper out of ext/ into a root-only
# directory and makes that the default of claude.sh. Run that step of
# %install against copies of the two scripts.
CB="$TMP/rpm-buildroot-claude"
rm -rf "$CB"; mkdir -p "$CB$RPMROOT/client/ext"
cp "$REPO/extensions/claude/claude.sh" "$REPO/extensions/claude/claude-expiry.sh" \
    "$CB$RPMROOT/client/ext/"
awk '/^%install/ { on = 1; next } /^%/ { on = 0 }
     on && /^claudehelper=/ { take = 1 } on && take && /^$/ { exit } on && take' \
    "$SPEC_FILE" | sed -e "s|%{buildroot}|$CB|g" -e "s|%{xymonhome}|$RPMROOT/client|g" \
        -e "s|%{_libexecdir}|/usr/libexec|g" -e "s|%{name}|my-xymon-extensions|g" \
    > "$TMP/rpm-install-claude"
# shellcheck disable=SC2016  # literal shell text in claude.sh
if $TESTSH -e "$TMP/rpm-install-claude" &&
   [ -x "$CB/usr/libexec/my-xymon-extensions/claude-expiry.sh" ] &&
   [ ! -e "$CB$RPMROOT/client/ext/claude-expiry.sh" ] &&
   [ -x "$CB$RPMROOT/client/ext/claude.sh" ] &&
   grep -q '^CLAUDE_HELPER="${CLAUDE_HELPER:-/usr/libexec/my-xymon-extensions/claude-expiry\.sh}"' \
       "$CB$RPMROOT/client/ext/claude.sh"; then
    echo "ok:   rpm: the claude helper moves to libexec and becomes the default"
else
    echo "FAIL: rpm: claude helper not moved to libexec, or claude.sh default not set"
    FAIL=1
fi
if grep -qx '%{_libexecdir}/%{name}/claude-expiry.sh' "$SPEC_FILE" &&
   ! grep -q '^%{xymonhome}/ext/claude-expiry\.sh' "$SPEC_FILE"; then
    echo "ok:   rpm %files: the claude helper is packaged in libexec only"
else
    echo "FAIL: rpm %files: claude helper path"
    FAIL=1
fi
# The step must fail rather than ship a claude.sh it could not change.
cp "$REPO/extensions/claude/claude-expiry.sh" "$CB$RPMROOT/client/ext/"
if $TESTSH -e "$TMP/rpm-install-claude" 2>/dev/null; then
    echo "FAIL: the rpm build step accepts a claude.sh without the expected default"
    FAIL=1
else
    echo "ok:   the rpm build fails if claude.sh has no empty CLAUDE_HELPER default"
fi
# With the default replaced, claude.sh uses the libexec helper; an
# explicit CLAUDE_HELPER still wins.
# shellcheck disable=SC2016  # literal shell text in claude.sh
sed 's|^CLAUDE_HELPER="${CLAUDE_HELPER:-}"|CLAUDE_HELPER="${CLAUDE_HELPER:-/nonexistent/claude-expiry.sh}"|' \
    "$REPO/extensions/claude/claude.sh" > "$TMP/claude-libexec.sh"
# shellcheck disable=SC2086
out=$(CLAUDE_HELPER='' CLAUDE_CFG=/dev/null XYMONHOME='' $TESTSH "$TMP/claude-libexec.sh" 2>&1)
expect "$out" 'claude-expiry\.sh not found' \
    "claude.sh with the rpm default looks only at that path"

# temp: stage.sh ships the launch snippet as documentation only
# (hobbit-plugins owns clientlaunch.d/temp.cfg on Debian); the rpm
# copies it into place. Run that step of %install.
TB="$TMP/rpm-buildroot-temp"
rm -rf "$TB"; mkdir -p "$TB/usr/share/doc/my-xymon-extensions/temp/clientlaunch.d" \
    "$TB$RPMROOT/client/etc/clientlaunch.d"
cp "$REPO/packaging/common/clientlaunch.d/temp.cfg" "$TB/usr/share/doc/my-xymon-extensions/temp/clientlaunch.d/"
awk '/^%install/ { on = 1; next } /^%/ { on = 0 }
     on && /^tempsnippet=/ { take = 1 } on && take && /^$/ { exit } on && take' \
    "$SPEC_FILE" | sed -e "s|%{buildroot}|$TB|g" -e "s|%{xymonhome}|$RPMROOT/client|g" \
        -e "s|%{_docdir}|/usr/share/doc|g" -e "s|%{name}|my-xymon-extensions|g" \
    > "$TMP/rpm-install-temp"
if $TESTSH -e "$TMP/rpm-install-temp" &&
   cmp -s "$REPO/packaging/common/clientlaunch.d/temp.cfg" \
       "$TB$RPMROOT/client/etc/clientlaunch.d/temp.cfg" &&
   grep -qx '%config(noreplace) %{xymonhome}/etc/clientlaunch.d/temp.cfg' "$SPEC_FILE"; then
    echo "ok:   rpm: the temp launch snippet is installed (EL has no hobbit-plugins)"
else
    echo "FAIL: rpm: the temp launch snippet is not installed"
    FAIL=1
fi
if grep -v '^share/doc/' "$REPO/packaging/freebsd/pkg-plist" | grep -q 'clientlaunch.d/temp.cfg'; then
    echo "FAIL: FreeBSD: the temp launch snippet must stay documentation (no hwmon there)"
    FAIL=1
else
    echo "ok:   FreeBSD ships the temp launch snippet as documentation only"
fi

# rpm post: a sudo rule must not name a script the xymon user can
# replace. The test's client directory belongs to whoever runs the
# suite: as root, a group-writable ext/ must be reported and a 0755 one
# not; as anyone else, both are reported (not root's).
scriptlet post "$TMP/rpm-post"
rm -rf "$RPMROOT"; mkdir -p "$RPMROOT/client/ext" "$RPMROOT/etc/sudoers.d"
chmod 0755 "$RPMROOT/client" "$RPMROOT/client/ext"
printf 'xymon ALL=(root) NOPASSWD: %s/client/ext/claude-expiry.sh root\n' "$RPMROOT" \
    > "$RPMROOT/etc/sudoers.d/xymon-claude"
printf '#xymon ALL=(root) NOPASSWD: %s/client/ext/x.sh\n' "$RPMROOT" > "$RPMROOT/etc/sudoers.d/commented"
if [ "$(id -u)" -eq 0 ]; then
    out=$($TESTSH "$TMP/rpm-post" 1)
    expect_not "$out" 'WARNING: not only root' "rpm post: silent about a root-owned 0755 client directory"
    chmod 0775 "$RPMROOT/client/ext"
fi
out=$($TESTSH "$TMP/rpm-post" 1)
expect "$out" "^ WARNING: not only root can write to.*$RPMROOT/client/ext" \
    "rpm post: a client directory the xymon user can write is reported"
expect "$out" '/usr/libexec/my-xymon-extensions/claude-expiry\.sh' \
    "rpm post: names the root-owned helper path"
expect "$out" "^   $RPMROOT/etc/sudoers\.d/xymon-claude has a rule naming a path below" \
    "rpm post: names a sudoers file pointing below the client directory"
expect_not "$out" 'sudoers\.d/commented has' "rpm post: commented-out rules are ignored"
expect "$out" "^ NOTE: $RPMROOT/etc/sudoers\\.d/xymon-claude names ext/claude-expiry\\.sh" \
    "rpm post: a claude rule for the old helper path is pointed out"
rm -rf "$RPMROOT"

# A Xymon client compiled by hand is in no rpm database: the dependency
# on the client package must be optional, and build.sh must reject a
# value it does not understand before it builds anything.
if awk '/^%if %\{with clientdep\}/ { guarded = 1; next }
        /^%endif/ { guarded = 0 }
        /^Requires:.*xymonclientpkg/ && !guarded { bad = 1 }
        END { exit bad }' "$SPEC_FILE" &&
   grep -q '^%bcond_without clientdep$' "$SPEC_FILE"; then
    echo "ok:   rpm: the xymon-client dependency can be built out"
else
    echo "FAIL: rpm: Requires on the client package is not guarded by clientdep"
    FAIL=1
fi
out=$(RPM_CLIENTDEP=maybe $TESTSH "$REPO/packaging/rpm/build.sh" 2>&1)
rc=$?
expect "$out" 'RPM_CLIENTDEP must be yes or no' "rpm build: an invalid RPM_CLIENTDEP is rejected"
out2=$(RPM_XYMONHOME=usr/local/xymon $TESTSH "$REPO/packaging/rpm/build.sh" 2>&1)
rc2=$?
expect "$out2" 'RPM_XYMONHOME must be an absolute path' "rpm build: a relative RPM_XYMONHOME is rejected"
if [ "$rc" -ne 0 ] && [ "$rc2" -ne 0 ]; then
    echo "ok:   rpm build: both stop with an error"
else
    echo "FAIL: rpm build: invalid options did not stop the build"
    FAIL=1
fi

# dpkg-maintscript-helper needs its calls in preinst, postinst AND postrm;
# a script left out of the build silently skips half of every migration.
for pkgdir in deb deb-server; do
    for script in preinst postinst postrm prerm; do
        [ -f "$REPO/packaging/$pkgdir/$script" ] || continue
        if grep -q "$script" "$REPO/packaging/$pkgdir/build.sh"; then
            echo "ok:   $pkgdir build ships $script"
        else
            echo "FAIL: packaging/$pkgdir/$script exists but build.sh does not ship it"
            FAIL=1
        fi
    done
done

# The config files document where they are read from.
while IFS= read -r n; do
    if grep -q "etc/$n\.cfg" "$REPO/extensions/$n/$n.cfg" \
        "$REPO/extensions/$n/README.md" "$REPO"/packaging/common/clientlaunch.d/*.cfg; then
        echo "FAIL: $n still documents the pre-0.20.0 path etc/$n.cfg"
        FAIL=1
    fi
done < "$TMP/cfg-names"

# --- release metadata --------------------------------------------------
# Two kinds of drift that stay invisible until a release is built on a
# real host, and that produced exactly one incident each.
#
# The execute bit: a missing one led to a local chmod +x, which made git
# pull refuse to merge and built a .deb from a stale tree. A sourced
# library would be the one exception.
(cd "$REPO" && find . -path ./build -prune -o -path ./.git -prune -o \
    -name '*.sh' -type f -print) | sed 's|^\./||' | sort > "$TMP/shfiles"
notexec=""
while IFS= read -r shfile; do
    [ -x "$REPO/$shfile" ] || notexec="$notexec $shfile"
done < "$TMP/shfiles"
if [ -z "$notexec" ]; then
    echo "ok:   every .sh file is executable"
else
    echo "FAIL: missing the execute bit:$notexec"
    FAIL=1
fi

# The rpm %changelog is the only hand-written version (0.21.0 forgot it).
# Anchored on %changelog: %description lists extensions with "* " too.
SPEC="$REPO/packaging/rpm/my-xymon-extensions.spec"
specver=$(awk '/^%changelog/ { inlog = 1; next }
               inlog && /^\* / { print $NF; exit }' "$SPEC")
wantver="$(cat "$REPO/VERSION")-1"
if [ "$specver" = "$wantver" ]; then
    echo "ok:   newest %changelog entry matches VERSION ($wantver)"
else
    echo "FAIL: VERSION says $wantver, newest %changelog entry is ${specver:-none}"
    FAIL=1
fi

# Replay the libvirt state output through the normal script entry point.
echo "--- libvirt ---"
mkdir -p "${TMP}/libvirt-bin"
ln -s "${TESTDIR}/libvirt/fakevirsh" "${TMP}/libvirt-bin/virsh"
printf '%s\n' 'LIBVIRT_REQUIRED="vm-running"' > "${TMP}/libvirt.cfg"
libvirt_report() {
    # TESTSH can be a shell plus arguments, e.g. "busybox sh".
    # shellcheck disable=SC2086
    PATH="${TMP}/libvirt-bin:${PATH}" MACHINE=testhost XYMON='' XYMSRV='' \
        LIBVIRT_CFG="${TMP}/libvirt.cfg" VIRSH_FIXTURE="$1" \
        $TESTSH "${REPO}/extensions/libvirt/libvirt.sh"
}
output=$(libvirt_report normal)
expect "${output}" '^status testhost\.libvirt green .*1/1 required VMs running; 5 VMs found' 'libvirt: running guest and optional stopped guest'
expect "${output}" '^vm-stopped: shut off \(optional\)$' 'libvirt: optional VM is visible'
expect "${output}" '^vm&lt;&amp;&gt;: suspended \(optional\)$' 'libvirt: names are HTML escaped'
output=$(LIBVIRT_REQUIRED="vm-running vm-stopped vm-paused vm-unknown vm-missing vm-missing" libvirt_report normal)
expect "${output}" '^status testhost\.libvirt red .*1/5 required VMs running' 'libvirt: required guests are deduplicated and must run'
expect "${output}" '^vm-paused: paused \(&red required\)$' 'libvirt: paused is not running'
expect "${output}" '^vm-unknown: state unavailable \(&red required\)$' 'libvirt: missing state for a required VM is red'
expect "${output}" '^vm-missing: missing \(&red required\)$' 'libvirt: missing required VM is red'
output=$(LIBVIRT_REQUIRED="" libvirt_report empty)
expect "${output}" '^status testhost\.libvirt green .*0 VMs found; no required VMs configured' 'libvirt: an empty environment override replaces the configured VM list'
output=$(libvirt_report error)
expect "${output}" '^status testhost\.libvirt red .*libvirt query failed' 'libvirt: failed query is red'
expect "${output}" '^error: Failed to connect to &lt;libvirt&gt; socket$' 'libvirt: query error is included'
output=$(libvirt_report malformed)
expect "${output}" '^status testhost\.libvirt red .*Unexpected output' 'libvirt: malformed results cannot report green'
output=$(LIBVIRT_TIMEOUT=1 libvirt_report timeout)
expect "${output}" '^status testhost\.libvirt red .*timed out after 1s' 'libvirt: timed-out query is red'
expect "$(cat "${PKGSTAGE}/etc/clientlaunch.d/libvirt.cfg")" '^[[:space:]]+DISABLED$' 'libvirt: client launch task ships disabled'
# Both nfsserver tasks ship disabled; the sampler runs on its own, not
# through the measurement wrapper, and must not be cut short by MAXTIME.
for hook in packaging/deb/postinst packaging/rpm/my-xymon-extensions.spec packaging/freebsd/post-install; do
    notice=$(cat "$REPO/$hook")
    expect "$notice" '\[nfsserver\]' "$hook mentions the NFS server task"
    expect "$notice" '\[nfsserver-sampler\]' "$hook mentions the optional byte sampler"
    expect "$notice" 'kernels before 5\.12' "$hook documents the sampler kernel range"
done
nfssnippet="${PKGSTAGE}/etc/clientlaunch.d/nfsserver.cfg"
nfssampler=$(awk '/^\[/ {on = ($0 == "[nfsserver-sampler]")} on' "${nfssnippet}")
expect "$(grep -c '^[[:space:]]*DISABLED$' "${nfssnippet}")" '^2$' 'nfsserver: both launch tasks ship disabled'
# shellcheck disable=SC2016 # the literal $XYMONCLIENTHOME of the snippet
expect "${nfssampler}" '^[[:space:]]+CMD \$XYMONCLIENTHOME/ext/nfsserver-sampler\.sh$' 'nfsserver: the sampler task runs the sampler directly'
expect_not "${nfssampler}" 'MAXTIME|xymonext' 'nfsserver: no MAXTIME and no wrapper for the long-running sampler'
# Xymon's RRDs store a value as unknown when it comes more than 600 s
# after the previous one, and xymonlaunch starts a task up to 5 s after
# its interval: every task runs every 4 minutes, commented-out ones and
# the cron examples of the standalone runner included. Deliberate
# exceptions: the sampler's INTERVAL only restarts the
# long-running process (1m), opkg (6h, the standalone runner's cron
# drives it on OpenWrt) and claude (15m, no graphs).
iv_bad=""
for snip in "$REPO"/packaging/common/clientlaunch.d/*.cfg "$REPO"/extensions/*/server/tasks.d/*.cfg; do
    iv_bad="$iv_bad$(awk -v f="${snip#"$REPO"/}" '/^#?\[/ { s = $0 }
        /^#?[ \t]+INTERVAL / {
            want = "4m"
            if (s ~ /nfsserver-sampler/) want = "1m"
            else if (s ~ /^#?\[opkg\]$/) want = "6h"
            else if (s ~ /^#?\[claude\]$/) want = "15m"
            if ($NF != want) printf " %s:%s", f, $NF
        }' "$snip")"
done
if [ -z "$iv_bad" ]; then
    echo "ok:   every task runs every 4 minutes (sampler 1m, opkg 6h and claude 15m by design)"
else
    echo "FAIL: task intervals other than 4m:$iv_bad"; FAIL=1
fi
cron_bad=$(grep -rhn '^[#[:space:]]*\*/[0-9]* \* \* \* \*' "$REPO/standalone" "$REPO/extensions" "$REPO/packaging/opkg/postinst" |
    grep -v '\*/4 \* \* \* \*' || true)
if [ -z "$cron_bad" ]; then
    echo "ok:   every cron example of the standalone runner runs every 4 minutes"
else
    echo "FAIL: cron examples with another interval: $cron_bad"; FAIL=1
fi
if [ -x "${PKGSTAGE}/ext/nfsserver-sampler.sh" ]; then
    echo "ok:   nfsserver: the sampler is installed executable"
else
    echo "FAIL: nfsserver: the sampler is not installed executable"; FAIL=1
fi

# Use two samples one minute apart, then simulate a counter reset and a stop.
# vdb carries no counters, as libvirt reports a vhost-user disk or a disk
# QEMU has no statistics for; it must not hide the counters of vda.
VIRSH_METRICS="${TMP}/libvirt.metrics"
export VIRSH_METRICS
cat > "${VIRSH_METRICS}" <<'EOF'
Domain: 'vm-running'
  state.state=1
  cpu.time=60000000000
  balloon.rss=2048
  net.count=2
  net.0.name=vnet1
  net.0.rx.bytes=1000
  net.0.tx.bytes=2000
  net.1.name=vnet2
  net.1.rx.bytes=3000
  net.1.tx.bytes=4000
  block.count=2
  block.0.name=vda
  block.0.path=/disk image
  block.0.rd.bytes=100
  block.0.wr.bytes=200
  block.1.name=vdb

Domain: 'vm-diskless'
  state.state=1
  balloon.rss=1024
  block.count=0
EOF
output=$(libvirt_report metrics)
expect "${output}" '^data testhost\.trends$' 'libvirt: metrics go to the native Xymon trends handler'
libvirt_metric() {
    printf '%s\n' "$1" | awk -v section="[libvirt,$2.rrd]" '$0 == section { getline; print $2 }'
}
expect "$(libvirt_metric "${output}" vm-running_rss)" '^2\.000$' 'libvirt: QEMU RSS is in MiB on the first poll'
expect "$(libvirt_metric "${output}" vm-running_cpu)" '^U$' 'libvirt: CPU rate is unknown on the first poll'
expect_not "${output}" '^\[libvirt,vm-diskless_(read|write)\.rrd\]' 'libvirt: no disk series for a VM reporting no block devices'
libvirt_age_state() { # move the saved snapshot one minute into the past
    {
        read -r metric_time metric_boot
        printf '%s %s\n' "$((metric_time - 60))" "${metric_boot}"
        cat
    } < "${TMP}/libvirt.testhost.state" > "${TMP}/libvirt-older"
    mv "${TMP}/libvirt-older" "${TMP}/libvirt.testhost.state"
}
libvirt_age_state
sed -e 's/cpu.time=60000000000/cpu.time=120000000000/' \
    -e 's/rx.bytes=1000/rx.bytes=601000/' -e 's/rx.bytes=3000/rx.bytes=153000/' \
    -e 's/tx.bytes=2000/tx.bytes=200/' -e 's/tx.bytes=4000/tx.bytes=604000/' \
    -e 's/rd.bytes=100/rd.bytes=62914660/' -e 's/wr.bytes=200/wr.bytes=125829320/' \
    "${VIRSH_METRICS}" > "${TMP}/libvirt-newer"
mv "${TMP}/libvirt-newer" "${VIRSH_METRICS}"
output=$(libvirt_report metrics)
expect_rate "cpu : $(libvirt_metric "${output}" vm-running_cpu)" cpu 100 'libvirt: one fully occupied host core is 100 percent'
expect_rate "rx : $(libvirt_metric "${output}" vm-running_rx)" rx 100 'libvirt: network RX sums both interfaces in kbit/s'
expect "$(libvirt_metric "${output}" vm-running_tx)" '^U$' 'libvirt: one reset interface cannot be masked by another growing counter'
expect_rate "read : $(libvirt_metric "${output}" vm-running_read)" read 1 'libvirt: disk reads are in MiB/s'
expect_rate "write : $(libvirt_metric "${output}" vm-running_write)" write 2 'libvirt: disk writes are in MiB/s'
libvirt_age_state
sed 's/^  block\.1\.name=vdb$/&\
  block.1.rd.bytes=0\
  block.1.wr.bytes=0/' "${VIRSH_METRICS}" > "${TMP}/libvirt-newer"
mv "${TMP}/libvirt-newer" "${VIRSH_METRICS}"
output=$(libvirt_report metrics)
expect "$(libvirt_metric "${output}" vm-running_cpu)" '^0\.000$' 'libvirt: the aged snapshot gives a valid interval'
expect "$(libvirt_metric "${output}" vm-running_read)" '^U$' 'libvirt: a disk gaining counters between polls makes the rate unknown'
printf "Domain: 'vm-running'\n  state.state=5\n" > "${VIRSH_METRICS}"
output=$(libvirt_report metrics)
expect "$(libvirt_metric "${output}" vm-running_rss)" '^U$' 'libvirt: stopped VM marks the old memory series unknown'
expect "$(libvirt_metric "${output}" vm-running_read)" '^U$' 'libvirt: stopped VM marks old disk rates unknown'

# Cross-extension failure and collision regressions.
if ! sh "$TESTDIR/nfsserver/run.sh"; then FAIL=1; fi
if ! sh "$TESTDIR/nfsserver/sampler.sh"; then FAIL=1; fi
if ! sh "$TESTDIR/nfsclient/run.sh"; then FAIL=1; fi
if ! sh "$TESTDIR/review/run.sh"; then FAIL=1; fi

# The server-only collectors have their own isolated replay tests.
if ! sh "$TESTDIR/powerline/run.sh"; then FAIL=1; fi
if ! sh "$TESTDIR/fritz-wifi/run.sh"; then FAIL=1; fi
if ! sh "$TESTDIR/fritzbox/run.sh"; then FAIL=1; fi

echo ""
if [ "$FAIL" -eq 0 ]; then
    echo "All tests passed."
else
    echo "There were test failures."
fi
exit "$FAIL"
