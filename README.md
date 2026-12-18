# smbsearch

Instant **filename** search for a Samba/SMB share hosted on Linux, queried from macOS.

SMB has no server-side search and no change journal, so the only way to get
Everything-like speed is to index the names where the files actually live and
query that index. `smbsearch` runs on the server, keeps a SQLite FTS5 index in
sync with `inotify`, and answers HTTP queries in single-digit milliseconds.

```
Fav.app (⌥⌘Space)  ─── /snapshot (16 MB gz, once) ──┐
   │ replica in RAM   ◀── /changes?since=N (2 s poll) ─┤
   │ queries locally                                   │
fav (CLI)          ──┐                                 ├─▶  smbsearch
browser            ──┼────────── /search ──────────────┘    (python3 + sqlite3
                     ┘                                       + inotify)
                                                              │ /mnt/data
                                                              ▼
                                             index.db (trigram FTS5 + char FTS5)
                                             journal  (append-only change log)
```

Measured on a 937k-entry share (Ubuntu 26.04, 12-core box, 7.9 TiB):

| | |
|---|---|
| Full index build | 21 s |
| Query `report` / `pdf` (server) | 2 – 3 ms |
| Query 1–2 char CJK (`报告`) (server) | 0.6 – 1.3 ms |
| Query with suffix `2024$` (server) | ~68 ms (full scan, rare) |
| Query, `fav` on the Mac (HTTP) | 15 – 45 ms |
| **Query in Fav.app (local replica, no limit)** | **13 – 30 ms substring; 20 – 75 ms filters/boolean; 140 – 320 ms regex** |
| Replica snapshot over the network | 16 MB gz, **~2 s** on LAN (raw 43 MB) |
| Replica warm start from disk cache | ~200 ms, then deltas only |
| `report` = 516 hits, `a` = 540,969 hits | 13 ms / 30 ms, exact counts |
| Sort 540k hits by Name / Path / Size / Date | 140 ms / 220 ms / 90 ms / 60 ms |
| New file visible (server: inotify → journal) | **0.5 – 5 ms** |
| New file visible in Fav.app | ≤ 2 s idle, **≤ 0.5 s while typing**, instant on ⌥⌘Space |
| New file visible (dir without a watch, budget exhausted) | ≤ 10 s (0 such dirs here now) |
| Rename / delete visible | same as create |

## Server install (systemd system service)

On the server, as root:

```sh
git clone --depth 1 https://github.com/zenrabbit007/fav.git ~/fav
sudo ~/fav/server/install.sh
```

The script is idempotent: run it again after `git pull` to upgrade. It prints
the URL, the certificate fingerprint and the token the clients need, and leaves
this layout behind:

| Path | What |
|---|---|
| `/opt/smbsearch/smbsearch.py` | the service (replaced on upgrade) |
| `/var/lib/smbsearch/index.db` | the index, owned by the run user |
| `/etc/smbsearch/env` | `SMBSEARCH_TOKEN=…` and `SMBSEARCH_CERT_SHA256=…`, mode 0600 |
| `/etc/smbsearch/tls/` | self-signed certificate and key |
| `/etc/smbsearch/install.conf` | the options used, so a bare re-run repeats them |
| `/etc/systemd/system/smbsearch.service` | the unit, from `server/smbsearch.service` |
| `<root>/.fav/server.json` | the same parameters on the share, for client detection |

Options (all remembered in `install.conf`):

```sh
sudo ./server/install.sh --root /mnt/data \
    --port 8737 --host 0.0.0.0 --user smbsearch --san DNS:fileserver,IP:192.168.1.10
```

- `--root` is the one tree that gets indexed; `smb.conf` is never read.
- `--map SERVER:CLIENT` rewrites paths in `/search` replies, for a browser or
  script that expects the mounted path. It is off by default because the mount
  point belongs to the client, not the server: Fav.app and the `fav` CLI take
  `server_path` and rewrite it with their own mount point.
- `--user` defaults to whoever ran `sudo` — the share owner usually has the
  permissions to read it.
- `--san` adds names/addresses to a newly generated certificate. Every name and
  address a client uses should be listed.

```sh
sudo ./server/install.sh --uninstall   # stop and remove, keep the index
sudo ./server/install.sh --purge       # remove the index too
```

The unit starts at boot (`WantedBy=multi-user.target`), runs as the share owner,
and is confined: `ProtectSystem=strict`, `ProtectHome=yes`, `NoNewPrivileges`,
and the index directory as the only writable path, with the share mounted
read-only for the service.

