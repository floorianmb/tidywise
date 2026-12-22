"""tidywise – sort loose files on a Mac with a local AI model and make them findable for agents."""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import signal
import sqlite3
import subprocess
import sys
from datetime import datetime
from pathlib import Path

from . import assistants, chrome, cleanup, config, extract, fulltext, learn, llm, mcp, organize, render, service, telemetry
from .config import CONFIG_PATH, load, short_path
from .store import Store


def _short(p: str) -> str:
    return short_path(p)


def print_plan(cfg, rows) -> None:
    if not rows:
        print("No suggestions – nothing to sort.")
        return
    print(f"{'No.':>4}  {'Topic':<24} {'Conf.':>5}  File  →  What it's about")
    for r in rows:
        dest = organize.destination(cfg, r)
        target = "_inbox" if dest.parent == cfg.inbox_dir else r["topic"]
        if r["new_topic"] and target == "_inbox":
            target = f"_inbox (new: {r['new_topic']})"
        print(f"{r['id']:>4}  {target[:24]:<24} {(r['confidence'] or 0):>5.2f}  {_short(r['orig_path'])}")
        print(f"{'':>6}{r['summary']}")
        if r["new_name"]:
            print(f"{'':>6}Better name: {r['new_name']}   (take it: tidywise rename {r['id']})")
        elif r["name"] != Path(r["orig_path"]).name:
            print(f"{'':>6}Will be called: {r['name']}")


def _check_llm(cfg) -> None:
    ok, msg = llm.available(cfg)
    if not ok:
        sys.exit(msg)


def cmd_scan(cfg, store, args):
    _check_llm(cfg)
    with llm.released_after(cfg):
        rows = organize.plan(cfg, store, verbose=not args.quiet)
    fulltext.update(cfg, store)
    render.render_if_changed(cfg, store)
    print_plan(cfg, rows)
    if rows:
        print("\nMove with: tidywise apply   (some: tidywise apply 3 7, change topic: tidywise set <no.> <topic>)")


def cmd_apply(cfg, store, args):
    telemetry.set_activity(cfg, "Moving files")
    done = organize.apply(cfg, store, ids=args.ids or None)
    for src, dst in done:
        print(f"  {_short(src)}  →  {_short(dst)}")
    render.render(cfg, store)
    # The app cuts the summary at "Undo: tidywise".
    print(f"{len(done)} file(s) moved. Undo: tidywise undo --last {len(done)}" if done else "Nothing moved.")


def cmd_set(cfg, store, args):
    organize.set_topic(cfg, store, args.id, args.topic)
    render.render(cfg, store)
    print(f"No. {args.id} → {args.topic}")


def cmd_undo(cfg, store, args):
    if not (args.last or args.ids or args.all):
        sys.exit("Please give --last N, --all or numbers.")
    done = organize.undo(cfg, store, last=None if args.all else args.last, ids=args.ids or None, keep=not args.resort)
    for src, dst in done:
        print(f"  {_short(src)}  →  {_short(dst)}")
    render.render(cfg, store)
    if not done:
        # A failure, not a quiet nothing: whoever asked (the app included) must not report it as done.
        sys.exit("Nothing put back – the file is no longer where Tidywise sorted it (moved or deleted since)."
                 if args.ids else "Nothing put back.")
    elif args.resort:
        print(f"{len(done)} file(s) put back. The next run sorts them again.")
    else:
        print(f"{len(done)} file(s) put back. Tidywise leaves {'it' if len(done) == 1 else 'them'} there from now on.")


def cmd_keep(cfg, store, args):
    targets: list[int | str] = []
    for t in args.targets:
        number = t.isascii() and t.isdigit()
        if number and os.path.lexists(t):  # a file here that is called like a number from the list
            sys.exit(f"“{t}” is a number from the list and also a file in this folder. Write ./{t} for the file.")
        targets.append(int(t) if number else t)
    paths = organize.keep(cfg, store, targets)
    for path in paths:
        print(f"  {_short(path)}")
    render.render_if_changed(cfg, store)
    print(f"{len(paths)} file(s) stay where they are. Sort one after all: tidywise unkeep <no.>" if paths else "Nothing changed.")


