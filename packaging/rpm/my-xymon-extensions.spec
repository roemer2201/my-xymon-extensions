# RPM spec for my-xymon-extensions.
#
# Default layout matches the Terabithia xymon-client builds
# (XYMONHOME=/usr/lib64/xymon/client). Override at build time for other
# layouts, e.g.:
#   rpmbuild ... --define 'xymonhome /usr/share/xymon-client'
%{!?xymonhome: %global xymonhome /usr/lib64/xymon/client}

# The package requires the Xymon client package by default. A Xymon
# client compiled and installed by hand is in no rpm database, so that
# dependency could never be satisfied there:
#   rpmbuild ... --define 'xymonhome /usr/local/xymon/client' --without clientdep
# builds a package without it. packaging/rpm/build.sh takes both
# through RPM_XYMONHOME and RPM_CLIENTDEP=no.
%bcond_without clientdep

Name:           my-xymon-extensions
Version:        %{?pkgver}%{!?pkgver:0.0.0}
Release:        1%{?dist}
Summary:        Portable Xymon client extensions
License:        TBD
URL:            https://github.com/roemer2201/my-xymon-extensions
Source0:        %{name}-%{version}.tar.gz
BuildArch:      noarch
Requires:       smartmontools
Recommends:     curl
# "xymon-client" matches the Terabithia package name (EPEL has no
# Xymon package); rebuild with --define 'xymonclientpkg <name>' for
# other builds.
%{!?xymonclientpkg: %global xymonclientpkg xymon-client}
%if %{with clientdep}
Requires:       %{xymonclientpkg}
%endif

%description
Custom monitoring tests (extensions) for the Xymon systems monitor.

Included extensions:
* smart - S.M.A.R.T. disk health monitoring for SATA/ATA, NVMe and
  basic SAS disks, plus eMMC wear/pre-EOL health (via mmc-utils),
  with vendor-normalized metrics, thresholds and per-disk RRD
  graphing support.
* temp - all hardware temperature sensors from the Linux
  hwmon/thermal sysfs, per-sensor thresholds and RRD graphing.
* la - load average with per-CPU-core thresholds (task disabled by
  default: the Xymon client already covers this on full clients).
* memory - memory utilization in percent (task disabled by default:
  the Xymon client already covers this on full clients).
* disk - filesystem usage from df with global and per-mount
  thresholds, reporting into the standard "disk" column for
  clientless hosts (task disabled by default: the Xymon client
  already covers this on full clients).
* opkg - pending package updates on opkg-based systems
  (OpenWrt/TurrisOS; task disabled by default: hosts with a full
  Xymon client have no opkg).
* wifi - Wi-Fi access point metadata via iw/nl80211 (task disabled by
  default: full clients are rarely APs): client counts, channel
  utilization, airtime, throughput, TX retries and noise floor with
  RRD graphing; informational only.
* if_link - network interface link state changes from the kernel's
  carrier counters: counts every link down/up transition per port,
  including short flaps between two polls, with optional per-port
  thresholds and RRD graphs; Linux-only, green until thresholds are
  configured.
* btrfs - btrfs filesystem health: missing or read-only devices,
  degraded mounts, device error counters, unallocated space and
  metadata usage, scrub age and result, throughput, IOPS and commit
  times with RRD graphs. Linux-only; stock EL kernels have no btrfs,
  so the column is clear there.
* procs - process checks for clientless hosts: sends the process list
  to the Xymon server as a client message, so the PROC rules of
  analysis.cfg build the standard "procs" column; optionally checks
  PROC-style rules on the host itself (task disabled by default: the
  Xymon client already covers this on full clients).
* dnf - pending package updates, the dnf counterpart of the "apt"
  check from Debian's hobbit-plugins: security advisories by severity
  (dnf updateinfo), other updates, no enabled repository, repository
  metadata nobody refreshes any more and a pending kernel reboot, with
  an overview at the top of the status and RRD graphs. Reads dnf's
  system cache only (dnf -C): no downloads, no root rights. Active out
  of the box in this package.
* libvirt - QEMU/KVM guest states over the read-only libvirt system
  socket: red when a required guest is missing or not running, or the
  query fails, with RRD graphs of CPU, QEMU resident memory, network
  and disk throughput per guest. Ships disabled.
* nfsserver - Linux kernel NFS server (nfsd), read from /proc and
  /var/lib/nfs/etab without root rights: red without nfsd threads or
  listeners, or when a required listener or a configured or required
  export is missing, with RRD graphs of NFSv3/v4 operation rates, RPC
  calls and errors, payload throughput, reply and file cache and,
  where the kernel provides them, per-export throughput and
  RPC-over-RDMA counters. Ships disabled. On kernels before 5.12 (EL8),
  whose nfsd byte counters are 32 bit, an optional sampler task reads
  them every second and counts their wraps for the throughput graph.
* nfsclient - Linux NFS client statistics from /proc/self/mountstats,
  without root rights: per mount and per NFS operation the calls,
  round trip and total time per call, errors, retransmissions and
  timeouts, READ/WRITE throughput and size, and per RPC transport
  the requests in flight and reconnects; red for a missing required
  mount. Ships disabled.
* xymonext - what the extensions above cost this host: wall clock
  time, CPU time and the number of bytes each test sends to the
  Xymon server, measured on every run and reported in one
  "xymonext" column with RRD graphs per test. The clientlaunch.d
  snippets call the extensions through its wrapper; measuring can be
  turned off in xymonext.cfg.

%prep
%setup -q

%install
sh packaging/common/stage.sh "%{buildroot}" \
    "%{xymonhome}/ext" \
    "%{xymonhome}/etc" \
    "%{xymonhome}/etc/clientlaunch.d" \
    "%{_docdir}/%{name}"

# The claude helper is run as root through sudo, so it must not sit
# where the xymon user can replace it - and a Xymon built from the
# sources hands its client directory and ext/ to that user ("make
# install" chowns them). Every layout of this package therefore puts
# the helper root-owned below %{_libexecdir}, and claude.sh looks there
# unless CLAUDE_HELPER says otherwise.
claudehelper="%{_libexecdir}/%{name}/claude-expiry.sh"
claudesh="%{buildroot}%{xymonhome}/ext/claude.sh"
mkdir -p "%{buildroot}%{_libexecdir}/%{name}"
mv "%{buildroot}%{xymonhome}/ext/claude-expiry.sh" "%{buildroot}$claudehelper" || exit 1
sed "s|^CLAUDE_HELPER=\"\${CLAUDE_HELPER:-}\"|CLAUDE_HELPER=\"\${CLAUDE_HELPER:-$claudehelper}\"|" \
    "$claudesh" > "$claudesh.new"
if cmp -s "$claudesh" "$claudesh.new"; then
    echo "ext/claude.sh: no empty CLAUDE_HELPER default to replace" >&2
    exit 1
fi
mv "$claudesh.new" "$claudesh"
chmod 0755 "$claudesh"

# The temp launch snippet is left out by stage.sh, because Debian's
# hobbit-plugins owns clientlaunch.d/temp.cfg there. EL has no
# hobbit-plugins, so this package installs the copy from the docs.
tempsnippet="%{buildroot}%{xymonhome}/etc/clientlaunch.d/temp.cfg"
cp "%{buildroot}%{_docdir}/%{name}/temp/clientlaunch.d/temp.cfg" "$tempsnippet" || exit 1
chmod 0644 "$tempsnippet"

# The shared launch snippet of the dnf extension ships disabled: the
# deb and FreeBSD packages install it on hosts without dnf. Every host
# this package is installed on has dnf, so the task is enabled here.
# (No "sed -i": this spec keeps to what the other package builds may
# use, see CLAUDE.md.)
dnfsnippet="%{buildroot}%{xymonhome}/etc/clientlaunch.d/dnf.cfg"
grep -v '^[[:space:]]*DISABLED[[:space:]]*$' "$dnfsnippet" > "$dnfsnippet.new"
if cmp -s "$dnfsnippet" "$dnfsnippet.new" ||
   ! grep -q '^\[dnf\]$' "$dnfsnippet.new"; then
    echo "clientlaunch.d/dnf.cfg: no DISABLED line to remove, or no [dnf] task" >&2
    exit 1
fi
mv "$dnfsnippet.new" "$dnfsnippet"
chmod 0644 "$dnfsnippet"