### Upgrading from the per-user service

An existing `systemctl --user smbsearch` is handled by the installer: the user
unit is disabled and moved to `smbsearch.service.disabled`, and the certificate,
token and index are copied into the new locations first. Because the
certificate is reused, a client that pins its fingerprint keeps working without
touching its settings.

### inotify budget

One watch per directory needs more than Ubuntu's default (155,354 watches are
shared per user, and Jellyfin/Immich already hold ~90k):

```sh
echo 'fs.inotify.max_user_watches=524288' | sudo tee /etc/sysctl.d/60-inotify.conf
sudo sysctl --system
```

Without it the service still works — it falls back to 10 s mtime polling for the
directories it could not watch (`polled_dirs` in `/health`).

### TLS and the token

TLS is on by default: the installer generates a self-signed certificate and
records its SHA-256, which is the value clients pin, so no CA and no keychain
install is involved. The fingerprint is written to `/etc/smbsearch/env` next to
the token (and logged at startup), so setting up a client needs one `cat`.
`--no-tls` serves plain HTTP for a loopback-only setup.

```sh
sudo systemctl status smbsearch
sudo cat /etc/smbsearch/env          # SMBSEARCH_TOKEN=… SMBSEARCH_CERT_SHA256=…
sudo journalctl -u smbsearch -n 20 | grep -E "listening|sha256"
```

The value survives upgrades: a certificate is never regenerated while it
exists, so re-running the installer writes the same fingerprint. If you delete
the certificate, the new one has a different fingerprint and every client's pin
has to be updated.

Every route except `/` requires `X-Token`; without it the server answers
`403 {"error": "forbidden"}`. A token in the query string is **not** accepted —
it would end up in URLs and logs.

The unit listens on `0.0.0.0:8737` — LAN, any VPN interface, and the server
itself:

```sh
ss -ltn | grep 8737                        # 0.0.0.0:8737
curl -s --cacert /etc/smbsearch/tls/fav-nas.crt \
     -H "X-Token: $SMBSEARCH_TOKEN" https://127.0.0.1:8737/health
```

Pass `--host <address>` if you want to narrow the listener to one interface
(e.g. `--host 127.0.0.1` behind a tunnel). That is a network convenience, not
authentication — see **Exposure** below.

### Detecting the server from the share

The installer also publishes the same parameters on the share, so a Mac that
can mount it needs nothing typed by hand:

```
/mnt/data/.fav/server.json     root:root 0644, directory root:root 0555
{"version":1,"port":8737,"tls":true,"token":"…","pin":"…",
 "root":"/mnt/data","mac_root":"","updated":…}
```

`Detect from share` in the app reads it, adopts port, TLS, token, pin and index
root, then confirms with `/health`. The file is written by the installer and
removed by `--uninstall`; re-running the installer rewrites it, so `--new-token`
and a regenerated certificate reach clients on the next detect.

Three things worth knowing:

- **The file carries the token.** That is deliberate: the mounted share is the
  only authenticated channel the two machines share before anything is
  configured, so the SMB login is what authorises the bootstrap. It gives
  nobody access they did not already have — anyone who can read `.fav/server.json`
  can read the whole share — while hosts that cannot mount the share still need
  the token to reach the port.
- **The pin arrives in band**, so the anchor is the SMB session (credentials,
  SMB3 signing/encryption) rather than a fingerprint you copied by hand. If you
  want out-of-band pinning, delete `"pin"` from the file and paste it once from
  `/etc/smbsearch/env`; everything else still detects.
- **It is not indexed.** `<root>/.fav` is skipped by the scanner, the watcher and
  the live event path, so it never appears in results or in a client's replica.

The directory is root-owned and read-only for SMB users, so a client cannot
edit what another client will detect; the file has no `host` field because the
name the share is mounted under is the one that just worked.

The caption under the mount point says which of the two happened — what was
adopted, or why nothing was (`no .fav/server.json on the share`, an unreadable
volume, a malformed file) — so a rejected token is not mistaken for a silent
detect. A whole file that is missing right after the installer wrote it can
still be served from the SMB client's directory cache; `ls <share>/.fav` or
remounting clears it.

## macOS app (Fav)

Native SwiftUI/AppKit app that runs as a **normal Mac app** — Dock icon, standard
menu bar (Fav / File / Edit / Window), a normal resizable window with traffic lights, and
⌥⌘Space from anywhere. Closing the window hides it and keeps the app (and the
hotkey) alive; clicking the Dock icon reopens it.

