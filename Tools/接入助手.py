#!/usr/bin/env python3
"""Install or remove only the Sweeper integration. No prompts, grants, or existing trust records are edited."""
import argparse
import ast
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import stat
import sys
import tempfile
import tomllib

NAME = "sweeper"
PYTHON = "/usr/bin/python3"
FLAGS = ["-E", "-s", "-S", "-B"]
EVENTS = {"SessionStart":"start", "PreToolUse":"before", "PostToolUse":"after", "Stop":"stop"}
TARGETS = {
    "codex": (".codex/config.toml",".codex/hooks.json"),
    "claude": (".claude.json",".claude/settings.json"),
    "antigravity": (".gemini/config/mcp_config.json",".gemini/config/hooks.json")
}
START = "# Sweeper MCP begin"
END = "# Sweeper MCP end"

def json_text(data):
    return json.dumps(data, indent=2, ensure_ascii=False, allow_nan=False)

def section(text, data, key):
    """Replace just one top-level object, preserving other values byte-for-byte."""
    before = json.loads(text)
    if before == data:
        return text
    if key in before:
        decoder = json.JSONDecoder()
        pos = text.index("{") + 1
        while True:
            while text[pos] in " \n\t\r,": pos+=1
            field,pos = decoder.raw_decode(text,pos)
            pos = text.index(":", pos)+1
            while text[pos] in " \n\t\r":pos+=1
            _,end = decoder.raw_decode(text,pos)
            if field == key:
                replacement = json_text(data[key]).replace("\n","\n  ")
                result = text[:pos]+replacement+text[end:]
                if json.loads(result) != data: raise ValueError("JSON 校验失败")
                return result
            pos=end
    return json_text(data)+"\n"

def server(base, client):
    item = {"command":PYTHON, "args":FLAGS+[str(base/"sweeper.py"),"--client",client]}
    if client == "claude":item["type"] = "stdio"
    return item

def events_for(client):
    return {**EVENTS, ("PreInvocation" if client=="antigravity" else "UserPromptSubmit"): "confirm"}

def hook(base, client,event):
    cmd = shlex.join([PYTHON,*FLAGS,str(base/"hooks.py"),"--client",client,"--event",events_for(client)[event]])
    item = {"type":"command","command":cmd,"timeout":5}
    if event in ("PreToolUse","PostToolUse"):return {"matcher":".*","hooks":[item]}
    if client == "antigravity":return item
    return {"hooks":[item]}

def patch_mcp(text,client,base,remove):
    value = server(base,client)
    if client == "codex":
        conf = tomllib.loads(text)
        current = conf.get("mcp_servers",{}).get(NAME)
        if current is not None and current != value: raise ValueError("已存在其他同名 Codex MCP，未覆盖")
        if remove:
            patched = re.sub(r"(?ms)^"+re.escape(START)+r"\n.*?^"+re.escape(END)+r"\n?", "", text)
            if current is not None: del conf["mcp_servers"][NAME]
        elif current is None:
            block = f"[mcp_servers.{NAME}]\n" + "".join(f"{k} = {json.dumps(v,ensure_ascii=False)}\n" for k,v in value.items())
            patched = text.rstrip("\n")+"\n\n"+START+"\n"+block+END+"\n"
            conf.setdefault("mcp_servers",{})[NAME]=value
        else:return text
        if tomllib.loads(patched)!=conf: raise ValueError("TOML 发布校验失败")
        return patched
    config = json.loads(text)
    servers = config.setdefault("mcpServers",{})
    if NAME in servers and servers[NAME]!=value: raise ValueError("已存在其他同名 MCP，未覆盖")
    if remove:servers.pop(NAME,None)
    else:servers[NAME]=value
    return section(text,config,"mcpServers")

