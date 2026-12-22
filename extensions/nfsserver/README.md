# Linux NFS server (nfsserver)

Enable the disabled clientlaunch.d/nfsserver.cfg task on Linux hosts that
must run kernel nfsd. For the standalone runner add nfsserver to TESTS.
The Xymon user needs read access to /proc/net/rpc/nfsd, the nfsd portlist,
the export configuration and /var/lib/nfs/etab. No sudo, exportfs lock,
exported data access or client-side mount is required. A Linux flock
command and a writable XYMONTMP are needed for serialized sampling.

The column is red for zero workers, absent kernel service interfaces, or
a missing required listener/export. It is yellow when required information
cannot be read or validated. Non-Linux hosts are clear. A valid idle server
stays green. Optional kernel statistics may be absent. An export registered
in etab describes the local server; measuring client latency needs a client.
Problems are listed first in the status, followed by the threads, the etab
exports and the listeners. Reading the portlist and filecache files takes
the kernel's nfsd mutex and can hang while nfsd is stuck; an overlapping invocation
reports yellow immediately. If the scheduler suppresses overlapping runs,
the previous status expires when no fresh report arrives.

## Configuration

Edit etc/my-xymon-extensions/nfsserver.cfg. Set REQUIRED_LISTENERS to
space-separated transport:port pairs (for example tcp:2049 rdma:20049).
By default the check compares paths in /etc/exports and non-hidden
/etc/exports.d/*.exports with etab. It compares paths only and displays the
registered client/options from etab. CHECK_CONFIGURED=no disables this
comparison. Add space-separated REQUIRED_EXPORTS to detect paths removed
from both the configuration and etab. Use exports-style octal escapes for
whitespace in these settings. The task ships with no site-specific paths.

## Trends

* Server-wide NFSv3/v4 data and metadata operation rates, RPC calls, bad RPCs
  and stale file handles. NFSv4 COMPOUND can contain several operations.
* Global payload read/write MiB/s. GLOBAL_BYTES=auto enables these on Linux
  5.12 and later (Rocky 9 and 10), where nfsd keeps its byte counters as
  64-bit per-CPU counters (fs/nfsd/stats.c). On older kernels the
  nfsserver-sampler task provides them; see "Byte sampler" below.
* Mean payload per READ and per WRITE operation in KiB (nfsiosize).
  The collector divides byte and operation deltas from the same pair of
  kernel snapshots. The operation count includes NFSv2 when present,
  because the global byte counters include it too. Zero operations or
  an invalid delta produce an unknown sample. In byte-sampler mode the
  sampler counts READ and WRITE (v2, v3 and v4) in the same snapshots as
  the bytes, and the size covers exactly the byte window; a state from
  a sampler before 0.39.2, without those counts, leaves it unknown.
* Reply-cache entries, occupancy and reported memory; file-cache inodes/LRU
  when available. Transport events/s and send queue starvation when an RDMA
  listener and readable transport statistics are present.
* Per-export MiB/s when export_stats actually supplies samples. Rates sum
  the individual client-domain deltas for paths registered in etab. An
  implicit NFSv4 pseudo-root is skipped. An explicitly exported / is
  included. If etab cannot be read or parsed, the status reports the
  problem and the collector uses the paths reported by export_stats. A
  change of membership/start time, counter reset, reboot, first
  observation or gap over ten minutes produces
  unknown. An empty statistics table is valid. An absent optional interface
  creates no RRD. Names in per-export graphs encode '/' as '+'.

## Rocky 8 (Linux 4.18)

The Rocky 8 kernel still has nfsd's old statistics code. Checked in the
Rocky 8.6, 8.8 and 8.10 kernel sources (ctrliq/kernel-src-tree, branches
rocky8_6, rocky8_8, rocky8_10):

* The "io" byte counters in /proc/net/rpc/nfsd are 32 bit (`unsigned int
  io_read, io_write` in fs/nfsd/stats.h) and wrap at 4 GiB. No counter
  records the wraps. At 17.07 MiB/s a four-minute interval transfers a full counter range.
  A decreasing counter produces an unknown sample; an increase after a
  full counter cycle can silently understate throughput.
* They are increased with a plain `+=` on a global variable
  (fs/nfsd/vfs.c), neither atomic nor locked, so nfsd threads running at
  the same time on different CPUs can lose increments.

Leave GLOBAL_BYTES at auto there: it uses the totals of the byte sampler
below when that task runs, and stays off otherwise. GLOBAL_BYTES=yes reads
the raw 32-bit counters every four minutes and gives no reliable
throughput. The operation and RPC counters are 32 bit too, but wrap only
after 2^32 operations.

The status page shows operation rates, throughput, I/O size, metadata,
RPC and error rates. On Rocky 8 the sampler fills the throughput and
I/O size graphs. The host's Trends page also shows the other optional
graphs for which RRDs exist. A Rocky 8.10
kernel lacks /proc/fs/nfsd/filecache and export_stats (fs/nfsd/nfsctl.c),
so it produces neither file-cache nor per-export RRDs. RDMA requires a
listener and transport statistics. In auto mode, global throughput on
Rocky 8 requires the sampler.

Without the sampler, or to cross-check it, these counters are 64 bit on
Rocky 8; choose one based on scope:

* Interface counters, /sys/class/net/IF/statistics/rx_bytes and tx_bytes:
  all traffic of the interface, protocol overhead included, so only a good
  estimate on dedicated storage interfaces. The stock Xymon Linux client
  already sends them in its [ifstat] section (read with /sbin/ifconfig
  from net-tools) for the ifstat graphs. NFS over RDMA bypasses the
  network stack and is not counted on IPoIB interfaces.
* InfiniBand port counters for RDMA,
  /sys/class/infiniband/HCA/ports/N/counters/port_rcv_data and
  port_xmit_data: 64 bit when the HCA reports the extended width
  (drivers/infiniband/core/sysfs.c), otherwise 32 bit; in units of
  4 bytes, all traffic of the port.
* On the clients, the bytes: line of /proc/self/mountstats: exact NFS
  payload per mount, but per client.

## Byte sampler (kernels before 5.12)

nfsserver-sampler.sh is a second, long-running task in
clientlaunch.d/nfsserver.cfg ([nfsserver-sampler], shipped disabled).
Enable it only on kernels before 5.12, such as Rocky 8; on newer kernels
it logs once that there is nothing to sample and idles. It reads the
same nfsserver.cfg and needs no other rights than nfsserver.sh.

* Every SAMPLER_STEP seconds (1, or 0.5 where sleep accepts fractions) it
  reads the io and rpc counters and the READ/WRITE counts of NFSv2, v3
  and v4 between two /proc/uptime timestamps (1/100 s), then adds the
  32-bit increments to 64-bit totals (rops and wops for the operations,
  each counter wrapping on its own). The two timestamps bound the
  interval even if a read or the process is delayed. An incomplete
  operation row or a change in the available protocol counters starts
  a new operation baseline. Byte throughput continues, but I/O size
  stays unknown until two published samples share the new baseline.
  Restart the Xymon client after upgrading to apply sampler changes.
* An interval is ambiguous when one more wrap would have fitted into it at
  SAMPLER_MAX_GBIT (default 25, per direction, the sum of all links that
  carry NFS), or when it counted faster than that plus 10 %. Such an
  interval makes the nfsserver byte rate of its four-minute window
  unknown; nothing is guessed. At 25 Gbit/s a 1 s sample may be about
  0.36 s late, a 0.5 s sample about 0.86 s (2^32 bytes take 1.37 s; the
  bound counts from the opening timestamp of one sample to the closing
  one of the next, plus 1/100 s for rounding).
* The totals start at 0 when the sampler starts (a restart of the Xymon
  client included), when nfsd's statistics are reset (loading the nfsd
  module; the RPC call counter drops without being near 2^32), while
  nfsd's statistics are unavailable, and before they reach 2^52 bytes.
  The first nfsserver run after such a start has nothing to compare with
  and reports unknown; the next one, four minutes later, has the rate.
* The totals go to SAMPLER_DIR every SAMPLER_SAVE seconds (default 10)
  and are removed when the sampler stops. The samples themselves stay
  in shell variables. With SAMPLER_DIR=auto, the totals are published
  in /dev/shm/nfsserver-HOST when /dev/shm is a usable tmpfs or ramfs
  at that path and the Xymon UID is at most 999. A shared
  writable mount must have the sticky bit. Otherwise the fallback is
  $XYMONTMP/nfsserver-HOST. This avoids periodic totals writes to a
  disk-backed filesystem; Linux may still swap out tmpfs pages.
  The UID cutoff follows the usual system UID range to avoid
  systemd-logind's RemoveIPC cleanup at logout (see logind.conf(5)).
  To use an explicit SAMPLER_DIR, provide an absolute path to an
  existing, trusted directory writable by Xymon; the sampler creates
  nfsserver-HOST below it. The reader requires that child directory to
  belong to the Xymon user and have mode 700. The sampler logs the path
  it selected. Restart the Xymon client after changing SAMPLER_DIR or
  upgrading from 0.38, so both processes use the same location. A state
  older than twice SAMPLER_SAVE (at least 30 s) turns the column yellow
  ("NFS byte sampler stopped updating"). When a previously seen state
  disappears, the next check publishes one unknown sample to mark the
  gap. The status lists the step, the age of the published sample and
  the number of ambiguous intervals.
* It runs only under xymonlaunch, which starts it directly, and stops as
  soon as it notices its parent process has changed, i.e. when
  xymonlaunch is gone (checked on every sample, every 5 s while idle), or
  on TERM. A second instance exits at once (lock file). INTERVAL 1m in the
  task only restarts it should it ever stop; it has no MAXTIME and does
  not run through xymonext.sh. The standalone runner skips it.
* Lost increments of the kernel's plain `+=` remain: the totals are a
  lower bound.
* Cost: one sleep process per step and four small reads in /proc (two of
  uptime, the nfsd counters, its own stat for the parent check); a few
  bytes written every SAMPLER_SAVE seconds.

For a manual test, run it as the Xymon user with a separate XYMONTMP, a
NFSSERVER_SAMPLER_DIR of its own and NFSSERVER_SAMPLER_ANYPARENT=yes; it
then stops with that shell.

Use nfsserver.sh --help for environment overrides. With XYMON or XYMSRV
unset, the collector prints its messages; use a separate XYMONTMP when
testing manually to keep production baselines intact.
