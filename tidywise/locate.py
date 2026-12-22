"""Find a file again after it was renamed or moved in Finder.

macOS gives every file a number that stays the same through a rename and a move on the same drive, and can say
where the file with that number is now. That takes one question per file – no searching through folders.
"""
from __future__ import annotations

import os
import stat
from pathlib import Path

from .config import Config

_F_GETPATH = 50        # fcntl: the path of an open file
_O_EVTONLY = 0x8000    # open only to ask about it: reads nothing and doesn't keep a drive from being ejected
_SF_DATALESS = 0x40000000  # the content is only in iCloud; reading it would download it


def identity(path: str | os.PathLike) -> tuple[int, float] | None:
    """What stays the same when the file is renamed or moved: its number, and when it was created (numbers
    can be used again on some drives). None if it can't be looked at or this system doesn't know."""
    try:
        st = os.lstat(path)
    except OSError:
        return None
    birth = getattr(st, "st_birthtime", None)
    return (st.st_ino, birth) if birth is not None and stat.S_ISREG(st.st_mode) else None


def current_path(ino: int | None, birth: float | None, drive: str | os.PathLike) -> Path | None:
    """Where the file with this identity is now, on the drive that `drive` is on. None if it is gone."""
    if not ino or birth is None:
        return None
    try:
        import fcntl
        fd = os.open(f"/.vol/{os.stat(drive).st_dev}/{ino}", os.O_RDONLY | _O_EVTONLY)
    except (OSError, ImportError):
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or getattr(st, "st_birthtime", None) != birth:
            return None
        return Path(os.fsdecode(fcntl.fcntl(fd, _F_GETPATH, bytes(1024)).split(b"\0", 1)[0]))
    except OSError:
        return None
    finally:
        os.close(fd)


def _inside(path: Path, folder: Path) -> bool:
    if folder in path.parents:
        return True
    try:  # the system names the folder by its real path (/private/tmp), the settings maybe by another
        return folder.resolve() in path.parents
    except OSError:
        return False


def is_private(cfg: Config, path: Path) -> bool:
    return any(_inside(path, cfg.root / name) for name in ("_private", "_privat"))


def in_trash(path: Path) -> bool:
    return ".Trash" in path.parts or ".Trashes" in path.parts


def follow(cfg: Config, ino: int | None, birth: float | None) -> Path | None:
    """Like `current_path`, for a sorted file – but a file in the Trash counts as gone, and where something
    is inside the private folder is nobody's business."""
    drive = cfg.topics_dir if cfg.topics_dir.is_dir() else cfg.root
    path = current_path(ino, birth, drive)
    return None if path is None or in_trash(path) or is_private(cfg, path) else path


def only_in_cloud(st: os.stat_result) -> bool:
    return bool(getattr(st, "st_flags", 0) & _SF_DATALESS)
