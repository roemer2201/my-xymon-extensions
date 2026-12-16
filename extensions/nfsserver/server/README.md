# NFS server graphs

Install the server package or copy graphs.d/nfsserver.cfg and
xymonserver.d/nfsserver.cfg into the corresponding drop-in directories
loaded by the Xymon server, as described in the repository README.
Reload the server configuration. Check the nfsserver status page and the
host RRD directory after two five-minute polls. The collector uses native
trends messages with explicit unknowns. The status page links six
graphs: operations, payload throughput (`nfsbytes`), mean I/O size
(`nfsiosize`), metadata, RPC calls and errors. Xymon 4.3.30 creates
those links without checking the host's RRD directory, so a host
without byte rates (kernel before 5.12 without nfsserver-sampler, or
GLOBAL_BYTES=no) can show two empty images there. On older kernels the
sampler can provide throughput, but its byte samples and the operation
counts do not cover the same interval, so mean I/O size stays unknown.
The other optional graphs are registered for the host's Trends page,
which discovers existing RRDs. A host needs a first RRD update before
its status graphs can render. Configure alerts on the nfsserver column.

### Without throughput on the status page

Where empty images are not wanted, set the list back to the four graphs
every host produces, in a file of your own after the shipped one, e.g.
`xymonserver.d/nfsserver.local.cfg`, so a package or a fresh copy of
`nfsserver.cfg` does not overwrite it:

```
GRAPHS_nfsserver="nfsserver,nfsmeta,nfsrpc,nfserrors"
```

Xymon reads the files of a `directory` in name order (`lib/stackio.c`
sorts them; `nfsserver.cfg` comes before `nfsserver.local.cfg`), and the
last assignment wins; throughput and I/O size then stay on the Trends
page. The list applies to every host's nfsserver column. The CGIs read
the file on each request; reload the page.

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