def patch_hooks(text,client,base,remove):
    obj = json.loads(text)
    if client=="antigravity":
        legacy={"enabled":True,**{ev:[hook(base,client,ev)] for ev in EVENTS}}
        group={"enabled":True,**{ev:[hook(base,client,ev)] for ev in events_for(client)}}
        if NAME in obj and obj[NAME] not in (legacy, group): raise ValueError("已有其他同名 Antigravity 钩子，未覆盖")
        if remove:obj.pop(NAME,None)
        else:obj[NAME]=group
        return (json_text(obj)+"\n") if obj!=json.loads(text) else text
    hooks = obj.setdefault("hooks",{})
    for ev in events_for(client):
        item=hook(base,client,ev)
        events=hooks.setdefault(ev,[])
        if remove:
            if item in events:events.remove(item)
            if not events:hooks.pop(ev,None)
        elif item not in events:
            if any(str(base/"hooks.py") in str(x) for x in events):
                raise ValueError("已有不同版本的扫地机器人钩子，未覆盖")
            # Append, preserving the index + hash of each existing Codex hook.
            events.append(item)
    return section(text,obj,"hooks")

def existing(path):
    if path.is_symlink():raise ValueError("配置为符号链接，未覆盖 "+str(path))
    if not path.exists():return None
    st=path.stat()
    if not stat.S_ISREG(st.st_mode) or st.st_uid!=os.getuid() or st.st_nlink!=1:
        raise ValueError("配置归属异常 "+str(path))
    return path.read_bytes()

def replace(path,old,new):
    if old==new:return
    path.parent.mkdir(mode=0o700,parents=True,exist_ok=True)
    fd,name=tempfile.mkstemp(dir=path.parent,prefix=".sweeper.")
    try:
        with os.fdopen(fd,"wb") as dst:
            dst.write(new);dst.flush();os.fsync(dst.fileno())
        if existing(path)!=old: raise RuntimeError("配置正在更新，请重试 "+str(path))
        os.replace(name,path)
    finally:
        if os.path.exists(name):os.unlink(name)

def install(home, remove=False, check=False):
    base = home/"Library/Application Support/扫地机器人"
    if base.is_symlink() or (base.exists() and base.stat().st_uid!=os.getuid()):raise ValueError("登记目录归属异常")
    changes=[]
    if not remove:
        src=Path(__file__).resolve().parents[1]/"Bridge"
        for name in ("sweeper.py","hooks.py"):
            body=existing(src/name)
            if not body: raise ValueError(name+" 缺失")
            ast.parse(body,feature_version=(3,9))
            changes.append((base/name,existing(base/name),body))
        plist=home/"Library/Preferences/local.yixing.Sweeper.plist"
        prev=existing(base/"roots.json")
        if plist.is_file():
            prefs=plistlib.loads(plist.read_bytes())
            if "enabledRoots" in prefs:
                roots=prefs["enabledRoots"]
                if not isinstance(roots,list) or not all(isinstance(x,str) and x.startswith("/") for x in roots):
                    raise ValueError("工作区列表格式异常")
                # Swift writes compact JSON with escaped slashes. Do not rewrite an equivalent allowlist.
                if prev is None or json.loads(prev) != roots:
                    changes.append((base/"roots.json",prev,(json_text(roots)+"\n").encode()))
        if not any(p==base/"roots.json" for p,_,_ in changes) and prev is None:
            changes.append((base/"roots.json",None,b"[]\n"))
    for client,paths in TARGETS.items():
        for patch,rel in zip([patch_mcp,patch_hooks],paths):
            file=home/rel
            old=existing(file)
            if remove and old is None:continue
            default="" if rel.endswith("toml") else "{}"
            new=patch(old.decode() if old is not None else default,client,base,remove)
            changes.append((file,old,new.encode()))
    print("配置差异", [str(p.relative_to(home)) for p,a,b in changes if a!=b])
    if check:return
    done=[]
    try:
        for path,old,new in changes:
            if old==new:continue
            replace(path,old,new)
            done.append((path,old,new))
        for path,_,new in changes:
            if existing(path)!=new:raise RuntimeError("写后复核失败 "+str(path))
    except Exception:
        for path,old,new in reversed(done):
            if existing(path)!=new:continue
            if old is None:path.unlink()
            else:replace(path,new,old)
        raise
    print("已移除本服务注册，登记记录保留" if remove else "三个客户端的 MCP 与事件配置已核验")

if __name__=="__main__":
    args=argparse.ArgumentParser()
    args.add_argument("--remove",action="store_true")
    args.add_argument("--check",action="store_true")
    opt=args.parse_args()
    install(Path.home(),opt.remove,opt.check)
