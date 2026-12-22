#!/bin/sh
# Replay /proc/self/mountstats snapshots of a Rocky Linux 8 and a Rocky
# Linux 10 NFS client (captured, host names and addresses replaced)
# through nfsclient.sh. The first snapshot of each pair is the captured
# one with every counter reduced by a thousandth and the mount 240 s
# younger, so the expected rates are those per-mille deltas over 240 s.
set -u
here=$(cd "$(dirname "$0")/../.." && pwd) || exit 1
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' INT TERM
data="$here/tests/nfsclient/data"
export MACHINE=nfstest XYMONTMP="$tmp/xt" XYMON='' XYMSRV=''
export NFSCLIENT_CFG="$tmp/monitor.cfg" NFSCLIENT_BOOTID="$tmp/boot_id"
export NFSCLIENT_MOUNTSTATS="$tmp/mountstats"
unset NFSCLIENT_MOUNTS NFSCLIENT_EXCLUDE NFSCLIENT_REQUIRED \
    NFSCLIENT_RETRANS_COLOR NFSCLIENT_TIMEOUT_COLOR NFSCLIENT_RECONNECT_COLOR \
    NFSCLIENT_READ_WARN_MS NFSCLIENT_READ_CRIT_MS NFSCLIENT_WRITE_WARN_MS \
    NFSCLIENT_WRITE_CRIT_MS 2>/dev/null || true
: > "$NFSCLIENT_CFG"
printf 'test-boot\n' > "$NFSCLIENT_BOOTID"
mkdir -m 700 "$XYMONTMP"
state="$XYMONTMP/nfsclient-nfstest/previous"
fails=0
# Freeze the collector clock so all fixture intervals are reproducible.
export NFSCLIENT_TEST_DATE
NFSCLIENT_TEST_DATE=$(command -v date)
mkdir "$tmp/clock"
cat > "$tmp/clock/date" <<'EOF'
#!/bin/sh
if [ "${1:-}" = +%s ]; then
    printf '%s\n' 1800000000
else
    exec "${NFSCLIENT_TEST_DATE}" "$@"
fi
EOF
chmod +x "$tmp/clock/date"
export PATH="$tmp/clock:$PATH"


ok() { printf 'ok:   nfsclient: %s\n' "$1"; }
bad() { printf 'FAIL: nfsclient: %s\n' "$1"; fails=1; }
run() { # run [VAR=value ...] - one collector run, output in $tmp/output
    # shellcheck disable=SC2086 # CI supplies "busybox sh".
    env "$@" ${TESTSH:-sh} "$here/extensions/nfsclient/nfsclient.sh" > "$tmp/output" 2> "$tmp/errors" ||
        bad "nfsclient.sh failed: $(cat "$tmp/errors")"
}
has() { if grep -Eq "$1" "$tmp/output"; then ok "$2"; else bad "$2 (missing: $1)"; fi; }
lacks() { if grep -Eq "$1" "$tmp/output"; then bad "$2 (unexpected: $1)"; else ok "$2"; fi; }
# value FILE DS -> the value sent for data source DS of [FILE.rrd]
value() { awk -v section="[$1.rrd]" -v ds="DS:$2:" '/^\[/ {use=($0==section)} use && index($0,ds)==1 {print $2}' "$tmp/output"; }
# near FILE DS EXPECTED DESCRIPTION -- within 1 % of the reference value.
near() {
    v=$(value "$1" "$2")
    if awk -v v="$v" -v e="$3" 'BEGIN { exit !(v != "" && v != "U" && (v - e <= e * 0.01 + 1e-9) && (e - v <= e * 0.01 + 1e-9)) }'; then
        ok "$4 ($v)"
    else
        bad "$4: got '$v', expected $3"
    fi
}
is() { v=$(value "$1" "$2"); if [ "$v" = "$3" ]; then ok "$4"; else bad "$4: got '$v', expected $3"; fi; }
# older FILE -> the same mounts 240 s earlier, every counter a thousandth smaller
older() {
    awk '$1 == "age:" { print "\tage:\t" ($2 - 240); next }
        $1 == "bytes:" || $1 == "xprt:" || ($1 ~ /^[A-Z][A-Z0-9_]*:$/ && NF >= 9) {
            for (i = ($1 == "xprt:" ? 3 : 2); i <= NF; i++) if ($i ~ /^[0-9]+$/) $i = $i - int($i / 1000)
            print "\t" $0; next }
        { print }' "$1"
}
# later [SECONDS] -- move the stored snapshot back in time, as a real
# poll interval would (the clock and the mount start times)
later() {
    awk -v s="${1:-240}" '$1 == "clock" || $1 ~ /^m\|/ { $2 -= s } { print }' "$state" > "$tmp/aged" &&
        mv "$tmp/aged" "$state"
}
# pair FIXTURE -- fresh state, the older snapshot, then the captured one
pair() {
    rm -rf "$XYMONTMP/nfsclient-nfstest"
    older "$1" > "$NFSCLIENT_MOUNTSTATS"; run
    later
    cp "$1" "$NFSCLIENT_MOUNTSTATS"
}

