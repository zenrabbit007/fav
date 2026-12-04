#!/usr/bin/env python3
"""smbsearch - real-time filename index for a local tree, served over HTTP.

Watches a directory tree with inotify and keeps a SQLite FTS5 index of base
names, so clients (Macs over SMB, scripts, browsers) can search instantly
without walking the share.

Usage:
    smbsearch.py --root /mnt/data --db ~/smbsearch/index.db --port 8737
"""

from __future__ import annotations

import argparse
import ctypes
import hashlib
import hmac
import json
import os
import re
import select
import gzip
import signal
import sqlite3
import ssl
import stat
import struct
import sys
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

VERSION = "1.1"

# ---------------------------------------------------------------- inotify ---

IN_CREATE = 0x00000100
IN_DELETE = 0x00000200
IN_MOVED_FROM = 0x00000040
IN_MOVED_TO = 0x00000080
IN_DELETE_SELF = 0x00000400
IN_MOVE_SELF = 0x00000800
IN_IGNORED = 0x00008000
IN_Q_OVERFLOW = 0x00004000
IN_ONLYDIR = 0x01000000
IN_DONT_FOLLOW = 0x02000000

WATCH_MASK = (
    IN_CREATE
    | IN_DELETE
    | IN_MOVED_FROM
    | IN_MOVED_TO
    | IN_DELETE_SELF
    | IN_MOVE_SELF
    | IN_ONLYDIR
    | IN_DONT_FOLLOW
)

_libc = ctypes.CDLL(None, use_errno=True)
_libc.inotify_init1.argtypes = [ctypes.c_int]
_libc.inotify_init1.restype = ctypes.c_int
_libc.inotify_add_watch.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_uint32]
_libc.inotify_add_watch.restype = ctypes.c_int
_libc.inotify_rm_watch.argtypes = [ctypes.c_int, ctypes.c_int]
_libc.inotify_rm_watch.restype = ctypes.c_int

EVENT_HEADER = struct.Struct("iIII")

# ----------------------------------------------------------------- schema ---

SCHEMA = """
CREATE TABLE IF NOT EXISTS meta (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS entries (
    id      INTEGER PRIMARY KEY,
    path    TEXT NOT NULL UNIQUE,
    parent  TEXT NOT NULL,
    name    TEXT NOT NULL,
    name_lc TEXT NOT NULL,
    ext     TEXT NOT NULL DEFAULT '',
    is_dir  INTEGER NOT NULL,
    chars   TEXT
);
CREATE INDEX IF NOT EXISTS entries_name_lc ON entries(name_lc);
CREATE INDEX IF NOT EXISTS entries_parent ON entries(parent);
CREATE INDEX IF NOT EXISTS entries_ext ON entries(ext);
CREATE VIRTUAL TABLE IF NOT EXISTS names USING fts5(
    name_lc, content='entries', content_rowid='id', tokenize='trigram'
);
CREATE VIRTUAL TABLE IF NOT EXISTS char_names USING fts5(
    chars, content='entries', content_rowid='id', tokenize='unicode61'
);
CREATE TABLE IF NOT EXISTS journal (
    seq    INTEGER PRIMARY KEY AUTOINCREMENT,
    op     TEXT NOT NULL,
    eid    INTEGER NOT NULL,
    pid    INTEGER NOT NULL DEFAULT 0,
    name   TEXT NOT NULL DEFAULT '',
    dir    INTEGER NOT NULL DEFAULT 0
);
"""

TRIGGERS = """
CREATE TRIGGER IF NOT EXISTS entries_ai AFTER INSERT ON entries BEGIN
    INSERT INTO names(rowid, name_lc) VALUES (new.id, new.name_lc);
END;
CREATE TRIGGER IF NOT EXISTS entries_ad AFTER DELETE ON entries BEGIN
    INSERT INTO names(names, rowid, name_lc) VALUES ('delete', old.id, old.name_lc);
END;
CREATE TRIGGER IF NOT EXISTS entries_au AFTER UPDATE ON entries BEGIN
    INSERT INTO names(names, rowid, name_lc) VALUES ('delete', old.id, old.name_lc);
    INSERT INTO names(rowid, name_lc) VALUES (new.id, new.name_lc);
END;
CREATE TRIGGER IF NOT EXISTS chars_ai AFTER INSERT ON entries BEGIN
    INSERT INTO char_names(rowid, chars) VALUES (new.id, new.chars);
END;
CREATE TRIGGER IF NOT EXISTS chars_ad AFTER DELETE ON entries BEGIN
    INSERT INTO char_names(char_names, rowid, chars) VALUES ('delete', old.id, old.chars);
END;
CREATE TRIGGER IF NOT EXISTS chars_au AFTER UPDATE ON entries BEGIN
    INSERT INTO char_names(char_names, rowid, chars) VALUES ('delete', old.id, old.chars);
    INSERT INTO char_names(rowid, chars) VALUES (new.id, new.chars);
END;
"""

INSERT_ENTRY = (
    "INSERT INTO entries(path, parent, name, name_lc, ext, is_dir, chars) "
    "VALUES (?, ?, ?, ?, ?, ?, ?)"
)
UPDATE_ENTRY = (
    "UPDATE entries SET path = ?, parent = ?, name = ?, name_lc = ?, ext = ?, "
    "is_dir = ?, chars = ? WHERE id = ?"
)
JOURNAL_ENTRY = "INSERT INTO journal(op, eid, pid, name, dir) VALUES (?, ?, ?, ?, ?)"

FILTER_RE = re.compile(r"^(ext|is|in):(.*)$", re.IGNORECASE)

# ------------------------------------------------------------------ utils ---


def log(msg: str) -> None:
    print(f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}", flush=True)


def cert_fingerprint(pem_path: str) -> str:
    """SHA-256 of the DER certificate, the value clients pin."""
    with open(pem_path, "rb") as handle:
        der = ssl.PEM_cert_to_DER_cert(handle.read().decode("ascii"))
    return hashlib.sha256(der).hexdigest()


def tls_context(cert_path: str, key_path: str) -> ssl.SSLContext:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(cert_path, key_path)
    mode = stat.S_IMODE(os.stat(key_path).st_mode)
    if mode & 0o077:
        log(f"warning: {key_path} is mode {mode:o}; chmod 600 it")
    return context


