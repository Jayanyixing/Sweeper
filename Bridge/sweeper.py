#!/usr/bin/env python3
"""Local artifact registry and MCP bridge. Only the native app can move files."""
import argparse
import contextlib
import ctypes
import errno
import json
import math
import os
from pathlib import Path
import re
import secrets
import select
import socket
import sqlite3
import stat
import sys
import time
import unicodedata

CLIENTS = ("codex", "claude", "antigravity")
VERSIONS = ("2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25")
ROLES = ("unknown", "process", "final", "dependency", "original")
BATCH = 500
MAX_LINE = 1024 * 1024
APP_TIMEOUT = 90
FORM_TIMEOUT = 300
MAX_RECORDS = 200000
MAX_PROJECTS = 20000
INSTRUCTIONS = (
    "仅登记用户授权工作区中实际存在的文件。开始项目时调用 register_project，"
    "交付或修订后调用 register_artifacts，传绝对路径并标出 original 原件、"
    "dependency 依赖、process 过程稿、final 成果，不确定时用 unknown。"
    "用 link_order 关联同一订单的多个项目。登记查询仅限本客户端，review_order 只生成核对清单。"
    "清理和恢复使用扫地机器人的授权工作区及本机批次。先查询项目或批次，用返回的 ID 生成 "
    "prepare_cleanup 计划。按 next_step 通过宿主表单或原对话中的用户输入完成一次确认。"
    "整单删除默认使用 trash，用户需要可长期恢复时改用 isolate。仅用户明确要求全部已结单项目时可选 all_closed。不得代替用户确认，未收到执行结果不得声称已完成。"
)
SUFFIXES = (
    ".app", ".appex", ".bundle", ".framework", ".plugin", ".pkg", ".mpkg", ".dmg", ".iso",
    ".command", ".exe", ".msi", ".bat", ".com", ".ps1", ".kext", ".prefpane", ".photoslibrary",
    ".keychain", ".keychain-db", ".p12", ".pfx", ".pem", ".key", ".cer", ".der", ".mobileprovision",
    ".alias", ".lnk", ".icloud", ".git", ".xcworkspace", ".xcodeproj", ".sparsebundle",
)
SENSITIVE = {
    "扫地机器人", "node_modules", "keychains", "credentials", "credentials.json", "secrets.json",
    "id_rsa", "id_ed25519", "id_ecdsa", "known_hosts", "authorized_keys", "auth.json",
    "tokens.json", "token.json", "cookies", "login data", "local state", "environment.plist",
    "登记.sqlite3", "登记.sqlite3-shm", "登记.sqlite3-wal",
}
STANDALONE = set(
    "dwg dxf dwt dgn rvt rfa skp 3dm blend ifc fbx obj stl glb gltf max pln psd psb ai indd "
    "pdf docx xlsx pptx doc xls ppt zip 7z rar tif tiff jpg jpeg png mp4 mov".split()
)
STATUS = ("updated", "workspace_count", "disk_free_bytes", "disk_total_bytes", "cache_bytes",
          "ps_scratch_bytes", "cache_updated")
DARWIN = sys.platform == "darwin"
# Darwin's O_EVTONLY obtains a metadata descriptor and does not open the data fork for reading.
METADATA = 0x8000 if DARWIN else getattr(os, "O_PATH", os.O_RDONLY)
NO_LINKS = 0x20000000 if DARWIN else os.O_NOFOLLOW
OPEN_FLAGS = os.O_CLOEXEC | os.O_NONBLOCK
if DARWIN:
    _finder = ctypes.CDLL(None, use_errno=True).fgetxattr
    _finder.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t,
                         ctypes.c_uint32, ctypes.c_int)
    _finder.restype = ctypes.c_ssize_t


class Invalid(ValueError):
    """Messages never contain arbitrary input or other clients' paths."""


def require(test, message="参数不符合要求"):
    if not test:
        raise Invalid(message)


def _label(value, optional=False):
    require(isinstance(value, str) and len(value) <= 180 and (optional or value.strip())
            and value == value.strip() and not any(unicodedata.category(c) in ("Cc", "Cs") for c in value),
            "名称或订单编号无效")
    return value


def _absolute(value):
    require(isinstance(value, str) and 1 < len(value) <= 4096 and value.startswith("/")
            and not value.startswith("//") and os.path.normpath(value) == value
            and not any(unicodedata.category(c) in ("Cc", "Cs") for c in value),
            "需要规范的绝对路径")
    # Only the two macOS system aliases are accepted, never project symlinks.
    if DARWIN and value.startswith(("/tmp/", "/var/")):
        return "/private" + value
    return value


def _home():
    value = os.environ.get("SWEEPER_HOME") or os.path.expanduser("~/Library/Application Support/扫地机器人")
    return Path(_absolute(value))


def _private(path, directory=False):
    s = os.lstat(path)
    require(s.st_uid == os.geteuid() and not (s.st_mode & 0o022)
            and ((directory and stat.S_ISDIR(s.st_mode)) or
                 (not directory and stat.S_ISREG(s.st_mode) and s.st_nlink == 1)),
            "登记目录权限或文件类型异常")


def _config(name, default):
    home = _home()
    try:
        _private(home, directory=True)
        path = home / name
        _private(path)
        fd = os.open(path, os.O_RDONLY | OPEN_FLAGS | NO_LINKS)
        with os.fdopen(fd, "rb") as stream:
            info = os.fstat(fd)
            require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_size <= MAX_LINE,
                    "本机状态文件异常")
            return json.loads(stream.read(MAX_LINE + 1))
    except FileNotFoundError:
        return default