# --- Rocky Linux 8: three mounts, two servers, NFSv4.0 and 4.2 ----------
rm -rf "$XYMONTMP/nfsclient-nfstest"
older "$data/rocky8.mountstats" > "$NFSCLIENT_MOUNTSTATS"
run
has '^status nfstest\.nfsclient green .* - 3 NFS mount\(s\), first sample$' "the first run reports the mounts"
has '^/home from nfs1:/home \(NFSv4\.0, tcp\), mounted 9 days ago$' "a mount line names source, version and transport"
has '^/scratchtemp from nfs1:/scratchtemp \(NFSv4\.2, tcp, nconnect 4\)' "nconnect is shown"
lacks '/proc|/sys|/run/user' "only NFS mounts are reported"
is "nfsclient,+home,READ" ops U "the first run sends unknown rates"
is "nfscmount,+home" appread U "the first run sends unknown bytes"
lacks '^\[nfsclient,\+scratchtemp,OPEN_CONFIRM\.rrd\]' "an operation never used since the mount gets no file"
has '^\[nfsclient,\+scratchtemp,SETXATTR\.rrd\]' "every operation used since the mount gets a file"
later
cp "$data/rocky8.mountstats" "$NFSCLIENT_MOUNTSTATS"
run
has '^status nfstest\.nfsclient green .* - 3 NFS mount\(s\): READ 7\.95 MiB/s, WRITE 1\.96 MiB/s$' "the summary adds up READ and WRITE"
near "nfsclient,+home,READ" ops 35.325 "READ calls per second"
near "nfsclient,+home,READ" rtt 0.580089644 "READ round trip time per call"
near "nfsclient,+home,READ" exe 0.624203822 "READ total time per call"
near "nfsclient,+home,READ" queue 0.0319650861 "READ queue time per call"
near "nfsclient,+home,READ" recv 5432.81436 "READ KiB/s received"
near "nfsclient,+home,READ" io 5432.81436 "READ graph uses the reply direction"
near "nfsclient,+home,WRITE" io 1715.37935 "WRITE graph uses the request direction"
is "nfsclient,+home,READ" errors 0 "READ errors per second (154 since mount, none new)"
is "nfsclient,+home,READ" retrans 0 "no retransmissions"
near "nfsclient,+home,WRITE" exe 47.0012014 "WRITE time per call includes the queue"
near "nfsclient,+home,WRITE" queue 45.8115239 "WRITE queue time per call"
near "nfsclient,+home,LOOKUP" errors 3.38958333 "LOOKUP calls with an error status per second"
near "nfsclient,+home,GETATTR" ops 60.1708333 "a metadata operation has its own rates"
near "nfsclient,+cluster,ACCESS" exe 0.10933065 "every mount has its own operations"
near "nfscmount,+home" ops 203.3375 "the mount's calls per second"
near "nfscmount,+home" appread 6.65845559 "MiB/s read by applications"
near "nfscmount,+home" srvread 5.30345218 "MiB/s read from the server"
near "nfscconn,+scratchtemp,v4.2,tcp" sends 61.3166667 "the four nconnect transports are added up"
is "nfscconn,+scratchtemp,v4.2,tcp" conns 4 "connections of an nconnect mount"
near "nfscconn,+home,v4.0,tcp" inflight 14.4739527 "requests in flight per send"
is "nfscconn,+home,v4.0,tcp" reconnects 0 "no reconnects"
has '^    WRITE +6659 calls +27\.75/s  rtt +1\.18 ms  exe +47\.00 ms  queue +45\.81 ms  61\.8 KiB/op  1\.68 MiB/s$' "the status lists WRITE with size and throughput"
has '^Connection nfs1 NFSv4\.0 tcp \(/home\): 1 connection\(s\), 203\.40 sends/s' "the status lists the connections"
awk '/^\/home /, /^$/' "$tmp/output" | awk '/calls/ {print $1}' > "$tmp/order"
if [ "$(head -n 3 "$tmp/order" | tr '\n' ' ')" = "GETATTR READ WRITE " ]; then
    ok "operations are listed busiest first"