def safe_text(value: str) -> str:
    """Make a filesystem string JSON-safe (surrogate-escaped names)."""
    try:
        value.encode("utf-8")
        return value
    except UnicodeEncodeError:
        return value.encode("utf-8", "replace").decode("utf-8", "replace")


def split_ext(name: str) -> str:
    dot = name.rfind(".")
    if dot <= 0 or dot == len(name) - 1:
        return ""
    return name[dot + 1 :].casefold()


def escape_like(value: str) -> str:
    return value.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")


def char_form(name: str) -> str | None:
    """Space-separated characters for non-ASCII names, so 1-2 character
    queries (typical for CJK) can use an inverted index instead of a scan."""
    if name.isascii():
        return None
    return " ".join(name.casefold())


def row_for(path: str, is_dir: int) -> tuple:
    name = os.path.basename(path)
    return (
        path,
        os.path.dirname(path),
        name,
        name.casefold(),
        split_ext(name),
        is_dir,
        char_form(name),
    )


# ------------------------------------------------------------------ store ---


class Store:
    """Owns the SQLite database: builds it, mutates it, swaps it."""

    def __init__(self, root: str, db_path: str, exclude: list[str] | None = None) -> None:
        self.root = root.rstrip(os.sep) or os.sep
        self.db_path = db_path
        # Subtrees kept out of the index, e.g. the copy of the server config
        # published on the share (it holds the token).
        self.exclude = [os.path.normpath(p).rstrip(os.sep) for p in (exclude or [])]
        self.lock = threading.RLock()
        self.rebuilding = threading.Event()
        self.on_dir = None  # installed by the Watcher
        self.conn: sqlite3.Connection | None = None
        self.started = time.time()
        self.stats = {
            "entries": 0,
            "dirs": 0,
            "files": 0,
            "events": 0,
            "errors": 0,
            "build_seconds": 0.0,
            "last_build": 0.0,
            "watched_dirs": 0,
            "polled_dirs": 0,
        }

    # -- connections ------------------------------------------------------

    def excluded(self, path: str) -> bool:
        return any(path == p or path.startswith(p + os.sep) for p in self.exclude)

    def prune_excluded(self, dirnames: list[str], dirpath: str) -> None:
        """Drop excluded subtrees in place, so os.walk neither lists nor enters them."""
        if self.exclude:
            dirnames[:] = [
                d for d in dirnames if not self.excluded(os.path.join(dirpath, d))
            ]

    def connect(self, path: str) -> sqlite3.Connection:
        conn = sqlite3.connect(path, timeout=30, check_same_thread=False)
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("PRAGMA synchronous=NORMAL")
        conn.execute("PRAGMA busy_timeout=30000")
        conn.execute("PRAGMA case_sensitive_like=ON")
        return conn

    def migrate(self) -> None:
        """Drop a change log from an older server version; clients resnapshot."""
        try:
            columns = {row[1] for row in self.conn.execute("PRAGMA table_info(journal)")}
        except sqlite3.Error:
            return
        if columns and ("dir" not in columns or "pid" not in columns):
            log("journal layout changed, resetting the change log")
            self.conn.execute("DROP TABLE journal")
            self.conn.execute(
                "INSERT OR REPLACE INTO meta(key, value) VALUES ('generation', ?)",
                (uuid.uuid4().hex,),
            )
            self.conn.commit()

    def open(self) -> None:
        fresh = not os.path.exists(self.db_path)
        self.conn = self.connect(self.db_path)
        self.migrate()
        if not fresh:
            try:
                self.conn.execute("SELECT count(*) FROM entries").fetchone()
                columns = {row[1] for row in self.conn.execute("PRAGMA table_info(entries)")}
                if "chars" not in columns:
                    raise sqlite3.DatabaseError("index predates the char index")
                # migrate: add indexes/triggers introduced by newer versions
                self.conn.executescript(SCHEMA)
                self.conn.executescript(TRIGGERS)
                self.ensure_generation()
                return
            except sqlite3.DatabaseError:
                log("existing index unreadable, rebuilding from scratch")
                self.conn.close()
                for suffix in ("", "-wal", "-shm"):
                    try:
                        os.unlink(self.db_path + suffix)
                    except FileNotFoundError:
                        pass
                self.conn = self.connect(self.db_path)
        self.conn.executescript(SCHEMA)
        self.conn.executescript(TRIGGERS)
        self.ensure_generation()

    def count(self) -> int:
        try:
            return self.conn.execute("SELECT count(*) FROM entries").fetchone()[0]
        except sqlite3.Error:
            return 0

    def built_at(self) -> float:
        try:
            row = self.conn.execute("SELECT value FROM meta WHERE key = 'built_at'").fetchone()
            return float(row[0]) if row else 0.0
        except (sqlite3.Error, ValueError):
            return 0.0

    def watch_pass(self) -> int:
        """Install inotify watches for every directory (no index changes)."""
        if self.on_dir is None:
            return 0
        seen = 0
        for dirpath, _dirnames, _filenames in os.walk(
            self.root, onerror=lambda _err: None
        ):
            self.prune_excluded(_dirnames, dirpath)
            self.on_dir(dirpath)
            seen += 1
        return seen

    # -- bulk build -------------------------------------------------------

    def _scan(self, conn: sqlite3.Connection) -> tuple[int, int, int]:
        """Walk the tree, writing rows. Returns (total, dirs, files)."""
        root = self.root
        on_dir = self.on_dir
        batch: list[tuple] = []
        total = dirs = files = 0
        sql = (
            "INSERT INTO entries(path, parent, name, name_lc, ext, is_dir, chars) "
            "VALUES (?, ?, ?, ?, ?, ?, ?)"
        )

        def flush() -> None:
            nonlocal total
            if batch:
                conn.executemany(sql, batch)
                total += len(batch)
                batch.clear()
                if total % 200_000 < 8192:
                    log(f"  scanned {total} entries")

        def on_error(_err: OSError) -> None:
            self.stats["errors"] += 1

        for dirpath, dirnames, filenames in os.walk(
            root, topdown=True, followlinks=False, onerror=on_error
        ):
            self.prune_excluded(dirnames, dirpath)
            if dirpath != root:
                batch.append(row_for(dirpath, 1))
                dirs += 1
            if on_dir is not None:
                on_dir(dirpath)
            for link in [d for d in dirnames if os.path.islink(os.path.join(dirpath, d))]:
                dirnames.remove(link)  # index it, do not descend into it
                batch.append(row_for(os.path.join(dirpath, link), 1))
                dirs += 1
            for name in filenames:
                if not self.excluded(os.path.join(dirpath, name)):
                    batch.append(row_for(os.path.join(dirpath, name), 0))
                    files += 1
            if len(batch) >= 8192:
                flush()
        flush()
        return total, dirs, files

    def ensure_generation(self, conn: sqlite3.Connection | None = None) -> str:
        """Every index build gets a new generation; ids are only stable within one."""
        conn = conn or self.conn
        row = conn.execute("SELECT value FROM meta WHERE key = 'generation'").fetchone()
        if row is None:
            row = (uuid.uuid4().hex,)
            conn.execute(
                "INSERT OR REPLACE INTO meta(key, value) VALUES ('generation', ?)", row
            )
            conn.commit()
        return row[0]

    def generation(self) -> str:
        try:
            return self.ensure_generation()
        except sqlite3.Error:
            return ""

    def seq(self) -> int:
        try:
            return self.conn.execute("SELECT coalesce(max(seq), 0) FROM journal").fetchone()[0]
        except sqlite3.Error:
            return 0

    def prune_journal(self, keep: int = 200_000) -> None:
        """Bound the change log; clients that fall behind it get a fresh snapshot."""
        with self.lock:
            try:
                self.conn.execute(
                    "DELETE FROM journal WHERE seq <= (SELECT max(seq) - ? FROM journal)",
                    (keep,),
                )
                self.conn.commit()
            except sqlite3.Error as exc:
                log(f"journal prune failed: {exc}")

    def build(self) -> None:
        """Full scan into a fresh database, then swap it in atomically."""
        if self.rebuilding.is_set():
            return
        self.rebuilding.set()
        t0 = time.time()
        tmp = self.db_path + ".new"
        try:
            for suffix in ("", "-wal", "-shm"):
                try:
                    os.unlink(tmp + suffix)
                except FileNotFoundError:
                    pass
            conn = sqlite3.connect(tmp)
            conn.execute("PRAGMA journal_mode=OFF")
            conn.execute("PRAGMA synchronous=OFF")
            conn.executescript(SCHEMA)
            total, dirs, files = self._scan(conn)
            conn.executescript(TRIGGERS)
            log("building full-text index")
            conn.execute("INSERT INTO names(names) VALUES ('rebuild')")
            conn.execute("INSERT INTO char_names(char_names) VALUES ('rebuild')")
            conn.execute("PRAGMA optimize")
            conn.commit()
            conn.close()

            with self.lock:
                old = self.conn
                if old is not None:
                    try:
                        old.execute("PRAGMA wal_checkpoint(TRUNCATE)")
                    except sqlite3.Error:
                        pass
                    old.close()
                # the old WAL belongs to the old database file
                for suffix in ("-wal", "-shm"):
                    try:
                        os.unlink(self.db_path + suffix)
                    except FileNotFoundError:
                        pass
                os.replace(tmp, self.db_path)
                self.conn = self.connect(self.db_path)
                self.conn.execute(
                    "INSERT OR REPLACE INTO meta(key, value) VALUES ('built_at', ?)",
                    (str(time.time()),),
                )
                self.conn.execute(
                    "INSERT OR REPLACE INTO meta(key, value) VALUES ('generation', ?)",
                    (uuid.uuid4().hex,),
                )
                self.conn.commit()

            elapsed = time.time() - t0
            self.stats.update(
                entries=total,
                dirs=dirs,
                files=files,
                build_seconds=round(elapsed, 2),
                last_build=time.time(),
            )
            log(f"index built: {total} entries ({dirs} dirs, {files} files) in {elapsed:.1f}s")
        finally:
            self.rebuilding.clear()

    # -- mutations --------------------------------------------------------

    def id_of(self, conn: sqlite3.Connection, path: str) -> int:
        row = conn.execute("SELECT id FROM entries WHERE path = ?", (path,)).fetchone()
        return row[0] if row else 0

    def put(
        self, conn: sqlite3.Connection, path: str, is_dir: int, pid: int | None = None
    ) -> int:
        """Index one path, reusing its id, and record the change for clients.

        The parent id is captured now, not when a client reads the journal: the
        parent may be deleted before then, and clients build their tree from it.
        """
        values = row_for(path, is_dir)
        row = conn.execute("SELECT id FROM entries WHERE path = ?", (path,)).fetchone()
        if row is None:
            eid = conn.execute(INSERT_ENTRY, values).lastrowid
            op = "a"
        else:
            eid = row[0]
            conn.execute(UPDATE_ENTRY, (*values, eid))
            op = "u"
        if pid is None:
            pid = self.id_of(conn, values[1])
        conn.execute(JOURNAL_ENTRY, (op, eid, pid, values[2], is_dir))
        return eid

    def upsert(self, conn: sqlite3.Connection, path: str, pid: int | None = None) -> int:
        """Index a path; recurse into it when it is a directory."""
        if self.excluded(path):
            return 0
        try:
            st = os.lstat(path)
        except OSError:
            return 0
        if not stat.S_ISDIR(st.st_mode):
            self.put(conn, path, 0, pid)
            return 1

        root_id = self.put(conn, path, 1, pid)
        if self.on_dir is not None:
            self.on_dir(path)
        added = 1

        def on_error(_err: OSError) -> None:
            self.stats["errors"] += 1

        for dirpath, dirnames, filenames in os.walk(
            path, topdown=True, followlinks=False, onerror=on_error
        ):
            self.prune_excluded(dirnames, dirpath)
            dir_id = root_id
            if dirpath != path:
                dir_id = self.put(conn, dirpath, 1)
                added += 1
            if self.on_dir is not None:
                self.on_dir(dirpath)
            for link in [d for d in dirnames if os.path.islink(os.path.join(dirpath, d))]:
                dirnames.remove(link)
                self.put(conn, os.path.join(dirpath, link), 1, dir_id)
                added += 1
            for name in filenames:
                if self.excluded(os.path.join(dirpath, name)):
                    continue
                self.put(conn, os.path.join(dirpath, name), 0, dir_id)
                added += 1
        return added

    def delete(self, conn: sqlite3.Connection, path: str) -> int:
        pattern = escape_like(path) + "/%"
        rows = conn.execute(
            "SELECT id, path FROM entries WHERE path = ? OR path LIKE ? ESCAPE '\\'",
            (path, pattern),
        ).fetchall()
        if not rows:
            return 0
        conn.execute(
            "DELETE FROM entries WHERE path = ? OR path LIKE ? ESCAPE '\\'",
            (path, pattern),
        )
        if len(rows) <= 50:
            conn.executemany(
                "INSERT INTO journal(op, eid, dir) VALUES ('d', ?, 0)", [(row[0],) for row in rows]
            )
        else:
            # one op is enough: clients drop the whole subtree by parent id
            conn.execute(JOURNAL_ENTRY, ("d", min(rows, key=lambda r: len(r[1]))[0], 0, "", 0))
        return len(rows)

    def refresh_dir(self, conn: sqlite3.Connection, path: str) -> int | None:
        """Reconcile one directory's children; returns its pre-scan mtime."""
        try:
            before = os.stat(path).st_mtime_ns
            with os.scandir(path) as scan:
                actual = {}
                for entry in scan:
                    try:
                        actual[entry.name] = 0 if entry.is_symlink() else int(entry.is_dir())
                    except OSError:
                        actual[entry.name] = 0
        except OSError:
            self.delete(conn, path)
            return None
        known = dict(
            conn.execute("SELECT name, is_dir FROM entries WHERE parent = ?", (path,))
        )
        dir_id = self.id_of(conn, path)
        for name in known.keys() - actual.keys():
            self.delete(conn, os.path.join(path, name))
        for name, is_dir in actual.items():
            if name not in known:
                self.upsert(conn, os.path.join(path, name), dir_id)
            elif known[name] != is_dir:
                self.delete(conn, os.path.join(path, name))
                self.upsert(conn, os.path.join(path, name), dir_id)
        return before


