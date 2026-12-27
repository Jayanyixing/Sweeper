import Foundation
import Combine

private struct ChatRequest: Decodable {
    let command, client, session: String
    let args: ChatArgs
    let mode, proof, confirmation_text: String?

    static func parse(_ data: Data) throws -> Self {
        guard data.count <= 65_536,
              let json = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              let request = try? JSONDecoder().decode(Self.self, from:data),
              let args = json["args"] as? [String:Any],
              ["codex","claude","antigravity"].contains(request.client),
              request.session.utf8.count == 32, request.session.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else {
            throw ProjectFailure("无效的本机清理请求。")
        }
        var envelope:Set<String> = ["command","client","session","args"]
        let fields:Set<String>
        switch request.command {
        case "list_cleanup_projects": fields = ["query","phase","min_bytes","offset","limit"]
        case "list_project_files": fields = ["project_id","query","offset","limit"]
        case "list_recovery_batches": fields = ["query","offset","limit"]
        case "refresh_cleanup_index": fields = []
        case "prepare_cleanup":
            envelope.insert("mode")
            guard ["form","prompt"].contains(request.mode) else { throw ProjectFailure("缺少确认方式。") }
            fields = request.args.action == "cache" ? ["action","product"] :
                ["action","project_ids","all_closed","keep_ids","batch_ids"]
        case "cancel_cleanup","cleanup_status": fields = ["plan_id"]
        case "commit_cleanup": envelope.insert("proof"); fields = ["plan_id"]
        case "bind_prompt": envelope.insert("confirmation_text"); fields = ["plan_id"]
        case "authorize_prompt": envelope.insert("confirmation_text"); fields = []
        default: throw ProjectFailure("未知的对话操作。")
        }
        guard Set(json.keys)==envelope, Set(args.keys).isSubset(of:fields), !args.values.contains(where: { $0 is NSNull }) else {
            throw ProjectFailure("请求包含不支持的参数。")
        }
        return request
    }
}

private enum ChatWork {
    case projects(CleanupPlan)
    case cache(ChatCachePlan)
    var preview:[String:Any] {
        switch self { case .projects(let p):p.preview; case .cache(let p):p.preview }
    }
    var summary:String {
        switch self { case .projects(let p):p.summary; case .cache(let p):p.summary }
    }
}

private struct PendingCleanup {
    let owner, session, action, id, proof: String
    let text: String?
    let deadline: Date
    let monotonic: ContinuousClock.Instant
    let work: ChatWork
    var conversation: String?
    var prompted = false
    var expired:Bool { deadline <= Date() || monotonic <= .now }
    func owns(_ req:ChatRequest) -> Bool { req.client == owner && req.session == session }
}

private struct ChatReceipt {
    let owner, session:String
    let date:Date
    let fields:[String:Any]
}

@MainActor
final class ChatControl: ObservableObject {
    private let listener = ChatListener()
    private var preferences: UserDefaults?
    private var pending = [String:PendingCleanup]()
    private var receipts = [String:ChatReceipt]()
    private var revision = UUID()
    private var expiryTask: Task<Void,Never>?
    @Published private(set) var enabled = true
    @Published private(set) var connected = false
    @Published private(set) var info = ""
    @Published private(set) var pendingCount = 0
    @Published private(set) var lastEvent: String?
    #if CHAT_TESTS
    var fixtureTTL: TimeInterval = 300
    #endif
    private var lifetime: TimeInterval {
        #if CHAT_TESTS
        return fixtureTTL
        #else
        return 300
        #endif
    }
    var hasPlans: Bool { pending.values.contains { !$0.expired } }

    func start(model:Workspace,preferences:UserDefaults) {
        self.preferences = preferences
        enabled = (preferences.object(forKey:"chatCleanupEnabled") as? Bool) ?? true
        if enabled { connect(model) }
    }
    func setEnabled(_ value:Bool,model:Workspace) {
        guard !model.working && !model.chatChecking else { return }
        enabled = value
        preferences?.set(value,forKey:"chatCleanupEnabled")
        if value { connect(model) } else { stop() }
    }
    private func connect(_ model:Workspace) {
        guard enabled, !connected else { return }
        do {
            let directory = AgentBridge.directory
            try listener.start(directory:directory,verifying: { pid, data in
                ChatPeer.allowed(pid:pid, data:data, directory:directory)
            }) { [weak model,weak self] data in
                guard let self, let model else { return Data() }
                return await self.handle(data, model:model)
            }
            connected = true
            info = "本机服务已启动"
        } catch { info = error.localizedDescription }
    }
    func stop() {
        invalidate()
        listener.stop()
        connected = false
        info = ""
    }
    func invalidate() {
        revision = UUID()
        pending.removeAll()
        expiryTask?.cancel()
        countPlans()
    }
    private func countPlans() {
        if pendingCount != pending.count { pendingCount = pending.count }
    }
    private func expire() {
        pending = pending.filter { !$0.value.expired }
        receipts = receipts.filter { $0.value.date.timeIntervalSinceNow > -1800 }
        countPlans()
    }
    private func record(_ plan:PendingCleanup, _ fields:[String:Any]) {
        receipts[plan.id] = ChatReceipt(owner:plan.owner,session:plan.session,date:Date(),fields:fields)
        if receipts.count > 64, let oldest = receipts.min(by: { $0.value.date < $1.value.date })?.key { receipts[oldest] = nil }
    }

