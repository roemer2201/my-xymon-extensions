#!/usr/bin/env python3
"""Optional graph smoke test: stdlib Python 3, rrdtool and the collector.

Runs nfsclient.sh twice against the Rocky Linux 8 and 10 fixtures (a
second snapshot 240 s later), creates the RRDs from the DS lines of its
trends message, checks that every graph finds its files and data
sources and that every sent data source is drawn, and renders every
shipped graph using Xymon's filename/placeholder conventions.
Usage: python3 tests/nfsclient/check-graphs.py
RRDTOOL can select a non-default binary. No persistent files, no NFS.
"""

import math
import os
from pathlib import Path
import re
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
RRD = os.environ.get("RRDTOOL", "rrdtool")
START = 1_650_000_000
MACHINE = "graphtest"
STEP = 240


def rrd(*args, cwd=None):
    """Run real RRDtool and retain actionable stderr on failure."""
    result = subprocess.run([RRD, *map(str, args)], text=True,
                            capture_output=True, cwd=cwd)
    if result.returncode:
        raise RuntimeError(result.stderr)
    return result.stdout


def older(text, seconds):
    """The same mounts, `seconds` earlier: every counter a bit smaller."""
    lines = []
    for line in text.splitlines():
        fields = line.split()
        if fields and fields[0] == "age:":
            line = f"\tage:\t{int(fields[1]) - seconds}"
        elif fields and (fields[0] in ("bytes:", "xprt:") or
                         (re.fullmatch(r"[A-Z][A-Z0-9_]*:", fields[0])
                          and len(fields) >= 9)):
            first = 2 if fields[0] == "xprt:" else 1
            fields[first:] = [str(int(v) - int(v) // 1000) if v.isdigit()
                              else v for v in fields[first:]]
            line = "\t" + " ".join(fields)
        lines.append(line)
    return "\n".join(lines) + "\n"


def collect(work, stats):
    """One collector run; returns {rrd file: {ds: value}} of its trends."""
    env = {key: value for key, value in os.environ.items()
           if key not in ("XYMON", "XYMSRV")}
    env.update(LC_ALL="C", MACHINE=MACHINE, XYMONTMP=str(work),
               NFSCLIENT_CFG=str(work / "monitor.cfg"),
               NFSCLIENT_MOUNTSTATS=str(stats),
               NFSCLIENT_BOOTID=str(work / "boot_id"))
    result = subprocess.run(
        ["sh", str(ROOT / "extensions/nfsclient/nfsclient.sh")],
        env=env, text=True, capture_output=True)
    assert result.returncode == 0, result.stdout + result.stderr
    assert re.match(rf"^status {MACHINE}\.nfsclient green ", result.stdout), \
        result.stdout
    trends = result.stdout.split(f"data {MACHINE}.trends\n", 1)
    assert len(trends) == 2, result.stdout
    files = {}
    current = None
    for line in trends[1].splitlines():
        match = re.fullmatch(r"\[(.+\.rrd)\]", line)
        if match:
            current = files.setdefault(match.group(1), {})
            continue
        match = re.fullmatch(r"DS:(\w+):GAUGE:600:0:U (\S+)", line)
        assert match and current is not None, f"unexpected trends line: {line}"
        current[match.group(1)] = match.group(2)
    return files


def age(work, seconds):
    """Move the stored sample back in time, as a real poll interval would."""
    state = work / f"nfsclient-{MACHINE}" / "previous"
    lines = []
    for line in state.read_text(encoding="ascii").splitlines():
        fields = line.split()
        if fields[0] == "clock" or fields[0].startswith("m|"):
            fields[1] = str(int(fields[1]) - seconds)
        lines.append(" ".join(fields))
    state.write_text("\n".join(lines) + "\n", encoding="ascii")


def graphs():
    source = ROOT / "extensions/nfsclient/server/graphs.d/nfsclient.cfg"
    groups = {}
    for line in source.read_text(encoding="ascii").splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("["):
            name = line[1:-1]
            groups[name] = []
        else:
            groups[name].append(line)
    return groups


def check():
    with tempfile.TemporaryDirectory(prefix="nfsclient-graphs-") as directory:
        work = Path(directory)
        (work / "monitor.cfg").write_text("", encoding="ascii")
        (work / "boot_id").write_text("graph-boot\n", encoding="ascii")
        current = work / "mountstats"
        fixtures = [(ROOT / f"tests/nfsclient/data/{name}.mountstats")
                    .read_text(encoding="ascii") for name in ("rocky8", "rocky10")]
        # Both hosts' mounts at once: different mount points, servers
        # and kernels (Rocky 10 adds operations such as READ_PLUS).
        both = fixtures[0] + fixtures[1].replace(" mounted on /home ", " mounted on /home10 ")
        current.write_text(older(both, STEP), encoding="ascii")
        first = collect(work, current)
        age(work, STEP)
        current.write_text(both, encoding="ascii")
        second = collect(work, current)
        assert first.keys() == second.keys(), (first.keys() ^ second.keys())
        assert all(v == "U" for v in first["nfscmount,+home.rrd"].values()), first
        assert second["nfsclient,+home,READ.rrd"]["ops"] != "U", second
        read = second["nfsclient,+home,READ.rrd"]
        write = second["nfsclient,+home,WRITE.rrd"]
        assert read["io"] == read["recv"] != read["sent"], read
        assert write["io"] == write["sent"] != write["recv"], write

        rrds = work / "rrd"
        rrds.mkdir()
        for filename, values in second.items():
            rrd("create", rrds / filename, "--start", START - 300, "--step", 300,
                *[f"DS:{ds}:GAUGE:600:0:U" for ds in values],
                "RRA:AVERAGE:0.5:1:24")
            for offset, sample in ((0, values), (300, first[filename]),
                                   (600, values)):
                rrd("update", rrds / filename, f"{START + offset}:" +
                    ":".join(sample[ds] for ds in values))
        fetched = rrd("fetch", rrds / "nfscmount,+home.rrd", "AVERAGE",
                      "--start", START, "--end", START + 600)
        rows = {int(t): v for t, v in re.findall(r"^(\d+):\s+(\S+)", fetched,
                                                 re.MULTILINE)}
        assert math.isnan(float(rows[START + 300])), fetched
        assert not math.isnan(float(rows[START + 600])), fetched

        drawn = set()
        for name, lines in graphs().items():
            args = ["graph", f"{name}.png", "--start", START, "--end",
                    START + 600, "--width", 600, "--height", 180]
            pattern = None
            templates = []
            for line in lines:
                if line.startswith("FNPATTERN "):
                    pattern = re.compile(line.split(" ", 1)[1])
                elif line.startswith("TITLE "):
                    args.extend(["--title", line[6:]])
                elif line.startswith("YAXIS "):
                    args.extend(["--vertical-label", line[6:]])
                elif line.startswith("-"):
                    args.extend(line.split())
                else:
                    templates.append(line)
            assert pattern, f"{name}: every nfsclient graph uses FNPATTERN"
            matched = [(f, pattern.search(f)) for f in sorted(second)]
            matched = [(f, m.group(1)) for f, m in matched if m]
            if not matched:
                # Xymon draws a blank placeholder: no file of this
                # operation on this host (READDIRPLUS on NFSv4, ...).
                print(f"ok: {name} matches no file here (placeholder)")
                continue
            for index, (filename, param) in enumerate(matched):
                for template in templates:
                    line = (template.replace("@RRDIDX@", str(index))
                            .replace("@RRDFN@", filename)
                            .replace("@RRDPARAM@", param)
                            .replace("@COLOR@", "008000"))
                    match = re.match(r"DEF:\w+=([^:]+):(\w+):", line)
                    if match:
                        rrdfile, ds = match.groups()
                        assert ds in second.get(rrdfile, {}), \
                            f"{name}: {rrdfile} has no data source {ds}"
                        drawn.add((rrdfile, ds))
                    args.append(line)
            # Xymon's showgraph runs rrdtool in the host's RRD directory.
            rrd(*args, cwd=rrds)
            print(f"ok: rendered {name} ({len(matched)} file(s))")
        sent = {(f, ds) for f, values in second.items() for ds in values}
        assert sent == drawn, f"sent but never drawn: {sorted(sent - drawn)[:10]}"
        print("ok: every data source the collector sends is drawn")
        print("ok: RRD stores the collector's first-poll U as unknown")


if __name__ == "__main__":
    check()