%files
%{xymonhome}/ext/smart.sh
%{xymonhome}/ext/temp.sh
%{xymonhome}/ext/la.sh
%{xymonhome}/ext/memory.sh
%{xymonhome}/ext/disk.sh
%{xymonhome}/ext/opkg.sh
%config(noreplace) %{xymonhome}/etc/my-xymon-extensions/smart.cfg
%config(noreplace) %{xymonhome}/etc/my-xymon-extensions/temp.cfg
%config(noreplace) %{xymonhome}/etc/my-xymon-extensions/la.cfg
%config(noreplace) %{xymonhome}/etc/my-xymon-extensions/memory.cfg
%config(noreplace) %{xymonhome}/etc/my-xymon-extensions/disk.cfg
%config(noreplace) %{xymonhome}/etc/my-xymon-extensions/opkg.cfg
%dir %{xymonhome}/etc/my-xymon-extensions
%dir %{xymonhome}/etc/clientlaunch.d
%config(noreplace) %{xymonhome}/etc/clientlaunch.d/smart.cfg
%config(noreplace) %{xymonhome}/etc/clientlaunch.d/temp.cfg
%config(noreplace) %{xymonhome}/etc/clientlaunch.d/la.cfg
%config(noreplace) %{xymonhome}/etc/clientlaunch.d/memory.cfg
%config(noreplace) %{xymonhome}/etc/clientlaunch.d/disk.cfg
%config(noreplace) %{xymonhome}/etc/clientlaunch.d/opkg.cfg
%{xymonhome}/ext/wifi.sh
%config(noreplace) %{xymonhome}/etc/my-xymon-extensions/wifi.cfg
%config(noreplace) %{xymonhome}/etc/clientlaunch.d/wifi.cfg
%{xymonhome}/ext/if_link.sh
%config(noreplace) %{xymonhome}/etc/my-xymon-extensions/if_link.cfg
%config(noreplace) %{xymonhome}/etc/clientlaunch.d/if_link.cfg
%{xymonhome}/ext/lxc.sh
%config(noreplace) %{xymonhome}/etc/my-xymon-extensions/lxc.cfg
%config(noreplace) %{xymonhome}/etc/clientlaunch.d/lxc.cfg
%{xymonhome}/ext/claude.sh
%dir %{_libexecdir}/%{name}
%{_libexecdir}/%{name}/claude-expiry.sh
%config(noreplace) %{xymonhome}/etc/my-xymon-extensions/claude.cfg
%config(noreplace) %{xymonhome}/etc/clientlaunch.d/claude.cfg
%{xymonhome}/ext/systemd.sh
%config(noreplace) %{xymonhome}/etc/my-xymon-extensions/systemd.cfg
%config(noreplace) %{xymonhome}/etc/clientlaunch.d/systemd.cfg
%{xymonhome}/ext/bcache.sh
%config(noreplace) %{xymonhome}/etc/my-xymon-extensions/bcache.cfg
%config(noreplace) %{xymonhome}/etc/clientlaunch.d/bcache.cfg
%{xymonhome}/ext/btrfs.sh
%config(noreplace) %{xymonhome}/etc/my-xymon-extensions/btrfs.cfg
%config(noreplace) %{xymonhome}/etc/clientlaunch.d/btrfs.cfg
%{xymonhome}/ext/procs.sh
%config(noreplace) %{xymonhome}/etc/my-xymon-extensions/procs.cfg
%config(noreplace) %{xymonhome}/etc/clientlaunch.d/procs.cfg
%{xymonhome}/ext/dnf.sh
%config(noreplace) %{xymonhome}/etc/my-xymon-extensions/dnf.cfg
%config(noreplace) %{xymonhome}/etc/clientlaunch.d/dnf.cfg
%{xymonhome}/ext/libvirt.sh
%{xymonhome}/ext/nfsserver.sh
%{xymonhome}/ext/nfsserver.awk
%{xymonhome}/ext/nfsserver-sampler.sh
%{xymonhome}/ext/nfsclient.sh
%{xymonhome}/ext/nfsclient.awk
%config(noreplace) %{xymonhome}/etc/my-xymon-extensions/libvirt.cfg
%config(noreplace) %{xymonhome}/etc/my-xymon-extensions/nfsserver.cfg
%config(noreplace) %{xymonhome}/etc/clientlaunch.d/libvirt.cfg
%config(noreplace) %{xymonhome}/etc/clientlaunch.d/nfsserver.cfg
%config(noreplace) %{xymonhome}/etc/my-xymon-extensions/nfsclient.cfg
%config(noreplace) %{xymonhome}/etc/clientlaunch.d/nfsclient.cfg
%{xymonhome}/ext/xymonext.sh
%{xymonhome}/ext/xymonext-send.sh
%config(noreplace) %{xymonhome}/etc/my-xymon-extensions/xymonext.cfg
%{_docdir}/%{name}/

%pre
# Up to 0.19.0 the config files sat straight in etc/, 0.20.0 moved them
# to etc/my-xymon-extensions/ - and on rpm migrated nothing: the package
# installed fresh defaults in the new place, which the extensions read
# in preference, and the upgrade renamed an edited old file to .rpmsave.
# Note which files in the new place may be replaced with the admin's
# copy: those that do not exist yet (rpm is about to create them from
# the package) and those the installed package reports as unmodified.
# The move itself happens in posttrans, once rpm is done with the old
# files. Nothing here may fail the installation.
state=%{_localstatedir}/lib/rpm-state/%{name}
new=%{xymonhome}/etc/my-xymon-extensions
rm -rf "$state"
mkdir -p "$state" || exit 0
: > "$state/replaceable"
verify=""
if [ "$1" -ge 2 ]; then
    verify=$(rpm -V --nodeps %{name} 2>/dev/null)
fi
for cfg in smart temp la memory disk opkg wifi \
    if_link lxc claude systemd bcache btrfs procs dnf xymonext; do
    if [ ! -e "$new/$cfg.cfg" ]; then
        echo "$cfg" >> "$state/replaceable"
    elif [ "$1" -ge 2 ] && ! echo "$verify" | grep -q " $new/$cfg.cfg\$"; then
        echo "$cfg" >> "$state/replaceable"
    fi
done
exit 0

%posttrans
# Second half of the migration prepared in pre. The admin's copy is the
# old file if it is still there (never owned by rpm, e.g. a tarball
# install) or the .rpmsave the upgrade made of an edited one; an
# unmodified old file is gone by now and needs nothing. It replaces the
# new file only where pre allowed it - an edited new file is never
# overwritten, the admin is told instead.
state=%{_localstatedir}/lib/rpm-state/%{name}
old=%{xymonhome}/etc
new=%{xymonhome}/etc/my-xymon-extensions
for cfg in smart temp la memory disk opkg wifi \
    if_link lxc claude systemd bcache btrfs procs dnf xymonext; do
    if [ -f "$old/$cfg.cfg.rpmsave" ]; then
        src="$old/$cfg.cfg.rpmsave"
    elif [ -f "$old/$cfg.cfg" ]; then
        src="$old/$cfg.cfg"
    else
        continue
    fi
    dst="$new/$cfg.cfg"
    if [ -f "$dst" ] && [ "$(cksum < "$src")" = "$(cksum < "$dst")" ]; then
        rm -f "$src"
    elif [ ! -f "$dst" ] || grep -qx "$cfg" "$state/replaceable" 2>/dev/null; then
        mkdir -p "$new"
        if [ -f "$dst" ]; then
            mv -f "$dst" "$dst.rpmnew"
        fi
        if mv -f "$src" "$dst"; then
            echo "my-xymon-extensions: moved your $src to $dst"
        fi
    else
        echo "my-xymon-extensions: WARNING: $src and $dst are both"
        echo " edited; only the latter is read. Merge, then delete $src."
    fi
done
rm -rf "$state"
exit 0

%post
cat <<'EOF'
my-xymon-extensions: the per-extension configuration lives in
 %{xymonhome}/etc/my-xymon-extensions/ (up to 0.19.0 it sat straight
 in %{xymonhome}/etc). A config you had edited in the old place is
 moved over at the end of this transaction; the package default is
 then kept next to it as <name>.cfg.rpmnew.
To activate the "smart" extension:
 1. Grant the xymon user access to smartctl - see
    %{_docdir}/%{name}/smart/sudoers.example
    (every rule there ships commented out: uncomment ONE variant;
    A and B allow only the queries the extension makes; A needs
    sudo 1.9.10 or later ("sudo -V"; EL 8 has 1.9.5p2) and is a
    syntax error before - use B there; install it with visudo -f)
 2. Make sure clientlaunch.cfg loads the client drop-in directory
    (add this line once if it is missing):
      directory %{xymonhome}/etc/clientlaunch.d
    Where the Xymon server's tasks.cfg starts this client (server and
    client built from one source tree), the line goes into tasks.cfg
    instead - the check below names the file.
    NOTE: up to version 0.14.0 the snippets went to etc/tasks.d and
    that is what the line said. tasks.d belongs to the SERVER's
    xymonlaunch (tasks.cfg) - on a host that is server and client,
    a snippet there is picked up by both launchers and the extension
    runs twice. Point the line at clientlaunch.d and delete any
    leftovers in etc/tasks.d (rpm keeps edited ones as .rpmsave).
 3. Restart the Xymon client service.
The FRITZ!Box extensions "fritzdsl" and "fritzwan" are no longer part
 of this package: since 0.29.0 they are modules of the server-only
 fritzbox collector (my-xymon-extensions-server, Debian/Ubuntu). rpm
 keeps configs you had edited as .rpmsave.
The "temp" extension (all hardware temperature sensors) is active out
 of the box and adds a "temp" column; hosts without sensors, such as
 most VMs, report it clear. Since 0.36.0 this package installs its
 launch snippet itself (the deb cannot: Debian's hobbit-plugins owns
 that file name). A [temp] task you added by hand is merged with it;
 a task of another name that runs temp.sh would run twice.
The "wifi" extension ships disabled too: enable it (remove the
 DISABLED line from the clientlaunch.d snippet) only on a Linux
 access point with iw installed.
The "procs" extension ships disabled: a full Xymon client already
 sends the process list itself. It is meant for hosts without one.
The "if_link" extension (link state changes per network interface)
 is active out of the box and adds an "if_link" column. It stays
 green until you configure thresholds in %{xymonhome}/etc/my-xymon-extensions/if_link.cfg.
The "systemd" extension is active out of the box and adds a "systemd"
 column: system state, failed units and automatic service restarts
 (a restart keeps the column yellow for 30 minutes). List the units
 that must run in SYSD_REQUIRED, or set SYSD_ENABLE="no" to switch it
 off, in %{xymonhome}/etc/my-xymon-extensions/systemd.cfg.
On a Linux kernel NFS server, remove DISABLED from [nfsserver] in
 %{xymonhome}/etc/clientlaunch.d/nfsserver.cfg. Both tasks ship disabled.
 Enable [nfsserver-sampler] in the same file only on kernels before 5.12
 to collect global byte rates. Linux 5.12 and later supplies them directly.
On an NFS client, remove DISABLED from [nfsclient] in
 %{xymonhome}/etc/clientlaunch.d/nfsclient.cfg. With many (auto)mounts,
 select them with NFSCLIENT_MOUNTS in my-xymon-extensions/nfsclient.cfg.

