# NFS server graphs

Install the server package or copy graphs.d/nfsserver.cfg and
xymonserver.d/nfsserver.cfg into the corresponding drop-in directories
loaded by the Xymon server, as described in the repository README.
Reload the server configuration. Check the nfsserver status page and the
host RRD directory after two five-minute polls. The collector uses native
trends messages with explicit unknowns. The status page links the four
graphs produced by every trends message (operations, metadata, RPC calls and
errors). Xymon 4.3.30 creates those links without checking the host's RRD
directory. Optional graphs are registered for the host's Trends page, which
discovers existing RRDs. A host needs a first RRD update before its status
graphs can render. Configure alerts on the nfsserver column.

On upgrade, an existing `nfsexport,+.rrd` can still appear in Trends. After
confirming that / is absent from etab and that new polls have stopped
updating the file, you can archive it outside the host's RRD directory.
Keep it if / is an explicitly exported path.

`make graphcheck` (Python 3 + rrdtool) runs the collector twice against a
fixture /proc tree that offers every optional interface, creates the RRDs
from its trends message and renders every graph. It fails when a graph
refers to a file or data source the collector does not send, or when the
collector sends a data source no graph draws. No NFS server or Xymon
daemon is involved.
