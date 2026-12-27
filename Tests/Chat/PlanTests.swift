import Foundation

@MainActor
enum PlanTests {
    static func run() async throws {
        let fm = FileManager.default
        let area = WorkspaceScanner.canonicalRoot(fm.temporaryDirectory)!.appendingPathComponent("清单" + UUID().uuidString)
        try fm.createDirectory(at: area, withIntermediateDirectories: false)
        let domain = "PlanTests." + UUID().uuidString
        let prefs = UserDefaults(suiteName: domain)!
        defer {
            try? fm.removeItem(at: area)
            prefs.removePersistentDomain(forName: domain)
        }
        let model = Workspace(preferences: prefs, suggest: false)
        let a = area.appendingPathComponent("甲", isDirectory: true)
        let b = area.appendingPathComponent("乙", isDirectory: true)
        func put(_ path: String, _ count: Int = 5) throws {
            let url = area.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 1, count: count).write(to: url)
        }
        func waitFor(_ test: () -> Bool) async throws {
            for _ in 0..<500 {
                if test() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw ProjectFailure("临时项目扫描或回收记录超时。")
        }
        func reject(_ label: String, _ block: () async throws -> Void) async {
            do { try await block(); fatalError("错误放行 " + label) } catch {}
        }
        func projects(_ args: ChatArgs = ChatArgs()) throws -> [[String: Any]] {
            let response = try CleanupPlanner.list(model, args)
            precondition(JSONSerialization.isValidJSONObject(response))
            return response["projects"] as! [[String: Any]]
        }
        func project(_ name: String) throws -> String {
            let rows = try projects(ChatArgs(query: name))
            return rows.first(where: { $0["name"] as? String == name })!["project_id"] as! String
        }

        try put("甲/output/河岸/终稿.psd", 20)
        try put("甲/output/河岸/客户原件/来图.dwg")
        try put("甲/output/河岸/.git/config")
        try put("甲/output/河岸/credentials.json")
        try put("甲/tmp/河岸/草稿.pdf")
        try put("乙/work/效果/样张.png")
        try put("甲/其他/方案.pdf", 16)
        try put("乙/其他/终稿.pdf", 16)
        try put("甲/隐藏\u{202E}行/图纸.pdf")
        try put("甲/未归组.txt")
        for i in 0..<120 {
            try put("甲/大单/过程\(i)" + String(repeating: "件", count: 67) + ".pdf")
        }
        try put("甲/大单/终稿.pdf")
        model.add([a, b])
        model.scan()
        try await waitFor { !model.scanning }
        if let issue = model.errorMessage { throw ProjectFailure(issue) }
        let initial = try projects()
        precondition(initial.count == model.orders.count - 1 && !initial.contains { ($0["name"] as! String).contains("隐藏") })
        let twins = ChatArgs(query: "其他", phase: "pending", min_bytes: 16, limit: 1)
        let page = try CleanupPlanner.list(model, twins)
        let second = try projects(ChatArgs(query: "其他", min_bytes: 16, limit: 1, offset: 1))
        let first = try projects(twins)
        precondition(page["next_offset"] as? Int == 1 && page["total"] as? Int == 2 &&
                     first[0]["project_id"] as? String != second[0]["project_id"] as? String)
        let above = try projects(ChatArgs(query: "其他", min_bytes: 17))
        precondition(above.isEmpty)
        await reject("错误分页") { _ = try projects(ChatArgs(offset: -1)) }
        await reject("未知状态") { _ = try projects(ChatArgs(phase: "done")) }
        let old = try project("河岸")
        await reject("待确认") { _ = try await CleanupPlanner.prepare(model, ChatArgs(action: "trash", project_ids: [old])) }
        let targets = model.orders.filter { ["河岸", "效果"].contains($0.name) }
        precondition(model.linkProjects(name: "河岸总单", ids: Set(targets.map(\.id))))
        let order = model.orders.first { $0.link != nil }!
        let id = try project(order.name)
        precondition(id.count == 65 && id.hasPrefix("p") && !id.contains("/"))
        model.setPhase(.active, for: order)
        await reject("进行中") { _ = try await CleanupPlanner.prepare(model, ChatArgs(action: "isolate", project_ids: [id])) }
        model.setPhase(.closed, for: order)
        for args in [
            ChatArgs(action: "trash", project_ids: [old]),
            ChatArgs(action: "trash", project_ids: [order.id]),
            ChatArgs(action: "trash", project_ids: [a.path]),
            ChatArgs(action: "trash", project_ids: [id, id]),
            ChatArgs(action: "trash", project_ids: [id], all_closed: true),
            ChatArgs(query: "河岸", action: "trash", all_closed: true),
            ChatArgs(action: "retain", project_ids: [id]),
            ChatArgs(action: "restore", project_ids: [id])
        ] {
            await reject("无效范围 \(args)") { _ = try await CleanupPlanner.prepare(model, args) }
        }
        let trash = try await CleanupPlanner.prepare(model, ChatArgs(action: "trash", all_closed: true))
        guard case .removeProjects(let manifests) = trash.operation else { fatalError("整单动作错误") }
        precondition(manifests.count == 2 && manifests.flatMap(\.entries).count == 3)
        for name in ["河岸总单", "output/河岸", "tmp/河岸", "work/效果", ".git", a.path, b.path,
                     "原件", "PSD", "终稿", "版本库", "系统废纸篓", "6 个文件", "45 字节"] {
            precondition(trash.summary.contains(name), "摘要缺少 \(name)")
        }
        let listing = try CleanupPlanner.files(model, ChatArgs(project_id: id))
        let files = listing["files"] as! [[String: Any]]
        precondition(files.count == 4 && !String(describing: listing).contains("credentials.json"))
        let final = files.first { ($0["path"] as! String).hasSuffix("终稿.psd") }!["file_id"] as! String
        let retain = try await CleanupPlanner.prepare(model, ChatArgs(action: "retain", project_ids: [id], keep_ids: [final]))
        guard case .retain(let plans) = retain.operation else { fatalError("留存动作错误") }
        precondition(plans.count == 2 && Set(plans.flatMap(\.remove).map { $0.url.lastPathComponent }) == ["草稿.pdf", "样张.png"])
        precondition(retain.summary.contains("指定保留") && retain.summary.contains("样张.png") &&
                     !retain.summary.contains("credentials.json") && fm.fileExists(atPath: a.appendingPathComponent("tmp/河岸/草稿.pdf").path))
        let big = try project("大单")
        model.setPhase(.closed, for: model.orders.first { $0.name == "大单" }!)
        let bigListing = try CleanupPlanner.files(model, ChatArgs(query: "终稿", project_id: big))
        let bigFinal = (bigListing["files"] as! [[String: Any]])[0]["file_id"] as! String
        await reject("跨项目指定终稿") {
            _ = try await CleanupPlanner.prepare(model, ChatArgs(action: "retain", project_ids: [id], keep_ids: [bigFinal]))
        }
        await reject("摘要过长") {
            _ = try await CleanupPlanner.prepare(model, ChatArgs(action: "retain", project_ids: [big], keep_ids: [bigFinal]))
        }
        await reject("全部结单范围扩大") { try await CleanupPlanner.validate(trash, model: model) }
        try await CleanupPlanner.validate(retain, model: model)
        model.setPhase(.pending, for: order)
        await reject("结单失效") { try await CleanupPlanner.validate(retain, model: model) }
        model.setPhase(.closed, for: order)
        try put("甲/work/河岸/新增.pdf")
        await reject("漏掉新来源") { try await CleanupPlanner.validate(retain, model: model) }
        try fm.removeItem(at: a.appendingPathComponent("work/河岸"))
        try await CleanupPlanner.validate(retain, model: model)
        try put("乙/work/效果/样张.png", 9)
        await reject("后一个来源已变化") { try await CleanupPlanner.validate(retain, model: model) }

        // Only quarantine the test twins. No real Trash operation or external registration.
        let other = model.orders.filter { $0.name == "其他" }
        let store = ProjectRemoval(roots: model.roots)
        for row in other { model.setPhase(.closed, for: row) }
        let both = (first + second).map { $0["project_id"] as! String }
        let isolated = try await CleanupPlanner.prepare(model, ChatArgs(action: "isolate", project_ids: both))
        guard case .removeProjects(let sample) = isolated.operation else { fatalError("隔离动作错误") }
        let done = await store.collect(sample)
        precondition(done.completed == 2 && done.issues.isEmpty)
        model.refreshHistory()
        try await waitFor { model.batches.count == 2 }
        let history = try CleanupPlanner.batches(model, ChatArgs(query: "其他"))
        let batchIDs = (history["batches"] as! [[String: Any]]).map { $0["batch_id"] as! String }
        let restore = try await CleanupPlanner.prepare(model, ChatArgs(action: "restore", batch_ids: batchIDs))
        guard case .restoreMany(let selected) = restore.operation else { fatalError("恢复动作错误") }
        precondition(selected.count == 2 && restore.summary.contains(a.path) && restore.summary.contains(b.path))
        try put("乙/其他/冲突.pdf")
        await reject("恢复路径冲突") { try await CleanupPlanner.validate(restore, model: model) }
        try fm.removeItem(at: b.appendingPathComponent("其他"))
        let restored = await store.restore(selected[0].id)
        precondition(restored.completed == 1)
        await reject("恢复批次已离开回收站") { try await CleanupPlanner.validate(restore, model: model) }
        print("PASS 聊天清单、授权边界、合并订单、终稿选取、范围变化、整批预检和多批恢复核对")
    }
}
