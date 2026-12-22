"""The text of the sorted files, so that a search also finds words inside them.

It stays in Tidywise's database on this Mac. IBANs and long ID numbers are left out, like in the summaries.
Switching `index_content` off deletes everything stored here.
"""
from __future__ import annotations

import os
import re
import sqlite3
import time
import unicodedata
from pathlib import Path

from . import extract, locate, telemetry
from .config import Config
from .store import Store

MAX_FILE_BYTES = 100_000_000
SECONDS_PER_RUN = 60  # an archive with thousands of files is read over several runs


def update(cfg: Config, store: Store, seconds: float = SECONDS_PER_RUN) -> int:
    """Read the sorted files that are new or changed, and forget the ones that are no longer sorted.
    Returns how many were read."""
    if not store.has_fulltext:
        return 0
    if not cfg.index_content:
        clear(store)
        return 0
    db = store.db
    known = {r["file_id"]: (r["size"], r["mtime"]) for r in db.execute("SELECT * FROM file_text_state")}
    due, keep = [], set()
    for r in store.moved():
        path = Path(r["cur_path"])
        try:
            st = os.stat(path)
        except FileNotFoundError:
            # Moved where Tidywise doesn't look (the private folder, the Trash) or deleted: forget its text.
            # Only while the archive itself is there – a drive that isn't plugged in proves nothing.
            if not cfg.topics_dir.is_dir():
                keep.add(r["id"])
            continue
        except OSError:
            keep.add(r["id"])
            continue
        keep.add(r["id"])
        if known.get(r["id"]) != (st.st_size, st.st_mtime) and not locate.only_in_cloud(st):
            due.append((r["id"], path, st))
    for file_id in set(known) - keep:
        db.execute("DELETE FROM file_text WHERE rowid=?", (file_id,))
        db.execute("DELETE FROM file_text_state WHERE file_id=?", (file_id,))
    store.commit()

    from .organize import redact
    started, done = time.monotonic(), 0
    for file_id, path, st in due:
        if time.monotonic() - started > seconds:
            break
        telemetry.set_activity(cfg, "Reading sorted files", path.name, done, len(due))
        text = redact(_nfc(extract.full_text(path))) if st.st_size <= MAX_FILE_BYTES else ""
        db.execute("DELETE FROM file_text WHERE rowid=?", (file_id,))
        if text:
            db.execute("INSERT INTO file_text(rowid, content) VALUES(?,?)", (file_id, text))
        db.execute("INSERT OR REPLACE INTO file_text_state(file_id, size, mtime) VALUES(?,?,?)",
                   (file_id, st.st_size, st.st_mtime))
        store.commit()  # don't hold a write lock while the next file is being read
        done += 1
    return done


def clear(store: Store) -> bool:
    """Delete all stored text – also from the free space inside the database file. Returns whether there was any."""
    if not store.has_fulltext or not store.db.execute("SELECT 1 FROM file_text_state LIMIT 1").fetchone():
        return False
    store.db.execute("DROP TABLE file_text")
    store.db.execute("DELETE FROM file_text_state")
    store.has_fulltext = store._create_fulltext()
    store.commit()
    store.db.execute("VACUUM")
    return True


# --- Searching -------------------------------------------------------------------------------------

def _nfc(s: str) -> str:
    """One way of writing “ä” (macOS has two, and file names come in both)."""
    return unicodedata.normalize("NFC", s)


def _query(word: str) -> str | None:
    """A word as the text index understands it: “web_host” → "web" "host"* (a phrase, the last part open-ended)."""
    parts = re.findall(r"\w+", word.replace("_", " "))
    return '"' + " ".join(parts) + '"*' if parts else None


def matches(con: sqlite3.Connection, words: list[str]) -> tuple[list[set[int]], dict[int, float]]:
    """For each word, the files that contain it – and for each file how well it fits (lower is better).
    Empty when nothing is indexed."""
    queries = [_query(w) for w in words]
    try:
        per_word = [{r[0] for r in con.execute("SELECT rowid FROM file_text WHERE file_text MATCH ?", (q,))} if q else set()
                    for q in queries]
        together = " OR ".join(q for q in queries if q)
        rank = dict(con.execute("SELECT rowid, rank FROM file_text WHERE file_text MATCH ?", (together,)).fetchall()
                    ) if together else {}
    except sqlite3.OperationalError:  # a database from before 0.6.0, or SQLite without full-text search
        return [set() for _ in words], {}
    return per_word, rank


def search(con: sqlite3.Connection, rows: list, words: list[str], about) -> list[tuple[sqlite3.Row, bool]]:
    """The rows in which every word occurs somewhere, best first: words in the file's name, then in what is
    known about it (`about(row)`: summary, topic …), then in its text. Rows come in newest first and stay that
    way among equals. With each row: was the text needed to find it?"""
    if not words:
        return [(r, False) for r in rows]
    inside, rank = matches(con, [_nfc(w) for w in words])
    words = [_nfc(w).casefold() for w in words]
    hits = []
    for r in rows:
        name, hay = _nfc(r["name"]).casefold(), _nfc(about(r)).casefold()
        if all(w in name for w in words):
            hits.append((0, 0.0, r))
        elif all(w in name or w in hay for w in words):
            hits.append((1, 0.0, r))
        elif all(w in name or w in hay or r["id"] in ids for w, ids in zip(words, inside)):
            hits.append((2, rank.get(r["id"], 0.0), r))
    hits.sort(key=lambda h: h[:2])
    return [(r, tier == 2) for tier, _, r in hits]
