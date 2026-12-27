"""Local, advisory hooks for Codex, Claude Code and Google Antigravity.

Only an exact confirmation phrase for a live plan is forwarded to the local app.
No transcript is saved, no shell command is run and hooks never move files.
"""
import argparse
import hashlib
import json
import os
import re
import shlex
import stat
import sys
import tempfile
import time

sys.dont_write_bytecode = True
CLIENTS = ("codex", "claude", "antigravity")
EVENTS = {"PreToolUse": "before", "PostToolUse": "after", "SessionStart": "start",
          "Stop": "stop", "SessionEnd": "stop", "PostToolUseFailure": "failed"}
WRITES = {"write", "edit", "multiedit", "notebookedit", "write_file", "edit_file",
          "write_to_file", "replace_file_content", "multi_replace_file_content"}
READS = {"read", "read_file", "view_file", "view_file_outline", "glob", "grep",
         "list_dir", "list_directory", "search_web", "websearch", "webfetch",
         "search_text", "search_files", "askuserquestion", "update_plan", "todowrite",
         "get_file_info", "list_mcp_resources", "list_mcp_resource_templates"}
SHELLS = {"bash", "powershell", "run_command", "exec_command", "shell_command", "shell", "exec"}
CONTAINERS = {"output", "outputs", "tmp", "work", ".atelier_work", "交付", "交付物", "成果"}
BANNED = {"node_modules", "vendor", "venv", "__pycache__", "site-packages", "扫地机器人",
          "credentials", "secrets", "credentials.json", "auth.json", "tokens.json",
          "id_rsa", "id_ed25519", "passwd", "keychain", "passwords"}
MAX_NODES = 4200
MAX_DEPTH = 16
TTL = 12 * 3600
MAX_INPUT = 8 * 1024 * 1024
O_SAFE = os.O_RDONLY | os.O_NONBLOCK | (0x20000000 if sys.platform == "darwin" else os.O_NOFOLLOW)


def digest(value):
    return hashlib.sha256(value.encode("utf-8")).hexdigest()[:32]


def read(path, limit):
    fd = os.open(path, O_SAFE)
    with os.fdopen(fd, "rb") as stream:
        s = os.fstat(fd)
        if not stat.S_ISREG(s.st_mode) or s.st_uid != os.geteuid() or s.st_size > limit:
            raise ValueError("invalid state file")
        return json.loads(stream.read(limit + 1))


def write(path, value):
    folder = os.path.dirname(path)
    fd, temp = tempfile.mkstemp(prefix="new.", dir=folder)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump(value, stream, separators=(",", ":"), ensure_ascii=False)
        os.replace(temp, path)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)


def safe_name(name, parent):
    key = name.lower()
    if key == ".atelier_work" and parent.lower() == "output":
        return True
    return bool(name) and not name.startswith((".", "~$")) and key not in BANNED and not key.endswith(
        (".app", ".bundle", ".pkg", ".framework", ".key", ".pem", ".p12", ".pfx", ".kdbx",
         ".keychain-db", ".icloud", ".pyc", ".mobileprovision")) and not re.search(r"[\x00-\x1f\ud800-\udfff]", name)


def absolute(value, cwd=""):
    if not isinstance(value, str) or not value or len(value) > 4096 or "\0" in value:
        return ""
    if value.startswith("~/"):
        value = os.path.expanduser(value)
    if not os.path.isabs(value):
        if not cwd:
            return ""
        value = os.path.join(cwd, value)
    value = os.path.normpath(value)
    if sys.platform == "darwin" and value.startswith(("/tmp/", "/var/")):
        value = "/private" + value
    return value


def stamp(s):
    return [s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns, s.st_ctime_ns]


def ordinary(s):
    return (stat.S_ISREG(s.st_mode) and s.st_nlink == 1 and s.st_uid == os.geteuid()
            and not getattr(s, "st_flags", 0) & 0x40008000)