```sh
cd macapp && ./make-app.sh
rm -rf ~/Applications/Fav.app && cp -R build/Fav.app ~/Applications/
open ~/Applications/Fav.app
```

To have it running (and the hotkey live) from login, install the agent. The
agent passes `--background`, so it starts without a window; every other launch —
Dock icon, `open`, Finder — shows the window straight away.

```sh
sed "s|__APP__|$HOME/Applications/Fav.app|" macapp/com.max.fav.plist \
  > ~/Library/LaunchAgents/com.max.fav.plist
launchctl bootout gui/$(id -u)/com.max.fav 2>/dev/null
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.max.fav.plist
```

### Installing on another Mac

There is no installer — `Fav.app` is a 1.2 MB bundle, and "installing" is
copying it to `~/Applications`. Three routes, all without an Apple ID:

```sh
# 1. build it there (needs `xcode-select --install`, ~10 s, no network)
git clone https://github.com/zenrabbit007/fav.git ~/smb-search
cd ~/smb-search/macapp && ./install-app.sh      # build + install + login agent

# 2. or copy the built bundle (rsync/scp add no quarantine flag)
rsync -a --delete macapp/build/Fav.app/ mini:~/Applications/Fav.app/

# 3. or make a drag-to-install disk image
macapp/make-dmg.sh                              # build/Fav.dmg, 804 KB
```

Settings migrate in two files, so the new Mac needs no typing:

```sh
defaults export com.max.fav ~/fav-settings.plist   # on the old Mac
# copy that file over, then on the new Mac:
defaults import com.max.fav ~/fav-settings.plist
```

The token lives in `~/Library/Application Support/Fav/token` (mode `0600`);
copy it to the same path, or paste it into Settings ▸ Server and let the app
write it. `sudo cat /etc/smbsearch/env` on the server prints both
`SMBSEARCH_TOKEN=` and `SMBSEARCH_CERT_SHA256=`.

**Signing.** Builds are ad-hoc signed (`codesign -s -`), which is all an app
built on that Mac needs on Apple Silicon; no developer account, no
notarisation. Two consequences:

- a copy that arrives with `com.apple.quarantine` (AirDrop, browser, DMG) is
  **rejected** by Gatekeeper — `spctl -a build/Fav.app` says `rejected`. Either
  `xattr -dr com.apple.quarantine /Applications/Fav.app`, or right-click ▸ Open
  once;
- handing it to someone else, or shipping a DMG that opens silently, needs a
  Developer ID and notarisation, which needs a paid Apple Developer Program
  membership:

  ```sh
  codesign --force --options runtime --sign "Developer ID Application: NAME (TEAM)" build/Fav.app
  xcrun notarytool submit build/Fav.dmg --keychain-profile fav --wait
  xcrun stapler staple build/Fav.dmg
  ```

The binary is `arm64` only (`Format=app bundle with Mach-O thin (arm64)`), so it
runs on any Apple Silicon Mac, M4 mini included; on an Intel Mac build it there
instead.

### Keeping the share mounted

macOS treats an SMB share as a network filesystem and handles a dead session
badly in two different ways. Usually it ejects the mount, and nothing remounts
it. Worse, it sometimes leaves the mount behind in a dead state, and then every
process that touches it — Finder included — blocks in the kernel for up to
`kern_hard_deadtimer`, **600 seconds** by default. That is the "Finder hung"
beachball: the problem is not in Finder, so quitting Finder does not help while
the dead mount is still there.

`com.max.smbmount` is a single agent that handles both cases:

- it probes the mounted share with a call that really reaches the server
  (`xattr`; `stat`, `readdir` and `statfs` are answered from smbfs's cache, so a
  wedged share looks perfectly healthy to them). A mount that fails two probes
  in a row is force-unmounted, which releases Finder immediately;
- a missing mount is re-created through Finder with the password handed over in
  the URL, so it never stops to ask;
- only one attempt can run at a time, and failed attempts back off for ten
  minutes, so a server that is away cannot build up a queue of Finder mount
  requests — that queue is the other way a broken share freezes Finder.

It is woken by reachability: `smbmountd.sh` keeps a `scutil -W -r <host>` stream
open and runs the check the moment the network changes, so coming back from a
Wi-Fi drop is noticed in seconds. There is no separate timer job — the same read
that waits for the next event gives up after 60 seconds of silence and runs the
check anyway.

That quiet timeout is what covers a session that dies while the network stays
put: a rebooted server keeps its route, a wedged session keeps its volume, and
no reachability event is ever emitted. Without it the share would wait for the
next network change or login. A beat on a healthy mount costs one `xattr` round
trip, so the whole cost is one small request a minute and the worst case
recovery is one beat.