The "bcache" extension ships disabled: on a host with bcache devices,
 uncomment the task in %{xymonhome}/etc/clientlaunch.d/bcache.cfg. It needs
 no configuration; if $XYMONTMP is a tmpfs, set BCACHE_STATEDIR in
 %{xymonhome}/etc/my-xymon-extensions/bcache.cfg so that vanished devices
 are still detected after a reboot.
The "btrfs" extension is active out of the box and adds a "btrfs"
 column for every mounted btrfs filesystem. Stock EL kernels have no
 btrfs, so the column is clear unless a btrfs-enabled kernel is used;
 set BTRFS_ENABLE="no" in %{xymonhome}/etc/my-xymon-extensions/btrfs.cfg
 to silence it.
The "dnf" extension is active out of the box and adds a "dnf" column:
 pending security updates by severity (red: critical and important),
 other updates, repositories without current metadata and a pending
 kernel reboot. It calls dnf with -C only, i.e. it reads the system
 cache in /var/cache/dnf; root keeps that cache
 current, normally through dnf-makecache.timer:
   systemctl is-enabled dnf-makecache.timer
 Colors and the age limit (DNF_MAXAGE, 72 hours) are set in
 %{xymonhome}/etc/my-xymon-extensions/dnf.cfg.
The "lxc" extension ships disabled: on an LXC host, remove the
 DISABLED line from %{xymonhome}/etc/clientlaunch.d/lxc.cfg. Which
 containers are supposed to run is detected automatically
 (lxc.start.auto, /etc/config/lxc-auto, lxc-autostart); LXC_REQUIRED
 in %{xymonhome}/etc/my-xymon-extensions/lxc.cfg overrides that with an explicit list.
The "claude" extension ships disabled: it reports how much longer the
 Claude Code login of an account is valid (yellow 10 days before it
 expires, red 5 days). The credentials file is mode 0600 in a private
 home directory, so allow the xymon user to run the reader,
 %{_libexecdir}/%{name}/claude-expiry.sh, as root -
 see %{_docdir}/%{name}/claude/sudoers.example, which ships one line
 for the "root" account - list the accounts to check in
 CLAUDE_ACCOUNTS in %{xymonhome}/etc/my-xymon-extensions/claude.cfg and uncomment the task
 in %{xymonhome}/etc/clientlaunch.d/claude.cfg.
Every task now runs through %{xymonhome}/ext/xymonext.sh, which
 measures the extension and adds an "xymonext" column with runtime,
 CPU time and traffic per test. Set XYMONEXT_ENABLE="no" in
 %{xymonhome}/etc/my-xymon-extensions/xymonext.cfg to run the extensions directly again.
RRD graphs need a one-time setup on the Xymon SERVER (not here):
 ready-made drop-in files for its xymonserver.d, graphs.d and
 rrddefinitions.d directories ship in
 %{_docdir}/%{name}/<extension>/server/ - copy them over and restart
 Xymon there; see the README.md next to them.
EOF
# None of the snippets is read unless the launcher that starts the
# client includes the drop-in directory, and a Xymon built from the
# sources does not. Neither file is ours to edit (they belong to the
# xymon-client package or to the admin), so say exactly what is
# missing.
# stackio.c resolves relative directory names against the main config
# file. It does not expand variables or strip trailing comments.
reads_dropin() {
    wanted=$(cd "%{xymonhome}/etc/clientlaunch.d" 2>/dev/null && pwd -P) || return 1
    awk '{
        sub(/^[ \t]*/, ""); sub(/^optional[ \t]+/, "")
        if (sub(/^directory[ \t]+/, "")) { sub(/[[:space:]]+$/, ""); print }
    }' "$1" | (
        while IFS= read -r dir; do
            case "$dir" in /*) ;; *) dir="${1%/*}/$dir" ;; esac
            actual=$(cd "$dir" 2>/dev/null && pwd -P) || continue
            [ "$actual" != "$wanted" ] || exit 0
        done
        exit 1
    )
}
launchcfg=%{xymonhome}/etc/clientlaunch.cfg
# Server and client from one source build: the server's xymonlaunch
# starts the client itself (tasks.cfg, task [xymonclient], CMD
# <client>/bin/xymonclient.sh), and clientlaunch.cfg is never read.
# The build puts the server at $XYMONTOPDIR/server and the client at
# $XYMONTOPDIR/client (build/Makefile.rules), so that tasks.cfg sits
# next to this client. It counts only if an enabled task runs THIS
# client's xymonclient.sh - written out, or as $XYMONCLIENTHOME, which
# the server's xymonserver.cfg defines.
servetc=%{xymonhome}/../server/etc
taskscfg=""
if [ -f "$servetc/tasks.cfg" ]; then
    clientbin=$(cd %{xymonhome}/bin 2>/dev/null && pwd -P)
    xch=$(sed -n 's/^[[:space:]]*XYMONCLIENTHOME="\{0,1\}\([^"[:space:]]*\).*/\1/p' \
        "$servetc/xymonserver.cfg" 2>/dev/null | tail -n 1)
    clientcmds=$(awk '
        /^[[:space:]]*\[[^]]*\]/ {
            task = $0; sub(/^[[:space:]]*\[/, "", task); sub(/\].*/, "", task); next
        }
        task != "" && toupper($1) == "CMD" && $2 !~ /^[+-]/ { cmd[task] = $2 }
        task != "" && toupper($0) ~ /^[[:space:]]*DISABLED[[:space:]]*(#.*)?$/ { off[task] = 1 }
        task != "" && toupper($0) ~ /^[[:space:]]*ENABLED[[:space:]]*(#.*)?$/ { off[task] = 0 }
        END { for (t in cmd) if (!off[t] && cmd[t] ~ /(^|\/)xymonclient\.sh$/) print cmd[t] }' "$servetc/tasks.cfg")
    for cmd in $clientcmds; do
        case "$cmd" in
            '$XYMONCLIENTHOME/'*|'${XYMONCLIENTHOME}/'*)
                [ -n "$xch" ] || continue
                cmd="$xch/${cmd#*/}" ;;
        esac
        cmddir=$(cd "$(dirname "$cmd")" 2>/dev/null && pwd -P)
        if [ -n "$clientbin" ] && [ "$cmddir" = "$clientbin" ]; then
            taskscfg="$(cd "$servetc" && pwd -P)/tasks.cfg"
        fi
    done
fi
if [ -n "$taskscfg" ]; then
    if ! reads_dropin "$taskscfg"; then
        cat <<EOF
 TODO: on this host the Xymon SERVER starts the client: a task in
   $taskscfg
 runs xymonclient.sh, and clientlaunch.cfg is not read at all. NONE
 of these extensions is started until tasks.cfg reads the drop-in
 directory. Add this line at the end of that file and restart Xymon
 (xymon.sh restart, or the service unit that starts it):
   directory %{xymonhome}/etc/clientlaunch.d
 Put the line into tasks.cfg only, not into both files: should
 clientlaunch.cfg ever be started too (runclient.sh), every extension
 would run twice. The snippets stay in clientlaunch.d - never move
 them to the server's tasks.d.
EOF
    fi
    if [ -f "$launchcfg" ] && reads_dropin "$launchcfg"; then
        cat <<EOF
 NOTE: $launchcfg
 reads the drop-in directory as well. The server's tasks.cfg starts the
 client on this host. Keep the line in tasks.cfg; remove it from clientlaunch.cfg.
EOF
    fi
elif [ -f "$launchcfg" ] && ! reads_dropin "$launchcfg"; then
    cat <<'EOF'
 TODO: clientlaunch.cfg does not read the drop-in directory yet, so
 NONE of these extensions is started. Add this line at the end of
   %{xymonhome}/etc/clientlaunch.cfg
 and restart the Xymon client:
   directory %{xymonhome}/etc/clientlaunch.d
EOF
fi
# A sudo rule must never name a script the xymon user can replace. A
# Xymon built from the sources gives the client directory and ext/ to
# that user ("make install" chowns them), so a rule pointing below it
# is a way to root. Warn where that is the case, and name the sudoers
# files that do point there.
unsafe=""
for dir in %{xymonhome} %{xymonhome}/ext; do
    [ -d "$dir" ] || continue
    if [ -n "$(find "$dir" -prune \( ! -user root -o -perm -0020 -o -perm -0002 \) 2>/dev/null)" ]; then
        unsafe="$unsafe $dir"
    fi
done
if [ -n "$unsafe" ]; then
    cat <<EOF
 WARNING: not only root can write to$unsafe.
 Never point a sudo rule at a script below %{xymonhome}: the xymon
 user could replace it and run anything as root. This package installs
 its sudo helper as %{_libexecdir}/%{name}/claude-expiry.sh
 for that reason; name that path in a rule.
EOF
    for rules in %{_sysconfdir}/sudoers %{_sysconfdir}/sudoers.d/*; do
        [ -f "$rules" ] || continue
        if grep -v '^[[:space:]]*#' "$rules" 2>/dev/null | grep -q "%{xymonhome}/"; then
            echo "   $rules has a rule naming a path below %{xymonhome}"
        fi
    done
fi
# Up to 0.35.1 the helper sat in ext/; a rule naming it there no longer
# matches what claude.sh calls.
for rules in %{_sysconfdir}/sudoers %{_sysconfdir}/sudoers.d/*; do
    [ -f "$rules" ] || continue
    if grep -v '^[[:space:]]*#' "$rules" 2>/dev/null | grep -q "/ext/claude-expiry\.sh"; then
        echo " NOTE: $rules names ext/claude-expiry.sh. The rpm installs the"
        echo " helper as %{_libexecdir}/%{name}/claude-expiry.sh now - change the rule."
    fi
done
exit 0

%changelog
* Wed Dec 23 2026 roemer2201 <r.oliver@web.de> - 0.44.0-1
- dnf: every query runs with --assumeno and without stdin. Without
  access to the key of signed metadata (repo_gpgcheck=1) dnf downloads
  the key and asks whether to import it, which could block the test.
- dnf: new setting DNF_NO_REPO_GPGCHECK, a list of repositories whose
  cached metadata is read with --setopt=REPO.repo_gpgcheck=0, which
  avoids the download and the question. Empty by default; no other
  signature check is changed.
- dnf: a repository that cannot be loaded is named and left out, also
  with skip_if_unavailable=1. Confirmed updates of the other
  repositories are still reported (critical ones red), without partial
  counts in the graphs; so far one such repository made the whole
  status unknown.
- dnf: a query that finds no cache because root refreshes it at that
  moment is repeated once (DNF_RETRY_DELAY, 5 seconds).

* Tue Dec 22 2026 roemer2201 <r.oliver@web.de> - 0.43.0-1
- smart: the status text is closed to the server's NCV parser, which
  made RRD files such as smart,crc.rrd of it, with the values of all
  disks mixed up (see the server README for how to find and delete
  them). EXCLUDE is compared with the device path alone, so a pattern
  ending in "$" works. Auto-discovery takes device paths only, not the
  first word of a smartctl warning.
- temp: hwmon sensors with implausible values only no longer hide the
  thermal zones, and a host without any plausible value is clear, not
  green.
- disk: a filesystem whose device name contains blanks (CIFS shares) was
  left out silently. Blanks count as "_" in the table and DISK_EXCLUDE.
- opkg: the leftover list of a removed feed no longer triggers "opkg
  update" in every run (or a permanent warning with OPKG_UPDATE=never).
  Nor do lists downloaded by GNU wget, which carry the date of the
  server: the time of the last successful update is remembered. A feed
  without a list is refreshed and named (at least yellow), the updates
  of the other feeds are still reported. Failed updates are repeated
  after 5 to 60 minutes (OPKG_RETRY), not in every run. New setting
  OPKG_LIFETIME for intervals above 30 minutes.
- xymonext: a state file the user cannot read (left by a run as root)
  no longer empties the table and turns the column green.
- nfsclient, nfsserver: no stat(1) needed for the state directory; the
  BusyBox of OpenWrt has none, so every run but the first was yellow.
- fritzbox (server): fritzlog reports an entry once, whatever its time
  stamp says. Entries dated 01.01.70 (box without the time) or from
  before the end of daylight saving time counted as new in every poll
  and kept the column yellow. The stamp in "[2 Meldungen seit ...]"
  starts no entry of its own. Keep fingerprints instead of raw log
  messages and report the first entry after a valid empty log. A
  server error for /igddesc.xml is no longer reported as a changed
  exposure setting.
- fritzbox, fritz-wifi (server): retries for devices that are off leave
  time for the devices polled after them, even if a retry wakes up late.
- FreeBSD: the package manifest could not be parsed by pkg(8).

* Fri Dec 18 2026 roemer2201 <r.oliver@web.de> - 0.42.0-1
- nfsclient: new extension, Linux NFS client statistics from
  /proc/self/mountstats without root rights: per mount and per NFS
  operation used since the mount the calls, round trip, queue and total
  time per call, errors, retransmissions and timeouts; READ/WRITE
  throughput and size; bytes of applications against bytes from the
  server; per RPC transport set, the sends, requests in flight, backlog
  and reconnects. Match shared observations without merging different
  transport sets; keep incomplete totals unknown and split large
  reports into bounded native trends messages. Graphs per
  operation on the status page and all operations on the trends page.
  Red for a missing required mount, yellow for retransmissions,
  timeouts or a READ/WRITE time limit. Reconnects are graphed but do
  not color the column by default (NFSCLIENT_RECONNECT_COLOR): the
  kernel closes idle TCP connections after 5 minutes, so NFSv3 mounts
  with pauses and lightly used nconnect transports reconnect regularly.
  A new source port retains its baseline when it has a single match
  and the connect counter advanced. Ambiguous transport totals stay
  unknown. The summary adds up READ and WRITE over the mounts with
  known rates and says how many those are, so a new (autofs) mount
  neither hides the sum nor passes for the total. The task ships
  disabled.

* Fri Dec 18 2026 roemer2201 <r.oliver@web.de> - 0.41.0-1
- Tasks run every 4 minutes: the client snippets (smart was 10m, the
  rest 5m), the server tasks of fritzbox, fritz-wifi and powerline
  (MAXTIME stays 4m; xymonlaunch never starts a run while the previous
  one is running) and the cron examples of the standalone runner (*/4,
  was */10). A value that comes more than 600 s after the previous one
  is unknown to the RRDs, so smart and the standalone hosts had gaps in
  every graph. Unchanged: the nfsserver-sampler's 1-minute restart
  check, opkg (6h) and claude (15m).
