"""Tests for everything that keeps files findable and under the person's control: leaving files where they
are, putting them back for good, waiting times per folder, the Recent/ shortcuts – and for the work a run
no longer repeats (asking the model again, rewriting the index, copying an unchanged browser history).

    python3 -m unittest discover tests
"""
from __future__ import annotations

import argparse
import contextlib
import dataclasses
import io
import os
import sqlite3
import tempfile
import time
import unittest
from datetime import datetime, timedelta
from pathlib import Path
from unittest import mock

from tidywise import __main__ as cli
from tidywise import chrome, config, extract, llm, organize, render
from tidywise.store import Store, now_iso

ANSWER = {"topic": "finance", "summary": "An invoice.", "keywords": ["invoice"], "confidence": 0.9}


class Base(unittest.TestCase):
    min_age = 0

    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        base = Path(self.dir.name).resolve()
        self.downloads = base / "Downloads"
        self.desktop = base / "Desktop"
        self.downloads.mkdir()
        self.desktop.mkdir()
        raw = config.to_dict(config.load(base / "missing.toml"))
        raw.update(root=str(base / "Tidywise"), watch=[str(self.downloads), str(self.desktop)], min_age_minutes=self.min_age)
        self.raw = raw
        self.cfg = dataclasses.replace(config._from_raw(raw), state_dir=base / "state")
        self.cfg.ensure_dirs()
        self.store = Store(self.cfg.db_path)
        self.asked = []
        patcher = mock.patch.object(organize, "classify", side_effect=self._classify)
        patcher.start()
        self.addCleanup(patcher.stop)

    def tearDown(self):
        self.store.db.close()
        self.dir.cleanup()

    def _classify(self, cfg, p, store=None):
        self.asked.append(p.name)
        return dict(ANSWER, source_url=None)

    def file(self, name: str, folder: Path | None = None, age_minutes: float = 0) -> Path:
        p = (folder or self.downloads) / name
        p.write_text("content of " + name)
        if age_minutes:
            self.age(p, age_minutes)
        return p

    @staticmethod
    def age(p: Path, minutes: float) -> None:
        """Make the file look untouched for this long (ctime can't be set – patch time instead where it matters)."""
        t = time.time() - minutes * 60
        os.utime(p, (t, t))

    def plan(self):
        with contextlib.redirect_stdout(io.StringIO()):
            return organize.plan(self.cfg, self.store, verbose=False)


class KeepTest(Base):
    def test_put_back_stays_put_and_is_not_asked_about_again(self):
        f = self.file("invoice.pdf")
        (row,) = self.plan()
        organize.apply(self.cfg, self.store)
        self.assertFalse(f.exists())

        done = organize.undo(self.cfg, self.store, ids=[row["id"]])
        self.assertEqual(done[0][1], str(f))
        self.assertTrue(f.exists())
        self.assertEqual(self.store.get_file(row["id"])["status"], "kept")

        self.assertEqual(self.plan(), [])          # not suggested again …
        self.assertEqual(self.asked, ["invoice.pdf"])  # … and the model was asked exactly once
        self.assertEqual(organize.apply(self.cfg, self.store), [])
        self.assertTrue(f.exists())

    def test_resort_puts_back_without_keeping(self):
        f = self.file("invoice.pdf")
        (row,) = self.plan()
        organize.apply(self.cfg, self.store)
        organize.undo(self.cfg, self.store, ids=[row["id"]], keep=False)
        self.assertEqual(self.store.get_file(row["id"])["status"], "undone")
        self.assertEqual([r["name"] for r in self.plan()], ["invoice.pdf"])
        self.assertTrue(f.exists())

    def test_keep_a_suggestion_then_sort_it_after_all_without_asking_the_model_again(self):
        f = self.file("notes.txt")
        (row,) = self.plan()
        self.assertEqual(organize.keep(self.cfg, self.store, [row["id"]]), [str(f)])
        self.assertEqual(self.plan(), [])
        self.assertEqual(organize.kept_paths(self.store), {str(f)})

        self.assertEqual(organize.unkeep(self.cfg, self.store, [row["id"]]), [str(f)])
        (again,) = self.plan()
        self.assertEqual((again["id"], again["topic"], again["summary"]), (row["id"], "finance", "An invoice."))
        self.assertEqual(self.asked, ["notes.txt"])
        organize.apply(self.cfg, self.store)
        self.assertTrue((self.cfg.topics_dir / "finance" / "notes.txt").exists())

    def test_keep_a_sorted_file_moves_it_back_first(self):
        f = self.file("report.docx")
        (row,) = self.plan()
        organize.apply(self.cfg, self.store)
        self.assertEqual(organize.keep(self.cfg, self.store, [row["id"]]), [str(f)])
        self.assertTrue(f.exists())
        self.assertEqual(self.store.get_file(row["id"])["status"], "kept")

    def test_a_kept_file_that_was_deleted_is_forgotten_but_not_while_its_folder_is_unreadable(self):
        f = self.file("old.txt")
        (row,) = self.plan()
        organize.keep(self.cfg, self.store, [row["id"]])
        f.unlink()
        with mock.patch.object(Path, "iterdir", side_effect=PermissionError("Operation not permitted")):
            self.plan()
        self.assertEqual(len(self.store.kept()), 1)  # couldn't look → no conclusion
        self.plan()
        self.assertEqual(self.store.kept(), [])

    def test_set_topic_on_a_kept_file_says_what_to_do(self):
        self.file("a.txt")
        (row,) = self.plan()
        organize.keep(self.cfg, self.store, [row["id"]])
        with self.assertRaises(SystemExit) as e:
            organize.set_topic(self.cfg, self.store, row["id"], "finance")
        self.assertIn("unkeep", str(e.exception))

    def test_cli_keep_unkeep_and_undo_messages(self):
        self.file("a.txt")
        (row,) = self.plan()
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            cli.cmd_keep(self.cfg, self.store, argparse.Namespace(targets=[str(row["id"])]))
            cli.cmd_unkeep(self.cfg, self.store, argparse.Namespace(ids=[], all=False))   # lists
            cli.cmd_unkeep(self.cfg, self.store, argparse.Namespace(ids=[], all=True))
            organize.apply(self.cfg, self.store)
            cli.cmd_undo(self.cfg, self.store, argparse.Namespace(ids=[row["id"]], last=None, all=False, resort=False))
        text = out.getvalue()
        self.assertIn("1 file(s) stay where they are", text)
        self.assertIn("a.txt", text)
        self.assertIn("1 file(s) can be sorted again", text)
        self.assertIn("leaves it there from now on", text)


