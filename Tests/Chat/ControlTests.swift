import Foundation

@MainActor
enum ControlTests {
    static func run() async throws {
        typealias Payload = [String: Any]
        let fm = FileManager.default
        let root = WorkspaceScanner.canonicalRoot(fm.temporaryDirectory)!.appendingPathComponent("会话" + UUID().uuidString, isDirectory: true)
        let domain = "ChatTests." + UUID().uuidString
        let prefs = UserDefaults(suiteName: domain)!
        let model = Workspace(preferences: prefs, suggest: false)
        let control = model.chat
        defer {
            control.stop()
            try? fm.removeItem(at: root)
            prefs.removePersistentDomain(forName: domain)
        }
        let first = root.appendingPathComponent("甲项目/终稿.psd")
        let second = root.appendingPathComponent("乙项目/图纸.pdf")
        let pending = root.appendingPathComponent("未结单/原件.pdf")
        for url in [first, second, pending] {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(url.lastPathComponent.utf8).write(to: url)
        }
        model.add([root])
        precondition(!control.connected)
        let owner = String(repeating: "a", count: 32)
        let thread = String(repeating: "b", count: 32)
        let stranger = String(repeating: "c", count: 32)

        @discardableResult
        func call(_ command: String, _ args: Payload = [:], client: String = "codex", session: String? = nil,
                  extra: Payload = [:], ok: Bool = true) async throws -> Payload {
            var input: Payload = ["command": command, "args": args, "session": session ?? owner, "client": client]
            for (key, value) in extra { input[key] = value }
            let raw = try JSONSerialization.data(withJSONObject: input)
            let reply = await control.handle(raw, model: model)
            guard let value = try JSONSerialization.jsonObject(with: reply) as? Payload, value["ok"] as? Bool == ok else {
                throw ProjectFailure("临时会话 \(command) 返回异常，" + String(decoding: reply, as: UTF8.self))
            }
            return value
        }

        func waitFor(_ test: () -> Bool) async throws {
            for _ in 0..<500 {
                if test() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw ProjectFailure("临时会话等待扫描或回收记录超时。")
        }

        func refresh() async throws {
            try await call("refresh_cleanup_index")
            try await waitFor { !model.scanning }
            precondition(model.inventory != nil && model.errorMessage == nil)
        }

        func closeInApp() {
            for row in model.orders where row.name != "未结单" { model.setPhase(.closed, for: row) }
        }

        let mode: Payload = ["mode": "prompt"]
        let isolate: Payload = ["action": "isolate", "all_closed": true]
        let initial = try await call("list_cleanup_projects")
        precondition(initial["status"] as? String == "needs_scan")
        try await refresh()
        let found = try await call("list_cleanup_projects", ["query": "项目", "phase": "pending", "min_bytes": 1])
        let rows = found["projects"] as! [Payload]
        precondition(rows.count == 2)
        let ids = rows.map { $0["project_id"] as! String }
        try await call("prepare_cleanup", ["action": "isolate", "project_ids": ids], extra: mode, ok: false)
        try await call("list_project_files", ["project_id": first.path], ok: false)
        try await call("prepare_cleanup", ["action": "isolate", "paths": [root.path]], extra: mode, ok: false)
        try await call("prepare_cleanup", ["action": "isolate", "project_ids": ids, "close": true], extra: mode, ok: false)
        precondition(model.orders.allSatisfy { model.phase($0) == .pending })
        closeInApp()

        let cancelled = try await call("prepare_cleanup", isolate, extra: mode)
        let cancelledID: Payload = ["plan_id": cancelled["plan_id"] as! String]
        try await call("cancel_cleanup", cancelledID, session: stranger, ok: false)
        try await call("cancel_cleanup", cancelledID)
        try await call("commit_cleanup", cancelledID, extra: ["proof": cancelled["proof"] as! String], ok: false)
        precondition(!control.hasPlans)

        // Alter the later source after confirming the selection. No earlier move may run.
        let stale = try await call("prepare_cleanup", ["action": "isolate", "project_ids": ids], extra: ["mode": "form"])
        let staleID: Payload = ["plan_id": stale["plan_id"] as! String]
        let staleProof: Payload = ["proof": stale["proof"] as! String]
        let last = rows.last!["name"] as! String
        let changed = last == "甲项目" ? first : second
        try Data("复核后改稿".utf8).write(to: changed)
        try await call("commit_cleanup", staleID, extra: staleProof, ok: false)
        try await call("commit_cleanup", staleID, extra: staleProof, ok: false)
        let failure = try await call("cleanup_status", staleID)
        precondition(failure["status"] as? String == "failed" && [first, second].allSatisfy { fm.fileExists(atPath: $0.path) })
        try await refresh()
        precondition(model.orders.first(where: { $0.name == last }).map { model.phase($0) } == .pending)
        closeInApp()

        let plan = try await call("prepare_cleanup", isolate, extra: mode)
        let id: Payload = ["plan_id": plan["plan_id"] as! String]
        let proof: Payload = ["proof": plan["proof"] as! String]
        let phrase: Payload = ["confirmation_text": plan["confirmation_text"] as! String]
        let summary = plan["summary"] as! String
        precondition(plan["executed"] as? Bool == false && summary.contains("甲项目") && summary.contains("乙项目") &&
                     !summary.contains("未结单") && !summary.contains(plan["proof"] as! String))
        try await call("authorize_prompt", session: thread, extra: phrase, ok: false)
        try await call("bind_prompt", id, client: "claude", session: thread, extra: phrase, ok: false)
        try await call("bind_prompt", id, session: thread, extra: ["confirmation_text": "错误短语"], ok: false)
        try await call("bind_prompt", id, session: thread, extra: phrase)
        try await call("bind_prompt", id, session: stranger, extra: phrase, ok: false)
        try await call("authorize_prompt", client: "claude", session: thread, extra: phrase, ok: false)
        try await call("authorize_prompt", session: stranger, extra: phrase, ok: false)
        let waiting = try await call("commit_cleanup", id, extra: proof, ok: false)
        precondition(waiting["code"] as? String == "awaiting_prompt" && control.hasPlans)
        try await call("authorize_prompt", session: thread, extra: phrase)
        try await call("authorize_prompt", session: thread, extra: phrase, ok: false)
        try await call("commit_cleanup", id, client: "claude", extra: proof, ok: false)
        try await call("commit_cleanup", id, session: stranger, extra: proof, ok: false)
        try await call("commit_cleanup", id, extra: ["proof": "无效"], ok: false)
        precondition([first, second, pending].allSatisfy { fm.fileExists(atPath: $0.path) })
        let result = try await call("commit_cleanup", id, extra: proof)
        precondition(result["status"] as? String == "completed" && result["completed"] as? Int == 2)
        precondition([first, second].allSatisfy { !fm.fileExists(atPath: $0.path) } && fm.fileExists(atPath: pending.path))
        try await call("commit_cleanup", id, extra: proof, ok: false)
        try await call("cleanup_status", id, session: stranger, ok: false)
        let receipt = try await call("cleanup_status", id)
        precondition(receipt["status"] as? String == "completed" && !control.hasPlans)

        try await waitFor { model.batches.count == 2 }
        let recovery = try await call("list_recovery_batches")
        let batches = (recovery["batches"] as! [Payload]).map { $0["batch_id"] as! String }
        precondition(batches.count == 2)
        let restore = try await call("prepare_cleanup", ["action": "restore", "batch_ids": batches], extra: ["mode": "form"])
        let restoreID: Payload = ["plan_id": restore["plan_id"] as! String]
        let restoreProof: Payload = ["proof": restore["proof"] as! String]
        let done = try await call("commit_cleanup", restoreID, extra: restoreProof)
        precondition(done["status"] as? String == "completed" && done["completed"] as? Int == 2)
        try await call("commit_cleanup", restoreID, extra: restoreProof, ok: false)
        try await waitFor { model.batches.isEmpty && model.orders.count == 3 }
        let contents = try Data(contentsOf: changed)
        precondition(contents == Data("复核后改稿".utf8) && [first, second, pending].allSatisfy { fm.fileExists(atPath: $0.path) })
        precondition(!control.connected && !control.hasPlans && !model.locked)
        #if CHAT_TESTS
        closeInApp()
        let trash = root.deletingLastPathComponent().appendingPathComponent("模拟废纸篓" + UUID().uuidString, isDirectory:true)
        try fm.createDirectory(at:trash,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? fm.removeItem(at:trash) }
        await model.mockProjectTrash(trash)
        let trashArgs:Payload = ["action":"trash","all_closed":true]
        let formMode:Payload = ["mode":"form"]
        control.fixtureTTL = 0.01
        let expired = try await call("prepare_cleanup",trashArgs,extra:formMode)
        try await Task.sleep(for:.milliseconds(30))
        try await call("commit_cleanup",["plan_id":expired["plan_id"]!],extra:["proof":expired["proof"]!],ok:false)
        control.fixtureTTL = 300
        let planToTrash = try await call("prepare_cleanup",trashArgs,extra:formMode)
        let trashID:Payload = ["plan_id":planToTrash["plan_id"]!]
        let trashProof:Payload = ["proof":planToTrash["proof"]!]
        let sent = try await call("commit_cleanup",trashID,extra:trashProof)
        precondition(sent["status"] as? String=="completed" && sent["completed"] as? Int == 2)
        precondition(!fm.fileExists(atPath:first.path) && !fm.fileExists(atPath:second.path) && fm.fileExists(atPath:pending.path))
        try await call("commit_cleanup",trashID,extra:trashProof,ok:false)
        let recent = try await call("list_recovery_batches")
        let recoverable = (recent["batches"] as! [Payload]).map { $0["batch_id"] as! String }
        precondition(recoverable.count==2)
        let recoverPlan=try await call("prepare_cleanup",["action":"restore","batch_ids":recoverable],extra:formMode)
        let restoredTrash=try await call("commit_cleanup",["plan_id":recoverPlan["plan_id"]!],extra:["proof":recoverPlan["proof"]!])
        precondition(restoredTrash["completed"] as? Int==2 && [first,second,pending].allSatisfy{fm.fileExists(atPath:$0.path)})
        try await waitFor { model.orders.count==3 }
        print("PASS 过期拒绝、整单移到模拟废纸篓、按回执原位恢复两单")
        #endif
        print("PASS 聊天请求、禁止代结单、会话绑定、授权前拒绝、取消与重放、变更整批中止、多单隔离及原位恢复")
    }
}
