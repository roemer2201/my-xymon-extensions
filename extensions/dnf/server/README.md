# dnf — Xymon **server** configuration

The extension's status ends with the values for the graphs, as
`name : value` lines inside an HTML comment (see
[Graphing](../README.md#graphing-xymon-server-setup) in the client
README for the list):

```
<!--
updates : 20
security : 12
...
runtime : 8
-->
<!-- ncv_end -->
```

The Xymon server's NCV parser reads them from the status message;
`SPLITNCV_dnf` makes it write one RRD file per value and host,
`dnf,<name>.rrd`, with a single dataset named `lambda`. A value the
client does not know is simply missing from the message, and a value
added in a later version gets its own new file. This is a one-time
setup on the Xymon server host.

Both steps are **drop-in files**: nothing in a stock Xymon config file
has to be edited. See
[Server-side setup: drop-in directories](../../../README.md#server-side-setup-drop-in-directories)
in the top-level README for how those directories are wired up on your
platform (Debian/Ubuntu ship them ready to use, and the
`my-xymon-extensions-server` package installs both files there).

## 1. xymonserver.d/dnf.cfg

Copy the snippet shipped next to this README into the server's
drop-in directory:

```sh
cp xymonserver.d/dnf.cfg /etc/xymon/xymonserver.d/
```

```
TEST2RRD+=",dnf=ncv"
SPLITNCV_dnf="*:GAUGE"
GRAPHS+=",dnf::99,dnfupd,dnfsec,dnfcve,dnfrepo,dnfreboot,dnfage,dnfrun"
GRAPHS_dnf="dnfupd,dnfsec,dnfcve,dnfrepo,dnfreboot,dnfage,dnfrun"
```

## 2. graphs.d/dnf.cfg

Copy the graph definitions shipped next to this README:

```sh
cp graphs.d/dnf.cfg /etc/xymon/graphs.d/
```

On the `dnf` **status page**:

| Graph | Shows | Files |
|-------|-------|-------|
| `dnfupd` | pending packages, stacked by the worst severity of their security advisories, plus the other updates; the legend adds up all of them | `dnf,pkg*.rrd`, `dnf,other.rrd` |
| `dnfsec` | pending security advisories, stacked by severity | `dnf,critical.rrd` … `dnf,unknown.rrd` |
| `dnfcve` | distinct CVEs the pending updates fix | `dnf,cves.rrd` |
| `dnfrepo` | hours since the oldest and the freshest repository refresh, the `DNF_MAXAGE` limit as a dashed line (not drawn with the age check off); the legend has the enabled repositories and those with missing or stale metadata | `dnf,agemax.rrd`, `dnf,agemin.rrd`, `dnf,maxage.rrd`, `dnf,repos.rrd`, `dnf,repoproblems.rrd` |
| `dnfreboot` | reboot pending (1 = yes), and the share of time it was | `dnf,reboot.rrd` |
| `dnfage` | days since the last package installation | `dnf,installage.rrd` |
| `dnfrun` | seconds the check took, and the share of runs that reused dnf's answers | `dnf,runtime.rrd`, `dnf,reused.rrd` |

On the host's **trends page**: `dnf`, the pending updates (all, and
those with a security advisory). The trends page takes the graph
whose name starts the RRD file name (`lib/xymonrrd.c`,
`find_xymon_graph()`), so `dnf` is the one entry for all `dnf,*.rrd`
files; `::99` keeps it in one picture, and its `FNPATTERN` picks the
two files it draws.

The status page graphs use fixed file names. Where a file does not
exist yet, the picture stays empty: on a host whose update status has
never been complete (the counts are only sent then), and for values a
client older than 0.40.0 does not send. Such a client still feeds
`dnfsec`, `dnfcve` and the trends page graph: it sends eight of the
names in a separate `data` message, which the same NCV settings turn
into the same files.

## 3. Restart / verify

Restart the Xymon server (a restart, not a reload — on Debian/Ubuntu
the list of included drop-in files is regenerated at start). After the
next report, check that the RRD files appear:

```
ls $XYMONVAR/rrd/<host>/dnf,*
```

The graphs need a value at least every 10 minutes (Xymon's RRD
heartbeat is 600 seconds); the client task therefore runs every 5
minutes by default.

## Upgrading from 0.39 or older

Up to 0.39 the client sent eight values in a separate `data` message,
and plain NCV (`NCV_dnf`) wrote all of them into one `dnf.rrd` per
host. That layout could not take more values: xymond_rrd remembers the
dataset names of the first message per file for as long as it runs
(`xymond/do_rrd.c`), and an RRD file only accepts the datasets it was
created with.

- Install the new server drop-ins **before** the new clients, and
  restart the server. Clients that are still old keep working: their
  `data` message ends up in the new `dnf,<name>.rrd` files.
- A new client against the old server configuration fails to update
  an existing `dnf.rrd` (its message names datasets that file does
  not have), so its graphs stop until the server is updated.
- `dnf.rrd` is no longer written, and its history is not carried over
  into the new files. Delete it once you no longer need it:
  `rm $XYMONVAR/rrd/*/dnf.rrd`.

## Alerting

The column is red while a critical or important security update is
pending and yellow for everything else it reports (other updates,
stale repository metadata, a pending reboot — all configurable on the
client), so a normal `alerts.cfg` rule is enough, e.g.:

```
HOST=* TEST=dnf
    MAIL admin@example.com COLOR=red REPEAT=24h
```

The status text starts with an overview of all findings, so the first
lines of the alert mail already name them. The hidden block with the
values is at the very end of the message.