class AskFirstTest(Base):
    def _asking(self, *folders: Path):
        self.cfg = dataclasses.replace(config._from_raw(dict(self.raw, ask_first=[str(f) for f in folders], auto_apply=True)),
                                       state_dir=self.cfg.state_dir)

    def test_a_folder_that_asks_first_is_suggested_but_not_moved_by_the_automatic_run(self):
        self._asking(self.downloads)
        a = self.file("download.pdf")
        b = self.file("desktop.pdf", self.desktop)
        self.assertEqual({r["name"] for r in self.plan()}, {"download.pdf", "desktop.pdf"})
        moved = organize.apply(self.cfg, self.store, automatic=True)
        self.assertEqual([src for src, _ in moved], [str(b)])
        self.assertTrue(a.exists())                                         # still in Downloads …
        self.assertEqual([r["name"] for r in self.store.planned()], ["download.pdf"])   # … as a suggestion
        (src, dst), = organize.apply(self.cfg, self.store)                  # your click moves it
        self.assertEqual(src, str(a))
        self.assertTrue(Path(dst).exists())
        self.assertFalse(a.exists())

    def test_the_background_run_says_how_many_wait_for_an_ok(self):
        self._asking(self.downloads)
        self.file("download.pdf")
        self.file("desktop.pdf", self.desktop)
        out = io.StringIO()
        with contextlib.redirect_stdout(out), \
                mock.patch.object(cli.llm, "available", return_value=(True, "")), \
                mock.patch.object(cli.llm, "is_loaded", return_value=True), \
                mock.patch.object(cli, "run_lock", return_value=object()), mock.patch.object(cli, "_trim_log"):
            cli.cmd_agent(self.cfg, self.store, argparse.Namespace())
        self.assertIn("1 suggestions wait for your OK", out.getvalue())
        self.assertTrue((self.downloads / "download.pdf").exists())
        self.assertFalse((self.desktop / "desktop.pdf").exists())

    def test_asking_first_survives_saving_other_spellings_and_the_folder_leaving_the_list(self):
        raw = dict(self.raw, ask_first=[str(self.downloads).upper()])
        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / "config.toml"
            config.save(raw, path)
            self.assertIn("ask_first = [", path.read_text())
            back = config.load(path)
            self.assertEqual(back.ask_first, [self.downloads])                  # spelled like the watch list
            self.assertEqual(config.to_dict(back)["ask_first"], [str(self.downloads)])
            # Taking the folder off the list and putting it back must not quietly allow moving its files.
            config.update({"watch": [str(self.desktop)]}, path)
            again = config.update({"watch": [str(self.downloads), str(self.desktop)]}, path)
        self.assertEqual(again.ask_first, [self.downloads])
        self.assertEqual(config._from_raw(self.raw).ask_first, [])          # nobody asks first unless you say so
        with self.assertRaises(config.ConfigError):
            config._from_raw(dict(self.raw, ask_first=7), strict=True)


class KeepByPathTest(Base):
    def test_a_file_can_be_left_alone_before_tidywise_ever_read_it(self):
        f = self.file("draft.txt")
        self.assertEqual(organize.keep(self.cfg, self.store, [str(f)]), [str(f)])
        self.assertEqual(self.plan(), [])
        self.assertEqual(self.asked, [])                       # nobody read it
        self.assertEqual(organize.keep(self.cfg, self.store, [str(f)]), [str(f)])   # twice is fine
        self.assertEqual(len(self.store.kept()), 1)
        self.assertEqual(organize.unkeep(self.cfg, self.store), [str(f)])
        self.assertEqual([r["name"] for r in self.plan()], ["draft.txt"])   # now it is read like any new file
        self.assertEqual(self.asked, ["draft.txt"])

    def test_keeping_by_path_turns_an_open_suggestion_into_a_kept_file(self):
        f = self.file("invoice.pdf")
        (row,) = self.plan()
        organize.keep(self.cfg, self.store, [str(f)])
        self.assertEqual(self.store.planned(), [])
        (kept,) = self.store.kept()
        self.assertEqual((kept["id"], kept["topic"]), (row["id"], "finance"))   # the suggestion is remembered

    def test_only_loose_files_in_watched_folders_can_be_kept_by_path(self):
        (self.downloads / "project").mkdir()
        elsewhere = Path(self.dir.name).resolve() / "elsewhere.txt"
        elsewhere.write_text("x")
        for target in (self.downloads / "project", self.downloads / "missing.pdf", elsewhere):
            with self.assertRaises(SystemExit):
                organize.keep(self.cfg, self.store, [str(target)])
        self.assertEqual(self.store.kept(), [])

    def test_the_command_takes_numbers_and_paths(self):
        a = self.file("a.pdf")
        b = self.file("b.pdf")
        rows = {r["name"]: r["id"] for r in self.plan()}
        with contextlib.redirect_stdout(io.StringIO()) as out:
            cli.cmd_keep(self.cfg, self.store, argparse.Namespace(targets=[str(rows["a.pdf"]), str(b)]))
        self.assertIn("2 file(s) stay where they are", out.getvalue())
        self.assertEqual(organize.kept_paths(self.store), {str(a), str(b)})