- if_link and systemd: normalize graph samples by the actual time
  between polls. Keep existing GAUGE files on a five-minute reference
  scale so a different task interval does not bias the graph total.
- opkg: OPKG_TIMEOUT defaults to 180 s (was 300 s), leaving time for
  the rest of the 4-minute cron batch. The standalone runner uses flock
  to skip overlapping runs; the OpenWrt package depends on flock.
- Upgrades keep task files that were edited locally (e.g. to remove
  DISABLED), so those keep their old interval: merge the .rpmnew /
  .dpkg-dist file. Installed crontabs of the standalone runner are not
  changed either.

* Fri Dec 18 2026 roemer2201 <r.oliver@web.de> - 0.40.1-1
- nfsserver: keep byte throughput available when the sampler's READ/WRITE
  counters are incomplete or unexpectedly wide. Restart only the I/O
  size baseline when operation statistics disappear, change or recover.

* Fri Dec 18 2026 roemer2201 <r.oliver@web.de> - 0.40.0-1
- dnf: the graphed values travel at the end of the status, as
  "name : value" lines in an HTML comment that NCV reads, instead of a
  separate data message. New values: other updates, packages per
  severity, reboot pending, enabled repositories and those with
  problems, metadata age (freshest, oldest, limit), days since the last
  package installation (rpm -qa, reused with dnf's answers; new
  settings DNF_INSTALL_AGE and DNF_RPM_BIN), run time and reused
  answers. A value that is not known is left out.
- dnf server drop-ins: SPLITNCV_dnf (one dnf,<name>.rrd per value)
  instead of NCV_dnf into one dnf.rrd, whose history is not carried
  over. New graphs dnfcve, dnfrepo, dnfreboot, dnfage and dnfrun,
  dnfupd stacked by severity, and a "dnf" graph on the trends page.
  Install the server drop-ins before the new clients.

* Wed Dec 16 2026 roemer2201 <r.oliver@web.de> - 0.39.2-1
- smart: sudoers.example and the README said variant A (regular
  expressions) matches nothing on sudo before 1.9.10. On EL 8 and
  older EL 9 (sudo 1.9.5p2) it is a syntax error: the "," in its device
  type list separates commands there; current Rocky Linux 9 ships sudo
  1.9.17p2. Variant A is now marked "not before sudo 1.9.10",
  variant B recommends stable /dev/disk/by-id paths with matching device
  lines (needed anyway next to SAN LUNs or multipath devices), and the
  install notes name visudo -f and mode 0440.
- CI: build the rpm on Rocky Linux 8 as well, and check the sudoers
  variants against the visudo of Rocky Linux 8, 9 and 10.
- nfsserver graphs: every legend shows cur, min, max and avg (was cur
  only), with the columns aligned within each graph.
- nfsserver: show throughput and mean KiB per READ and WRITE on the
  status page. I/O size uses byte and operation deltas from the same
  kernel snapshots, including NFSv2 operations when present. With the
  sampler (kernels before 5.12), the sampler also counts READ and WRITE
  in its snapshots (rops/wops in its state), so the size covers exactly
  its byte window. server/README.md shows how to go back to the four
  graphs.

* Tue Dec 01 2026 roemer2201 <r.oliver@web.de> - 0.39.1-1
- nfsserver: show the four core graphs on the status page and discover
  optional graphs on the Trends page. Skip unregistered export paths
  when etab is available, including the implicit NFSv4 root.
- Explain the disabled NFS server and byte sampler tasks at install time.

* Sat Nov 28 2026 roemer2201 <r.oliver@web.de> - 0.39.0-1
- nfsserver-sampler: with SAMPLER_DIR=auto, publish totals on a usable
  tmpfs or ramfs at /dev/shm for UIDs up to 999 instead of a disk-backed
  filesystem. Use XYMONTMP otherwise. The UID cutoff avoids logind IPC
  cleanup for ordinary login users on typical installations. nfsserver
  reads totals from a private directory with mode 700. Restart the
  Xymon client after upgrading from 0.38 or changing SAMPLER_DIR.

* Sat Nov 28 2026 roemer2201 <r.oliver@web.de> - 0.38.0-1
- nfsserver: nfsserver-sampler, an optional long-running task for kernels
  before 5.12 (EL8) that samples nfsd's 32-bit byte counters every second
  (or 0.5 s), counts their wraps and publishes 64-bit totals; with
  GLOBAL_BYTES=auto nfsserver graphs the byte rates from them. Intervals
  in which a wrap could go unnoticed at SAMPLER_MAX_GBIT make the rate of
  their window unknown. Stale detection follows the publication cadence,
  and a stopped sampler leaves a gap. The task ships disabled, stops
  with xymonlaunch and is skipped by the standalone runner.

* Fri Nov 27 2026 roemer2201 <r.oliver@web.de> - 0.37.0-1
- Add opt-in Linux kernel NFS server monitoring and performance graphs.

* Wed Nov 18 2026 roemer2201 <r.oliver@web.de> - 0.36.1-1
- dnf: validate cached answers against repomd.xml and changes since the
  query started; publish them atomically and disable reuse in shared
  temporary directories. Ignore SQLite *-shm updates from RPM readers;
  changes to the database or its write-ahead log still invalidate answers
