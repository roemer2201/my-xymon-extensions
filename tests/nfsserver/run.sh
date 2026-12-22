#!/bin/sh
# Replay Rocky 8/10 style nfsd snapshots through the installed entry point.
set -u
here=$(cd "$(dirname "$0")/../.." && pwd) || exit 1
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' INT TERM
export MACHINE=nfstest XYMONTMP="$tmp" XYMON='' XYMSRV=''
export NFSSERVER_PROC="$tmp/proc" NFSSERVER_ETC="$tmp/etc" NFSSERVER_ETAB="$tmp/etab"
export NFSSERVER_REQUIRED_LISTENERS="tcp:2049" NFSSERVER_GLOBAL_BYTES=yes
export NFSSERVER_CFG="$tmp/monitor.cfg"
# statfs sees the real /dev/shm: run as root, SAMPLER_DIR=auto would pick
# it. Only the tmpfs case below points NFSSERVER_SHM at a stand-in.
export NFSSERVER_SHM="$tmp/no-shm"
: > "$NFSSERVER_CFG"
p=$NFSSERVER_PROC
mkdir -p "$p/net/rpc" "$p/fs/nfsd" "$p/sys/kernel/random" "$p/sys/sunrpc/svc_rdma" "$tmp/etc/exports.d"
printf 'test-boot\n' > "$p/sys/kernel/random/boot_id"
printf '/home *(rw)\n"/work dir" *(rw)\n' > "$tmp/etc/exports"
printf '/home\t*(rw,async)\n/work\\040dir\t*(rw,sync)\n' > "$tmp/etab"
printf 'tcp 2049\ntcp 2049\n' > "$p/fs/nfsd/portlist"
printf 'num entries: 4535\nmax entries: 221120\nmem usage: 1201472688\n' > "$p/fs/nfsd/reply_cache_stats"
rpc() {
    awk -v val="$1" 'BEGIN {
        print "th 64 0"; print "rpc",val,0,0,0,0; print "fh 0 0 0 0 0"
        print "io", val*1024, val*2048
        printf "proc3 22"; for(i=0;i<22;i++) printf " %d", (i==6 ? val : 0); print ""
        printf "proc4ops 76"; for(i=0;i<76;i++) printf " %d", (i==25 ? val : 0); print ""
    }' > "$p/net/rpc/nfsd"
}
run() {
    # shellcheck disable=SC2086 # CI supplies "busybox sh".
    ${TESTSH:-sh} "$here/extensions/nfsserver/nfsserver.sh" > "$tmp/output" || exit 1
}
has() { grep -Eq "$1" "$tmp/output" || { cat "$tmp/output"; echo "missing: $1" >&2; exit 1; }; }
lacks() { if grep -Eq "$1" "$tmp/output"; then echo "unexpected: $1" >&2; exit 1; fi; }
age() {
    prev="$tmp/nfsserver-nfstest/previous"
    awk 'NR==1 {$2-=60} {print}' "$prev" > "$tmp/aged" && mv "$tmp/aged" "$prev"
}
export_sample() {
    printf '# Version 1.1\n# Path Client Start-time\n/home\t*\t%s\n\tio_read: %s\n\tio_write: 0\n' "$1" "$2" > "$p/fs/nfsd/export_stats"
}
value() { awk -v section="[$1.rrd]" -v ds="DS:$2:" '/^\[/ {use=($0==section)} use && index($0,ds)==1 {print $2}' "$tmp/output"; }
rpc 100
run
has '^status nfstest.nfsserver green'
has '^data nfstest\.trends$'
has '^Export /work'
has '^DS:entries:GAUGE:600:0:U 4535$'
lacks '^\[(nfsexport|nfsrdma|nfsfiles)'
[ "$(value nfsserver read)" = U ] || exit 1
# The second run finds the state directory of the first one. It must be
# accepted without stat(1), which stock OpenWrt does not have, and refused
# when others can read it.
mkdir "$tmp/nostat" && printf '#!/bin/sh\nexit 127\n' > "$tmp/nostat/stat" &&
    chmod 755 "$tmp/nostat/stat" || exit 1