class WaitingTest(Base):
    min_age = 60

    def _scan(self, now: float):
        with mock.patch.object(organize.time, "time", return_value=now):
            return organize._scan_watch(self.cfg, organize.kept_paths(self.store))

    def test_a_folder_can_wait_longer_than_the_rest(self):
        raw = dict(self.raw, folder_min_age_minutes={str(self.downloads): 7 * 24 * 60})
        self.cfg = dataclasses.replace(config._from_raw(raw), state_dir=self.cfg.state_dir)
        a = self.file("download.pdf")
        b = self.file("desktop.pdf", self.desktop)
        in_two_hours = time.time() + 2 * 3600
        scan = self._scan(in_two_hours)
        self.assertEqual(scan.ready, [b])                 # Desktop: the general hour has passed
        self.assertEqual(scan.waiting, {str(a)})          # Downloads waits a week
        self.assertEqual({p.name for p in self._scan(time.time() + 8 * 24 * 3600).ready}, {"download.pdf", "desktop.pdf"})

    def test_waiting_times_survive_saving_other_spellings_and_the_folder_leaving_the_list(self):
        raw = dict(self.raw, folder_min_age_minutes={str(self.downloads).upper(): 10080})
        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / "config.toml"
            config.save(raw, path)
            back = config.load(path)
            self.assertEqual(back.folder_min_age_minutes, {self.downloads: 10080.0})   # spelled like the watch list
            self.assertEqual(back.min_age_for(self.downloads), 10080.0)
            self.assertEqual(back.min_age_for(self.desktop), 60.0)
            # Taking the folder off the list and putting it back must not turn a week into an hour.
            config.update({"watch": [str(self.desktop)]}, path)
            again = config.update({"watch": [str(self.downloads), str(self.desktop)]}, path)
        self.assertEqual(again.min_age_for(self.downloads), 10080.0)
        with self.assertRaises(config.ConfigError):
            config._from_raw(dict(self.raw, folder_min_age_minutes={str(self.downloads): "soon"}), strict=True)

    def test_a_suggestion_survives_the_file_being_touched_and_the_automatic_run_waits(self):
        f = self.file("invoice.pdf")
        later = time.time() + 2 * 3600
        with mock.patch.object(organize.time, "time", return_value=later):
            (row,) = self.plan()
        # Now (two hours earlier than `later`) the file counts as just touched: it is waiting, not ready.
        rows = self.plan()
        self.assertEqual([r["id"] for r in rows], [row["id"]])   # the suggestion is still there …
        self.assertEqual(self.asked, ["invoice.pdf"])            # … and nobody asked the model again
        self.assertEqual(organize.apply(self.cfg, self.store, automatic=True), [])   # the automatic run leaves it
        self.assertTrue(f.exists())
        self.assertEqual(len(organize.apply(self.cfg, self.store)), 1)              # a click moves it anyway

    def test_a_changed_file_is_asked_about_again(self):
        f = self.file("draft.txt")
        later = time.time() + 2 * 3600
        with mock.patch.object(organize.time, "time", return_value=later):
            self.plan()
        f.write_text("something completely different and longer")
        self.assertEqual(self.plan(), [])      # changed and too fresh: the old suggestion is gone
        with mock.patch.object(organize.time, "time", return_value=later):
            self.plan()
        self.assertEqual(self.asked, ["draft.txt", "draft.txt"])

    def test_symlinks_and_folders_are_never_candidates(self):
        target = self.file("real.txt")
        (self.downloads / "link.txt").symlink_to(target)
        (self.downloads / "folder.app").mkdir()
        scan = self._scan(time.time() + 2 * 3600)
        self.assertEqual([p.name for p in scan.ready], ["real.txt"])