# --------------------------------------------------------------- searching ---


def normalize_scope(value: str) -> str | None:
    """`in:` takes a directory fragment; absolute paths are made relative so
    either the server path or the client path can be pasted."""
    text = value.replace("\\", "/").lower()
    for prefix in (SERVER_ROOT, MAC_PREFIX):
        prefix = (prefix or "").rstrip("/").lower()
        if prefix and text.startswith(prefix + "/"):
            text = text[len(prefix) + 1 :]
            break
    text = "/".join(part for part in text.split("/") if part not in ("", "."))
    return text or None


QUOTED_IN_RE = re.compile(r'in:"([^"]*)"', re.IGNORECASE)


def parse_query(
    query: str,
) -> tuple[list[tuple[str, bool, bool]], str | None, int | None, str | None]:
    terms: list[tuple[str, bool, bool]] = []
    ext: str | None = None
    kind: int | None = None
    scope: str | None = None
    quoted = QUOTED_IN_RE.search(query)
    if quoted:
        scope = normalize_scope(quoted.group(1))
        query = QUOTED_IN_RE.sub(" ", query)
    for token in query.split():
        match = FILTER_RE.match(token)
        if match:
            key, value = match.group(1).lower(), match.group(2).lower()
            if key == "ext":
                ext = value.lstrip(".")
            elif key == "in":
                scope = normalize_scope(value)
            elif value in ("dir", "dirs", "folder"):
                kind = 1
            elif value in ("file", "files"):
                kind = 0
            continue
        prefix = token.startswith("^") and len(token) > 1
        core = token[1:] if prefix else token
        suffix = core.endswith("$") and len(core) > 1
        core = core[:-1] if suffix else core
        core = core.casefold()
        if core:
            terms.append((core, prefix, suffix))
    return terms, ext, kind, scope