- rpm post-install: match the actual client drop-in directory and honor
  later task overrides on source-built server/client hosts; clarify which
  launcher to restart, including installations using a service unit
- source server install: keep local configuration, offer changed defaults
  as .rpmnew, and refresh programs and docs without interactive prompts
- smart: validate examples with rules supported by each sudo parser;
  document the Rocky 10.3 SMART and dnf reuse checks and clarify the
  packaged Claude helper default

* Wed Nov 18 2026 roemer2201 <r.oliver@web.de> - 0.36.0-1
- post-install: on a host where Xymon server and client were built
  from one source tree, the server's tasks.cfg starts the client and
  clientlaunch.cfg is never read. The check now finds such a tasks.cfg
  next to the client (an enabled task running this client's
  xymonclient.sh) and asks for the drop-in line there - in that file
  only - instead of in clientlaunch.cfg, where it changed nothing. It
  still edits neither file
- smart: sudoers.example claimed its rule allowed only read-only
  queries; a rule without arguments allows ANY smartctl arguments. The
  file now offers restricted rules for exactly the calls smart.sh
  makes - regular expressions (sudo 1.9.10+) or exact lines per disk
  (older sudo, sudo-rs on Ubuntu 26.04) - next to the old broad rule.
  Every rule ships commented out: pick a variant when installing it
- claude: the sudo helper claude-expiry.sh is now installed as
  /usr/libexec/my-xymon-extensions/claude-expiry.sh (root-owned, the
  same for every client directory) and is the default of the packaged
  claude.sh. Below a source-built client, ext/ belongs to the xymon
  user, who could replace a helper there and run anything as root.
  CHANGE an existing sudo rule to the new path; the post-install
  points out rules that still name ext/claude-expiry.sh
- post-install: warns when the client directory or ext/ can be written
  by anyone but root, and names sudoers files with rules below it
- claude: sudoers.example had the Debian path on its Rocky/EL line;
  one line per platform now
- temp: this package installs the launch snippet
  clientlaunch.d/temp.cfg (active) - EL has no hobbit-plugins, which
  owns that name on Debian. Hosts without sensors report the column
  clear. A [temp] task added by hand is merged with it by xymonlaunch
- dnf: reuses the answers of check-update and updateinfo for up to
  DNF_REUSE minutes (60) while the repository metadata, the rpm
  database, the dnf configuration and the boot id are unchanged - a
  run took about 8 s of CPU before. The report is built anew every
  time and says when answers were reused; DNF_REUSE=0 restores the old
  behavior
- docs: installing the server drop-ins without the Debian package
  (stage-server.sh recipe), what was checked in Xymon 4.3.30 (and that
  include/directory lines expand no variables), how soon a new dnf
  advisory shows up and how to verify the dnf test on a real host;
  EPEL has no Xymon package; no claim about drop-in lines in "current
  upstream" Xymon, which neither 4.3.30 nor the SVN trunk has

* Tue Nov 17 2026 roemer2201 <r.oliver@web.de> - 0.35.1-1
- dnf: a package that obsoletes older builds of its own name (the kmod
  packages of the CentOS Kmods SIG) is no longer reported as an update.
  dnf check-update pairs such installed builds with themselves under
  "Obsoleting Packages" and exits with 100, although dnf upgrade has
  nothing to do; the column stayed yellow and the "updates" graph
  counted them. Each pair is now decided on its own: no update if the
  obsoleting package is installed already or identical to the package
  it obsoletes. If only such pairs are listed, the column reports
  "packages up to date" instead of "update status unknown"

* Mon Nov 16 2026 roemer2201 <r.oliver@web.de> - 0.35.0-1
- new extension "libvirt" (column "libvirt", task disabled by default):
  states of the local QEMU/KVM guests over the read-only
  qemu:///system connection, red when a guest listed in
  LIBVIRT_REQUIRED is missing or not running, or when the query fails
  or times out; clear without virsh or timeout. Running guests supply
  CPU utilization, QEMU resident memory and network and disk
  throughput as native trends data; the graph definitions are in
  my-xymon-extensions-server.

* Tue Nov 10 2026 roemer2201 <r.oliver@web.de> - 0.34.0-1
- new extension "dnf" (column "dnf", active out of the box in this
  package): pending package updates on dnf-based systems, the
  counterpart of the "apt" check from Debian's hobbit-plugins. It
  reports security updates by the severity of their advisories
  (critical and important red, moderate, low and unknown yellow), other
  updates (yellow), a host without any enabled repository (yellow),
  repository metadata that is missing or older than DNF_MAXAGE hours
  (72, yellow) and a running kernel that is older than an installed
  kernel security update (yellow, DNF_REBOOT_COLOR="off" removes the
  check). Evaluated are "dnf check-update", "dnf updateinfo summary
  --updates --security" and "dnf updateinfo list --updates --security
  [--with-cve]", joined per package: target version, worst severity,
  advisory ids and the number of distinct CVEs. The status starts with
  an overview of all findings, so an alert mail shows them in its first
  lines. Every dnf call uses -C: the extension reads the system cache
  in /var/cache/dnf and downloads nothing, so it needs no root rights
  and no network access - root keeps the cache current
  (dnf-makecache.timer), and the age check is what notices when that
  stops. An enabled repository without cached primary metadata makes
  the result incomplete: what is known is still reported, but marked
  as partial. Eight values go to the server for two RRD graphs (drop-in
  files in the documentation directory), none while the result is
  unknown or incomplete. The task is shipped disabled in the other
  packages and enabled at build time in this one
- packaging: the dependency on the xymon-client rpm can be left out for
  a Xymon client compiled by hand, which no rpm database knows:
  "--without clientdep", or RPM_CLIENTDEP=no for build.sh and
  "make rpm"; RPM_XYMONHOME sets the client directory, e.g.
  RPM_XYMONHOME=/usr/local/xymon/client RPM_CLIENTDEP=no make rpm
- the post-install checks whether clientlaunch.cfg reads the
  clientlaunch.d drop-in directory and prints the line to add if it
  does not (a client built from the sources ships without it); up to
  now it only described the step

* Mon Nov 09 2026 roemer2201 <r.oliver@web.de> - 0.33.0-1
- smart accepts a known value per disk: "diskaccept <serial> <metric>
  <value>" in smart.cfg keeps that metric green on the disk with this
  serial number up to the value (spare: down to it), so a disk with a
  known, stable defect no longer keeps the column yellow for good. A
  worse value is checked against the normal thresholds again and its
  note names the accepted value; all other disks keep the normal
  thresholds. Accepted values are listed under the disk, an invalid
  line is ignored and named in a yellow note
- the smart graph definitions (smart/server/graphs.d/smart.cfg, shipped
  here as documentation for the Xymon server) show cur, min and max for
  every value in the legend: life used, available spare, reallocated,
  pending and uncorrectable sectors, interface CRC errors and NVMe
  media errors gained the missing min or max, and all smart graphs
  list them in the order cur, min, max. Min and max cover the period
  the graph shows, so e.g. the change of life used over 48 days can be
  read from the legend

* Thu Oct 22 2026 roemer2201 <r.oliver@web.de> - 0.32.0-1
- no change to this package. The server-only collectors fritzbox and
  fritz-wifi retry a request that failed in transport (connection reset
  or refused, timeout) up to two more times, 20 seconds apart, within
  the run budget (FRITZBOX_/FRITZ_WIFI_RETRIES, _RETRY_DELAY); only that
  request, the rest of the poll goes on. A request that needed a retry
  leaves an uncolored note in its column and a syslog message. Each run
  starts after a random pause of up to 10 seconds (_START_JITTER), so
  the two collectors rarely ask a device at the same moment. fritzbox
  columns after an unreachable request show its curl error again
  instead of "connection failed"

* Sun Oct 18 2026 roemer2201 <r.oliver@web.de> - 0.31.0-1
- no change to this package. The server-only fritzbox collector reports
  the WAN packet rate in fritzwan (pps_down/pps_up, new graph
  fritzwanpkt) and, in fritzsys, a user that still has the factory
  default password (FRITZBOX_SYS_DEFAULTPW_COLOR, yellow). fritzwan no
  longer computes a rate across the separate IGD and TR-064 counters
  when one poll had to fall back: the state records the counter source,
  so the first poll after the update shows no throughput. A WAN
  connection younger than the poll interval (a reconnect) gives no rate
  for that poll and a new baseline, so a counter reset is never taken
  for a 32-bit wrap

* Sun Oct 18 2026 roemer2201 <r.oliver@web.de> - 0.30.0-1
- new extension "procs" (column "procs", ships disabled): brings the
  standard process checks to hosts without a Xymon client. By default
  it sends the process list to the Xymon server as a minimal client
  message ([date] and [ps]), so the PROC rules of analysis.cfg build the
  "procs" column as for a full client, TRACK graphs included;
  PROCS_MODE="local" checks PROC-style rules from procs.cfg on the host
  and reports the column itself. procps-ng and FreeBSD ps run the full
  client's own command; BusyBox ps (stock OpenWrt) is rewritten into
  fixed columns with a CMD header, which the server needs to find the
  commands

* Sun Oct 18 2026 roemer2201 <r.oliver@web.de> - 0.29.2-1
- Full code review: propagate Xymon delivery failures, reserve private
  state temporary files, and avoid cwd-dependent glob filtering
- Correct LXC cgroup matching (exact names first, then LXC's -N retry
  names) and inventory errors, partial df output and mixed-age opkg
  package feeds
- smart: a device smartctl cannot open warns, a poll without usable
  data is clear; exit bit 2 warns only when the verdict or all metrics
  are missing (it also flags failed optional commands with complete
  output)
- Harden standalone extension names and recipient validation, use nc -N
  when supported; the server-only fritzbox collector keeps its exposure
  baseline on failed settings queries
- Add cross-extension regressions and a review report

