# POSIX awk, called by nfsclient.sh. Turns two snapshots of
# /proc/self/mountstats into per-second rates and times per call.
#
# Inputs (source=...): previous (the last snapshot, "key values"), stats
# (the current mountstats). Variables: machine, out, now, boot, and the
# settings of nfsclient.sh (include, exclude, required, the colors and
# the READ/WRITE time thresholds).
#
# Outputs in "out": color, summary, details (status text), trends (the
# native Xymon trends message) and next (this snapshot).
#
# Counters (kernel sources v4.18 and v6.12): the per-operation numbers
# are unsigned long (64 bit on 64-bit kernels), bytes unsigned long long,
# queue/rtt/execute ktime_t printed in ms. A counter that went down (a
# remount, or a wrap on a 32-bit kernel) gives an unknown rate.
BEGIN {
    color = "green"
    trend = out "/trends"; details = out "/details"; state = out "/next"
    print "data " machine ".trends" > trend
    print "clock", now, boot > state
    ninc = split(include, incl, " ")
    nexc = split(exclude, excl, " ")
    nreq = split(required, req, " ")
    for (i = 1; i <= 255; i++) ord[sprintf("%c", i)] = i
}
function html(s) {
    gsub(/&/, "\\&amp;", s); gsub(/</, "\\&lt;", s); gsub(/>/, "\\&gt;", s)
    return s
}
function note(level, s) {
    if (level == "green") return
    if (level == "red" || color == "green") color = level
    if (!first[level]) first[level] = s
    problems = problems "&" level " " html(s) "\n"
}
function number(s) { return s ~ /^[0-9]+$/ }
# Reversible file name part: keep [A-Za-z0-9._-], "/" becomes "+",
# everything else ~XX - "/a_b" and "/a/b" stay distinct.
function id(s,    k,c,r) {
    r = ""
    for (k = 1; k <= length(s); k++) {
        c = substr(s, k, 1)
        r = r (c ~ /^[A-Za-z0-9._-]$/ ? c : (c == "/" ? "+" : sprintf("~%02X", ord[c])))
    }
    return r
}
# Shell glob (*, ?) to an anchored ERE.
function glob(g,    k,c,r) {
    r = "^"
    for (k = 1; k <= length(g); k++) {
        c = substr(g, k, 1)
        if (c == "*") r = r ".*"
        else if (c == "?") r = r "."
        else if (c ~ /^[A-Za-z0-9_\/-]$/) r = r c
        else r = r "[" (c == "^" || c == "\\" ? "\\" c : c) "]"
    }
    return r "$"
}
function wanted(m,    k) {
    for (k = 1; k <= nexc; k++) if (m ~ glob(excl[k])) return 0
    if (!ninc) return 1
    for (k = 1; k <= ninc; k++) if (m ~ glob(incl[k])) return 1
    return 0
}
# delta of two counters: "U" unless both are numbers and it did not go down
function d(a, b) { return (number(a) && number(b) && a+0 >= b+0) ? a - b : "U" }
function rate(x) { return (x == "U" || !(dt > 0)) ? "U" : x / dt }
function per(x, n) { return (x == "U" || n == "U" || n+0 <= 0) ? "U" : x / n }
function fmt(v) { return (v == "U" || v == "") ? "U" : sprintf("%.9g", v) }
function show(v, f) { return (v == "U" || v == "") ? "-" : sprintf(f, v) }
function section(s) { print "[" s ".rrd]" > trend }
function gauge(k, v) { printf "DS:%s:GAUGE:600:0:U %s\n", k, fmt(v) > trend }
function span(s) {
    return s >= 172800 ? int(s/86400) " days" : s >= 7200 ? int(s/3600) " h" : int(s/60) " min"
}

source == "previous" {
    if ($1 == "clock") { if ($3 == boot && number($2) && now - $2 > 0 && now - $2 <= 600) dt = now - $2; next }
    k = $1; $1 = ""; sub(/^ /, ""); prev[k] = $0
    next
}

