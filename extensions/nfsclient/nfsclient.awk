# POSIX awk, called by nfsclient.sh. Turns two snapshots of
# /proc/self/mountstats into per-second rates and times per call.
#
# Inputs (source=...): previous (the last snapshot, "key values"), stats
# (the current mountstats). Variables: machine, out, now, boot, and the
# settings of nfsclient.sh (mount selection via ENVIRON, colors and the
# READ/WRITE time thresholds via -v).
#
# Outputs in "out": color, summary, details (status text), trends.*
# (bounded native Xymon trends messages) and next (this snapshot).
#
# Counters (kernel sources v4.18 and v6.12): the per-operation numbers
# are unsigned long (64 bit on 64-bit kernels), bytes unsigned long long,
# queue/rtt/execute ktime_t printed in ms. A counter that went down (a
# remount, or a wrap on a 32-bit kernel) gives an unknown rate.
BEGIN {
    color = "green"
    details = out "/details"; state = out "/next"
    header = "data " machine ".trends\n"
    print "clock", now, boot > state
    ninc = split(ENVIRON["NFSCLIENT_MOUNTS"], incl, " ")
    nexc = split(ENVIRON["NFSCLIENT_EXCLUDE"], excl, " ")
    nreq = split(ENVIRON["NFSCLIENT_REQUIRED"], req, " ")
    for (i = 1; i <= ninc; i++) incl[i] = glob(incl[i])
    for (i = 1; i <= nexc; i++) excl[i] = glob(excl[i])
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
        else if (index(".^$+()[]{}|\\", c)) r = r "\\" c
        else r = r c
    }
    return r "$"
}
function wanted(m,    k) {
    for (k = 1; k <= nexc; k++) if (m ~ excl[k]) return 0
    if (!ninc) return 1
    for (k = 1; k <= ninc; k++) if (m ~ incl[k]) return 1
    return 0
}
# Do not round a large cumulative counter before subtracting. A double
# cannot distinguish adjacent 64-bit counters; the resulting rate can be
# approximate, but small deltas from large counters must still survive.
function d(a, b,    i,j,digit,borrow,delta,place) {
    if (!number(a) || !number(b)) return "U"
    if (length(a) < 16 && length(b) < 16) return a+0 >= b+0 ? a - b : "U"
    sub(/^0+/, "", a); sub(/^0+/, "", b)
    i = length(a); j = length(b)
    if (i < j || (i == j && "x" a < "x" b)) return "U"
    borrow = delta = 0; place = 1
    while (i > 0) {
        digit = substr(a, i--, 1) - (j > 0 ? substr(b, j--, 1) : 0) - borrow
        borrow = (digit < 0)
        delta += (digit + 10 * borrow) * place
        place *= 10
    }
    return delta
}
function add(a, b) { return a == "U" || b == "U" ? "U" : a + b }
function rate(x) { return (x == "U" || !(dt > 0)) ? "U" : x / dt }
function per(x, n) { return (x == "U" || n == "U" || n+0 <= 0) ? "U" : x / n }
function scale(x, n) { return x == "U" ? "U" : x / n }
function fmt(v) { return (v == "U" || v == "") ? "U" : sprintf("%.9g", v) }
function show(v, f) { return (v == "U" || v == "") ? "-" : sprintf(f, v) }
# Keep each RRD section intact and leave headroom below Xymon's default
# 256 KiB data-channel limit. LC_ALL=C makes length() count bytes.
function flush_trends() {
    if (rrd == "") return
    if (trend == "" || trendbytes + length(rrd) > 131072) {
        if (trend != "") close(trend)
        trend = sprintf("%s/trends.%06d", out, ++batches)
        printf "%s", header > trend
        trendbytes = length(header)
    }
    printf "%s", rrd > trend
    trendbytes += length(rrd)
}
function section(s) { flush_trends(); rrd = "[" s ".rrd]\n" }
function gauge(k, v) { rrd = rrd sprintf("DS:%s:GAUGE:600:0:U %s\n", k, fmt(v)) }
function span(s) {
    return s >= 172800 ? int(s/86400) " days" : s >= 7200 ? int(s/3600) " h" : int(s/60) " min"
}