def cmd_unkeep(cfg, store, args):
    if not (args.ids or args.all):
        if not (rows := store.kept()):
            print("No file is being kept where it is.")
        for r in rows:
            print(f"{r['id']:>4}  {_short(r['cur_path'] or r['orig_path'])}")
        return
    paths = organize.unkeep(cfg, store, None if args.all else args.ids)
    for path in paths:
        print(f"  {_short(path)}")
    if not paths:
        sys.exit("Nothing changed – no such file is being kept where it is. Show them: tidywise unkeep")
    print(f"{len(paths)} file(s) can be sorted again.")


def cmd_find(cfg, store, args):
    """Where did it go? Search the sorted files by name, content, topic or the folder they came from."""
    names = {t.slug: t.name for t in cfg.topics}

    def about(r) -> str:
        # The folder it came from and the folder it sits in now – without the destination's own path, or
        # “downloads” would match every file of an archive that lives in ~/Downloads/Tidywise.
        here = Path(r["cur_path"]).parent
        try:
            now_in = str(here.relative_to(cfg.topics_dir))  # “finance”, “finance/2026”
        except ValueError:
            now_in = "inbox" if here == cfg.inbox_dir else ""
        return " ".join(str(v or "") for v in (r["summary"], r["keywords"], r["topic"], names.get(r["topic"]),
                                               Path(r["orig_path"]).parent.name, now_in))

    organize.follow_moved(cfg, store)
    hits = fulltext.search(store.db, list(reversed(store.moved())), args.words, about)  # newest first
    if not hits:
        sys.exit(f"Nothing sorted matches “{' '.join(args.words)}”.")
    for r, in_text in hits[:args.limit]:
        inbox = Path(r["cur_path"]).parent == cfg.inbox_dir
        gone = "" if Path(r["cur_path"]).exists() else "   (no longer there)"
        print(f"{r['id']:>4}  {r['name']}")
        print(f"{'':>6}{'inbox' if inbox else names.get(r['topic'], r['topic'])} · sorted {(r['moved_at'] or '')[:10]}"
              f" · came from {_short(str(Path(r['orig_path']).parent))}"
              f"{' · found in its text' if in_text else ''}")
        print(f"{'':>6}{_short(r['cur_path'])}{gone}")
    if len(hits) > args.limit:
        print(f"… {len(hits) - args.limit} more. Narrow it down, or: tidywise find {' '.join(args.words)} --limit {len(hits)}")
    if args.reveal:
        subprocess.run(["/usr/bin/open", "-R", hits[0][0]["cur_path"]], check=False)


def cmd_rename(cfg, store, args):
    if args.dismiss:
        store.update_file(args.id, new_name=None)
        store.commit()
        print(f"No. {args.id} keeps its name.")
        return
    name = organize.rename(cfg, store, args.id, " ".join(args.name) or None, back=args.back)
    render.render_if_changed(cfg, store)
    planned = store.get_file(args.id)["status"] == "planned"
    print(f"No. {args.id} {'will be' if planned else 'is now'} called “{name}”.")