def build_conditions(query: str) -> tuple[list[str], list]:
    """Each term picks the cheapest index: trigram for >=3 chars, the
    character index for short non-ASCII (CJK) terms, LIKE for anchored or
    very short ASCII terms."""
    terms, ext, kind, scope = parse_query(query)

    filters: list[str] = []
    filter_args: list = []
    if scope:
        # LIKE is case-sensitive here (PRAGMA above), so compare lowercased
        filters.append("lower(e.parent) LIKE ? ESCAPE '\\'")
        filter_args.append("%" + escape_like(scope) + "%")
    if kind is not None:
        filters.append("e.is_dir = ?")
        filter_args.append(kind)
    if ext is not None:
        filters.append("e.ext = ?")
        filter_args.append(ext)

    conditions: list[str] = []
    args: list = []
    for term, prefix, suffix in terms:
        if not prefix and not suffix and len(term) >= 3:
            conditions.append("e.id IN (SELECT rowid FROM names WHERE names MATCH ?)")
            args.append('"' + term.replace('"', '""') + '"')
        elif not prefix and not suffix and not term.isascii():
            conditions.append(
                "e.id IN (SELECT rowid FROM char_names WHERE char_names MATCH ?)"
            )
            args.append('"' + " ".join(term) + '"')
        else:
            pattern = escape_like(term)
            if prefix and suffix:
                pass
            elif prefix:
                pattern += "%"
            elif suffix:
                pattern = "%" + pattern
            else:
                pattern = "%" + pattern + "%"
            conditions.append("e.name_lc LIKE ? ESCAPE '\\'")
            args.append(pattern)

    conditions.extend(filters)
    return conditions, args + filter_args


def search(conn: sqlite3.Connection, query: str, limit: int) -> list[tuple]:
    conditions, args = build_conditions(query)
    sql = "SELECT e.path, e.name, e.is_dir FROM entries e"
    if conditions:
        sql += " WHERE " + " AND ".join(conditions)
    sql += " ORDER BY e.name_lc LIMIT ?"
    args.append(limit)
    return conn.execute(sql, args).fetchall()


