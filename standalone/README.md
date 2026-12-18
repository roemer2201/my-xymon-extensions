# standalone — running extensions without a Xymon client

Runs the extensions from this repository on hosts that have **no Xymon
client** — OpenWrt/TurrisOS routers, appliances, minimal containers.

## How it works

The extensions only talk to Xymon through a tiny contract: a handful of
environment variables plus the `$XYMON $XYMSRV "status ..."` call.
This directory provides drop-in replacements for both halves of that
contract:

- **`xymon-send.sh`** — replaces the `xymon(1)` client binary. Speaks
  the wire protocol directly (TCP to port 1984, write message, close)
  using whatever transport the host has: BusyBox `nc`, `ncat` or
  `socat`.
- **`xymon-run.sh`** — replaces `xymonlaunch`. Reads a small config
  file, exports the full Xymon environment (`$XYMON` → `xymon-send.sh`,
  `$XYMSRV`, `$MACHINE`, `$XYMONHOME`, `$XYMONTMP`, …) and runs the
  requested extension(s) from `$XYMONHOME/ext/`.

Extensions run **unmodified** — they cannot tell the difference from a
full client. Any future extension in this repo works the same way:
drop its script into `ext/`, done.

When the [`xymonext`](../extensions/xymonext/) extension is installed,
the runner calls the extensions through its wrapper
(`ext/xymonext.sh <name>`), which measures how long each test takes,
how much CPU it burns and how many bytes it sends, and reports that in
the `xymonext` column. The measured extension still runs unmodified;
`XYMONEXT_ENABLE="no"` in `standalone.cfg` turns the measuring off.

Scheduling is plain cron (`crontab.example`); no daemon needed. The
runner uses `flock`, installed as a package dependency on OpenWrt, to
skip an invocation while another run for the same installation is
active. A slow check can still delay the other checks in its batch.

## Installation on OpenWrt / TurrisOS

### Via package (recommended)

```sh
opkg install smartmontools
opkg install my-xymon-extensions_<version>_all.ipk   # built with "make opkg"
```

The package installs the scripts to `/usr/lib/xymon-standalone/` and
all configuration to `/etc/xymon-standalone/` (preserved on
sysupgrade): `standalone.cfg` for the runner itself plus one
`<extension>.cfg` per extension. `/usr/lib/xymon-standalone/etc` is a
symlink to `/etc/xymon-standalone`, so the extensions find their
config through `$XYMONHOME/etc/my-xymon-extensions/<name>.cfg` as on a full client.