realpath=$PATH
PATH="$tmp/nostat:$realpath"; run
has '^status nfstest.nfsserver green'
PATH=$realpath
chmod 755 "$tmp/nfsserver-nfstest"; run
has '^status nfstest.nfsserver yellow .* Cannot use private counter state directory$'
chmod 700 "$tmp/nfsserver-nfstest"
age; rpc 160
printf 'rdma 20049\n' >> "$p/fs/nfsd/portlist"
printf '0\n' > "$p/sys/sunrpc/svc_rdma/rdma_stat_recv"
printf 'total inodes: 0\nlru entries: 0\n' > "$p/fs/nfsd/filecache"
export_sample 92 100
run
has '^\[nfsrdma.rrd\]'; has '^\[nfsfiles.rrd\]'
awk -v rate="$(value nfsserver read)" 'BEGIN {exit !(rate>1.88 && rate<=2)}' || exit 1
[ "$(value nfsexport,+home read)" = U ] || exit 1
# If v4 disappears, the current v3 rate alone cannot represent the total.
awk '$1 != "proc4ops"' "$p/net/rpc/nfsd" > "$tmp/v3"
mv "$tmp/v3" "$p/net/rpc/nfsd"
age; export_sample 92 62914660; run
[ "$(value nfsserver read)" = U ] && [ "$(value nfsmeta open)" = U ] || exit 1
awk -v rate="$(value nfsexport,+home read)" 'BEGIN {exit !(rate>0.94 && rate<=1)}' || exit 1
age; run
[ "$(value nfsserver read)" = 0 ] && [ "$(value nfsmeta close)" = U ] || exit 1
# No READ in the interval: there is no I/O size, not a division by 0.
[ "$(value nfsiosize read)" = U ] || { cat "$tmp/output"; exit 1; }
age; export_sample 105 62914660; run
[ "$(value nfsexport,+home read)" = U ] || exit 1
printf '# Version 1.1\n' > "$p/fs/nfsd/export_stats"
age; run
[ "$(value nfsexport,+home read)" = U ] || exit 1
has '^status nfstest.nfsserver green'
printf '/scratchtemp *(rw)\n' > "$tmp/etc/exports.d/test.exports"
run; has '^status nfstest.nfsserver red'; has 'Missing export /scratchtemp'
# Problems come first, before the long export and listener list.
sed -n 2p "$tmp/output" | grep -q '^&red Missing export /scratchtemp$' || { cat "$tmp/output"; exit 1; }
rm "$tmp/etab"; run
has '^status nfstest.nfsserver yellow'; lacks 'Missing export'
printf '/home *(rw)\n' > "$tmp/etab"
NFSSERVER_CHECK_CONFIGURED=no NFSSERVER_REQUIRED_LISTENERS=rdma:333 run
has 'Missing listener rdma:333'
printf 'th 0\nrpc 0 0 0 0 0\n' > "$p/net/rpc/nfsd"
run; has 'No NFS server threads'

# Linux 5.x file cache: "total entries" and no LRU count.
rpc 100
printf 'total entries: 7\nlongest chain: 1\ncache hits: 0\n' > "$p/fs/nfsd/filecache"
run
if [ "$(value nfsfiles inodes)" != 7 ] || [ "$(value nfsfiles lru)" != U ]; then
    cat "$tmp/output"; exit 1
fi