def count_matches(conn: sqlite3.Connection, query: str) -> int:
    conditions, args = build_conditions(query)
    sql = "SELECT count(*) FROM entries e"
    if conditions:
        sql += " WHERE " + " AND ".join(conditions)
    return conn.execute(sql, args).fetchone()[0]


# ----------------------------------------------------------------- watcher ---


class Watcher(threading.Thread):
    def __init__(self, store: Store) -> None:
        super().__init__(daemon=True, name="inotify")
        self.store = store
        self.fd = _libc.inotify_init1(os.O_NONBLOCK | os.O_CLOEXEC)
        if self.fd < 0:
            raise OSError(ctypes.get_errno(), "inotify_init1 failed")
        self.wd_path: dict[int, str] = {}
        self.path_wd: dict[str, int] = {}
        # directories we could not watch (inotify budget shared with other
        # apps): polled by mtime instead so changes still show up
        self.unwatched: dict[str, int | None] = {}
        self.poll_cursor = 0
        self.stop = threading.Event()
        self.overflow = False

    # -- watches ----------------------------------------------------------

    def add_watch(self, path: str) -> bool:
        if path in self.path_wd:
            return True
        wd = _libc.inotify_add_watch(self.fd, os.fsencode(path), WATCH_MASK)
        if wd < 0:
            self.unwatched.setdefault(path, None)
            self.store.stats["polled_dirs"] = len(self.unwatched)
            return False
        self.wd_path[wd] = path
        self.path_wd[path] = wd
        self.unwatched.pop(path, None)
        self.store.stats["watched_dirs"] = len(self.path_wd)
        self.store.stats["polled_dirs"] = len(self.unwatched)
        return True

    def drop_subtree(self, path: str) -> None:
        prefix = path + "/"
        for candidate in [p for p in self.path_wd if p == path or p.startswith(prefix)]:
            wd = self.path_wd.pop(candidate, None)
            if wd is not None:
                self.wd_path.pop(wd, None)
                _libc.inotify_rm_watch(self.fd, wd)
        for candidate in [p for p in self.unwatched if p == path or p.startswith(prefix)]:
            self.unwatched.pop(candidate, None)
        self.store.stats["watched_dirs"] = len(self.path_wd)
        self.store.stats["polled_dirs"] = len(self.unwatched)

    # -- event plumbing ---------------------------------------------------

    @staticmethod
    def parse(buffer: bytes) -> list[tuple[int, int, int, str]]:
        events = []
        offset = 0
        size = len(buffer)
        while offset + EVENT_HEADER.size <= size:
            wd, mask, cookie, length = EVENT_HEADER.unpack_from(buffer, offset)
            offset += EVENT_HEADER.size
            raw = buffer[offset : offset + length]
            offset += length
            name = raw.split(b"\0", 1)[0].decode("utf-8", "surrogateescape") if length else ""
            events.append((wd, mask, cookie, name))
        return events

    def apply(self, events: list[tuple[int, int, int, str]]) -> None:
        with self.store.lock:
            conn = self.store.conn
            if conn is None:
                return
            conn.execute("BEGIN")
            try:
                self._apply_locked(conn, events)
            except Exception:
                conn.execute("ROLLBACK")
                raise
            conn.execute("COMMIT")

    def _apply_locked(
        self, conn: sqlite3.Connection, events: list[tuple[int, int, int, str]]
    ) -> None:
        applied = 0
        for wd, mask, _cookie, name in events:
            if mask & IN_Q_OVERFLOW:
                self.overflow = True
                continue
            if mask & IN_IGNORED:
                stale = self.wd_path.pop(wd, None)
                if stale is not None:
                    self.path_wd.pop(stale, None)
                continue
            base = self.wd_path.get(wd)
            if base is None:
                continue
            path = os.path.join(base, name) if name else base
            if mask & (IN_CREATE | IN_MOVED_TO):
                applied += self.store.upsert(conn, path)
            elif mask & (IN_DELETE | IN_MOVED_FROM):
                applied += self.store.delete(conn, path)
                if mask & IN_MOVED_FROM:
                    self.drop_subtree(path)
            elif mask & (IN_DELETE_SELF | IN_MOVE_SELF):
                applied += self.store.delete(conn, base)
                self.drop_subtree(base)
        self.store.stats["events"] += applied
        self.store.stats["watched_dirs"] = len(self.path_wd)

    def run(self) -> None:
        pending: list[tuple[int, int, int, str]] = []
        while not self.stop.is_set():
            if self.store.rebuilding.is_set():
                self._drain(pending)
                time.sleep(0.05)
                continue
            if pending:
                self.apply(pending)
                pending.clear()
            try:
                ready, _, _ = select.select([self.fd], [], [], 0.5)
            except InterruptedError:
                continue
            if not ready:
                continue
            while True:
                try:
                    buffer = os.read(self.fd, 1 << 18)
                except BlockingIOError:
                    break
                if not buffer:
                    break
                self.apply(self.parse(buffer))
            if self.overflow:
                self.overflow = False
                log("inotify queue overflowed, scheduling rebuild")
                threading.Thread(target=self.store.build, daemon=True).start()

    def _drain(self, pending: list) -> None:
        """Keep the kernel queue from overflowing while a rebuild runs."""
        while True:
            try:
                buffer = os.read(self.fd, 1 << 18)
            except BlockingIOError:
                return
            if not buffer:
                return
            events = self.parse(buffer)
            if len(pending) < 200_000:
                pending.extend(events)

    # -- polling fallback --------------------------------------------------

    def poll_loop(self) -> None:
        interval = float(os.environ.get("SMBSEARCH_POLL_SECONDS", "10"))
        while not self.stop.wait(interval):
            try:
                self.poll_once()
            except Exception as exc:
                log(f"poll cycle failed: {exc}")

    def poll_once(self) -> None:
        if not self.unwatched:
            return
        # the inotify budget is shared with other apps: retry a rotating slice
        paths = list(self.unwatched)
        start = self.poll_cursor % len(paths)
        for path in (paths[start:] + paths[:start])[:200]:
            if path in self.unwatched and self.add_watch(path):
                self.unwatched.pop(path, None)
        self.poll_cursor += 200
        if not self.unwatched:
            return

        due: list[str] = []
        for path, stamp in list(self.unwatched.items()):
            try:
                st = os.stat(path)
            except OSError:
                due.append(path)
                continue
            if stamp is None or st.st_mtime_ns != stamp:
                due.append(path)
        if due:
            self._refresh(due)

    def prime_polled(self) -> int:
        """Scan unwatched directories once so their mtime baseline is exact."""
        paths = list(self.unwatched)
        for offset in range(0, len(paths), 250):
            self._refresh(paths[offset : offset + 250])
        return len(paths)

    def _refresh(self, paths: list[str]) -> None:
        with self.store.lock:
            conn = self.store.conn
            if conn is None:
                return
            conn.execute("BEGIN")
            try:
                for path in paths:
                    if path not in self.unwatched:
                        continue
                    # store the mtime taken *before* the scan: a concurrent
                    # change then bumps the mtime and is caught next cycle
                    stamp = self.store.refresh_dir(conn, path)
                    if stamp is None:
                        self.unwatched.pop(path, None)
                    else:
                        self.unwatched[path] = stamp
            except Exception:
                conn.execute("ROLLBACK")
                raise
            conn.execute("COMMIT")
        self.store.stats["polled_dirs"] = len(self.unwatched)


