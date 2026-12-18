#!/usr/bin/env python3
"""Verify that the event graphs integrate old, new and irregular polls."""

import os
from pathlib import Path
import re
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]
RRD = os.environ.get("RRDTOOL", "rrdtool")
START = 1_800_000_000


def check(work, name, filename, sources, total):
    def rrd(*args):
        return subprocess.check_output(
            [RRD, *map(str, args)], cwd=work, text=True
        )

    rrd("create", filename, "--start", START - 300, "--step", 300,
        *[f"DS:{source}:GAUGE:600:0:U" for source in sources],
        "RRA:AVERAGE:0.5:1:24", "RRA:MAX:0.5:1:24")
    # One shared RRD history: 2 events in an old 300s poll, then 3
    # in a 240s poll and 2 in a delayed 360s poll on the new scale.
    samples = [(0, "0"), (300, "2"), (600, "0"), (840, "3.75"),
               (1080, "0"), (1440, "1.666667"), (1680, "0"),
               (1920, "0"), (2160, "0"), (2400, "0")]
    rrd("update", filename,
        *[f"{START + offset}:" + "1:" * (len(sources) - 1) + value
          for offset, value in samples])

    config = ROOT / "extensions" / name / "server" / "graphs.d" / f"{name}.cfg"
    args = ["graph", f"{name}.png", "--start", START,
            "--end", START + 2400, "--width", 240]
    for line in config.read_text(encoding="ascii").splitlines():
        line = line.strip()
        if line.startswith("FNPATTERN "):
            assert re.search(line.split(None, 1)[1], filename), filename
        elif line.startswith("TITLE "):
            args.extend(["--title", line[6:]])
        elif line.startswith("YAXIS "):
            args.extend(["--vertical-label", line[6:]])
        elif line and not line.startswith(("#", "[")):
            args.append(line.replace("@RRDIDX@", "0")
                        .replace("@RRDFN@", filename)
                        .replace("@RRDPARAM@", "lan0").replace("@COLOR@", "008000"))
    result = rrd(*args, f"PRINT:{total}:%.6lf")
    value = float(result.splitlines()[-1])
    assert abs(value - 7) < 0.001, f"{name}: expected 7 events, got {value}"
    print(f"ok: {name} rendered; mixed poll intervals total {value:.3f} events")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="xymon-event-graphs-") as directory:
        check(directory, "if_link", "if_link,changes_lan0.rrd", ["lambda"], "t0")
        check(directory, "systemd", "systemd.rrd", ["failed", "restarts"], "rtotal")