# GLOBAL_BYTES=auto: 64-bit byte counters from Linux 5.12 on (Rocky 9).
mkdir -p "$tmp/bin"
cat > "$tmp/bin/uname" <<'EOF'
#!/bin/sh
case "$1" in -r) printf '%s\n' "$FAKE_KERNEL" ;; *) echo Linux ;; esac
EOF
chmod +x "$tmp/bin/uname" || exit 1
fakepath="$tmp/bin:$PATH"
(
    # Replay the field captures with their recorded poll times. Start the
    # reduced-capability hosts with fresh state, as on first installation.
    captures=$here/tests/nfsserver/data/rocky10-field
    status_graphs=$(sed -n 's/^GRAPHS_nfsserver="\([^"]*\)"$/\1/p' \
        "$here/extensions/nfsserver/server/xymonserver.d/nfsserver.cfg" | tr ',' ' ')
    [ "$status_graphs" = 'nfsserver nfsbytes nfsiosize nfsmeta nfsrpc nfserrors' ] || {
        echo "unexpected status graph list: $status_graphs" >&2; exit 1
    }
    mkdir "$tmp/field-bin" || exit 1
    cat > "$tmp/field-bin/date" <<'DATE'
#!/bin/sh
cat "$CAPTURE/TIMESTAMP"
DATE
    chmod +x "$tmp/field-bin/date" || exit 1
    capture() {
        CAPTURE=$captures/$1
        NFSSERVER_PROC=$CAPTURE/proc NFSSERVER_ETC=$CAPTURE/etc NFSSERVER_ETAB=$CAPTURE/var/lib/nfs/etab
        export CAPTURE NFSSERVER_PROC NFSSERVER_ETC NFSSERVER_ETAB
        PATH="$tmp/field-bin:$fakepath" FAKE_KERNEL=6.12.0 run
        has 'green .* - NFS server running \(16 threads\)$'
        for graph in $status_graphs; do
            # Without byte rates these two are empty images, as documented.
            case "$graph:${NFSSERVER_GLOBAL_BYTES:-}" in nfsbytes:no|nfsiosize:no) continue ;; esac
            grep -Fxq "[$graph.rrd]" "$tmp/output" || { echo "missing $graph in $1" >&2; exit 1; }
        done
    }
    MACHINE=field
    capture idle
    lacks "^\[nfsexport,\+\.rrd\]$"
    capture load
    lacks "^\[nfsexport,\+\.rrd\]$"
    for item in 'nfsserver read 21.3333333' 'nfsserver write 21.3333333' 'nfsserver commit 0.333333333' \
        'nfsmeta getattr 11.6666667' 'nfsmeta lookup 1.33333333' 'nfsmeta readdir 0' \
        'nfsmeta open 0.666666667' 'nfsmeta close 0' 'nfsrpc calls 60.3333333' \
        'nfsbytes read 21.3333333' 'nfsbytes write 21.3333333' \
        'nfsiosize read 1024' 'nfsiosize write 1024' \
        'nfserrors badcalls 0' 'nfserrors stale 0' 'nfscache entries 0' 'nfscachepct percent 0' \
        'nfscachemem mib 0' 'nfsfiles inodes 0' 'nfsfiles lru 0' 'nfsrdma recv 0' \
        'nfsrdma read 0' 'nfsrdma write 0' 'nfsrdma sq_starve 0' \
        'nfsexport,+install read U' 'nfsexport,+install write U'; do
        # shellcheck disable=SC2086 # Each test case has three space-separated fields.
        set -- $item
        actual=$(value "$1" "$2")
        [ "$actual" = "$3" ] || { echo "$1 $2: expected $3, got $actual" >&2; exit 1; }
    done
    for listener in tcp:2049 rdma:20049; do
        [ "$(grep -Fxc "Listener $listener" "$tmp/output")" = 1 ] || exit 1
    done
    # On a failed etab read, collect every kernel series. The resulting
    # baseline also covers upgrades from versions that recorded the pseudo-root.
    NFSSERVER_ETAB="$tmp/missing-etab" run
    has '^status field.nfsserver yellow'
    has '^\[nfsexport,\+\.rrd\]$'
    capture load
    lacks '^\[nfsexport,\+\.rrd\]$'
    if grep -Fq 'exp|+|' "$tmp/nfsserver-field/previous"; then exit 1; fi
    # Explicitly exporting / keeps its series.
    cp "$NFSSERVER_ETAB" "$tmp/with-root" || exit 1
    printf '/\t*(ro)\n' >> "$tmp/with-root"
    NFSSERVER_ETAB="$tmp/with-root" run
    has '^\[nfsexport,\+\.rrd\]$'
    MACHINE=no-rdma
    capture no-rdma
    lacks '^\[nfsrdma\.rrd\]$'
    MACHINE=rocky8-like NFSSERVER_GLOBAL_BYTES=no
    capture rocky8-like
    lacks '^\[(nfsbytes|nfsiosize|nfsfiles|nfsexport|nfsrdma)[,.]'
    echo 'ok: status graphs and rates from the Rocky field captures'
) || exit 1

