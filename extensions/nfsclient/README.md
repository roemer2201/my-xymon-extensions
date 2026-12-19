# nfsclient — NFS client statistics per mount and operation (Linux)

Xymon client extension that shows the NFS mounts of a host as the
**client** sees them: for every mount and every NFS operation the mount
has used, how often it is called and how long a call takes, split into
the round trip to the server and the time the request waited in the
client's own queue; errors, retransmissions and timeouts; READ and
WRITE throughput and size per call; what the applications read and
wrote against what went over the wire; and per RPC transport the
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
| `age:` | seconds since the mount; used to detect a changed mount start time |
| `bytes:` | bytes read/written by applications (normal + O_DIRECT) and from/to the server |
| `xprt:` | per transport (one line per nconnect connection): sends, reconnects, unmatched replies, requests in flight, backlog, replies pending |
| one line per operation | calls, transmissions, major timeouts, bytes sent/received, and the summed queue, round trip and total time in ms, plus (kernel 5.x, backported to Rocky 8) calls with an error status |

All of these are counters since the mount. The extension keeps the
previous snapshot in a private state directory
(`$XYMONTMP/nfsclient-<host>`) and reports the differences over the
actual interval: calls per second, and the time per call as the summed
time divided by the number of calls. Changing the export at a mount
point, a remount detected from its age, a missing or changed boot ID,
an interval outside 1–600 seconds or a counter that went down makes
the affected rates unknown. A mount total is unknown when it is
missing a contributing counter; unrelated metrics can still be valid.

**No sampler is needed** (unlike nfsserver on old kernels): the
operation, event and transport counters are `unsigned long`, the byte
counters `unsigned long long` and the times `ktime_t` (kernel sources
v4.18 and v6.12) — 64 bit on 64-bit kernels. The collector subtracts
the decimal counters before rounding the rates. On 32-bit kernels a
wrap that does not make the next sampled value smaller cannot be
detected.

**Transport statistics come from the mount's RPC client.** Mounts
can share transport counters, but a matching server name, version and
protocol do not establish that they share the same sockets. Since
`mountstats` exposes no stable socket IDs, the collector collapses
matching transport observations for the same endpoint in one poll.
Different observations stay separate; even shared counters can differ
if traffic changes them between reads. For matching observations
the first mount path in encoded filename order names the series.
Each mount keeps its own baseline. An unchanged, unique source port
identifies a row even if it moves. Rows with port zero are compared
in order: RDMA, and the nconnect transports of NFSv4 (every nconnect
row of both captured hosts shows port 0, because the kernel records
the source port only for transports that reuse it). Linux can rebind after a failed connect
without resetting the counters. A new port keeps the baseline only
when there is one remaining candidate and its connect count increased.
Remounts, changes in transport count, counter resets and ambiguous
matches leave affected transport totals unknown. Confirmed reconnects
can still be reported as a minimum if alerts are enabled. The first
connect does not count as a reconnect. The connection count is the
number of transport entries, and slots is the sum of their recorded
peaks; neither measures active requests.

**Errors are not always problems.** The per-operation error count is
every call that ended with an error status — a LOOKUP of a file that
does not exist counts (36 % of the LOOKUPs on a captured `/home`). The
errors are graphed, they never color the column.

## The status

The first line adds up READ and WRITE over the mounts:
`3 NFS mount(s): READ 7.95 MiB/s, WRITE 1.96 MiB/s`. A mount without
both rates in this interval (just mounted, for instance by autofs, or a
counter reset) is left out, and the line says so:
`(2 of 3 mounts with rates)`. If an earlier sample exists but no
mount has both rates, the summary reports them as unknown in this
interval. Below it, every mount:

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
| reconnects of a server connection | green (graphed only) | `NFSCLIENT_RECONNECT_COLOR` |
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
| `NFSCLIENT_RECONNECT_COLOR` | `green` | color for reconnects |
| `NFSCLIENT_READ_WARN_MS`, `NFSCLIENT_READ_CRIT_MS` | `0` | READ time per call limits (ms) |
| `NFSCLIENT_WRITE_WARN_MS`, `NFSCLIENT_WRITE_CRIT_MS` | `0` | WRITE time per call limits (ms) |

**Reconnects are graphed, not alerted, by default.** The kernel can
close idle TCP connections after 5 minutes and reopen them on the
next call (`XS_IDLE_DISC_TO` in `net/sunrpc/xprtsock.c`). NFSv3
mounts with pauses and lightly used nconnect transports reconnect
regularly: on the captured Rocky 8 host each of the four nconnect
transports of `/scratchtemp` had connected 41 to 59 times in 9 days,
the single transports of `/home` and `/cluster` 4 times each.
Retransmissions and major timeouts still alert independently. Set
`NFSCLIENT_RECONNECT_COLOR="yellow"` where the mounts are never idle
for 5 minutes.

A WRITE time limit has to allow for the client's queue: on the captured
hosts WRITE calls took 37–47 ms on average, almost all of it waiting in
the client, while the round trip stayed at 1–1.5 ms.

## Graphs

The values go to the Xymon server as native trends messages:
`nfsclient,<mount>,<OP>.rrd` for every operation a mount has used since
it was mounted (an operation never used creates no file),
`nfscmount,<mount>.rrd` with the mount's totals and
`nfscconn,<mount>,v<version>,<transport>.rrd` per distinct RPC transport observation.
`<mount>` is the mount point with `/` as `+`. The server configuration
is shipped as ready-made drop-in files in [`server/`](server/).
READ/WRITE throughput and size use RPC bytes received for READ and
sent for WRITE, including protocol overhead. See
[server/README.md](server/README.md).

## Dry run

Without the Xymon environment the script prints its messages instead
of sending them (the second run has the rates):

```sh
sh "$XYMONCLIENTHOME/ext/nfsclient.sh"
```