def cmd_rules(cfg, store, args):
    """Websites whose files always get the same topic."""
    if args.action in ("add", "remove", "dismiss") and not args.domain:
        sys.exit(f"Which website? tidywise rules {args.action} example.com{' finance' if args.action == 'add' else ''}")
    if args.action == "add":
        if args.topic not in cfg.slugs:
            sys.exit(f"Which topic? Available: {', '.join(cfg.slugs)}")
        cfg, changed = learn.add_rule(cfg, store, args.domain, args.topic)
        print(f"Files from {config.clean_domain(args.domain)} now always go to {cfg.topic(args.topic).name}."
              + (f" {changed} open suggestion(s) changed." if changed else ""))
    elif args.action == "remove":
        cfg = learn.remove_rule(cfg, args.domain)
        print(f"Rule for {config.clean_domain(args.domain)} removed.")
    elif args.action == "dismiss":
        learn.dismiss(store, "rules_dismissed", config.clean_domain(args.domain))
        print("Tidywise won't offer this rule again.")
    else:
        for r in cfg.rules:
            print(f"{r.domain:<32} → {r.topic}")
        for s in learn.rule_suggestions(cfg, store):
            print(f"{s['domain']:<32} → {s['topic']}?  You chose this {s['count']} times. "
                  f"Make it a rule: tidywise rules add {s['domain']} {s['topic']}")
        if not cfg.rules:
            print("No rules yet. Make one: tidywise rules add example.com <topic>")
    return cfg


def cmd_topic(cfg, store, args):
    """New topics: the ones the AI proposes, and creating one."""
    name = " ".join(args.name)
    if args.action in ("add", "dismiss") and not name:
        sys.exit(f"Which topic? tidywise topic {args.action} \"Housing\"")
    if args.action == "add":
        ids = [int(n) for n in (args.files or "").replace(",", " ").split()]
        if missing := [i for i in ids if not store.get_file(i)]:
            sys.exit(f"No file with no. {missing[0]}")
        cfg, slug = learn.create_topic(cfg, name, args.description or "")
        cfg.ensure_dirs()
        done = 0
        for file_id in ids:
            try:
                organize.set_topic(cfg, store, file_id, slug)
                done += 1
            except SystemExit as e:  # one that vanished meanwhile is no reason to leave the others behind
                print(f"  ! {e}")
        render.render(cfg, store)
        print(f"Topic “{cfg.topic(slug).name}” created." + (f" {done} file(s) assigned to it." if ids else ""))
    elif args.action == "dismiss":
        learn.dismiss(store, "topics_dismissed", name)
        print("Tidywise won't offer this topic again.")
    else:
        for t in cfg.topics:
            print(f"{t.slug:<28} {t.name}")
        for s in learn.topic_suggestions(cfg, store):
            print(f"\nNew? {s['name']} – {len(s['ids'])} files: {', '.join(s['files'][:4])}\n"
                  f"  tidywise topic add \"{s['name']}\" --files {','.join(map(str, s['ids']))}")
    return cfg


def cmd_cleanup(cfg, store, args):
    """Show duplicates and old installers. Changes nothing."""
    rep = cleanup.report(cfg, store)
    if args.as_json:
        print(json.dumps(cleanup.to_dict(cfg, rep), ensure_ascii=False))
        return
    size = extract.human_size
    for group in rep.duplicates:
        print(f"\nThe same file {len(group)} times ({size(group[0].size)} each):")
        for i, f in enumerate(group):
            print(f"  {'keep ' if i == 0 else 'extra'}  {_short(str(f.path))}")
    if rep.installers:
        print(f"\nInstallers older than {cleanup.OLD_AFTER_DAYS} days:")
        for f in rep.installers:
            print(f"  {size(f.size):>8}  {_short(str(f.path))}")
    if rep.duplicates or rep.installers:
        print(f"\nUp to {size(rep.bytes)} to gain. Put files in the Trash: tidywise trash <path> …")
    else:
        print("Nothing to clean up: no duplicates, no old installers.")


def cmd_trash(cfg, store, args):
    ids = cleanup.trash(cfg, store, args.paths)
    render.render_if_changed(cfg, store)
    if not ids:
        sys.exit("Nothing was moved to the Trash.")
    if args.as_json:
        print(json.dumps({"ids": ids}))
    else:
        print(f"{len(ids)} file(s) moved to the Trash. Take back: tidywise restore {' '.join(map(str, ids))}")


