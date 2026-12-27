"""No real prompts, app, user profile, or filesystem calls."""
import json
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Bridge"))
import hooks


class Confirmation(unittest.TestCase):
    def test_clients(self):
        phrase = "确认清理 AABB1122CCDD"
        plan = {"ok": True, "executed": False, "confirmation_text": phrase,
                "plan_id": "01234567-abcd-1111-aabb-abcdefabcdef"}
        for client in hooks.CLIENTS:
            ag = client == "antigravity"
            convo = "conversationId" if ag else "session_id"
            event = "hookEventName" if ag else "hook_event_name"
            entry = "lastUserInput" if ag else "prompt"
            transcript = {convo: "temporary", event: "PostToolUse"}
            if ag:
                transcript.update(toolCall={"name":"mcp_sweeper_prepare_cleanup"},result=json.dumps(plan))
            else:
                transcript.update(tool_name="mcp__sweeper__prepare_cleanup",
                                  tool_response={"content":[{"type":"text","text":json.dumps(plan)}]})
            calls = []
            def send(stage, payload):
                hooks.confirmation_event(client,stage,payload,calls.append)
            send("after",transcript)
            self.assertEqual(len(calls),1)
            self.assertEqual(calls[0]["args"]["plan_id"],plan["plan_id"])
            prompt = {convo:"temporary",event: "PreInvocation" if ag else "UserPromptSubmit"}
            for unsafe in ["确认", "确认清理", "撤销"+phrase, phrase+"\n", phrase+" 其他", "“"+phrase+"”", True]:
                send("confirm",{**prompt,entry:unsafe})
            send("after",{**transcript,"tool_name":"Bash","toolCall":{"name":"run_command"}})
            send("confirm",{**prompt,event:"PostToolUse",entry:phrase})
            self.assertEqual(len(calls),1)
            send("confirm",{**prompt,entry:phrase})
            self.assertEqual(calls[-1]["command"],"authorize_prompt")
            self.assertEqual(calls[-1]["session"],calls[0]["session"])
            self.assertNotIn("temporary",str(calls))
            send("confirm",{**prompt,entry:phrase,convo:"different"})
            self.assertNotEqual(calls[-1]["session"],calls[0]["session"])
