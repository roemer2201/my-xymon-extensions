# CLAUDE.md

Guidance for Claude Code (and other contributors) when working in this
repository.

## What this repository is

A collection of extensions (custom monitoring tests) for the **Xymon**
systems monitor. Every extension must run unmodified on:

- **Ubuntu** (current LTS releases)
- **Rocky Linux** (and other Enterprise-Linux derivatives)
- **FreeBSD** (currently supported releases)
- **OpenWrt/TurrisOS** (BusyBox userland; no Xymon client exists there —
  extensions run through the `standalone/` runner instead)

From this repository, native **deb**, **rpm**, **FreeBSD pkg** and
**opkg (.ipk)** packages are built.

Exception: powerline is a Linux server-only collector, shipped only in
my-xymon-extensions-server (stage-server.sh): tasks.d, server ext/, its own
config directory. Still POSIX sh/awk (tested with dash and BusyBox), but
iproute2, flock and the helper's fixed tool paths target Ubuntu. Its RRDs
come from native trends messages (explicit unknowns), not NCV.
fritz-wifi is the second one (TR-064 via curl, flock): it reports into
the `wifi` column and writes the wifi RRD files via trends messages; its
password file is never installed by a package.
fritzbox is the third (TR-064/UPnP via curl, flock, the same password
file): one collector, one login per box, several columns (fritzdsl,
fritzwan, fritzsys, fritzlog, fritzfw, fritzlan, fritztel) - the one
deliberate exception to "one extension, one column". Up to 0.28 fritzdsl
and fritzwan were client extensions; their RRD files are kept. Its
status texts carry the trends values a second time as a hidden NCV
block (pinned in tests/fritzbox/run.sh). Its plc module hands the box's adapter list to powerline through a
file in $XYMONVAR/fritzbox, because a column has only one sender.
procs is the one client extension that sends no status message in its
default mode: it sends a `client HOST.OSTYPE` message with only the
[date] and [ps] sections, so the server's xymond_client checks the
analysis.cfg PROC rules and builds the `procs` column itself (and,
xymond_client defaults, clear `msgs`/`files` columns - NOCOLUMNS in
hosts.cfg). The server cuts the command out of every ps line at the
offset of "CMD" (FreeBSD: "COMMAND") in the first line, so BusyBox ps
is rewritten into fixed columns; PROCS_MODE="local" mirrors
unix_procs_report() and reports a normal status.
dnf is the one client extension whose launch snippet differs per
package: the shared snippet carries a DISABLED line (deb and FreeBSD
hosts have no dnf) and the rpm spec removes it in %install (pinned).
Every dnf call uses -C to read root's system cache. Queries also use
--assumeno and override no signature check except repo_gpgcheck of the
repositories the admin lists in DNF_NO_REPO_GPGCHECK (tests/dnf/fakednf
refuses anything else). A repository that cannot be loaded is named and
left out: it must neither disappear silently from the counts nor hide
the updates of the others.
The column is not called yum because hobbit-plugins owns
clientlaunch.d/yum.cfg.
nfsserver-sampler.sh is the one long-running client task: a second
section of clientlaunch.d/nfsserver.cfg (INTERVAL only restarts it, no
MAXTIME, not through xymonext.sh) that samples the 32-bit nfsd byte
counters of kernels before 5.12 every second for nfsserver.sh. It stops
as soon as its parent process changes, so it refuses any parent but
xymonlaunch, and the standalone runner skips it (pinned in tests/run.sh).
With SAMPLER_DIR=auto its totals are published in a usable /dev/shm for
UIDs up to 999; both scripts carry the same
sampler_dir() (pinned in tests/nfsserver/run.sh).

## Hard portability rules

These rules are non-negotiable. Violating any of them breaks at least one
target platform.

### Shell

- Shebang is always `#!/bin/sh`. Scripts must be pure **POSIX sh** —
  they run under `dash` (Ubuntu default), `bash --posix` and FreeBSD
  `/bin/sh`.
- Forbidden bashisms include (not exhaustive): `[[ ]]`, arrays,
  `function name()`, `local -x`, `${var/pattern/repl}`, `$'...'`,
  `source` (use `.`), `echo -e`/`echo -n` (use `printf`), process
  substitution `<(...)`, `&>` redirection.
- Use `command -v`, never `which`.
- `shellcheck --shell=sh` must pass with zero warnings.
- Scripts must also run under **BusyBox ash with BusyBox userland**
  (OpenWrt/TurrisOS): stick to POSIX options of `awk`, `sed`, `grep`,
  `tr`, `sort` etc. — BusyBox implements little beyond POSIX. CI runs
  the test suite under BusyBox to enforce this.

### Userland tool differences (GNU vs. BSD)

- `sed -i` is **not portable** (BSD sed needs `sed -i ''`). Write to a
  temp file and `mv` instead.