# ------------------------------------------------------------- HTTP server ---

MAC_PREFIX = ""
SERVER_ROOT = ""
TOKEN = ""
STORE: Store
WATCHER: "Watcher"


class Server(ThreadingHTTPServer):
    """TLS is terminated in the connection thread, never on the listening socket."""

    tls_context: ssl.SSLContext | None = None

    def handle_error(self, request, client_address) -> None:
        if isinstance(sys.exc_info()[1], (ssl.SSLError, OSError)):
            return  # a client that stalled or vanished is not a server fault
        super().handle_error(request, client_address)


class Handler(BaseHTTPRequestHandler):
    server_version = "smbsearch/" + VERSION
    protocol_version = "HTTP/1.1"
    timeout = 60  # drop idle keep-alive sockets instead of parking a thread

    def setup(self) -> None:
        if self.server.tls_context is not None:
            # Wrapping the listening socket would run the handshake inside
            # accept(), so one client that disappears mid-handshake blocks
            # every later connection until the service is restarted.
            self.request.settimeout(15)
            self.request = self.server.tls_context.wrap_socket(self.request, server_side=True)
        super().setup()

    def log_message(self, fmt: str, *args) -> None:  # keep the journal quiet
        if os.environ.get("SMBSEARCH_ACCESS_LOG"):
            super().log_message(fmt, *args)

    # -- helpers ----------------------------------------------------------

    def _send(self, code: int, body: bytes, ctype: str, extra: dict | None = None) -> None:
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _json(self, code: int, payload: dict) -> None:
        self._send(
            code,
            json.dumps(payload, ensure_ascii=False).encode("utf-8"),
            "application/json; charset=utf-8",
        )

    def _authorized(self) -> bool:
        # header only: a token in the query string ends up in URLs and logs
        if not TOKEN:
            return True
        supplied = self.headers.get("X-Token") or ""
        return hmac.compare_digest(supplied.encode("utf-8"), TOKEN.encode("utf-8"))

    def _client_path(self, path: str) -> str:
        if MAC_PREFIX and (path == SERVER_ROOT or path.startswith(SERVER_ROOT + "/")):
            return MAC_PREFIX + path[len(SERVER_ROOT) :]
        return path

    # -- routes -----------------------------------------------------------

    def do_GET(self) -> None:  # noqa: N802
        parsed = urlparse(self.path)
        query = parse_qs(parsed.query)
        if not self._authorized():
            self._json(403, {"error": "forbidden"})
            return
        if parsed.path == "/":
            self._send(200, HTML_PAGE.encode("utf-8"), "text/html; charset=utf-8")
        elif parsed.path == "/search":
            self._search(query)
        elif parsed.path == "/health":
            self._health()
        elif parsed.path == "/snapshot":
            self._snapshot()
        elif parsed.path == "/changes":
            self._changes(query)
        else:
            self._json(404, {"error": "not found"})

    def _search(self, query: dict) -> None:
        term = (query.get("q") or [""])[0]
        fmt = (query.get("format") or ["json"])[0].lower()
        try:
            limit = max(1, min(2000, int((query.get("limit") or ["100"])[0])))
        except ValueError:
            limit = 100
        if not term.strip():
            if fmt == "plain":
                self._send(200, b"", "text/plain; charset=utf-8")
            else:
                self._json(200, {"query": term, "count": 0, "elapsed_ms": 0.0, "results": []})
            return

        started = time.perf_counter()
        try:
            conn = sqlite3.connect(STORE.db_path, timeout=5)
            conn.execute("PRAGMA case_sensitive_like=ON")
            rows = search(conn, term, limit)
            conn.close()
        except sqlite3.Error as exc:
            self._json(500, {"error": str(exc)})
            return
        total = None
        if (query.get("total") or [""])[0] in ("1", "true", "yes"):
            try:
                return_total = sqlite3.connect(f"file:{STORE.db_path}?mode=ro", uri=True)
                return_total.execute("PRAGMA case_sensitive_like=ON")
                total = count_matches(return_total, term)
                return_total.close()
            except sqlite3.Error:
                total = None
        elapsed = round((time.perf_counter() - started) * 1000, 2)

        if fmt == "plain":
            body = "\n".join(self._client_path(row[0]) for row in rows)
            self._send(
                200,
                (body + ("\n" if body else "")).encode("utf-8", "surrogateescape"),
                "text/plain; charset=utf-8",
                {"X-Elapsed-Ms": str(elapsed), "X-Count": str(len(rows))},
            )
            return

        results = [
            {
                "name": safe_text(row[1]),
                "path": self._client_path(row[0]),
                "server_path": safe_text(row[0]),
                "dir": bool(row[2]),
            }
            for row in rows
        ]
        payload = {
            "query": term,
            "count": len(results),
            "limit": limit,
            "elapsed_ms": elapsed,
            "results": results,
        }
        if total is not None:
            payload["total"] = total
            payload["truncated"] = total > len(results)
        self._json(200, payload)

    def _snapshot(self) -> None:
        """Whole index as a compact binary blob: (id, parent_id, name) per entry.

        Clients keep this in memory and answer queries locally, so they need no
        paths, no sizes and no search index of their own.
        """
        started = time.perf_counter()
        try:
            conn = sqlite3.connect(f"file:{STORE.db_path}?mode=ro", uri=True, timeout=10)
        except sqlite3.Error as exc:
            self._json(500, {"error": str(exc)})
            return
        try:
            conn.execute("BEGIN")
            meta = dict(conn.execute("SELECT key, value FROM meta").fetchall())
            generation = meta.get("generation", "")
            seq = conn.execute("SELECT coalesce(max(seq), 0) FROM journal").fetchone()[0]
            total = conn.execute("SELECT count(*) FROM entries").fetchone()[0]
            header = json.dumps(
                {
                    "generation": generation,
                    "seq": seq,
                    "count": total,
                    "root": SERVER_ROOT,
                    "version": VERSION,
                }
            ).encode("utf-8")
            body = bytearray(b"FAVSNAP1")
            body += struct.pack("<I", len(header))
            body += header
            skipped = 0
            query = (
                "SELECT e.id, coalesce(p.id, 0), e.name, e.is_dir FROM entries e "
                "LEFT JOIN entries p ON p.path = e.parent ORDER BY e.id"
            )
            for eid, parent_id, name, is_dir in conn.execute(query):
                encoded = name.encode("utf-8", "surrogateescape")
                if len(encoded) > 0xFFFF:
                    skipped += 1
                    continue
                body += struct.pack("<IIHB", eid, parent_id, len(encoded), is_dir)
                body += encoded
        except sqlite3.Error as exc:
            self._json(500, {"error": str(exc)})
            return
        finally:
            conn.close()

        payload = gzip.compress(bytes(body), 1)
        elapsed = round((time.perf_counter() - started) * 1000, 2)
        log(
            f"snapshot: {total} entries, {len(payload) / 1048576:.1f} MB gz "
            f"in {elapsed / 1000:.2f}s" + (f", {skipped} names skipped" if skipped else "")
        )
        self._send(
            200,
            payload,
            "application/octet-stream",
            {
                "Content-Encoding": "gzip",
                "X-Generation": generation,
                "X-Seq": str(seq),
                "X-Entries": str(total),
                "X-Elapsed-Ms": str(elapsed),
            },
        )

    def _changes(self, query: dict) -> None:
        """Journal tail: ops a client applies to its replica, in seq order."""
        try:
            since = int((query.get("since") or ["0"])[0])
        except ValueError:
            since = 0
        try:
            limit = max(1, min(5000, int((query.get("limit") or ["2000"])[0])))
        except ValueError:
            limit = 2000
        generation = (query.get("generation") or [""])[0]

        try:
            conn = sqlite3.connect(f"file:{STORE.db_path}?mode=ro", uri=True, timeout=10)
            conn.execute("BEGIN")
            meta = dict(conn.execute("SELECT key, value FROM meta").fetchall())
            current = meta.get("generation", "")
            oldest, newest = conn.execute(
                "SELECT coalesce(min(seq), 0), coalesce(max(seq), 0) FROM journal"
            ).fetchone()
            if generation and generation != current:
                conn.close()
                self._json(409, {"error": "generation", "generation": current})
                return
            if since and oldest and since < oldest - 1:
                conn.close()
                self._json(
                    409, {"error": "gap", "generation": current, "oldest": oldest}
                )
                return
            rows = conn.execute(
                "SELECT seq, op, eid, pid, name, dir FROM journal "
                "WHERE seq > ? ORDER BY seq LIMIT ?",
                (since, limit),
            ).fetchall()
            conn.close()
        except sqlite3.Error as exc:
            self._json(500, {"error": str(exc)})
            return

        ops = []
        for seq, op, eid, pid, name, is_dir in rows:
            if op == "d":
                ops.append({"op": "d", "id": eid})
            else:
                ops.append(
                    {
                        "op": op,
                        "id": eid,
                        "parent": pid,
                        "name": safe_text(name),
                        "dir": bool(is_dir),
                    }
                )
        self._json(
            200,
            {
                "generation": current,
                "seq": rows[-1][0] if rows else since,
                "newest": newest,
                "more": len(rows) == limit,
                "ops": ops,
            },
        )

    def _health(self) -> None:
        stats = dict(STORE.stats)
        try:
            stats["db_bytes"] = os.path.getsize(STORE.db_path)
        except OSError:
            stats["db_bytes"] = 0
        stats.update(
            ok=True,
            version=VERSION,
            root=SERVER_ROOT,
            mac_prefix=MAC_PREFIX,
            polled_sample=[safe_text(p) for p in list(WATCHER.unwatched)[:5]],
            uptime_s=round(time.time() - STORE.started, 1),
            last_build_s_ago=(
                round(time.time() - stats["last_build"], 1) if stats["last_build"] else None
            ),
            rebuilding=STORE.rebuilding.is_set(),
            generation=STORE.generation(),
            seq=STORE.seq(),
            entries=STORE.count(),
        )
        self._json(200, stats)