* Sun Oct 18 2026 roemer2201 <r.oliver@web.de> - 0.29.1-1
- no change to this package. The server-only fritzbox collector cuts
  event log texts after 300 bytes (was 120) without splitting a UTF-8
  character and masks before the cut, and its README explains the dry
  run of the still disabled collector (--set FRITZBOX_ENABLED=1). The
  fritzdsl and fritzwan status pages show their graphs again (GRAPHS
  lacked the column entry), with new graphs for errors, reconnects and
  the WAN connection state; the status texts carry the values as a
  hidden NCV block

* Sat Oct 17 2026 roemer2201 <r.oliver@web.de> - 0.29.0-1
- fritzdsl and fritzwan leave this package: they are modules of the new
  server-only fritzbox collector (my-xymon-extensions-server,
  Debian/Ubuntu), which polls FRITZ!Box routers from the Xymon server
  and reports fritzdsl, fritzwan, fritzsys, fritzlog, fritzfw, fritzlan
  and fritztel. rpm keeps edited fritzdsl/fritzwan configs as .rpmsave;
  their settings map to fritzbox.cfg (see the fritzbox README). The RRD
  files and graphs on the Xymon server stay

* Fri Oct 16 2026 roemer2201 <r.oliver@web.de> - 0.28.1-1
- no change to this package. The opkg package (OpenWrt/TurrisOS) no
  longer keeps an unchanged pre-0.20.0 default config on an upgrade
  from 0.19.0 or older: its preinst compares the old file with the
  checksum opkg recorded at install time, and only an edited file
  replaces the new default (which then lands in <name>.cfg-opkg)

* Mon Oct 12 2026 roemer2201 <r.oliver@web.de> - 0.28.0-1
- new extension "bcache" (column "bcache", ships disabled): state of
  every bcache cache set, cache device and backing device from sysfs -
  red for an inconsistent backing device, one that is not running or
  has lost its cache set, io_disable, a cache exceeding the normal
  writeback caching cutoff, and devices that vanished since an earlier
  poll (remembered by UUID in BCACHE_STATEDIR); yellow for I/O errors,
  missing or invalid core attributes and softer conditions. RRD graphs
  of hit ratio, requests, dirty data, writeback rate, cache usage,
  bcacheN throughput and cache device I/O, named after the device UUIDs
  (server drop-ins)
- bcache: rates restart after a reboot (boot id in the state file),
  ambiguous 8-digit graph ids are rejected, the state file is private
  and replaced atomically, failed reports return a nonzero exit status

* Mon Oct 12 2026 roemer2201 <r.oliver@web.de> - 0.27.0-1
- new extension "btrfs" (column "btrfs", active by default, no root
  rights needed): every mounted btrfs filesystem with missing or
  read-only devices, degraded mounts, the device error counters
  (yellow while above zero, red for BTRFS_ERR_HOLD seconds after they
  grew), unallocated space, metadata usage once no new metadata chunk
  fits (the ENOSPC df does not show), the age of the last scrub and -
  as root or via sudo (BTRFS_SUDO) - its result. Throughput, IOPS,
  busiest device and transaction commits are graphed per filesystem
  via split-NCV (server drop-ins). Hosts without btrfs report clear

* Mon Oct 12 2026 roemer2201 <r.oliver@web.de> - 0.26.1-1
- smart: keep checking health when graph names collide; warn about
  different disks sharing a name and omit only duplicate RRD/DWPD data
- smart: compare numeric serials and aliases literally, including
  leading zeroes, and keep their DWPD histories separate
- smart: reserve space for metric suffixes in split-NCV's 200-character
  name limit and detect collisions after truncation

* Sun Oct 11 2026 roemer2201 <r.oliver@web.de> - 0.26.0-1
- smart: disks are named by their serial number instead of /dev/sdX
  (DEVICE_NAMING="serial", the new default), so RRD files and graphs
  follow a disk across reboots, port and slot changes. DEVICE_NAMING=
  "path" restores the old names. Existing installations start new RRD
  files; README.md shows how to rename the old ones.
- smart: new diskalias <serial> <alias> to give a disk a readable name
  in graphs and on the status page
- smart: the status page shows each disk's serial number; a disk seen
  through two paths (multipath) is reported once; SAS serial numbers
  ("Serial number:") are read

* Tue Oct 06 2026 roemer2201 <r.oliver@web.de> - 0.25.1-1
- preserve systemd restart warnings for unloaded units and failed
  counter queries; report query failures as yellow without losing
  the previous counters, and never downgrade maintenance to yellow
  when listing units fails

* Mon Oct 05 2026 roemer2201 <r.oliver@web.de> - 0.25.0-1
- new extension "systemd" (column "systemd", active by default): the
  system state from systemctl is-system-running, every failed unit of
  any type, optional required units (SYSD_REQUIRED) and automatic
  service restarts, detected from the NRestarts counter and held in
  the column color for SYSD_RESTART_HOLD seconds (default 30 min).
  SYSD_ENABLE="no" switches it off (clear column); hosts not booted
  with systemd report clear. The data message feeds an RRD graph of
  failed units and restarts (server drop-ins, including MAX archives
  in rrddefinitions.d)

* Thu Sep 24 2026 roemer2201 <r.oliver@web.de> - 0.24.1-1
- no change to this package. The version follows the repository-wide
  VERSION file, which 0.24.1 moved for the server-only fritz-wifi
  collector (Debian server package only): its password file may now
  also be owned by root and read-only for the xymon group (root:xymon,
  mode 640), and the documented setup creates it from the shipped
  example with commented example lines
* Wed Sep 23 2026 roemer2201 <r.oliver@web.de> - 0.24.0-1
- wifi: the status details are wrapped in ncv_skip markers. xymond_rrd
  also feeds the status text of the NCV wifi column to the NCV parser,
  which turned "channel=36" and "rx=0.0" into stray RRD files. The RRD
  schema is unchanged; the server README explains how to clean up and
  how to keep the history of the why0_aw0 names of 0.18.0 and older.
- new server-only fritz-wifi collector (Debian server package only, not
  part of this package): Wi-Fi metadata of AVM FRITZ! devices over
  TR-064 into the wifi column and its RRD files.
* Tue Sep 22 2026 roemer2201 <r.oliver@web.de> - 0.23.1-1
- the config move of 0.20.0 now actually keeps edited settings on rpm.
  Up to 0.23.0 the package installed fresh defaults in
  etc/my-xymon-extensions/, the extensions read those in preference,
  and the upgrade renamed an edited etc/<name>.cfg to .rpmsave - so the
  extension silently ran on its defaults, contrary to what the 0.20.0
  post-install text said. %pre now notes which new files may be
  replaced (not there yet, or unmodified according to rpm -V), and
  %posttrans moves the edited old file or its .rpmsave over them,
  keeping the package default as .rpmnew. Hosts that already went
  through 0.20.0-0.23.0 are repaired by this upgrade as well; where
  both files were edited nothing is overwritten and a warning names
  them. FreeBSD and opkg get the same migration in their install
  scripts
- the config file headers and the claude launch snippet named the old
  $XYMONHOME/etc/<name>.cfg path
- server package (deb only): the build shipped postinst but not preinst
  and postrm, so its dpkg-maintscript-helper conffile migrations never
  ran their preinst half
- server package, powerline: the collector config is no longer included
  into xymonserver.cfg - as environment it silently overrode every
  --config; the task passes --config instead. The privileged helper gets
  /dev/null as stdin. An adapter absent for POWERLINE_RETENTION_DAYS
  (default 1) is forgotten, so state and messages stop growing; an
  adapter with a host of its own goes purple a day after it vanished. Every
  status carries a legend for PB, MPDU and BER, and every graph prints
  min next to cur and max
- comments and documentation of the claude extension, the config move
  and powerline shortened

* Tue Sep 22 2026 roemer2201 <r.oliver@web.de> - 0.23.0-1
- no change to this package. The server package restructures the powerline
  status-page graphs: two catch-all patterns became fifteen specific ones,
  so one graph now carries one metric family at one order of magnitude.
  Before this, ".+_(?:pass|fail|ack|collision)" put 38 series into a single
  graph whose BER sums in the millions flattened every MPDU counter onto the
  zero line, and ".+_(?:reported|interval)_pct" re-drew all 16 series the
  specific ratio graphs already showed. The same over-broad matching left 28
  per-second RRDs per adapter pair - every slot and ALL rate - written for
  months and drawn by nothing, because the rate pattern only ever matched
  rx_pb_*. The series counts are per adapter pair and multiply with each
  further peer, so the split is finer than one pair needs

* Tue Sep 22 2026 roemer2201 <r.oliver@web.de> - 0.22.0-1
- no change to this package. The server package gains the sudo rule for
  the powerline collector as a real conffile,
  /etc/sudoers.d/my-xymon-extensions-server, installed with the rule
  commented out; powerline ships disabled, so the privilege is not
  granted before the admin asks for it. The client package keeps
  shipping its two sudoers files (smart, claude) as documentation only:
  it runs on Debian, Rocky, FreeBSD and OpenWrt with four different
  helper paths, and the claude rule needs one line per account, so a
  single installable file would be either wrong or too permissive

