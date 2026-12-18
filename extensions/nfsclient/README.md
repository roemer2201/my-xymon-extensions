# nfsclient — NFS client statistics per mount and operation (Linux)

Xymon client extension that shows the NFS mounts of a host as the
**client** sees them: for every mount and every NFS operation the mount
has used, how often it is called and how long a call takes, split into
the round trip to the server and the time the request waited in the
client's own queue; errors, retransmissions and timeouts; READ and
WRITE throughput and size per call; what the applications read and
wrote against what went over the wire; and per server connection the
RPC sends, requests in flight, backlog and reconnects. The nfsserver
extension is the server side of the same picture.

- **Column:** `nfsclient`
- **Platforms:** Linux (any kernel with `/proc/self/mountstats`,
  statvers 1.1). Captured from Rocky Linux 8.10 (kernel 4.18) and Rocky
  Linux 10.3 (kernel 6.12). Other platforms report `clear`.
- **Requires:** nothing beyond the kernel — no root rights, no sudo
  rule, no NFS tools. The test only reads `/proc/self/mountstats` and
  never touches a mount point, so a hanging server cannot block it.
- **Note:** the `clientlaunch.d` snippet ships **disabled**: every mount
  gets one RRD file per NFS operation it uses, so decide per host.

## What it reads

`/proc/self/mountstats` has one block per NFS mount (`fs/nfs/super.c`,
`net/sunrpc/stats.c`, `net/sunrpc/xprtsock.c`):

| Line | Used for |
|------|----------|
| `device <server>:<export> mounted on <path> with fstype nfs4` | the mount |
| `opts:` | NFS version, transport, nconnect |
| `age:` | seconds since the mount (a younger mount than last time is a remount) |
| `bytes:` | bytes read/written by applications (normal + O_DIRECT) and from/to the server |
| `xprt:` | per transport (one line per nconnect connection): sends, reconnects, unmatched replies, requests in flight, backlog, replies pending |
| one line per operation | calls, transmissions, major timeouts, bytes sent/received, and the summed queue, round trip and total time in ms, plus (kernel 5.x, backported to Rocky 8) calls with an error status |

All of these are counters since the mount. The extension keeps the
previous snapshot in a private state directory
(`$XYMONTMP/nfsclient-<host>`) and reports the differences over the
actual interval: calls per second, and the time per call as the summed
time divided by the number of calls. A remount, a reboot, an interval
over 600 s or a counter that went down gives an unknown value for that
interval, never a wrong one.

**No sampler is needed** (unlike nfsserver on old kernels): the
operation, event and transport counters are `unsigned long`, the byte
counters `unsigned long long` and the times `ktime_t` (kernel sources
v4.18 and v6.12) — 64 bit on 64-bit kernels. On a captured Rocky 8 host
one events counter already stood at 6,983,784,638, above 2^32. On a
32-bit kernel the operation counters could wrap; that interval then
shows an unknown value.

**Connections are counted once.** Mounts of the same server, NFS
version and transport share one RPC client, and every mount's block
repeats its transport lines (a Rocky 10 host with `/home` and
`/software` from one filer showed identical `xprt:` lines). The
extension groups mounts by server name, version and transport and takes
the transport counters from the first mount of a group. Two names for
the same server (an address and a host name) make two groups.

**Errors are not always problems.** The per-operation error count is
every call that ended with an error status — a LOOKUP of a file that
does not exist counts (36 % of the LOOKUPs on a captured `/home`). The
errors are graphed, they never color the column.

## The status

```
/home from nfs1:/home (NFSv4.0, tcp), mounted 9 days ago
    operations in the last 240 s (busiest first):
    GETATTR                  14441 calls     60.17/s  rtt    0.11 ms  exe    0.14 ms  queue    0.01 ms
    READ                      8478 calls     35.33/s  rtt    0.58 ms  exe    0.62 ms  queue    0.03 ms  153.8 KiB/op  5.31 MiB/s
    WRITE                     6659 calls     27.75/s  rtt    1.18 ms  exe   47.00 ms  queue   45.81 ms  61.8 KiB/op  1.68 MiB/s
    ...
Connection nfs1 NFSv4.0 tcp (/home): 1 connection(s), 203.40 sends/s, 14.47 requests in flight, backlog 0.00
```

`rtt` is the round trip of one RPC (network and server), `exe` the
whole call from the first queueing to the reply, `queue` the time the
request waited in the client before it was sent. The figures above are
the same as `nfsiostat` reports for that mount.

| Finding | Color (default) | Setting |
|---------|-----------------|---------|
| a mount listed in `NFSCLIENT_REQUIRED` is missing | red | — |
| RPC retransmissions in the interval | yellow | `NFSCLIENT_RETRANS_COLOR` |
| major RPC timeouts in the interval | yellow | `NFSCLIENT_TIMEOUT_COLOR` |
| reconnects of a server connection | yellow | `NFSCLIENT_RECONNECT_COLOR` |
| READ/WRITE time per call at or above a limit | yellow / red | `NFSCLIENT_READ_WARN_MS` … `NFSCLIENT_WRITE_CRIT_MS` (0 = off) |
| no NFS mount (and none required) | clear | — |
| `/proc/self/mountstats` unreadable, invalid setting | yellow | — |

## Configuration

Every setting is an environment variable with a built-in default and
can also be set in `$XYMONHOME/etc/my-xymon-extensions/nfsclient.cfg`
(sourced POSIX shell; a value set there wins over the environment). See
the shipped [nfsclient.cfg](nfsclient.cfg).

| Setting | Default | Meaning |
|---------|---------|---------|
| `NFSCLIENT_MOUNTS` | (all) | globs on the mount point: which mounts to report |
| `NFSCLIENT_EXCLUDE` | (none) | globs on the mount point to leave out |
| `NFSCLIENT_REQUIRED` | (none) | mount points that must be mounted (red if not) |
| `NFSCLIENT_RETRANS_COLOR` | `yellow` | color for retransmissions |
| `NFSCLIENT_TIMEOUT_COLOR` | `yellow` | color for major timeouts |
| `NFSCLIENT_RECONNECT_COLOR` | `yellow` | color for reconnects |
| `NFSCLIENT_READ_WARN_MS`, `NFSCLIENT_READ_CRIT_MS` | `0` | READ time per call limits (ms) |
| `NFSCLIENT_WRITE_WARN_MS`, `NFSCLIENT_WRITE_CRIT_MS` | `0` | WRITE time per call limits (ms) |

A WRITE time limit has to allow for the client's queue: on the captured
hosts WRITE calls took 37–47 ms on average, almost all of it waiting in
the client, while the round trip stayed at 1–1.5 ms.

## Graphs

The values go to the Xymon server as native trends messages:
`nfsclient,<mount>,<OP>.rrd` for every operation a mount has used since
it was mounted (an operation never used creates no file),
`nfscmount,<mount>.rrd` with the mount's totals and
`nfscconn,<server>,v<version>,<transport>.rrd` per server connection.
`<mount>` is the mount point with `/` as `+`. The server configuration
is shipped as ready-made drop-in files in [`server/`](server/), see
[server/README.md](server/README.md).

## Dry run

Without the Xymon environment the script prints its messages instead
of sending them (the second run has the rates):

```sh
sh "$XYMONCLIENTHOME/ext/nfsclient.sh"
```
