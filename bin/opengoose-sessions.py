#!/usr/bin/env python3
"""Inspect / remap OpenCode session directory keys in host-backed DBs.

Sessions are keyed by the directory string they were created in.
Sessions created before the workspace was mounted at its host path are
filed under directory='/work' (all projects collapsed into one), so the
TUI session list for a real project path doesn't surface them up top.
`remap` rewrites those rows to a chosen host path (with a timestamped
backup first). It only touches session.directory (+ path reset) and
project_directory.directory when present.

Usage:
  opengoose-sessions.py list --db LABEL=PATH [--db LABEL=PATH ...]
  opengoose-sessions.py remap TARGET_PATH --db LABEL=PATH ... [--yes]
"""
import argparse
import datetime
import os
import shutil
import sqlite3
import sys


def connect(path):
    return sqlite3.connect(f"file:{path}?mode=rw", uri=True, timeout=30)


def fmt_ts(ms):
    if not ms:
        return "?"
    try:
        return datetime.datetime.fromtimestamp(ms / 1000).strftime("%m-%d %H:%M")
    except Exception:
        return "?"


def do_list(dbs):
    for label, path in dbs:
        print(f"== {label}: {path}")
        if not os.path.exists(path):
            print("   (no database yet)")
            continue
        try:
            con = connect(path)
        except Exception as e:
            print(f"   (cannot open: {e})")
            continue
        try:
            print("   by directory:")
            for directory, n, mx in con.execute(
                "SELECT directory, COUNT(*), MAX(time_updated) FROM session "
                "GROUP BY directory ORDER BY 3 DESC"
            ):
                print(f"     {n:3d}  {directory}  (latest {fmt_ts(mx)})")
            print("   latest sessions:")
            for sid, directory, title, upd in con.execute(
                "SELECT id, directory, title, time_updated FROM session "
                "ORDER BY time_updated DESC LIMIT 12"
            ):
                print(f"     {fmt_ts(upd)}  {sid[:20]}  {directory}  {(title or '')[:50]}")
        finally:
            con.close()


def do_remap(target, dbs, yes):
    if not os.path.isabs(target):
        print(f"opengoose-sessions: target must be an absolute path: {target!r}", file=sys.stderr)
        return 2
    total = 0
    plans = []
    for label, path in dbs:
        if not os.path.exists(path):
            continue
        try:
            con = connect(path)
            try:
                n = con.execute(
                    "SELECT COUNT(*) FROM session WHERE directory IN ('/work', '/work/')"
                ).fetchone()[0]
            finally:
                con.close()
        except sqlite3.OperationalError as e:
            print(f"{label}: skipped ({e}) — stop the stacks first (opengoose down)")
            continue
        except Exception as e:
            print(f"{label}: skipped ({e})")
            continue
        if n:
            plans.append((label, path, n))
            total += n
    if not plans:
        print("opengoose-sessions: no sessions filed under /work in any database — nothing to remap")
        return 0
    for label, _path, n in plans:
        print(f"  {label}: {n} session(s) from /work -> {target}")
    if not yes:
        try:
            ans = input(f"Remap {total} session(s) to {target}? Backups will be written first. [y/N] ")
        except EOFError:
            ans = ""
        if ans.strip().lower() not in ("y", "yes"):
            print("aborted (no changes made)")
            return 1
    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    for label, path, n in plans:
        con = connect(path)
        try:
            backup_path = f"{path}.bak-{stamp}"
            bak = sqlite3.connect(backup_path)
            try:
                con.backup(bak)
            finally:
                bak.close()
            cur = con.execute(
                "UPDATE session SET directory=?, path=NULL WHERE directory IN ('/work', '/work/')",
                (target,),
            )
            updated = cur.rowcount
            # project_directory mapping table (present in some builds)
            try:
                con.execute(
                    "UPDATE project_directory SET directory=? WHERE directory IN ('/work', '/work/')",
                    (target,),
                )
            except sqlite3.Error:
                pass
            con.commit()
            print(f"  {label}: remapped {updated} session(s); backup: {backup_path}")
        finally:
            con.close()
    print("Done. Relaunch opengoose in that directory — sessions are now filed under it.")
    return 0


def main():
    ap = argparse.ArgumentParser(prog="opengoose-sessions")
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("list", "remap"):
        sp = sub.add_parser(name)
        sp.add_argument("--db", action="append", required=True,
                        help="LABEL=PATH (repeatable)")
        if name == "remap":
            sp.add_argument("target", help="absolute host path to remap /work sessions to")
            sp.add_argument("--yes", action="store_true", help="skip confirmation prompt")
    args = ap.parse_args()
    dbs = []
    for item in args.db:
        label, _, path = item.partition("=")
        dbs.append((label, path))
    if args.cmd == "list":
        do_list(dbs)
        return 0
    return do_remap(args.target, dbs, args.yes)


if __name__ == "__main__":
    sys.exit(main())