class RecentFolderTest(Base):
    def _sorted(self, name: str, topic: str = "finance", days_ago: float = 0) -> int:
        dest = self.cfg.topics_dir / topic / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text("x")
        fid = self.store.add_planned(orig_path=str(self.downloads / name), name=name, ext=dest.suffix, size=1, mtime=1.0,
                                     topic=topic, new_topic=None, summary="S", keywords=[], source_url=None, confidence=0.9)
        self.store.update_file(fid, cur_path=str(dest), status="moved",
                               moved_at=(datetime.now() - timedelta(days=days_ago)).isoformat(timespec="seconds"))
        self.store.commit()
        return fid

    def test_shortcuts_for_what_was_sorted_lately_and_only_those(self):
        self._sorted("new.pdf")
        self._sorted("old.pdf", days_ago=render.RECENT_DAYS + 3)
        gone = self._sorted("deleted.pdf")
        Path(self.store.get_file(gone)["cur_path"]).unlink()
        mine = self.cfg.recent_dir
        mine.mkdir(parents=True)
        (mine / "my own note.txt").write_text("stays")
        render.render(self.cfg, self.store)

        self.assertEqual(sorted(p.name for p in mine.iterdir()), ["my own note.txt", "new.pdf"])
        link = mine / "new.pdf"
        self.assertTrue(link.is_symlink())
        self.assertEqual(os.readlink(link), "../Topics/finance/new.pdf")  # relative: survives moving the archive
        self.assertEqual(link.read_text(), "x")
        self.assertLess(abs(link.lstat().st_mtime - time.time()), 5)       # dated when it was sorted

    def test_shortcuts_follow_a_file_to_its_new_topic_and_vanish_when_it_is_put_back(self):
        fid = self._sorted("ticket.pdf", topic="other")
        render.render(self.cfg, self.store)
        organize.set_topic(self.cfg, self.store, fid, "travel")
        render.render(self.cfg, self.store)
        self.assertEqual(os.readlink(self.cfg.recent_dir / "ticket.pdf"), "../Topics/travel/ticket.pdf")
        with contextlib.redirect_stdout(io.StringIO()):
            organize.undo(self.cfg, self.store, ids=[fid])
        render.render(self.cfg, self.store)
        self.assertEqual(list(self.cfg.recent_dir.iterdir()), [])

    def test_same_name_in_two_topics_gets_two_shortcuts(self):
        self._sorted("scan.pdf", topic="finance")
        self._sorted("scan.pdf", topic="travel")
        render.render(self.cfg, self.store)
        self.assertEqual(sorted(p.name for p in self.cfg.recent_dir.iterdir()), ["scan (finance).pdf", "scan.pdf"])

    def test_older_german_archives_get_a_german_folder_name(self):
        (self.cfg.root / "Topics").rmdir()
        (self.cfg.root / "Themen").mkdir()
        self.assertEqual(self.cfg.recent_dir.name, "Zuletzt")
        self.assertEqual(config.to_dict(self.cfg)["folder_names"]["recent"], "Zuletzt")

    def test_nothing_is_rewritten_when_nothing_changed(self):
        self._sorted("a.pdf")
        self.assertTrue(render.render_if_changed(self.cfg, self.store))
        agents = self.cfg.root / "AGENTS.md"
        written = [p for p in self.cfg.root.rglob("*") if p.is_file() and not p.is_symlink()]
        self.assertGreaterEqual(len(written), 3)   # AGENTS.md, the topic's index, the day's log
        before = agents.stat().st_mtime_ns
        for p in written:
            os.utime(p, (1_000_000, 1_000_000))    # an old date: any file written again would lose it
        self.assertFalse(render.render_if_changed(self.cfg, self.store))
        self.assertEqual([p for p in written if p.stat().st_mtime != 1_000_000], [])
        os.utime(agents, ns=(before, before))
        # A full render a minute later only has a new "generated on" time to offer – not worth a rewrite.
        with mock.patch.object(render, "datetime") as fake:
            fake.now.return_value = datetime.now() + timedelta(minutes=3)
            fake.fromisoformat = datetime.fromisoformat
            render.render(self.cfg, self.store)
        self.assertEqual(agents.stat().st_mtime_ns, before)
        self._sorted("b.pdf")
        self.assertTrue(render.render_if_changed(self.cfg, self.store))
        self.assertIn("b.pdf", (self.cfg.topics_dir / "finance" / "_index.md").read_text())
        self.assertIn("Recent/", agents.read_text())


class FindTest(Base):
    def test_find_by_name_topic_or_the_folder_it_came_from(self):
        self.file("Invoice_utilities.pdf")
        self.file("holiday.jpg", self.desktop)
        self.plan()
        organize.apply(self.cfg, self.store)

        def find(*words):
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                cli.cmd_find(self.cfg, self.store, argparse.Namespace(words=list(words), limit=10, reveal=False))
            return out.getvalue()

        self.assertIn("Invoice_utilities.pdf", find("utilities"))
        self.assertNotIn("holiday.jpg", find("utilities"))
        self.assertIn("Invoice_utilities.pdf", find("INVOICE", "downloads"))   # every word has to match somewhere
        self.assertNotIn("holiday.jpg", find("invoice", "downloads"))
        self.assertIn("holiday.jpg", find("desktop"))                 # where it used to be
        both = find("finance")
        self.assertIn("came from", both)
        self.assertIn("Topics/finance/holiday.jpg", both)             # where it is now
        with self.assertRaises(SystemExit):
            find("nothing-like-this")


class MemoryTest(unittest.TestCase):
    def setUp(self):
        raw = config.to_dict(config.load(Path("/missing.toml")))
        self.cfg = config._from_raw(raw)

    def _run(self, loaded_before: bool | None, calls: int) -> list:
        sent = []

        def request(cfg, path, payload, timeout):
            sent.append((path, payload))
            return {"models": [{"name": cfg.model}] if loaded_before else []}

        with mock.patch.object(llm, "_request", side_effect=request), mock.patch.object(llm, "calls_made", 0):
            if loaded_before is None:
                with mock.patch.object(llm, "is_loaded", return_value=None), llm.released_after(self.cfg):
                    llm.calls_made += calls
            else:
                with llm.released_after(self.cfg):
                    llm.calls_made += calls
        return [(p, pl) for p, pl in sent if p == "/api/generate"]

    def test_a_run_that_loaded_the_model_unloads_it(self):
        (unload,) = self._run(loaded_before=False, calls=3)
        self.assertEqual(unload[1], {"model": self.cfg.model, "keep_alive": 0})

    def test_a_model_someone_else_loaded_or_a_run_without_calls_changes_nothing(self):
        self.assertEqual(self._run(loaded_before=True, calls=3), [])
        self.assertEqual(self._run(loaded_before=False, calls=0), [])
        self.assertEqual(self._run(loaded_before=None, calls=3), [])

    def test_other_servers_are_left_to_manage_their_memory(self):
        cfg = dataclasses.replace(self.cfg, llm_backend="openai")
        with mock.patch.object(llm, "_request", side_effect=AssertionError("no request expected")):
            self.assertIsNone(llm.is_loaded(cfg))
            llm.unload(cfg)