class Scope:
    def __init__(self, home, approved=None):
        self.home = home
        self.roots = {}
        paths = approved if approved is not None else read(os.path.join(home, "roots.json"), 1024 * 1024)
        if not isinstance(paths, list):
            raise ValueError("invalid roots")
        for value in paths[:256]:
            path = absolute(value)
            if not path or path in ("/", os.path.expanduser("~")):
                continue
            try:
                s = os.lstat(path)
                if stat.S_ISDIR(s.st_mode) and os.path.realpath(path) == path:
                    self.roots[path] = s.st_dev
            except OSError:
                continue
        self.order = sorted(self.roots, key=len, reverse=True)

    def owner(self, path):
        if path == self.home or path.startswith(self.home + os.sep):
            return None
        return next((root for root in self.order if path == root or path.startswith(root + os.sep)), None)

    def check(self, path, directory=False):
        root = self.owner(path)
        if root is None:
            return None
        try:
            current = root
            s = os.lstat(root)
            if not stat.S_ISDIR(s.st_mode) or s.st_dev != self.roots[root]:
                return None
            for name in path[len(root) + 1:].split("/") if path != root else ():
                if not safe_name(name, os.path.basename(current)) or not stat.S_ISDIR(s.st_mode):
                    return None
                current = os.path.join(current, name)
                s = os.lstat(current)
                if s.st_dev != self.roots[root] or getattr(s, "st_flags", 0) & 0x40008000:
                    return None
            if (stat.S_ISDIR(s.st_mode) if directory else ordinary(s)):
                return stamp(s)
        except OSError:
            pass
        return None


def outputs(response, cwd):
    """Only structured output fields count; never mine arbitrary prose, logs, or command stdout."""
    paths = []
    queue = [response]
    while queue and len(paths) < 1500:
        data = queue.pop()
        if not isinstance(data, dict):
            continue
        for name in ("metadata", "structuredContent", "structured_content", "bashEditDiff"):
            if isinstance(data.get(name), dict):
                queue.append(data[name])
        for name in ("createdFiles", "changedFiles", "created_files", "changed_files",
                     "output_files", "outputFiles", "outputPaths", "artifacts", "outputs", "generated_files",
                     "saved_files", "outputPath", "output_path", "saved_path", "export_path"):
            value = data.get(name)
            for item in (value if isinstance(value, list) else [value])[:1500]:
                if isinstance(item, dict):
                    if item.get("deleted") or item.get("role") in ("input", "source"):
                        continue
                    item = item.get("path") or item.get("filePath") or item.get("file_path")
                if isinstance(item, str):
                    paths.append(item)
    return {p for p in (absolute(value, cwd) for value in paths[:1500]) if p}


def direct(tool, args, response, cwd):
    paths = []
    if tool == "apply_patch":
        patch = args.get("command") or args.get("patch") or args.get("input")
        if isinstance(patch, str):
            paths.extend(re.findall(r"^\*\*\* (?:Add File|Update File|Move to): (.+?)\r?$", patch, re.M))
    elif tool in WRITES or re.search(r"(?:^|_)(?:write|edit|save|export|render|create|replace)(?:_|$)", tool):
        for key in ("file_path", "filePath", "path", "Path", "TargetFile", "notebook_path",
                    "output_path", "outputPath", "destination", "filepath", "save_path"):
            if isinstance(args.get(key), str):
                paths.append(args[key])
    if isinstance(response, dict):
        diff = response.get("bashEditDiff")
        if isinstance(diff, dict):
            for entry in diff.get("files") or []:
                if isinstance(entry, dict) and not entry.get("deleted"):
                    paths.append(entry.get("filePath"))
        if tool in WRITES:
            paths.extend(response.get(k) for k in ("filePath", "file_path", "path"))
    return {p for p in (absolute(v, cwd) for v in paths[:1500]) if p}


def read_only(command):
    if not command or len(command) > 8192 or any(c in command for c in ">$`;&|()\n"):
        return False
    program = os.path.basename(command.strip().split(maxsplit=1)[0]) if command.strip() else ""
    if program == "git":
        return command.split()[1:2] in (["status"], ["ls-files"])
    return program in {"pwd", "ls", "stat", "wc", "head", "tail", "cat", "du", "df", "which", "whoami",
                       "uname", "readlink", "realpath", "file"}