for kernel in 5.14.0-503.el9.x86_64:yes 6.12.0-55.el10.x86_64:yes 5.11.0:no 4.18.0-553.el8_10.x86_64:no; do
    (
        PATH=$fakepath FAKE_KERNEL=${kernel%:*} NFSSERVER_GLOBAL_BYTES=auto
        export PATH FAKE_KERNEL NFSSERVER_GLOBAL_BYTES
        run
        if [ "${kernel#*:}" = yes ]; then has '^\[nfsbytes\.rrd\]$'; else lacks '^\[nfsbytes\.rrd\]$'; fi
    ) || { echo "GLOBAL_BYTES=auto wrong for ${kernel%:*}" >&2; exit 1; }
done

# Byte counters also include NFSv2, whose operation counts are not
# part of the v3/v4 operation graphs. They must be in the size denominator.
(
    MACHINE=mixed-nfs; export MACHINE
    mixed_rpc() {
        rpc "$1"
        awk -v val="$1" 'BEGIN {
            printf "proc2 18"
            for (i = 0; i < 18; i++) printf " %d", (i == 6 || i == 8 ? val : 0)
            print ""
        }' >> "$p/net/rpc/nfsd"
        prev="$tmp/nfsserver-$MACHINE/previous"
        if [ -f "$prev" ]; then
            awk 'NR==1 {$2-=60} {print}' "$prev" > "$tmp/mixed-aged" &&
                mv "$tmp/mixed-aged" "$prev" || exit 1
        fi
    }
    mixed_rpc 100; run
    mixed_rpc 160; run
    awk -v r="$(value nfsiosize read)" -v w="$(value nfsiosize write)" \
        'BEGIN {exit !(r > .32 && r < .34 && w == 2)}' ||
        { cat "$tmp/output"; exit 1; }
    mixed_rpc 220
    rpc 220
    run
    [ "$(value nfsiosize read)" = U ] || exit 1
) || exit 1

