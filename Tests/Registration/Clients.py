"""Offline integration of the installed commands, isolated to disposable home + files."""
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import shlex
import subprocess
import tempfile
import tomllib

here=Path(__file__).resolve().parents[2]
spec=importlib.util.spec_from_file_location("installer", here/"Tools/接入助手.py")
module=importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
def load(path):
    return (tomllib if path.suffix==".toml" else json).loads(path.read_text())
def create(home, root):
    for client,files in module.TARGETS.items():
        mcp, hook = [home/p for p in files]
        for p in (mcp,hook):p.parent.mkdir(exist_ok=True,parents=True)
        if client=="codex":mcp.write_text('[mcp_servers.keep]\ncommand = "test"\n[hooks.state."old"]\nenabled=true\n')
        else:mcp.write_text(json.dumps({"other":{"mcpServers":{}},"mcpServers":{"keep":{"command":"test"}}}))
        hook.write_text(json.dumps({"existing":{"Stop":[]}} if client=="antigravity" else {"hooks":{"Stop":[{"hooks":[{"type":"command","command":"true"}]}]}}))
    plist=home/"Library/Preferences/local.yixing.Sweeper.plist"
    plist.parent.mkdir(parents=True)
    plist.write_bytes(plistlib.dumps({"enabledRoots":[str(root)]}))

def event(client,what,root,target):
    if client=="codex":
        return dict(cwd=str(root),session_id="111",tool_name="apply_patch",tool_use_id="ID1",
             tool_input={"command":"*** Begin Patch\n*** Add File: "+str(target)+"\n+demo\n*** End Patch"})
    if client=="claude":
        return dict(cwd=str(root),session_id="222",tool_name="Write",tool_use_id="ID2",tool_input={"file_path":str(target),"content":"not recorded"})
    return dict(conversationId="333",workspacePaths=[str(root)],stepIdx=1,
                toolCall={"name":"write_file","args":{"Path":str(target)},"id":"ID3"})

def hook_cmd(client,hooks,phase):
    item = (hooks["sweeper"] if client=="antigravity" else hooks["hooks"])[phase][-1]
    return shlex.split((item["hooks"][0] if "hooks" in item else item)["command"])

def test():
    with tempfile.TemporaryDirectory(prefix="三端配置 ") as temp:
        home=Path(temp).resolve()
        root=home/"工作区"
        root.mkdir()
        create(home,root)
        base=home/"Library/Application Support/扫地机器人"
        env=dict(os.environ,SWEEPER_HOME=str(base))
        old={p:load(home/p) for pair in module.TARGETS.values() for p in pair}
        module.install(home)
        first={p:(home/p).read_bytes() for p in old}
        module.install(home)
        assert all((home/p).read_bytes()==first[p] for p in old)
        for client,(mcp,hook) in module.TARGETS.items():
            config=load(home/mcp)
            server=config["mcp_servers" if client=="codex" else "mcpServers"]["sweeper"]
            target=root/"output"/"三端测试"/(client+".pdf")
            target.parent.mkdir(parents=True,exist_ok=True)
            for phase in module.events_for(client):
                if phase=="PostToolUse":target.write_bytes(b"sample")
                result=subprocess.run(hook_cmd(client,load(home/hook),phase),cwd=root,input=json.dumps(event(client,phase,root,target)).encode(),capture_output=True,env=env,timeout=10)
                assert result.returncode==0 and not result.stdout and not result.stderr, (client,phase,result.stderr[:128])
            events=[
                dict(id=1,method="initialize",params={"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"fixture","version":"1"}}),
                dict(method="notifications/initialized"),dict(id=2,method="tools/list"),
                dict(id=3,method="tools/call",params={"name":"list_artifacts","arguments":{}})]
            data="".join(json.dumps(dict(item,jsonrpc="2.0"))+"\n" for item in events)
            response=subprocess.run([server["command"],*server["args"]],input=data,text=True,capture_output=True,env=env,timeout=10,check=True)
            records=[json.loads(line) for line in response.stdout.splitlines()]
            assert len(records)==3 and all('result' in x for x in records)
            tools = {entry["name"] for entry in records[1]["result"]["tools"]}
            assert {"refresh_cleanup_index","list_cleanup_projects","list_project_files","list_recovery_batches","prepare_cleanup","confirm_cleanup","cancel_cleanup","cleanup_status"} <= tools
            assert "commit_cleanup" not in tools and len(tools)==15
            assert target.name in str(records[-1]) and not records[-1]["result"].get("isError"),(client,records[-1])
            print("PASS",client,"installed hook → MCP query")
        snap=json.loads(subprocess.check_output(["/usr/bin/python3","-B",base/"sweeper.py","--snapshot"],env=env))
        assert snap['total']==3 and len(snap['connections'])==3
        assert all(r["source"]=="hook" for r in snap["artifacts"])
        module.install(home,remove=True)
        assert all(load(home/p)==raw for p,raw in old.items())
        print("PASS reinstallation, metadata-only registration, removing only this integration")
if __name__=="__main__": test()