class HistoryStampTest(unittest.TestCase):
    def test_an_unchanged_history_is_not_copied_again(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td).resolve()
            raw = config.to_dict(config.load(base / "missing.toml"))
            raw.update(root=str(base / "Tidywise"), watch=[], links_enabled=True, browsers=["chrome"])
            cfg = dataclasses.replace(config._from_raw(raw), state_dir=base / "state")
            cfg.ensure_dirs()
            store = Store(cfg.db_path)
            history = base / "History"
            con = sqlite3.connect(history)
            con.executescript("CREATE TABLE urls(id INTEGER PRIMARY KEY, url TEXT, title TEXT, last_visit_time INTEGER);"
                              "CREATE TABLE visits(id INTEGER PRIMARY KEY, url INTEGER, visit_time INTEGER);"
                              "CREATE TABLE keyword_search_terms(url_id INTEGER, term TEXT);")
            when = chrome.dt_to_chrome(datetime.now() - timedelta(hours=1))
            con.execute("INSERT INTO urls VALUES(1, 'https://example.org/page', 'A page', ?)", (when,))
            con.execute("INSERT INTO visits VALUES(1, 1, ?)", (when,))
            con.commit()
            con.close()
            reads = []
            real_read = chrome.browsers.Browser.read

            def read(self, path, since):
                reads.append(path)
                return real_read(self, path, since)

            with mock.patch.object(chrome, "history_path", return_value=history), \
                    mock.patch.object(chrome.browsers.Browser, "read", read), \
                    mock.patch.object(chrome, "_classify", side_effect=lambda cfg, items, **kw: [cfg.fallback] * len(items)):
                self.assertEqual(chrome.sync(cfg, store, verbose=False, force=True)[0], 1)
                first_run = store.get_meta("chrome_last_run")
                self.assertEqual(chrome.sync(cfg, store, verbose=False, force=True), (0, 0))
                self.assertEqual(len(reads), 1)                       # second time: looked at the stamp, copied nothing
                self.assertIsNotNone(first_run)
                self.assertIsNotNone(store.get_meta("chrome_last_run"))  # … but the sync still counts as done

                con = sqlite3.connect(history)
                con.execute("INSERT INTO urls VALUES(2, 'https://example.org/second', 'Second page', ?)", (when + 5,))
                con.execute("INSERT INTO visits VALUES(2, 2, ?)", (when + 5,))
                con.commit()
                con.close()
                self.assertEqual(chrome.sync(cfg, store, verbose=False, force=True)[0], 1)
                self.assertEqual(len(reads), 2)

                # Safari and Firefox keep new visits in a separate write-ahead file for a while.
                before = os.stat(history)
                Path(str(history) + "-wal").write_bytes(b"not yet in the main file")
                os.utime(history, ns=(before.st_atime_ns, before.st_mtime_ns))
                chrome.sync(cfg, store, verbose=False, force=True)
                self.assertEqual(len(reads), 3)

                # A stamp alone proves nothing: without a remembered position the history was never read.
                store.db.execute("DELETE FROM meta WHERE key LIKE 'chrome_last_visit%' OR key LIKE '%position%' "
                                 "OR key LIKE '%last_visit%'")
                store.commit()
                chrome.sync(cfg, store, verbose=False, force=True)
                self.assertEqual(len(reads), 4)
            store.db.close()


class XattrTest(unittest.TestCase):
    def test_a_file_without_download_source_has_none(self):
        with tempfile.TemporaryDirectory() as td:
            f = Path(td) / "plain.txt"
            f.write_text("x")
            self.assertEqual(extract.where_froms(f), [])
            self.assertIsNone(extract.xattr(f, "com.apple.metadata:kMDItemWhereFroms"))
            self.assertEqual(extract.where_froms(Path(td) / "missing.txt"), [])


if __name__ == "__main__":
    unittest.main()