It writes `/tmp/smbmount.log` only when it acts, and refuses to mount over a
non-empty directory. `smbmount.sh` on its own is still a plain one-shot command:
the agent just runs it in a loop.

Credentials: Finder's own Keychain lookup is what pops the password dialog after
a drop, and `mount_smbfs -N` does not read the Keychain at all (it only reuses a
session that is still alive). So the installer asks for the SMB password once,
in the terminal, and stores it in a Keychain item of its own,
`com.max.fav.smb`, which the agent then reads without a prompt. It has to be a
separate item: Finder rewrites the item it saved for the server on every mount,
and the rewritten item no longer trusts `security`, so the agent would block on a
modal prompt instead of remounting. The password appears in `open`'s argument
for a few milliseconds; move the share to a dedicated key and rotate it if that
matters.

```sh
macapp/install-smbmount.sh                                      # the SMB share already mounted
macapp/install-smbmount.sh smb://user@fileserver/photos         # mount point /Volumes/photos
macapp/install-smbmount.sh smb://user@fileserver/photos /Volumes/media  # explicit mount point
macapp/install-smbmount.sh --uninstall                          # stop watching, remove the agent
```

With no arguments it adopts whatever SMB share is mounted right now — URL and
mount point both — and refuses with the list to choose from when none or several
are mounted. The installer prints what it found, copies the scripts to
`~/Library/Application Support/Fav/`, writes the agent with those values baked
in, and loads it. It is idempotent — run it again to change the share, the
password, or reinstall.

Check on it without changing anything:

```sh
"$HOME/Library/Application Support/Fav/smbmount.sh" smb://user@fileserver/data /Volumes/data --status
```

If Finder is already stuck on a dead share, either wait for the agent (at most a
minute) or release it by hand:

```sh
diskutil unmount force /Volumes/data
```

For a share that is reached over a flaky link, you can also make every SMB mount
soft, so a wedged call fails in about 30 s instead of 600 s even when the agent
is not running: add `soft=yes` under `[default]` in `/etc/nsmb.conf` (root). The
trade-off is that writes during an outage fail instead of waiting.

**On another Mac**: clone the repo and run `macapp/install-smbmount.sh` — with
no argument it adopts the share that is mounted there. It prompts for the SMB
password once and stores it in that Mac's Keychain; nothing else to do.

The alternatives are `autofs` (`/etc/auto_master`, root-only, plaintext password
in a map file, mounts outside `/Volumes`) and a third-party watcher such as
AutoMounter. Neither is needed here.

### Search from a folder in Finder

Right-click a folder → **Quick Actions → Search in Fav**. The app comes forward
with the query prefilled, and you keep typing to narrow inside that folder.
The source filter follows the folder: a folder on the SMB mount gets
`smb: in:"drivers/tools" ` (mount-relative scope), while a local folder gets
its full local path such as `local: in:"/Users/you/Downloads" `. That keeps
the two sources from mixing even when both have a folder with the same name.

The item is declared in `Info.plist` (`NSServices`, folder-only, Finder-only) and
the app registers itself as the services provider at launch. It appears under
**Quick Actions** / **Services**, not at the top level of the context menu —
that placement needs a Finder Sync extension. If it is missing, enable it in
System Settings → Keyboard → Keyboard Shortcuts → Services; a fresh install may
need one log out/in for Launch Services to pick it up.

The Dock icon is drawn by [`make-icon.swift`](macapp/make-icon.swift) — a white
magnifier with a lightning bolt on a sunset gradient, centred on the Big Sur
icon grid. [`make-icon.sh`](macapp/make-icon.sh) renders the 1024 px master,
expands it into an `.iconset`, and writes `AppIcon.icns`, which `make-app.sh`
copies into the bundle. Edit the drawing code and rebuild — no SVG rasteriser
or Inkscape needed.

Settings → **Server** holds the host, port, `Use TLS`, the certificate SHA-256
to pin, and the token. **Show** reveals the token, **Clear** removes it, and
emptying the field by hand does not delete the stored value. The value itself
comes from the server (`/etc/smbsearch/env`, printed by `install.sh`), not from the app.