def hints(scope, cwd, command):
    # Literal path tokens only, no expansion, eval, subprocess or script execution.
    result, paths = [], set()
    try:
        chunks = shlex.split(command[:8192])[:96]
    except ValueError:
        chunks = []
    for token in chunks:
        value = token.lstrip(">").rstrip(";,")
        if value.startswith("-") and "=" in value:
            value = value.split("=", 1)[1]
        if "/" not in value or any(c in value for c in "$`\n\r{}*?"):
            continue
        path = absolute(value, cwd)
        if not scope.owner(path):
            continue
        paths.add(path)
        for _ in range(5):
            if path == cwd or not scope.owner(path):
                break
            if scope.check(path, directory=True):
                if path not in result:
                    result.append(path)
                break
            path = os.path.dirname(path)
        if len(result) >= 8:
            break
    if scope.check(cwd, directory=True):
        # In a very wide workspace the enumerator might exhaust its budget before
        # even reaching output/. Prioritize named containers without following links.
        for name in ("output", "outputs", "tmp", "work"):
            target = os.path.join(cwd, name)
            if target not in result and (name + "/" in command or not result):
                if scope.check(target, directory=True):
                    result.append(target)
        result.append(cwd)
    return result, paths


def walk(scope, bases):
    """Prioritize literal targets and recently active output trees. Never infer
    creation just because a previous bounded traversal missed a directory."""
    deadline = time.monotonic() + 0.17
    remaining = MAX_NODES
    seen = set()
    stack = [(base, 0) for base in reversed(bases)]
    while stack and remaining > 0 and time.monotonic() < deadline:
        folder, depth = stack.pop()
        if depth > MAX_DEPTH or folder in seen or not scope.check(folder, directory=True):
            continue
        seen.add(folder)
        children = []
        try:
            fd = os.open(folder, O_SAFE | os.O_DIRECTORY)
            try:
                device = os.fstat(fd).st_dev
                with os.scandir(fd) as stream:
                    for entry in stream:
                        remaining -= 1
                        if remaining < 0 or (remaining % 64 == 0 and time.monotonic() > deadline):
                            return
                        name = entry.name
                        if not safe_name(name, os.path.basename(folder)):
                            continue
                        path = os.path.join(folder, name)
                        if path == scope.home:
                            continue
                        try:
                            s = entry.stat(follow_symlinks=False)
                        except OSError:
                            continue
                        if s.st_dev != device or getattr(s, "st_flags", 0) & 0x40008000:
                            continue
                        if stat.S_ISDIR(s.st_mode):
                            children.append((name.lower() in CONTAINERS, s.st_mtime_ns, path))
                        elif ordinary(s):
                            yield path, stamp(s)
            finally:
                os.close(fd)
        except OSError:
            continue
        stack.extend((path, depth + 1) for _, _, path in sorted(children))


def key(value):
    return digest(value) if isinstance(value, str) and value else ""


def state_folder(home):
    folder = os.path.join(home, "hookstate")
    os.makedirs(folder, mode=0o700, exist_ok=True)
    s = os.lstat(folder)
    if not stat.S_ISDIR(s.st_mode) or s.st_uid != os.geteuid() or s.st_mode & 0o077:
        raise PermissionError("unsafe state")
    return folder


def prior(path):
    try:
        data = read(path, 2 * 1024 * 1024)
        if 0 <= time.time_ns() - data["time"] <= TTL * 10**9:
            return data
    except (OSError, ValueError, TypeError, KeyError):
        pass
    return None


def changes(scope, previous, targets):
    if not previous:
        return set()
    old = previous["files"]
    since = previous["time"]
    result = set()
    def changed(path, now):
        earlier = old.get(digest(path))
        if earlier is not None:
            return now[:4] != earlier[:4]
        return now[3] >= since and now[4] >= since
    for path in targets:
        now = scope.check(path)
        if now and changed(path, now):
            result.add(path)
    for path, now in walk(scope, previous["bases"]):
        if changed(path, now):
            result.add(path)
    return result


def send(client, session, scope, files, register):
    batches = {}
    for path in sorted(files):
        if scope.check(path) is not None:
            batches.setdefault(scope.owner(path), []).append({"path": path, "role": "unknown"})
    for root, items in batches.items():
        for offset in range(0, len(items), 500):
            register(client, root, "", items[offset:offset + 500], session=session, source="hook")