    func handle(_ data:Data,model:Workspace) async -> Data {
        var result:[String:Any]
        do {
            let req = try ChatRequest.parse(data)
            guard enabled else { throw ProjectFailure("已在设置中关闭对话清理。") }
            expire()
            result = try await route(req,model:model)
            if result["ok"] == nil { result["ok"] = true }
        } catch {
            result = ["ok":false,"error":(error as? ProjectFailure)?.message ?? "清理请求失败，请重新扫描并检查可用权限。"]
        }
        guard let encoded = try? JSONSerialization.data(withJSONObject:result), encoded.count < 983_040 else {
            return Data(#"{"ok":false,"error":"清单过长，请缩小范围或分页。"}"#.utf8)
        }
        return encoded
    }

    private func route(_ request:ChatRequest, model:Workspace) async throws -> [String:Any] {
        let args = request.args
        let id = args.plan_id ?? ""
        let unavailable = ProjectFailure("清单已取消、已执行、已过期或属于其他会话，请重新查询。")
        switch request.command {
        case "bind_prompt":
            guard var plan = pending[id], plan.owner == request.client, let phrase = plan.text,
                  phrase == request.confirmation_text, plan.conversation == nil else { throw unavailable }
            plan.conversation = request.session
            pending[id] = plan
            return ["bound":true]
        case "authorize_prompt":
            guard let text=request.confirmation_text,
                  var plan=pending.values.first(where:{ $0.owner == request.client && $0.conversation == request.session && $0.text == text }),
                  !plan.prompted else { throw unavailable }
            plan.prompted = true
            pending[plan.id] = plan
            return ["acknowledged":true]
        case "cleanup_status":
            if let receipt=receipts[id], receipt.owner==request.client, receipt.session==request.session { return receipt.fields }
            guard let plan=pending[id], plan.owns(request) else { throw unavailable }
            return ["status":"pending","expires_at":Int(plan.deadline.timeIntervalSince1970)]
        case "cancel_cleanup":
            guard let plan=pending[id], plan.owns(request) else { throw unavailable }
            pending[id]=nil
            countPlans()
            record(plan, ["status":"cancelled"])
            return ["status":"cancelled","executed":false]
        case "refresh_cleanup_index":
            if model.scanning { return ["status":"scanning"] }
            try ensureProject(!model.locked && !model.roots.isEmpty && !model.discovering && !hasPlans &&
                              model.markedProjects.isEmpty && model.selected.isEmpty, "请先在应用中完成当前操作、清空选择或启用工作区。")
            model.scan(background:true)
            try ensureProject(model.scanning, "无法扫描，请检查应用工作区。")
            return ["status":"started","message":"后台只读扫描已启动，稍后再查询。"]
        case "list_cleanup_projects","list_project_files":
            if model.scanning { return ["status":"scanning","message":model.progressText] }
            if model.inventory == nil { return ["status":"needs_scan","message":"请先调用 refresh_cleanup_index。"] }
            var result = try request.command == "list_project_files" ? CleanupPlanner.files(model,args) : CleanupPlanner.list(model,args)
            result["offline_workspaces"] = model.unavailableRoots.count
            result["scan_issues"] = model.inventory?.diagnostics.issueCount ?? 0
            if !model.unavailableRoots.isEmpty {
                result["notice"] = "部分工作区未扫描，不得把当前清单当作全部订单。"
            }
            return result
        case "list_recovery_batches":
            try ensureProject(!model.working && !model.chatChecking, "正在处理其他清单。")
            await model.readChatHistory()
            return try CleanupPlanner.batches(model,args)
        default: break
        }
        try ensureProject(!model.locked && !model.discovering && !model.designCache.working && model.errorMessage == nil,
                          "请先完成应用中的核对、扫描或其他操作。")
        model.checkChat(true)
        defer { model.checkChat(false) }
        let version = revision
        if request.command == "prepare_cleanup" {
            guard let action = args.action else { throw ProjectFailure("请指定操作。") }
            try ensureProject(pending.count < 12, "待确认计划过多，请先取消旧计划。")
            let work:ChatWork
            if action == "cache" {
                work = .cache(try await ChatCachePlan.prepare(model,product:args.product))
            } else {
                if action == "restore" { await model.readChatHistory() }
                work = .projects(try await CleanupPlanner.prepare(model,args))
            }
            try ensureProject(enabled && revision == version, "应用状态已变，请重新生成清单。")
            let code = UUID().uuidString.replacingOccurrences(of:"-",with:"")
            let phrase = request.mode == "prompt" ? (action == "restore" ? "确认恢复 " : "确认清理 ") + String(code.prefix(12)) : nil
            let plan = PendingCleanup(owner:request.client,session:request.session,action:action,
                id:UUID().uuidString.lowercased(),proof:(UUID().uuidString+UUID().uuidString).replacingOccurrences(of:"-",with:"").lowercased(),
                text:phrase,deadline:Date().addingTimeInterval(lifetime),monotonic:.now.advanced(by:.seconds(lifetime)),work:work)
            // Newer requests supersede older ones from this MCP instance.
            pending = pending.filter { !$0.value.owns(request) }
            pending[plan.id] = plan
            countPlans()
            expiryTask?.cancel()
            expiryTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for:.seconds(5)) } catch { return }
                    self?.expire()
                    if self?.pendingCount == 0 { return }
                }
            }
            var result=work.preview
            result["plan_id"]=plan.id
            result["summary"]=work.summary
            result["proof"]=plan.proof
            result["expires_at"]=Int(plan.deadline.timeIntervalSince1970)
            result["requires_confirmation"]=true
            result["executed"]=false
            if let phrase { result["confirmation_text"]=phrase }
            return result
        }

        guard request.command=="commit_cleanup", let plan=pending[id], plan.owns(request),
              let proof=request.proof, proof==plan.proof else { throw unavailable }
        if plan.text != nil && !plan.prompted {
            return ["ok":false,"code":"awaiting_prompt","error":"尚未收到原会话的用户确认。请核对输入事件是否启用，不能代发确认。"]
        }
        // Consume before the first suspension. No retry can execute this plan twice.
        pending[id]=nil
        countPlans()
        record(plan,["status":"running"])
        do {
            let outcome:RecoveryOutcome
            switch plan.work {
            case .projects(let work):
                if plan.action=="restore" { await model.readChatHistory() }
                try await CleanupPlanner.validate(work, model:model)
                try ensureProject(enabled && revision == version && !plan.expired, "计划已失效，未执行。")
                try Task.checkCancellation()
                outcome = try await model.runChatOperation(work.operation,trash:plan.action=="trash")
            case .cache(let cache):
                try await cache.validate(model)
                try ensureProject(enabled && revision == version && !plan.expired, "缓存清单已失效，未执行。")
                try Task.checkCancellation()
                outcome = try await cache.execute(model)
            }
            let status = outcome.issues.isEmpty ? "completed" : (outcome.completed > 0 ? "partial" : "failed")
            let unit = ["trash","isolate"].contains(plan.action) ? "个项目来源" : plan.action=="restore" ? "个批次" : "个文件"
            let note = "\(request.client) · 完成 \(outcome.completed) \(unit)，\(outcome.issues.count) 项需核对"
            lastEvent = note
            var receipt:[String:Any] = ["status":status,"plan_id":id,"action":plan.action,
                "completed":outcome.completed,"issues":outcome.issues.count,"unit":unit,"message":note,
                "recovery": plan.action=="trash" || (plan.action=="cache" && (plan.work.preview["product"] as? String) != "project") ? "系统废纸篓" :
                    plan.action == "restore" ? "已请求恢复到原位" : "应用回收记录"]
            receipt["planned_bytes"] = plan.work.preview["bytes"]
            if outcome.issues.isEmpty { receipt["processed_bytes"] = plan.work.preview["bytes"] }
            else {
                receipt["details"] = outcome.issues.prefix(12).map { String($0.prefix(320)).debugDescription }
                receipt["advice"] = "请核对未完成项和应用回收记录。不要直接重放执行请求。"
            }
            receipt["disk_space"] = "以上为处理清单容量，不代表已释放磁盘空间。"
            record(plan,receipt)
            return receipt
        } catch {
            record(plan,["status":"failed","message":"清单验证或执行未完成，请在应用中核对，勿重复执行。"])
            throw error
        }
    }
}