def _roots():
    values = _config("roots.json", [])
    require(isinstance(values, list) and len(values) <= 256, "未能读取已授权工作区")
    result = set()
    home = os.path.expanduser("~")
    for value in values:
        try:
            root = _absolute(value)
            parts = root.casefold().split("/")[1:]
            if root in (home, "/private", "/private/tmp", "/private/var", "/Users", "/Volumes"):
                continue
            if root.startswith(("/System/", "/usr/", "/Applications/", "/Library/", "/bin/", "/private/etc/",
                                "/private/var/db/", home + "/Library/")):
                continue
            if any(p in SENSITIVE or p.endswith(SUFFIXES) or
                   (p.startswith(".") and p != ".gemini") for p in parts):
                continue
            s = os.lstat(root)
            if stat.S_ISDIR(s.st_mode) and os.path.realpath(root) == root:
                result.add(root)
        except (Invalid, OSError, UnicodeError):
            continue
    return sorted(result, key=lambda p: (-len(p), p))


def _root(value, roots):
    root = _absolute(value)
    require(root in roots, "该工作区未经授权或已离线")
    return root


def _is_alias(fd):
    if not DARWIN:
        return False
    data = ctypes.create_string_buffer(32)
    n = _finder(fd, b"com.apple.FinderInfo", data, 32, 0, 0)
    if n < 0:
        require(ctypes.get_errno() in (errno.ENOATTR, errno.ENOTSUP), "无法核实文件类型")
        return False
    # Alias and invisible Finder flags are metadata. Never open the resource or data fork.
    return n < 10 or bool(int.from_bytes(data.raw[8:10], "big") & 0xC000)


def _inspect(path, roots, requested=""):
    path = _absolute(path)
    root = next((r for r in roots if path.startswith(r + "/")), None)
    require(root and (not requested or root == requested), "文件不在指定的授权工作区")
    parts = path[len(root) + 1:].split("/")
    require(len(parts) <= 80, "目录层级过多")
    for i, name in enumerate(parts):
        key = name.casefold()
        work = (name == ".atelier_work" and i < len(parts) - 1 and
                ((i == 1 and parts[0].casefold() == "output") or
                 (i == 0 and os.path.basename(root).casefold() == "output")))
        require(not (key.startswith(".") and not work) and key not in SENSITIVE
                and not key.endswith(SUFFIXES), "已跳过隐藏、敏感、应用或安装文件")
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | OPEN_FLAGS | NO_LINKS)
    try:
        first = os.fstat(fd)
        for j, name in enumerate(parts):
            directory = j < len(parts) - 1
            flags = (os.O_RDONLY | os.O_DIRECTORY) if directory else METADATA
            child = os.open(name, flags | OPEN_FLAGS | os.O_NOFOLLOW, dir_fd=fd)
            os.close(fd)
            fd = child
            info = os.fstat(fd)
            require(first.st_dev == info.st_dev and not (getattr(info, "st_flags", 0) & 0x40008000)
                    and not _is_alias(fd), "符号链接、别名、隐藏或跨卷文件不登记")
            if directory:
                for mark in (".git", ".hg", ".svn"):
                    try:
                        os.stat(mark, dir_fd=fd, follow_symlinks=False)
                    except FileNotFoundError:
                        continue
                    raise Invalid("不登记版本库中的文件")
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.geteuid()
                and not (info.st_mode & 0o111), "只登记本用户持有的普通非执行文件")
        # Recheck the final name and its ancestors without resolving symlinks.
        check = os.open(path, METADATA | NO_LINKS | OPEN_FLAGS)
        try:
            require(os.path.samestat(info, os.fstat(check)), "文件已变化")
        finally:
            os.close(check)
    finally:
        os.close(fd)
    return path, root, info, parts


def _project(parts, root):
    depth = int(len(parts) > 1 and parts[0].casefold() in {"output", "outputs", "tmp", "work"})
    parent = parts[0] if depth else os.path.basename(root)
    if len(parts) > depth + 1 and parts[depth] == ".atelier_work" and parent.casefold() == "output":
        depth += 1
    if len(parts) > depth + 1:
        return parts[depth]
    container = "/".join(parts[:depth]) or "根目录"
    if parts[-1].rsplit(".", 1)[-1].casefold() in STANDALONE:
        return container + "/" + parts[-1]
    return container


_SCHEMA = """
CREATE TABLE IF NOT EXISTS connections(client TEXT PRIMARY KEY, touched REAL NOT NULL);
CREATE TABLE IF NOT EXISTS projects(
 client TEXT NOT NULL,root TEXT NOT NULL,project TEXT NOT NULL,order_id TEXT NOT NULL,updated REAL NOT NULL,
 PRIMARY KEY(client,root,project));
CREATE TABLE IF NOT EXISTS artifacts(
 client TEXT NOT NULL,path TEXT NOT NULL,root TEXT NOT NULL,project TEXT NOT NULL,
 role TEXT NOT NULL,source TEXT NOT NULL,bytes INTEGER NOT NULL,updated REAL NOT NULL,
 PRIMARY KEY(client,path));
CREATE INDEX IF NOT EXISTS project_artifacts ON artifacts(client,root,project);
CREATE INDEX IF NOT EXISTS recent_artifacts ON artifacts(client,updated DESC);
CREATE INDEX IF NOT EXISTS project_order ON projects(client,order_id);
PRAGMA user_version=1;
"""


