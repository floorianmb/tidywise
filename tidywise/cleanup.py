"""Find what can go: files that exist twice, and installers nobody needs any more.

It only ever looks and reports. A file goes to the Trash when the person says so for that file, never on its
own, and never the last copy. Files the person asked to leave alone are not looked at.
"""
from __future__ import annotations

import ctypes
import filecmp
import hashlib
import os
import re
import shutil
import stat
import time
from collections import defaultdict
from dataclasses import dataclass, field
from pathlib import Path

from . import locate, organize
from .config import Config
from .store import Store, now_iso

INSTALLERS = {".dmg", ".pkg", ".mpkg", ".xip"}
OLD_AFTER_DAYS = 30
_COPY = re.compile(r"(?i)( ?\(\d+\)|[ _-](copy|kopie)( \d+)?| \d{1,2})$")  # “bill (1)”, “bill copy”, “bill 2”


@dataclass
class Found:
    """One file, as the cleanup shows it."""
    path: Path
    size: int
    added: float         # when it came to this folder (created here, or last changed)
    ino: tuple[int, int]
    row: object = None   # its entry in the database, if it has one


@dataclass
class Report:
    duplicates: list[list[Found]] = field(default_factory=list)  # each group: the one to keep first
    installers: list[Found] = field(default_factory=list)

    @property
    def bytes(self) -> int:
        """How much space it would free at most. A duplicate installer counts once."""
        sizes = {f.path: f.size for group in self.duplicates for f in group[1:]}
        sizes |= {f.path: f.size for f in self.installers}
        return sum(sizes.values())


def _files(cfg: Config, store: Store) -> list[Found]:
    """The sorted files, and the loose ones that have sat long enough. Not the ones the person keeps."""
    rows = {}
    for r in store.moved():
        rows[Path(r["cur_path"])] = r
    for p in organize.candidates(cfg, store):
        rows.setdefault(p, store.planned_for(str(p)))
    out, seen = [], set()
    for path, row in rows.items():
        try:
            st = path.lstat()
        except OSError:
            continue
        ino = (st.st_dev, st.st_ino)
        if not stat.S_ISREG(st.st_mode) or not st.st_size or ino in seen or locate.only_in_cloud(st):
            continue
        if locate.is_private(cfg, path):
            continue
        seen.add(ino)  # two names for one file take no extra space
        out.append(Found(path, st.st_size, max(getattr(st, "st_birthtime", 0), st.st_mtime), ino, row))
    return out


def _checksum(store: Store, f: Found) -> str | None:
    """SHA-256 of the content, remembered as long as the file doesn't change."""
    try:
        st = f.path.stat()
        old = store.db.execute("SELECT * FROM checksums WHERE path=?", (str(f.path),)).fetchone()
        if old and (old["size"], old["mtime"]) == (st.st_size, st.st_mtime):
            return old["sha256"]
        with open(f.path, "rb") as fh:
            value = hashlib.file_digest(fh, "sha256").hexdigest()
    except OSError:
        return None
    store.db.execute("INSERT OR REPLACE INTO checksums(path, size, mtime, sha256) VALUES(?,?,?,?)",
                     (str(f.path), st.st_size, st.st_mtime, value))
    store.commit()
    return value


def _keep_first(f: Found) -> tuple:
    """Which of several copies stays: a sorted one before a loose one, a sorted one with a topic before the
    inbox, the original before “bill (1)”, then the older one."""
    sorted_file = f.row is not None and f.row["status"] == "moved"
    return (not sorted_file, f.path.parent.name == "_inbox", bool(_COPY.search(f.path.stem)), f.added, str(f.path))


def report(cfg: Config, store: Store) -> Report:
    files = _files(cfg, store)
    by_size: dict[int, list[Found]] = defaultdict(list)
    for f in files:
        by_size[f.size].append(f)
    alike = [g for g in by_size.values() if len(g) > 1]
    out = Report()
    for group in alike:
        by_content: dict[str, list[Found]] = defaultdict(list)
        for f in group:
            if value := _checksum(store, f):
                by_content[value].append(f)
        out.duplicates += [sorted(same, key=_keep_first) for same in by_content.values() if len(same) > 1]
    out.duplicates.sort(key=lambda g: -g[0].size * (len(g) - 1))
    limit = time.time() - OLD_AFTER_DAYS * 86400
    out.installers = sorted((f for f in files if f.path.suffix.lower() in INSTALLERS and f.added < limit),
                            key=lambda f: -f.size)
    paths = {str(f.path) for f in files}
    gone = [r["path"] for r in store.db.execute("SELECT path FROM checksums") if r["path"] not in paths]
    store.db.executemany("DELETE FROM checksums WHERE path=?", [(p,) for p in gone])
    store.commit()
    return out


def to_dict(cfg: Config, rep: Report) -> dict:
    def item(f: Found) -> dict:
        moved = f.row is not None and f.row["status"] == "moved"
        return {"path": str(f.path), "name": f.path.name, "size": f.size, "added": f.added, "sorted": moved,
                "topic": f.row["topic"] if moved and f.path.parent != cfg.inbox_dir else None}
    return {"duplicates": [[item(f) for f in g] for g in rep.duplicates],
            "installers": [item(f) for f in rep.installers], "bytes": rep.bytes}


# --- To the Trash, and back ------------------------------------------------------------------------