else
    bad "operations are not sorted by calls: $(tr '\n' ' ' < "$tmp/order")"
fi
lacks '^&' "a quiet interval has no findings"

# --- transport problems ------------------------------------------------
# On /home: three READs sent again, one major timeout, one reconnect.
problems() {
    awk 'BEGIN { m = 0 } /^device / { m = ($5 == "/home") }
        m && $1 == "READ:" { $3 += 3; $4 += 1; print "\t" $0; next }
        m && $1 == "xprt:" { $5 += 1; print "\t" $0; next }
        { print }' "$data/rocky8.mountstats"
}
pair "$data/rocky8.mountstats"; problems > "$NFSCLIENT_MOUNTSTATS"; run
has '^status nfstest\.nfsclient yellow .* - /home: 3 RPC retransmission\(s\) in the last 24[0-9] s$' "retransmissions turn the column yellow"
has '^&yellow /home: 1 major RPC timeout\(s\) in the last 24[0-9] s$' "major timeouts are listed"
# Idle TCP connections are closed after 5 minutes and reopened, so a
# reconnect alone is graphed but not alerted by default.
lacks 'reconnect\(s\)' "reconnects do not color the column by default"
near "nfsclient,+home,READ" retrans 0.0125 "retransmissions per second"
near "nfscconn,+home,v4.0,tcp" reconnects 0.00416666667 "reconnects per second"
pair "$data/rocky8.mountstats"; problems > "$NFSCLIENT_MOUNTSTATS"; run NFSCLIENT_RECONNECT_COLOR=yellow
has '^&yellow Connection to nfs1 NFSv4\.0: 1 reconnect\(s\) in the last 24[0-9] s$' "reconnects are listed with NFSCLIENT_RECONNECT_COLOR=yellow"
# After a failed connect attempt the kernel binds a new source port
# (xs_reset_srcport); the counters of the transport continue.
pair "$data/rocky8.mountstats"
problems | awk '/^device / { m = ($5 == "/home") } m && $1 == "xprt:" { $3 += 1; print "\t" $0; next } { print }' \
    > "$NFSCLIENT_MOUNTSTATS"
run NFSCLIENT_RECONNECT_COLOR=yellow
near "nfscconn,+home,v4.0,tcp" reconnects 0.00416666667 "a reconnect on a new source port is counted"
near "nfscconn,+home,v4.0,tcp" sends 203.395833 "a new source port keeps the send rate"
has '^&yellow Connection to nfs1 NFSv4\.0: 1 reconnect\(s\) in the last 24[0-9] s$' "a reconnect on a new source port is listed"
# A replacement transport can have larger counters than its predecessor.
# A changed source port without a new connect is not evidence that the
# older counters belong to this transport.
pair "$data/rocky8.mountstats"
awk '/^device / { m = ($5 == "/home") }
    m && $1 == "xprt:" { $3 += 1; $8 += 10000000; print; next }
    { print }' "$data/rocky8.mountstats" > "$NFSCLIENT_MOUNTSTATS"