def handle(client, event, payload, home, register, approved=None):
    if client not in CLIENTS or not isinstance(payload, dict):
        return
    event = event or EVENTS.get(payload.get("hook_event_name") or payload.get("hookEventName"))
    if event not in ("start", "stop", "before", "after", "failed"):
        return
    call = payload.get("toolCall") or {}
    tool = str(payload.get("tool_name") or call.get("name") or "").lower()
    if event in ("before", "after") and (not tool or tool in READS):
        return
    session = key(payload.get("session_id") or payload.get("conversationId"))
    scope = Scope(home, approved)
    if not scope.roots:
        return
    cwd = absolute(payload.get("cwd"))
    if not cwd and isinstance(payload.get("workspacePaths"), list):
        cwd = next((absolute(p) for p in payload["workspacePaths"] if scope.owner(absolute(p))), "")
    if not cwd:
        fallback = absolute(os.getcwd())
        if scope.check(fallback, directory=True):
            cwd = fallback
    args = payload.get("tool_input") or call.get("args") or {}
    if isinstance(args, str):
        args = {"command": args}
    for name in ("workdir", "cwd", "Cwd", "working_directory"):
        if name in args:
            cwd = absolute(args[name], cwd)
            break
    session = session or digest("cwd:" + cwd)
    folder = state_folder(home)
    prefix = client + "." + session + "."
    if event in ("start", "stop"):
        results = set()
        limit = time.monotonic() + (0.45 if event == "stop" else 0.04)
        with os.scandir(folder) as entries:
            for entry in entries:
                if time.monotonic() > limit:
                    break
                if not entry.is_file(follow_symlinks=False) or not entry.name.endswith(".json"):
                    continue
                if time.time() - entry.stat(follow_symlinks=False).st_mtime > TTL:
                    os.unlink(entry.path)
                elif event == "stop" and entry.name.startswith(prefix):
                    snapshot = prior(entry.path)
                    if snapshot:
                        results.update(changes(scope, snapshot, ()))
                    os.unlink(entry.path)
        send(client, session, scope, results, register)
        return
    identity = payload.get("tool_use_id") or call.get("id") or str(payload.get("stepIdx", ""))
    suffix = digest(str(identity) + "/" + tool)
    state = os.path.join(folder, prefix + suffix + ".json")
    response = payload.get("tool_response") or payload.get("result") or {}
    if isinstance(response, str) and tool not in SHELLS and response.startswith("{") and len(response) < 1048576:
        try:
            response = json.loads(response)
        except ValueError:
            response = {}
    paths = direct(tool, args, response, cwd)
    evidence = outputs(response, cwd) | outputs({"metadata": payload.get("metadata")}, cwd)
    paths.update(evidence)
    command = str(args.get("command") or args.get("CommandLine") or args.get("cmd") or "")
    if tool in SHELLS and read_only(command) and not evidence:
        return
    explicit = tool in WRITES or tool == "apply_patch"
    bases, literals = ([], set()) if explicit else hints(scope, cwd, command)
    paths.update(literals)
    if event == "before":
        if not bases and not any(scope.owner(p) for p in paths):
            return
        files = {digest(p): s for p, s in walk(scope, bases)}
        for path in paths:
            if scope.owner(path):
                files[digest(path)] = scope.check(path) or []
        write(state, {"time": time.time_ns(), "bases": bases, "files": files})
        return
    snapshot = prior(state)
    failure = event == "failed" or payload.get("error") or (
        isinstance(response, dict) and (response.get("isError") or response.get("error")
                                       or response.get("success") is False))
    if failure:
        paths = set()
    if snapshot:
        files = changes(scope, snapshot, paths)
    elif not failure and (tool in WRITES or tool == "apply_patch" or
                          isinstance(response, dict) and response.get("bashEditDiff")):
        files = paths - literals | evidence
    else:
        files = set() if failure else evidence
    send(client, session, scope, files, register)
    if snapshot:
        background = args.get("run_in_background") or args.get("IsDaemon") or (
            tool == "run_command" and "WaitMsBeforeAsync" in args and
            not str(payload.get("result", "")).lower().startswith("command exited")) or (
            isinstance(response, dict) and response.get("status") in ("running", "async_launched"))
        if background and snapshot["bases"]:
            write(state, {"time": time.time_ns(), "bases": snapshot["bases"],
                          "files": {digest(p): s for p, s in walk(scope, snapshot["bases"])}})
        else:
            os.unlink(state)