# device SRC mounted on MNT with fstype TYPE statvers=V - SRC and MNT come
# escaped (\040 for a blank), so they are single fields.
source == "stats" && $1 == "device" {
    cur = ""; inops = 0
    if (NF < 8 || $3 != "mounted" || $4 != "on" || $6 != "with" || $7 != "fstype") next
    if ($8 != "nfs" && $8 != "nfs4") next
    mnt = $5
    present[mnt] = 1
    if (!wanted(mnt)) next
    m = id(mnt)
    # Two mounts on one path: the first one counts.
    if (m in mpath || length(m) > 160) next
    cur = m; nm++; morder[nm] = m; mpath[m] = mnt; msrc[m] = $2
    server = $2; sub(/:\/.*$/, "", server); mserver[m] = server
    next
}
source == "stats" && cur == "" { next }
source == "stats" && $1 == "opts:" {
    n = split($2, o, ",")
    for (k = 1; k <= n; k++) {
        split(o[k], kv, "=")
        if (kv[1] == "vers" || kv[1] == "proto" || kv[1] == "nconnect") mopt[cur, kv[1]] = kv[2]
    }
    next
}
source == "stats" && $1 == "age:" { if (number($2)) mage[cur] = $2; next }
source == "stats" && $1 == "bytes:" {
    if (NF >= 9) { s = $2; for (k = 3; k <= 9; k++) s = s " " $k; mbytes[cur] = s }
    next
}
source == "stats" && $1 == "xprt:" {
    # One connection group per server name, NFS version and transport:
    # mounts in one group show the same, shared transport counters.
    g = id(mserver[cur]) ",v" id(mopt[cur, "vers"]) "," id($2)
    mgroup[cur] = g
    if ((g in gowner) && gowner[g] != cur) next
    if (!(g in gowner)) { gowner[g] = cur; ng++; gorder[ng] = g; gproto[g] = $2 }
    # tcp: port bind connect ctime idle sends recvs badxids req_u bklog_u
    #      max_slots sending_u pending_u; rdma: the same first ten;
    # udp: port bind sends recvs badxids req_u bklog_u max_slots sending_u pending_u
    if ($2 == "tcp" && NF >= 15) {
        xadd(g, $5, $8, $10, $11, $12, $13, $15)
    } else if ($2 == "rdma" && NF >= 12) {
        xadd(g, $5, $8, $10, $11, $12, "U", "U")
    } else if ($2 == "udp" && NF >= 12) {
        xadd(g, 0, $5, $7, $8, $9, $10, $12)
    } else gbad[g] = 1
    next
}
function xadd(g, conn, sends, bad, requ, bklog, slots, pend,    k, v, n) {
    split(conn " " sends " " bad " " requ " " bklog " " slots " " pend, v, " ")
    gconns[g]++
    for (k = 1; k <= 7; k++) {
        if (v[k] == "U") { x[g, k] = "U"; continue }
        if (!number(v[k])) { gbad[g] = 1; continue }
        if (x[g, k] != "U") x[g, k] += v[k]
    }
}
source == "stats" && $1 == "per-op" { inops = 1; next }
source == "stats" && inops && $1 ~ /^[A-Z][A-Z0-9_]*:$/ && NF >= 9 {
    op = substr($1, 1, length($1) - 1)
    # ops trans timeouts sent recv queue rtt execute [errors]
    s = $2; for (k = 3; k <= 9; k++) s = s " " $k
    s = s " " (NF >= 10 ? $10 : "-")
    nops[cur]++; opname[cur, nops[cur]] = op; opv[cur, op] = s
    next
}

END {
    for (k = 1; k <= nreq; k++) if (!(req[k] in present)) note("red", "Required NFS mount " req[k] " is missing")
    totalread = totalwrite = 0; anyrate = 0
    for (i = 1; i <= nm; i++) mount(morder[i])
    for (i = 1; i <= ng; i++) connection(gorder[i])
    if (!nm && !nreq) {
        print "clear" > (out "/color")
        print (ninc || nexc ? "No NFS mount matches NFSCLIENT_MOUNTS/NFSCLIENT_EXCLUDE" : "No NFS mounts") > (out "/summary")
        printf "%s", info > details
        exit
    }
    if (problems != "") printf "%s\n", problems > details
    printf "%s", info > details
    if (conninfo != "") printf "\n%s", conninfo > details
    print color > (out "/color")
    if (color != "green") summary = html(first[color])
    else if (!nm) summary = "No monitored NFS mounts"
    else if (anyrate) summary = sprintf("%d NFS mount(s): READ %.2f MiB/s, WRITE %.2f MiB/s", nm, totalread, totalwrite)
    else summary = nm " NFS mount(s), first sample"
    print summary > (out "/summary")
}

