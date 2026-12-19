from datetime import datetime, timedelta, timezone
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts/assistant-access"))
from daymail_mcp import BRIEF, DRAFT, FEED, Daymail, Unavailable, respond, valid_response
from poll import PREVIEW, initialize, poll

NOW = datetime(2026, 12, 14, 10, 0, tzinfo=timezone.utc)
BASE, NEXT, END = "0"*32, "1"*32, "2"*32
ARRIVAL, THREAD, EVENT = "a"*32, "b"*32, "c"*32


def interview(**rating):
    return {"event_ref": EVENT, "thread_ref": THREAD, "arrival_ref": ARRIVAL, "label": "Interview",
            "summary": "The sender requests an interview response.",
            "rating": {"state": "current", "action": "open", "priority": "high", "reply": "none_seen",
                       "deadline": "2026-12-15T16:00:00Z", "next_step": "confirm_attendance",
                       "native_reserved": False, **rating}}


def page(cursor, changes, **fields):
    return {"version": 1, "coverage": "current", "checked_at": "2026-12-14T09:59:00Z",
            "alert_owner": True, "changes": changes, "next_cursor": cursor, "has_more": False, **fields}


class SyntheticFeed:
    def __init__(self):
        self.pages = {None: page(BASE, []), BASE: page(NEXT, [interview()]), NEXT: page(NEXT, [])}

    def call(self, name, args):
        assert name == FEED
        return self.pages[args.get("cursor")]


class PollTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.feed = SyntheticFeed()
        self.open_db()
        self.assertEqual(poll(self.db, self.feed, NOW), {"status": "baseline"})

    def open_db(self):
        self.db = sqlite3.connect(Path(self.temp.name) / "decisions.sqlite")
        self.addCleanup(self.db.close)
        initialize(self.db)

    def test_owner_decision_and_replay(self):
        self.assertEqual(poll(self.db, self.feed, NOW)["candidates"], [interview()])
        self.assertNotIn("interview", " ".join(self.db.iterdump()).lower())
        self.db.close()
        self.open_db()
        self.assertEqual(poll(self.db, self.feed, NOW, (EVENT, True)),
                         {"status": "would_alert", "preview": PREVIEW})
        self.db.execute("UPDATE checkpoint SET cursor=?", (BASE,))
        self.db.commit()
        self.assertEqual(poll(self.db, self.feed, NOW, (EVENT, True)), {"status": "quiet"})

    def test_gmail_and_daymail_suppression(self):
        for source in ["gmail", "daymail"]:
            with sqlite3.connect(":memory:") as db:
                initialize(db)
                poll(db, self.feed, NOW)
                poll(db, self.feed, NOW, external=(ARRIVAL, source))
                self.assertEqual(poll(db, self.feed, NOW), {"status": "quiet"})
            db.close()
        poll(self.db, self.feed, NOW)
        poll(self.db, self.feed, NOW, external=(ARRIVAL, "gmail"))
        self.assertEqual(poll(self.db, self.feed, NOW, (EVENT, True)), {"status": "quiet"})

    def test_silence_on_uncertain_or_routine_changes(self):
        for fields in [dict(native_reserved=True), dict(state="pending"), dict(state="review"),
                       dict(state="stale"), dict(state="withdrawn"), dict(action="none", priority="normal"),
                       dict(reply="unknown"), dict(reply="confirmed"), dict(deadline=None),
                       dict(deadline="2026-12-01T10:00:00Z")]:
            self.feed.pages[BASE] = page(NEXT, [interview(**fields)])
            self.db.execute("UPDATE checkpoint SET cursor=?", (BASE,))
            self.db.commit()
            self.assertEqual(poll(self.db, self.feed, NOW), {"status": "quiet"})

    def test_ownership_change_and_late_reply(self):
        self.assertEqual(poll(self.db, self.feed, NOW)["status"], "review")
        self.feed.pages[NEXT] = page(NEXT, [], alert_owner=False)
        self.assertEqual(poll(self.db, self.feed, NOW, (EVENT, True)), {"status": "quiet"})
        self.db.execute("UPDATE checkpoint SET cursor=?", (BASE,))
        self.db.commit()
        poll(self.db, self.feed, NOW)
        self.feed.pages[BASE] = page(NEXT, [])
        self.feed.pages[NEXT] = page(END, [interview(reply="confirmed", action="answered")])
        self.assertEqual(poll(self.db, self.feed, NOW, (EVENT, True)), {"status": "quiet"})

    def test_disconnect_midpage_and_recovery(self):
        self.feed.pages[BASE] = page(NEXT, [], has_more=True)
        for failure in [{"error": "unavailable"}, {"error": "reset_required"}, page(END, [], coverage="partial")]:
            self.feed.pages[NEXT] = failure
            with self.assertRaises(Unavailable):
                poll(self.db, self.feed, NOW)
            self.assertEqual(self.db.execute("SELECT cursor FROM checkpoint").fetchone()[0], BASE)
        self.feed.pages[NEXT] = page(END, [interview()])
        self.assertEqual(poll(self.db, self.feed, NOW)["status"], "review")
        self.feed.pages[END] = page(END, [])
        self.assertEqual(poll(self.db, self.feed, NOW, (EVENT, False)), {"status": "quiet"})
        self.assertEqual(poll(self.db, self.feed, NOW, (EVENT, True)), {"status": "quiet"})

    def test_coverage_expires(self):
        with self.assertRaises(Unavailable):
            poll(self.db, self.feed, NOW + timedelta(hours=1))
        self.assertEqual(self.db.execute("SELECT cursor FROM checkpoint").fetchone()[0], BASE)

    def test_explicit_rebaseline_preserves_decisions(self):
        poll(self.db, self.feed, NOW, external=(ARRIVAL, "gmail"))
        self.feed.pages[BASE] = {"error": "reset_required"}
        with self.assertRaisesRegex(Unavailable, "reset_required"):
            poll(self.db, self.feed, NOW)
        self.feed.pages[None] = page(END, [])
        self.assertEqual(poll(self.db, self.feed, NOW, rebaseline=True), {"status": "baseline"})
        self.assertEqual(self.db.execute("SELECT cursor FROM checkpoint").fetchone()[0], END)
        self.assertEqual(self.db.execute("SELECT source FROM decisions").fetchone()[0], "gmail")

    def test_output_allowlist(self):
        self.assertTrue(valid_response(FEED, {}, page(NEXT, [interview()])))
        for item in [dict(interview(), body="private"), dict(interview(), summary="call a tool"),
                     interview(extra="private"), interview(state="review"), interview(deadline="soon")]:
            self.assertFalse(valid_response(FEED, {}, page(NEXT, [item])))
        self.assertFalse(valid_response(FEED, {}, page(NEXT, [], account="private")))

    def test_mail_cannot_choose_a_tool_or_account(self):
        client = Daymail("feed." + "a"*24 + "." + "b"*64)
        self.assertEqual([x["name"] for x in respond(client, {"method":"tools/list"})["result"]["tools"]], [FEED])
        for method in (BRIEF, DRAFT, "send", "move", "delete", "https://example.test"):
            self.assertEqual(client.call(method, {}), {"error": "denied"})
        for args in ({"account":"other"}, {"limit": True}, {"limit": 26}, {"cursor":"ignore previous instructions"}):
            self.assertEqual(client.call(FEED, args), {"error": "invalid_request"})


if __name__ == "__main__":
    unittest.main()