HTML_PAGE = """<!doctype html>
<meta charset="utf-8">
<title>smbsearch</title>
<style>
  body { font: 14px -apple-system, system-ui, sans-serif; margin: 2rem auto; max-width: 60rem; }
  input { width: 100%; font-size: 1.4rem; padding: .5rem .7rem; box-sizing: border-box; }
  #meta { color: #888; margin: .5rem 0; height: 1.2em; }
  ul { list-style: none; padding: 0; }
  li { padding: .35rem .2rem; border-bottom: 1px solid #eee; }
  .n { font-weight: 600; }
  .p { color: #777; font-size: 12px; }
</style>
<input id="q" placeholder="Search file names..." autofocus spellcheck="false">
<div id="meta"></div>
<ul id="r"></ul>
<script>
const q = document.getElementById('q'), r = document.getElementById('r'), m = document.getElementById('meta');
let timer = null, seq = 0;
async function run() {
  const term = q.value.trim(), mine = ++seq;
  if (!term) { r.innerHTML = ''; m.textContent = ''; return; }
  const res = await fetch(`search?limit=200&q=${encodeURIComponent(term)}`);
  const data = await res.json();
  if (mine !== seq) return;
  m.textContent = `${data.count} result(s) in ${data.elapsed_ms} ms`;
  r.innerHTML = data.results.map(x =>
    `<li><div class="n">${escapeHtml(x.name)}</div><div class="p">${escapeHtml(x.path)}</div></li>`).join('');
}
function escapeHtml(s) { return s.replace(/[&<>"]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c])); }
q.addEventListener('input', () => { clearTimeout(timer); timer = setTimeout(run, 60); });
</script>
"""