def cmd_restore(cfg, store, args):
    paths = cleanup.restore(store, args.ids)
    for path in paths:
        print(f"  {_short(path)}")
    render.render_if_changed(cfg, store)
    if not paths:
        sys.exit("Nothing was taken out of the Trash.")
    print(f"{len(paths)} file(s) are back where they were.")


def cmd_locate(cfg, store, args):
    """Note where sorted files are now that were renamed or moved in Finder."""
    cleanup.notice_restored(store)
    organize.follow_moved(cfg, store)
    render.render_if_changed(cfg, store)


def cmd_links(cfg, store, args):
    if not cfg.links_enabled:
        sys.exit("Reading the browser history is turned off. Turn it on: tidywise config set links_enabled true")
    _check_llm(cfg)
    errors: list[str] = []
    with llm.released_after(cfg):
        new, searches = chrome.sync(cfg, store, verbose=not args.quiet, force=True, errors=errors)
    render.render(cfg, store)
    for e in errors:
        print(f"! {e}")
    print(f"{new} new links, {searches} searches read.")


def cmd_relink(cfg, store, args):
    deleted, merged = chrome.prune_noise(store)
    print(f"Cleaned: {deleted} noise links deleted, {merged} merged.")
    if args.prune_only:
        render.render(cfg, store)
        return
    _check_llm(cfg)
    topics = None if args.all else (args.topics or [cfg.fallback])
    with llm.released_after(cfg):
        n = chrome.reclassify(cfg, store, topics, verbose=not args.quiet)
    render.render(cfg, store)
    counts = store.db.execute("SELECT topic, COUNT(*) FROM links GROUP BY topic ORDER BY 2 DESC").fetchall()
    print(f"{n} links re-sorted. Distribution:")
    for topic, c in counts:
        print(f"  {c:>5}  {topic}")


def cmd_render(cfg, store, args):
    render.render(cfg, store)
    print(f"Index updated: {_short(str(cfg.root / 'AGENTS.md'))}")


def cmd_status(cfg, store, args):
    ok, msg = llm.available(cfg)
    db = store.db
    count = lambda q: db.execute(q).fetchone()[0]  # noqa: E731
    print(f"Settings:      {_short(str(CONFIG_PATH)) if CONFIG_PATH.exists() else '(defaults)'}")
    print(f"Destination:   {_short(str(cfg.root))}")
    print(f"Model:         {cfg.model} – {msg}")
    print(f"Looks in:      {', '.join(_short(str(p)) for p in cfg.watch)}")
    print(f"Automatic:     {'moves by itself' if cfg.auto_apply else 'suggestions only'}")
    print(f"Service:       {'set up' if service.loaded() else 'not set up (tidywise service install)'}")
    planned = count("SELECT COUNT(*) FROM files WHERE status='planned'")
    moved = count("SELECT COUNT(*) FROM files WHERE status='moved'")
    print(f"Suggestions:   {planned}")
    print(f"Sorted:        {moved}")
    if kept := count("SELECT COUNT(*) FROM files WHERE status='kept'"):
        print(f"Staying put:   {kept}  (tidywise unkeep lists them)")
    print(f"Links:         {count('SELECT COUNT(*) FROM links')}")
    print(f"Last run:      {store.get_meta('agent_last_run', '–')}")


# --- Settings and service: need neither database nor model ------------------------------------------