_PHRASE = re.compile(r"确认(?:清理|恢复) [0-9A-F]{12}")
_PREPARE = re.compile(r"(?:mcp__sweeper__|mcp_sweeper_|sweeper[./:])prepare_cleanup")


def _plan_result(value, depth=0):
    """Parse MCP envelopes only. Never mine substrings from prose, commands or tool args."""
    if depth > 5:
        return None
    if isinstance(value, str):
        if len(value) > 65536:
            return None
        try:
            return _plan_result(json.loads(value), depth + 1)
        except ValueError:
            return None
    if isinstance(value, list):
        return _plan_result(value[0], depth + 1) if len(value) == 1 else None
    if not isinstance(value, dict) or value.get("isError") or value.get("error"):
        return None
    if "plan_id" in value and "confirmation_text" in value:
        return value
    for key in ("structuredContent", "content", "result", "text"):
        if key in value:
            result = _plan_result(value[key], depth + 1)
            if result:
                return result
    return None


def confirmation_event(client, stage, payload, send_request):
    if not isinstance(payload, dict) or client not in CLIENTS:
        return
    agy = client == "antigravity"
    origin = payload.get("conversationId" if agy else "session_id")
    event = payload.get("hookEventName" if agy else "hook_event_name")
    if not isinstance(origin, str) or not origin or len(origin) > 512:
        return
    session = hashlib.sha256((client + "\0" + origin).encode()).hexdigest()[:32]
    args = {}
    if stage == "confirm":
        if event != ("PreInvocation" if agy else "UserPromptSubmit"):
            return
        phrase = payload.get("lastUserInput" if agy else "prompt")
        command = "authorize_prompt"
    elif stage == "after":
        if event != "PostToolUse" or payload.get("error"):
            return
        call = payload.get("toolCall") or {}
        name = call.get("name") if agy else payload.get("tool_name")
        if not isinstance(name, str) or not _PREPARE.fullmatch(name):
            return
        result = _plan_result(payload.get("result" if agy else "tool_response"))
        if not result or result.get("ok") is not True or result.get("executed") is not False:
            return
        phrase = result["confirmation_text"]
        plan = result["plan_id"]
        if not isinstance(plan, str) or not re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", plan):
            return
        args = {"plan_id": plan}
        command = "bind_prompt"
    else:
        return
    if isinstance(phrase, str) and _PHRASE.fullmatch(phrase):
        send_request({"client": client, "command": command, "session": session,
                      "args": args, "confirmation_text": phrase})


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--client", required=True, choices=CLIENTS)
    parser.add_argument("--event", choices=("before", "after", "start", "stop", "confirm"))
    args = parser.parse_args()
    try:
        raw = sys.stdin.buffer.read(MAX_INPUT + 1)
        if len(raw) > MAX_INPUT:
            return
        event = json.loads(raw)
        if args.event == "confirm":
            # Ignore ordinary text before importing the service. No prompt log or history.
            phrase = event.get("lastUserInput" if args.client == "antigravity" else "prompt")
            if not isinstance(phrase, str) or not _PHRASE.fullmatch(phrase):
                return
        home = absolute(os.getenv("SWEEPER_HOME", "~/Library/Application Support/扫地机器人"))
        if not home or os.path.realpath(home) != home:
            return
        # Import the co-installed bridge, never a same-named module from a project cwd.
        import importlib.util
        spec = importlib.util.spec_from_file_location("sweeper", os.path.join(os.path.dirname(os.path.realpath(__file__)), "sweeper.py"))
        module = importlib.util.module_from_spec(spec)
        sys.modules["sweeper"] = module
        spec.loader.exec_module(module)
        if args.event in ("after", "confirm") and hasattr(module, "_app"):
            confirmation_event(args.client, args.event, event, module._app)
        if args.event == "confirm":
            return
        approved = module._roots() if hasattr(module, "_roots") else None
        handle(args.client, args.event, event, home, module.register, approved)
    except Exception:
        # Lifecycle hooks must never block tool execution or echo private input.
        return


if __name__ == "__main__":
    main()
