"""Learn from what the person decides: which topic they give a file, and which new topics keep coming up.

Three things come out of it. Similar earlier decisions go along as examples when the model looks at the next
file. When files from one website keep ending up in the same topic, the app offers a rule. And when the model
proposes the same new topic for several files, the app offers to create it. Nothing here changes a setting on
its own.
"""
from __future__ import annotations

import difflib
import json
import re
from collections import Counter, defaultdict
from pathlib import Path
from urllib.parse import urlsplit

from . import config
from .config import Config, Rule, Topic, domain_matches, slugify
from .names import EMPTY_WORDS
from .store import Store

MAX_EXAMPLES = 4
RULE_AFTER = 3   # decisions that agree before a rule is offered
TOPIC_AFTER = 3  # files that want the same new topic before it is offered
NEW_TOPICS = ("new", "neu")  # what the model answers when no topic fits (older databases: "neu")

# Anything can come from these: three invoices out of a mailbox say nothing about the fourth attachment.
MIXED_SOURCES = ("mail.google.com", "googleusercontent.com", "drive.google.com", "docs.google.com", "dropbox.com",
                 "dropboxusercontent.com", "icloud.com", "icloud-content.com", "wetransfer.com", "outlook.com",
                 "outlook.live.com", "outlook.office.com", "outlook.office365.com", "attachments.office.net",
                 "onedrive.live.com", "sharepoint.com", "web.whatsapp.com", "slack.com", "slack-files.com",
                 "amazonaws.com", "cloudfront.net")


def domain_of(url: str | None) -> str | None:
    """“https://www.City-Utilities.example/bill?id=4” → “city-utilities.example”."""
    try:
        parts = urlsplit(url or "")
        host = parts.hostname if parts.scheme in ("http", "https") else None
    except ValueError:
        return None
    return host.removeprefix("www.").rstrip(".") or None if host else None


# --- Decisions as examples -------------------------------------------------------------------------

def _words(name: str) -> set[str]:
    """The words of a file name that say something: no extension, numbers, single letters or “scan”."""
    return {w for w in re.split(r"[\W\d_]+", Path(name).stem.casefold()) if len(w) > 1 and w not in EMPTY_WORDS}


def remember(store: Store, row, topic: str) -> None:
    """The person gave this file its topic (by choosing it, or by dragging the file into the topic's folder)."""
    store.add_decision(row["id"], Path(row["orig_path"]).name, domain_of(row["source_url"]), row["topic"], topic)


def similar(cfg: Config, store: Store, name: str, sources: list[str]) -> list:
    """Earlier decisions about files like this one: from the same website, or with a similar name."""
    domains = {d for s in sources if (d := domain_of(s))}
    words = _words(name)
    scored = []
    for d in store.decisions():
        if d["topic"] not in cfg.slugs:
            continue
        theirs = _words(d["name"])
        overlap = len(words & theirs) / min(len(words), len(theirs)) if words and theirs else 0.0
        same_site = d["domain"] in domains
        if same_site or overlap >= 0.5:
            scored.append((same_site + 2 * overlap, d))
    scored.sort(key=lambda s: -s[0])  # stable: of equally similar ones the newest decision comes first
    return [d for _, d in scored[:MAX_EXAMPLES]]


def examples_text(decisions: list) -> str:
    if not decisions:
        return ""
    lines = [json.dumps({"filename": d["name"], **({"from": d["domain"]} if d["domain"] else {}), "topic": d["topic"]},
                        ensure_ascii=False) for d in decisions]
    return ("\n\nThe person sorted similar files themselves. Follow these decisions if this file is of the same kind:\n"
            + "\n".join(lines))


# --- Rules -----------------------------------------------------------------------------------------

def rule_for(cfg: Config, sources: list[str]) -> Rule | None:
    """The person's rule for files from this website. The most specific one wins (“shop.example.com”
    before “example.com”)."""
    domains = [d for s in sources if (d := domain_of(s))]
    hits = [r for r in cfg.rules if any(domain_matches(d, r.domain) for d in domains)]
    return max(hits, key=lambda r: len(r.domain), default=None)


def rule_suggestions(cfg: Config, store: Store) -> list[dict]:
    """Websites whose files the person has sorted into one and the same topic at least RULE_AFTER times."""
    dismissed = _dismissed(store, "rules_dismissed")
    by_domain: dict[str, list[str]] = defaultdict(list)
    for d in store.decisions():
        if d["domain"]:
            by_domain[d["domain"]].append(d["topic"])
    return [{"domain": domain, "topic": topics[0], "count": len(topics)}
            for domain, topics in sorted(by_domain.items())
            if len(topics) >= RULE_AFTER and len(set(topics)) == 1 and topics[0] in cfg.slugs
            and domain not in dismissed
            and not any(domain_matches(domain, r.domain) for r in cfg.rules)
            and not any(domain_matches(domain, m) for m in MIXED_SOURCES)]