def _parse_value(key: str, value: str):
    """Convert text from the command line to the right type – going by the type of the current value."""
    current_data = config.to_dict(load())
    if key not in current_data or key in ("exists", "path", "topics", "folder_names"):
        sys.exit(f"Unknown setting “{key}”. Show all: tidywise config")
    current = current_data.get(key)
    if isinstance(current, bool):
        if value.lower() not in ("true", "false", "on", "off", "1", "0"):
            sys.exit(f"“{key}” is on or off: true / false")
        return value.lower() in ("true", "on", "1")
    if isinstance(current, (int, float)):
        try:
            return float(value.replace(",", "."))
        except ValueError:
            sys.exit(f"“{key}” must be a number.")
    if isinstance(current, list):
        return [v.strip() for v in value.split(",") if v.strip()]
    if isinstance(current, dict):  # folder = minutes: sets these folders and leaves the others as they are
        full = lambda folder: str(Path(folder.strip()).expanduser())  # noqa: E731
        merged = {full(k): v for k, v in current.items()}
        try:
            for folder, _, minutes in (pair.partition("=") for pair in value.split(",") if pair.strip()):
                if minutes.strip().lower() == "default":
                    merged.pop(full(folder), None)
                else:
                    merged[full(folder)] = float(minutes)
        except ValueError:
            sys.exit(f"“{key}” takes folder=minutes, for example: ~/Downloads=10080 (back to the general rule: ~/Downloads=default)")
        return merged
    return value


def cmd_config(args) -> None:
    try:
        if args.action == "save":  # this is how the app saves: the whole configuration as JSON
            incoming = json.loads(args.json if args.json is not None else sys.stdin.read())
            # Keep settings the sender doesn't know about (e.g. an older app), instead of resetting them
            config.save({**config.to_dict(load()), **incoming} if isinstance(incoming, dict) else incoming)
        elif args.action == "init":
            if not config.exists():
                config.save(config.to_dict(load()))
        elif args.action == "set":
            if len(args.rest) < 2:
                sys.exit("Usage: tidywise config set <name> <value>   (lists with commas: watch ~/Downloads,~/Desktop)")
            key = args.rest[0]
            cfg = config.update({key: _parse_value(key, " ".join(args.rest[1:]))})
            if key in ("ask_first", "folder_min_age_minutes") and cfg is not None:
                for folder in (cfg.ask_first if key == "ask_first" else cfg.folder_min_age_minutes):
                    if folder not in cfg.watch:  # a typo would otherwise look like it worked
                        print(f"Note: Tidywise doesn't look in {_short(str(folder))} – the rule applies once it does.")
        elif args.action == "path":
            print(CONFIG_PATH)
            return
    except config.ConfigError as e:
        sys.exit(str(e))
    except json.JSONDecodeError as e:
        sys.exit(f"Not valid JSON: {e}")
    cfg = load()
    if args.action in ("save", "set") and not cfg.index_content and cfg.db_path.exists():
        _forget_content(cfg)
    data = config.to_dict(cfg)
    if args.as_json:
        print(json.dumps(data, ensure_ascii=False))
        return
    if args.action in ("save", "set", "init"):
        print(f"Saved: {_short(str(CONFIG_PATH))}")
        return
    print(f"# {_short(data['path'])}{'' if data['exists'] else '  (not created yet – defaults)'}")
    for key, value in data.items():
        if key in ("exists", "path", "topics", "folder_names"):
            continue
        if isinstance(value, list):
            value = ", ".join(_short(str(v)) for v in value)
        print(f"{key:<24} {_short(str(value)) if isinstance(value, str) else value}")
    print(f"{'topics':<24} {', '.join(t['slug'] for t in data['topics'])}")


def _forget_content(cfg) -> None:
    """The person doesn't want the text of their files stored: delete it now, not at the next run."""
    try:
        store = Store(cfg.db_path)
        fulltext.clear(store)
        store.db.close()
    except sqlite3.OperationalError as e:  # a run is writing right now – the next one deletes it
        print(f"The stored text is deleted with the next run ({e}).", file=sys.stderr)


def cmd_service(args) -> None:
    if args.action == "install":
        try:
            service.install()
        except RuntimeError as e:
            sys.exit(str(e))
        print("Service set up. It only runs while Tidywise.app is open.")
        print(f"To sort in the background this program needs Full Disk Access:\n  {service.python_binary()}")
    elif args.action == "uninstall":
        service.uninstall()
        print("Service removed.")
    else:
        print(json.dumps({"loaded": service.loaded(), "python": service.python_binary(), "log": str(service.LOG)},
                         ensure_ascii=False))


