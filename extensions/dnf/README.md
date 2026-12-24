# dnf — package update status (Rocky Linux, RHEL, AlmaLinux)

Xymon client extension that reports whether a dnf-managed host has
package updates pending — the dnf counterpart of the `apt` check from
Debian's `hobbit-plugins`. It reads the system's package metadata cache
instead of refreshing it. Reports
one status column; its status ends with the values for the RRD graphs
in a hidden block (see [Graphing](#graphing-xymon-server-setup)).

- **Column:** `dnf` (override with `DNF_COLUMN`)
- **Platforms:** hosts with dnf 4. Developed against dnf 4.20 on
  Rocky Linux 10; CI runs it against the real dnf and repositories of
  Rocky Linux 8, 9 and 10. dnf5 (Fedora 41 and later) is
  detected and reports `clear`, as do hosts without dnf (Debian/Ubuntu,
  FreeBSD, OpenWrt).
- **Requires:** dnf and access to its system cache. Root has to keep the cache
  current, which `dnf-makecache.timer` does on a stock EL host.
- **Note:** the `clientlaunch.d` snippet ships **enabled in the rpm
  package** and disabled everywhere else, where there is no dnf.

## What it checks

| Check | Source | Default color |
|-------|--------|---------------|
| no enabled package repository | `dnf -C repolist --enabled` | `yellow` |
| repository metadata missing or older than `DNF_MAXAGE` hours | mtime of the cached primary metadata in `/var/cache/dnf/<repo>-<hash>/repodata/` | `yellow`; missing: results marked incomplete |
| security updates | `dnf -C updateinfo summary --updates --security`, `dnf -C updateinfo list --updates --security [--with-cve]` | critical, important: `red`; moderate, low, unknown: `yellow` |
| other updates | `dnf -C check-update`, minus the packages above | `yellow` |
| reboot pending | dnf's own `Security: kernel-core-… is the currently running version` lines | `yellow` |
| signed metadata this user cannot verify (`repo_gpgcheck=1`) | dnf wants to import a key | `yellow`; see [Signed metadata](#signed-metadata-repo_gpgcheck1) |
| a dnf command fails or times out, or its output cannot be read | exit code, package rows | `yellow`, "update status unknown" |
| dnf not installed, or dnf5 | — | `clear` |

Every color can be changed in [dnf.cfg](dnf.cfg); `green` keeps a
finding in the report without coloring the column, and
`DNF_REBOOT_COLOR="off"` removes the reboot check altogether.

A package excluded in `dnf.conf` (`excludepkgs`) is invisible here:
dnf then lists neither its update nor its security advisories
(observed with dnf 4.20), so nothing about it is pending. If DNF
returns a security advisory for a package that `check-update` did not
list, the advisory still appears, marked "not offered by
check-update". An update listed by `check-update` is a candidate;
DNF can still rule it out when resolving an upgrade transaction.

`check-update` ends with an "Obsoleting Packages" section: pairs of a
package that obsoletes an installed one and, indented below it, the
installed package. A package that replaces another one under a new
name counts as an update. Some packages obsolete older builds of their
own name (seen with the kmod packages of the CentOS Kmods SIG); dnf
then pairs installed builds with themselves and exits with 100,
although `dnf upgrade` has nothing to do. Each pair is therefore
checked on its own: it is no update if the obsoleting package is
already installed (repository `@…`) or identical to the package below
it (same `name.arch` and `[epoch:]version-release`). Wrapped rows are
reassembled before comparison. A package counts once as soon as one of
its pairs is an update. If all pairs are skipped and no other updates
are found, the column reports "packages up to date".

### Why `-C` on every call

dnf keeps one metadata cache **per user**. Called without `-C` by the
xymon user, it downloads its own copy of all repository metadata into
`/var/tmp/dnf-<user>-*` — on every host, and again whenever it expires
(95 MB on the host this was developed on). With `-C`/`--cacheonly` an
unprivileged user reads the system cache in `/var/cache/dnf` instead
(dnf(8): "This switch allows a regular user read-only access to the
system cache"). So this extension is only as current as that cache —
which is exactly what the metadata age check watches.

If you ran `dnf` as the xymon user before, the private cache it left
behind is not used any more and can go:

```sh
rm -rf /var/tmp/dnf-xymon-*
```

(dnf recreates a small directory of that name for its log files.)

### Signed metadata (`repo_gpgcheck=1`)

For a repository with `repo_gpgcheck=1` dnf checks the signature of the
cached metadata on every load, also with `-C`. The key ring for that is
separate from the RPM one and belongs to the cache directory of the
repository. If the Xymon user has no access to it, dnf **downloads the
key** from the `gpgkey` URL and asks whether to import it. The result is
`Cache-only enabled but no cache for 'TurboVNC'`, although root's cache is
fine - or a call that hangs until `DNF_TIMEOUT` when the key server does
not answer.

Every query runs with `--assumeno` and closed stdin, so the question never
blocks the test. The repository is named, the column is at least yellow,
and the check goes on without it, so that pending updates of the other
repositories are still reported. Partial update counts are not sent to the
graphs. There are two ways to get the updates of such a repository:

- let the Xymon user read the key ring,
  `/var/cache/dnf/<repo>-<hash>/pubring`, or
- list the repository in `dnf.cfg`:

  ```sh
  DNF_NO_REPO_GPGCHECK="TurboVNC VirtualGL"
  ```

  The test then adds one option per repository to its queries,

  ```
  dnf -C --assumeno --setopt=TurboVNC.repo_gpgcheck=0 --setopt=VirtualGL.repo_gpgcheck=0 ... -q check-update
  ```

  and neither the download nor the question happens.

The setting is empty by default, and no other signature check is changed.
It only affects the read-only queries of this test: root's dnf still
checks the signature when it downloads the metadata, and `gpgcheck` (the
package signatures) is not touched. What it gives up is that a change of
root's cache after that check would show up here. Patterns (`Turbo*`) are
matched by dnf; ids a host does not have are ignored, so one `dnf.cfg` can
serve all hosts.

### Repositories dnf cannot load

With `skip_if_unavailable=1` dnf leaves out a repository it cannot load
and exits successfully, without a message. The queries therefore run with
`--setopt=*.skip_if_unavailable=0`, so that every failure is reported. A
repository that fails, for whatever reason, is named and then left out of
all queries with `--disablerepo`, like one whose cache is missing from the
start. Only if no repository is left, or the error is not about one, does
the test report "update status unknown".

(Reproduced with dnf 4.14 and signed repositories whose key rings only root
could read; `Repo::Impl::importRepoKeys()` in libdnf.)

### Refresh during the check

When root's dnf refreshes a repository, libdnf deletes the old metadata
and then moves the new files into place (`Repo::Impl::fetch()`). A query
in between fails with `no cache for 'appstream'`. If the cache was there
at the start of the run, the query is therefore repeated once after
`DNF_RETRY_DELAY` seconds.

### The metadata age

libdnf takes the age of a repository from the mtime of its cached
primary metadata and touches that file on every successful refresh —
also when the metadata did not change upstream. The extension reads
the same mtime, per repository (other files in the cache do not count:
the file lists, for one, are downloaded on demand). dnf's own "Last
metadata expiration check" line only reports the *freshest*
repository, so one repository that stopped refreshing would hide
behind the others.

`DNF_MAXAGE` (default 72 hours) has to stay above the largest
`metadata_expire` of your repositories, or a repository is reported
shortly before dnf refreshes it. dnf's default is 48 hours;
`dnf repolist -v` shows the value per repository:

```sh
LC_ALL=C dnf -C repolist -v --enabled | grep -E '^Repo-(id|expire)'
```

A repository without cached primary metadata is reported by name.
If DNF skips it, the column marks the results as incomplete and still
shows any updates it found. The update counts are left out of the
graph values for that run (the repository values are not). If
DNF refuses to work at all (`Cache-only enabled but no cache for '…'`),
the column says "update status unknown". Run `dnf makecache` as root
to rebuild missing metadata.

### How soon a new advisory shows up

The extension sees what root's cache holds, so a new advisory appears
in the column only after dnf has refreshed that repository. On EL the
refresh is `dnf makecache --timer`, started by `dnf-makecache.timer`
(dnf 4.20.0: `OnBootSec=10min`, `OnUnitInactiveSec=1h`,
`RandomizedDelaySec=60m`). That command does real work at most every
`metadata_timer_sync` (dnf.conf, default 3 hours; otherwise "Metadata
cache refreshed recently") and then refreshes every repository whose
metadata has expired **or expires within that period**
(`update_cache()` in `dnf/base.py`). Roughly:

```
delay  <=  mirror sync  +  metadata_expire of the repository
           +  timer slack (up to ~2 h: 1 h inactive + 60 min random)
           +  the poll interval of this test (4 min)
```

Often it is less, because a repository is refreshed up to
`metadata_timer_sync` before it expires. Measured on Rocky Linux 10.3
(`dnf config-manager --dump`, `systemctl cat dnf-makecache.timer`):
`baseos` and `appstream` with `metadata_expire = 21600` (6 h), `epel`
with `86400` (24 h) - so up to about 7-8 hours for a Rocky advisory and
about 25-26 hours for an EPEL one.

To see security advisories sooner, lower `metadata_expire` for the
repositories that carry them (`dnf config-manager --save
--setopt=baseos.metadata_expire=7200`, in seconds, or the line in the
`.repo` file), and with it `metadata_timer_sync` in
`/etc/dnf/dnf.conf`: as long as that stays at 3 hours, the timer
refreshes no more often than that. The price is
network traffic: every refresh asks the mirror for the repository's
`repomd.xml`, and downloads the metadata again whenever it changed.
Keep `DNF_MAXAGE` above the largest `metadata_expire` either way.

## The status message

The message starts with an overview, so that a Xymon alert mail shows
the findings in its first lines; the package lists follow:

```
dnf: 12 security update(s) (1 critical, 11 important notice(s)), 8 other update(s), reboot pending

Rocky Linux 10.2 (Red Quartz)

Security updates pending: 12 package(s), 19 notice(s), 24 CVE(s)
&red     1 critical security notice(s) - 1 package(s)
&red    11 important security notice(s) - 6 package(s)
&yellow     6 moderate security notice(s) - 5 package(s)
&yellow     1 low security notice(s) - 0 package(s)
&yellow Other updates pending: 8 package(s)
&yellow Reboot pending: the running kernel is older than an installed kernel security update
&green Repository metadata current: 7 enabled, 0.3 to 5.9 hour(s) old (limit: 72)

Security updates (12 package(s), most severe first) - install with "dnf upgrade --security":
&red Critical  ca-certificates.noarch 2026.2.92_v9.0.319-100.3.el10_2 (baseos) - 1 notice(s), 1 CVE(s): RLSA-2026:88455
&red Important buildah.x86_64 2:1.43.1-7.el10_2 (appstream) - 3 notice(s), 4 CVE(s): RLSA-2026:63332 RLSA-2026:64777 RLSA-2026:88262
...
```

- **Notices** are security advisories (RLSA-…), counted per severity
  as `dnf updateinfo summary` counts them. **Packages** are counted
  under the worst severity among their advisories — hence "1 low
  notice, 0 packages" above: the package that notice belongs to also
  has an important one.
- A package that is several updates behind appears once, with all
  advisories in between and the number of distinct CVEs they fix.
  `DNF_SHOW_CVES="yes"` lists the CVE ids below each package.
- The whole status travels as one command line argument (128 KiB at
  most on Linux), so a report longer than 100000 bytes is cut at the
  end. The overview is at the top and always complete.

## Configuration

Every setting is an environment variable with a built-in default and
can also be set in `$XYMONHOME/etc/my-xymon-extensions/dnf.cfg`
(sourced POSIX shell; a value set there wins over the environment).
See the shipped [dnf.cfg](dnf.cfg).

| Setting | Default | Meaning |
|---------|---------|---------|
| `DNF_COLUMN` | `dnf` | Xymon column name |
| `DNF_BIN` | (auto) | dnf binary; missing → `clear` |
| `DNF_CACHEDIR` | `/var/cache/dnf` | dnf's system cache |
| `DNF_MAXAGE` | `72` | hours before cached metadata counts as stale; `0` = no age check |
| `DNF_TIMEOUT` | `120` | seconds per dnf call (needs `timeout(1)`); `0` = off |
| `DNF_NO_REPO_GPGCHECK` | (empty) | repositories read with `repo_gpgcheck=0`, see [Signed metadata](#signed-metadata-repo_gpgcheck1) |
| `DNF_RETRY_DELAY` | `5` | seconds before retrying once if a cache disappeared during the query; `0` = off |
| `DNF_LIFETIME` | `30` | status validity in minutes (see below) |
| `DNF_UPDATES_COLOR` | `yellow` | updates without a security advisory |
| `DNF_SEC_CRITICAL_COLOR` | `red` | critical security advisories |
| `DNF_SEC_IMPORTANT_COLOR` | `red` | important security advisories |
| `DNF_SEC_MODERATE_COLOR` | `yellow` | moderate security advisories |
| `DNF_SEC_LOW_COLOR` | `yellow` | low security advisories |
| `DNF_SEC_UNKNOWN_COLOR` | `yellow` | security advisories without a severity (EPEL) |
| `DNF_REBOOT_COLOR` | `yellow` | running kernel older than an installed security update; `off` = no check |
| `DNF_SHOW_CVES` | `no` | `yes`: list every CVE id below its package |
| `DNF_REUSE` | `60` | minutes dnf's answers may be reused while nothing changed (see below); `0` = ask dnf every run |
| `DNF_REUSE_WATCH` | `/etc/dnf /etc/yum.repos.d /etc/distro.repos.d /var/lib/rpm /usr/lib/sysimage/rpm` | a change below these paths means "ask dnf again" |
| `DNF_INSTALL_AGE` | `yes` | graph the days since the last package installation (one `rpm -qa` per run that asks dnf); `no` = skip |
| `DNF_RPM_BIN` | (auto) | rpm binary for that query; missing → the value is left out |

## Poll interval and cost

The task runs every 4 minutes by default.
That is what the graphs need: Xymon's RRD files take a value as
unknown when it comes more than 10 minutes after the previous one, so
a longer interval leaves gaps.

A run that asks dnf starts it three times while nothing is pending
(`--version`, `repolist`, `check-update`) and six times while updates
are pending (the three `updateinfo` queries on top); `check-update`
and `updateinfo` load the cached metadata of all enabled repositories.
On a Rocky Linux 10.3 host with 9 repositories including EPEL that
took about 8 s wall clock and 7.6 s CPU (`xymonext`).

Their answers only change when root refreshes the cache, a package is
installed or removed, the dnf configuration changes or the host
reboots. So a run reuses the answers of `check-update` and
`updateinfo` from an earlier run - at most `DNF_REUSE` minutes old
(60) - while all of this holds:

- same dnf version, same `DNF_NO_REPO_GPGCHECK`, same enabled
  repositories, same mtime of each repository's primary metadata and
  unchanged `repomd.xml` and detached signature
  (a refresh touches the primary metadata, see "The
  metadata age"), same dnf binary and cache directory;
- same boot id (`/proc/sys/kernel/random/boot_id`), so dnf's
  running-kernel check is redone after a reboot;
- nothing below `DNF_REUSE_WATCH` - the dnf configuration, the repo
  files and the rpm database - is newer than the start of the saved query; a new
  or deleted file changes its directory's mtime. SQLite shared-memory files
  (`*-shm`) are ignored because RPM queries can touch them; the database
  and its `-wal` file are still watched.

On the Rocky Linux 10.3 host above, a run that reuses the answers
took 1.1 s CPU instead of 7.2 s (`xymonext`); `dnf makecache` and a
package reinstall made the next run ask dnf again, as they should.

Only the answers are reused: `--version` and `repolist` still run, and
the report - colors, metadata age, overview, graph values - is built
anew every time. The newest installation time from the rpm database
is saved with the answers: it can only change with that database,
which `DNF_REUSE_WATCH` covers, so `rpm -qa` runs only when dnf is
asked. Changes since the beginning of either query invalidate the
cache, except timestamps on SQLite shared-memory files (`*-shm`).
A reused run says so at the end of the status. The answers are kept in `$XYMONTMP/dnf-reuse.<column>` only when the
directory belongs to the running user and is not group- or world-writable.
A manual run in shared `/tmp` always queries dnf. Only a successful
query replaces the saved answers, by atomic rename. Set
`DNF_REUSE=0` to ask dnf on every run.

If even that is too much for a compute node, raise `INTERVAL` in
`clientlaunch.d/dnf.cfg` **and** `DNF_LIFETIME` to more than the new
interval — the column works as before, only the graphs get gaps. The
`xymonext` column shows what the test actually costs on a host.

## Graphing (Xymon server setup)

The status ends with the values for the graphs, as `name : value`
lines inside an HTML comment: invisible on the status page (the page
source shows them), but read by the Xymon server's NCV parser, which
`<!-- ncv_end -->` then stops. The text above them sits between
`<!-- ncv_skipstart -->` and `<!-- ncv_skipend -->`, so none of it
can end up in an RRD. On the host of the example above:

```
<!--
updates : 20
security : 12
other : 8
critical : 1
important : 11
moderate : 6
low : 1
unknown : 0
cves : 24
pkgcritical : 1
pkgimportant : 6
pkgmoderate : 5
pkglow : 0
pkgunknown : 0
reboot : 1
repos : 7
repoproblems : 0
agemin : 0.3
agemax : 5.9
maxage : 72
installage : 3.00
reused : 0
runtime : 8
-->
<!-- ncv_end -->
```

| Name | Meaning |
|------|---------|
| `updates`, `security`, `other` | packages with a pending update: all, with a security advisory, without one |
| `critical` … `unknown` | pending security advisories ("notices") per severity |
| `pkgcritical` … `pkgunknown` | packages with a security update, by the worst severity of their advisories |
| `cves` | distinct CVEs the pending updates fix |
| `reboot` | 1 while the running kernel is older than an installed kernel security update (left out with `DNF_REBOOT_COLOR=off`) |
| `repos`, `repoproblems` | enabled repositories; those with missing or stale metadata |
| `agemin`, `agemax`, `maxage` | hours since the freshest and the oldest repository refresh, and `DNF_MAXAGE` (0 = no limit) |
| `installage` | days since the last package installation (`rpm -qa`, signing keys excluded) |
| `reused`, `runtime` | 1 if dnf's answers were reused; seconds the run took |

A value that is not known is left out rather than reported as zero.
NCV does not write an explicit unknown sample; RRDtool can bridge
an omitted poll when the next valid update arrives within the
600-second heartbeat. The update counts need a complete update
status: they are missing while a dnf command fails or an enabled
repository has no cached primary metadata (a reboot dnf did report is
still sent). The repository values, the installation age and the run
time are sent whenever they are known. A `clear` status (no dnf, or
dnf5) carries no values.

`SPLITNCV_dnf` on the server writes each value into its own file
`dnf,<name>.rrd`. The needed configuration is shipped as ready-made
drop-in files in [`server/`](server/) — copy
`server/xymonserver.d/dnf.cfg` into the server's `xymonserver.d/` and
`server/graphs.d/dnf.cfg` into its `graphs.d/`, then restart Xymon. On
a Debian/Ubuntu Xymon server the `my-xymon-extensions-server` package
installs both. See [server/README.md](server/README.md) for the
graphs, and for the change from the single `dnf.rrd` of versions up
to 0.39.

## Not covered

- **dnf5** and **yum 3** (EL7) — other commands and output formats.
- Packages that were not installed from a repository, and broken or
  half-installed packages (the `apt` check lists both).
- Services that still run old code after an update
  (`dnf needs-restarting`); only the kernel is covered, through dnf's
  own check.

## Dry run

Without the Xymon environment the script prints its messages instead
of sending them:

```sh
sh "$XYMONCLIENTHOME/ext/dnf.sh"
```

To run it exactly as the xymon user sees it, with nothing but the
variables xymonlaunch would set (`XYMON`/`XYMSRV` unset: nothing is
sent):

```sh
sudo -u xymon env -i PATH=/usr/bin:/usr/sbin XYMONHOME=<client> \
    XYMONTMP=<client>/tmp MACHINE=<host> sh <client>/ext/dnf.sh
```

## Verifying on a real host

A pending security update can be produced on purpose, without touching
anything the host depends on:

1. Pick a **leaf package** (nothing else requires it) that has a
   security advisory in the current repositories:
   `dnf repoquery --installed --whatrequires <pkg>` prints nothing, and
   `dnf -q updateinfo list --security --all <pkg>` lists an advisory.
2. Fetch an older, **signed** build of it from the distribution's
   archive (Rocky Linux: the vault of an earlier minor release), and
   check the signature: `rpm -K <pkg>.rpm` must report
   `digests signatures OK`.
3. Downgrade: `dnf downgrade ./<pkg>.rpm`.
4. Run the test (see [Dry run](#dry-run)) and compare its counts with
   `dnf -C -q updateinfo list --updates --security --with-cve`: the
   package, its severity, the advisory and the number of distinct CVEs
   must agree.
5. Put the package back: `dnf upgrade <pkg>`.

Verified this way on Rocky Linux 10.3: `wget-1.24.5-5.el10` from the
Rocky Linux 10.1 vault was reported as one moderate security update
(RLSA-2026:62142, 2 CVEs), with the same counts as `dnf updateinfo`.

Stale and missing metadata need no change to the real cache: point
`DNF_CACHEDIR` at a stand-in that has the same directory names, with
aged primary metadata, and leave one repository out:

```sh
mkdir /tmp/dnfcache
for d in /var/cache/dnf/*-*/repodata; do
    r=${d%/repodata}; mkdir -p "/tmp/dnfcache/${r##*/}/repodata"
    touch -d '4 days ago' "/tmp/dnfcache/${r##*/}/repodata/primary.xml.zck"
done
rm -r /tmp/dnfcache/<repo id>-*     # one repository without metadata
DNF_CACHEDIR=/tmp/dnfcache sh <client>/ext/dnf.sh
```

The column turns yellow, names every repository as too old and the
missing one as without metadata, marks the result "partial results"
and leaves the update counts out of the graph values. dnf itself still reads the real cache, so
the update lists stay as they are.
