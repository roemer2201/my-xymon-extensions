# opkg — package update status (OpenWrt/TurrisOS)

Xymon client extension that reports whether opkg-managed packages
have updates available — the opkg counterpart of the `apt` check from
Debian's `hobbit-plugins`. Reports one status column plus NCV lines
for RRD graphing.

- **Column:** `opkg` (override with `OPKG_COLUMN`)
- **Platforms:** OpenWrt/TurrisOS (or any opkg-based system) via the
  standalone runner. Hosts without opkg (Debian/EL/FreeBSD) report
  `clear`.
- **Requires:** opkg; root when `OPKG_UPDATE=auto` (the default —
  `opkg update` writes the package lists directory), plus working
  outbound access to the configured package feeds.
- **Note:** the shipped `clientlaunch.d` snippet is **disabled by default**:
  hosts with a full Xymon client (deb/rpm/FreeBSD) have no opkg and
  the column would sit at `clear` forever. On OpenWrt/TurrisOS the
  standalone runner picks the extension up through the `TESTS` line
  in `standalone.cfg`, where it is enabled.

## What it checks

`opkg list-upgradable` is only as current as the downloaded package
lists — and on OpenWrt those live in `/tmp` (a RAM disk), so they are
gone after every reboot. The extension therefore:

1. locates the lists directory (`lists_dir` from `/etc/opkg.conf`,
   default `/var/opkg-lists`),
2. runs `opkg update` itself when the lists are missing or older than
   `OPKG_MAXAGE` hours (default 24; set `OPKG_UPDATE=never` if a
   separate cron job keeps them current). Every configured feed needs
   a readable list (`src` and `src/gz` lines in `/etc/opkg.conf` and
   `/etc/opkg/*.conf`). A signature alone does not count, and leftover
   lists from removed feeds are ignored,
3. parses `opkg list-upgradable`, which only reads the lists already
   there, and matches every upgradable package name against the
   `OPKG_CRITICAL` glob patterns. A configured feed without a list is
   named and turns the column at least yellow; the updates found in the
   other lists are still reported.

So every run evaluates the local lists, and `opkg update` runs about
once a day. The time of its last success is kept in
`$XYMONTMP/opkg.<host>.state`, because the date of the list files does
not tell: opkg downloads them with `wget`, and GNU wget (package
`wget-ssl`) gives a file the date it has on the server, which for a
release feed can be months ago. BusyBox and uclient-fetch do not.

After a failed `opkg update` the next try waits 5 minutes, then 10, 20
and so on up to `OPKG_RETRY` (60) minutes: `opkg update` always loads the
lists of all feeds, so a feed that is gone for good must not make it run
every 4 minutes.

## Colors

| Situation | Color |
|-----------|-------|
| no updates available | `green` |
| updates available | `yellow` |
| an update matches an `OPKG_CRITICAL` pattern | `red` |
| `opkg update` failed (the lists that are there are still evaluated) | at least `yellow` |
| lists stale and `OPKG_UPDATE=never` | at least `yellow` |
| no list for some of the configured feeds | at least `yellow`, no graph values |
| no list at all | `yellow`, "update status unknown" |
| `opkg list-upgradable` failed | `yellow` |
| opkg not installed | `clear` |

`red` is reserved for pending security-relevant updates; opkg has no
security/regular update classification like apt, so the `OPKG_CRITICAL`
pattern list (dropbear, *ssl*, wpad, dnsmasq, firewall, ... — see
[opkg.cfg](opkg.cfg)) stands in for it. Trim or extend it to taste.

## Configuration

Every setting is an environment variable with a built-in default and
can also be set in `$XYMONHOME/etc/my-xymon-extensions/opkg.cfg` (sourced POSIX shell; a
value set there wins over the environment). See the shipped
[opkg.cfg](opkg.cfg).

| Setting | Default | Meaning |
|---------|---------|---------|
| `OPKG_COLUMN` | `opkg` | Xymon column name |
| `OPKG_BIN` | (auto) | opkg binary; missing → `clear` |
| `OPKG_UPDATE` | `auto` | `auto`: run `opkg update` when lists are missing/stale; `never` |
| `OPKG_MAXAGE` | `24` | hours before lists count as stale; `0` = no age check |
| `OPKG_CRITICAL` | see opkg.cfg | glob patterns that turn an update red |
| `OPKG_CONF` | `/etc/opkg.conf` | parsed for `lists_dir` and feed names |
| `OPKG_CONF_DIR` | `/etc/opkg` (the `OPKG_CONF` path without `.conf`) | opkg's directory for additional `*.conf` files, read for feed names |
| `OPKG_LISTSDIR` | (auto) | package lists directory override |
| `OPKG_TIMEOUT` | `180` | seconds for `opkg update` (needs `timeout(1)`), below the 4-minute runner interval; `0` = off |
| `OPKG_RETRY` | `60` | longest wait between two tries after failed updates, in minutes; `0` = try in every run |
| `OPKG_LIFETIME` | `30` | minutes until the column turns purple without a new status; must exceed the interval of the task |

If setting `OPKG_CONF_DIR` in `opkg.cfg`, export it so the opkg command
also uses the same directory.

## Graphing (Xymon server setup)

The status text contains two machine-readable lines, hidden inside an
HTML comment (the NCV parser still sees them):

```
updates : 3
critical : 1
```

Plain NCV on the server turns them into one `opkg.rrd` per host with
two datasets. The needed configuration is shipped as ready-made
drop-in files in [`server/`](server/) — copy
`server/xymonserver.d/opkg.cfg` into the server's `xymonserver.d/` and
`server/graphs.d/opkg.cfg` into its `graphs.d/`, then restart Xymon.
See [server/README.md](server/README.md).

## OpenWrt / TurrisOS

Runs through the standalone runner (see
[standalone/README.md](../../standalone/README.md)), scheduled by cron
**as root** (the default `OPKG_UPDATE=auto` writes the lists
directory):

```
*/4 * * * * /usr/lib/xymon-standalone/xymon-run.sh all
```

The extension itself is cheap; `opkg update` only actually runs when
the lists are missing or older than `OPKG_MAXAGE` hours, so a 4-minute
runner interval does not hammer the package feeds.

With `OPKG_UPDATE=never` only the file dates are known. If the cron job
that runs `opkg update` uses GNU wget, let it `touch` the lists
afterwards (`opkg update && touch /var/opkg-lists/*`) or set
`OPKG_MAXAGE=0`; otherwise they are reported as too old.

Dry run on the router: `/usr/lib/xymon-standalone/xymon-run.sh -n opkg`

**TurrisOS note:** Turris OS manages system upgrades through
updater-ng (`pkgupdate`), not opkg. `opkg list-upgradable` still works
and is what this extension reports; pending updater-ng approvals or
updater failures are not covered (yet).

**Portability note:** the staleness check relies on BusyBox
`date -d @epoch` and `find -newer` (`FEATURE_FIND_NEWER`), both enabled
in current OpenWrt/TurrisOS builds. If either is unavailable the check
degrades safely to "stale" (i.e. `opkg update` runs).