* Tue Sep 22 2026 roemer2201 <r.oliver@web.de> - 0.21.1-1
- packaging: the build scripts are executable again. Four of the five
  packaging/*/build.sh carried the execute bit and the server one did
  not, so running ./packaging/deb-server/build.sh on a build host first
  needed a chmod +x. That uncommitted mode change then made git pull
  refuse the merge, the tree stayed on an older commit, and the package
  built from it carried that older version - which from the outside
  looks exactly like a forgotten version bump. stage-server.sh and
  tests/powerline/run.sh were missing the same bit
- tests: the packaging section pins both halves of that failure now.
  Every .sh file in the repository must be executable, and the newest
  %changelog entry here must match the VERSION file. A release that
  forgets either one fails "make test" instead of surprising someone on
  the build host

* Tue Sep 22 2026 roemer2201 <r.oliver@web.de> - 0.21.0-1
- no change to this package. The version follows the repository-wide
  VERSION file, which 0.21.0 moved for the new server-only powerline
  collector; that one ships exclusively in my-xymon-extensions-server
  (tasks.d, the server's ext/ and the my-xymon-extensions-server config
  directory), so the client package is identical to 0.20.0-1. This
  entry was missing from the 0.21.0 release and is recorded here

* Mon Sep 21 2026 roemer2201 <r.oliver@web.de> - 0.20.0-1
- the per-extension config files move out of the shared Xymon etc
  directory into one of this package's own:
  $XYMONHOME/etc/my-xymon-extensions/<name>.cfg. On Debian/Ubuntu
  /etc/xymon belongs to the Xymon client, the Xymon server AND
  hobbit-plugins at the same time, and thirteen files with names like
  memory.cfg, disk.cfg or temp.cfg sat in the middle of it - a
  collision waiting to happen (hobbit-plugins already ships a temp.yaml
  there, and its temp plugin collided with ours in three drop-in
  directories before). The launch snippets stay in clientlaunch.d:
  that one is Xymon's own drop-in directory and has to be. Every
  extension reads the new location first and falls back to the old
  path, so a file left behind - on rpm and FreeBSD, where nothing is
  moved for you, or on a host installed from the tarball - keeps being
  used instead of silently reverting the extension to its defaults.
  The deb moves the files with dpkg-maintscript-helper, edits
  included, chained after the 0.14.0/0.16.0 migrations
- standalone runner: claude-expiry.sh is no longer picked up as an
  extension when TESTS is empty (the "run everything installed" mode).
  It is the privileged reader of the claude extension, called with an
  account name; run on its own it prints its usage and exits non-zero,
  which would have shown up as a failing test

* Mon Sep 21 2026 roemer2201 <r.oliver@web.de> - 0.19.0-1
- claude: new extension - validity of the Claude Code login in one
  "claude" column. Of the two timestamps in
  $HOME/.claude/.credentials.json only refreshTokenExpiresAt says how
  long the login lasts; the access token in expiresAt is renewed
  automatically whenever Claude runs, so an expired one is normal on
  an idle host and is reported as information only. Yellow at 10 days
  left, red at 5 (CLAUDE_WARN/CLAUDE_CRIT), which is the point: a
  headless session - claude --remote-control in a service, a cron job,
  an agent - dies silently when the refresh token expires, and the
  repair is an interactive "claude /login" on the host. Several
  accounts per host are supported (CLAUDE_ACCOUNTS), since the login
  is per user. The file is mode 0600 in a private home directory, so
  reading it is confined to claude-expiry.sh, which is called through
  sudo, takes a user NAME rather than a path - so the sudoers rule
  pins the accounts that may be queried - and prints the two
  timestamps and the subscription type, never token material. Hosts
  without a login report "clear", not red, and so does a missing sudo
  rule; ships disabled

* Fri Aug 21 2026 roemer2201 <r.oliver@web.de> - 0.18.0-1
- lxc: new extension - LXC container status and resource usage in one
  "lxc" column. Which containers are supposed to run is derived from
  the three places the host itself uses, so nothing is configured
  twice: lxc.start.auto (the AUTOSTART column of lxc-ls), the OpenWrt
  UCI list /etc/config/lxc-auto - whose init script starts containers
  without lxc.start.auto, so the flag alone misses them - and
  lxc-autostart -L, which lists only containers it would start now and
  is therefore empty on a healthy host, never a complete list on its
  own. A container from that set that is not running turns the column
  red, every other stopped container is green and marked "not
  autostarted"; LXC_REQUIRED/LXC_OPTIONAL/LXC_IGNORE override the
  detection. Per container it graphs memory, CPU and network traffic
  through split-NCV, i.e. one RRD file per container and metric, so
  creating or destroying a container never disturbs an existing graph.
  CPU comes from the cgroup's cpu.stat (cpuacct.usage on cgroup v1),
  the cgroup being located through the container's init process rather
  than by guessing a path; memory from memory.current, with a fallback
  that sums the RSS of the container processes from /proc in a single
  awk pass - needed on OpenWrt/TurrisOS, where no controller is
  delegated to the container cgroups, so memory.current is missing or
  reads 0 and lxc-ls -F RAM shows 0.00MB; traffic from the counters of
  lxc-info (optional package), reported from the container's point of
  view - lxc-info measures the host side of the veth pair, where TX is
  what goes INTO the container. Ships disabled on full clients and is
  in the default TESTS list of the standalone runner
- every extension now forces LC_ALL=C. awk formats floating point
  numbers according to LC_NUMERIC, so an extension that inherited a
  locale such as de_DE - through an ENVFILE, a systemd unit or a cron
  environment - sent its metrics as "14,9". The server's NCV parser
  drops those silently: the affected graphs simply stay empty, with
  nothing in any log to say why. Numbers in the status text were
  affected the same way. Reproduced with the test suite, which failed
  71 of its assertions under de_DE.UTF-8 and passes under any locale
  now

* Mon Aug 10 2026 roemer2201 <r.oliver@web.de> - 0.17.0-1
- revert the 0.16.0 file naming: the drop-ins keep their plain
  <extension>.cfg names. Instead of renaming everything for one clash,
  the packages simply do not install the three paths Debian's
  hobbit-plugins already owns - clientlaunch.d/temp.cfg,
  graphs.d/temp.cfg and xymonserver.d/temp.cfg. Those three files ship
  as documentation (<docdir>/temp/clientlaunch.d/ and
  <docdir>/temp/server/) and are copied in by hand; everything else is
  installed as before. On rpm/FreeBSD the clash does not exist, but the
  layout is kept identical across platforms so the documentation is
  the same everywhere
- temp: the graph section is [temp] again (the 0.16.0 rename to
  [tempext] is reverted). extensions/temp/server/README.md now spells
  out the three cases - hobbit-plugins absent, present but its temp
  plugin unused (the normal one: overwrite its two files), or actually
  in use (give this extension its own column via TEMP_COLUMN) - plus
  the TEST2RRD="temp=ncv,$TEST2RRD" form that makes the mapping
  independent of the drop-in read order
- deb: existing installations are migrated with
  dpkg-maintscript-helper, chained over all previous layouts
  (tasks.d -> clientlaunch.d -> prefixed -> plain), and the temp
  snippet is removed from the package with rm_conffile - an edited one
  is kept as .dpkg-bak. The post-install of both packages says what to
  copy where for temp

* Mon Aug 10 2026 roemer2201 <r.oliver@web.de> - 0.16.0-1
- packaging: every file installed into one of Xymon's shared drop-in
  directories is now named my-xymon-extensions-<extension>.cfg. Those
  directories belong to no single package: hobbit-plugins ships a
  temp.cfg in clientlaunch.d, graphs.d and xymonserver.d, so installing
  the server package on a host with hobbit-plugins failed outright
  ("trying to overwrite /etc/xymon/graphs.d/temp.cfg, which is also in
  package hobbit-plugins"), and the client package would have hit the
  same wall in clientlaunch.d
- temp: the graph section is renamed [temp] -> [tempext] and
  GRAPHS/GRAPHS_temp follow. hobbit-plugins defines a [temp] graph of
  its own reading a dataset named "temp" where split-NCV writes
  "lambda"; with two sections of one name the file parsed last wins
  silently, so the two definitions had to stop sharing a name (same
  reason la uses [laext]). Its xymonserver.d entry TEST2RRD=,temp also
  competes with ours: TEST2RRD is first-match-wins and their "temp"
  maps the column to an RRD module xymond_rrd does not have - i.e. no
  RRD at all - so ours has to be read first, which the file name now
  guarantees (drop-ins are read alphabetically). Both packages can be
  installed side by side again; the server package's post-install says
  what to do when hobbit-plugins' temp plugin is actually in use
- the deb packages migrate the old file names with
  dpkg-maintscript-helper mv_conffile, chained after the 0.15.0 move
  out of tasks.d, so local modifications survive both hops. New test:
  nothing may be installed into a shared drop-in directory without the
  package prefix

* Mon Aug 10 2026 roemer2201 <r.oliver@web.de> - 0.15.0-1
- packaging: the xymonlaunch snippets move from the Xymon server's
  drop-in directory tasks.d to the client's clientlaunch.d, where they
  belong. tasks.d is read by the SERVER's xymonlaunch (its tasks.cfg),
  clientlaunch.d by the client's - and on Debian the server's tasks.cfg
  includes the client's list as well, while the client's init exits
  when xymond is installed, so exactly one xymonlaunch runs per host.
  Consequence of the old location: on a host that is server and client,
  a snippet in tasks.d was picked up by the server's launcher, and once
  more through the "directory /etc/xymon/tasks.d" line the package used
  to ask admins to add to clientlaunch.cfg - the extension ran twice.
  In the new location nothing has to be added on Debian/Ubuntu at all,
  since the init script generates the include list for clientlaunch.d
  itself. The deb migrates existing files with dpkg-maintscript-helper
  mv_conffile (preinst/postinst/postrm), keeping local modifications,
  and its post-install points out a leftover tasks.d line in
  clientlaunch.cfg. On rpm an edited old snippet under etc/tasks.d is
  left behind as .rpmsave and can be deleted; the new files are at
  etc/clientlaunch.d. The snippet sources moved to
  packaging/common/clientlaunch.d/ accordingly; no extension script
  changed

* Mon Aug 10 2026 roemer2201 <r.oliver@web.de> - 0.14.0-1
- new package my-xymon-extensions-server (.deb only for now): installs
  the server-side drop-in configuration of every extension into
  /etc/xymon/xymonserver.d, graphs.d and rrddefinitions.d as
  conffiles, plus the per-extension server READMEs. Depends on the
  Debian "xymon" package; independent of the client package. Its file
  list lives in packaging/common/stage-server.sh, the counterpart of
  stage.sh. Debian specifics that shaped it: server and client share
  /etc/xymon and "xymon" depends on "xymon-client", so both packages
  can be installed on one host - the two file lists are kept disjoint
  (the client owns <name>.cfg and its launch snippets, the server
  package only the
  three drop-in directories) and the test suite plus a CI step verify
  that dpkg accepts them together. The package does not edit
  xymonserver.cfg/graphs.cfg/rrddefinitions.cfg, which are conffiles of
  the xymon package; its post-install detects which drop-in directory
  is not read yet and prints the "optional directory" line to add
  (normally only rrddefinitions.d, which Debian does not ship), and it
  leaves restarting Xymon to the admin. No rpm content changes

* Mon Aug 10 2026 roemer2201 <r.oliver@web.de> - 0.13.0-1
- server side: ship every extension's Xymon server configuration as
  drop-in files instead of instructions to edit stock config files.
  Xymon reads all of its config files through one reader
  (lib/stackio.c), so "include", "directory" and "optional" work in
  every one of them - verified in the sources for graphs.cfg
  (load_gdefs, web/showgraph.c), rrddefinitions.cfg (load_rrddefs,
  xymond/xymond_rrd.c) and xymonserver.cfg (loadenv, lib/environ.c),
  none of which is documented in the manual. The TEST2RRD/NCV/GRAPHS
  settings of every extension now live in
  server/xymonserver.d/<name>.cfg, matching the existing
  server/graphs.d and server/rrddefinitions.d layout; temp, la, memory
  and opkg gained a server/ directory (their settings were prose in
  the client README before). Documentation only on the client side -
  no extension script changed. New consistency test: stage.sh installs
  every server-side file and the FreeBSD pkg-plist lists exactly the
  staged set

* Mon Aug 10 2026 roemer2201 <r.oliver@web.de> - 0.12.0-1
- xymonext: new extension - measures what the client extensions cost
  the host. A wrapper runs each extension unchanged and records its
  wall clock time (/proc/uptime, /usr/bin/time -p on FreeBSD), the
  CPU time of the whole process tree (the POSIX "times" builtin, so
  no external tool is needed) and the number of bytes it sent to the
  server (a shim in front of $XYMON). One "xymonext" column carrying
  the table of all measured tests, split-NCV RRD graphs per test and
  metric, thresholds on the wall clock time to catch a hanging test;
  the task snippets and the standalone runner call the extensions
  through the wrapper, which can be switched off in xymonext.cfg

* Mon Aug 10 2026 roemer2201 <r.oliver@web.de> - 0.11.2-1
- smart: make the two DWPD graphs readable. A lifetime DWPD of 0.0034 is
  a normal value, and with rrdtool's defaults the y-axis of the smartdwpd
  and smartdwpdrecent graphs came out labelled "3.0 m" to "4.0 m" (milli)
  and autoscaled to the data range, so a drift of three ten-thousandths
  filled the whole graph and looked alarming. The two blocks in
  server/graphs.d/smart.cfg now set -X 0 (fix the SI exponent, plain
  decimals instead of an "m" prefix), -L 6 (room for labels like 0.004),
  -l 0 (anchor at zero, so the height shows the true magnitude) and -Y
  (alternative y-grid for the resulting narrow range). Graph definitions
  only - no change to the extension or its metrics

* Mon Aug 10 2026 roemer2201 <r.oliver@web.de> - 0.11.1-1
- if_link: stop long-range graphs from diluting single link changes
  into fractions. The extension only ever sends whole numbers, but
  Xymon creates RRD files with AVERAGE archives only, so a graph longer
  than 48 hours divides a flap by the consolidation factor of the view:
  a measured 2-change flap was drawn as 0.39 over 5 days, 0.20 over 12
  days and 0.07 over 40 days. New server-side archive definition
  (server/rrddefinitions.d/if_link.cfg) adds MAX archives next to
  Xymon's default AVERAGE ones, and the graph now draws its line from
  MAX - same visible height in every time range - plus an exact
  "(total)" event count for the shown window, integrated from the
  AVERAGE archive. Note that the per-slot values stay fractional and
  cannot be made whole: RRDtool aligns its 5-minute grid to the epoch,
  so a poll at a fixed offset inside the grid has every value split
  across two slots (2 changes -> 1.33 + 0.67 at an offset of 100 s).
  The dataset type therefore stays GAUGE - ABSOLUTE would store a rate
  per second and make the raw values less readable without fixing this.
  Existing installations have to drop their if_link RRD files once,
  since rrddefinitions.cfg is only consulted when a file is created;
  the client script is unchanged

* Sun Aug 09 2026 roemer2201 <r.oliver@web.de> - 0.11.0-1
- if_link: new extension - network interface link state changes from
  the kernel's carrier_changes counter (fallback: carrier_up_count +
  carrier_down_count), so even flaps that start and end between two
  polls are counted; dynamic interface discovery (physical Ethernet
  ports including DSA switch ports, with glob-based include/exclude
  lists and switches for wireless and virtual devices), green by
  default with optional global and per-port thresholds, split-NCV RRD
  graphing; active out of the box (it needs nothing but sysfs) and in
  the default TESTS list of the standalone runner

* Tue Jul 28 2026 roemer2201 <r.oliver@web.de> - 0.10.4-1
- temp: keep implausible sensor readings out of the RRD. Values
  outside TEMP_PLAUSIBLE_MIN..MAX were already reported as "clear"
  and left out of the NCV comment block, but the server's NCV parser
  treats "=" like ":" and so picked the bogus value up from the
  human-readable "&clear NAME = 491.0 C" line anyway. That whole part
  of the status message is now fenced off with the parser's
  ncv_skipstart/ncv_skipend markers, which also stops the normal
  display lines from creating a duplicate RRD dataset each

* Tue Jul 28 2026 roemer2201 <r.oliver@web.de> - 0.10.3-1
- disk: stop the Xymon server from creating bogus filesystem RRDs.
  The table header no longer says "Filesystem": that word made the
  server's disk RRD handler use the Windows format and name the RRD
  after the device column, so hosts whose first df row is a tmpfs or
  an overlay (OpenWrt) got "disk,tmpfs.rrd" instead of
  "disk,tmp.rrd". Footer notes and the "clear" messages are now
  prefixed with "&clear", the only reliable way to keep a line that
  contains a "/" out of that handler - short notes were still picked
  up and produced a nameless "disk.rrd" (and, before, "disk(,dev.rrd")

* Tue Jul 14 2026 roemer2201 <r.oliver@web.de> - 0.10.2-1
- disk: new extension - filesystem usage from "df -P -k" for
  clientless hosts (standalone runner), reporting into the standard
  "disk" column: global and per-mount thresholds, configurable
  exclude globs (/dev and /rom hidden by default), df-style table in
  the status parsed by the Xymon server's built-in disk RRD handler
  (stock graphs, no server-side setup); the task snippet ships
  disabled on full clients, which report "disk" themselves

* Mon Jul 13 2026 roemer2201 <r.oliver@web.de> - 0.9.0-1
- opkg: new extension - pending package update monitoring for
  opkg-based systems (OpenWrt/TurrisOS): refreshes the package lists
  itself when they are missing or stale (they live in RAM on
  OpenWrt), yellow on available updates, red when an update matches
  a configurable list of security-relevant package patterns, clear
  where opkg does not exist; NCV lines for RRD graphing; the task
  snippet ships disabled on full clients

* Sun Jul 12 2026 roemer2201 <r.oliver@web.de> - 0.8.0-1
- wifi: new extension - Wi-Fi access point metadata via iw/nl80211
  and (on OpenWrt) ubus/hostapd and iwinfo: client counts per SSID
  interface, channel utilization and noise floor per radio, interface
  throughput, client airtime and TX retry/failure rates computed from
  a state file between polls; informational only (green/clear),
  split-NCV RRD graphing; task snippet ships disabled on full clients

* Sat Jul 11 2026 roemer2201 <r.oliver@web.de> - 0.5.0-1
- fritzdsl: new extension - AVM FRITZ!Box DSL line monitoring via
  TR-064 (curl): line state, sync rate, noise margin, attenuation
  and error counters with thresholds, CRC-rate check and split-NCV
  RRD graphing; ships disabled until credentials are configured
- fritzwan: new extension - AVM FRITZ!Box WAN throughput monitoring:
  physical link state, average throughput, link capacity and
  utilization computed from the box's 64-bit UPnP byte counters
  (TR-064 32-bit fallback with wrap correction), optional
  utilization thresholds, split-NCV RRD graphing; ships disabled
  until configured

* Sat Jul 11 2026 roemer2201 <r.oliver@web.de> - 0.4.0-1
- new extensions temp, la and memory: local health metrics for
  clientless hosts (Turris Omnia / OpenWrt via the standalone runner)
  - hwmon/thermal temperature sensors, load average with per-core
  thresholds, memory utilization; NCV lines for RRD graphing; the
  la/memory task snippets ship disabled on full clients

* Fri Jul 10 2026 roemer2201 <r.oliver@web.de> - 0.3.0-1
- smart: eMMC health monitoring (Linux) via mmc-utils - EXT_CSD life
  time estimation mapped to the wear metric, PRE_EOL_INFO as health
  verdict; clear hints when mmc-utils or smartmontools are missing
  for present devices

* Thu Jul 09 2026 roemer2201 <r.oliver@web.de> - 0.2.0-1
- 0.2.0: standalone runner for clientless hosts added to the repo
  (shipped in the opkg package only; no rpm content changes)

* Mon Jul 06 2026 roemer2201 <r.oliver@web.de> - 0.1.0-1
- Initial package: smart extension (SMART disk monitoring, SATA + NVMe)