The token is kept in `~/Library/Application Support/Fav/token`, mode `0600` —
not in `UserDefaults`, and deliberately **not in the Keychain**. The security
framework binds a keychain item to the code identity that created it, and
`make-app.sh` signs ad-hoc, so every rebuild is a new identity: macOS asks for
access, the launchd-started app cannot answer, and its requests silently go out
without `X-Token`. The file has the same exposure to a local process as a
keychain item you have already allowed, but it never prompts and never gets
invalidated. `--selftest` prints `token: 44 chars` or `token: none`, so a 403 is
one line away from an explanation.

The fingerprint is the value the server logs at startup; with it the
self-signed certificate needs no keychain install, and a wrong pin fails the
connection instead of silently trusting it. Leave the fingerprint empty to fall
back to normal system trust.

### Result list: copy, cut, paste, Quick Look

The list behaves like a Finder window:

| Key | Action |
| --- | --- |
| `⌘C` | puts the selected **files** on the pasteboard (real file URLs), so `⌘V` in Finder or any other app pastes copies |
| `⌘V` | copies whatever the pasteboard holds into the selected folder result (a file result pastes into its own folder) |
| `⌥⌘V` | *Move Item Here* — moves what was copied into the selected folder |
| `Space` | Quick Look; `Space` again or `Esc` closes it, `↑`/`↓` step through the selection |
| `⌘Y` | Quick Look from the menu |
| `⌘A` | select every match |
| `⌘O` / `⌘R` / `⌘↩` / `⌥⌘C` | open / reveal in Finder / reveal / copy path |
| `⌘⌫` | Move to Trash (`trashItem`), with a permanent-delete confirmation when the share has no trash |
| drag a row | drag the file out to Finder or another app (needs the share mounted) |
| click a column header | sort by Name, Path, Size or Date Modified; click again to reverse |

The result list is a native single-line `NSTableView` — Name, Path, Size and
Date Modified columns, resizable and persisted. Sorting compares plain
lower-cased bytes (no natural sort). Multi-select works with `⌘`-click,
`⇧`-click, `⇧↑`/`⇧↓`, and the status bar shows how many rows are selected;
`⌥⌘C` copies every selected path, one per line. `⌘C` needs the share mounted at
the configured Mac root — when it is not, the paths are copied as text instead
and the status bar says so.

Two caveats worth knowing:

- **There is no file "cut"**, exactly like Finder: macOS has no public "this
  pasteboard entry is a cut, move it" flavour, so moving is `⌘C` then `⌥⌘V`
  (*Edit ▸ Move Item Here*), which is a rename on the share and therefore
  instant. A paste in Finder always copies — that is Finder's rule, not Fav's.
  `⌘X` stays a text-editing shortcut and does nothing in the result list.
- **Quick Look reads the real file** through the SMB mount, exactly like Finder
  would, so a share that is not mounted gets a status-bar message instead of a
  preview.

### Local Mac index (opt-in)

Local indexing is off by default; enable roots in **Settings ▸ Local Mac index**:

- Home folder (`~`)
- `/Applications`
- Local external volumes under `/Volumes` (network mounts such as the SMB share are never picked up here — the share index covers them)
- Whole system disk (`/`)

The indexer runs inside Fav while it is open: a filesystem scan builds a
`FAVSNAP2` snapshot in `~/Library/Application Support/Fav/local.snap`, the same
`Replica` engine answers searches, and an **FSEvents** stream (`0.4 s` latency)
reconciles changed directories — including newly created directory trees and
removals — through the same `apply` path the server journal uses. The cache is
saved five seconds after changes, paired with the FSEvents event id so a
restart replays whatever happened while Fav was closed; dropped FSEvents
history triggers a background rebuild. Changing the root selection rebuilds the
index.

Local and share results are **merged** in one list. The **Source** column shows
`Local` (teal) or `SMB`, and the same label is sortable. Narrow a query with:

| Token | Meaning |
|---|---|
| `local:` | local Mac entries only (`!smb:` is equivalent) |
| `smb:` | SMB share entries only (`!local:` is equivalent) |
| `local: smb:` | impossible — no results |