source == "previous" {
    if ($1 == "clock") {
        have_snapshot = 1
        if (boot != "unknown" && $3 == boot && number($2) && now - $2 > 0 && now - $2 <= 600) dt = now - $2
        next
    }
    if ($1 ~ /^o\|/ && number($2) && $2 + 0 > 0) {
        split($1, parts, /[|]/)
        pop[parts[2], ++npop[parts[2]]] = parts[3]
    }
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
    # Two rows for the same mount path: the first one counts.
    if (m in mpath) next
    if (length(m) > 160) {
        note("yellow", mnt ": mount path too long for an RRD file name")
        next
    }
    cur = m; nm++; morder[nm] = m; mpath[m] = mnt; msrc[m] = $2
    server = $2; sub(/:\/.*$/, "", server); mserver[m] = server
    next
}
source == "stats" && cur == "" { next }
source == "stats" && $1 == "opts:" {
    n = split($2, o, ",")
    for (k = 1; k <= n; k++) {
        split(o[k], kv, "=")
        if (kv[1] ~ /^(vers|proto|nconnect|port|xprtsec)$/) mopt[cur, kv[1]] = kv[2]
    }
    next
}
source == "stats" && $1 == "age:" { if (number($2)) mage[cur] = $2; next }
source == "stats" && $1 == "bytes:" {
    if (NF >= 9) { s = $2; for (k = 3; k <= 9; k++) s = s " " $k; mbytes[cur] = s }
    next
}
source == "stats" && $1 == "xprt:" {
    proto = $2
    if (proto !~ /^(tcp|udp|rdma)$/) next
    g = cur "|" proto
    if (!(g in gconns)) { gconns[g] = 0; gorder[++ng] = g }
    # tcp: port bind connect ctime idle sends recvs badxids req_u bklog_u
    #      max_slots sending_u pending_u; rdma: the same first ten;
    # udp: port bind sends recvs badxids req_u bklog_u max_slots sending_u pending_u
    if ($2 == "tcp" && NF >= 15) {
        xrow(g, $3, $5, $8, $10, $11, $12, $13, $15)
    } else if ($2 == "rdma" && NF >= 12) {
        xrow(g, $3, $5, $8, $10, $11, $12, "U", "U")
    } else if ($2 == "udp" && NF >= 12) {
        xrow(g, $3, 0, $5, $7, $8, $9, $10, $12)
    } else gbad[g] = 1
    next
}
function xrow(g, port, conn, sends, bad, requ, bklog, slots, pend,    s) {
    # Store individual counters exactly as supplied by the kernel. Summing
    # cumulative counters first can hide a reset on one nconnect socket.
    s = port " " conn " " sends " " bad " " requ " " bklog " " slots " " pend
    x[g, ++gconns[g]] = s
    signature[g] = signature[g] "|" s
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
    totalread = totalwrite = 0; nrated = 0
    for (i = 1; i <= nm; i++) mount(morder[i])
    for (i = 1; i <= ng; i++) group_transport(gorder[i])
    for (i = 1; i <= ng; i++) {
        g = gorder[i]
        if (g in groupkey) representative[g] = owner[groupkey[g]]
    }
    for (i = 1; i <= ng; i++)
        if (gorder[i] == representative[gorder[i]]) connection(gorder[i])
    flush_trends()
    if (!nm && !nreq && color == "green") {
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
    # The sums cover the mounts with known READ and WRITE rates; a new
    # mount (autofs) must not hide the others, nor pass for the total.
    else if (nrated) summary = sprintf("%d NFS mount(s): READ %.2f MiB/s, WRITE %.2f MiB/s", nm, totalread, totalwrite) \
        (nrated < nm ? " (" nrated " of " nm " mounts with rates)" : "")
    else if (have_snapshot) summary = nm " NFS mount(s), READ/WRITE rates unknown in this interval"
    else summary = nm " NFS mount(s), first sample"
    print summary > (out "/summary")
}

function mount(m,    p, start, ident, ok, k, op, a, b, n, dops, act, nact, srt, j, t, sumops, sumtrans, sumtmo, sumerr, seenretrans, seentmo, retrans, bb, ob, v, path, label, rd, wr, used) {
    path = mpath[m]
    start = (m in mage) ? now - mage[m] : "-"
    ident = id(msrc[m]) "|" id(mopt[m, "vers"]) "|" id(mopt[m, "proto"]) "|" id(mopt[m, "port"]) "|" id(mopt[m, "xprtsec"])
    print "m|" m, start, ident > state
    # Match the export and its age-derived start time, not just the
    # mount point. Use a little slack for the coarse seconds clock.
    p = split(prev["m|" m], oldmount, " ")
    ok = dt > 0 && p == 2 && number(start) && number(oldmount[1]) && ident == oldmount[2] &&
        start - oldmount[1] <= 10 && oldmount[1] - start <= 10
    mountok[m] = ok
    label = html(path) " from " html(msrc[m]) " (NFS" (mopt[m, "vers"] != "" ? "v" html(mopt[m, "vers"]) : "") \
        (mopt[m, "proto"] != "" ? ", " html(mopt[m, "proto"]) : "") \
        (mopt[m, "nconnect"] != "" ? ", nconnect " html(mopt[m, "nconnect"]) : "") ")" \
        ((m in mage) ? ", mounted " span(mage[m]) " ago" : "")
    info = info "\n" label "\n"
    sumops = sumtrans = sumtmo = sumerr = 0
    seenretrans = seentmo = nact = 0
    # Keep formerly used operations in this poll even if their row
    # is now missing, so neither the graph nor totals claim a zero.
    for (k = 1; k <= npop[m]; k++) {
        op = pop[m, k]
        if (!((m SUBSEP op) in opv)) opname[m, ++nops[m]] = op
    }
    for (k = 1; k <= nops[m]; k++) {
        op = opname[m, k]
        if ((m SUBSEP op) in opv) print "o|" m "|" op, opv[m, op] > state
        split(opv[m, op], a, " ")
        split(prev["o|" m "|" op], b, " ")
        used = (number(a[1]) && a[1]+0 > 0) || (number(b[1]) && b[1]+0 > 0)
        if (!used && number(a[1]) && number(b[1])) {
            if (op == "READ") rd["mib"] = 0
            if (op == "WRITE") wr["mib"] = 0
            if (!number(a[9]) || !number(b[9])) sumerr = "U"
            continue
        }
        for (j = 1; j <= 9; j++) dd[j] = ok ? d(a[j], b[j]) : "U"
        dops = dd[1]
        retrans = (dd[2] == "U" || dops == "U" || dd[2] < dops) ? "U" : dd[2] - dops
        v["ops"] = rate(dops)
        v["rtt"] = per(dd[7], dops); v["exe"] = per(dd[8], dops); v["queue"] = per(dd[6], dops)
        v["errors"] = rate(dd[9]); v["retrans"] = rate(retrans); v["timeouts"] = rate(dd[3])
        v["sent"] = rate(scale(dd[4], 1024)); v["recv"] = rate(scale(dd[5], 1024))
        if (used) {
            section("nfsclient," m "," op)
            gauge("ops", v["ops"]); gauge("rtt", v["rtt"]); gauge("exe", v["exe"])
            gauge("queue", v["queue"]); gauge("errors", v["errors"])
            gauge("retrans", v["retrans"]); gauge("timeouts", v["timeouts"])
            gauge("sent", v["sent"]); gauge("recv", v["recv"])
            if (op == "READ") gauge("io", v["recv"])
            if (op == "WRITE") gauge("io", v["sent"])
        }
        sumops = add(sumops, dops); sumtrans = add(sumtrans, retrans)
        sumtmo = add(sumtmo, dd[3]); sumerr = add(sumerr, dd[9])
        if (retrans != "U") seenretrans += retrans
        if (dd[3] != "U") seentmo += dd[3]
        if (op == "READ") { rd["mib"] = rate(scale(dd[5], 1048576)); rd["exe"] = v["exe"] }
        if (op == "WRITE") { wr["mib"] = rate(scale(dd[4], 1048576)); wr["exe"] = v["exe"] }
        if (dops != "U" && dops > 0) {
            nact++; act[nact] = op
            line[op] = sprintf("    %-20s %9d calls %9s/s  rtt %7s ms  exe %7s ms  queue %7s ms", op, dops,
                show(v["ops"], "%.2f"), show(v["rtt"], "%.2f"), show(v["exe"], "%.2f"), show(v["queue"], "%.2f"))
            if (op == "READ") line[op] = line[op] sprintf("  %s KiB/op  %s MiB/s", show(per(scale(dd[5], 1024), dops), "%.1f"), show(rd["mib"], "%.2f"))
            if (op == "WRITE") line[op] = line[op] sprintf("  %s KiB/op  %s MiB/s", show(per(scale(dd[4], 1024), dops), "%.1f"), show(wr["mib"], "%.2f"))
            if (v["errors"] != "U" && v["errors"] > 0) line[op] = line[op] sprintf("  errors %.2f/s", v["errors"])
            sortkey[op] = dops
        }
    }
    # Busiest operation first.
    for (j = 1; j <= nact; j++)
        for (t = j + 1; t <= nact; t++)
            if (sortkey[act[t]] > sortkey[act[j]]) { srt = act[j]; act[j] = act[t]; act[t] = srt }
    if (!ok) info = info (p ? "    no comparable sample for this mount\n" : \
        "    first sample of this mount - rates follow with the next run\n")
    else if (!nact) info = info (sumops == "U" ? "    operation counters unavailable for this interval\n" : \
        "    no NFS operations in the last " dt " s\n")
    else {
        info = info "    operations in the last " dt " s (busiest first):\n"
        for (j = 1; j <= nact; j++) info = info line[act[j]] "\n"
    }
    # Totals of the mount and the bytes the applications asked for vs.
    # what came from the server (bytes: normal, direct, server, pages).
    section("nfscmount," m)
    gauge("ops", ok && nops[m] ? rate(sumops) : "U")
    gauge("retrans", ok && nops[m] ? rate(sumtrans) : "U")
    gauge("timeouts", ok && nops[m] ? rate(sumtmo) : "U")
    gauge("errors", ok && nops[m] ? rate(sumerr) : "U")
    n = split(mbytes[m], bb, " ")
    if (n == 8) print "b|" m, mbytes[m] > state
    if (ok && n == 8 && (("b|" m) in prev) && split(prev["b|" m], ob, " ") == 8) {
        gauge("appread", mib(d(bb[1], ob[1]), d(bb[3], ob[3])))
        gauge("appwrite", mib(d(bb[2], ob[2]), d(bb[4], ob[4])))
        gauge("srvread", mib(d(bb[5], ob[5]), 0))
        gauge("srvwrite", mib(d(bb[6], ob[6]), 0))
    } else { gauge("appread", "U"); gauge("appwrite", "U"); gauge("srvread", "U"); gauge("srvwrite", "U") }
    if (ok) {
        if (seenretrans > 0) note(retranscolor, path ": " (sumtrans == "U" ? "at least " : "") seenretrans " RPC retransmission(s) in the last " dt " s")
        if (seentmo > 0) note(timeoutcolor, path ": " (sumtmo == "U" ? "at least " : "") seentmo " major RPC timeout(s) in the last " dt " s")
        threshold(path, "READ", rd["exe"], readwarn, readcrit)
        threshold(path, "WRITE", wr["exe"], writewarn, writecrit)
    }
    if (ok && rd["mib"] != "" && rd["mib"] != "U" && wr["mib"] != "" && wr["mib"] != "U") {
        totalread += rd["mib"]; totalwrite += wr["mib"]; nrated++
    }
}
function mib(a, b) { return (a == "U" || b == "U") ? "U" : rate((a + b) / 1048576) }
function threshold(path, op, ms, warn, crit) {
    if (ms == "U" || ms == "") return
    if (crit + 0 > 0 && ms + 0 >= crit + 0) note("red", sprintf("%s: %s takes %.1f ms per call (limit %s ms)", path, op, ms, crit))
    else if (warn + 0 > 0 && ms + 0 >= warn + 0) note("yellow", sprintf("%s: %s takes %.1f ms per call (limit %s ms)", path, op, ms, warn))
}

# mountstats has no stable transport ID. Only collapse matching
# observations of the same endpoint; a different counter snapshot may
# reflect separate transports or traffic between the two reads. In
# either case do not silently throw away one mount's data.
function group_transport(g,    a,m,key,other,i) {
    split(g, a, /[|]/); m = a[1]
    representative[g] = g
    if (g in gbad) return
    key = mserver[m] SUBSEP mopt[m, "vers"] SUBSEP a[2] SUBSEP mopt[m, "port"] SUBSEP mopt[m, "xprtsec"] SUBSEP signature[g]
    groupkey[g] = key
    other = owner[key]
    if (other == "" || g < other) owner[key] = g
    # Even a duplicate needs its own baseline if it becomes the owner
    # or the observations diverge on the next poll.
    print "x|" g, gconns[g] > state
    for (i = 1; i <= gconns[g]; i++)
        print "x|" g "|" i, x[g, i] > state
}
# A nonzero port that occurs once in each snapshot can match even when
# the rows moved. Zero does not identify a socket (e.g. RDMA), so keep
# the original order when both rows lack a port. A single remaining
# pair can be a rebind; the caller checks for a new connect before
# accepting it. Several unmatched ports do not identify their baselines.
function transport_matches(g, count, baselines,    i,p,row,oldport,newport,oldcount,newcount,indexof,taken,left,lastnew,lastold) {
    for (i = 1; i <= count; i++) {
        split(prev["x|" g "|" i], row, " ")
        oldport[i] = p = row[1]
        if (number(p) && p+0 > 0) { oldcount[p]++; indexof[p] = i }
        split(x[g, i], row, " ")
        newport[i] = p = row[1]
        if (number(p) && p+0 > 0) newcount[p]++
    }
    for (i = 1; i <= count; i++) {
        p = newport[i]
        if (newcount[p] == 1 && oldcount[p] == 1) {
            baselines[i] = indexof[p]; taken[baselines[i]] = 1
        } else if (p == "0" && oldport[i] == "0") {
            baselines[i] = i; taken[i] = 1
        }
    }
    for (i = 1; i <= count; i++) {
        if (!(i in baselines)) { left++; lastnew = i }
        if (!(i in taken)) lastold = i
    }
    if (left == 1) baselines[lastnew] = lastold
}
function connection(g,    a,m,proto,i,j,ok,good,baselines,prevrow,row,sums,delta,connect,dsend,recon,seenrecon,slots,members,h,recontext) {
    split(g, a, /[|]/); m = a[1]; proto = a[2]
    if (g in gbad) {
        conninfo = conninfo "Connection " html(mpath[m]) ": transport statistics not understood\n"
        return
    }
    ok = mountok[m] && prev["x|" g] == gconns[g]
    if (ok) transport_matches(g, gconns[g], baselines)
    for (j = 2; j <= 8; j++) sums[j] = 0
    slots = 0
    for (i = 1; i <= gconns[g]; i++) {
        split(x[g, i], row, " ")
        split((i in baselines) ? prev["x|" g "|" baselines[i]] : "", prevrow, " ")
        # A new source port can accompany a reconnect (xs_reset_srcport
        # in net/sunrpc/xprtsock.c). Retain that baseline only with an
        # advancing connect counter; a reset in either anchor is unknown.
        connect = d(row[2], prevrow[2])
        good = connect != "U" && d(row[3], prevrow[3]) != "U" &&
            number(row[1]) && number(prevrow[1]) && (row[1] == prevrow[1] || connect > 0)
        for (j = 2; j <= 8; j++) {
            if (j == 7) continue
            delta = good ? d(row[j], prevrow[j]) : "U"
            # The kernel's connect counter includes the initial connect.
            if (j == 2 && delta != "U" && delta > 0 && prevrow[j] + 0 == 0) delta--
            if (j == 2 && delta != "U") seenrecon += delta
            sums[j] = add(sums[j], delta)
        }
        slots = add(slots, number(row[7]) ? row[7] : "U")
    }
    section("nfscconn," m ",v" id(mopt[m, "vers"]) "," proto)
    gauge("conns", gconns[g]); gauge("slots", slots)
    dsend = sums[3]; recon = sums[2]
    gauge("sends", rate(dsend))
    gauge("reconnects", rate(recon))
    gauge("badxids", rate(sums[4]))
    gauge("inflight", per(sums[5], dsend)); gauge("backlog", per(sums[6], dsend)); gauge("pending", per(sums[8], dsend))
    members = ""
    for (i = 1; i <= ng; i++) {
        h = gorder[i]
        if (representative[h] == g) {
            split(h, a, /[|]/)
            members = members (members == "" ? "" : ", ") html(mpath[a[1]])
        }
    }
    conninfo = conninfo sprintf("Connection %s (%s): %d connection(s), %s sends/s, %s requests in flight, backlog %s\n",
        html(mserver[m]) " NFSv" html(mopt[m, "vers"]) " " proto, members, gconns[g],
        show(rate(dsend), "%.2f"), show(per(sums[5], dsend), "%.2f"), show(per(sums[6], dsend), "%.2f"))
    if (seenrecon > 0) {
        recontext = (recon == "U" ? "at least " : "") seenrecon
        note(reconnectcolor, "Connection to " mserver[m] " NFSv" mopt[m, "vers"] ": " recontext " reconnect(s) in the last " dt " s")
    }
}
