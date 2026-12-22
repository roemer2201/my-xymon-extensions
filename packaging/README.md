# Packaging

Native packages for the three target platforms are built from the
top-level Makefile; the version comes from the `VERSION` file:

```sh
make deb        # on Debian/Ubuntu   -> build/my-xymon-extensions_<ver>-1_all.deb
make deb-server # on Debian/Ubuntu   -> build/my-xymon-extensions-server_<ver>-1_all.deb
make rpm        # on Rocky/EL        -> build/rpm/RPMS/noarch/*.rpm
make freebsd    # on FreeBSD         -> build/freebsd/out/*.pkg
make opkg       # on any platform    -> build/opkg/out/*.ipk (OpenWrt/TurrisOS)
```

deb/rpm/freebsd only build on their own platform (`dpkg-deb`,
`rpmbuild`, `pkg(8)`); the .ipk is plain tar+gzip and builds anywhere.
CI builds all of them except the FreeBSD package (its VM job is
disabled, see the top-level README, "Testing").

The FreeBSD build needs a ports tree: the `@sample` keyword of
`freebsd/pkg-plist` is no part of `pkg(8)`, which reads its definition
from `$PORTSDIR/Keywords/sample.ucl` (default `/usr/ports`;
`external_keyword()` in pkg's `libpkg/pkg_ports.c`).

All targets except `deb-server` build the **client** package; their
file list is maintained in exactly one place, `common/stage.sh`, which
every one of those builds calls. The **server** package has its own
list in `common/stage-server.sh` — it installs entirely different
files into an entirely different tree.

## Install layout per platform

| | ext script | config (`smart.cfg`, `clientlaunch.d/`) | docs |
|---|---|---|---|
| deb | `/usr/lib/xymon/client/ext/` | `/etc/xymon/` (conffiles; reachable as `$XYMONCLIENTHOME/etc` via Debian's symlink) | `/usr/share/doc/my-xymon-extensions/` |
| deb-server | — (no client files) | `/etc/xymon/{xymonserver,graphs,rrddefinitions,tasks}.d/`, `/etc/xymon/my-xymon-extensions-server/` and `/etc/sudoers.d/my-xymon-extensions-server` (all conffiles) | `/usr/share/doc/my-xymon-extensions-server/` |
| rpm | `/usr/lib64/xymon/client/ext/`; claude's sudo helper in `/usr/libexec/my-xymon-extensions/` | `/usr/lib64/xymon/client/etc/` (`%config(noreplace)`) | `/usr/share/doc/my-xymon-extensions/` |
| FreeBSD | `/usr/local/www/xymon/client/ext/` | `/usr/local/www/xymon/client/etc/` (`@sample`) | `/usr/local/share/doc/my-xymon-extensions/` |
| opkg | `/usr/lib/xymon-standalone/ext/` | `/etc/xymon-standalone/` (conffiles; incl. `standalone.cfg`, no launch snippets — no xymonlaunch; `/usr/lib/xymon-standalone/etc` is a symlink to it) | none (flash space) |

The opkg package targets hosts **without** a Xymon client
(OpenWrt/TurrisOS): it additionally ships the standalone runner
(`xymon-run.sh`/`xymon-send.sh` from `standalone/`) and is driven by
cron instead of xymonlaunch — see `standalone/README.md`.

The rpm layout defaults to the Terabithia xymon-client builds
(`XYMONHOME=/usr/lib64/xymon/client`). For a different layout rebuild
with:

```sh
sh packaging/rpm/build.sh --define 'xymonhome /usr/share/xymon-client'
```

### rpm for a Xymon client compiled by hand

A Xymon client that was built from the sources is in no rpm database,
so the default package fits it in two ways not: its files would land in
the wrong directory, and its dependency on the `xymon-client` rpm could
never be satisfied. Two environment variables, read by
`packaging/rpm/build.sh` and therefore also usable with `make rpm`,
take care of both:

| Variable | Meaning |
|---|---|
| `RPM_XYMONHOME` | the client directory - the one that holds `bin/`, `etc/` and `ext/` (the client's `$XYMONCLIENTHOME`) |
| `RPM_CLIENTDEP=no` | build without `Requires: xymon-client` (spec: `--without clientdep`) |

```sh
dnf install rpm-build make
RPM_XYMONHOME=/usr/local/xymon/client RPM_CLIENTDEP=no make rpm
dnf install build/rpm/RPMS/noarch/my-xymon-extensions-*.noarch.rpm
```

`smartmontools` stays a dependency. Mind the sudo rules: Xymon's
`make install` gives the client directory and its `ext/` to the xymon
user, and a rule naming a script in there would let that user replace
it and run anything as root. That is why the rpm installs the one sudo
helper it has, `claude-expiry.sh`, as
`/usr/libexec/my-xymon-extensions/claude-expiry.sh` - root-owned and
the same for every layout - and makes it the default of `claude.sh`;
the sudo rule names that path. The post-install warns when the client
directory or `ext/` can be written by anyone but root, and names
sudoers files whose rules point below it. The package name and version are
the same for every layout, so do not mix packages built for different
client directories in one repository.

A client built from the sources ships a `clientlaunch.cfg` that reads
no drop-in directory. The package creates
`$RPM_XYMONHOME/etc/clientlaunch.d`, but it does not edit
`clientlaunch.cfg`; its post-install checks the file and prints the
line to add:

```
directory /usr/local/xymon/client/etc/clientlaunch.d
```

The path has to be written out: xymonlaunch does not expand
`$XYMONCLIENTHOME` in a `directory` line. Then restart the client.

#### Server and client from one source build

A Xymon **server** built from the sources installs a client as well:
`build/Makefile.rules` puts the server at `$XYMONTOPDIR/server` and the
client at `$XYMONTOPDIR/client`. On such a host only the server's
xymonlaunch runs (`xymon.sh start`, with `server/etc/tasks.cfg`), and
its stock `tasks.cfg` starts the local client itself:

```
[xymonclient]
	ENVFILE /home/xymon/client/etc/xymonclient.cfg
	NEEDS xymond
	CMD /home/xymon/client/bin/xymonclient.sh
	LOGFILE $XYMONSERVERLOGS/xymonclient.log
	INTERVAL 5m
```

`client/etc/clientlaunch.cfg` and `client/runclient.sh` are never used
there, so the drop-in line in `clientlaunch.cfg` would change nothing:
no extension starts, and nothing reports an error. Add it at the end of
the **server's** `tasks.cfg` instead (with `XYMONTOPDIR=/home/xymon`):

```
directory /home/xymon/client/etc/clientlaunch.d
```

and restart Xymon (`/home/xymon/server/xymon.sh restart`). The snippets
stay in the client's `clientlaunch.d`; nothing goes to the server's
`tasks.d`. Put the line into one of the two files only: should
`runclient.sh` ever be started as well, every extension would run
twice.

The tasks work unchanged under the server's launcher: its environment
(`xymonserver.cfg`) defines `$XYMONCLIENTHOME`, and xymonlaunch loads a
task's `ENVFILE` (here the client's `xymonclient.cfg`, which defines
`$XYMONCLIENTLOGS`) in the child process before it expands `LOGFILE`
(`common/xymonlaunch.c`, verified in Xymon 4.3.30).

The rpm post-install detects this layout - a `tasks.cfg` in
`<client>/../server/etc` with an enabled task whose `CMD` runs this
client's `xymonclient.sh`, written out or as `$XYMONCLIENTHOME` (resolved
through the server's `xymonserver.cfg`) - and then names `tasks.cfg`
instead of `clientlaunch.cfg`, with its real path. It points out the
line if it is in `clientlaunch.cfg` as well, and edits neither file.
Installation tested on Rocky Linux 10.3 with Xymon 4.3.30 built from
the sources, server and client below `/home/xymon`.

Built on Rocky Linux the package carries that release's dist tag
(`.el10`); it is `noarch` and installs on every EL release. The
installation was tested on Rocky Linux 10 (in a container, with a
client tree laid out like a source build).

## Activation after installation

The packages deliberately do **not** edit `clientlaunch.cfg` (it is
owned by the xymon-client package). After installing, once per host:

1. Install the sudoers rules for smart: one of the variants in
   `smart/sudoers.example` in the docs directory, all of which ship
   commented out (see `extensions/smart/README.md`, "Privileges").
2. Ensure `clientlaunch.cfg` reads the `clientlaunch.d` directory
   using its literal path, e.g. `directory /usr/local/xymon/client/etc/clientlaunch.d`
   for a source client in `/usr/local/xymon/client`. On Debian/Ubuntu this is already
   the case: the init script writes one `include` line per `*.cfg`
   into `/var/run/xymon/clientlaunch-include.cfg`, which both
   `clientlaunch.cfg` and the server's `tasks.cfg` read. Where a
   Xymon server built from the sources starts the client, the line
   goes into the server's `tasks.cfg` instead (see "Server and client
   from one source build" above).
3. Restart the Xymon client (a restart, not a reload — on
   Debian/Ubuntu that include list is regenerated at start).

Never put these snippets into `tasks.d`: that is the drop-in directory
of the **server's** xymonlaunch. Up to 0.14.0 this repository did, and
on a host that is both server and client the extensions could end up
running twice. The deb migrates the files with
`dpkg-maintscript-helper mv_conffile` (called from `preinst`,
`postinst` and `postrm`, as that helper requires), so a snippet you
edited — an enabled `wifi`, say — arrives at the new path with your
changes intact; dpkg then asks about it with its usual conffile prompt,
because your version differs from the shipped one. The post-install
also points out a leftover `directory /etc/xymon/tasks.d` line in
`clientlaunch.cfg`, which older versions of this package asked you to
add and which must go. rpm and FreeBSD have no such migration: an
edited old snippet is left behind as `.rpmsave` resp. as an untouched
file in `tasks.d` and can simply be deleted.

The post-install output of the deb/rpm packages repeats these steps
with the platform's concrete paths.

## The server package (`deb-server`)

Every extension that produces RRD graphs also needs a few lines on the
Xymon **server**. `my-xymon-extensions-server` installs them, as
conffiles, into the drop-in directories Xymon reads them from:

| | installed to |
|---|---|
| `TEST2RRD`, `NCV_*`/`SPLITNCV_*`, `GRAPHS*` | `/etc/xymon/xymonserver.d/<ext>.cfg` |
| graph definitions | `/etc/xymon/graphs.d/<ext>.cfg` |
| RRA archives (if_link, systemd) | `/etc/xymon/rrddefinitions.d/if_link.cfg`, `systemd.cfg` |
| per-extension server docs | `/usr/share/doc/my-xymon-extensions-server/<ext>/` |

It depends on `xymon` (the Debian server package), the client package
depends on `xymon-client` — they are installed independently, or
together on a host that is both.

### The /etc/xymon overlap

On Debian/Ubuntu the server and the client share one config directory,
`/etc/xymon`, and `xymon` depends on `xymon-client`, so on a Xymon
server both of our packages are a realistic combination. dpkg refuses
to install two packages that ship the same path, so the two file lists
must stay disjoint:

- client: `/etc/xymon/my-xymon-extensions/<name>.cfg` and
  `/etc/xymon/clientlaunch.d/<name>.cfg`
- server: only the three drop-in directories above

The same applies to **other** packages: `clientlaunch.d`, `graphs.d`,
`xymonserver.d`, `rrddefinitions.d` and `tasks.d` belong to no one
package. `hobbit-plugins` claims many names in the first three
(`temp.cfg` among them), so neither package installs any of them; the
`temp` configuration ships as documentation (see
`extensions/temp/server/README.md`). Only the rpm installs the `temp`
launch snippet, copied from the docs in `%install`: EL has no
hobbit-plugins. `tasks.d` ships empty with `xymon`,
so the server-only `powerline` task lives there. `tests/run.sh` pins the
taken names (Ubuntu 24.04) and the `temp` documentation files.

`tests/run.sh` stages both with the Debian paths and fails if a single
path appears in both; the CI job additionally installs both packages
with dpkg and compares the file lists it recorded.

### What the package does not do

It does not edit `xymonserver.cfg`, `graphs.cfg` or
`rrddefinitions.cfg` — conffiles of the `xymon` package; editing them
would make dpkg prompt on its next upgrade. `deb-server/postinst`
instead checks whether each drop-in directory is read at all and prints
the missing `optional directory` line. Debian wires up `xymonserver.d`
and `graphs.d` itself, but ships no `rrddefinitions.d`, so that one is
normally the single TODO. It also does not restart Xymon — the
post-install prints `service xymon restart` and leaves the timing to
the admin.

## Server-side files in the client packages

The client packages (deb, rpm, FreeBSD) additionally carry the same
drop-in files as **documentation**, for servers that are not
Debian/Ubuntu or where the server package is not used:

```
<docdir>/<extension>/server/README.md
<docdir>/<extension>/server/xymonserver.d/<extension>.cfg
<docdir>/<extension>/server/graphs.d/<extension>.cfg
<docdir>/<extension>/server/rrddefinitions.d/<extension>.cfg   (if_link, systemd)
```

Nothing installs them into a Xymon config directory — copy them over by
hand (see the top-level README, "Server-side setup: drop-in
directories"). The opkg package ships no docs at all; take the files
from the repository there.

`tests/run.sh` checks that `common/stage.sh` installs every one of
these files and that `freebsd/pkg-plist` lists exactly the staged set.

## Common files

- `common/stage.sh` — single source of truth for what the **client**
  packages install where; called by all four client builds with
  platform-specific paths.
- `common/stage-server.sh` — the same for the **server** package
  (currently only `deb-server`). Program, config and sudoers directories
  are arguments; installed files name them via `@BINDIR@`/`@ETCDIR@`.
  Pass `-` as `SUDOERSDIR` to install no sudo rule.
- `common/clientlaunch.d/*.cfg` — xymonlaunch task snippets shipped by
  all client packages (one per extension), installed into the client's
  `clientlaunch.d` drop-in directory.