Heavy/system folders are excluded by default: `~/Library/Caches`,
`~/Library/Developer`, `~/Library/Logs`, `~/Library/Application Support/Fav`
(Fav's own cache, so saving the index never re-triggers it), `.git`,
`node_modules`, `.venv`, `__pycache__`, Time Machine (`Backups.backupdb`,
`.MobileBackups`), `.DS_Store`, `/System`, `/private/var/{vm,folders,db,log,tmp}`,
`/private/tmp`, `/dev`, `/net`, `/home`, `/cores`, `/Library/Caches`; a
whole-disk scan skips `/Volumes` (external volumes are indexed separately when
selected).

Local index changes are debounced and only refresh the result list when hits
actually change — background writes elsewhere on disk do not reload the table
or move the selection.

macOS privacy controls apply: Pages/Documents/Desktop/Downloads trigger a
one-time consent prompt, and protected locations (Mail, Messages, Safari data,
other apps' containers) need **Full Disk Access** for Fav in System Settings →
Privacy & Security. Folders that cannot be read are skipped and counted in the
status bar (`local 524,808 · 496 skipped · watching` on this Mac with Home and
/Applications: ~15 s first build, 25 MB cache, 496 folders skipped).

### No result limit, and why it is instant

`Fav.app` does not query the server per keystroke: it searches the local replica
on every keystroke. On launch it downloads the whole index as a compact blob —
`(id, parent id, name, is_dir, size, mtime_ns)` for every entry, 43 MB raw /
16 MB gzip — and keeps it in RAM:

- **no paths**: paths are rebuilt from parent ids on demand, so the blob stays
  much smaller than a list of full paths, and a directory rename stays a single
  row.
- **metadata**: size and mtime travel with each entry, which is what makes the
  Size/Date columns, column sorting and `size:`/`dm:` queries local and instant.
- **two arenas** (lower-cased for matching, original for display), kept dense in
  slot order, so a plain query is one `memmem` pass over ~20 MB: ~13–30 ms while
  typing, and no search index at all. Queries with wildcards, filters, boolean
  terms or `case:` make one full scan with per-entry checks (~20–75 ms); `regex:`
  compiles a POSIX extended regex and costs ~150–320 ms on 937k names.
- **results are ids**, not strings: a 540,969-match query costs 2 MB of
  `[UInt32]`, and the list view materialises only visible rows — hence no
  200-result cap anywhere.
- **stays current** via a server-side `journal` table: `/changes?since=<seq>`
  returns `a`/`u`/`d` ops (a few dozen bytes each, written in the same
  transaction as the index update). The poll is **adaptive**: 0.5 s while you
  are typing, 2 s with the window open, 30 s while it is hidden — and showing
  the window (⌥⌘Space) syncs immediately, so you never look at stale results.
  A rebuild issues a new `generation` id, and the client silently re-fetches
  the snapshot.
- **columns and sorting** live in a native `NSTableView`; sorting is done on the
  library queue (plain byte order), never on the main thread.
- cache lives in `~/Library/Application Support/Fav/`; if the NAS is unreachable
  the app still searches the last known state.

Costs: ~100 MB resident (43 MB snapshot data plus the two name arenas and
replica slots), and the local matcher has to agree with the server's SQL matcher
— `--libtest` compares both on a fixed query set (currently 61 queries, all
exact).

It is registered to start at login via
`~/Library/LaunchAgents/com.max.fav.plist`; remove that file + `launchctl bootout
gui/$(id -u) ~/Library/LaunchAgents/com.max.fav.plist` to stop that.

| Interaction | Action |
|---|---|
| ⌥⌘Space | show/hide the search window (system-wide, no permissions needed) |
| ⌘, | Settings (also in the Fav menu) |
| ⌘? | Help ▸ Search Syntax, Filters & Shortcuts (also lists every shortcut) |
| ⌘W / ⌘M / ⌘Q | close (hides) / minimize / quit |
| type | live search on every keystroke (no debounce; the latest query wins if a scan is still running) |
| ⌘C / ⌘V / ⌘X / ⌘A / ⌘Z | normal text editing (standard Edit menu) |
| double-click / ⏎ | open the file |
| ⌘R / ⌘↩ | reveal in Finder |
| ⌘⌫ | move selection to Trash (confirms permanent delete when unsupported) |
| context menu | Open, Quick Look, Reveal in Finder, Copy, Paste, Move Into, Copy Path, Move to Trash |
| drag | drag results out to Finder or other apps |
| Esc | hide the window (with the list focused, typing goes back to the search field) |

**Share to index** (Settings): the mount point is editable and has a `Choose…`
picker. `Detect from share` reads the volume's remount URL (`smb://user@fileserver/data`)
to fill host, SMB URL and mount path, adopts the token, certificate pin, port and
index root from `<share>/.fav/server.json` when the server published it, then
calls `/health` and adopts the root reported there — so `/mnt/data`, the token
and the fingerprint never have to be typed. **Host** takes any
address that reaches the NAS — a LAN name (`fileserver`), a LAN IP, a VPN hostname
or MagicDNS name when you are away. ATS exceptions for local networking and
`*.ts.net` are already in `Info.plist`.

Useful flags: `--query <text>` (prefill), `--selftest <text>` (HTTP check, prints
JSON, no UI), `--snapshot <file.png>` / `--snapshot-settings <file.png>` (render
a window to PNG and exit), `--copytest` (verifies ⌘C/⌘V through the menu),
`--libtest` (local vs server match counts), `--bench <query>... [n]` (raw scan
times), `--synctest <query> <seconds>` (watch a query while the share changes),
`--keytest` (arrow-key navigation through the result list), `--pacetest`
(0.5 s / 2 s / 30 s polling transitions), `--qtest <snapshot> <query>...`
(run queries against a snapshot file with no server) and `--qsort <snapshot>
<query>` (time each column sort), `--sorttest` (drive the table's
sort delegate for every column, including merged local + share hits), and
`--idletest` (with local indexing on: no idle hit-list reloads, plus live
add/remove detection).

The first request may trigger macOS's "local network" permission prompt — allow
it, or the app cannot reach the NAS.

## macOS CLI client

```sh
install -m 755 client/fav ~/bin/fav      # add ~/bin to PATH if needed
```

```sh
fav report                  # matches, one path per line
fav -c pdf                  # exact count (server-side count(*))
fav -o 'ext:mkv 2023'       # open the first hit
fav -r '^IMG'               # reveal it in Finder
fav -j 'is:dir backup'      # raw JSON (name, path, server_path, dir)
fav -n 500 report | fzf     # interactive pick
```

Environment overrides: `SMBSEARCH_HOST` (fileserver), `SMBSEARCH_PORT` (8737),
`SMBSEARCH_SCHEME` (https), `SMBSEARCH_CERT` (paths to the NAS certificate for
`curl --cacert`; the self-signed one is accepted when unset),
`SMBSEARCH_MAC_ROOT` (`/Volumes/data`) and `SMBSEARCH_SERVER_ROOT` (`/mnt/data`)
— results come back as server paths and are rewritten here,
`SMBSEARCH_SHARE` (`smb://user@fileserver/data`), `SMBSEARCH_LIMIT` (50),
`SMBSEARCH_TOKEN`.

Query syntax (the app, the CLI and the server share one grammar):

| Token | Meaning |
|---|---|
| `a b` | implicit AND — both terms must match |
| `a \| b` | OR |
| `!draft` | NOT — exclude matches (works with filters too, e.g. `!ext:pdf`) |
| `report` | case-insensitive substring, anywhere in the name |
| `^report` / `report$` | prefix / suffix |
| `*.pdf`, `IMG_?` | wildcard match over the whole name (`*` any run, `?` one byte) |
| `"annual report.pdf"` | exact whole-name match (quotes keep spaces together) |
| `ext:pdf;docx` | one or more extensions |
| `audio:` `video:` `pic:` `doc:` `exe:` `folder:` | built-in categories (`folder:` = directories) |
| `is:dir`, `is:file` | type |
| `in:folder`, `path:folder` | entries whose directory path contains `folder` |
| `projects/ report`, `projects/report` | slash shorthand: folder scope plus optional name term |
| `size:>100mb`, `size:<1kb`, `size:=500` | size comparison (b/kb/mb/gb/tb, 1024-based) |
| `dm:today` `yesterday` `thisweek` `lastweek` `thismonth` `lastmonth` `thisyear` | modification date ranges (local time, weeks start Monday) |
| `dm:>2026-01-01`, `dm:2026-12-17` | date comparison / exact day |
| `regex:^report.*pdf`, `regex:"foo bar"` | POSIX extended regular expression over the name |
| `case:` / `case:off` / `case:REPORT` | switch to case-sensitive matching (`case:REPORT` also searches `REPORT`) |
| `local:` / `smb:` | source filter for the merged list, matching the Source column (`!local:` = `smb:`, `!smb:` = `local:`) |

`in:`/`path:` and slash terms match the **directory** part of the path, so
`projects/` selects that subtree on both the server and the local replica. An
absolute path is accepted and made relative first: `in:/Volumes/data/photo` and
`in:/mnt/data/photo` both mean `in:photo`. A query may be a scope alone.

A small browser page is served at `/`; it sends no token, so it only works when
the server runs without one.

Scoped queries cost a little more: the replica walks the directory tree once per
new scope (~20 ms for 70k directories, cached per scope and index generation),
then each keystroke is a normal 2–20 ms scan with a bit test.

## HTTP API

All endpoints accept `GET` and require the `X-Token` header once a token is
configured; over `--tls-cert` the request must also pass certificate validation
(a client that pins the fingerprint does not consult the system trust store).

| Endpoint | Purpose |
|---|---|
| `GET /search?q=&limit=&total=1` | server-side search; `total=1` adds the exact match count |
| `GET /snapshot` | whole index as `FAVSNAP2` binary (gzip), for client replicas |
| `GET /changes?since=&generation=` | journal tail; `409` means "take a new snapshot" |
| `GET /health` | counts, build age, `generation`, `seq`, watcher stats |
| `GET /` | small browser page |

Snapshot record layout: `u32 id, u32 parent_id, u16 name_len, u8 is_dir,
u64 size, u64 mtime_ns` + UTF-8 name, ordered by id, preceded by `FAVSNAP2` +
`u32 header_len` + JSON header (`generation`, `seq`, `count`, `root`). Entry ids
are dense and stable within a generation, which is what lets the client index
arrays by id. `/changes` ops carry `size` and `mtime_ns` the same way.

## How it works

- **Build**: walks the tree, bulk-loads `entries`, then one
  `INSERT INTO names(names) VALUES ('rebuild')` to build the trigram index
  (~15 s for 937k rows). The database is built in `index.db.new` and swapped in
  with `os.replace`, so readers never see a partial index.
- **Live updates**: one inotify watch per directory (no polling), events applied
  in batched transactions. Renames are handled as delete + rescan of the new path.
- **Fallback**: inotify watches are a per-user budget shared with other apps
  (Jellyfin alone can hold ~70k). Directories we cannot watch are tracked by
  directory mtime and re-scanned every 10 s (`SMBSEARCH_POLL_SECONDS`), and they
  are promoted back to real watches when the budget frees up. With
  `fs.inotify.max_user_watches=524288` this share has **0 polled directories**
  (70,072/70,072 watched), so every change is journaled within a few ms.
- **Queries**: every term picks its cheapest index — ≥3 characters use the
  trigram index (~2 ms), 1–2 character non-ASCII terms (typical for CJK, e.g.
  `报告`) use a character-level FTS5 index over non-ASCII names (~1 ms), and
  anchored (`^`, `$`) or very short ASCII terms use `LIKE`. Trigram cannot match
  fewer than 3 characters, which is why the character index exists.
- **Reconcile**: full rebuild on startup if the index is older than 10 minutes,
  every 24 h (`--reconcile-hours`), and after an inotify queue overflow.
- **Change log**: every `put`/`delete` also appends to `journal(seq, op, eid,
  pid, name, dir, size, mtime_ns)` in the same transaction. File writes and
  attribute changes (`IN_CLOSE_WRITE`, `IN_ATTRIB`) refresh size/mtime in place;
  polled directories compare size/mtime as well as the name. `pid` is the parent *id*, captured
  while the row is written — resolving it later would fail once the parent is
  deleted, and clients rebuild paths from it. Subtree deletes of more than 50
  rows log a single op (clients drop the subtree by parent id). The log is
  pruned to the newest 200k rows; a client that falls behind it resnapshots.

## Operations

```sh
sudo systemctl restart smbsearch           # rebuild if older than 10 min
sudo rm /var/lib/smbsearch/index.db*       # force a full rebuild on next start
sudo journalctl -u smbsearch -f            # follow the log
```

`/health` reports `entries`, `watched_dirs`, `polled_dirs`, `build_seconds`,
`errors`, `last_build_s_ago`, `generation`, `seq`, and a `polled_sample` of the
directories currently on the polling fallback.

## Notes and limits

- **Names + size/mtime, no content** — the index stores name, type, size and
  modification time (directory size is 0); file contents are not indexed. The
  metadata adds 16 bytes per entry to the snapshot and replica.
- **Stale ≤ 10 s** for the polled minority of directories; sub-second elsewhere.
- **Exposure**: with `--tls-cert` plus a token, the API is encrypted and gated:
  a LAN device without the token gets `403`, and a passive sniffer sees
  ciphertext (the query strings contain the filenames you search for). Without
  either flag the service is an open, plaintext listing of every name on the
  share. `--host` narrows the listener but is not authentication.
- **What the token does not do**: it is one pre-shared secret shared by all your
  clients. It cannot be revoked per device, and anyone who obtains it (a proxy
  log, a debug `curl`, a screenshot) can query until you rotate it — regenerate
  `env`, restart, and update the clients.
- The service runs as the share owner (`pi`), with `ProtectSystem=strict` and
  `/mnt/data` read-only.
