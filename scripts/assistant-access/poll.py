#!/usr/bin/env python3
"""A single bounded poll or dry-run decision. No scheduler, model or notification API."""
import argparse
from datetime import datetime, timedelta, timezone
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import sqlite3
import stat

from daymail_mcp import Daymail, FEED, Unavailable

PREVIEW = "A private update needs your attention."


def token(value):
    return isinstance(value, str) and re.fullmatch("[a-f0-9]{32}", value) is not None


def instant(value):
    return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)


def eligible(change, now):
    rating = change["rating"]
    if not (rating["native_reserved"] is False and rating["state"] == "current"
            and rating["priority"] == "high" and rating["action"] == "open"
            and rating["reply"] == "none_seen" and rating["next_step"] in ("reply", "confirm_attendance", "review_request")
            and change["summary"] and rating["deadline"]):
        return False
    return timedelta() < instant(rating["deadline"]) - now <= timedelta(hours=48)


def read_page(client, cursor, now):
    page = client.call(FEED, {"cursor": cursor, "limit": 25} if cursor else {})
    if "error" in page:
        raise Unavailable("reset_required" if page["error"] == "reset_required" else "unavailable")
    if (page["version"] != 1 or page["coverage"] != "current"
            or not timedelta() <= now - instant(page["checked_at"]) <= timedelta(minutes=10)
            or not token(page["next_cursor"]) or type(page["has_more"]) is not bool
            or type(page["alert_owner"]) is not bool or not isinstance(page["changes"], list)
            or len(page["changes"]) > 25 or (page["has_more"] and page["next_cursor"] == cursor)):
        raise Unavailable()
    for change in page["changes"]:
        if not all(token(change[key]) for key in ("arrival_ref", "thread_ref", "event_ref")):
            raise Unavailable()
    return page


def initialize(db):
    db.executescript("""
      CREATE TABLE IF NOT EXISTS checkpoint(id INTEGER PRIMARY KEY CHECK(id=1), cursor TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS decisions(arrival TEXT PRIMARY KEY, source TEXT NOT NULL, stamp INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS candidates(arrival TEXT PRIMARY KEY, event TEXT UNIQUE NOT NULL, thread TEXT NOT NULL,
                                           prior TEXT NOT NULL, stamp INTEGER NOT NULL);
    """)


def receipt(db, arrival, source, timestamp):
    """Trusted receipt import uses a mapped opaque arrival reference, never a subject or Gmail API ID."""
    if not token(arrival) or source not in ("gmail", "daymail", "declined", "would_alert"):
        raise ValueError()
    db.execute("DELETE FROM candidates WHERE arrival=?", (arrival,))
    return db.execute("INSERT OR IGNORE INTO decisions VALUES(?,?,?)", (arrival, source, timestamp)).rowcount == 1


def poll(db, client, now, decision=None, external=None, rebaseline=False):
    """Co-commit processed pages and receipts. Revalidate each proposal before a decision."""
    stamp = int(now.timestamp())
    with db:
        db.execute("BEGIN IMMEDIATE")
        db.execute("DELETE FROM decisions WHERE stamp<?", (stamp - 31 * 86400,))
        db.execute("DELETE FROM candidates WHERE stamp<?", (stamp - 30 * 86400,))
        if external:
            receipt(db, *external, stamp)
            return {"status": "recorded"}
        if rebaseline:
            db.execute("DELETE FROM candidates")
            db.execute("DELETE FROM checkpoint")
        checkpoint = db.execute("SELECT cursor FROM checkpoint").fetchone()
        cursor = checkpoint[0] if checkpoint else None
        for _ in range(12):
            page = read_page(client, cursor, now)
            if not page["alert_owner"]:
                db.execute("DELETE FROM candidates")
            for item in page["changes"]:
                arrival = item["arrival_ref"]
                db.execute("DELETE FROM candidates WHERE arrival=?", (arrival,))
                if (cursor and page["alert_owner"] and eligible(item, now)
                        and not db.execute("SELECT 1 FROM decisions WHERE arrival=?", (arrival,)).fetchone()):
                    db.execute("INSERT INTO candidates VALUES(?,?,?,?,?)",
                               (arrival, item["event_ref"], item["thread_ref"], cursor, stamp))
            cursor = page["next_cursor"]
            db.execute("INSERT OR REPLACE INTO checkpoint VALUES(1,?)", (cursor,))
            if not page["has_more"]:
                break
        else:
            return {"status": "catching_up"}
        if not checkpoint:
            return {"status": "baseline"}
        # Store only opaque references. Re-reading the original window filters out
        # revisions superseded since the last poll, including a confirmed reply.
        candidates = []
        rows = db.execute("SELECT arrival,event,thread,prior FROM candidates ORDER BY stamp,event LIMIT 25").fetchall()
        for arrival, event, thread, prior in rows:
            live = read_page(client, prior, now)
            match = next((x for x in live["changes"] if x["event_ref"] == event and x["arrival_ref"] == arrival
                          and x["thread_ref"] == thread and eligible(x, now)), None)
            if not match or not live["alert_owner"]:
                db.execute("DELETE FROM candidates WHERE arrival=?", (arrival,))
                continue
            if decision and decision[0] == event:
                outcome = "would_alert" if decision[1] else "declined"
                if receipt(db, arrival, outcome, stamp) and decision[1]:
                    return {"status": "would_alert", "preview": PREVIEW}
                return {"status": "quiet"}
            if not any(x["thread_ref"] == thread for x in candidates):
                candidates.append(match)
        if decision:
            return {"status": "quiet"}
        return {"status": "review", "candidates": candidates} if candidates else {"status": "quiet"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--accept", metavar="EVENT_REF")
    group.add_argument("--decline", metavar="EVENT_REF")
    group.add_argument("--receipt", nargs=2, metavar=("SOURCE", "ARRIVAL_REF"))
    group.add_argument("--rebaseline", action="store_true", help="Skip a known coverage gap and start at the current head.")
    args = parser.parse_args()
    client = Daymail(os.environ.pop("DAYMAIL_ACCESS", ""))
    if client.name != FEED:
        raise Unavailable()
    os.umask(0o077)
    directory = Path.home() / "Library/Application Support/Daymail-Assistant-Access"
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = directory.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise Unavailable()
    database = directory / (sha256(client.secret.encode()).hexdigest() + ".sqlite")
    db = sqlite3.connect(database, timeout=5)
    try:
        initialize(db)
        decision = (args.accept or args.decline, bool(args.accept)) if args.accept or args.decline else None
        external = (args.receipt[1], args.receipt[0]) if args.receipt else None
        if external and external[1] not in ("gmail", "daymail"):
            raise ValueError()
        return poll(db, client, datetime.now(timezone.utc), decision, external, args.rebaseline)
    finally:
        db.close()


if __name__ == "__main__":
    try:
        print(json.dumps(main()))
    except (Unavailable, ValueError, OSError, TypeError, KeyError, sqlite3.Error) as error:
        print(json.dumps({"status": "reset_required" if str(error) == "reset_required" else "unavailable"}))
        raise SystemExit(1)
