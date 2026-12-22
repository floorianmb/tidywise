from __future__ import annotations

import json
import sqlite3
from datetime import datetime
from pathlib import Path

SCHEMA = """
CREATE TABLE IF NOT EXISTS files(
    id INTEGER PRIMARY KEY,
    orig_path TEXT NOT NULL,
    cur_path TEXT,
    name TEXT NOT NULL,
    ext TEXT,
    size INTEGER,
    mtime REAL,
    topic TEXT,
    new_topic TEXT,
    summary TEXT,
    keywords TEXT,
    source_url TEXT,
    confidence REAL,
    status TEXT NOT NULL,          -- planned | moved | kept (stays where it is) | trashed | undone (older installs)
    classified_at TEXT,
    moved_at TEXT,
    new_name TEXT,                 -- a better file name the model suggests; nothing is renamed without an OK
    ino INTEGER,                   -- what a sorted file is on the disk (see locate.py): stays the same when
    birth REAL                     -- the person renames or moves it in Finder
);
CREATE INDEX IF NOT EXISTS files_orig ON files(orig_path, status);
CREATE TABLE IF NOT EXISTS links(
    url TEXT PRIMARY KEY,
    title TEXT,
    domain TEXT,
    topic TEXT,
    first_visit TEXT,
    last_visit TEXT,
    visits INTEGER
);
CREATE TABLE IF NOT EXISTS searches(
    term TEXT NOT NULL,
    at TEXT NOT NULL,
    PRIMARY KEY(term, at)
);
CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT);
-- What the person decided about a file's topic (see learn.py). One row per file: the last word counts.
-- It outlives the file's entry (then file_id is NULL).
CREATE TABLE IF NOT EXISTS decisions(
    id INTEGER PRIMARY KEY,
    file_id INTEGER UNIQUE,
    at TEXT NOT NULL,
    name TEXT NOT NULL,
    domain TEXT,                   -- where the file was downloaded from
    suggested TEXT,                -- what Tidywise had chosen
    topic TEXT NOT NULL            -- what the person chose
);
-- Which version of a file is in the text index (see fulltext.py), also for files without any text.
CREATE TABLE IF NOT EXISTS file_text_state(file_id INTEGER PRIMARY KEY, size INTEGER, mtime REAL);
-- Checksums of files that have the same size as another one (see cleanup.py).
CREATE TABLE IF NOT EXISTS checksums(path TEXT PRIMARY KEY, size INTEGER, mtime REAL, sha256 TEXT NOT NULL);
-- Files the person put in the Trash through Tidywise, to be able to take that back.
CREATE TABLE IF NOT EXISTS trashed(
    id INTEGER PRIMARY KEY,
    at TEXT NOT NULL,
    file_id INTEGER,               -- NULL for a loose file Tidywise had no entry for
    status TEXT,                   -- the entry's status before
    path TEXT NOT NULL,
    trash_path TEXT NOT NULL,
    ino INTEGER,
    birth REAL
);
"""

# Columns that databases from before 0.6.0 don't have yet.
ADDED_COLUMNS = {"new_name": "TEXT", "ino": "INTEGER", "birth": "REAL"}

FULLTEXT = """CREATE VIRTUAL TABLE IF NOT EXISTS file_text
              USING fts5(content, tokenize = "unicode61 remove_diacritics 2")"""


def now_iso() -> str:
    return datetime.now().isoformat(timespec="seconds")


