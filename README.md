# my-xymon-extensions

A collection of extensions (custom tests) for the [Xymon](https://xymon.sourceforge.io/)
systems and network monitor.

Client extensions are written to be **portable**: they run unmodified on
**Ubuntu**, **Rocky Linux** (and other EL derivatives) and **FreeBSD**.
Native packages (`.deb`, `.rpm` and FreeBSD `.pkg`) can be built from this
repository.

The server-only [powerline collector](extensions/powerline/server/README.md)
targets Linux/Xymon servers on the same Ethernet segment as the adapters.
The server-only [fritz-wifi collector](extensions/fritz-wifi/server/README.md)
reads the Wi-Fi metadata of AVM FRITZ! devices over TR-064, the
server-only [fritzbox collector](extensions/fritzbox/server/README.md)
monitors FRITZ!Box routers over TR-064. All three ship in
my-xymon-extensions-server, disabled until configured.

## Repository layout

```
my-xymon-extensions/
├── extensions/          # One directory per extension
│   └── <name>/
│       ├── <name>.sh    # The extension script (POSIX sh)
│       ├── <name>.cfg   # Default configuration (optional)
│       ├── README.md    # What it monitors, columns, thresholds
│       └── server/      # Xymon SERVER side (only where RRD graphs exist)
│           ├── README.md
│           ├── xymonserver.d/<name>.cfg      # TEST2RRD/NCV/GRAPHS
│           ├── graphs.d/<name>.cfg           # graph definitions
│           └── rrddefinitions.d/<name>.cfg   # RRA archives (rarely)
├── standalone/          # Run extensions WITHOUT a Xymon client
│   ├── xymon-run.sh     # xymonlaunch replacement (env + scheduler glue)
│   └── xymon-send.sh    # xymon(1) replacement (protocol sender)
├── packaging/
│   ├── common/          # Shared staging logic + clientlaunch.d snippets
│   ├── deb/             # Debian/Ubuntu packaging
│   ├── rpm/             # RPM spec for Rocky/EL
│   ├── freebsd/         # FreeBSD pkg manifest + plist
│   └── opkg/            # OpenWrt/TurrisOS .ipk (standalone runner)
├── tests/               # Unit tests (canned command output)
└── Makefile             # Entry point: build, test, package
```

## Available extensions

| Name | Column | Description |
|------|--------|-------------|
| [powerline](extensions/powerline/) | `powerline` | Server-side open-plc-utils collection: per-adapter PHY and PB/MPDU/receive-slot graphs, persistent topology warnings and 180-minute state-flapping escalation; quality thresholds opt-in |
| [fritzbox](extensions/fritzbox/) | `fritzdsl` `fritzwan` `fritzsys` `fritzlog` `fritzfw` `fritzlan` `fritztel` | Server-side TR-064 collection from AVM FRITZ!Box routers, one login per box and run: DSL line (margins, error counters near and far end), WAN throughput and utilization (64-bit counters), firmware/updates/reboots/clock offset, new event log entries classified by a rules file (unmatched ones yellow), port mappings and remote access, LAN throughput and host counts, SIP registration - plus the box's view of the powerline adapters; replaces the fritzdsl/fritzwan client extensions of 0.28 |
| [fritz-wifi](extensions/fritz-wifi/) | `wifi` | Server-side TR-064 collection from AVM FRITZ! devices (e.g. FRITZ!Powerline 1260E): clients per SSID interface, channel and frequency per band, client signal/speed/channel width - into the `wifi` column and RRD files of the OpenWrt extension; unknown values stay RRD gaps; one password file for all devices |
| [smart](extensions/smart/) | `smart` | SMART disk health for SATA/ATA, NVMe and (basic) SAS disks plus eMMC wear/pre-EOL health (Linux, via mmc-utils): vendor-normalized metrics, thresholds/alerts and per-disk RRD graphs |
| [temp](extensions/temp/) | `temp` | All hardware temperature sensors from the Linux hwmon sysfs (fallback: thermal zones) — e.g. CPU/SoC and switch sensors on a Turris Omnia — with per-sensor thresholds and RRD graphs |
| [la](extensions/la/) | `la` | Load average (1/5/15 min) with thresholds per CPU core; for clientless hosts — the task ships disabled where a full Xymon client runs |
| [memory](extensions/memory/) | `mem` | Memory utilization in percent from /proc/meminfo; for clientless hosts — the task ships disabled where a full Xymon client runs |
| [disk](extensions/disk/) | `disk` | Filesystem usage from `df -P -k` in the standard `disk` column with global and per-mount thresholds; `/dev` and `/rom` hidden by default, stock server-side graphs work as-is; for clientless hosts — the task ships disabled where a full Xymon client runs |
| [procs](extensions/procs/) | `procs` | Process checks in the standard `procs` column: by default the process list goes to the Xymon server as a minimal client message, so the `PROC` rules of `analysis.cfg` apply exactly as for a full client (TRACK graphs included); `PROCS_MODE="local"` checks PROC-style rules on the host instead. procps-ng (TurrisOS) runs the full client's own `ps` command, BusyBox `ps` (stock OpenWrt) is rewritten into the column layout the server needs; for clientless hosts — the task ships disabled where a full Xymon client runs |
| [if_link](extensions/if_link/) | `if_link` | Link state changes per network interface, counted from the kernel's `carrier_changes` counter — so even a flap that starts and ends between two polls is seen (a short down+up is two changes); physical ports and DSA switch ports are auto-detected, thresholds are opt-in, RRD graphs per port; Linux only |
| [wifi](extensions/wifi/) | `wifi` | Wi-Fi access point metadata via iw/nl80211 plus ubus/hostapd and iwinfo on OpenWrt: client counts per SSID interface, channel utilization and noise per radio, throughput, client airtime and TX retry rates — informational only (green/clear), RRD graphs; for OpenWrt/TurrisOS APs via the standalone runner |
| [lxc](extensions/lxc/) | `lxc` | LXC containers of a host: which exist, which are supposed to run — taken from `lxc.start.auto`, OpenWrt's `/etc/config/lxc-auto` and `lxc-autostart -L`, so nothing has to be configured twice — and what each one costs in memory, CPU and network traffic; red when a container that should run does not, with one RRD file per container and metric so a new container never disturbs an existing graph |
| [claude](extensions/claude/) | `claude` | Validity of the Claude Code login per account: of the two timestamps in `$HOME/.claude/.credentials.json` only the refresh token says how long the login lasts (the access token renews itself), so that is what is checked — yellow 10 days before it expires, red 5 — which is what keeps a headless `claude` session from dying silently; reading the 0600 credentials file is confined to a tiny sudo helper that takes a user name, never a path, and prints no token material |
| [systemd](extensions/systemd/) | `systemd` | Health of the systemd service manager: system state, every failed unit of any type, optional required units, and automatic service restarts read from the `NRestarts` counter — a crash-looping service is "active" most of the time and never "failed" without a start limit, so the counter is the only place it shows; a restart keeps the column yellow for 30 minutes (configurable), RRD graph of failed units and restarts; active by default, no root rights needed, `clear` on hosts not booted with systemd |
| [bcache](extensions/bcache/) | `bcache` | Linux bcache from sysfs: every cache set, cache device and backing device — red when a backing device is inconsistent, not running or has lost its cache device (found through the backing devices themselves, since such a device never gets a `/dev/bcacheN`), when a device seen before has vanished, or when the normal writeback cutoff is exceeded; RRD graphs of hit ratio, requests, dirty data, cache usage and throughput named after the device UUIDs, because `bcacheN` and `sdX` change between boots; no root rights, ships disabled |
| [btrfs](extensions/btrfs/) | `btrfs` | Every mounted btrfs filesystem from sysfs: missing or read-only devices, degraded mounts, the device error counters (yellow while above zero, red when they grow), unallocated space and metadata usage once no new metadata chunk fits — the btrfs ENOSPC that `df` does not show, with a `balance` hint — and the age of the last scrub; its result as root (standalone runner) or via a sudo rule. Throughput, IOPS, busiest device and transaction commits are graphed per filesystem; active by default, no root rights needed, `clear` without btrfs |
| [dnf](extensions/dnf/) | `dnf` | Pending package updates on dnf-based systems (Rocky Linux, RHEL, AlmaLinux; dnf 4) - the counterpart of the `apt` check from hobbit-plugins: security updates by the severity of their advisories (`dnf updateinfo`: critical/important red, the rest yellow), other updates, no enabled repository, repository metadata nobody refreshes any more and a pending kernel reboot; the status starts with an overview for alert mails and ends with the graphed values in a hidden NCV block: seven graphs on the status page (updates and advisories by severity, CVEs, metadata age, pending reboot, days since the last installation, run time) and one on the Trends page. Reads dnf's system cache only (`dnf -C`): no downloads, no root rights; enabled in the rpm package, disabled elsewhere |
| [libvirt](extensions/libvirt/) | `libvirt` | QEMU/KVM guest states and per-VM CPU, QEMU RSS, network and disk I/O graphs via the local read-only libvirt socket. Alerts if a required VM is missing or has stopped running, or the query fails. Ships disabled. |
| [nfsserver](extensions/nfsserver/) | `nfsserver` | Linux kernel NFS service, required listeners and exports, RPC and operation rates, optional per-export throughput and RPC-over-RDMA on the Trends page. Enable this read-only task on Linux NFS servers. An optional byte sampler supports kernels before 5.12. Both tasks ship disabled. |
| [nfsclient](extensions/nfsclient/) | `nfsclient` | Linux NFS client statistics from `/proc/self/mountstats`, without root rights and without touching a mount point: per mount and per NFS operation used since the mount the calls, round trip, queue and total time per call, errors, retransmissions and timeouts; READ/WRITE throughput and size; bytes read by applications against bytes from the server; per RPC transport (matching observations of a shared transport counted once) the sends, requests in flight, backlog and reconnects. Red for a missing required mount, yellow for retransmissions, timeouts or a READ/WRITE time limit; reconnects are graphed (an idle connection is closed after 5 minutes and reopened). Ships disabled |
| [xymonext](extensions/xymonext/) | `xymonext` | What the extensions above cost this host: wall clock time, CPU time of the whole process tree and bytes sent to the server, measured on every run and graphed per test — thresholds on the runtime catch a hanging test; wraps the other extensions instead of being scheduled itself |

## Server-side setup: drop-in directories

Extensions that produce RRD graphs need a few lines of configuration on
the **Xymon server**. This repository never asks you to edit a stock
config file for that: every extension that needs server-side settings
ships them as ready-made drop-in files under
`extensions/<name>/server/`, one per Xymon config file.

| Drop-in file | goes into | contains |
|---|---|---|
| `server/xymonserver.d/<name>.cfg` | `xymonserver.d/` | `TEST2RRD`, `NCV_*`/`SPLITNCV_*`, `GRAPHS*` |
| `server/graphs.d/<name>.cfg` | `graphs.d/` | the `[graphname]` graph definitions |
| `server/rrddefinitions.d/<name>.cfg` | `rrddefinitions.d/` | RRA archive layout (only `if_link` and `systemd` so far) |
| `server/tasks.d/powerline.cfg` | `tasks.d/` | Server-only Powerline task, every 4 minutes; separate configuration in `my-xymon-extensions-server/` |
| `server/tasks.d/fritz-wifi.cfg` | `tasks.d/` | Server-only fritz-wifi task, every 4 minutes; same separate configuration directory |
| `server/tasks.d/fritzbox.cfg` | `tasks.d/` | Server-only fritzbox task, every 4 minutes; same separate configuration directory |

These directories are shared with other packages. Debian's
`hobbit-plugins` ships a `temp.cfg` in `graphs.d`, `xymonserver.d`
**and** `clientlaunch.d`, and dpkg refuses to install two packages that
claim the same path — so the packages here deliberately do **not**
install the three `temp` files. They are shipped as documentation and
put in place by hand; see
[extensions/temp/server/README.md](extensions/temp/server/README.md).
The rpm is the exception for the launch snippet: EL has no
hobbit-plugins, so it installs `clientlaunch.d/temp.cfg` itself.

### Why this works

Xymon reads **all** of its configuration files through one and the same
reader (`stackfgets()` in `lib/stackio.c`), which understands three
directives in every file it reads:

```
include /path/to/file
directory /path/to/dir        # every file in it, in alphabetical order
optional include|directory …  # no warning if it does not exist
```

The manual documents this only for `hosts.cfg` and `alerts.cfg`, but it
is a property of the reader, not of those files. Verified in the Xymon
sources for the three files used here:

| Config file | loaded by | uses the shared reader |
|---|---|---|
| `graphs.cfg` | `load_gdefs()`, `web/showgraph.c` | yes (`stackfopen`/`stackfgets`) |
| `rrddefinitions.cfg` | `load_rrddefs()`, `xymond/xymond_rrd.c` | yes |
| `xymonserver.cfg` | `loadenv()`, `lib/environ.c` | yes |

Checked again in the **Xymon 4.3.30** release sources, and in use on a
4.3.30 server built from them:

- `optional directory` works in all three files (`stackfgets()`,
  `lib/stackio.c`). The reader expands **no** variables in an
  `include` or `directory` line: write the path out. A line such as
  `optional directory $XYMONHOME/etc/xymonserver.d` names a directory
  literally called `$XYMONHOME` and, being optional, fails silently.
- `NAME+="…"` in `xymonserver.cfg` appends to the variable
  (`loadenv()`, `lib/environ.c`, `appendto`).
- xymonlaunch loads a task's `ENVFILE` in the child process before it
  expands `LOGFILE` (`common/xymonlaunch.c`), so `$XYMONCLIENTLOGS` in
  the client snippets works under the server's launcher as well.

### Debian/Ubuntu: the server package

On Debian/Ubuntu there is no need to copy anything by hand —
`make deb-server` builds **`my-xymon-extensions-server`**, which
installs all drop-in files into `/etc/xymon/{xymonserver,graphs,
rrddefinitions}.d/` as conffiles:

```sh
make deb-server
sudo dpkg -i build/my-xymon-extensions-server_*.deb
sudo service xymon restart
```

It is independent of the client package: install it on the Xymon
server, the client package on the monitored hosts, both together where
the server also runs a client (which Debian does by default — `xymon`
depends on `xymon-client`). They share `/etc/xymon` but no single file:
the client owns `my-xymon-extensions/<name>.cfg` and its `clientlaunch.d` snippets, the
server package only writes into the three drop-in directories above.

The package never edits `xymonserver.cfg`, `graphs.cfg` or
`rrddefinitions.cfg` — those are conffiles of the `xymon` package, and
editing another package's conffile makes dpkg prompt on its next
upgrade. Instead its post-install checks whether each drop-in directory
is actually read and prints the one line to add if not (in practice
only for `rrddefinitions.d`, which Debian does not ship). It also does
not restart Xymon by itself; a monitoring server restarts when *you*
say so.

### Wiring it up on your server

- **Debian/Ubuntu** already ship `/etc/xymon/graphs.d/` and
  `/etc/xymon/xymonserver.d/` and wire them up: the init script writes
  one `include` line per `*.cfg` file into
  `/var/run/xymon/graphs-include.cfg` resp.
  `xymonserver-include.cfg`, and the stock `graphs.cfg` and
  `xymonserver.cfg` include those at their end (Debian patch
  `12_hobbitvars.patch`, `debian/init-common.sh`). Both loops only run
  where `xymond` is installed, i.e. on a server. Drop the file in and
  **restart** Xymon — that list is regenerated at start, so a reload is
  not enough. `rrddefinitions.d/` does not exist there — create it and
  add `optional directory /etc/xymon/rrddefinitions.d` at the end of
  `rrddefinitions.cfg` once (the server package does the first half and
  tells you about the second). Do it before the first `data` message
  arrives: the archives are fixed when an RRD file is created, so files
  created without the line have to be deleted once (see the
  extension's `server/README.md`).
- **Other builds may already read drop-in directories.** Neither the
  Xymon 4.3.30 release nor the SVN trunk does (checked 2026-11-18), but
  packaged builds can differ. Look at the end of the three files before
  adding anything:

  ```sh
  tail -n 3 xymonserver.cfg graphs.cfg rrddefinitions.cfg
  ```

  A `directory` or `optional directory` line there that names a
  drop-in directory with its full path is all you need - put the files
  into that directory, whatever it is called. A line that contains a
  variable such as `$XYMONHOME` does not work: the reader expands no
  variables in these lines (see above).
- **Anything else** (source installs, EL/FreeBSD packages): create the
  directory and add one line at the **end** of the matching config file,
  with the path written out, e.g.
  `optional directory /home/xymon/server/etc/xymonserver.d`. A single
  `include /home/xymon/server/etc/xymonserver.d/<name>.cfg` per file
  works too. The recipe below shows the lines to check.

The **end** matters for `xymonserver.cfg`: the snippets extend the
stock settings with `NAME+="…"`, which appends verbatim (hence the
leading comma in every value) and requires the variable to be defined
already.

#### Recipe: a server without the Debian package

There is no server package for EL or FreeBSD, but its file list,
`packaging/common/stage-server.sh`, takes the target paths as
arguments. For a source build, run the following in a checkout as the
account that owns the server tree (normally `xymon`). Set `SRV` to the
server's home. The example installs the documentation inside that tree
and refreshes the programs in `ext/` and the files in `share/doc/`.
Existing configuration files stay in place.

```sh
(
    set -e
    SRV=/home/xymon/server
    test -f "$SRV/etc/tasks.cfg"
    STAGE=$(mktemp -d)
    trap 'command rm -rf "$STAGE"' EXIT
    sh packaging/common/stage-server.sh "$STAGE" "$SRV/ext" "$SRV/etc" \
        "$SRV/share/doc/my-xymon-extensions-server" -
    for src in "$STAGE$SRV"/etc/*/*; do
        dest=${src#"$STAGE"}
        if [ -e "$dest" ] || [ -L "$dest" ]; then
            if [ -f "$dest" ] && cmp -s "$src" "$dest"; then
                command rm -f "$src"
            else
                test ! -d "$dest.rpmnew"
                command mv -f "$src" "$dest.rpmnew"
                printf 'Kept %s; review %s.rpmnew\n' "$dest" "$dest"
            fi
        fi
    done
    command cp -R "$STAGE$SRV/." "$SRV/"
    for f in xymonserver graphs rrddefinitions tasks; do
        printf 'Check %s/etc/%s.cfg for: directory %s/etc/%s.d\n' "$SRV" "$f" "$SRV" "$f"
    done
)
```

Add each missing line once; an existing `optional directory` for the
same path also counts. Then restart Xymon (e.g.
`/home/xymon/server/xymon.sh restart` as the xymon user). Notes:

- The lines go at the **end** of each file (`NAME+=` needs the stock
  value first) and name the path literally, see above.
- The stock 4.3.30 `tasks.cfg` already ends with
  `directory $SRV/etc/tasks.d` (written out at build time).
- The fifth argument `-` installs no sudo rule. `powerline` needs one
  once it is enabled: take `powerline/powerline.sudoers` from the doc
  directory (see `extensions/powerline/server/README.md`). On a source
  build `$SRV` belongs to the xymon user (`make install` chowns it), so
  a rule on `$SRV/ext/powerline-read.sh` would let that user replace
  the helper and run anything as root: install the helper as root **from a trusted checkout** into a
  directory only root can write, name that copy in the rule and set
  `POWERLINE_HELPER` to it.
- The server-only collectors `powerline`, `fritzbox` and `fritz-wifi`
  are installed with their tasks in `tasks.d`, but stay off until
  `*_ENABLED=1` is set in `$SRV/etc/my-xymon-extensions-server/`;
  until then each run exits at once.
- Missing configuration files are installed; identical ones are left alone.
  If the files differ, compare the active file with `<file>.rpmnew`,
  merge or adopt the changes you want, then delete the `.rpmnew` copy.
  Xymon 4.3.30 skips `*.rpmnew` in a `directory` directive but would
  load a plain `.new` copy as another graph, setting or task.
- The `temp` drop-ins only land in the doc directory (their names
  clash with hobbit-plugins on Debian); copy them into place by hand,
  see [extensions/temp/server/README.md](extensions/temp/server/README.md).

The source-build layout above is from Rocky Linux 10.3 with Xymon
4.3.30 (server and client below `/home/xymon`).

## Design principles

- **POSIX shell only.** Every script starts with `#!/bin/sh` and must run
  under `dash` (Ubuntu), `bash` in POSIX mode (Rocky) and FreeBSD `/bin/sh`.
  No bashisms, no GNU-only utility flags.
- **No hardcoded paths.** Extensions rely on the environment provided by
  `xymonlaunch` (`$XYMON`, `$XYMSRV`, `$XYMONHOME`, `$XYMONTMP`, …) so the
  same script works regardless of where the Xymon client is installed
  (`/usr/lib/xymon/client` on Debian/Ubuntu, `/usr/local/www/xymon/client`
  on FreeBSD, etc.).
- **Graceful degradation.** If a required tool or kernel interface is not
  available on a platform, the extension reports a `clear`/informational
  status instead of failing.
- **One extension = one column.** Each extension reports exactly one status
  column and ships with its own documentation.

## Measuring the extensions themselves

The [`xymonext`](extensions/xymonext/) extension is a wrapper rather than a
scheduled test: the `clientlaunch.d` snippets call
`$XYMONCLIENTHOME/ext/xymonext.sh <name>` and the standalone runner does the
same, so every extension is measured while it runs — wall clock time, CPU
time of its whole process tree and the bytes it sends to the server. The
measured extension runs completely unchanged and its exit code is passed
through. Set `XYMONEXT_ENABLE="no"` in `xymonext.cfg` (or in
`standalone.cfg`) to run the extensions directly again.

## Installing an extension manually

1. Copy `extensions/<name>/<name>.sh` to `$XYMONHOME/ext/` on the client.
2. Copy the configuration file (if any) to
   `$XYMONHOME/etc/my-xymon-extensions/`.
3. Add a task section to `$XYMONHOME/etc/clientlaunch.d/<name>.cfg`
   (or directly to `clientlaunch.cfg`) — **not** to `tasks.d`, which
   is the drop-in directory of the *server's* xymonlaunch:

   ```
   [myextension]
       ENVFILE $XYMONHOME/etc/xymonclient.cfg
       CMD $XYMONHOME/ext/myextension.sh
       LOGFILE $XYMONHOME/logs/myextension.log
       INTERVAL 4m
   ```

   On a Xymon server built from the sources, the server's `tasks.cfg`
   starts the local client and `clientlaunch.cfg` is not read: there
   the `directory <client>/etc/clientlaunch.d` line goes at the end of
   the server's `tasks.cfg` instead, and into that file only (see
   [packaging/README.md](packaging/README.md), "Server and client from
   one source build").

4. Restart the Xymon client.

## Hosts without a Xymon client (OpenWrt / TurrisOS)

No Xymon client exists for OpenWrt/TurrisOS — the extensions run there
anyway: [`standalone/`](standalone/) contains a minimal replacement for
the client's environment (`xymon-run.sh`) and for the `xymon` sender
binary (`xymon-send.sh`, plain TCP via BusyBox `nc`/`ncat`/`socat`).
Extensions run unmodified on top of it, scheduled by cron, and the
same mechanism works for every future extension in this repository.
`make opkg` builds an installable `.ipk` package. See
[standalone/README.md](standalone/README.md).

## Building packages

Package builds are driven by the top-level `Makefile`:

```sh
make deb        # Build client .deb (on Debian/Ubuntu, requires dpkg-deb)
make deb-server # Build server .deb (Xymon server configuration)
make rpm        # Build .rpm (on Rocky/EL, requires rpm-build)
make freebsd    # Build FreeBSD .pkg (on FreeBSD, requires pkg(8))
make opkg       # Build OpenWrt/TurrisOS .ipk (builds on any platform)
make test       # Run shellcheck + unit tests
```

Each package installs the extension scripts into the platform's Xymon
client `ext/` directory and drops a matching `clientlaunch.d` snippet, so an
extension is active after installation without manual editing.

For a Xymon client that was compiled by hand on Rocky/EL (no
`xymon-client` rpm, e.g. below `/usr/local/xymon/client`):

```sh
RPM_XYMONHOME=/usr/local/xymon/client RPM_CLIENTDEP=no make rpm
```

See [packaging/README.md](packaging/README.md) for the details.

## Testing

- `shellcheck` (with `--shell=sh`) must pass for all scripts.
- The Ubuntu CI job runs `make test` (shellcheck and the unit tests)
  and `make graphcheck`.
- OpenWrt/TurrisOS compatibility is enforced by running the test suite
  under BusyBox `sh` with BusyBox userland in CI.
- CI builds the client and server `.deb` packages and installs both on the
  same runner to check for file conflicts. It bypasses the Xymon dependencies
  for this check, so it verifies the package layout. CI also builds the
  `.ipk` and lists its contents.
- Rocky Linux 8, 9 and 10 jobs build the default RPM and a second RPM
  using the source-build client layout
  (`RPM_XYMONHOME=/usr/local/xymon/client`, `RPM_CLIENTDEP=no`). They
  install the second RPM, run the DNF extension, and check the SMART
  sudoers variants with each release's `visudo`.
- The native FreeBSD VM job is disabled; CI does not currently test
  FreeBSD or build its package.

## Contributing

See [CLAUDE.md](CLAUDE.md) for the coding and portability rules that all
contributions — human or AI-assisted — must follow.
[TODO.md](TODO.md) tracks open decisions and checks that need hardware.

## License

TBD.