run
is "nfscconn,+home,v4.0,tcp" sends U "a port change without a new connect cannot inflate sends"
is "nfscconn,+home,v4.0,tcp" conns 1 "a transport can be counted without a baseline"
pair "$data/rocky8.mountstats"; problems > "$NFSCLIENT_MOUNTSTATS"
run NFSCLIENT_RETRANS_COLOR=green NFSCLIENT_TIMEOUT_COLOR=red NFSCLIENT_RECONNECT_COLOR=green
has '^status nfstest\.nfsclient red .* - /home: 1 major RPC timeout' "the colors are configurable"
lacks 'retransmission\(s\)|reconnect\(s\)' "a green finding does not color the column"

# --- time thresholds ---------------------------------------------------
pair "$data/rocky8.mountstats"; run NFSCLIENT_WRITE_WARN_MS=40
has '^status nfstest\.nfsclient yellow .* - /home: WRITE takes 47\.0 ms per call \(limit 40 ms\)$' "a WRITE time threshold"
pair "$data/rocky8.mountstats"; run NFSCLIENT_WRITE_WARN_MS=40 NFSCLIENT_WRITE_CRIT_MS=45.5
has '^status nfstest\.nfsclient red ' "a critical WRITE time threshold"
pair "$data/rocky8.mountstats"; run NFSCLIENT_READ_WARN_MS=1
has '^&yellow /cluster: READ takes 1\.3 ms per call' "a READ time threshold"
lacks '^&yellow /home: READ' "a faster mount stays below it"
run NFSCLIENT_WRITE_WARN_MS=soon
has '^status nfstest\.nfsclient yellow .* - Invalid time threshold' "an invalid threshold is reported"
run NFSCLIENT_RETRANS_COLOR=blue
has '^status nfstest\.nfsclient yellow .* - Invalid color setting' "an invalid color is reported"

# --- what makes a rate unknown -----------------------------------------
pair "$data/rocky8.mountstats"
# /cluster was mounted again: younger than in the previous run.
awk '/^device / { m = ($5 == "/cluster") } m && $1 == "age:" { print "\tage:\t60"; next } { print }' \
    "$data/rocky8.mountstats" > "$NFSCLIENT_MOUNTSTATS"
run
is "nfsclient,+cluster,GETATTR" ops U "a remounted mount starts over"
has '^/cluster .*mounted 1 min ago$' "the remount shows in the mount line"
# A new mount (autofs) neither hides the others' sums nor passes for
# the total: the summary says how many mounts it covers.
has '^status nfstest\.nfsclient green .* - 3 NFS mount\(s\): READ 7\.85 MiB/s, WRITE 1\.75 MiB/s \(2 of 3 mounts with rates\)$' "the summary counts the mounts it adds up"
is "nfscconn,+cluster,v4.0,tcp" sends U "a remounted mount re-primes its transports"
pair "$data/rocky8.mountstats"
sed 's|^device nfs2:/cluster |device nfs3:/export |' "$data/rocky8.mountstats" > "$NFSCLIENT_MOUNTSTATS"
run
is "nfsclient,+cluster,GETATTR" ops U "a new export with the same mount path and age has no delta"
is "nfscconn,+cluster,v4.0,tcp" reconnects U "a replacement export cannot trigger a reconnect alert"
near "nfsclient,+home,GETATTR" ops 60.1708333 "the other mounts keep their rates"
pair "$data/rocky8.mountstats"
# A counter that went down (32-bit wrap) gives no rate for that operation.
awk '/^device / { m = ($5 == "/home") } m && $1 == "LOOKUP:" { $2 = 5; print "\t" $0; next } { print }' \
    "$data/rocky8.mountstats" > "$NFSCLIENT_MOUNTSTATS"
run
is "nfsclient,+home,LOOKUP" ops U "a counter that went down gives an unknown rate"
near "nfsclient,+home,GETATTR" ops 60.1708333 "another operation keeps its rate"
is "nfscmount,+home" ops U "a partial sum is not reported as the mount's total"
is "nfscmount,+home" retrans U "a reset call count also makes total retransmissions unknown"
near "nfscmount,+home" srvread 5.30345218 "mount byte counters remain independent"