@contextlib.contextmanager
def _database(write=False):
    home = _home()
    db = home / "登记.sqlite3"
    if write:
        home.mkdir(mode=0o700, parents=True, exist_ok=True)
    if not write and not os.path.lexists(db):
        yield None
        return
    _private(home, directory=True)
    require(os.path.realpath(home) == str(home), "登记目录不允许符号链接")
    if write and not os.path.lexists(db):
        try:
            os.close(os.open(db, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600))
        except FileExistsError:
            pass
    _private(db)
    for suffix in ("-wal", "-shm", "-journal"):
        try:
            _private(str(db) + suffix)
        except FileNotFoundError:
            pass
    if write:
        conn = sqlite3.connect(str(db), timeout=6, isolation_level=None)
    else:
        conn = sqlite3.connect(db.as_uri() + "?mode=ro", uri=True, timeout=6, isolation_level=None)
    conn.row_factory = sqlite3.Row
    try:
        conn.execute("PRAGMA trusted_schema=OFF")
        if write:
            for attempt in range(6):
                try:
                    mode = conn.execute("PRAGMA journal_mode=WAL").fetchone()[0]
                    require(mode == "wal", "登记库未能启用并发模式")
                    if conn.execute("PRAGMA user_version").fetchone()[0] == 0:
                        conn.executescript(_SCHEMA)
                    break
                except sqlite3.OperationalError as exc:
                    if "locked" not in str(exc) or attempt == 5:
                        raise
                    time.sleep(0.03 * (attempt + 1))
            conn.execute("BEGIN IMMEDIATE")
        else:
            conn.execute("PRAGMA query_only=ON")
            conn.execute("BEGIN")
            if conn.execute("PRAGMA user_version").fetchone()[0] == 0:
                yield None
                return
        yield conn
        if write:
            conn.commit()
    finally:
        conn.close()


def _touch_project(db, client, root, project, order, now):
    db.execute("""INSERT INTO projects VALUES(?,?,?,?,?)
        ON CONFLICT(client,root,project) DO UPDATE SET updated=excluded.updated,
        order_id=CASE WHEN excluded.order_id='' THEN projects.order_id ELSE excluded.order_id END""",
               (client, root, project, order, now))


def register(client: str, root: str, project: str, items: list, session: str = "",
             source: str = "hook", order: str = "") -> dict:
    """Hook and MCP entry point. Session text is never stored or returned."""
    del session
    require(client in CLIENTS and source in ("hook", "mcp"))
    require(isinstance(items, list) and len(items) <= BATCH and isinstance(root, str))
    project, order = _label(project, True), _label(order, True)
    roots = _roots()
    requested = _root(root, roots) if root else ""
    accepted, issues = {}, []
    for i, item in enumerate(items):
        try:
            require(isinstance(item, dict) and set(item).issubset({"path", "role"}))
            role = item.get("role", "unknown")
            require(role in ROLES, "角色无效")
            path, location, info, parts = _inspect(item.get("path"), roots, requested)
            name = project or _label(_project(parts, location))
            prior = accepted.get(path)
            if not prior or ROLES.index(role) > ROLES.index(prior[2]):
                accepted[path] = (location, name, role, info.st_size)
        except (OSError, UnicodeError, Invalid) as exc:
            issues.append({"index": i, "reason": str(exc) if isinstance(exc, Invalid) else "文件不可用或路径含链接"})
    if not items:
        require(requested and project, "新建项目需要已授权的工作区和项目名")
    if accepted or not items:
        with _database(True) as db:
            now = time.time()
            if not items:
                _touch_project(db, client, requested, project, order, now)
            for path, (location, name, role, size) in accepted.items():
                prior = db.execute("SELECT project,role,source FROM artifacts WHERE client=? AND path=?",
                                   (client, path)).fetchone()
                origin = source
                if prior:
                    if not project or (source == "hook" and prior["source"] == "mcp"):
                        name = prior["project"]
                    if ROLES.index(role) < ROLES.index(prior["role"]) or (
                            role == prior["role"] and prior["source"] == "mcp"):
                        role, origin = prior["role"], prior["source"]
                _touch_project(db, client, location, name, order, now)
                db.execute("""INSERT INTO artifacts VALUES(?,?,?,?,?,?,?,?)
                    ON CONFLICT(client,path) DO UPDATE SET root=excluded.root,project=excluded.project,
                    role=excluded.role,source=excluded.source,bytes=excluded.bytes,updated=excluded.updated""",
                           (client, path, location, name, role, origin, size, now))
            require(db.execute("SELECT count(*) FROM artifacts").fetchone()[0] <= MAX_RECORDS and
                    db.execute("SELECT count(*) FROM projects").fetchone()[0] <= MAX_PROJECTS,
                    "登记数量已达上限，请在本机核对")
    return {"registered": len(accepted), "rejected": len(issues), "issues": issues[:20]}


_SELECT = """SELECT a.path,a.root,a.project,a.client,a.role,a.source,p.order_id AS "order",a.bytes,a.updated
FROM artifacts a JOIN projects p USING(client,root,project)"""