function mount(m,    p, start, ok, k, op, a, b, n, dops, act, nact, srt, j, t, sumops, sumtrans, sumtmo, sumerr, haserr, bb, ob, v, path, label, rd, wr) {
    path = mpath[m]
    start = (m in mage) ? now - mage[m] : ""
    print "m|" m, start > state
    # Same boot, an interval Xymon's RRDs can hold, and the same mount
    # (its start time from "age:", with slack for the seconds clock).
    ok = (dt > 0) && (("m|" m) in prev) && start != ""
    if (ok) { p = prev["m|" m]; ok = number(p) && (start - p <= 10 && p - start <= 10) }
    label = html(path) " from " html(msrc[m]) " (NFS" (mopt[m, "vers"] != "" ? "v" html(mopt[m, "vers"]) : "") \
        (mopt[m, "proto"] != "" ? ", " html(mopt[m, "proto"]) : "") \
        (mopt[m, "nconnect"] != "" ? ", nconnect " html(mopt[m, "nconnect"]) : "") ")" \
        ((m in mage) ? ", mounted " span(mage[m]) " ago" : "")
    info = info "\n" label "\n"
    if (ok) anyrate = 1
    sumops = sumtrans = sumtmo = sumerr = 0; haserr = 0; nact = 0
    for (k = 1; k <= nops[m]; k++) {
        op = opname[m, k]
        split(opv[m, op], a, " ")
        print "o|" m "|" op, opv[m, op] > state
        # Every operation that has been used since the mount.
        if (!number(a[1]) || a[1] + 0 == 0) continue
        section("nfsclient," m "," op)
        if (ok && (("o|" m "|" op) in prev)) {
            split(prev["o|" m "|" op], b, " ")
            for (j = 1; j <= 9; j++) dd[j] = (j == 9 && (a[9] == "-" || b[9] == "-")) ? "U" : d(a[j], b[j])
        } else for (j = 1; j <= 9; j++) dd[j] = "U"
        dops = dd[1]
        v["ops"] = rate(dops)
        v["rtt"] = per(dd[7], dops); v["exe"] = per(dd[8], dops); v["queue"] = per(dd[6], dops)
        v["errors"] = rate(dd[9])
        v["retrans"] = (dd[2] == "U" || dops == "U") ? "U" : rate(dd[2] >= dops ? dd[2] - dops : 0)
        v["timeouts"] = rate(dd[3])
        v["sent"] = (dd[4] == "U") ? "U" : rate(dd[4] / 1024)
        v["recv"] = (dd[5] == "U") ? "U" : rate(dd[5] / 1024)
        gauge("ops", v["ops"]); gauge("rtt", v["rtt"]); gauge("exe", v["exe"])
        gauge("queue", v["queue"]); gauge("errors", v["errors"])
        gauge("retrans", v["retrans"]); gauge("timeouts", v["timeouts"])
        gauge("sent", v["sent"]); gauge("recv", v["recv"])
        if (dops != "U") {
            sumops += dops
            if (dd[2] != "U") sumtrans += (dd[2] >= dops ? dd[2] - dops : 0)
            if (dd[3] != "U") sumtmo += dd[3]
            if (dd[9] != "U") { sumerr += dd[9]; haserr = 1 }
        }
        if (op == "READ") { rd["mib"] = (dd[5] == "U") ? "U" : rate(dd[5] / 1048576); rd["exe"] = v["exe"] }
        if (op == "WRITE") { wr["mib"] = (dd[4] == "U") ? "U" : rate(dd[4] / 1048576); wr["exe"] = v["exe"] }
        if (dops != "U" && dops > 0) {
            nact++; act[nact] = op
            line[op] = sprintf("    %-20s %9d calls %9s/s  rtt %7s ms  exe %7s ms  queue %7s ms", op, dops,
                show(v["ops"], "%.2f"), show(v["rtt"], "%.2f"), show(v["exe"], "%.2f"), show(v["queue"], "%.2f"))
            if (op == "READ") line[op] = line[op] sprintf("  %s KiB/op  %s MiB/s", show(per(dd[5] / 1024, dops), "%.1f"), show(rd["mib"], "%.2f"))
            if (op == "WRITE") line[op] = line[op] sprintf("  %s KiB/op  %s MiB/s", show(per(dd[4] / 1024, dops), "%.1f"), show(wr["mib"], "%.2f"))
            if (v["errors"] != "U" && v["errors"] > 0) line[op] = line[op] sprintf("  errors %.2f/s", v["errors"])
            sortkey[op] = dops
        }
    }
    # Busiest operation first.
    for (j = 1; j <= nact; j++)
        for (t = j + 1; t <= nact; t++)
            if (sortkey[act[t]] > sortkey[act[j]]) { srt = act[j]; act[j] = act[t]; act[t] = srt }
    if (!ok) info = info "    first sample of this mount - rates follow with the next run\n"
    else if (!nact) info = info "    no NFS operations in the last " dt " s\n"
    else {
        info = info "    operations in the last " dt " s (busiest first):\n"
        for (j = 1; j <= nact; j++) info = info line[act[j]] "\n"
    }
    # Totals of the mount and the bytes the applications asked for vs.
    # what came from the server (bytes: normal, direct, server, pages).
    section("nfscmount," m)
    gauge("ops", ok ? rate(sumops) : "U")
    gauge("retrans", ok ? rate(sumtrans) : "U")
    gauge("timeouts", ok ? rate(sumtmo) : "U")
    gauge("errors", ok && haserr ? rate(sumerr) : "U")
    n = split(mbytes[m], bb, " ")
    if (n == 8) print "b|" m, mbytes[m] > state
    if (ok && n == 8 && (("b|" m) in prev) && split(prev["b|" m], ob, " ") == 8) {
        gauge("appread", mib(d(bb[1], ob[1]), d(bb[3], ob[3])))
        gauge("appwrite", mib(d(bb[2], ob[2]), d(bb[4], ob[4])))
        gauge("srvread", mib(d(bb[5], ob[5]), 0))
        gauge("srvwrite", mib(d(bb[6], ob[6]), 0))
    } else { gauge("appread", "U"); gauge("appwrite", "U"); gauge("srvread", "U"); gauge("srvwrite", "U") }
    if (ok) {
        if (sumtrans > 0) note(retranscolor, path ": " sumtrans " RPC retransmission(s) in the last " dt " s")
        if (sumtmo > 0) note(timeoutcolor, path ": " sumtmo " major RPC timeout(s) in the last " dt " s")
        threshold(path, "READ", rd["exe"], readwarn, readcrit)
        threshold(path, "WRITE", wr["exe"], writewarn, writecrit)
        if (rd["mib"] != "U" && rd["mib"] != "") totalread += rd["mib"]
        if (wr["mib"] != "U" && wr["mib"] != "") totalwrite += wr["mib"]
    }
}
function mib(a, b) { return (a == "U" || b == "U") ? "U" : rate((a + b) / 1048576) }
function threshold(path, op, ms, warn, crit) {
    if (ms == "U" || ms == "") return
    if (crit + 0 > 0 && ms + 0 >= crit + 0) note("red", sprintf("%s: %s takes %.1f ms per call (limit %s ms)", path, op, ms, crit))
    else if (warn + 0 > 0 && ms + 0 >= warn + 0) note("yellow", sprintf("%s: %s takes %.1f ms per call (limit %s ms)", path, op, ms, warn))
}