pair "$data/rocky8.mountstats"
awk '/^device / { m = ($5 == "/home") } m && $1 == "READ:" { $6 = 1; print; next } { print }' \
    "$data/rocky8.mountstats" > "$NFSCLIENT_MOUNTSTATS"
run
is "nfsclient,+home,READ" io U "a reset in the data-bearing direction cannot use request bytes"
has '^    READ .+ - KiB/op  - MiB/s' "an unknown transfer is not shown as zero in the status"
has '^status nfstest\.nfsclient green .* - 3 NFS mount\(s\): .* \(2 of 3 mounts with rates\)$' "a mount with an unknown READ rate is left out of the sums"
pair "$data/rocky8.mountstats"
awk '/^device / { m = ($5 == "/home") } m && $1 == "READ:" { $6 = 1; print; next } { print }' \
    "$data/rocky8.mountstats" > "$NFSCLIENT_MOUNTSTATS"
run NFSCLIENT_MOUNTS=/home
has '^status nfstest\.nfsclient green .* - 1 NFS mount\(s\), READ/WRITE rates unknown in this interval$' "no sum is shown when no mount has both rates"

# Kernel counters are decimal integers, including above awk's exact
# double range. One byte of delta must not disappear due to rounding.
pair "$data/rocky8.mountstats"
awk '$1 == "b|+home" { $6 = "9007199254740992" } { print }' "$state" > "$tmp/precise"
mv "$tmp/precise" "$state"
awk '/^device / { m = ($5 == "/home") } m && $1 == "bytes:" { $6 = "9007199254740993"; print; next } { print }' \
    "$data/rocky8.mountstats" > "$NFSCLIENT_MOUNTSTATS"
run
near "nfscmount,+home" srvread 0.00000000397364299 "one byte above 2^53 still produces a measurable delta"
pair "$data/rocky8.mountstats"; later 400; run
is "nfsclient,+home,READ" ops U "more than 600 s since the last run gives unknown rates"
has '^status nfstest\.nfsclient green .* - 3 NFS mount\(s\), READ/WRITE rates unknown in this interval$' "a stale baseline is not described as the first sample"
pair "$data/rocky8.mountstats"; printf 'other-boot\n' > "$NFSCLIENT_BOOTID"; run
is "nfsclient,+home,READ" ops U "a reboot gives unknown rates"
printf 'test-boot\n' > "$NFSCLIENT_BOOTID"
pair "$data/rocky8.mountstats"
rm -f "$NFSCLIENT_BOOTID"; run; later; run
is "nfsclient,+home,READ" ops U "two unknown boot IDs do not authorize a delta"
printf 'test-boot\n' > "$NFSCLIENT_BOOTID"
# Kernels without the errors column (upstream before 5.x): 8 counters.
pair "$data/rocky8.mountstats"
awk '$1 ~ /^[A-Z][A-Z0-9_]*:$/ && NF == 10 { NF = 9; print "\t" $0; next } { print }' \
    "$data/rocky8.mountstats" > "$tmp/eight"
older "$tmp/eight" > "$NFSCLIENT_MOUNTSTATS"
rm -rf "$XYMONTMP/nfsclient-nfstest"; run; later
cp "$tmp/eight" "$NFSCLIENT_MOUNTSTATS"; run
is "nfsclient,+home,READ" errors U "without an errors column errors are unknown"
near "nfsclient,+home,READ" ops 35.325 "... and the rest is still counted"

# --- Rocky Linux 10: two mounts share the connections ---------------------
pair "$data/rocky10.mountstats"; run
has '^Connection filer\.example NFSv4\.2 tcp \(/home, /software\): 4 connection\(s\)' "mounts sharing a connection are listed together"
if [ "$(grep -c '^\[nfscconn,' "$tmp/output")" = 1 ]; then
    ok "a shared connection is counted once"
else
    bad "a shared connection is counted more than once"
fi
has '^\[nfsclient,\+home,LAYOUTRETURN\.rrd\]' "pNFS operations are included"
near "nfsclient,+software,GETATTR" ops 42.2541667 "per-mount operations on a shared connection"