class Store:
    def __init__(self, path: Path):
        path.parent.mkdir(parents=True, exist_ok=True)
        self.db = sqlite3.connect(path, timeout=60)
        self.db.row_factory = sqlite3.Row
        self.db.executescript(SCHEMA)
        self._add_columns()
        self.has_fulltext = self._create_fulltext()
        self.log_path = path.with_name("moves.jsonl")

    def _add_columns(self) -> None:
        have = {r["name"] for r in self.db.execute("PRAGMA table_info(files)")}
        for name, kind in ADDED_COLUMNS.items():
            if name not in have:
                try:
                    self.db.execute(f"ALTER TABLE files ADD COLUMN {name} {kind}")
                except sqlite3.OperationalError as e:
                    if "duplicate column" not in str(e):  # another run added it a moment ago
                        raise
        self.db.commit()

    def _create_fulltext(self) -> bool:
        try:
            self.db.execute(FULLTEXT)
            self.db.execute("SELECT rowid FROM file_text LIMIT 1")
            return True
        except sqlite3.OperationalError as e:
            if "no such module" not in str(e):
                raise
            return False  # a Python whose SQLite was built without full-text search: everything else works

    def commit(self) -> None:
        self.db.commit()

    # meta
    def get_meta(self, key: str, default: str | None = None) -> str | None:
        row = self.db.execute("SELECT value FROM meta WHERE key=?", (key,)).fetchone()
        return row["value"] if row else default

    def set_meta(self, key: str, value: str) -> None:
        self.db.execute("INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", (key, value))

    # files
    def planned_for(self, orig_path: str) -> sqlite3.Row | None:
        return self.db.execute(
            "SELECT * FROM files WHERE orig_path=? AND status='planned' ORDER BY id DESC LIMIT 1", (orig_path,)
        ).fetchone()

    def drop_planned(self, orig_path: str | None = None) -> None:
        where, params = ("status='planned'", ()) if orig_path is None else ("status='planned' AND orig_path=?", (orig_path,))
        self.db.execute(f"UPDATE decisions SET file_id=NULL WHERE file_id IN (SELECT id FROM files WHERE {where})", params)
        self.db.execute(f"DELETE FROM files WHERE {where}", params)

    def add_planned(self, **f) -> int:
        f.setdefault("status", "planned")
        f.setdefault("classified_at", now_iso())
        if isinstance(f.get("keywords"), list):
            f["keywords"] = ", ".join(f["keywords"])
        cols = ",".join(f)
        cur = self.db.execute(f"INSERT INTO files({cols}) VALUES({','.join('?' * len(f))})", tuple(f.values()))
        return cur.lastrowid

    def planned(self) -> list[sqlite3.Row]:
        return self.db.execute("SELECT * FROM files WHERE status='planned' ORDER BY id").fetchall()

    def moved(self) -> list[sqlite3.Row]:
        return self.db.execute("SELECT * FROM files WHERE status='moved' ORDER BY moved_at, id").fetchall()

    def kept(self) -> list[sqlite3.Row]:
        """Files the person wants left where they are. `cur_path` is where each one sits."""
        return self.db.execute("SELECT * FROM files WHERE status='kept' ORDER BY id").fetchall()

    def drop_file(self, file_id: int) -> None:
        self.db.execute("UPDATE decisions SET file_id=NULL WHERE file_id=?", (file_id,))
        self.db.execute("DELETE FROM files WHERE id=?", (file_id,))

    # decisions
    def add_decision(self, file_id: int | None, name: str, domain: str | None, suggested: str | None, topic: str) -> None:
        """Remember what the person chose. For a file decided on before, only the topic changes."""
        self.db.execute(
            """INSERT INTO decisions(file_id, at, name, domain, suggested, topic) VALUES(?,?,?,?,?,?)
               ON CONFLICT(file_id) DO UPDATE SET at=excluded.at, topic=excluded.topic""",
            (file_id, now_iso(), name, domain, suggested, topic))

    def decisions(self) -> list[sqlite3.Row]:
        """Newest first."""
        return self.db.execute("SELECT * FROM decisions ORDER BY at DESC, id DESC").fetchall()

    def get_file(self, file_id: int) -> sqlite3.Row | None:
        return self.db.execute("SELECT * FROM files WHERE id=?", (file_id,)).fetchone()

    def update_file(self, file_id: int, **f) -> None:
        sets = ",".join(f"{k}=?" for k in f)
        self.db.execute(f"UPDATE files SET {sets} WHERE id=?", (*f.values(), file_id))

    def log_move(self, action: str, file_id: int, src: str, dst: str) -> None:
        with open(self.log_path, "a", encoding="utf-8") as fh:
            fh.write(json.dumps({"at": now_iso(), "action": action, "id": file_id, "src": src, "dst": dst}, ensure_ascii=False) + "\n")

    # links
    def link(self, url: str) -> sqlite3.Row | None:
        return self.db.execute("SELECT * FROM links WHERE url=?", (url,)).fetchone()

    def upsert_link(self, url: str, title: str, domain: str, topic: str | None, first: str, last: str, visits: int) -> None:
        self.db.execute(
            """INSERT INTO links(url,title,domain,topic,first_visit,last_visit,visits) VALUES(?,?,?,?,?,?,?)
               ON CONFLICT(url) DO UPDATE SET title=excluded.title, last_visit=max(last_visit, excluded.last_visit),
               visits=visits+excluded.visits, topic=coalesce(links.topic, excluded.topic)""",
            (url, title, domain, topic, first, last, visits),
        )

    def add_search(self, term: str, at: str) -> None:
        self.db.execute("INSERT OR IGNORE INTO searches(term, at) VALUES(?,?)", (term, at))