def _live(row, roots):
    try:
        _, _, s, _ = _inspect(row["path"], roots, row["root"])
    except (Invalid, OSError, UnicodeError):
        return None
    result = dict(row)
    result["bytes"] = s.st_size
    return result


def snapshot():
    """Only the native app calls this function. It is not an MCP tool."""
    roots = _roots()
    entries, connections = {}, {}
    with _database() as db:
        if db is not None:
            connections = {r["client"]: r["touched"] for r in db.execute("SELECT * FROM connections")
                           if r["client"] in CLIENTS}
            for row in db.execute(_SELECT):
                if row["root"] not in roots or row["role"] not in ROLES:
                    continue
                prev = entries.get(row["path"])
                rank = (ROLES.index(row["role"]), row["updated"])
                if prev and rank <= (ROLES.index(prev["role"]), prev["updated"]):
                    continue
                live = _live(row, roots)
                if live:
                    entries[live["path"]] = live
    return {"artifacts": list(entries.values()), "connections": connections, "total": len(entries)}


def _object(fields, required=()):
    schema = {"type": "object", "properties": fields, "additionalProperties": False}
    if required:
        schema["required"] = list(required)
    return schema


_NAME = {"type": "string", "minLength": 1, "maxLength": 180}
_PATH = {"type": "string", "minLength": 2, "maxLength": 4096, "description": "授权范围内的绝对路径"}
_FILTER = {"root": _PATH, "project": _NAME, "order": _NAME}
_PAGE = {"limit": {"type": "integer", "minimum": 1, "maximum": 100},
         "offset": {"type": "integer", "minimum": 0, "maximum": MAX_RECORDS}}
_ROLE = {"type": "string", "enum": list(ROLES)}
_ITEMS = {"type": "array", "minItems": 1, "maxItems": BATCH,
          "items": _object({"path": _PATH, "role": _ROLE}, ["path", "role"])}
_MEMBERS = {"type": "array", "minItems": 1, "maxItems": 100,
            "items": _object({"root": _PATH, "project": _NAME}, ["root", "project"])}
_FIND = {"query": _NAME, **_PAGE}
_PROJECT_ID = {"type": "string", "pattern": "^p[0-9a-f]{64}$"}
_PLAN_ID = {"type": "string", "pattern": "^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$"}
_PLAN = _object({"plan_id": _PLAN_ID}, ["plan_id"])
_PREPARE = _object({
    "action": {"type": "string", "enum": ["trash", "isolate", "retain", "restore", "cache"]},
    "project_ids": {"type": "array", "items": _PROJECT_ID, "minItems": 1, "maxItems": 100},
    "all_closed": {"type": "boolean", "description": "仅整单操作可用，须用户明确选择全部已结单项目"},
    "keep_ids": {"type": "array", "items": {"type": "string", "pattern": "^f[0-9a-f]{64}$"},
                 "minItems": 1, "maxItems": 500},
    "batch_ids": {"type": "array", "items": {"type": "string", "pattern": "^b[0-9a-f]{64}$"},
                  "minItems": 1, "maxItems": 100},
    "product": {"type": "string", "enum": ["photoshop", "blender", "autocad", "sketchup", "all", "project"],
                "description": "project 可恢复隔离已结单项目中可再生成的缓存，设计软件缓存移到系统废纸篓"},
}, ["action"])
_CHAT_TOOLS = {
    "refresh_cleanup_index": ("启动本机授权工作区的只读扫描，随后用 list_cleanup_projects 查结果。", _object({})),
    "list_cleanup_projects": ("查询本机授权工作区的项目、订单和结单状态。清理时须使用返回的 project_id。",
                              _object({**_FIND, "phase": {"type": "string",
                                                          "enum": ["all", "pending", "active", "closed"]},
                                       "min_bytes": {"type": "integer", "minimum": 0, "maximum": 2**63 - 1}})),
    "list_project_files": ("查询指定项目的文件，按相对路径筛选，保留成果时使用返回的 file_id。",
                           _object({**_FIND, "project_id": _PROJECT_ID}, ["project_id"])),
    "list_recovery_batches": ("查询本机可恢复的批次，恢复时使用返回的 batch_id。", _object(_FIND)),
    "prepare_cleanup": ("只生成计划。trash 整单移到废纸篓，isolate 整单隔离，二者选 project_ids 或 "
                        "all_closed=true。retain 指定 project_ids 和要保留的 keep_ids，restore 指定 "
                        "batch_ids，cache 指定 product。请完整展示摘要。", _PREPARE),
    "confirm_cleanup": ("仅传本次会话的 plan_id。由宿主向用户本人请求一次确认，核验后由本机应用执行。", _PLAN),
    "cancel_cleanup": ("撤销本次会话的清理或恢复计划，不移动文件。", _PLAN),
    "cleanup_status": ("按本次会话的 plan_id 查询执行回执，超时后先查询，勿重复提交。", _PLAN),
}
_TOOLS = {
    "register_project": ("登记工作区的新项目，可选指定订单号。不会创建项目目录。",
                         _object(_FILTER, ["root", "project"])),
    "register_artifacts": ("批量登记不超过 500 份已有文件及角色。省略工作区和项目时，按授权目录及项目位置归组。",
                           _object({**_FILTER, "items": _ITEMS}, ["items"])),
    "list_projects": ("分页查询本客户端登记的项目和订单，registered 为登记数，可能含已移走的文件。",
                      _object({**_FILTER, **_PAGE})),
    "list_artifacts": ("分页查询本客户端登记的现存文件，可按项目、工作区、角色或订单筛选。",
                       _object({**_FILTER, **_PAGE, "role": _ROLE})),
    "link_order": ("将本客户端已登记的跨工作区项目关联到指定订单，不影响其他客户端。",
                   _object({"order": _NAME, "members": _MEMBERS}, ["order", "members"])),
    "get_status": ("读取扫地机器人最近记录的磁盘与缓存用量，缺失时提示在本机刷新。",
                   _object({})),
    "review_order": ("按订单号或项目名生成结单核对清单，不改变项目状态，不移动任何文件。",
                     _object({**_FILTER, **_PAGE})),
    **_CHAT_TOOLS,
}