# Same server/version/protocol does not imply shared transports.
# Give /software an independent set with larger counters; both sets
# must be reported without taking one mount's deltas from the other.
awk '/^device / { m = ($5 == "/software") } m && $1 == "xprt:" { $8 += 2000000; print; next } { print }' \
    "$data/rocky10.mountstats" > "$tmp/separate"
pair "$tmp/separate"; run
is "nfscconn,+home,v4.2,tcp" conns 4 "the first transport set is available"
is "nfscconn,+software,v4.2,tcp" conns 4 "a different set on the same server is not dropped"
near "nfscconn,+software,v4.2,tcp" sends 228.06666667 "the second set uses its own baseline"

# A reset on one socket cannot be hidden by traffic on the other sockets.
pair "$data/rocky10.mountstats"
awk '$1 == "xprt:" { if (++n % 4 == 1) $8 = 1; else if (n % 4 == 2) $8 += 50000000; print; next } { print }' \
    "$data/rocky10.mountstats" > "$NFSCLIENT_MOUNTSTATS"
run
is "nfscconn,+home,v4.2,tcp" sends U "a socket counter reset invalidates the combined transport rate"
is "nfscconn,+home,v4.2,tcp" conns 4 "the connections can still be counted"
near "nfsclient,+software,GETATTR" ops 42.2541667 "transport resets do not erase operation metrics"

# nconnect rows can change order. Ports distinguish those that did not
# reconnect; a new port is usable only if the remaining match is unique.
awk '/^device / { n = 0 }
    $1 == "xprt:" { $3 = 800 + ++n; if (n == 1) $8 += 2000000; print; next }
    { print }' "$data/rocky10.mountstats" > "$tmp/ports"
pair "$tmp/ports"
awk '/^device / { n = 0 }
    $1 == "xprt:" && ++n == 1 { saved = $0; next }
    $1 == "xprt:" && n == 2 { print; print saved; next }
    { print }' "$tmp/ports" > "$NFSCLIENT_MOUNTSTATS"
run
near "nfscconn,+home,v4.2,tcp" sends 203.058333 "reordered rows keep their own port's baseline"

pair "$tmp/ports"
awk '/^device / { n = 0 }
    $1 == "xprt:" {
        n++
        if (n <= 2) { $3 += 100; $5 += 1; $8 += 10000000 }
        if (n == 3) $5 += 1
        print; next
    }
    { print }' "$tmp/ports" > "$NFSCLIENT_MOUNTSTATS"
run NFSCLIENT_RECONNECT_COLOR=yellow
is "nfscconn,+home,v4.2,tcp" sends U "two changed ports cannot claim each other's baseline"
is "nfscconn,+home,v4.2,tcp" reconnects U "an incomplete reconnect total is unknown"
has '^&yellow Connection to filer\.example NFSv4\.2: at least 1 reconnect\(s\)' "a confirmed reconnect is still listed"

# --- selection and requirements ------------------------------------------
pair "$data/rocky8.mountstats"; run NFSCLIENT_EXCLUDE="/scratch*"
lacks '\+scratchtemp|^/scratchtemp' "NFSCLIENT_EXCLUDE leaves a mount out"
has '^status nfstest\.nfsclient green .* - 2 NFS mount' "... and the others stay"
pair "$data/rocky8.mountstats"; run NFSCLIENT_MOUNTS="/home /clu?ter"
has '^status nfstest\.nfsclient green .* - 2 NFS mount' "NFSCLIENT_MOUNTS selects mounts by glob"
lacks '\+scratchtemp' "... and only those"
run NFSCLIENT_REQUIRED="/home /data"
has '^status nfstest\.nfsclient red .* - Required NFS mount /data is missing$' "a missing required mount is red"
run NFSCLIENT_REQUIRED="/scratchtemp" NFSCLIENT_EXCLUDE="/scratch*"
lacks '^&red' "a required mount that is excluded from the graphs is still found"
grep -v 'fstype nfs' "$data/rocky8.mountstats" | awk '/^device /' > "$NFSCLIENT_MOUNTSTATS"
run
has '^status nfstest\.nfsclient clear .* - No NFS mounts$' "a host without NFS mounts is clear"
lacks '^data ' "... and sends no trends"
run NFSCLIENT_REQUIRED="/home"
has '^status nfstest\.nfsclient red .* - Required NFS mount /home is missing$' "... unless a mount is required"

