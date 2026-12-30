import json
import os
import pathlib
import sqlite3
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
WRAPPER = ROOT / "bin" / "opengoose"


class TestHostCredentialImport(unittest.TestCase):
    def _make_db(self, path, rows):
        con = sqlite3.connect(path)
        con.execute(
            "CREATE TABLE credential ("
            "id TEXT PRIMARY KEY, integration_id TEXT, label TEXT NOT NULL, "
            "value TEXT NOT NULL, connector_id TEXT, method_id TEXT, "
            "active INTEGER, time_created INTEGER NOT NULL, "
            "time_updated INTEGER NOT NULL)"
        )
        for idx, (integration, value, active, updated) in enumerate(rows):
            con.execute(
                "INSERT INTO credential VALUES (?, ?, ?, ?, NULL, NULL, ?, ?, ?)",
                (
                    f"cred_{idx}",
                    integration,
                    integration.title(),
                    json.dumps(value),
                    active,
                    updated,
                    updated,
                ),
            )
        con.commit()
        con.close()

    def _run_doctor(self, tmp):
        home = pathlib.Path(tmp) / "home"
        state = home / ".local" / "state" / "opengoose"
        (home / ".config").mkdir(parents=True, exist_ok=True)
        (home / ".local" / "share").mkdir(parents=True, exist_ok=True)
        env = os.environ.copy()
        for key in (
            "ANTHROPIC_API_KEY",
            "OPENROUTER_API_KEY",
            "OPS_STATE_DIR",
            "OPS_WORKSPACE",
            "OPS_POLICY",
            "OPS_HOST_HOME",
            "UPSTREAM_PROXY",
        ):
            env.pop(key, None)
        env.update(
            {
                "HOME": str(home),
                "XDG_CONFIG_HOME": str(home / ".config"),
                "XDG_DATA_HOME": str(home / ".local" / "share"),
                "XDG_STATE_HOME": str(home / ".local" / "state"),
                "XDG_CACHE_HOME": str(home / ".cache"),
                "OPS_STATE_DIR": str(state),
                "OPS_WORKSPACE": str(home / "workspace"),
            }
        )
        init = subprocess.run(
            [str(WRAPPER), "init"],
            env=env,
            text=True,
            capture_output=True,
            timeout=60,
        )
        self.assertEqual(init.returncode, 0, init.stderr)
        proc = subprocess.run(
            [str(WRAPPER), "doctor"],
            env=env,
            text=True,
            capture_output=True,
            timeout=60,
        )
        return proc, state

    def test_reads_plain_api_key_from_sqlite_db(self):
        with tempfile.TemporaryDirectory() as tmp:
            db = pathlib.Path(tmp) / "home" / ".local" / "share" / "opencode" / "opencode.db"
            db.parent.mkdir(parents=True)
            active_key = "TEST_ONLY_openrouter_active_placeholder"
            inactive_key = "TEST_ONLY_openrouter_inactive_placeholder"
            oauth_token = "oauth-access-token-should-not-export"
            self._make_db(
                db,
                [
                    ("openrouter", {"type": "api", "key": inactive_key}, 0, 200),
                    ("openrouter", {"type": "key", "key": active_key}, 1, 100),
                    (
                        "anthropic",
                        {"type": "oauth", "access": oauth_token, "refresh": "r"},
                        1,
                        300,
                    ),
                ],
            )
            proc, state = self._run_doctor(tmp)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("openrouter auth: host", proc.stdout)
            self.assertIn("anthropic auth: none", proc.stdout)
            self.assertNotIn(active_key, proc.stdout + proc.stderr)
            self.assertNotIn(oauth_token, proc.stdout + proc.stderr)
            effective = state / ".env.effective"
            body = effective.read_text()
            self.assertIn(f"OPENROUTER_API_KEY={active_key}", body)
            self.assertNotIn(inactive_key, body)
            self.assertNotIn("ANTHROPIC_API_KEY=oauth-access-token", body)
            self.assertEqual(effective.stat().st_mode & 0o777, 0o600)

    def test_sqlite_db_precedes_and_falls_back_to_legacy_auth_json(self):
        with tempfile.TemporaryDirectory() as tmp:
            data = pathlib.Path(tmp) / "home" / ".local" / "share" / "opencode"
            data.mkdir(parents=True)
            db_key = "TEST_ONLY_openrouter_db_placeholder"
            stale_auth_key = "TEST_ONLY_openrouter_stale_placeholder"
            anthropic_key = "TEST_ONLY_anthropic_legacy_placeholder"
            (data / "auth.json").write_text(
                json.dumps(
                    {
                        "openrouter": {"type": "api", "key": stale_auth_key},
                        "anthropic": {"type": "api", "key": anthropic_key},
                    }
                )
            )
            self._make_db(
                data / "opencode.db",
                [("openrouter", {"type": "key", "key": db_key}, 1, 100)],
            )
            proc, state = self._run_doctor(tmp)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("openrouter auth: host", proc.stdout)
            self.assertIn("anthropic auth: host", proc.stdout)
            body = (state / ".env.effective").read_text()
            self.assertIn(f"OPENROUTER_API_KEY={db_key}", body)
            self.assertNotIn(stale_auth_key, body)
            self.assertIn(f"ANTHROPIC_API_KEY={anthropic_key}", body)


if __name__ == "__main__":
    unittest.main()