function connection(g,    k, cur, p, ok, dsend, recon, pv, m, members, i) {
    if (g in gbad) {
        conninfo = conninfo "Connection " html(g) ": transport statistics not understood\n"
        return
    }
    cur = gconns[g]
    for (k = 1; k <= 7; k++) cur = cur " " (x[g, k] == "" ? 0 : x[g, k])
    print "c|" g, cur > state
    split(cur, v, " ")
    # The same number of connections and an owner mount that kept its
    # counters (no remount): otherwise the deltas would mix counters.
    ok = (dt > 0) && (("c|" g) in prev)
    if (ok) { split(prev["c|" g], pv, " "); ok = (pv[1] == v[1]) }
    section("nfscconn," g)
    gauge("conns", v[1]); gauge("slots", v[7])
    dsend = ok ? d(v[3], pv[3]) : "U"
    recon = ok ? d(v[2], pv[2]) : "U"
    gauge("sends", rate(dsend))
    gauge("reconnects", rate(recon))
    gauge("badxids", ok ? rate(d(v[4], pv[4])) : "U")
    gauge("inflight", ok ? per(d(v[5], pv[5]), dsend) : "U")
    gauge("backlog", ok ? per(d(v[6], pv[6]), dsend) : "U")
    gauge("pending", ok ? per(d(v[8], pv[8]), dsend) : "U")
    members = ""
    for (i = 1; i <= nm; i++) { m = morder[i]; if (mgroup[m] == g) members = members (members == "" ? "" : ", ") html(mpath[m]) }
    conninfo = conninfo sprintf("Connection %s (%s): %d connection(s), %s sends/s, %s requests in flight, backlog %s\n",
        html(mserver[gowner[g]]) " NFSv" html(mopt[gowner[g], "vers"]) " " html(gproto[g]), members, v[1],
        show(rate(dsend), "%.2f"), show(ok ? per(d(v[5], pv[5]), dsend) : "U", "%.2f"),
        show(ok ? per(d(v[6], pv[6]), dsend) : "U", "%.2f"))
    if (recon != "U" && recon > 0) note(reconnectcolor, "Connection to " mserver[gowner[g]] " NFSv" mopt[gowner[g], "vers"] ": " recon " reconnect(s) in the last " dt " s")
}
