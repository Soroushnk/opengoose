import contextlib
import importlib.util
import io
import pathlib
import sqlite3
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
_spec = importlib.util.spec_from_file_location(
    "opengoose_sessions", ROOT / "bin" / "opengoose-sessions.py"
)
opengoose_sessions = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(opengoose_sessions)


class TestSessionsRemap(unittest.TestCase):
    def _make_db(self, path):
        con = sqlite3.connect(path)
        con.execute(
            "CREATE TABLE session (id TEXT, directory TEXT, path TEXT, title TEXT, time_updated INTEGER)"
        )
        con.execute("CREATE TABLE project_directory (directory TEXT)")
        con.execute(
            "INSERT INTO session VALUES ('ses_1', '/work', '/some/path', 'old', 1000)"
        )
        con.execute(
            "INSERT INTO session VALUES ('ses_2', '/keep', '/keep', 'keep', 2000)"
        )
        con.execute("INSERT INTO project_directory VALUES ('/work')")
        con.commit()
        con.close()

    def test_remap_updates_work_sessions_and_creates_backup(self):
        with tempfile.TemporaryDirectory() as tmp:
            db = str(pathlib.Path(tmp) / "opencode.db")
            self._make_db(db)
            target = "/home/user/projects/demo"
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = opengoose_sessions.do_remap(target, [("test", db)], yes=True)
            self.assertEqual(rc, 0)
            con = sqlite3.connect(db)
            rows = dict(con.execute("SELECT id, directory FROM session"))
            proj = con.execute("SELECT directory FROM project_directory").fetchone()[0]
            con.close()
            self.assertEqual(rows["ses_1"], target)
            self.assertEqual(rows["ses_2"], "/keep")
            self.assertEqual(proj, target)
            backups = list(pathlib.Path(tmp).glob("opencode.db.bak-*"))
            self.assertEqual(len(backups), 1)

    def test_remap_rejects_relative_target(self):
        with tempfile.TemporaryDirectory() as tmp:
            db = str(pathlib.Path(tmp) / "opencode.db")
            self._make_db(db)
            with contextlib.redirect_stdout(io.StringIO()):
                rc = opengoose_sessions.do_remap("relative/path", [("test", db)], yes=True)
            self.assertEqual(rc, 2)

    def test_no_work_sessions_is_noop(self):
        with tempfile.TemporaryDirectory() as tmp:
            db = str(pathlib.Path(tmp) / "opencode.db")
            self._make_db(db)
            con = sqlite3.connect(db)
            con.execute("UPDATE session SET directory='/elsewhere' WHERE directory='/work'")
            con.commit()
            con.close()
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = opengoose_sessions.do_remap("/tmp/project", [("test", db)], yes=True)
            self.assertEqual(rc, 0)
            self.assertIn("nothing to remap", out.getvalue())


if __name__ == "__main__":
    unittest.main()