def cmd_mcp(args) -> None:
    if args.action == "serve":  # started by the assistant; speaks MCP on stdin/stdout until it disconnects
        return mcp.serve(always=args.always)
    try:
        if args.action in ("add", "remove"):
            if not args.client:
                sys.exit(f"Which assistant? tidywise mcp {args.action} <{'|'.join(c.id for c in assistants.CLIENTS)}>")
            if args.action == "add":
                message = assistants.connect(args.client)
                if not config.exists():  # writing a config now would make the app skip its setup
                    message += ("\nTidywise isn't set up yet – searching is switched on when you finish setup in the app"
                                " (without the app: tidywise config set mcp_enabled true).")
                elif not load().mcp_enabled:
                    config.update({"mcp_enabled": True})  # connecting an assistant means: yes, let it search
            else:
                message = assistants.disconnect(args.client)
            if not args.as_json:
                print(message)
    except assistants.AssistantError as e:
        sys.exit(str(e))
    data = assistants.status()
    if args.as_json:
        print(json.dumps(data, ensure_ascii=False))
    elif args.action == "status":
        cfg = load()
        print(f"Assistants may search:  {'yes' if cfg.mcp_enabled else 'no (tidywise config set mcp_enabled true)'}"
              f"{'' if mcp.app_is_open(cfg) else '   – the Tidywise app is closed, so the server will not answer'}")
        for c in data["clients"]:
            state = "connected" if c["connected"] else ("not connected" if c["installed"] else "not installed")
            print(f"  {c['title']:<15} {state}")
        print(f"\nConnect one:  tidywise mcp add <{'|'.join(c['id'] for c in data['clients'])}>")
        print(f"Anything else: add this to its MCP settings\n{data['snippet']}")


