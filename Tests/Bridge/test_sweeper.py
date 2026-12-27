"""Local integration fixtures only. No client installation or live app configuration."""
import concurrent.futures
import ctypes
import importlib.util
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[2] / "Bridge" / "sweeper.py"
spec = importlib.util.spec_from_file_location("registry", SCRIPT)
bridge = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bridge)


def request(i, method, **params):
    return {"jsonrpc": "2.0", "id": i, "method": method, "params": params}


class RegistryTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name).resolve()
        self.home = self.base / "登记"
        self.home.mkdir(mode=0o700)
        self.a, self.b = self.base / "甲", self.base / "乙"
        self.a.mkdir()
        self.b.mkdir()
        self.authorize(self.a, self.b)
        env = patch.dict(os.environ, {"SWEEPER_HOME": str(self.home)})
        env.start()
        self.addCleanup(env.stop)
        self.first = self.put(self.a / "output" / "围院" / "门厅.dwg")
        self.second = self.put(self.b / "tmp" / "围院" / "初稿.dwg")

    def authorize(self, *roots):
        (self.home / "roots.json").write_text(json.dumps(list(map(str, roots))))

    @staticmethod
    def put(path):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b"not to be read")
        return path

    def rpc(self, client, *frames):
        payload = "".join((r if isinstance(r, str) else json.dumps(r)) + "\n" for r in frames)
        result = subprocess.run([sys.executable, "-B", str(SCRIPT), "--client", client],
                                text=True, input=payload, capture_output=True, timeout=20, check=True)
        self.assertEqual(result.stderr, "")
        return [json.loads(x) for x in result.stdout.splitlines()]

    def cli_snapshot(self):
        result = subprocess.run([sys.executable, "-B", str(SCRIPT), "--snapshot"],
                                text=True, capture_output=True, timeout=10, check=True)
        self.assertEqual(len(result.stdout.splitlines()), 1)
        self.assertEqual(result.stderr, "")
        return json.loads(result.stdout)

    def test_protocol_and_actual_connection_times(self):
        self.assertEqual(self.cli_snapshot(), {"connections": {}, "artifacts": [], "total": 0})
        self.assertFalse((self.home / "登记.sqlite3").exists())
        start = time.time()
        for n, version in enumerate(bridge.VERSIONS):
            answers = self.rpc(bridge.CLIENTS[n % 3], request(1, "initialize", protocolVersion=version),
                               {"jsonrpc": "2.0", "method": "notifications/initialized"},
                               request(2, "ping"), request(3, "tools/list"),
                               request(4, "tools/call", name="register_artifacts",
                                       arguments={"items": [{"path": str(self.first), "role": "final"}]}),
                               request(5, "tools/call", name="list_artifacts", arguments={}),
                               request(6, "tools/call", name="delete_file", arguments={}),
                               request(7, "execute"), "{", request(8, "ping"))
            self.assertEqual([a["id"] for a in answers], [1, 2, 3, 4, 5, 6, 7, None, 8])
            self.assertEqual(answers[0]["result"]["protocolVersion"], version)
            self.assertEqual(answers[1]["result"], {})
            self.assertEqual({t["name"] for t in answers[2]["result"]["tools"]},
                             {"register_project", "register_artifacts", "list_projects", "list_artifacts",
                              "link_order", "get_status", "review_order", "refresh_cleanup_index",
                              "list_cleanup_projects", "list_project_files", "list_recovery_batches",
                              "prepare_cleanup", "confirm_cleanup", "cancel_cleanup", "cleanup_status"})
            self.assertFalse(answers[3]["result"]["isError"])
            value = json.loads(answers[4]["result"]["content"][0]["text"])
            self.assertEqual(value["artifacts"][0]["project"], "围院")
            self.assertEqual("structuredContent" in answers[4]["result"], n >= 2)
            self.assertEqual([a["error"]["code"] for a in answers[5:8]], [-32602, -32601, -32700])
        snap = self.cli_snapshot()
        self.assertEqual(set(snap["connections"]), set(bridge.CLIENTS))
        self.assertTrue(all(start <= stamp <= time.time() for stamp in snap["connections"].values()))
        self.assertEqual(snap["total"], 1)
        self.assertTrue(self.first.exists())

    def test_metadata_only_priority_and_source_isolation(self):
        secret = "PRIVATE SESSION INPUT"
        for role, client, source in (("original", "claude", "mcp"), ("unknown", "claude", "hook"),
                                     ("process", "codex", "mcp"), ("process", "claude", "hook")):
            info = bridge.register(client, "", "", [{"path": str(self.first), "role": role}], secret, source)
            self.assertEqual(info["registered"], 1)
        shown = self.cli_snapshot()
        self.assertEqual(shown["artifacts"][0]["role"], "original")
        self.assertEqual(shown["artifacts"][0]["source"], "mcp")
        self.assertEqual(bridge.call_tool("codex", "list_artifacts", {})["artifacts"][0]["role"], "process")
        self.assertEqual(bridge.call_tool("antigravity", "list_artifacts", {})["artifacts"], [])
        for db in self.home.glob("登记.sqlite3*"):
            body = db.read_bytes()
            self.assertNotIn(secret.encode(), body)
            self.assertNotIn(b"not to be read", body)
        self.authorize(self.b)
        self.assertEqual(self.cli_snapshot()["total"], 0)
        self.assertEqual(bridge.call_tool("claude", "list_projects", {})["projects"], [])
        self.authorize(self.a)
        self.first.unlink()
        self.assertEqual(self.cli_snapshot()["total"], 0)

    def test_path_boundary_and_aliases(self):
        valid = self.put(self.a / "output" / ".atelier_work" / "南楼" / "节点.pdf")
        bad = [self.put(self.base / "外部.dwg"), self.put(self.a / ".git" / "config"),
               self.put(self.a / ".扫地机器人成果回收站" / "x.item"),
               self.put(self.a / ".扫地机器人回收站" / "x.item"), self.put(self.a / ".ssh" / "证书"),
               self.put(self.a / "工具.app" / "Contents" / "x"), self.put(self.a / "安装器.pkg"),
               self.put(self.a / "仓库" / "图纸.dwg"), self.put(self.a / "硬链.dwg"),
               self.a / "不存在.dwg", self.a / "output"]
        self.put(self.a / "仓库" / ".git" / "config")
        os.link(bad[8], self.a / "第二硬链")
        (self.a / "替身").symlink_to(self.first)
        (self.a / "软目录").symlink_to(self.first.parent)
        bad.extend([self.a / "替身", self.a / "软目录" / self.first.name, str(self.a) + "/../外部.dwg"])
        if sys.platform == "darwin":
            alias = self.put(self.a / "Finder替身")
            data = bytearray(32)
            data[8] = 128
            libc = ctypes.CDLL(None, use_errno=True)
            self.assertEqual(libc.setxattr(os.fsencode(alias), b"com.apple.FinderInfo", bytes(data), 32, 0, 0), 0)
            bad.append(alias)
        result = bridge.register("codex", "", "", [{"path": str(p)} for p in bad + [valid]])
        self.assertEqual(result["registered"], 1, result)
        self.assertEqual(result["rejected"], len(bad))
        self.assertEqual(self.cli_snapshot()["artifacts"][0]["project"], "南楼")
        self.assertEqual(bridge.register("codex", str(self.b), "", [{"path": str(valid)}])["registered"], 0)

    def test_link_order_and_status_allowlist(self):
        projects = [{"root": str(root), "project": "围院"} for root in (self.a, self.b)]
        for project in projects:
            bridge.call_tool("codex", "register_project", project)
        bridge.call_tool("codex", "register_artifacts", {"items": [
            {"path": str(self.first), "role": "dependency"},
            {"path": str(self.second), "role": "process"}]})
        args = {"members": projects, "order": "同一单"}
        self.assertEqual(bridge.call_tool("codex", "link_order", args)["linked"], 2)
        with self.assertRaises(bridge.Invalid):
            bridge.call_tool("claude", "link_order", args)
        other = {"order": "不同单", "members": [projects[0], {"root": str(self.b), "project": "不存在"}]}
        with self.assertRaises(bridge.Invalid):
            bridge.call_tool("codex", "link_order", other)
        review = bridge.call_tool("codex", "review_order", {"order": "同一单"})
        self.assertTrue(review["needs_user_confirmation"])
        self.assertEqual(len(review["artifacts"]), 2)
        self.assertEqual(bridge.call_tool("codex", "list_artifacts", {"limit": 1})["next_offset"], 1)
        self.assertEqual(bridge.call_tool("claude", "review_order", {"order": "同一单"})["artifacts"], [])
        (self.home / "status.json").write_text(json.dumps({"cache_bytes": 56, "disk_free_bytes": 8304,
                                                           "unrelated": str(self.first), "ps_scratch_bytes": "unknown"}))
        self.assertEqual(bridge.call_tool("claude", "get_status", {}), {"cache_bytes": 56, "disk_free_bytes": 8304})

    def test_limits_and_tool_scoping(self):
        message = request(1, "initialize", protocolVersion="future")
        frames = self.rpc("claude", message, "x" * (bridge.MAX_LINE + 3),
                          request(2, "tools/call", name="list_artifacts", arguments={"client": "codex"}),
                          request(3, "tools/call", name="register_artifacts", arguments={"items": []}),
                          request(4, "ping"))
        self.assertEqual(frames[0]["result"]["protocolVersion"], bridge.VERSIONS[-1])
        self.assertEqual(frames[1]["error"]["code"], -32600)
        self.assertTrue(all(x["result"]["isError"] for x in frames[2:4]))
        self.assertEqual(frames[-1]["result"], {})

    def test_concurrent_wal_and_read_only_snapshot(self):
        files = [self.put(self.a / "产物" / ("文件%d.pdf" % i)) for i in range(48)]
        def writer(i):
            return bridge.register(bridge.CLIENTS[i % 3], "", "",
                                   [{"path": str(files[i]), "role": "process"}])["registered"]
        with concurrent.futures.ThreadPoolExecutor(max_workers=12) as pool:
            self.assertEqual(sum(pool.map(writer, range(len(files)))), len(files))
        db = self.home / "登记.sqlite3"
        self.assertEqual(db.stat().st_mode & 0o077, 0)
        conn = sqlite3.connect(str(db))
        try:
            self.assertEqual(conn.execute("PRAGMA journal_mode").fetchone()[0], "wal")
            self.assertEqual(conn.execute("PRAGMA integrity_check").fetchone()[0], "ok")
            before = conn.execute("PRAGMA data_version").fetchone()[0]
            self.assertEqual(self.cli_snapshot()["total"], len(files))
            self.assertEqual(conn.execute("PRAGMA data_version").fetchone()[0], before)
        finally:
            conn.close()


if __name__ == "__main__":
    unittest.main()
