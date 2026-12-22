"""Better names for files called “scan_0043.pdf” – as a suggestion, never on their own."""
from __future__ import annotations

import re
import unicodedata
from pathlib import Path

MAX_LENGTH = 80

# Asked only for files whose name says nothing, so that it costs nothing for the others.
INSTRUCTION = """
better_name: the file's name says nothing about its content. Suggest a better one in {language}: 2 to 6 words that name
the document, without extension. If the document itself states its date, put it in front as YYYY-MM, for example
"2026-11 Electricity bill". Leave it empty if you can't tell what the file is."""

# Words a scanner, a phone or a “Save as” dialog puts there.
EMPTY_WORDS = set("""scan scans scanned scanner gescannt img image images bild pic picture photo foto doc document documents
dokument dokumente file files datei download downloads unbenannt untitled unnamed noname screenshot bildschirmfoto
bildschirmaufnahme screen shot recording aufnahme pdf print printout ausdruck druck output export attachment anhang new
neu neues copy kopie final version page seite text temp tmp at um am pm uhr of von the""".split())

# Pictures straight from a camera keep their names: photo libraries go by them, and a Live Photo is two files
# that belong together through their name.
_CAMERA = re.compile(r"(?i)(img|dsc|dscf|dscn|pxl|mvi|gopr|dji)[_-]?\d")
_UUID = re.compile(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}")


def _random(token: str) -> bool:
    """“9f3a77c1”, “x7Kq2mZ91b” – letters and digits in no order a person would write."""
    if re.fullmatch(r"[0-9a-f]{8,}", token) and re.search(r"\d", token):
        return True
    return len(token) >= 10 and len(re.findall(r"[^\W\d_]+|\d+", token)) >= 4


def says_nothing(name: str) -> bool:
    """Is this a name nobody could find the file by – “scan_0043”, “document (3)”, “9f3a77c1-…”?"""
    p = Path(unicodedata.normalize("NFC", name))
    if _CAMERA.match(p.stem) and p.suffix.lower() not in (".pdf", ".docx", ".txt"):
        return False
    tokens = [t for t in re.split(r"[\W_]+", _UUID.sub(" ", p.stem.casefold())) if t and not _random(t)]
    words = [w for t in tokens for w in re.split(r"\d+", t) if len(w) > 1]
    return all(w in EMPTY_WORDS for w in words)


def clean(proposed: str, current: str) -> str | None:
    """A usable file name out of what the model (or the person) wrote, with the extension the file has.
    None if nothing useful is left."""
    ext = Path(current).suffix
    s = unicodedata.normalize("NFC", proposed)
    s = re.sub(r"[/\\:\x00-\x1f\x7f]+", " ", s)
    s = " ".join(s.split())
    if ext and s.lower().endswith(ext.lower()):
        s = s[:-len(ext)]
    s = s.strip(" .\"'“”„")[:MAX_LENGTH].rstrip(" .")
    if not s or s + ext == unicodedata.normalize("NFC", current):
        return None
    return s + ext


def suggestion(proposed: str, current: str) -> str | None:
    """Like `clean`, for a name the model came up with: it also has to say something, and no secrets."""
    from .organize import REDACTED, redact
    name = clean(proposed, current)
    if name is None or name.casefold() == current.casefold() or REDACTED in redact(name) or says_nothing(name):
        return None
    return name