- `date -d` (GNU) does not exist on FreeBSD (`date -v`/`date -r` there).
  Prefer arithmetic on epoch seconds; get epoch via `date +%s` (portable).
- No `grep -P`; stick to BRE/ERE (`grep -E`). No GNU-only `awk` features
  (use POSIX awk; the system awk on FreeBSD is BWK awk, on Ubuntu mawk).
- No `readlink -f` (not on older FreeBSD); avoid or provide a fallback.
- `ps`, `df`, `stat`, `top` have different flags/output per platform —
  always guard platform-specific invocations with a `uname` switch:

  ```sh
  case "$(uname -s)" in
      Linux)   ... ;;
      FreeBSD) ... ;;
      *)       ... ;;
  esac
  ```

- Temp files: use `mktemp` (portable enough) inside `$XYMONTMP`, and
  always clean up via `trap ... EXIT INT TERM`.

### Xymon integration

- Never hardcode Xymon paths. Use the environment that `xymonlaunch`
  provides: `$XYMON` (the xymon binary), `$XYMSRV`/`$XYMSERVERS`
  (server address), `$XYMONHOME`, `$XYMONTMP`, `$XYMONCLIENTLOGS`,
  `$MACHINE`/`$MACHINEDOTS` (client hostname).
- Known install locations (for packaging only, never in scripts):
  - Debian/Ubuntu: `/usr/lib/xymon/client`
  - EL/Rocky: there is no EPEL package of Xymon. Terabithia builds
    (package `xymon-client`): `/usr/lib64/xymon/client`, the rpm
    spec's default. A client built from the sources: wherever it was
    installed, typically `<XYMONTOPDIR>/client`; build the rpm for it
    with `RPM_XYMONHOME=<dir> RPM_CLIENTDEP=no make rpm`.
  - FreeBSD (ports `net-mgmt/xymon-client`): `/usr/local/www/xymon/client`
- Status reports go through `$XYMON $XYMSRV "status ..."` — never call a
  hardcoded binary path or open sockets yourself.
- Do not assume a full Xymon client installation: on OpenWrt/TurrisOS
  the environment and `$XYMON` are provided by `standalone/xymon-run.sh`
  and `standalone/xymon-send.sh`. Anything an extension needs beyond
  the documented environment variables breaks the standalone mode.
- One extension reports exactly **one column**. Column names are
  lowercase, max ~8 chars, no dots.
- Colors: `green` (ok), `yellow` (warning), `red` (critical), `clear`
  (test not applicable / missing prerequisites). Use `clear`, not `red`,
  when a platform lacks the required tool or interface.

## Repository conventions

- New extension → new directory `extensions/<name>/` containing:
  - `<name>.sh` — the script (executable, POSIX sh)
  - `<name>.cfg` — default config, only if the extension is configurable;
    read from `$XYMONHOME/etc/my-xymon-extensions/<name>.cfg` with sane
    built-in defaults so the extension works without a config file
    (`$XYMONHOME/etc` itself is shared with the server and
    `hobbit-plugins`). Up to 0.19.0 the files sat in `etc/`; the
    packages move edited ones at install time, because a runtime
    fallback never fires once the package has installed the new default.
  - `README.md` — purpose, column name, thresholds, platform notes
  - `server/` — everything the **Xymon server** needs, if the extension
    produces RRD graphs. Never tell users to edit a stock config file:
    ship ready-made drop-in files, one per Xymon config file, all named
    `<name>.cfg`:
    - `server/xymonserver.d/…` — `TEST2RRD`, `NCV_*`/`SPLITNCV_*`,
      `GRAPHS`/`GRAPHS_<column>` (append with `NAME+=`, leading comma,
      and note that this requires the file to be read after the stock
      settings)
    - `server/graphs.d/…` — the `[graphname]` definitions
    - `server/rrddefinitions.d/…` — RRA archives, rarely needed
    - `server/README.md` — how to install them, verify, and alert

    This works because Xymon reads *every* config file through the same
    reader (`stackfgets()`, `lib/stackio.c`), which understands
    `include`, `directory` and the `optional` prefix — the manual
    documents it only for `hosts.cfg`/`alerts.cfg`. Confirmed in the
    sources for `graphs.cfg` (`load_gdefs()`), `rrddefinitions.cfg`
    (`load_rrddefs()`) and `xymonserver.cfg` (`loadenv()`).
- Add a xymonlaunch snippet for the extension under
  `packaging/common/clientlaunch.d/<name>.cfg` so all client packages
  ship it. It is installed into the **client's** drop-in directory
  `$XYMONHOME/etc/clientlaunch.d`, never into `tasks.d` — that one
  belongs to the server's xymonlaunch, and on Debian the server's
  `tasks.cfg` includes the client's list as well, so a snippet in
  `tasks.d` can run twice on a combined host.