def run_lock(cfg, wait: bool):
    """Shared lock for everything that uses the model – so two runs never write at the same time."""
    lock = open(cfg.state_dir / "agent.lock", "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return lock
    except BlockingIOError:
        if not wait:
            lock.close()
            return None
    print("Waiting for the current run to finish …", flush=True)
    fcntl.flock(lock, fcntl.LOCK_EX)
    return lock


def _trim_log(max_bytes: int = 2_000_000, keep_bytes: int = 200_000) -> None:
    """Keep agent.log bounded so long-running installs don't grow the file forever."""
    try:
        if service.LOG.exists() and service.LOG.stat().st_size > max_bytes:
            data = service.LOG.read_bytes()[-keep_bytes:]
            nl = data.find(b"\n")
            service.LOG.write_bytes(data[nl + 1:] if nl != -1 else data)
    except OSError:
        pass


def cmd_agent(cfg, store, args):
    """One run, triggered by the app through launchd (files + history if enabled + index). Never runs twice at once."""
    lock = run_lock(cfg, wait=False)  # something already running (service or CLI)? Then skip this time
    if lock is None:
        return
    _trim_log()
    print(f"--- {datetime.now():%Y-%m-%d %H:%M:%S}")
    ok, msg = llm.available(cfg)
    cleanup.notice_restored(store)
    if not ok:
        print(msg)
        # Without the AI nothing new is sorted, but what is there still stays findable.
        organize.follow_moved(cfg, store)
        fulltext.update(cfg, store)
        render.render_if_changed(cfg, store)
        return
    with llm.released_after(cfg):  # a run that loaded the model gives the memory back right away
        rows = organize.plan(cfg, store, verbose=False)
        if cfg.auto_apply and rows:
            # automatic: folders that ask first keep their files, and a file touched again waits until it is quiet
            for src, dst in organize.apply(cfg, store, automatic=True):
                print(f"  {_short(src)} → {_short(dst)}")
            if asking := sum(Path(r["orig_path"]).parent in cfg.ask_first for r in store.planned()):
                print(f"  {asking} suggestions wait for your OK (their folder asks first)")
        elif rows:
            print(f"  {len(rows)} suggestions open (auto_apply = false)")
        if cfg.links_enabled:
            errors: list[str] = []
            new, _ = chrome.sync(cfg, store, verbose=False, errors=errors)
            if new:
                print(f"  {new} new links")
            for e in errors:  # e.g. “Safari history: [Errno 1] Operation not permitted: …” – the app looks for this
                print(f"  {e}")
    fulltext.update(cfg, store)
    render.render_if_changed(cfg, store)  # most runs find nothing new – then nothing is rewritten either
    store.set_meta("agent_last_run", datetime.now().isoformat(timespec="seconds"))
    store.commit()


def main(argv=None) -> None:
    ap = argparse.ArgumentParser(prog="tidywise", description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("scan", help="classify loose files, suggestions only (moves nothing)")
    p.add_argument("-q", "--quiet", action="store_true")
    p = sub.add_parser("apply", help="carry out suggestions (all, or only the given numbers)")
    p.add_argument("ids", nargs="*", type=int)
    p = sub.add_parser("set", help="set the topic for a file (also after it was moved)")
    p.add_argument("id", type=int)
    p.add_argument("topic")
    p = sub.add_parser("undo", help="undo moves")
    p.add_argument("ids", nargs="*", type=int)
    p.add_argument("--last", type=int)
    p.add_argument("--all", action="store_true")
    p.add_argument("--resort", action="store_true",
                   help="let the next run sort them again (without this, files you put back stay where they are)")
    p = sub.add_parser("keep", help="leave files where they are – never suggest or move them again")
    p.add_argument("targets", nargs="+", metavar="no-or-path", help="a number from the list, or the path of a file")
    p = sub.add_parser("unkeep", help="let Tidywise sort kept files again (without numbers: list them)")
    p.add_argument("ids", nargs="*", type=int)
    p.add_argument("--all", action="store_true")
    p = sub.add_parser("find", help="where did it go? search sorted files by name, content, topic or old folder")
    p.add_argument("words", nargs="+")
    p.add_argument("--limit", type=int, default=10)
    p.add_argument("--reveal", action="store_true", help="show the best match in Finder")
    p = sub.add_parser("rename", help="give a file the suggested name, or one of your own")
    p.add_argument("id", type=int)
    p.add_argument("name", nargs="*", help="the new name (without it: the suggested one)")
    p.add_argument("--back", action="store_true", help="return to the name the file came with")
    p.add_argument("--dismiss", action="store_true", help="forget the suggested name")
    p = sub.add_parser("rules", help="websites whose files always get the same topic (tidywise rules add example.com finance)")
    p.add_argument("action", nargs="?", default="list", choices=["list", "add", "remove", "dismiss"])
    p.add_argument("domain", nargs="?")
    p.add_argument("topic", nargs="?")
    p = sub.add_parser("topic", help="list topics and the new ones the AI proposes, or create one")
    p.add_argument("action", nargs="?", default="list", choices=["list", "add", "dismiss"])
    p.add_argument("name", nargs="*")
    p.add_argument("--description", help="what belongs there – the AI reads it")
    p.add_argument("--files", help="numbers of files that get the new topic right away, e.g. 3,7,9")
    p = sub.add_parser("cleanup", help="show files that exist twice and old installers (changes nothing)")
    p.add_argument("--as-json", action="store_true", help="print the result as JSON (for the app)")
    p = sub.add_parser("trash", help="put duplicates or old installers in the Trash – never the last copy")
    p.add_argument("paths", nargs="+")
    p.add_argument("--as-json", action="store_true", help="print the result as JSON (for the app)")
    p = sub.add_parser("restore", help="take files out of the Trash again (numbers as `tidywise trash` showed them)")
    p.add_argument("ids", nargs="+", type=int)
    sub.add_parser("locate", help="find sorted files again that were renamed or moved in Finder")
    p = sub.add_parser("links", help="read the browser history now")
    p.add_argument("-q", "--quiet", action="store_true")
    p = sub.add_parser("relink", help="clean links and re-sort them (default: only the catch-all topic)")
    p.add_argument("topics", nargs="*", help="topics whose links are re-sorted")
    p.add_argument("--all", action="store_true", help="re-sort all links")
    p.add_argument("--prune-only", action="store_true", help="only remove noise, re-sort nothing")
    p.add_argument("-q", "--quiet", action="store_true")
    sub.add_parser("render", help="rewrite AGENTS.md and the index files")
    sub.add_parser("status", help="show the current state")
    sub.add_parser("agent", help="one background run (the app triggers this regularly)")
    p = sub.add_parser("config", help="show or change settings (tidywise config set auto_apply true)")
    p.add_argument("action", nargs="?", default="show", choices=["show", "set", "save", "init", "path"])
    p.add_argument("rest", nargs="*", help="with set: <name> <value>")
    p.add_argument("--json", dest="json", help="with save: the whole configuration as JSON (otherwise read from stdin)")
    p.add_argument("--as-json", action="store_true", help="print the result as JSON (for the app)")
    p = sub.add_parser("service", help="set up or remove the background service")
    p.add_argument("action", choices=["install", "uninstall", "status"])
    p = sub.add_parser("mcp", help="MCP server for AI assistants, and connecting them (tidywise mcp add claude)")
    p.add_argument("action", nargs="?", default="serve", choices=["serve", "add", "remove", "status"])
    p.add_argument("client", nargs="?", help="with add/remove: " + ", ".join(c.id for c in assistants.CLIENTS))
    p.add_argument("--always", action="store_true",
                   help="answer even when the Tidywise app is closed or assistants are switched off (setups without the app)")
    p.add_argument("--as-json", action="store_true", help="print the result as JSON (for the app)")
    args = ap.parse_args(argv)

    if args.cmd == "mcp":
        return cmd_mcp(args)
    if args.cmd == "config":
        return cmd_config(args)
    if args.cmd == "service":
        return cmd_service(args)

    # The app ends runs with SIGTERM (AI off / app quit). Raise it as SystemExit
    # so `finally` resets the status and SQLite rolls back cleanly.
    signal.signal(signal.SIGTERM, _on_sigterm)

    cfg = load()
    cfg.ensure_dirs()
    store = Store(cfg.db_path)
    locked = args.cmd in LOCKED and getattr(args, "action", None) != "list"  # looking is always possible
    lock = run_lock(cfg, wait=True) if locked else None
    try:
        cfg = _dispatch(args, cfg, store) or cfg  # some commands change the settings
        if locked or args.cmd in ("agent", "locate"):
            learn.refresh_hints(cfg, store)
    finally:
        telemetry.clear_activity(cfg)
        store.db.close()
        if lock:
            lock.close()


def _on_sigterm(signum, frame) -> None:
    print("  cancelled", flush=True)
    raise SystemExit(128 + signum)


# Commands that move files or use the model wait until a run in progress is finished.
LOCKED = ("scan", "apply", "links", "relink", "set", "undo", "keep", "unkeep", "rename", "rules", "topic", "trash",
          "restore")


def _dispatch(args, cfg, store) -> config.Config | None:
    return {
        "scan": cmd_scan, "apply": cmd_apply, "set": cmd_set, "undo": cmd_undo, "links": cmd_links,
        "keep": cmd_keep, "unkeep": cmd_unkeep, "find": cmd_find,
        "rename": cmd_rename, "rules": cmd_rules, "topic": cmd_topic, "cleanup": cmd_cleanup, "trash": cmd_trash,
        "restore": cmd_restore, "locate": cmd_locate,
        "render": cmd_render, "status": cmd_status, "agent": cmd_agent, "relink": cmd_relink,
    }[args.cmd](cfg, store, args)


if __name__ == "__main__":
    main()