def _validate(obj, schema):
    kind = schema["type"]
    if kind == "object":
        props = schema["properties"]
        require(isinstance(obj, dict) and set(obj).issubset(props)
                and set(schema.get("required", ())).issubset(obj))
        for k, v in obj.items():
            _validate(v, props[k])
    elif kind == "array":
        require(isinstance(obj, list) and schema["minItems"] <= len(obj) <= schema["maxItems"])
        for item in obj:
            _validate(item, schema["items"])
    elif kind == "string":
        require(isinstance(obj, str) and schema.get("minLength", 0) <= len(obj) <= schema.get("maxLength", 4096)
                and ("enum" not in schema or obj in schema["enum"])
                and ("pattern" not in schema or re.fullmatch(schema["pattern"], obj)))
        require(not any(unicodedata.category(c) in ("Cc", "Cs") for c in obj))
    elif kind == "integer":
        require(type(obj) is int and schema["minimum"] <= obj <= schema["maximum"])
    elif kind == "boolean":
        require(type(obj) is bool)


def _associate(client, args):
    roots = _roots()
    order = _label(args["order"])
    pairs = {(_root(e["root"], roots), _label(e["project"])) for e in args["members"]}
    with _database(True) as db:
        now = time.time()
        for root, project in pairs:
            change = db.execute("""UPDATE projects SET order_id=?,updated=?
                                   WHERE client=? AND root=? AND project=?""",
                                (order, now, client, root, project))
            require(change.rowcount == 1, "仅能关联本客户端已登记且仍授权的项目")
    return {"order": order, "linked": len(pairs)}


def _query(client, name, args):
    roots = _roots()
    review = name == "review_order"
    projects = name == "list_projects"
    if review:
        require("order" in args or "project" in args, "请指定要核对的订单号或项目名")
    clauses = ["p.client=?"]
    values = [client]
    if "root" in args:
        clauses.append("p.root=?")
        values.append(_root(args["root"], roots))
    else:
        clauses.append("p.root IN (" + ",".join("?" for _ in roots) + ")")
        values += roots
    for arg, field in (("project", "p.project"), ("order", "p.order_id"), ("role", "a.role")):
        if arg in args:
            clauses.append(field + "=?")
            values.append(_label(args[arg]))
    limit, offset = args.get("limit", 50), args.get("offset", 0)
    sql = _SELECT
    if projects:
        sql = """SELECT p.root,p.project,p.order_id AS "order",p.updated,
                 (SELECT COUNT(*) FROM artifacts a WHERE a.client=p.client AND a.root=p.root
                 AND a.project=p.project) AS registered FROM projects p"""
    sql += " WHERE " + " AND ".join(clauses)
    sql += " ORDER BY p.updated DESC,p.root,p.project" if projects else " ORDER BY a.updated DESC,a.path"
    # Cursor positions count registered rows. A missing, revoked, linked or hidden
    # file is filtered before putting any path in the response.
    sql += " LIMIT ? OFFSET ?"
    with _database() as db:
        rows = db.execute(sql, values + [limit + 1, offset]).fetchall() if db else []
    page = []
    for record in rows[:limit]:
        item = dict(record) if projects else _live(record, roots)
        if item:
            page.append(item)
    result = {"projects" if projects else "artifacts": page,
              "next_offset": offset + limit if len(rows) > limit else None}
    if review:
        counts = {role: sum(1 for entry in page if entry["role"] == role) for role in ROLES}
        result.update({"page_role_counts": counts, "page_bytes": sum(e["bytes"] for e in page),
                       "needs_user_confirmation": True,
                       "checklist": ["核对各来源项目与交付版本", "保留原件、依赖及选定成果",
                                     "逐份核对未分类文件与过程稿", "由用户在扫地机器人确认是否已结单"]})
    return result


def call_tool(client, name, args):
    require(client in CLIENTS and isinstance(name, str) and name in _TOOLS, "工具不存在")
    require(name not in _CHAT_TOOLS, "需要已初始化的 MCP 会话")
    _validate(args, _TOOLS[name][1])
    if name in ("register_project", "register_artifacts"):
        value = register(client, args.get("root", ""), args.get("project", ""), args.get("items", []),
                         source="mcp", order=args.get("order", ""))
        if name == "register_project":
            return {"project": args["project"], "registered": True}
        return value
    if name == "link_order":
        return _associate(client, args)
    if name == "get_status":
        data = _config("status.json", {})
        require(isinstance(data, dict), "本机状态文件无效")
        status = {key: data[key] for key in STATUS if type(data.get(key)) in (float, int)
                  and 0 <= data[key] <= 2 ** 63 and math.isfinite(data[key])}
        return status or {"available": False, "message": "请先在本机打开扫地机器人并刷新扫描。"}
    return _query(client, name, args)