- The installed file list lives in exactly one place per package:
  `packaging/common/stage.sh` for the **client** packages,
  `packaging/common/stage-server.sh` for the **server** package
  (`packaging/deb-server`, Debian/Ubuntu only so far). Extend them
  whenever an extension is added, renamed or gains new installed files,
  and check that all packagings still cover the change (`packaging/deb`,
  `packaging/rpm`, `packaging/freebsd`, `packaging/opkg`,
  `packaging/deb-server`: conffiles lists, plist, `%files`). A change
  is not complete until all package definitions are consistent —
  `tests/run.sh` pins this and fails on a mismatch.
- Xymon's drop-in directories (`clientlaunch.d`, `graphs.d`,
  `xymonserver.d`, `rrddefinitions.d`, `tasks.d`) are shared with other
  packages, and dpkg refuses two packages claiming one path.
  `hobbit-plugins` claims many names in `clientlaunch.d`, `graphs.d` and
  `xymonserver.d` (among them `temp.cfg`), so **no package here installs
  any of them**: the `temp` drop-ins ship as documentation
  (`SKIP_SNIPPETS` in `stage.sh`, `SKIP_EXTENSIONS` in
  `stage-server.sh`). The one exception is the rpm, which copies the
  documented `clientlaunch.d/temp.cfg` into place in `%install` (EL has
  no hobbit-plugins; pinned in `tests/run.sh`). `tasks.d` and `rrddefinitions.d` are free. Before
  adding a drop-in, check `dpkg -S /etc/xymon/<dir>/<name>.cfg`;
  `tests/run.sh` pins the known-taken names.
- `/etc/sudoers.d` is shared too (`hobbit-plugins` owns `xymon`).
  Anything installed there is named after the package, mode 0440, with
  its rule commented out, and has no dot or trailing `~` in its name
  (sudo ignores those). `tests/run.sh` pins this and runs `visudo -c`.
- Read order matters where two packages configure one column: the
  first `TEST2RRD` entry wins (prepend with
  `TEST2RRD="x=ncv,$TEST2RRD"` to be independent of it), while for
  duplicate `[graph]` sections the **last** one parsed wins.
- `GRAPHS` must contain an entry named like the column's `TEST2RRD`
  name (for `x=ncv` the stock `ncv`), or svcstatus.cgi draws none of
  `GRAPHS_<column>` (`lib/htmllog.c`). The trends page puts every
  `<column>,*.rrd` under that entry and draws the graph of that name in
  pictures of at most 5 files; use `<column>::99` when that graph draws
  only some of them, or the other pictures stay empty.
- On Debian/Ubuntu the Xymon **server and client share `/etc/xymon`**,
  and the `xymon` package depends on `xymon-client`, so both of our
  packages can end up on the same host. dpkg refuses two packages that
  ship the same path: the client owns `my-xymon-extensions/<name>.cfg`
  and its `clientlaunch.d/` snippets, the server package only the
  `xymonserver.d/`, `graphs.d/` and `rrddefinitions.d/` drop-ins. Never
  let the two lists intersect.
- Maintainer scripts must not edit another package's conffile
  (`xymonserver.cfg`, `graphs.cfg`, `rrddefinitions.cfg` belong to
  `xymon`) — dpkg would prompt on its next upgrade. Detect and print
  the line the admin has to add instead.
- Version is maintained in one place (`VERSION` file at the repo root)
  and consumed by all package builds. Only the rpm `%changelog` is
  written by hand: its newest entry must name `VERSION` (pinned).
- Every `*.sh` is executable (0755, pinned): a local `chmod +x` on a
  build host makes `git pull` refuse to merge and silently builds a stale
  tree. A sourced library would be the one exception.

## Build & test commands

```sh
make test       # shellcheck + unit tests — run this before every commit
make deb        # build client .deb  (requires Debian/Ubuntu tooling)
make deb-server # build server .deb  (Xymon server drop-in config)
make rpm        # build .rpm  (requires rpmbuild)
make freebsd    # build .pkg  (requires FreeBSD pkg(8))
make opkg       # build .ipk  (plain tar+gzip, builds anywhere)
```

`make deb|rpm|freebsd` only work on the matching platform; see the
[testing notes](README.md#testing) for current CI coverage. Never mark
packaging work as verified unless the corresponding build actually ran.

## Style

- Indentation: 4 spaces, no tabs (except in Makefiles).
- `set -u` at the top of every script; check exit codes explicitly
  (`set -e` is too surprising in sh — do not rely on it).
- Quote all variable expansions: `"$var"`.
- Keep scripts self-contained; shared code lives in
  `extensions/lib/common.sh` and is sourced with
  `. "$XYMONHOME/ext/lib/common.sh"` only when genuinely reused.
- Comments and documentation in English.
