"""Exercise the real stdio bridge against a disposable, metadata-only Unix peer."""
import io
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import uuid
from unittest.mock import patch

if __package__:
    from .test_sweeper import SCRIPT, bridge, request
else:
    from test_sweeper import SCRIPT, bridge, request


P = "p" + "1" * 64
Q = "p" + "2" * 64
F = "f" + "3" * 64
B = "b" + "4" * 64
PROOF = "abc12345" * 8
SUMMARY = "将两个已结单项目移至废纸篓\n甲／方案（含原件）\n乙／测试\n" + "完整范围" * 900 + "\n核对最后一行"
PREPARE = {"action": "trash", "project_ids": [P, Q]}
ACCEPT = {"action": "accept", "content": {"approved": True}}


def frame(msg):
    return (json.dumps(msg, ensure_ascii=False) + "\n").encode()


class NativeFixture:
    def __init__(self, home):
        self.path = home / "chat.sock"
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.bind(str(self.path))
        self.path.chmod(0o600)
        self.sock.listen()
        self.sock.settimeout(.1)
        self.running = True
        self.calls = []
        self.error = None
        self.overrides = []
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()

    def run(self):
        try:
            while self.running:
                try:
                    conn, _ = self.sock.accept()
                except socket.timeout:
                    continue
                with conn, conn.makefile("rb") as f:
                    conn.settimeout(2)
                    req = json.loads(f.readline(65537))
                    self.calls.append(req)
                    response = self.overrides.pop(0) if self.overrides else self.respond(req)
                    data = response if isinstance(response, bytes) else frame(response)
                    conn.sendall(data)
        except Exception as exc:
            self.error = exc

    @staticmethod
    def respond(req):
        if req["command"] == "prepare_cleanup":
            result = dict(ok=True, plan_id=str(uuid.uuid4()), expires_at=int(time.time()) + 300,
                          proof=PROOF, summary=SUMMARY)
            if req["mode"] == "prompt":
                result["confirmation_text"] = "确认执行 本次模拟任务"
            return result
        return {"ok": True, "command": req["command"]}

    def close(self):
        self.running = False
        self.thread.join(timeout=3)
        self.sock.close()
        if self.error:
            raise self.error


class Host:
    def __init__(self, case, client, version, caps):
        self.case = case
        self.proc = subprocess.Popen([sys.executable, "-E", "-s", "-S", "-B", str(SCRIPT), "--client", client],
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                     bufsize=0)
        case.addCleanup(self.close)
        self.pending = bytearray()
        self.send(request(1, "initialize", protocolVersion=version, capabilities=caps))
        case.assertEqual(self.read()["result"]["protocolVersion"], version)
        self.send({"jsonrpc": "2.0", "method": "notifications/initialized"})

    def send(self, msg):
        self.proc.stdin.write(frame(msg) if not isinstance(msg, bytes) else msg)

    def read(self):
        while b"\n" not in self.pending:
            self.case.assertTrue(select.select([self.proc.stdout], [], [], 4)[0], "MCP response timed out")
            data = self.proc.stdout.read(65536)
            self.case.assertTrue(data, "MCP process exited")
            self.pending.extend(data)
        raw, _, self.pending = self.pending.partition(b"\n")
        self.case.assertNotIn(PROOF.encode(), raw)
        return json.loads(raw)

    def call(self, name, args, error=False):
        self.send(request(2, "tools/call", name=name, arguments=args))
        return self.result(error)

    def result(self, error=False):
        reply = self.read()
        self.case.assertEqual(reply["id"], 2)
        result = reply["result"]
        self.case.assertEqual(result["isError"], error, str(result)[:100])
        parsed = json.loads(result["content"][0]["text"])
        self.case.assertEqual(result.get("structuredContent", parsed), parsed)
        return parsed

    def ask(self, plan):
        self.send(request(2, "tools/call", name="confirm_cleanup", arguments=plan))
        msg = self.read()
        self.case.assertEqual(msg["method"], "elicitation/create")
        self.case.assertEqual(msg["params"]["message"], SUMMARY)
        schema = msg["params"]["requestedSchema"]
        self.case.assertEqual(schema["required"], ["approved"])
        self.case.assertIs(schema["properties"]["approved"]["default"], False)
        return msg["id"]

    def close(self):
        self.proc.stdin.close()
        try:
            self.proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            raise
        finally:
            self.proc.stdout.close()
            errors = self.proc.stderr.read()
            self.proc.stderr.close()
        self.case.assertEqual((self.proc.returncode, errors), (0, b""))


class ChatTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        home = Path(tmp.name).resolve()
        env = patch.dict(os.environ, SWEEPER_HOME=str(home))
        env.start()
        self.addCleanup(env.stop)
        self.app = NativeFixture(home)
        self.addCleanup(self.app.close)

    def test_form_commit_once_all_clients(self):
        sessions = set()
        for client, version, caps in (("codex", "2025-06-18", {}), ("claude", "2025-11-25", {"form": {}}),
                                      ("antigravity", "2025-11-25", {})):
            host = Host(self, client, version, {"elicitation": caps})
            host.send(request(5, "tools/list"))
            tools = {t["name"]: t for t in host.read()["result"]["tools"]}
            self.assertTrue(tools["confirm_cleanup"]["annotations"]["destructiveHint"])
            self.assertNotIn("commit_cleanup", tools)
            self.assertEqual(list(tools["confirm_cleanup"]["inputSchema"]["properties"]), ["plan_id"])
            ready = host.call("prepare_cleanup", PREPARE)
            self.assertIn("confirm_cleanup", ready["next_step"])
            start = self.app.calls[-1]
            self.assertEqual((start["client"], start["args"], start["mode"]), (client, PREPARE, "form"))
            self.assertRegex(start["session"], "^[0-9a-f]{32}$")
            self.assertNotIn(start["session"], json.dumps(ready))
            sessions.add(start["session"])
            plan = {"plan_id": ready["plan_id"]}
            rid = host.ask(plan)
            self.assertEqual(self.app.calls[-1]["command"], "prepare_cleanup")
            host.send(frame(request(8, "ping")) + frame(request(9, "tools/call", name="confirm_cleanup",
                                                                arguments=plan)) +
                      frame({"jsonrpc": "2.0", "id": rid, "result": ACCEPT}))
            self.assertEqual(host.read()["result"], {})
            self.assertEqual(host.read()["error"]["code"], -32000)
            self.assertEqual(host.result()["command"], "commit_cleanup")
            self.assertEqual(self.app.calls[-1], dict(client=client, session=start["session"],
                                                     command="commit_cleanup", args=plan, proof=PROOF))
            host.send({"jsonrpc": "2.0", "id": rid, "result": ACCEPT})
            host.call("confirm_cleanup", plan, error=True)
            host.call("cleanup_status", plan)
        self.assertEqual(len(sessions), 3)
        self.assertEqual([r["command"] for r in self.app.calls],
                         ["prepare_cleanup", "commit_cleanup", "cleanup_status"] * 3)

    def test_form_invalid_declined_and_cancelled(self):
        host = Host(self, "claude", "2025-11-25", {"elicitation": {"form": {}}})
        cases = [{"result": {"action": action, "content": {"approved": True}}} for action in ("decline", "cancel")]
        cases += [{"result": {"action": "accept", "content": {"approved": v}}}
                  for v in (False, "true", 1, 1.0, None, ["true"])]
        cases += [{"result": {"action": "accept"}}, {"error": {"code": -32601}},
                  {"id": "unrelated", "result": ACCEPT}, {"result": ACCEPT, "error": {}},
                  {"result": {"action": "accept", "content": {"approved": True, "unexpected": True}}}]
        for obj in cases:
            plan = {"plan_id": host.call("prepare_cleanup", PREPARE)["plan_id"]}
            rid = host.ask(plan)
            host.send({"jsonrpc": "2.0", "id": rid, **obj})
            host.result(error=True)
            self.assertEqual(self.app.calls[-1]["command"], "cancel_cleanup")
            host.call("confirm_cleanup", plan, error=True)
        plan = {"plan_id": host.call("prepare_cleanup", PREPARE)["plan_id"]}
        rid = host.ask(plan)
        host.send(frame({"jsonrpc": "2.0", "id": rid, "result": ACCEPT}).replace(
            b'"approved": true', b'"approved": false,"approved": true'))
        host.result(error=True)
        plan = {"plan_id": host.call("prepare_cleanup", PREPARE)["plan_id"]}
        rid = host.ask(plan)
        host.send({"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 2}})
        self.assertEqual(host.read(), {"jsonrpc": "2.0", "method": "notifications/cancelled",
                                       "params": {"requestId": rid}})
        host.send({"jsonrpc": "2.0", "id": rid, "result": ACCEPT})
        host.call("confirm_cleanup", plan, error=True)
        self.assertNotIn("commit_cleanup", [r["command"] for r in self.app.calls])

    def test_session_isolation_and_arguments(self):
        host = Host(self, "codex", "2025-11-25", {"elicitation": {}})
        other = Host(self, "codex", "2025-11-25", {"elicitation": {}})
        plan = {"plan_id": host.call("prepare_cleanup", PREPARE)["plan_id"]}
        for name in ("confirm_cleanup", "cancel_cleanup"):
            other.call(name, plan, error=True)
        for key in ("approved", "confirmation_text", "summary", "proof", "session", "client", "prompt", "action"):
            host.call("confirm_cleanup", {**plan, key: True}, error=True)
        host.send(request(4, "tools/call", name="commit_cleanup", arguments=plan))
        self.assertEqual(host.read()["error"]["code"], -32602)
        host.send(request(5, "initialize", protocolVersion="2024-11-05"))
        self.assertEqual(host.read()["error"]["code"], -32602)
        for args in ({"action": "trash"}, {"action": "isolate", "all_closed": False},
                     {"action": "trash", "project_ids": [P], "all_closed": True},
                     {"action": "trash", "all_closed": 1}, {"action": "trash", "all_closed": "true"},
                     {"action": "trash", "project_ids": [P, P]}, {"action": "restore", "batch_ids": [P]},
                     {"action": "retain", "all_closed": True, "keep_ids": [F]},
                     {"action": "retain", "project_ids": [P]}, {"action": "cache"},
                     {"action": "cache", "product": "shell"}, {**PREPARE, "path": "/example"}):
            host.call("prepare_cleanup", args, error=True)
        self.assertEqual(len(self.app.calls), 1)
        host.call("cancel_cleanup", plan)
        host.call("confirm_cleanup", plan, error=True)
        self.assertEqual(len(self.app.calls), 2)

    def test_prompt_downgrade_requires_app_proof_of_input(self):
        for version, caps in (("2024-11-05", {"elicitation": {}}), ("2025-03-26", {"elicitation": {"form": {}}}),
                              ("2025-06-18", {}), ("2025-11-25", {"elicitation": {"url": {}}}),
                              ("2025-11-25", {"elicitation": {"form": True}})):
            host = Host(self, "antigravity", version, caps)
            ready = host.call("prepare_cleanup", PREPARE)
            self.assertEqual(self.app.calls[-1]["mode"], "prompt")
            self.assertIn("confirmation_text", ready)
            plan = {"plan_id": ready["plan_id"]}
            self.app.overrides.append(dict(ok=False, code="awaiting_prompt", error="等待本人确认"))
            self.assertEqual(host.call("confirm_cleanup", plan, error=True)["code"], "awaiting_prompt")
            self.assertEqual(self.app.calls[-1]["args"], plan)
            host.call("confirm_cleanup", {**plan, "prompt": ready["confirmation_text"]}, error=True)
            self.assertEqual(host.call("confirm_cleanup", plan)["command"], "commit_cleanup")
            host.call("confirm_cleanup", plan, error=True)
            plan = {"plan_id": host.call("prepare_cleanup", PREPARE)["plan_id"]}
            self.app.overrides.append(dict(ok=False, code="expired", error="已过期"))
            host.call("confirm_cleanup", plan, error=True)
            before = len(self.app.calls)
            host.call("confirm_cleanup", plan, error=True)
            self.assertEqual(len(self.app.calls), before)

    def test_readonly_and_scopes(self):
        host = Host(self, "claude", "2025-11-25", {"elicitation": {}})
        for name, args in (("refresh_cleanup_index", {}),
                           ("list_cleanup_projects", dict(query="甲", phase="closed", min_bytes=0, limit=100)),
                           ("list_recovery_batches", dict(offset=20)), ("list_project_files", dict(project_id=P))):
            host.call(name, args)
            self.assertEqual((self.app.calls[-1]["command"], self.app.calls[-1]["args"]), (name, args))
        for args in (dict(action="isolate", all_closed=True), dict(action="retain", project_ids=[P], keep_ids=[F]),
                     dict(action="restore", batch_ids=[B]), dict(action="cache", product="photoshop"),
                     dict(action="cache", product="project")):
            plan = host.call("prepare_cleanup", args)
            self.assertEqual(self.app.calls[-1]["args"], args)
            host.call("cancel_cleanup", {"plan_id": plan["plan_id"]})

    def test_malformed_peer_and_permissions(self):
        host = Host(self, "codex", "2025-11-25", {"elicitation": {}})
        valid = self.app.respond({"command": "prepare_cleanup", "mode": "form"})
        for override in (dict(valid, proof=None), dict(valid, summary=PROOF), dict(valid, expires_at=1),
                         dict(valid, ok=1), dict(valid, plan_id=None), b'{"ok":true}', b'{"ok":true,"ok":true}\n'):
            self.app.overrides.append(override)
            host.call("prepare_cleanup", PREPARE, error=True)
        count = len(self.app.calls)
        self.app.path.chmod(0o666)
        host.call("prepare_cleanup", PREPARE, error=True)
        self.assertEqual(len(self.app.calls), count)
        self.app.path.chmod(0o600)
        self.app.path.parent.chmod(0o755)
        host.call("list_cleanup_projects", {}, error=True)
        self.assertEqual(len(self.app.calls), count)

    def test_lost_commit_response_is_not_retried(self):
        host = Host(self, "codex", "2025-11-25", {"elicitation": {}})
        plan = {"plan_id": host.call("prepare_cleanup", PREPARE)["plan_id"]}
        rid = host.ask(plan)
        self.app.overrides.append(b"")
        host.send({"jsonrpc": "2.0", "id": rid, "result": ACCEPT})
        self.assertIn("cleanup_status", host.result(error=True)["error"])
        host.call("confirm_cleanup", plan, error=True)
        host.call("cleanup_status", plan)
        self.assertEqual([r["command"] for r in self.app.calls],
                         ["prepare_cleanup", "commit_cleanup", "cleanup_status"])
        self.assertNotIn("proof", self.app.calls[-1])
        self.assertEqual(self.app.calls[-1]["session"], self.app.calls[0]["session"])
        self.assertEqual(self.app.calls[-1]["args"], plan)

    def test_new_plan_supersedes_old_review(self):
        host = Host(self, "codex", "2025-11-25", {"elicitation": {}})
        old = host.call("prepare_cleanup", PREPARE)["plan_id"]
        new = host.call("prepare_cleanup", {"action": "isolate", "project_ids": [P]})["plan_id"]
        host.call("confirm_cleanup", {"plan_id": old}, error=True)
        host.call("cancel_cleanup", {"plan_id": new})
        self.assertEqual([r["command"] for r in self.app.calls],
                         ["prepare_cleanup", "prepare_cleanup", "cancel_cleanup"])

    def test_missing_prompt_and_nested_proof_are_rejected(self):
        host = Host(self, "antigravity", "2025-11-25", {})
        self.app.overrides.append(self.app.respond({"command": "prepare_cleanup", "mode": "form"}))
        host.call("prepare_cleanup", PREPARE, error=True)
        self.app.overrides.append({"ok": True, "nested": {"proof": PROOF}})
        host.call("list_cleanup_projects", {}, error=True)
        self.assertNotIn("commit_cleanup", [r["command"] for r in self.app.calls])

    def test_partial_line_form_timeout_and_disconnect(self):
        for eof in (False, True):
            reader, writer = os.pipe()
            self.addCleanup(os.close, reader)
            if eof:
                os.close(writer)
            else:
                self.addCleanup(os.close, writer)
                os.write(writer, b'{"jsonrpc":')
            stream = io.BytesIO()
            server = bridge.Server("codex", bridge._Stdio(reader, stream))
            server.request(request(1, "initialize", protocolVersion="2025-11-25", capabilities={"elicitation": {}}))
            ready = server.request(request(2, "tools/call", name="prepare_cleanup", arguments=PREPARE))
            with patch.object(bridge, "FORM_TIMEOUT", .03):
                plan = {"plan_id": ready["result"]["structuredContent"]["plan_id"]}
                result = server.request(request(3, "tools/call", name="confirm_cleanup", arguments=plan))
            self.assertTrue(result["result"]["isError"])
            self.assertNotIn(PROOF.encode(), stream.getvalue())
            self.assertEqual(self.app.calls[-1]["command"], "cancel_cleanup")
            self.assertFalse(server.plans)
            if not eof:
                self.assertIn("超时", result["result"]["structuredContent"]["error"])


if __name__ == "__main__":
    unittest.main()