# --- NFSv3 over UDP, names that need escaping (constructed, not captured) --
cat > "$tmp/v3" <<'EOF'
device srv:/export/a<b> mounted on /data/a<b>\040x with fstype nfs statvers=1.1
	opts:	rw,vers=3,rsize=32768,wsize=32768,namlen=255,acregmin=3,acregmax=60,acdirmin=30,acdirmax=60,hard,proto=udp,timeo=11,retrans=3,sec=sys,mountaddr=192.0.2.9,mountvers=3,mountport=20048,mountproto=udp,local_lock=none
	age:	3600
	caps:	caps=0x3fc7,wtmult=512,dtsize=8192,bsize=0,namlen=255
	sec:	flavor=1,pseudoflavor=1
	events:	1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 0 20 21 22 0 0 0 0 0
	bytes:	100000 200000 0 0 100000 200000 25 50
	RPC iostats version: 1.1  p/v: 100003/3 (nfs)
	xprt:	udp 811 1 120000 120000 0 360000 0 16 1200 2400
	per-op statistics
	        NULL: 1 1 0 40 24 0 0 0 0
	     GETATTR: 10000 10000 0 1200000 1120000 10 2000 2100 0
	 READDIRPLUS: 2000 2000 0 280000 9000000 5 1500 1600 0
	        READ: 3000 3000 0 360000 98304000 3 900 950 0
	       MKDIR: 40 40 0 6400 5600 0 20 22 4

EOF
rm -rf "$XYMONTMP/nfsclient-nfstest"
older "$tmp/v3" > "$NFSCLIENT_MOUNTSTATS"; run; later
cp "$tmp/v3" "$NFSCLIENT_MOUNTSTATS"; run
has '^/data/a&lt;b&gt;\\040x from srv:/export/a&lt;b&gt; \(NFSv3, udp\)' "an NFSv3 mount over UDP, HTML escaped"
has '^\[nfsclient,\+data\+a~3Cb~3E~5C040x,READDIRPLUS\.rrd\]' "file names keep / as + and escape the rest"
near "nfsclient,+data+a~3Cb~3E~5C040x,READDIRPLUS" ops 0.00833333333 "NFSv3 operations are counted"
is "nfscconn,+data+a~3Cb~3E~5C040x,v3,udp" conns 1 "a UDP transport is read"
is "nfscconn,+data+a~3Cb~3E~5C040x,v3,udp" reconnects 0 "UDP has no reconnects"
is "nfscconn,+data+a~3Cb~3E~5C040x,v3,udp" slots 16 "UDP slots"

run 'NFSCLIENT_MOUNTS=/data/a<b>\040x' 'NFSCLIENT_REQUIRED=/data/a<b>\040x'
has '^status nfstest\.nfsclient green ' "an escaped space matches in both the filter and the required mount list"
has '^/data/a&lt;b&gt;\\040x from ' "the requested mount is actually selected"
run 'NFSCLIENT_EXCLUDE=/data/a<b>\040x'
has '^status nfstest\.nfsclient clear .* - No NFS mount matches' "an escaped space matches in exclusions"

# RDMA shares the initial transport counters, not the TCP slot/queue
# layout. A transport's first connect is not a reconnect.
awk '/^device / { $2 = "rdmahost:/export"; $5 = "/rdma"; print; next }
    $1 == "opts:" { sub(/proto=udp/, "proto=rdma") }
    $1 == "xprt:" { print "xprt: rdma 0 0 1 0 0 120000 120000 0 360000 240000 1 2 3"; next }
    { print }' "$tmp/v3" > "$tmp/rdma"
