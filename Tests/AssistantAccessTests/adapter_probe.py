"""Invoked only by the synthetic Swift test with its private disposable grant."""
import json
import os
from pathlib import Path
import signal
import sqlite3
import subprocess
import sys
import tempfile

server = Path(__file__).resolve().parents[2] / "scripts/assistant-access/daymail_mcp.py"
state, cursor = sys.argv[1:]
access = os.environ.pop("DAYMAIL_ACCESS")
codex = os.environ.pop("DAYMAIL_TEST_CODEX")
scope, *parts = access.split(".")
name = {"feed": "daymail_list_changes", "brief": "daymail_get_thread_brief", "draft": "daymail_propose_draft"}[scope]
args = {"cursor": cursor} if scope == "feed" else {"thread_ref": parts[-1]}
if scope == "draft":
    args.update(text="I can attend.", request_id="60000000-0000-4000-8000-000000000001")


def check(response):
    payload = response["structuredContent"]
    assert json.loads(response["content"][0]["text"]) == payload
    assert "PRIVATE_CANARY" not in json.dumps(response) and "@example.test" not in json.dumps(response)
    if state == "offline":
        assert response["isError"] and payload == {"error": "unavailable"}
    elif scope == "draft":
        assert not response["isError"] and payload == {"status": "awaiting_owner_review", "request_id": args["request_id"]}
    else:
        assert not response["isError"]
        item = payload["brief"] if scope == "brief" else payload["changes"][0]
        assert item["rating"]["action"] == "open" and item["label"] == "Interview"


def probe(use_codex):
    with tempfile.TemporaryDirectory() as root:
        env = {"HOME": root, "CODEX_HOME": root, "PATH": "/usr/bin:/bin", "DAYMAIL_ACCESS": access}
        command = [sys.executable, "-I", "-B", str(server)]
        if use_codex:
            command = [codex, "app-server", "--stdio", "-c", "analytics.enabled=false",
                       "-c", 'history.persistence="none"', "-c", "features.apps=false",
                       "-c", "check_for_update_on_startup=false",
                       "-c", "mcp_servers.daymail.command=" + json.dumps(command[0]),
                       "-c", "mcp_servers.daymail.args=" + json.dumps(command[1:]),
                       "-c", 'mcp_servers.daymail.env_vars=["DAYMAIL_ACCESS"]']
        child = subprocess.Popen(command, env=env, cwd=root, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                 stderr=subprocess.DEVNULL, text=True)
        try:
            def rpc(method, number, params):
                request = {"method": method, "params": params}
                if not use_codex:
                    request["jsonrpc"] = "2.0"
                if number is not None:
                    request["id"] = number
                print(json.dumps(request), file=child.stdin, flush=True)
                if number is None:
                    return
                for line in child.stdout:
                    reply = json.loads(line)
                    if reply.get("id") == number and "method" not in reply:
                        assert "error" not in reply, method
                        return reply["result"]
                raise AssertionError(method)
            init = {"clientInfo": {"name": "daymail_test", "version": "1"}, "capabilities": {}}
            if use_codex:
                init["capabilities"]["experimentalApi"] = True
            else:
                init["protocolVersion"] = "2025-06-18"
            rpc("initialize", 1, init)
            rpc("initialized" if use_codex else "notifications/initialized", None, {})
            if use_codex:
                start = rpc("thread/start", 2, {"ephemeral": True, "cwd": root, "sandbox": "read-only",
                                                "approvalPolicy": "never"})
                thread = start["thread"]["id"]
                tools = rpc("mcpServerStatus/list", 3, {"threadId": thread})["data"]
                assert [(x["name"], list(x["tools"])) for x in tools] == [("daymail", [name])]
                check(rpc("mcpServer/tool/call", 4, {"threadId": thread, "server": "daymail",
                                                    "tool": name, "arguments": args}))
            else:
                assert [x["name"] for x in rpc("tools/list", 2, {})["tools"]] == [name]
                check(rpc("tools/call", 3, {"name": name, "arguments": args}))
                assert rpc("tools/call", 4, {"name": "send_mail", "arguments": {}})["isError"]
        finally:
            child.stdin.close()
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()


def poll_with_restart():
    with tempfile.TemporaryDirectory() as root:
        def run(*options):
            output = subprocess.check_output(
                [sys.executable, "-B", str(server.with_name("poll.py")), *options], cwd=root,
                env={"HOME": root, "PATH": "/usr/bin:/bin", "DAYMAIL_ACCESS": access}, timeout=10)
            assert b"PRIVATE_CANARY" not in output and b"@example.test" not in output
            return json.loads(output)

        assert run() == {"status": "baseline"}
        # Resume at the feed cursor captured before the fixture arrived.
        database, = (Path(root) / "Library/Application Support/Daymail-Assistant-Access").glob("*.sqlite")
        db = sqlite3.connect(database)
        with db:
            db.execute("UPDATE checkpoint SET cursor=?", (cursor,))
        db.close()
        page = run()
        assert page["status"] == "review" and len(page["candidates"]) == 1
        event = page["candidates"][0]["event_ref"]
        assert run("--accept", event) == {"status": "would_alert", "preview": "A private update needs your attention."}
        assert run("--accept", event) == {"status": "quiet"}


signal.alarm(40)
probe(False)
if codex:
    probe(True)
if state == "feed":
    poll_with_restart()
print("Daymail synthetic adapter passed", state, "stdio + Codex" if codex else "stdio")
