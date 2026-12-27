"""MCP host fixture for the independently managed, temporary Swift chat test process."""
import json
import os
from pathlib import Path, PurePosixPath
import select
import stat
import subprocess
import time
import uuid


SOURCE = Path(__file__).resolve().parents[2] / "Bridge" / "sweeper.py"


def check(test, message):
    if not test:
        raise RuntimeError(message)


def isolated_home():
    raw = os.environ.get("SWEEPER_HOME", "")
    check(raw.startswith("/private/tmp/SweeperChat"), "拒绝在隔离目录之外运行聊天测试")
    home = Path(raw)
    check(str(home.resolve(strict=True)) == raw and home.is_dir(), "测试目录不允许链接或相对路径")
    info = home.stat()
    check(info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700, "测试目录权限错误")
    check(stat.S_ISSOCK((home / "chat.sock").lstat().st_mode), "需要先启动临时测试监听器")
    return home


class Host:
    def __init__(self, client, home, prompt=False):
        check(home == isolated_home(), "临时目录已变化")
        self.counter = 0
        self.query_deadline = None
        self.prompt = prompt
        self.client = client
        self.name = "ChatTest-" + (("prompt-" + client) if prompt else client)
        self.base = Path(*home.parts[:4])
        self.env = {"SWEEPER_HOME": str(home), "HOME": str(home), "LANG": "en_US.UTF-8"}
        self.proc = subprocess.Popen(
            ["/usr/bin/python3", "-E", "-s", "-S", "-B", str(SOURCE), "--client", client],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0, env=self.env)

    def close(self):
        self.proc.stdin.close()
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            raise
        finally:
            self.proc.stdout.close()
        check(self.proc.returncode == 0, "MCP 进程异常退出")

    def send(self, **fields):
        raw = (json.dumps({"jsonrpc": "2.0", **fields}) + "\n").encode()
        check(self.proc.stdin.write(raw) == len(raw), "写入 MCP 请求失败")

    def read(self):
        data = bytearray()
        deadline = self.query_deadline or time.monotonic() + 95
        while not data.endswith(b"\n"):
            remaining = deadline - time.monotonic()
            check(remaining > 0 and select.select([self.proc.stdout], [], [], remaining)[0], "等待 MCP 响应超时")
            chunk = self.proc.stdout.read(65536)
            check(chunk and len(data) + len(chunk) <= 3 * 1024 * 1024, "MCP 响应中断或过长")
            data.extend(chunk)
        msg = json.loads(data)
        check(msg["jsonrpc"] == "2.0" and b'proof' not in data, "桥接协议错误或私有凭证泄漏")
        return msg

    def request(self, method, params, summary=None):
        self.counter += 1
        self.send(id=self.counter, method=method, params=params)
        msg = self.read()
        if summary is not None:
            check(msg.get("method") == "elicitation/create" and msg["params"]["message"] == summary,
                  "确认表单与原计划不符")
            schema = msg["params"]["requestedSchema"]
            check(schema["required"] == ["approved"] and schema["properties"]["approved"]["type"] == "boolean"
                  and schema["properties"]["approved"].get("default") is False, "表单须由用户主动勾选")
            self.send(id=msg["id"], result={"action": "accept", "content": {"approved": True}})
            msg = self.read()
        check(msg.get("id") == self.counter and "result" in msg, "响应不属于当前 MCP 请求")
        return msg["result"]

    def call(self, name, args, summary=None, fail=False):
        result = self.request("tools/call", {"name": name, "arguments": args}, summary)
        payload = result["structuredContent"]
        check(result["isError"] is fail, name + " 返回异常 " + str(payload.get("error", ""))[:180])
        check(payload == json.loads(result["content"][0]["text"]), "结构化响应与文本不一致")
        self.last_result = result
        return payload

    def hook(self, event, session, **payload):
        body = {"session_id": session, "cwd": str(self.base), **payload}
        if self.client=="antigravity":
            body = {"conversationId":session, "cwd":str(self.base)}
            if event=="after":
                body.update(hookEventName="PostToolUse",toolCall={"name":"mcp_sweeper_prepare_cleanup"},result=json.dumps(self.last_result))
            else:
                body.update(hookEventName="PreInvocation",lastUserInput=payload["prompt"],invocationNum=0)

        result = subprocess.run(
            ["/usr/bin/python3", "-E", "-s", "-S", "-B", str(SOURCE.with_name("hooks.py")),
             "--client", self.client, "--event", event],
            env=self.env, cwd=self.base, input=json.dumps(body).encode(), capture_output=True, timeout=6, check=True)
        check(not result.stdout and not result.stderr, "确认钩子不应输出会话内容")

    def user_prompt(self, plan, args):
        session = str(uuid.uuid4())
        text = plan["confirmation_text"]
        self.hook("after", session, hook_event_name="PostToolUse", tool_name="mcp__sweeper__prepare_cleanup",
                  tool_response=self.last_result, tool_use_id=str(uuid.uuid4()))
        for other in (None, str(uuid.uuid4())):
            if other:
                self.hook("confirm", other, hook_event_name="UserPromptSubmit", prompt=text)
            denied = self.call("confirm_cleanup", args, fail=True)
            check(denied.get("code") == "awaiting_prompt", "尚无同一对话的用户输入，应等待确认")
            check(self.call("cleanup_status", args)["status"] == "pending", "未授权计划状态异常")
        self.hook("confirm", session, hook_event_name="UserPromptSubmit", prompt=text)

    def check_scope(self, item):
        root = Path(item["root"])
        check(root.is_relative_to(self.base) and root.resolve(strict=True) == root, "测试工作区越界")
        check(item["paths"], "测试范围为空")
        for path in item["paths"]:
            relative = PurePosixPath(path)
            check(not relative.is_absolute() and ".." not in relative.parts and self.name in relative.parts,
                  "测试范围含其他项目")

    def approve(self, action, **selection):
        plan = self.call("prepare_cleanup", {"action": action, **selection})
        check(plan["action"] == action and plan["executed"] is False and plan["requires_confirmation"] is True
              and self.name in plan["summary"] and str(self.base) in plan["summary"], "计划范围错误")
        check((action == "isolate" and plan["projects"] == plan["sources"] == 1) or
              (action == "restore" and plan["batches"] == 1), "仅允许测试一个隔离项目或批次")
        args = {"plan_id": plan["plan_id"]}
        if self.prompt:
            self.user_prompt(plan, args)
        receipt = self.call("confirm_cleanup", args, summary=None if self.prompt else plan["summary"])
        check(receipt["status"] == "completed" and receipt["completed"] == 1 and receipt["issues"] == 0
              and receipt["action"] == action and receipt["plan_id"] == args["plan_id"], "执行结果错误")
        check(self.call("cleanup_status", args) == receipt, "回执查询与执行结果不一致")
        self.call("confirm_cleanup", args, fail=True)

    def exercise(self):
        version = "2025-11-25"
        caps = {} if self.prompt else {"elicitation": {"form": {}}}
        init = self.request("initialize", {"protocolVersion": version, "capabilities": caps,
                                           "clientInfo": {"name": "SweeperChatFixture", "version": "1.0"}})
        check(init["protocolVersion"] == version, "MCP 协商失败")
        self.send(method="notifications/initialized")
        rows = self.call("list_cleanup_projects", {"phase": "closed", "query": self.name})
        check(rows.get("total") == 1, "缺少已结单的独立测试项目 " + self.name)
        project, = rows["projects"]
        check(project["name"] == self.name and project["eligible"] and project["phase"] == "closed",
              "测试项目不符合隔离条件")
        source, = project["sources"]
        self.check_scope(source)
        self.approve("isolate", project_ids=[project["project_id"]])
        history = self.call("list_recovery_batches", {"query": self.name})
        check(history["total"] == 1, "无法唯一确定测试批次")
        batch, = history["batches"]
        self.check_scope(batch)
        check(batch["root"] == source["root"] and set(batch["paths"]) == set(source["paths"]),
              "恢复范围与隔离项目不一致")
        self.approve("restore", batch_ids=[batch["batch_id"]])
        self.query_deadline = time.monotonic() + 5
        check(self.call("list_recovery_batches", {"query": self.name})["total"] == 0, "恢复后仍残留批次")
        while True:
            rows = self.call("list_cleanup_projects", {"query": self.name})
            if rows.get("total") == 1:
                restored, = rows["projects"]
                check(restored["name"] == self.name and restored["files"] == project["files"]
                      and restored["bytes"] == project["bytes"], "恢复后的清单不一致")
                break
            check(rows.get("status") == "scanning" or rows.get("total") == 0, "恢复后的扫描状态未知")
            check(time.monotonic() < self.query_deadline, "恢复后的扫描未在五秒内更新")
            time.sleep(.05)
        print("PASS", self.name, "原对话输入与跨对话拒绝" if self.prompt else "MCP 表单",
              "整单隔离、回执、恢复及重复提交拒绝", flush=True)


if __name__ == "__main__":
    folder = isolated_home()
    for name, prompt in [(n,p) for p in (False,True) for n in ("codex","claude","antigravity")]:
        host = Host(name, folder, prompt)
        try:
            host.exercise()
        finally:
            host.close()