pair "$tmp/rdma"
awk '$1 ~ /^x[|].*[|]rdma[|]1$/ { $3 = 0 } { print }' "$state" > "$tmp/rdma-previous"
mv "$tmp/rdma-previous" "$state"
run
is "nfscconn,+rdma,v3,rdma" conns 1 "an RDMA transport is read"
is "nfscconn,+rdma,v3,rdma" reconnects 0 "the first connect is not a reconnect"
is "nfscconn,+rdma,v3,rdma" slots U "RDMA's first chunk statistic is not a TCP slot gauge"
near "nfscconn,+rdma,v3,rdma" backlog 2 "RDMA backlog uses the same base fields as TCP"
lacks 'reconnect\(s\)' "the first connect cannot raise a reconnect alert"

# Generate enough RRD sections to overflow Xymon's 256 KiB data
# channel in a single message; every section must reach a full batch.
awk 'BEGIN {
    for (i = 1; i <= 50; i++) {
        print "device host:/export" i " mounted on /large" i " with fstype nfs statvers=1.1"
        print "opts: rw,vers=3,proto=tcp"
        print "age: 3600"
        print "per-op statistics"
        for (j = 1; j <= 30; j++) print "OP" j ": 100 100 0 1000 1000 10 20 30 0"
    }
}' > "$NFSCLIENT_MOUNTSTATS"
run
if awk '/^data nfstest[.]trends$/ {
        if (batches && ((ds != 8 && ds != 9) || bytes > 131072)) exit 2
        batches++; bytes = length($0) + 1; ds = 8; next
    }
    batches { bytes += length($0) + 1 }
    /^\[/ {
        if (ds != 8 && ds != 9) exit 2
        ds = 0; sections++; next
    }
    /^DS:/ { ds++ }
    END { if (batches < 3 || sections != 1550 || ds != 8 || bytes > 131072) exit 1 }' "$tmp/output"; then
    ok "large polls send whole RRD sections in messages below the Xymon limit"
else
    bad "large poll was not divided into complete Xymon data messages"
fi

# --- environment -----------------------------------------------------------
run NFSCLIENT_MOUNTSTATS="$tmp/missing"
has '^status nfstest\.nfsclient yellow .* - Cannot read ' "an unreadable mountstats is yellow"
mkdir -p "$tmp/bin"
printf '#!/bin/sh\necho FreeBSD\n' > "$tmp/bin/uname"
chmod 755 "$tmp/bin/uname"
run PATH="$tmp/bin:$PATH"
has '^status nfstest\.nfsclient clear .* - NFS client statistics \(/proc/self/mountstats\) are Linux only$' "other platforms report clear"
# Stock OpenWrt has no stat(1): the state directory of the first run must
# be accepted by the next one, and still be refused when it is not private.
mkdir -p "$tmp/nostat"
printf '#!/bin/sh\nexit 127\n' > "$tmp/nostat/stat"
chmod 755 "$tmp/nostat/stat"
rm -rf "$XYMONTMP/nfsclient-nfstest"
run PATH="$tmp/nostat:$PATH"
run PATH="$tmp/nostat:$PATH"
has '^status nfstest\.nfsclient green ' "the state directory is usable without stat"
chmod 755 "$XYMONTMP/nfsclient-nfstest"
run
has '^status nfstest\.nfsclient yellow .* - Cannot use the private counter state directory$' "a state directory open to others is refused"
rm -rf "$XYMONTMP/nfsclient-nfstest"
ln -s "$tmp" "$XYMONTMP/nfsclient-nfstest"
run
has '^status nfstest\.nfsclient yellow .* - Cannot use the private counter state directory$' "a link as state directory is refused"
rm -f "$XYMONTMP/nfsclient-nfstest"
run NFSCLIENT_CFG="$tmp/missing.cfg"
has '^status nfstest\.nfsclient yellow .* - Cannot read the NFS client monitoring configuration$' "a missing config file named on purpose is yellow"

left=$(find "$XYMONTMP" -maxdepth 1 -name 'nfsclient.*' | wc -l | tr -d ' ')
if [ "$left" = 0 ]; then ok "the work directory is removed"; else bad "work directories left behind"; fi
exit "$fails"