# Rocky 8: GLOBAL_BYTES=auto takes the 64-bit totals of nfsserver-sampler.sh.
sstate="$tmp/nfsserver-nfstest/sampler"
sampled() { # sampled TIME_CS READ WRITE [GEN [READS WRITES]] - its state; uptime 1 s later
    printf 'version 1\nboot test-boot\nepoch 10000\ngen %s\ntime %s\nread %s\nwrite %s\nstep 1\n' \
        "${4:-0}" "$1" "$2" "$3" > "$sstate"
    [ -z "${5:-}" ] || printf 'rops %s\nwops %s\n' "$5" "$6" >> "$sstate"
    printf '%d.%02d 1.00\n' $((($1 + 100) / 100)) $((($1 + 100) % 100)) > "$p/uptime"
}
rocky8() { # rocky8 [KERNEL] - one run with GLOBAL_BYTES=auto
    (
        PATH=$fakepath FAKE_KERNEL=${1:-4.18.0-553.el8_10.x86_64}
        NFSSERVER_GLOBAL_BYTES=auto NFSSERVER_CHECK_CONFIGURED=no
        export PATH FAKE_KERNEL NFSSERVER_GLOBAL_BYTES NFSSERVER_CHECK_CONFIGURED
        run
    ) || exit 1
}
bytes() { # bytes READ WRITE - the MiB/s in nfsbytes.rrd
    if [ "$(value nfsbytes read)" != "$1" ] || [ "$(value nfsbytes write)" != "$2" ]; then
        cat "$tmp/output"; echo "nfsbytes: expected $1 $2" >&2; exit 1
    fi
}
# The first run in an epoch has nothing to compare with.
sampled 50000 0 0; rocky8
has '^status nfstest.nfsserver green'
has '^Byte counters: 32 bit, sampled every 1 s for 6 min, 0 ambiguous intervals \(last published sample 1 s ago\)$'
bytes U U
# 300 s later on the sampler's clock: 300 MiB read, 600 MiB written.
age; rpc 280
sampled 80000 314572800 629145600; rocky8; bytes 1 2
[ "$(value nfsserver read)" != U ] && [ "$(value nfsserver read)" != 0 ] || exit 1
[ "$(value nfsiosize read)" = U ] || { cat "$tmp/output"; exit 1; }
# An ambiguous interval in between: no rate for this window, then again.
sampled 110000 629145600 1258291200 1; rocky8; bytes U U
sampled 140000 943718400 1887436800 1; rocky8; bytes 1 2
# The 60 s publication interval is legal. A 40 s old state still
# belongs to a healthy sampler and can be used to compute a rate.
sampled 170000 1258291200 2516582400 1
printf 'save 60\n' >> "$sstate"
printf '1740.00 1.00\n' > "$p/uptime"
rocky8; has '^status nfstest.nfsserver green'; bytes 1 2
printf '1821.00 1.00\n' > "$p/uptime"
rocky8; has '^status nfstest.nfsserver yellow .* NFS byte sampler stopped updating'; bytes U U
# Since 0.39.2 the sampler also counts READ and WRITE in its snapshots:
# the mean I/O size of exactly the byte window. 300 MiB in 300 READs is
# 1024 KiB, 600 MiB in 1200 WRITEs 512 KiB; the first sample of a
# window has nothing to compare with. (Without rops/wops, as from an
# older sampler, it stays unknown - see above.)
sampled 200000 0 0 2 0 0; rocky8
[ "$(value nfsiosize read)" = U ] || { cat "$tmp/output"; exit 1; }
sampled 230000 314572800 629145600 2 300 1200; rocky8; bytes 1 2
if [ "$(value nfsiosize read)" != 1024 ] || [ "$(value nfsiosize write)" != 512 ]; then
    cat "$tmp/output"; echo 'nfsiosize: expected 1024 512' >&2; exit 1
fi
# No READ in the window: no size, not a division by 0.
sampled 260000 314572800 943718400 2 300 1500; rocky8
if [ "$(value nfsiosize read)" != U ] || [ "$(value nfsiosize write)" != 1024 ]; then
    cat "$tmp/output"; exit 1
fi
# An unpublished break in the operation series must not contaminate the
# next I/O size. The byte series is still continuous.
sampled 290000 629145600 1258291200 2 10 10
printf 'opstart 275000\n' >> "$sstate"
rocky8; bytes 1 1
[ "$(value nfsiosize read)" = U ] || exit 1
sampled 320000 943718400 1572864000 2 310 610
printf 'opstart 275000\n' >> "$sstate"
rocky8; bytes 1 1
[ "$(value nfsiosize read)" = 1024 ] && [ "$(value nfsiosize write)" = 512 ] || exit 1
# A sampler that stopped updating.
sampled 140000 943718400 1887436800 1
printf '2000.00 1.00\n' > "$p/uptime"
rocky8; has '^status nfstest.nfsserver yellow .* NFS byte sampler stopped updating'; bytes U U
printf 'version 2\n' > "$sstate"
rocky8; has '^status nfstest.nfsserver yellow .* Cannot parse the byte sampler state'
# A clean stop removes the state; send one explicit gap and drop the
# baseline, so a stopped or disabled sampler is not used again.
rm "$sstate"; rocky8; bytes U U
rocky8; lacks '^\[nfsbytes\.rrd\]$'
# 64-bit kernel counters win over a sampler; without one, no byte graph.
sampled 170000 0 0; rocky8 6.12.0-55.el10.x86_64
has '^\[nfsbytes\.rrd\]$'; lacks '^Byte counters'
rm "$sstate"; rocky8; lacks '^\[nfsbytes\.rrd\]$'