def _dump(obj):
    return json.dumps(obj, ensure_ascii=False, allow_nan=False, separators=(",", ":"))


def _error(rid, code, message):
    return {"jsonrpc": "2.0", "id": rid, "error": {"code": code, "message": message}}


def _unique(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError("Duplicate JSON key")
    return obj


def _load(line):
    return json.loads(line.decode("utf-8"), parse_constant=_bad_number, object_pairs_hook=_unique)


def _remaining(deadline):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError
    return remaining


def _peer_uid(sock):
    if DARWIN:
        uid, gid = ctypes.c_uint(), ctypes.c_uint()
        if ctypes.CDLL(None).getpeereid(sock.fileno(), ctypes.byref(uid), ctypes.byref(gid)) != 0:
            raise Invalid("无法核实扫地机器人服务的用户")
        return uid.value
    import struct
    return struct.unpack("3i", sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[1]


class _AwaitingPrompt(Invalid):
    """The native app has not observed a matching human prompt yet."""


def _app(request):
    """One request per connection. Never retry an ambiguous commit."""
    data = (_dump(request) + "\n").encode("utf-8")
    require(len(data) <= 64 * 1024, "请求过长，请缩小选择范围")
    # Hook handlers have a short host deadline. They never initiate a scan or move.
    quick = request["command"] in ("bind_prompt", "authorize_prompt", "cancel_cleanup")
    deadline = time.monotonic() + (2 if quick else APP_TIMEOUT)
    sent = False
    try:
        home = _home()
        path = home / "chat.sock"
        folder, endpoint = os.lstat(home), os.lstat(path)
        require(stat.S_ISDIR(folder.st_mode) and stat.S_IMODE(folder.st_mode) == 0o700
                and os.path.realpath(home) == str(home) and stat.S_ISSOCK(endpoint.st_mode)
                and stat.S_IMODE(endpoint.st_mode) == 0o600 and endpoint.st_nlink == 1
                and folder.st_uid == endpoint.st_uid == os.geteuid(), "本机清理服务权限异常")
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(min(2, _remaining(deadline)))
            sock.connect(str(path))
            require(_peer_uid(sock) == os.geteuid() and os.path.samestat(endpoint, os.lstat(path)),
                    "无法核实本机清理服务")
            sock.settimeout(min(2, _remaining(deadline)))
            sock.sendall(data)
            sent = True
            raw = bytearray()
            while b"\n" not in raw:
                sock.settimeout(_remaining(deadline))
                chunk = sock.recv(65536)
                if not chunk or len(raw) + len(chunk) > MAX_LINE:
                    raise ValueError
                raw.extend(chunk)
        if raw.count(b"\n") != 1 or not raw.endswith(b"\n"):
            raise ValueError
        result = _load(raw)
        if not isinstance(result, dict) or type(result.get("ok")) is not bool:
            raise ValueError
        # Do not expose private transport fields even on errors or unexpected replies.
        proof = result.pop("proof", None)
        public = _dump(result)
        if '"proof":' in public or request["session"] in public or any(
                isinstance(p, str) and p and p in public for p in (proof, request.get("proof"))):
            raise ValueError
        if not result["ok"]:
            reason = result.get("error")
            if result.get("code") == "awaiting_prompt":
                raise _AwaitingPrompt(reason if isinstance(reason, str) else "等待用户在原对话中确认，未执行。")
            raise Invalid(reason if isinstance(reason, str) and reason else "本机应用拒绝了请求")
        return result, proof
    except Invalid:
        raise
    except (OSError, ValueError, OverflowError, RecursionError):
        if sent and request["command"] == "commit_cleanup":
            raise Invalid("未收到可靠的执行结果，请调用 cleanup_status 核实状态，切勿重复提交。") from None
        raise Invalid("无法连接本机清理服务或响应无效，请先打开并检查扫地机器人。") from None


class _Cancelled(Exception):
    """The MCP client cancelled the outer tools/call."""


class _Stdio:
    """One bounded, unbuffered reader for both MCP calls and in-call responses."""
    def __init__(self, fd, output):
        self.fd, self.output = fd, output
        self.buffer = bytearray()
        self.skipping = False

    def read(self, deadline=None):
        while True:
            if deadline is not None:
                _remaining(deadline)
            index = self.buffer.find(b"\n")
            if index >= 0:
                line = self.buffer[:index + 1]
                del self.buffer[:index + 1]
                if self.skipping or len(line) > MAX_LINE:
                    self.skipping = False
                    raise Invalid("Request too large")
                if line.strip():
                    return _load(line)
                continue
            if len(self.buffer) > MAX_LINE:
                self.buffer.clear()
                self.skipping = True
            if deadline is not None and not select.select([self.fd], [], [], _remaining(deadline))[0]:
                raise TimeoutError
            chunk = os.read(self.fd, 65536)
            if not chunk:
                if deadline is None and self.buffer:
                    self.buffer.extend(b"\n")
                    continue
                raise EOFError
            self.buffer.extend(chunk)

    def write(self, msg):
        self.output.write(_dump(msg).encode("utf-8", errors="backslashreplace") + b"\n")
        self.output.flush()

    def confirm(self, parent, summary, timeout):
        deadline = time.monotonic() + timeout
        rid = "sweeper-" + secrets.token_hex(16)
        schema = {"type": "object", "required": ["approved"], "properties": {
            "approved": {"type": "boolean", "title": "已核对以上全部内容，确认执行", "default": False}}}
        # Omitting mode selects form mode on both supported elicitation versions.
        self.write({"jsonrpc": "2.0", "id": rid, "method": "elicitation/create",
                    "params": {"message": summary, "requestedSchema": schema}})
        try:
            while True:
                msg = self.read(deadline)
                if not isinstance(msg, dict) or msg.get("jsonrpc") != "2.0":
                    raise ValueError
                if "method" not in msg:
                    if msg.get("id") != rid or set(msg) != {"jsonrpc", "id", "result"}:
                        raise ValueError
                    result = msg["result"]
                    if not isinstance(result, dict) or set(result) - {"action", "content", "_meta"}:
                        raise ValueError
                    content = result.get("content")
                    require(result.get("action") == "accept" and isinstance(content, dict)
                            and set(content) == {"approved"} and content["approved"] is True,
                            "用户未明确同意，未执行。")
                    return
                # Never dispatch a nested tool call or a new initialize while awaiting the user.
                if "id" in msg:
                    other = msg["id"]
                    if type(other) not in (str, int) or other in (parent, rid) or (
                            isinstance(other, str) and len(other) > 256):
                        raise ValueError
                    self.write({"jsonrpc": "2.0", "id": other, "result": {}} if msg["method"] == "ping"
                               else _error(other, -32000, "正在等待用户确认，请稍后重试。"))
                elif msg["method"] == "notifications/cancelled" and isinstance(msg.get("params"), dict):
                    cancelled = msg["params"].get("requestId")
                    if type(cancelled) is type(parent) and cancelled == parent:
                        raise _Cancelled
                    if cancelled == rid:
                        raise Invalid("用户已取消确认，未执行。")
        except Invalid:
            raise
        except (TimeoutError, _Cancelled) as exc:
            self.write({"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": rid}})
            if isinstance(exc, _Cancelled):
                raise
            raise Invalid("等待用户确认超时，未执行。") from None
        except (EOFError, OSError, ValueError, OverflowError, RecursionError):
            raise Invalid("未收到有效的本机确认，未执行。") from None


class Server:
    def __init__(self, client, wire=None):
        require(client in CLIENTS)
        self.client = client
        self.wire = wire
        self.version = None
        self.form = False
        self.session = secrets.token_hex(16)
        self.plans = {}

    def _send(self, command, args, **fields):
        return _app({"client": self.client, "session": self.session, "command": command, "args": args, **fields})

    def _prepare(self, args):
        fields = set(args) - {"action"}
        action = args["action"]
        if action in ("trash", "isolate"):
            require(fields == {"project_ids"} or (fields == {"all_closed"} and args["all_closed"]),
                    "整单操作须指定 project_ids 或明确选择 all_closed=true。")
        else:
            expected = {"retain": {"project_ids", "keep_ids"}, "restore": {"batch_ids"}, "cache": {"product"}}
            require(fields == expected[action], "计划参数与操作不匹配。")
        for key in fields:
            if isinstance(args[key], list):
                require(len(args[key]) == len(set(args[key])), "选择中含重复项。")
        result, proof = self._send("prepare_cleanup", args, mode="form" if self.form else "prompt")
        plan = result.get("plan_id")
        # The app supersedes this session's previous plan on a successful prepare.
        self.plans.clear()
        _validate(plan, _PLAN_ID)
        summary = result.get("summary")
        expiry = result.get("expires_at")
        require(isinstance(proof, str) and re.fullmatch("[a-f0-9]{64}", proof)
                and isinstance(summary, str) and summary.strip() and len(summary.encode("utf-8")) <= 24000
                and type(expiry) is int and time.time() < expiry <= 2**63 - 1, "本机清理计划无效或已过期。")
        if self.form:
            result["next_step"] = "直接调用 confirm_cleanup，由宿主表单展示完整清单并请求一次确认，无需另行询问。"
        else:
            text = result.get("confirmation_text")
            require(isinstance(text, str) and text and text == text.strip() and len(text.splitlines()) == 1,
                    "缺少本机确认口令，未执行。")
            result["next_step"] = ("原样完整展示 summary 和 confirmation_text，请用户核对清单后在原对话逐字发送该行一次。"
                                   "收到后只传 plan_id 调用 confirm_cleanup，不得代发或另行询问。")
        self.plans[plan] = (proof, summary, expiry)
        return result

    def _chat(self, rid, name, args):
        _validate(args, _CHAT_TOOLS[name][1])
        self.plans = {k: v for k, v in self.plans.items() if v[2] > time.time()}
        if name == "prepare_cleanup":
            return self._prepare(args)
        if name not in ("confirm_cleanup", "cancel_cleanup"):
            return self._send(name, args)[0]
        plan = args["plan_id"]
        require(plan in self.plans, "当前会话无此待确认计划，可能已过期或已处理。")
        pending = self.plans.pop(plan)
        if name == "cancel_cleanup":
            return self._send(name, args)[0]
        proof, summary, expiry = pending
        if self.form:
            try:
                require(self.wire is not None, "未连接确认表单，未执行。")
                self.wire.confirm(rid, summary, min(FORM_TIMEOUT, expiry - time.time()))
                require(expiry > time.time(), "计划已过期，未执行。")
            except (Invalid, OSError, _Cancelled):
                with contextlib.suppress(Invalid):
                    self._send("cancel_cleanup", args)
                raise
        try:
            return self._send("commit_cleanup", args, proof=proof)[0]
        except _AwaitingPrompt:
            if not self.form and expiry > time.time():
                self.plans[plan] = pending
            raise

    def _dispatch(self, rid, method, params):
        if method == "ping":
            return {}
        if method == "initialize":
            require(self.version is None, "会话已初始化")
            requested = params.get("protocolVersion")
            require(isinstance(requested, str), "请提供协议版本")
            version = requested if requested in VERSIONS else VERSIONS[-1]
            with _database(True) as db:
                db.execute("""INSERT INTO connections VALUES(?,?) ON CONFLICT(client)
                              DO UPDATE SET touched=excluded.touched""", (self.client, time.time()))
            self.version = version
            caps = params.get("capabilities")
            elicitation = caps.get("elicitation") if isinstance(caps, dict) else None
            self.form = version in VERSIONS[2:] and isinstance(elicitation, dict) and (
                not elicitation or isinstance(elicitation.get("form"), dict))
            return {"protocolVersion": version, "capabilities": {"tools": {"listChanged": False}},
                    "serverInfo": {"name": "sweeper", "version": "2.1.0"}, "instructions": INSTRUCTIONS}
        require(self.version, "请先完成初始化")
        if method == "tools/list":
            require(not params.get("cursor"), "分页位置无效")
            entries = []
            for n, (doc, schema) in _TOOLS.items():
                entry = {"name": n, "description": doc, "inputSchema": schema}
                if n in _CHAT_TOOLS and self.version != VERSIONS[0]:
                    entry["annotations"] = {"readOnlyHint": n.startswith("list_") or n == "cleanup_status",
                                            "destructiveHint": n == "confirm_cleanup", "openWorldHint": False}
                entries.append(entry)
            return {"tools": entries}
        if method == "tools/call":
            name = params.get("name")
            require(isinstance(name, str) and name in _TOOLS, "工具不存在")
            require(set(params).issubset({"name", "arguments", "_meta"}), "未知工具参数")
            try:
                args = params.get("arguments", {})
                result = self._chat(rid, name, args) if name in _CHAT_TOOLS else call_tool(self.client, name, args)
                failure = bool(name == "register_artifacts" and result["rejected"] and not result["registered"])
            except _AwaitingPrompt as exc:
                result, failure = {"error": str(exc), "code": "awaiting_prompt"}, True
            except Invalid as exc:
                result, failure = {"error": str(exc)}, True
            except (sqlite3.Error, OSError, ValueError, OverflowError, RecursionError):
                result, failure = {"error": "本机登记服务暂不可用，请核对授权目录及登记库。"}, True
            answer = {"content": [{"type": "text", "text": _dump(result)}], "isError": failure}
            if self.version in VERSIONS[2:]:
                answer["structuredContent"] = result
            return answer
        raise KeyError

    def request(self, msg):
        if not isinstance(msg, dict) or msg.get("jsonrpc") != "2.0" or not isinstance(msg.get("method"), str):
            return _error(None, -32600, "Invalid Request")
        if "id" not in msg:
            return None
        rid = msg["id"]
        if type(rid) not in (int, str) or (isinstance(rid, str) and len(rid) > 256):
            return _error(None, -32600, "Invalid Request")
        params = msg.get("params", {})
        if not isinstance(params, dict):
            return _error(rid, -32602, "Invalid params")
        try:
            result = self._dispatch(rid, msg["method"], params)
            return {"jsonrpc": "2.0", "id": rid, "result": result}
        except _Cancelled:
            return None
        except Invalid as exc:
            return _error(rid, -32602, str(exc))
        except KeyError:
            return _error(rid, -32601, "Method not found")
        except Exception:
            return _error(rid, -32603, "本机登记服务不可用")


def _bad_number(_):
    raise ValueError("Non-finite number")


def serve(client):
    wire = _Stdio(sys.stdin.fileno(), sys.stdout.buffer)
    server = Server(client, wire)
    while True:
        try:
            message = wire.read()
            if isinstance(message, list) and 0 < len(message) <= 16 and server.version not in VERSIONS[2:]:
                reply = [response for response in (server.request(m) for m in message) if response is not None] or None
            elif isinstance(message, dict) and "method" not in message and ("result" in message or "error" in message):
                # Stale elicitation responses are never dispatched as calls.
                continue
            else:
                reply = server.request(message)
        except EOFError:
            break
        except Invalid:
            reply = _error(None, -32600, "Request too large")
        except (ValueError, RecursionError, OverflowError):
            reply = _error(None, -32700, "Parse error")
        if reply is not None:
            wire.write(reply)


def main():
    parser = argparse.ArgumentParser(description="扫地机器人本地登记和清理服务")
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--client", choices=CLIENTS)
    group.add_argument("--snapshot", action="store_true")
    args = parser.parse_args()
    if args.snapshot:
        try:
            data = snapshot()
        except (sqlite3.Error, OSError, ValueError, OverflowError, RecursionError):
            sys.stderr.write("未能读取本机登记快照。\n")
            return 1
        sys.stdout.buffer.write(_dump(data).encode("utf-8") + b"\n")
    else:
        try:
            serve(args.client)
        except BrokenPipeError:
            pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