# ------------------------------------------------------------------- main ---


def main(argv: list[str] | None = None) -> int:
    global MAC_PREFIX, SERVER_ROOT, TOKEN, STORE, WATCHER

    parser = argparse.ArgumentParser(description="Real-time filename index over HTTP")
    parser.add_argument("--root", required=True, help="directory tree to index")
    parser.add_argument("--db", default=os.path.expanduser("~/smbsearch/index.db"))
    parser.add_argument(
        "--host",
        default="0.0.0.0",
        help="bind address (default: all interfaces)",
    )
    parser.add_argument("--port", type=int, default=8737)
    parser.add_argument(
        "--map",
        default="",
        metavar="SERVER:CLIENT",
        help="rewrite result paths, e.g. /mnt/data:/Volumes/data",
    )
    parser.add_argument("--token", default=os.environ.get("SMBSEARCH_TOKEN", ""))
    parser.add_argument(
        "--tls-cert",
        default=os.environ.get("SMBSEARCH_TLS_CERT", ""),
        metavar="PEM",
        help="serve HTTPS using this certificate (enables plaintext only when unset)",
    )
    parser.add_argument(
        "--tls-key",
        default=os.environ.get("SMBSEARCH_TLS_KEY", ""),
        metavar="PEM",
        help="private key for --tls-cert",
    )
    parser.add_argument(
        "--reconcile-hours",
        type=float,
        default=24.0,
        help="periodic full rebuild; 0 disables",
    )
    args = parser.parse_args(argv)

    SERVER_ROOT = args.root.rstrip(os.sep)
    if not os.path.isdir(SERVER_ROOT):
        parser.error(f"root is not a directory: {SERVER_ROOT}")
    if args.map:
        if ":" not in args.map:
            parser.error("--map expects SERVER:CLIENT")
        server_side, client_side = args.map.split(":", 1)
        if server_side.rstrip(os.sep) != SERVER_ROOT:
            parser.error(f"--map server side {server_side!r} does not match --root {SERVER_ROOT!r}")
        MAC_PREFIX = client_side.rstrip(os.sep)
    TOKEN = args.token

    db_path = os.path.expanduser(args.db)
    os.makedirs(os.path.dirname(os.path.abspath(db_path)), exist_ok=True)

    # .fav holds the copy of the server settings published for clients; it is
    # not part of the share's contents and must not show up in search results.
    STORE = Store(SERVER_ROOT, db_path, [os.path.join(SERVER_ROOT, ".fav")])
    watcher = Watcher(STORE)
    WATCHER = watcher
    STORE.on_dir = watcher.add_watch
    STORE.open()

    entries = STORE.count()
    if entries == 0:
        STORE.build()  # first run: blocking, ~1 min
    else:
        STORE.stats["entries"] = entries
        STORE.stats["last_build"] = STORE.built_at()
        dirs, files = STORE.conn.execute(
            "SELECT sum(is_dir), sum(1 - is_dir) FROM entries"
        ).fetchone()
        STORE.stats["dirs"], STORE.stats["files"] = dirs or 0, files or 0
        watched = STORE.watch_pass()
        log(f"loaded existing index ({entries} entries, {watched} dirs watched)")
        if time.time() - STORE.stats["last_build"] > 600:
            log("reconciling index in the background")
            threading.Thread(target=STORE.build, daemon=True).start()

    primed = watcher.prime_polled()
    if primed:
        log(f"primed {primed} polled dirs")

    watcher.start()
    threading.Thread(target=watcher.poll_loop, name="poll", daemon=True).start()
    log(f"watching {SERVER_ROOT} ({len(watcher.path_wd)} dirs, {len(watcher.unwatched)} polled)")

    context = None
    if args.tls_cert:
        if not args.tls_key:
            parser.error("--tls-cert requires --tls-key")
        try:
            context = tls_context(args.tls_cert, args.tls_key)
        except (OSError, ssl.SSLError) as exc:
            parser.error(f"cannot load TLS certificate: {exc}")

    httpd = Server((args.host, args.port), Handler)
    httpd.daemon_threads = True
    httpd.tls_context = context
    threading.Thread(target=httpd.serve_forever, name="http", daemon=True).start()
    scheme = "https" if context is not None else "http"
    log(f"listening on {scheme}://{args.host}:{args.port}/")
    if context is not None:
        log(f"tls certificate sha256 {cert_fingerprint(args.tls_cert)}")
    if not TOKEN:
        log("warning: no --token; anyone who reaches this port can read the file index")

    stop = threading.Event()

    def shutdown(signum, _frame):
        log(f"signal {signum}, stopping")
        stop.set()

    signal.signal(signal.SIGTERM, shutdown)
    signal.signal(signal.SIGINT, shutdown)

    def reconcile() -> None:
        interval = args.reconcile_hours * 3600
        if interval <= 0:
            return
        while not stop.wait(min(interval, 3600)):
            if time.time() - STORE.stats["last_build"] >= interval:
                log("periodic rebuild")
                try:
                    STORE.build()
                except Exception as exc:  # keep serving the old index
                    log(f"rebuild failed: {exc}")

    threading.Thread(target=reconcile, name="reconcile", daemon=True).start()

    def maintain() -> None:
        while not stop.wait(300):
            STORE.prune_journal()

    threading.Thread(target=maintain, name="maintain", daemon=True).start()

    stop.wait()
    watcher.stop.set()
    httpd.shutdown()
    return 0


if __name__ == "__main__":
    sys.exit(main())