# Both scripts must resolve the totals' directory alike.
a=$(sed -n '/^sampler_dir() {/,/^}/p' "$here/extensions/nfsserver/nfsserver.sh")
b=$(sed -n '/^sampler_dir() {/,/^}/p' "$here/extensions/nfsserver/nfsserver-sampler.sh")
if [ -z "$a" ] || [ "$a" != "$b" ]; then
    echo 'sampler_dir() differs between nfsserver.sh and nfsserver-sampler.sh' >&2; exit 1
fi
# The sampler and reader agree on the automatic path. The fixtures
# control UID and filesystem type; chmod still exercises real mode bits.
(
    NFSSERVER_SHM="$tmp/shm with spaces"
    REAL_UID=$(id -u) && REAL_STAT=$(command -v stat) && REAL_FIND=$(command -v find) || exit 1
    FAKE_UID=999 FAKE_SHM_MAGIC=1021994
    mkdir -m 1777 "$NFSSERVER_SHM" || exit 1
    fakepath="$here/tests/nfsserver/bin:$fakepath"
    PATH=$fakepath FAKE_KERNEL=4.18.0-553.el8_10.x86_64
    NFSSERVER_SAMPLER_ANYPARENT=yes NFSSERVER_SAMPLER_LIMIT=1 NFSSERVER_SAMPLER_SLEEP=true
    export PATH FAKE_KERNEL NFSSERVER_SHM NFSSERVER_SAMPLER_ANYPARENT NFSSERVER_SAMPLER_LIMIT \
        NFSSERVER_SAMPLER_SLEEP REAL_UID REAL_STAT REAL_FIND FAKE_UID FAKE_SHM_MAGIC
    # shellcheck disable=SC2086 # CI supplies "busybox sh".
    ${TESTSH:-sh} "$here/extensions/nfsserver/nfsserver-sampler.sh" > "$tmp/sampler.log" 2>&1 ||
        { cat "$tmp/sampler.log"; exit 1; }
    shm_state="$NFSSERVER_SHM/nfsserver-nfstest"
    [ -f "$shm_state/sampler" ] || { cat "$tmp/sampler.log"; exit 1; }
    [ ! -e "$sstate" ] || exit 1
    rocky8
    has '^status nfstest.nfsserver green'; has '^Byte counters: 32 bit, sampled every 1 s'

    # Invalid state paths must be diagnosed rather than followed or skipped.
    chmod 755 "$shm_state" || exit 1
    rocky8
    has '^status nfstest.nfsserver yellow .* Cannot read or parse SAMPLER_DIR$'
    lacks '^Byte counters'
    rm -rf "$shm_state" && ln -s "$tmp/missing" "$shm_state" || exit 1
    rocky8
    has '^status nfstest.nfsserver yellow .* Cannot read or parse SAMPLER_DIR$'
) || exit 1

# A run that hangs in the kernel must not make the next ones queue up.
(
    exec 9< "$tmp/nfsserver-nfstest" || exit 1
    flock -n 9 || exit 1
    run
    has '^status nfstest.nfsserver yellow .* previous nfsserver run is still active'
) || exit 1
echo 'ok: NFS server service, permissions, transport, export generation and rates'