Upgrading from 0.19.0 or older moves the per-extension files from
`/etc/xymon-standalone/` into `my-xymon-extensions/`. A file you
edited replaces the new default there (the default is kept as
`<name>.cfg-opkg`, opkg's own naming); an unchanged one is simply
replaced by the new default - the package compares it with the
checksum opkg recorded when it installed the file. opkg prints
`Not deleting modified conffile` and `file_sha256sum_alloc: Failed to
open file` for every old file during that one upgrade: it checks the
old files after it has already deleted them as obsolete. Both messages
are harmless; nothing is lost.

### Manual (three files + extension)

Install `flock` on the router (e.g. `opkg install flock` on OpenWrt)
so cron and manual invocations cannot overlap. Without it the runner
still works, but the scheduler must prevent concurrent runs.

```sh
DEST=/usr/lib/xymon-standalone
mkdir -p $DEST/ext
ssh root@router "ln -s /etc/xymon-standalone $DEST/etc"
scp standalone/xymon-run.sh standalone/xymon-send.sh root@router:$DEST/
scp extensions/smart/smart.sh root@router:$DEST/ext/
scp extensions/smart/smart.cfg root@router:/etc/xymon-standalone/  # optional
scp standalone/standalone.cfg root@router:/etc/xymon-standalone/
```

## Setup

1. Edit `/etc/xymon-standalone/standalone.cfg` — at minimum set
   `XYMSRV` (the Xymon server) and check `MACHINEDOTS` (must match the
   host's entry in the server's `hosts.cfg`). The `TESTS` line selects
   which extensions `xymon-run.sh all` runs; it defaults to the local
   health tests (`disk la memory procs smart temp` and more, see the
   file). Commented out or empty, all installed extensions run. The
   `memory` extension reports under the column name `mem` by default
   (see
   [extensions/memory/README.md](../extensions/memory/README.md)), so
   it never collides with the `memory` column a full Xymon client
   reports on the server.
2. Add the host to `hosts.cfg` on the Xymon server.
3. Test interactively on the router:

   ```sh
   /usr/lib/xymon-standalone/xymon-run.sh -n smart   # dry run, prints report
   /usr/lib/xymon-standalone/xymon-run.sh smart      # sends for real
   ```

4. Schedule it — append to `/etc/crontabs/root` (see
   `crontab.example`):

   ```
   */4 * * * * /usr/lib/xymon-standalone/xymon-run.sh all
   ```

   then `/etc/init.d/cron restart`. The usual RRD heartbeat is 10
   minutes; a longer gap between reports can leave holes in a graph.
   The status column normally turns purple after 30 minutes.

Run logs go to `$XYMONTMP` (default `/tmp`, a RAM disk on OpenWrt) as
`<extension>.log`.

## TurrisOS / OpenWrt notes

- Everything runs as **root** on the router, so the sudo setup from
  the smart extension docs does not apply (`USE_SUDO=auto` simply
  never engages).
- `smartctl` comes from the `smartmontools` package
  (`opkg install smartmontools`).
- USB disks may need `-d sat` — use a `device` line in
  `/etc/xymon-standalone/my-xymon-extensions/smart.cfg` as usual.
- BusyBox `nc` is part of the default OpenWrt/TurrisOS busybox build;
  if yours lacks it, install `netcat` or `socat`.
- Only the extension columns are reported — this runner does not
  replace a full Xymon client. The `temp`, `la`, `memory`, `disk` and
  `procs` extensions in this repository cover the most important local
  health metrics for such hosts (temperatures, load average, memory
  utilization, filesystem usage, required processes); network traffic
  etc. remain unreported.
- The `wifi` extension is in the default `TESTS` list: on access
  points it reports client counts, channel utilization, airtime and
  more (see `extensions/wifi/README.md`). On routers without AP
  radios it reports a `clear` column — remove it from `TESTS` there
  if you don't want that.
- The `if_link` extension is in the default `TESTS` list: it counts
  the link state changes of the router's physical Ethernet ports
  (including the individual DSA switch ports, e.g. `lan0`..`lan4` on
  a Turris Omnia). It stays green unless you configure thresholds -
  see `extensions/if_link/README.md`. The graph uses the actual time
  between samples; alert thresholds still count changes per poll.
- The `lxc` extension is in the default `TESTS` list: on a router
  running LXC containers (`opkg install lxc lxc-info`) it reports
  which containers exist, which of them are supposed to run — taken
  from `lxc.start.auto`, `/etc/config/lxc-auto` and `lxc-autostart`,
  so nothing has to be configured twice — and what each one costs in
  memory, CPU and traffic; see `extensions/lxc/README.md`. Without
  the lxc tools it reports a `clear` column — remove it from `TESTS`
  there if you don't want that. Keep the cron interval stable, since
  cpu and network are averages since the previous poll.
- The `procs` extension is in the default `TESTS` list: it sends the
  router's process list to the Xymon server as a client message, so
  the `PROC` rules in the server's `analysis.cfg` produce the standard
  `procs` column, exactly as for a full client. Add
  `NOCOLUMNS:msgs,files` to the router's `hosts.cfg` line, or the
  server also shows `clear` columns `msgs` and `files` for it.
  BusyBox `ps` is rewritten into the format the server needs;
  TurrisOS has procps-ng and sends the full client's format. With
  `PROCS_MODE="local"` the rules are checked on the router instead -
  see `extensions/procs/README.md`.
- The FRITZ!Box pollers `fritzdsl`/`fritzwan` are no longer part of the
  opkg package (up to 0.28 they were installed but not in `TESTS`):
  since 0.29 they are modules of the server-only
  [fritzbox collector](../extensions/fritzbox/server/README.md), which
  polls the box from the Xymon server.
- The transport is the plain Xymon protocol (unencrypted TCP :1984),
  exactly like a normal Xymon client — fine on a LAN/VPN, not meant to
  cross the open internet.

## Using it for future extensions

Nothing extension-specific lives in the runner. To run another
extension from this repository (or your own) on such a host:

1. Copy `extensions/<name>/<name>.sh` to
   `/usr/lib/xymon-standalone/ext/<name>.sh`.
2. Optional config to `/etc/xymon-standalone/my-xymon-extensions/<name>.cfg`.
3. Add it to `TESTS` in `/etc/xymon-standalone/standalone.cfg` so
   `xymon-run.sh all` picks it up (or schedule `xymon-run.sh <name>`
   separately).

The `make opkg` package ships the client extensions and measurement
wrapper. The server-only powerline, fritz-wifi and fritzbox collectors
belong to the server package. Rebuild and reinstall the appropriate
package after changing an extension.

The runner accepts plain extension names (letters, digits, `_` and `-`),
so executable and log paths stay inside their configured directories.
Helpers such as `claude-expiry` must be invoked by their extension.
Failed status or data delivery now makes the client extension and runner
exit nonzero. With OpenBSD nc the sender detects and uses `-N` to finish
the request at stdin EOF instead of waiting for an idle timeout.