class ReviewFindingsTest(Base):
    """What an adversarial review broke – each test is one of its reproductions."""

    def _sorted(self, name: str, folder: Path | None = None) -> Path:
        self.file(name, folder)
        self.plan()
        dst = [d for s_, d in organize.apply(self.cfg, self.store) if Path(s_).name == name]
        return Path(dst[0])

    def _same_file_other_case(self, p: Path) -> bool:
        return (p.parent / p.name.upper()).exists()   # false on a case-sensitive disk

    def test_a_kept_file_stays_kept_when_its_name_is_spelled_the_other_way(self):
        f = self.file("invoice.pdf")
        if not self._same_file_other_case(f):
            self.skipTest("needs a disk that ignores case, like a Mac's")
        organize.keep(self.cfg, self.store, [str(self.downloads / "INVOICE.pdf")])     # typed in capitals
        self.assertEqual(organize.kept_paths(self.store), {str(f)})                    # stored as the folder lists it
        self.assertEqual(self.plan(), [])
        f.rename(self.downloads / "Invoice.pdf")                                       # renamed in Finder
        self.assertEqual(self.plan(), [])
        self.assertEqual(organize.apply(self.cfg, self.store, automatic=True), [])
        nfd = self.file("Rechnung_Ma\u0308rz.pdf")                                      # “ä” written as a + dots
        organize.keep(self.cfg, self.store, [str(self.downloads / "Rechnung_M\u00e4rz.pdf")])
        self.assertEqual(self.plan(), [])
        self.assertTrue(nfd.exists())

    def test_a_kept_file_is_not_forgotten_while_its_folder_is_away(self):
        f = self.file("keep-me.pdf")
        organize.keep(self.cfg, self.store, [str(f)])
        away = self.downloads.with_name("Downloads-unplugged")
        self.downloads.rename(away)
        self.assertEqual(self.plan(), [])
        self.assertEqual(len(self.store.kept()), 1)          # nobody knows whether the file is gone
        away.rename(self.downloads)
        self.assertEqual(self.plan(), [])
        self.assertTrue(f.exists())

    def test_sorting_a_kept_file_after_all_reads_it_again_if_it_changed(self):
        f = self.file("draft.txt")
        (row,) = self.plan()
        organize.keep(self.cfg, self.store, [row["id"]])
        f.write_text("something else entirely, and much longer than before")
        organize.unkeep(self.cfg, self.store)
        self.plan()
        self.assertEqual(self.asked, ["draft.txt", "draft.txt"])   # the old topic belonged to the old content

    def test_recent_leaves_other_peoples_links_alone(self):
        target = self._sorted("invoice.pdf")
        render.render(self.cfg, self.store)
        recent = self.cfg.recent_dir
        projects = Path(self.dir.name).resolve() / "projects"
        projects.mkdir()
        os.symlink(projects, recent / "My projects")                 # theirs: leads somewhere else
        os.symlink(target, recent / "the invoice")                   # theirs too, although it leads into Topics/
        (recent / "notes.txt").write_text("mine")
        render.render(self.cfg, self.store)
        mine = ["My projects", "notes.txt", "the invoice"]
        self.assertEqual(sorted(p.name for p in recent.iterdir()), sorted(mine + ["invoice.pdf"]))
        self.assertTrue(projects.is_dir())
        (recent / "invoice.pdf").unlink()                            # they swap our shortcut for a link of their own
        os.symlink(projects, recent / "invoice.pdf")
        render.render(self.cfg, self.store)
        self.assertEqual(os.readlink(recent / "invoice.pdf"), str(projects))
        (recent / "invoice.pdf").unlink()
        render.render(self.cfg, self.store)                          # … and ours comes back once the name is free
        self.assertTrue((recent / "invoice.pdf").samefile(target))
        organize.undo(self.cfg, self.store, ids=[self.store.moved()[0]["id"]])   # our own shortcut does go away
        render.render(self.cfg, self.store)
        self.assertEqual(sorted(p.name for p in recent.iterdir() if os.path.lexists(p)), mine)

    def test_recent_does_nothing_in_a_folder_that_is_a_link_to_somewhere_else(self):
        self._sorted("invoice.pdf")
        theirs = Path(self.dir.name).resolve() / "theirs"
        theirs.mkdir()
        os.symlink("/etc/hosts", theirs / "hosts link")
        self.cfg.recent_dir.parent.mkdir(parents=True, exist_ok=True)
        if self.cfg.recent_dir.exists():
            for p in self.cfg.recent_dir.iterdir():
                p.unlink()
            self.cfg.recent_dir.rmdir()
        os.symlink(theirs, self.cfg.recent_dir)
        render.render(self.cfg, self.store)
        self.assertEqual([p.name for p in theirs.iterdir()], ["hosts link"])

    def test_recent_tells_two_files_of_the_same_name_apart_by_topic_also_with_year_folders(self):
        self.cfg = dataclasses.replace(self.cfg, subfolders="year")
        self.cfg.ensure_dirs()
        with mock.patch.object(organize, "classify", side_effect=lambda cfg, p, store: dict(ANSWER, topic="finance", source_url=None)):
            self._sorted("scan.pdf")
        with mock.patch.object(organize, "classify", side_effect=lambda cfg, p, store: dict(ANSWER, topic="travel", source_url=None)):
            self._sorted("scan.pdf", self.desktop)
        render.render(self.cfg, self.store)
        self.assertEqual(sorted(p.name for p in self.cfg.recent_dir.iterdir()), ["scan (finance).pdf", "scan.pdf"])

    def test_the_index_is_rewritten_when_something_on_disk_changed(self):
        target = self._sorted("invoice.pdf")
        self.assertTrue(render.render_if_changed(self.cfg, self.store))
        self.assertFalse(render.render_if_changed(self.cfg, self.store))
        (self.downloads / "MyProject").mkdir()                        # a folder that stays where it is
        self.assertTrue(render.render_if_changed(self.cfg, self.store))
        self.assertIn("MyProject", (self.cfg.root / "AGENTS.md").read_text())
        other = Path(self.dir.name).resolve() / "Scans"               # another folder to look in
        other.mkdir()
        self.cfg = dataclasses.replace(self.cfg, watch=[*self.cfg.watch, other])
        self.assertTrue(render.render_if_changed(self.cfg, self.store))
        self.cfg = dataclasses.replace(self.cfg, watch=[w for w in self.cfg.watch if w != self.desktop])
        self.assertTrue(render.render_if_changed(self.cfg, self.store))
        (target.parent / "_index.md").unlink()                        # a generated file went missing
        self.assertTrue(render.render_if_changed(self.cfg, self.store))
        self.assertTrue((target.parent / "_index.md").exists())
        target.unlink()                                               # the sorted file was deleted in Finder
        self.assertTrue(render.render_if_changed(self.cfg, self.store))
        self.assertFalse(os.path.lexists(self.cfg.recent_dir / "invoice.pdf"))
        self.assertFalse(render.render_if_changed(self.cfg, self.store))

    def test_a_shortcut_goes_away_the_day_it_turns_too_old_not_a_day_later(self):
        self._sorted("invoice.pdf")
        sorted_at = datetime.now().replace(hour=8, minute=0, second=0, microsecond=0)
        self.store.db.execute("UPDATE files SET moved_at=?", (sorted_at.isoformat(timespec="seconds"),))
        self.store.commit()
        def at(moment):
            fake = mock.patch.object(render, "datetime")
            m = fake.start(); self.addCleanup(fake.stop)
            m.now.return_value = moment; m.fromisoformat = datetime.fromisoformat
            return fake
        day14 = sorted_at + timedelta(days=render.RECENT_DAYS)
        f = at(day14.replace(hour=7)); render.render_if_changed(self.cfg, self.store); f.stop()
        self.assertTrue(os.path.lexists(self.cfg.recent_dir / "invoice.pdf"))
        f = at(day14.replace(hour=20)); wrote = render.render_if_changed(self.cfg, self.store); f.stop()
        self.assertTrue(wrote)
        self.assertFalse(os.path.lexists(self.cfg.recent_dir / "invoice.pdf"))

    def test_a_shortcut_carries_the_date_the_file_was_sorted(self):
        self._sorted("invoice.pdf")
        three_days_ago = datetime.now() - timedelta(days=3)
        self.store.db.execute("UPDATE files SET moved_at=?", (three_days_ago.isoformat(timespec="seconds"),))
        self.store.commit()
        render.render(self.cfg, self.store)
        link = self.cfg.recent_dir / "invoice.pdf"
        self.assertAlmostEqual(os.lstat(link).st_mtime, three_days_ago.timestamp(), delta=2)

    def test_find_by_old_folder_does_not_match_the_archives_own_path(self):
        base = Path(self.dir.name).resolve()
        raw = dict(self.raw, root=str(self.downloads / "Tidywise"))    # the default: the archive lives in Downloads
        self.cfg = dataclasses.replace(config._from_raw(raw), state_dir=base / "state")
        self.cfg.ensure_dirs()
        self._sorted("holiday.jpg", self.desktop)
        self._sorted("report.pdf")
        def find(*words):
            out = io.StringIO()
            try:
                with contextlib.redirect_stdout(out):
                    cli.cmd_find(self.cfg, self.store, argparse.Namespace(words=list(words), limit=10, reveal=False))
            except SystemExit:
                return []
            return [n for n in ("holiday.jpg", "report.pdf") if f"  {n}" in out.getvalue()]
        self.assertEqual(find("downloads"), ["report.pdf"])
        self.assertEqual(find("desktop"), ["holiday.jpg"])
        self.assertEqual(find("topics"), [])
        self.assertEqual(find("finance"), ["holiday.jpg", "report.pdf"])   # the topic folder still counts

    def test_keep_tells_a_number_from_a_file_called_like_one(self):
        self.file("report.pdf")
        (row,) = self.plan()
        loose = self.file(str(row["id"]))
        here = os.getcwd()
        os.chdir(self.downloads)
        self.addCleanup(os.chdir, here)
        with self.assertRaises(SystemExit) as e, contextlib.redirect_stdout(io.StringIO()):
            cli.cmd_keep(self.cfg, self.store, argparse.Namespace(targets=[str(row["id"])]))
        self.assertIn(f"./{row['id']}", str(e.exception))
        with contextlib.redirect_stdout(io.StringIO()):
            cli.cmd_keep(self.cfg, self.store, argparse.Namespace(targets=[f"./{row['id']}"]))
        self.assertEqual(organize.kept_paths(self.store), {str(loose)})
        with self.assertRaises(SystemExit), contextlib.redirect_stdout(io.StringIO()):   # “²” is no number
            cli.cmd_keep(self.cfg, self.store, argparse.Namespace(targets=["\u00b2"]))

    def test_a_download_source_is_read_from_the_file(self):
        import ctypes, plistlib, sys
        if sys.platform != "darwin":
            self.skipTest("extended attributes as macOS stores them")
        f = self.file("paper.pdf")
        value = plistlib.dumps(["https://example.org/paper.pdf", "https://example.org/"], fmt=plistlib.FMT_BINARY)
        libc = ctypes.CDLL("/usr/lib/libSystem.dylib", use_errno=True)
        self.assertEqual(libc.setxattr(os.fsencode(f), b"com.apple.metadata:kMDItemWhereFroms", value, len(value), 0, 0), 0)
        self.assertEqual(extract.xattr(f, "com.apple.metadata:kMDItemWhereFroms"), value)

    def test_keeping_works_through_another_spelling_of_the_watched_folder(self):
        f = self.file("a.pdf")
        alias = Path(self.dir.name).resolve() / "DL-alias"
        os.symlink(self.downloads, alias)
        organize.keep(self.cfg, self.store, [str(alias / "a.pdf")])
        self.assertEqual(organize.kept_paths(self.store), {str(f)})
        self.assertEqual(self.plan(), [])

    def test_sorting_a_kept_file_after_all_forgets_one_that_is_gone(self):
        f = self.file("gone.pdf")
        (row,) = self.plan()
        organize.keep(self.cfg, self.store, [row["id"]])
        f.unlink()
        self.assertEqual(organize.unkeep(self.cfg, self.store), [])
        self.assertEqual(self.store.kept(), [])
        self.assertEqual(self.plan(), [])

    def test_the_index_is_rewritten_when_topics_links_searches_or_the_date_changed(self):
        self._sorted("invoice.pdf")
        render.render(self.cfg, self.store)
        unchanged = lambda: self.assertFalse(render.render_if_changed(self.cfg, self.store))   # noqa: E731
        changed = lambda: self.assertTrue(render.render_if_changed(self.cfg, self.store))      # noqa: E731
        unchanged()
        self.store.upsert_link("https://example.org/a", "A page", "example.org", "finance", now_iso(), now_iso(), 1)
        self.store.commit()
        changed(); unchanged()
        self.store.add_search("how to file taxes", now_iso())
        self.store.commit()
        changed(); unchanged()
        topics = [dataclasses.replace(t, name=t.name + " & more") if t.slug == "finance" else t for t in self.cfg.topics]
        self.cfg = dataclasses.replace(self.cfg, topics=topics)
        changed(); unchanged()
        self.cfg = dataclasses.replace(self.cfg, subfolders="year")
        changed(); unchanged()
        tomorrow = mock.patch.object(render, "date")
        m = tomorrow.start(); self.addCleanup(tomorrow.stop)
        m.today.return_value = (datetime.now() + timedelta(days=1)).date()
        m.fromisoformat = __import__("datetime").date.fromisoformat
        changed()

    def test_the_record_of_model_calls_stays_small(self):
        from tidywise import telemetry
        with mock.patch.object(telemetry, "KEEP_CALLS", 300):
            for i in range(800):
                telemetry.record_call(self.cfg, "file", f"call {i}", None)
        con = sqlite3.connect(self.cfg.db_path)
        count, oldest = con.execute("SELECT count(*), min(id) FROM llm_calls").fetchone()
        con.close()
        self.assertEqual((count, oldest), (300, 501))