def add_rule(cfg: Config, store: Store, domain: str, topic: str) -> tuple[Config, int]:
    """Files from this website always get this topic – the open suggestions included. Returns the new
    settings and how many open suggestions changed."""
    rules = [r for r in cfg.rules if r.domain != config.clean_domain(domain)] + [Rule(config.clean_domain(domain), topic)]
    cfg = _save(cfg, rules=[{"domain": r.domain, "topic": r.topic} for r in rules])
    changed = 0
    for row in store.planned():
        rule = rule_for(cfg, [row["source_url"] or ""])
        if rule and rule.domain == config.clean_domain(domain) and (row["topic"], row["confidence"]) != (topic, 1.0):
            store.update_file(row["id"], topic=topic, confidence=1.0, new_topic=None)
            changed += 1
    dismiss(store, "rules_dismissed", config.clean_domain(domain))  # removed again later, it isn't offered once more
    return cfg, changed


def remove_rule(cfg: Config, domain: str) -> Config:
    domain = config.clean_domain(domain)
    if not any(r.domain == domain for r in cfg.rules):
        raise SystemExit(f"There is no rule for {domain}. Show them: tidywise rules")
    return _save(cfg, rules=[{"domain": r.domain, "topic": r.topic} for r in cfg.rules if r.domain != domain])


# --- New topics ------------------------------------------------------------------------------------

def _topic_words(name: str) -> frozenset[str]:
    words = (w for w in re.split(r"[\W_]+", name.casefold()) if len(w) > 2 and w not in ("and", "und", "the", "der", "die", "das"))
    return frozenset(w[:-1] if len(w) > 4 and w.endswith("s") else w for w in words)


def _same_topic(a: str, b: str) -> bool:
    """“Housing” – “housing & rent” – “Housings”: different words for one topic?"""
    x, y = _topic_words(a), _topic_words(b)
    if x and y and (x <= y or y <= x):
        return True
    return difflib.SequenceMatcher(None, slugify(a), slugify(b)).ratio() >= 0.85


def _homeless(cfg: Config, store: Store) -> list:
    """Files in the inbox or the catch-all topic for which the model had an idea for a new one."""
    return [r for r in store.planned() + store.moved()
            if r["topic"] in (*NEW_TOPICS, cfg.fallback) and (r["new_topic"] or "").strip()]


def topic_suggestions(cfg: Config, store: Store) -> list[dict]:
    """New topics the model has proposed for at least TOPIC_AFTER files, the most wanted first."""
    dismissed = _dismissed(store, "topics_dismissed")
    groups: list[list] = []
    for r in sorted(_homeless(cfg, store), key=lambda r: r["id"]):
        idea = r["new_topic"].strip()
        group = next((g for g in groups if _same_topic(g[0]["new_topic"], idea)), None)
        if group is None:
            groups.append([r])
        else:
            group.append(r)
    out = []
    for g in groups:
        name = Counter(r["new_topic"].strip() for r in g).most_common(1)[0][0]
        name = name[:1].upper() + name[1:]
        if any(_same_topic(name, t.name) for t in cfg.topics):  # there is one like it already
            continue
        if len(g) < TOPIC_AFTER or any(_same_topic(name, d) for d in dismissed):
            continue
        words = Counter(k.strip() for r in g for k in (r["keywords"] or "").split(",") if k.strip())
        out.append({"name": name, "ids": [r["id"] for r in g], "files": [r["name"] for r in g],
                    "description": ", ".join(w for w, _ in words.most_common(8))})
    return sorted(out, key=lambda s: -len(s["ids"]))


def create_topic(cfg: Config, name: str, description: str = "") -> tuple[Config, str]:
    """Add a topic to the settings. Returns the new settings and the topic's slug."""
    name = " ".join(name.split())
    if not name:
        raise SystemExit("A topic needs a name.")
    if existing := next((t for t in cfg.topics if t.name.casefold() == name.casefold()), None):
        return cfg, existing.slug
    used = {t.color for t in cfg.topics}
    color = next((c for c in config.COLORS if c not in used and c != "gray"), "")
    topics = [vars(t) for t in cfg.topics]
    at = next((i for i, t in enumerate(cfg.topics) if t.slug == cfg.fallback), len(topics))  # the catch-all stays last
    topics.insert(at, vars(Topic(slug="", name=name, description=description.strip(), symbol="folder.fill", color=color)))
    before = set(cfg.slugs)
    cfg = _save(cfg, topics=topics)
    return cfg, next(s for s in cfg.slugs if s not in before)


# --- What the app shows ----------------------------------------------------------------------------

def _dismissed(store: Store, key: str) -> list[str]:
    try:
        return list(json.loads(store.get_meta(key) or "[]"))
    except ValueError:
        return []


def dismiss(store: Store, key: str, value: str) -> None:
    """“Not now” – don't offer this rule or topic again."""
    store.set_meta(key, json.dumps(sorted({*_dismissed(store, key), value}), ensure_ascii=False))
    store.commit()


def refresh_hints(cfg: Config, store: Store) -> None:
    """Write down what can be offered, for the app to read. Only when it changed: a write wakes the app up."""
    hints = json.dumps({"rules": rule_suggestions(cfg, store), "topics": topic_suggestions(cfg, store)}, ensure_ascii=False)
    if store.get_meta("hints") != hints:
        store.set_meta("hints", hints)
        store.commit()


def _save(cfg: Config, **changes) -> Config:
    """Save settings and keep working with the same state folder."""
    import dataclasses
    return dataclasses.replace(config.update(changes), state_dir=cfg.state_dir)