def _move_to_trash(path: Path) -> Path:
    """Ask macOS to put a file in the Trash. Returns where it is there."""
    objc = ctypes.CDLL("/usr/lib/libobjc.A.dylib")
    ctypes.CDLL("/System/Library/Frameworks/Foundation.framework/Foundation")
    P = ctypes.c_void_p
    objc.objc_getClass.restype = objc.sel_registerName.restype = P
    objc.objc_getClass.argtypes = objc.sel_registerName.argtypes = [ctypes.c_char_p]
    objc.objc_autoreleasePoolPush.restype = P
    objc.objc_autoreleasePoolPop.argtypes = [P]

    def send(target, name: str, *args, returns=P, types=()):
        call = ctypes.CFUNCTYPE(returns, P, P, *types)(("objc_msgSend", objc))
        return call(target, objc.sel_registerName(name.encode()), *args)

    pool = objc.objc_autoreleasePoolPush()
    try:
        text = send(objc.objc_getClass(b"NSString"), "stringWithUTF8String:", os.fsencode(path), types=(ctypes.c_char_p,))
        url = send(objc.objc_getClass(b"NSURL"), "fileURLWithPath:", text, types=(P,))
        manager = send(objc.objc_getClass(b"NSFileManager"), "defaultManager")
        result, error = P(), P()
        ok = send(manager, "trashItemAtURL:resultingItemURL:error:", url, ctypes.byref(result), ctypes.byref(error),
                  returns=ctypes.c_bool, types=(P, P, P))
        if not ok:
            why = send(send(error, "localizedDescription"), "UTF8String", returns=ctypes.c_char_p) if error else b""
            raise OSError((why or b"macOS refused").decode())
        return Path(os.fsdecode(send(send(result, "path"), "UTF8String", returns=ctypes.c_char_p)))
    finally:
        objc.objc_autoreleasePoolPop(pool)


def trash(cfg: Config, store: Store, paths: list[str | Path]) -> list[int]:
    """Put files from the report in the Trash. Only what the report lists right now can go, and of every group
    of duplicates one stays – compared byte by byte once more just before. Returns numbers for `restore`."""
    wanted = list(dict.fromkeys(Path(os.path.abspath(Path(p).expanduser())) for p in paths))
    rep = report(cfg, store)
    installers = {f.path: f for f in rep.installers}
    groups = {f.path: g for g in rep.duplicates for f in g}
    unknown = [p for p in wanted if p not in installers and p not in groups]
    if unknown:
        raise SystemExit(f"{unknown[0].name} is neither a duplicate nor an old installer (any more). Nothing was moved.")
    done = []
    for path in wanted:
        if path in installers:
            found = installers[path]
        else:
            others = [f for f in groups[path] if f.path not in wanted]
            if not any(_same_content(path, f.path) for f in others):
                print(f"  ! {path.name} stays: no other copy would be left.")
                continue
            found = next(f for f in groups[path] if f.path == path)
        ino, birth = locate.identity(path) or (None, None)
        try:
            now_at = _move_to_trash(path)
        except OSError as e:
            print(f"  ! {path.name}: {e}")
            continue
        row = found.row
        cur = store.db.execute("INSERT INTO trashed(at, file_id, status, path, trash_path, ino, birth) VALUES(?,?,?,?,?,?,?)",
                               (now_iso(), row["id"] if row else None, row["status"] if row else None, str(path),
                                str(now_at), ino, birth))
        if row:
            store.update_file(row["id"], status="trashed")
        store.log_move("trash", row["id"] if row else 0, str(path), str(now_at))
        store.commit()
        done.append(cur.lastrowid)
    return done


def _same_content(a: Path, b: Path) -> bool:
    try:
        return not os.path.samefile(a, b) and filecmp.cmp(a, b, shallow=False)
    except OSError:
        return False


def restore(store: Store, ids: list[int]) -> list[str]:
    """Take files out of the Trash again, back to where they were."""
    out = []
    for r in store.db.execute("SELECT * FROM trashed ORDER BY id DESC").fetchall():
        if r["id"] not in ids:
            continue
        src, dst = Path(r["trash_path"]), organize._unique(Path(r["path"]))
        try:
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.move(str(src), str(dst))
        except OSError as e:
            hint = "" if isinstance(e, FileNotFoundError) else " Open the Trash in Finder and choose Put Back there."
            print(f"  ! {dst.name}: {'no longer in the Trash' if not hint else e}.{hint}")
            continue
        _back(store, r, dst)
        store.log_move("restore", r["file_id"] or 0, str(src), str(dst))
        store.commit()
        out.append(str(dst))
    return out


def notice_restored(store: Store) -> None:
    """Files taken out of the Trash in Finder (“Put Back”) are known again."""
    for r in store.db.execute("SELECT * FROM trashed").fetchall():
        if r["ino"] and locate.identity(r["path"]) == (r["ino"], r["birth"]):  # that file, not a new one of the same name
            _back(store, r, Path(r["path"]))
    store.commit()


def _back(store: Store, r, path: Path) -> None:
    row = store.get_file(r["file_id"]) if r["file_id"] else None
    if row and row["status"] == "trashed":
        if r["status"] == "moved":
            store.update_file(row["id"], status="moved", cur_path=str(path))
        else:
            store.update_file(row["id"], status=r["status"], orig_path=str(path))
    store.db.execute("DELETE FROM trashed WHERE id=?", (r["id"],))