class FinalReviewTest(Base):
    """What the last independent review still found."""

    def test_a_kept_file_stays_kept_when_it_is_renamed_or_moved_to_another_watched_folder(self):
        f = self.file("invoice.pdf")
        self.plan()
        ((_, sorted_to),) = organize.apply(self.cfg, self.store)
        organize.undo(self.cfg, self.store, ids=[self.store.moved()[0]["id"]])          # put back: stays there
        renamed = f.with_name("invoice final.pdf")
        f.rename(renamed)                                                                # renamed in Finder
        self.assertEqual(self.plan(), [])
        self.assertEqual(organize.kept_paths(self.store), {str(renamed)})
        elsewhere = self.desktop / "invoice final.pdf"
        renamed.rename(elsewhere)                                                        # dragged to the Desktop
        self.assertEqual(self.plan(), [])
        self.assertEqual(organize.kept_paths(self.store), {str(elsewhere)})
        self.assertEqual(organize.apply(self.cfg, self.store, automatic=True), [])
        self.assertFalse(Path(sorted_to).exists())
        draft = self.file("draft.txt")                                                   # left alone before it was read
        organize.keep(self.cfg, self.store, [str(draft)])
        draft.rename(draft.with_name("draft v2.txt"))
        self.assertEqual(self.plan(), [])
        self.assertEqual(self.asked, ["invoice.pdf"])                                    # nothing was read again
        elsewhere.unlink()                                                               # really gone: forgotten
        self.plan()
        self.assertEqual(organize.kept_paths(self.store), {str(draft.with_name("draft v2.txt"))})

    def test_putting_back_a_file_that_is_gone_fails_instead_of_claiming_success(self):
        self.file("invoice.pdf")
        self.plan()
        ((_, sorted_to),) = organize.apply(self.cfg, self.store)
        row = self.store.moved()[0]
        Path(sorted_to).unlink()                                                         # deleted in Finder
        with self.assertRaises(SystemExit) as e, contextlib.redirect_stdout(io.StringIO()):
            cli.cmd_undo(self.cfg, self.store, argparse.Namespace(last=None, ids=[row["id"]], all=False, resort=False))
        self.assertIn("Nothing put back", str(e.exception))
        with self.assertRaises(SystemExit) as e, contextlib.redirect_stdout(io.StringIO()):
            cli.cmd_unkeep(self.cfg, self.store, argparse.Namespace(ids=[row["id"]], all=False))
        self.assertIn("Nothing changed", str(e.exception))

    def test_setting_one_folders_waiting_time_leaves_the_other_folders_rules(self):
        self.cfg = dataclasses.replace(self.cfg, folder_min_age_minutes={self.desktop: 5.0})
        with mock.patch.object(cli, "load", return_value=self.cfg):
            merged = cli._parse_value("folder_min_age_minutes", f"{self.downloads}=10080")
            self.assertEqual(merged, {str(self.desktop): 5.0, str(self.downloads): 10080.0})
            self.assertEqual(cli._parse_value("folder_min_age_minutes", f"{self.desktop}=default"), {})
            with self.assertRaises(SystemExit):
                cli._parse_value("folder_min_age_minutes", f"{self.downloads}=soon")

    def test_a_folder_rule_matches_the_watched_folder_by_another_route(self):
        alias = Path(self.dir.name).resolve() / "DL-alias"
        os.symlink(self.downloads, alias)
        raw = dict(self.raw, ask_first=[str(alias)], folder_min_age_minutes={str(alias): 30})
        cfg = config._from_raw(raw)
        self.assertEqual(cfg.ask_first, [self.downloads])
        self.assertEqual(cfg.min_age_for(self.downloads), 30.0)
