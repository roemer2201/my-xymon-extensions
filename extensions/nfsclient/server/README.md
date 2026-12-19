# nfsclient — Xymon **server** configuration

The client sends its values as native trends messages (one RRD file
per name, explicit unknowns), so the server needs no NCV rule, only the
graph definitions:

| File | One per | Data sources |
|------|---------|--------------|
| `nfsclient,<mount>,<OP>.rrd` | mount and NFS operation used since the mount | `ops` (calls/s), `rtt`, `exe`, `queue` (ms per call), `errors`, `retrans`, `timeouts` (per second), `sent`, `recv` (KiB/s); READ and WRITE also carry `io` (KiB/s in the data-bearing RPC direction) |
| `nfscmount,<mount>.rrd` | mount | `ops`, `errors`, `retrans`, `timeouts` (per second), `appread`, `appwrite`, `srvread`, `srvwrite` (MiB/s) |
| `nfscconn,<mount>,v<version>,<transport>.rrd` | RPC transport set observed through a mount | `conns`, `slots`, `sends` (/s), `reconnects`, `badxids` (per second), `inflight`, `backlog`, `pending` (requests per send) |

`<mount>` is the mount point with `/` as `+` (`/home` → `+home`).

An `nfscconn` file is named after a mount, not after the server:
mounts that show the same transport counters in one poll give one
series, named after the first of them in encoded order. The server's
name is in the status text ("Connection nfs1 NFSv4.2 tcp (/home,
/software)"). With automounted directories the name follows whichever
of those mounts exists, so such a series can move to another file.

Both steps are **drop-in files**: nothing in a stock Xymon config file
has to be edited. See
[Server-side setup: drop-in directories](../../../README.md#server-side-setup-drop-in-directories)
in the top-level README for how those directories are wired up on your
platform (Debian/Ubuntu ship them ready to use, and the
`my-xymon-extensions-server` package installs both files there).

## 1. xymonserver.d/nfsclient.cfg

```sh
cp xymonserver.d/nfsclient.cfg /etc/xymon/xymonserver.d/
```

It adds the column to `TEST2RRD` (without it svcstatus.cgi draws no
graph for the column, `lib/htmllog.c`), registers the graphs in
`GRAPHS` and lists the status page graphs in `GRAPHS_nfsclient`.

## 2. graphs.d/nfsclient.cfg

```sh
cp graphs.d/nfsclient.cfg /etc/xymon/graphs.d/
```

On the `nfsclient` **status page** (one line per mount, or per mount
and operation):

| Graph | Shows |
|-------|-------|
| `nfscthru` | READ/WRITE throughput, MiB/s |
| `nfsciops` | READ/WRITE calls per second |
| `nfscsize` | READ/WRITE size per call, KiB |
| `nfsclat` | READ/WRITE time per call, with round trip and queue time in the legend |
| `nfscmount` | all calls per second of a mount, calls with an error status in the legend |
| `nfscio` | MiB/s read by applications against MiB/s read from the server (page cache, readahead); writes in the legend |
| `nfscerr` | retransmissions and major timeouts per second |
| `nfscconn` | RPC sends per RPC transport (named after a mount, see above); connections, slots, reconnects in the shown window and unmatched replies in the legend |
| `nfscqueue` | requests in flight and backlog (no free slot) per RPC transport |
| `nfscgetattr` … `nfsclayoutreturn` | time per call of one metadata operation, with round trip, queue and calls per second in the legend: GETATTR, SETATTR, LOOKUP, ACCESS, READDIR, READDIRPLUS, READLINK, CREATE, MKDIR, SYMLINK, LINK, REMOVE, RMDIR, RENAME, OPEN, OPEN_NOATTR, CLOSE, COMMIT, LOCK, LOCKU, DELEGRETURN, STATFS, FSSTAT, LAYOUTRETURN |

On the host's **trends page**: `nfsclient` — every operation of every
mount, five per picture, calls per second with the times, throughput,
errors, retransmissions and timeouts in the legend — plus `nfscmount`
and `nfscconn`. The trends page takes the graph whose name starts the
RRD file name (`lib/xymonrrd.c`, `find_xymon_graph()`), which is why
those three are named like the files.

A graph whose files do not exist on a host shows nothing (showgraph
returns a blank placeholder): READDIRPLUS, MKDIR, RMDIR and FSSTAT are
NFSv3 operations, LAYOUTRETURN appears with pNFS only. Remove the
graphs you do not want from `GRAPHS_nfsclient`. For an operation that
has no status page graph, copy one `[nfsc<op>]` section, change its
name, title and the operation in `FNPATTERN`, and add the name to
`GRAPHS_nfsclient`.

## 3. Restart / verify

Restart the Xymon server (a restart, not a reload — on Debian/Ubuntu
the list of included drop-in files is regenerated at start). The RRD
files appear with the first report, values with the second (four
minutes later):

```
ls $XYMONVAR/rrd/<host>/nfsclient,* $XYMONVAR/rrd/<host>/nfsc*
```

## Volume

One file per mount and used operation: the captured Rocky 8 host with
three mounts had 102 operation files, the Rocky 10 host with two mounts
73. Large reports are split at RRD boundaries into messages of up to
128 KiB so they fit below the standard Xymon data-channel limit.
With many automounted directories, limit the mounts on the client
(`NFSCLIENT_MOUNTS`, `NFSCLIENT_EXCLUDE`).
