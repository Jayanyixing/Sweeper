import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest

sys.dont_write_bytecode = True
BRIDGE = Path(__file__).resolve().parents[2] / "Bridge"
sys.path.insert(0, str(BRIDGE))
import hooks


class HookTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.root = self.base / "设计 CAD"
        self.root.mkdir()
        self.home = self.base / "登记"
        self.home.mkdir(mode=0o700)
        (self.home / "roots.json").write_text(json.dumps([str(self.root)]))
        self.calls = []
        self.event = {"session_id": "demo-123", "tool_use_id": "tool-123", "cwd": str(self.root),
                      "tool_name": "Bash", "tool_input": {"command": "python3 draw.py"}}

    def put(self, name, data="initial"):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(data)
        return path

    def handle(self, when, data=None, client="codex"):
        def register(name, root, project, items, session, source):
            self.assertEqual(name, client)
            self.assertEqual(root, str(self.root))
            self.assertEqual(project, "")
            self.assertEqual(source, "hook")
            self.assertLessEqual(len(items), 500)
            self.assertTrue(all(i["role"] == "unknown" for i in items))
            self.calls.extend(i["path"] for i in items)
        hooks.handle(client, when, self.event if data is None else data, str(self.home), register)

    def test_shell_metadata(self):
        old = self.put("output/示例/之前.dwg")
        new = self.put("output/示例/更新.psd")
        secret = "DO_NOT_STORE_THIS_SECRET"
        self.event["tool_input"]["command"] = "python draw.py # " + secret
        self.event["lastUserInput"] = secret
        self.handle("before")
        for item in (self.home / "hookstate").glob("*"):
            content = item.read_text()
            self.assertNotIn(secret, content)
            self.assertNotIn("draw.py", content)
            self.assertNotIn("demo-123", content)
            self.assertNotIn(str(old), content)
        new.write_text("changed larger")
        mid = self.put("output/.atelier_work/示例/嵌套/图纸.pdf")
        tmp = self.put("tmp/示例/记录.txt")
        self.put(".git/keep")
        self.put("output/示例/.env")
        self.put("output/示例/key.pem")
        self.put("扫地机器人/Bridge/登记.sqlite3")
        self.handle("after")
        self.assertEqual(set(self.calls), {str(new), str(mid), str(tmp)})
        self.assertTrue(old.exists())
        self.assertFalse(list((self.home / "hookstate").glob("*.json")))

    def test_no_shell_execution(self):
        marker = self.base / "never"
        self.event["tool_input"]["command"] = "touch " + str(marker)
        self.handle("before")
        self.handle("after")
        self.assertFalse(marker.exists())
        self.assertEqual([], self.calls)

    def test_patch_edit_and_move(self):
        old = self.put("旧.pdf")
        stable = self.put("未变化.pdf")
        self.event.update(tool_name="apply_patch", tool_input={"command":
            "*** Begin Patch\n*** Update File: 旧.pdf\n*** Move to: 新.pdf\n"
            "*** Update File: 未变化.pdf\n*** Add File: 新增.txt\n*** End Patch"})
        self.handle("before")
        final = self.root / "新.pdf"
        old.rename(final)
        added = self.put("新增.txt")
        self.handle("after")
        self.assertEqual(set(self.calls), {str(final), str(added)})
        self.assertNotIn(str(stable), self.calls)

    def test_claude_and_antigravity(self):
        path = self.put("打样/表格.xlsx")
        self.handle(None, dict(self.event, hook_event_name="PostToolUse", tool_name="Write",
                               tool_input={"file_path": str(path)}), "claude")
        report = self.put("草图/版面.pdf")
        self.handle("after", dict(self.event, tool_response={"bashEditDiff": {"createdFiles": [str(report)]}}), "claude")
        data = {"hookEventName": "PreToolUse", "workspacePaths": [str(self.root)], "conversationId": "AAA",
                "toolCall": {"name": "write_file", "id": "123", "args": {"Path": "样板/效果.png"}}}
        self.handle(None, data, "antigravity")
        output = self.put("样板/效果.png")
        data["hookEventName"] = "PostToolUse"
        self.handle(None, data, "antigravity")
        self.assertEqual(self.calls, list(map(str, [path, report, output])))

    def test_late_post_and_stop(self):
        event = dict(self.event)
        event["tool_input"] = {"run_in_background": True, "command": "python3 draw.py"}
        self.handle("before", event, "claude")
        self.handle("after", event, "claude")
        late = self.put("tmp/项目/深层/延迟.blend")
        self.handle("stop", event, "claude")
        self.assertEqual(self.calls, [str(late)])

    def test_metadata_and_read_only(self):
        doc = self.put("客户资料/参考.pdf")
        self.handle("after", dict(self.event, tool_name="Read", tool_input={"file_path": str(doc)}))
        self.handle("after", dict(self.event, tool_name="Bash", tool_response={"stdout": str(doc)}))
        self.handle("after", dict(self.event, tool_name="mcp__cad__export",
                                  tool_response={"structuredContent": {"metadata": {"outputPath": str(doc)}}}))
        self.assertEqual(self.calls, [str(doc)])

    def test_unsafe_and_denied(self):
        (self.base / "outside.txt").write_text("outside")
        (self.root / "跳转").symlink_to(self.base, target_is_directory=True)
        self.put("没写入.txt")
        for name in ["../outside.txt", "跳转/outside.txt", ".git/config", "没写入.txt"]:
            data = dict(self.event, tool_name="Write", tool_input={"file_path": name})
            self.handle("before", data)
            self.handle("after", data)
        self.assertEqual(self.calls, [])

    def test_bounded_large_tree(self):
        for i in range(40):
            self.put("大型资料/旧文件" + str(i))
        self.event["tool_input"]["command"] = "python draw.py --output=output/图纸/z.pdf"
        self.put("output/图纸/已存在.pdf")
        limit = hooks.MAX_NODES
        try:
            hooks.MAX_NODES = 8
            self.handle("before")
            target = self.put("output/图纸/z.pdf")
            self.handle("after")
        finally:
            hooks.MAX_NODES = limit
        self.assertEqual(self.calls, [str(target)])

    def test_readonly_command_ignores_unrelated_change(self):
        self.event["tool_input"]["command"] = "ls -la output/图纸"
        self.handle("before")
        self.put("其他项目/来自其他程序.pdf")
        self.handle("after")
        self.assertFalse(self.calls)

    def test_literal_beyond_limit_and_failed_write(self):
        self.event["tool_input"]["command"] = "python3 convert.py 大型资料/目标.dwg"
        for i in range(16):
            self.put("大型资料/其他文件" + str(i))
        original = self.put("大型资料/目标.dwg")
        old_limit = hooks.MAX_NODES
        try:
            hooks.MAX_NODES = 1
            self.handle("before")
            original.write_text("changed content")
            self.handle("after")
        finally:
            hooks.MAX_NODES = old_limit
        self.assertEqual(self.calls, [str(original)])
        denied = dict(self.event, tool_name="Write", tool_input={"file_path": str(original)},
                      tool_response={"success": False})
        self.handle("after", denied, "claude")
        self.assertEqual(self.calls, [str(original)])

    def test_no_cwd_fallback(self):
        outside = dict(self.event)
        del outside["cwd"]
        before = os.getcwd()
        try:
            os.chdir(self.base)
            self.handle("before", outside)
            self.put("不应登记.pdf")
            self.handle("after", outside)
            self.assertFalse(self.calls)
        finally:
            os.chdir(before)

    def test_real_cli(self):
        def invoke(client, arg, data):
            result = subprocess.run([sys.executable, "-E", "-s", "-S", "-B", str(BRIDGE / "hooks.py"),
                                     "--client", client, "--event", arg], cwd=self.root,
                                    env=dict(os.environ, SWEEPER_HOME=str(self.home)), input=json.dumps(data),
                                    capture_output=True, text=True, timeout=4)
            self.assertEqual((0, "", ""), (result.returncode, result.stdout, result.stderr))
        for client in ("codex", "claude", "antigravity"):
            payload = self.event if client != "antigravity" else {
                "conversationId": "s", "toolCall": {"id": "q", "name": "run_command",
                "args": {"CommandLine": "python script.py", "WaitMsBeforeAsync": 100}}}
            invoke(client, "before", payload)
            self.put("output/桥/" + client + ".dwg")
            invoke(client, "after", payload)
        db = self.home / "登记.sqlite3"
        self.assertTrue(db.exists())
        with sqlite3.connect(str(db)) as connection:
            rows = connection.execute("SELECT client,project,role,source FROM artifacts ORDER BY client").fetchall()
        self.assertEqual(rows, [(client, "桥", "unknown", "hook") for client in ("antigravity", "claude", "codex")])


if __name__ == "__main__":
    unittest.main()
