import Foundation
import Darwin

/// Only the application holds the operation. Chat receives opaque identifiers and a review.
struct CleanupPlan {
    let operation: Operation
    let summary: String
    let preview: [String: Any]
    fileprivate let request: ChatArgs
    fileprivate let roots: [URL]
    fileprivate let selection: [String]
    fileprivate let scanned: Date?
}

// Identifiers include the scan's physical identity. A replacement at the same path, or
// changing a merge, invalidates old selections. No client input becomes a filesystem path.
private func projectID(_ row: OrderRow) -> String {
    let parts = [row.id, row.name] + (row.link?.members ?? []) +
        row.projects.flatMap { [$0.id, $0.manifest.fingerprint] }
    return "p" + projectDigest(Data(parts.joined(separator: "\0").utf8))
}

private func fileID(_ file: SweepFile, in project: String) -> String {
    "f" + projectDigest(Data((project + "\0" + file.id).utf8))
}

private func batchID(_ batch: RecoveryBatch) -> String {
    let parts = [batch.id, batch.workspace.path, String(batch.date.timeIntervalSinceReferenceDate.bitPattern),
                 String(batch.count), String(batch.bytes)] + batch.paths
    return "b" + projectDigest(Data(parts.joined(separator: "\0").utf8))
}

private func batchKind(_ batch: RecoveryBatch) -> String {
    if batch.id.hasPrefix("recent:") { return "系统废纸篓中的整单" }
    if batch.id.hasPrefix("project:") { return "整单" }
    if batch.id.hasPrefix("retain:") { return "过程稿" }
    return "文件"
}

// Names are untrusted text. Never silently normalize or shorten a path in a confirmation.
private enum ChatPath {
    private static let sensitive: Set<String> = [
        "keychains", "credentials", "credentials.json", "secrets", "secrets.json", "passwords",
        "id_rsa", "id_ed25519", "id_ecdsa", "known_hosts", "authorized_keys", "auth.json",
        "tokens.json", "token.json", "cookies", "login data", "local state", "environment.plist",
        "登记.sqlite3", "登记.sqlite3-shm", "登记.sqlite3-wal", "扫地机器人", "node_modules",
        "钥匙串", "凭证", "密码", "密钥"
    ]
    private static let restricted: Set<String> = [
        "keychain", "keychain-db", "p12", "pfx", "pem", "key", "cer", "der", "mobileprovision",
        "app", "appex", "bundle", "framework", "plugin", "pkg", "mpkg", "dmg", "iso", "command",
        "exe", "msi", "bat", "com", "ps1", "kext", "prefpane", "photoslibrary", "alias", "lnk",
        "icloud", "git", "xcworkspace", "xcodeproj", "sparsebundle"
    ]

    static func readable(_ name: String) -> Bool {
        !name.isEmpty && name == name.trimmingCharacters(in: .whitespacesAndNewlines) &&
        !name.unicodeScalars.contains {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: return true
            default: return $0.properties.isDefaultIgnorableCodePoint
            }
        }
    }

    static func visible(_ path: String, root: Bool = false) -> Bool {
        guard root == path.hasPrefix("/") else { return false }
        let parts = (root ? String(path.dropFirst()) : path).components(separatedBy: "/")
        return parts.allSatisfy { name in
            guard readable(name) else { return false }
            if name.hasPrefix(".") { return root ? name == ".gemini" : name == ".atelier_work" }
            let key = name.lowercased()
            return !sensitive.contains(key) && !restricted.contains((key as NSString).pathExtension)
        }
    }

    static func visible(_ row: OrderRow) -> Bool {
        readable(row.name) && row.projects.allSatisfy { project in
            let m = project.manifest
            return visible(m.workspace.path, root: true) && visible(project.title) &&
                m.entries.allSatisfy { visible(relativePath($0.url, root: m.workspace)) }
        }
    }

    static func visible(_ batch: RecoveryBatch) -> Bool {
        visible(batch.workspace.path, root: true) && !batch.paths.isEmpty &&
            batch.paths.allSatisfy { visible($0) }
    }
}

@MainActor
enum CleanupPlanner {
    private static func phase(_ phase: ProjectPhase) -> String {
        switch phase {
        case .pending: return "pending"
        case .active: return "active"
        case .closed: return "closed"
        }
    }

    private static func page<T>(_ name: String, _ rows: [T], _ args: ChatArgs,
                                render: (T) -> [String: Any]) throws -> [String: Any] {
        let offset = args.offset ?? 0, limit = args.limit ?? 20
        try ensureProject((0...200_000).contains(offset) && (1...100).contains(limit), "分页范围无效。")
        let result = rows.dropFirst(offset).prefix(limit).map(render)
        let next = offset + result.count
        var payload: [String: Any] = [name: result, "total": rows.count, "offset": offset,
                                     "limit": limit, "next_offset": NSNull()]
        if next < rows.count { payload["next_offset"] = next }
        return payload
    }

    private static func query(_ args: ChatArgs, for kind: String) throws -> String {
        try ensureProject(args.action == nil && args.project_ids == nil && args.batch_ids == nil &&
                          args.keep_ids == nil && args.all_closed == nil && args.product == nil && args.plan_id == nil &&
                          (kind == "projects" || (args.phase == nil && args.min_bytes == nil)) &&
                          (kind == "files") == (args.project_id != nil), "查询参数不适用于此清单。")
        guard let query = args.query else { return "" }
        try ensureProject(query.unicodeScalars.count <= 180 && ChatPath.readable(query), "搜索名称无效。")
        return query
    }

    static func list(_ model: Workspace, _ args: ChatArgs) throws -> [String: Any] {
        let text = try query(args, for: "projects")
        let filter = args.phase ?? "all", minimum = args.min_bytes ?? 0
        try ensureProject(["all", "pending", "active", "closed"].contains(filter) && minimum >= 0, "状态或容量筛选无效。")
        try ensureProject(model.inventory != nil, "请先扫描工作区，等待扫描完成后再查询。")
        // Deliberately use real orders, never display groups, suggestions or supplemental roots.
        let rows = model.orders.filter { row in
            row.bytes >= minimum && (filter == "all" || filter == phase(model.phase(row))) &&
            (text.isEmpty || row.name.localizedCaseInsensitiveContains(text) ||
                row.projects.contains { $0.title.localizedCaseInsensitiveContains(text) }) && ChatPath.visible(row)
        }
        return try page("projects", rows, args) { row in
            let state = model.phase(row)
            let sources = row.projects.map { p -> [String: Any] in
                let m = p.manifest
                return ["root": m.workspace.path, "name": p.title,
                        "paths": m.entries.map { relativePath($0.url, root: m.workspace) },
                        "files": m.count, "bytes": m.bytes, "repositories": m.repositoryPaths?.count ?? 0]
            }
            return ["project_id": projectID(row), "name": row.name, "phase": phase(state),
                    "status": state.rawValue, "files": row.count, "bytes": row.bytes, "sources": sources,
                    "missing_sources": row.missing, "eligible": state == .closed && row.reason == nil,
                    "blocked": row.reason != nil]
        }
    }

    static func files(_ model: Workspace, _ args: ChatArgs) throws -> [String: Any] {
        let text = try query(args, for: "files")
        let id = args.project_id ?? ""
        let matches = model.orders.filter { projectID($0) == id }
        guard matches.count == 1, let row = matches.first, ChatPath.visible(row) else {
            throw ProjectFailure("项目标识无效或范围已变化，请重新查询。")
        }
        let index = FinalIndex(projects: row.projects)
        let candidates = Set(index.candidates.map(\.id))
        let visible = index.files.filter { ChatPath.visible(relativePath($0.url, root: $0.workspace)) }
        let rows = visible.filter {
            text.isEmpty || relativePath($0.url, root: $0.workspace).localizedCaseInsensitiveContains(text)
        }.sorted {
            let a = candidates.contains($0.id), b = candidates.contains($1.id)
            return a == b ? $0.id < $1.id : a
        }
        var result = try page("files", rows, args) { file in
            ["file_id": fileID(file, in: id), "root": file.workspace.path,
             "path": relativePath(file.url, root: file.workspace), "bytes": file.bytes,
             "role": file.registryRole ?? "unknown", "protected": index.forced.contains(file.id),
             "suggested_final": candidates.contains(file.id)]
        }
        result["project_id"] = id
        result["name"] = row.name
        result["unlisted_files"] = max(0, row.count - visible.count)
        return result
    }

    static func batches(_ model: Workspace, _ args: ChatArgs) throws -> [String: Any] {
        let text = try query(args, for: "batches")
        let rows = model.chatBatches.filter { b in
            model.roots.contains(b.workspace) && ChatPath.visible(b) &&
                (text.isEmpty || b.paths.contains { $0.localizedCaseInsensitiveContains(text) })
        }.sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
        return try page("batches", rows, args) { batch in
            ["batch_id": batchID(batch), "kind": batchKind(batch), "root": batch.workspace.path,
             "date": batch.date.ISO8601Format(), "files": batch.count, "bytes": batch.bytes,
             "paths": batch.paths]
        }
    }

    private static func ids(_ values: [String]?, maximum: Int = 100) throws -> Set<String> {
        guard let values, (1...maximum).contains(values.count),
              values.allSatisfy({ $0.utf8.count == 65 }), Set(values).count == values.count else {
            throw ProjectFailure("请选择 1 至 \(maximum) 个清单标识，不可重复或传入路径。")
        }
        return Set(values)
    }

    private static func projects(_ model: Workspace, _ args: ChatArgs) throws -> [OrderRow] {
        try ensureProject(model.inventory != nil, "请先完成工作区扫描。")
        let rows: [OrderRow]
        if let all = args.all_closed {
            try ensureProject(model.unavailableRoots.isEmpty, "有工作区未扫描，不能使用全部已结单。请恢复访问或明确选择具体订单。")
            try ensureProject(all && args.project_ids == nil && args.action != "retain", "全部已结单只适用于整单操作，不能同时指定项目。")
            rows = model.orders.filter { model.phase($0) == .closed }
            try ensureProject((1...100).contains(rows.count), "没有已结单项目或超过 100 单，请按项目清单分批选择。")
        } else {
            let selected = try ids(args.project_ids)
            rows = model.orders.filter { selected.contains(projectID($0)) }
            try ensureProject(Set(rows.map(projectID)) == selected && rows.count == selected.count,
                              "项目清单中存在未知或已变化的标识，请重新查询。")
        }
        for row in rows {
            try ensureProject(ChatPath.visible(row), "范围中含敏感或无法安全显示的名称，请在应用内核对。")
            try ensureProject(row.missing == 0 && row.reason == nil && model.phase(row) == .closed,
                              "只能处理在应用中明确结单、来源完整且范围清晰的项目。")
        }
        let sources = rows.flatMap(\.projects)
        let keys = Set(sources.map(\.id))
        try ensureProject(keys.count == sources.count && model.links.allSatisfy {
            keys.isDisjoint(with: $0.members) || keys.isSuperset(of: $0.members)
        }, "合并订单必须包含全部来源。")
        try ensureProject(sources.allSatisfy {
            let m = $0.manifest
            return model.roots.contains(m.workspace) && Workspace.allowed(m.workspace) &&
                model.phase($0) == .closed && !m.entries.isEmpty && m.count > 0 &&
                m.projectKey == $0.id && !m.fingerprint.isEmpty
        }, "项目来源未经授权、未结单或清单不完整。")
        return rows
    }

    private static func recoveries(_ model: Workspace, _ args: ChatArgs) throws -> [RecoveryBatch] {
        let selected = try ids(args.batch_ids)
        let rows = model.chatBatches.filter { selected.contains(batchID($0)) }.sorted { $0.id < $1.id }
        try ensureProject(rows.count == selected.count && Set(rows.map(batchID)) == selected &&
                          rows.allSatisfy { model.roots.contains($0.workspace) && Workspace.allowed($0.workspace) &&
                              ChatPath.visible($0) && $0.count > 0 && $0.bytes >= 0 },
                          "批次已变化、不可安全显示或工作区未启用，请重新查询回收记录。")
        return rows
    }

    static func prepare(_ model: Workspace, _ args: ChatArgs) async throws -> CleanupPlan {
        try ensureProject(args.query == nil && args.phase == nil && args.min_bytes == nil &&
                          args.limit == nil && args.offset == nil && args.project_id == nil &&
                          args.plan_id == nil && args.product == nil, "计划仅接受清单标识，不能按搜索结果猜测范围。")
        guard let action = args.action else { throw ProjectFailure("请指定清理操作。") }
        let plan: CleanupPlan
        switch action {
        case "restore":
            try ensureProject(args.project_ids == nil && args.keep_ids == nil && args.all_closed == nil,
                              "恢复仅接受应用内的回收批次。")
            let selected = try recoveries(model, args)
            let review = try CleanupReview.restore(selected)
            plan = CleanupPlan(operation: .restoreMany(selected), summary: review.text, preview: review.counts,
                               request: args, roots: model.roots, selection: selected.map(batchID), scanned: nil)
        case "trash", "isolate", "retain":
            let retain = action == "retain"
            try ensureProject(args.batch_ids == nil && (retain ? args.all_closed == nil : args.keep_ids == nil),
                              "请使用与操作对应的项目和保留文件标识。")
            let rows = try projects(model, args)
            var keeping = Set<String>(), plans = [RetentionPlan]()
            if retain {
                var remaining = try ids(args.keep_ids, maximum: 500)
                for row in rows {
                    let id = projectID(row)
                    for file in row.projects.flatMap(\.files) {
                        if remaining.remove(fileID(file, in: id)) != nil {
                            try ensureProject(ChatPath.visible(relativePath(file.url, root: file.workspace)),
                                              "保留文件不可安全显示。")
                            keeping.insert(file.id)
                        }
                    }
                }
                try ensureProject(remaining.isEmpty, "保留文件不属于所选订单或清单已变化。")
                plans = try RetentionChoice.plans(orders: rows, keeping: keeping)
            }
            let review = try CleanupReview.projects(rows, action: action, plans: plans, keeping: keeping)
            let operation: Operation = retain ? .retain(plans) : .removeProjects(rows.flatMap { $0.projects.map(\.manifest) })
            plan = CleanupPlan(operation: operation, summary: review.text, preview: review.counts,
                               request: args, roots: model.roots, selection: rows.map(projectID), scanned: model.inventory?.scanned)
        default:
            throw ProjectFailure("无法识别清理操作。")
        }
        try await validate(plan, model: model)
        return plan
    }

    static func validate(_ plan: CleanupPlan, model: Workspace) async throws {
        try Task.checkCancellation()
        func current() throws -> [ProjectInfo] {
            try ensureProject(model.roots == plan.roots, "工作区已变化，请重新生成计划。")
            if case .restoreMany(let selected) = plan.operation {
                try ensureProject(try recoveries(model, plan.request) == selected, "回收记录已变化。")
                return []
            }
            let rows = try projects(model, plan.request)
            try ensureProject(model.inventory?.scanned == plan.scanned && rows.map(projectID) == plan.selection,
                              "项目、订单或结单状态已变化，请重新生成计划。")
            return rows.flatMap(\.projects)
        }
        let sources = try current()
        if case .restoreMany(let selected) = plan.operation {
            for batch in selected where batch.id.hasPrefix("recent:") {
                try await model.validateTrashReceipt(batch)
            }
            try await CleanupCheck.restore(selected)
        } else {
            let registry = model.chatRegistryURL
            let job = Task.detached(priority: .userInitiated) {
                try CleanupCheck.projects(sources, registry: registry)
            }
            try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
        }
        try Task.checkCancellation()
        // A refresh or an order edit can land during the filesystem checks.
        _ = try current()
    }
}

private struct CleanupReview {
    private(set) var text = ""
    let counts: [String: Any]

    private mutating func add(_ line: String) throws {
        try ensureProject(text.utf8.count + line.utf8.count + 1 <= 24_000,
                          "完整确认清单过长，未生成计划。请分批选择或在应用内核对。")
        if !text.isEmpty { text += "\n" }
        text += line
    }

    private static func amount(_ count: Int, _ bytes: Int64) -> String {
        "\(count) 个文件，\(sizeText(bytes))（\(bytes) 字节）"
    }

    static func restore(_ batches: [RecoveryBatch]) throws -> CleanupReview {
        let count = batches.reduce(0) { $0 + $1.count }, bytes = batches.reduce(Int64(0)) { $0 + $1.bytes }
        var result = CleanupReview(counts: ["action": "restore", "batches": batches.count, "files": count, "bytes": bytes])
        try result.add("从下列已核验的回收位置恢复 \(batches.count) 批，共 \(amount(count, bytes))。恢复到原位置，不覆盖已有文件。")
        for batch in batches {
            try result.add("\(batchKind(batch))批次 \(batch.date.ISO8601Format())，\(amount(batch.count, batch.bytes))")
            try result.add("工作区 \(batch.workspace.path.debugDescription)")
            for path in batch.paths { try result.add("  恢复 \(path.debugDescription)") }
        }
        return result
    }

    static func projects(_ rows: [OrderRow], action: String, plans: [RetentionPlan],
                         keeping: Set<String>) throws -> CleanupReview {
        let sources = rows.flatMap(\.projects)
        let byKey = Dictionary(uniqueKeysWithValues: plans.map { ($0.manifest.projectKey, $0) })
        let retain = action == "retain"
        let total = rows.reduce(0) { $0 + $1.count }
        let files = retain ? plans.reduce(0) { $0 + $1.remove.count } : total
        let bytes = retain ? plans.flatMap(\.remove).reduce(Int64(0)) { $0 + $1.bytes } : rows.reduce(Int64(0)) { $0 + $1.bytes }
        var result = CleanupReview(counts: ["action": action, "projects": rows.count, "sources": sources.count,
                                            "files": files, "bytes": bytes, "kept_files": total - files])
        let title = retain ? "仅留终稿，隔离其余可处理文件" : action == "trash" ? "整单移到系统废纸篓" : "整单隔离"
        try result.add("\(title)。已结单 \(rows.count) 单，\(sources.count) 个来源，将移动 \(amount(files, bytes))。")
        if retain {
            try result.add("保留指定的 \(keeping.count) 份成果，另有 \(total - files - keeping.count) 项受保护或未单列，留在原处。请核对原件、PSD、终稿及外部依赖。")
        } else {
            try result.add("包括目录内的原件、依赖、PSD/PSB、终稿、隐藏文件、应用和版本库历史。仅移动链接本身。")
        }
        try result.add(action == "trash" ? "不会清空废纸篓。本次运行期间，可尝试找回仍可核验的整单。否则需在访达中恢复。" : "隔离不释放磁盘空间，可在应用的回收记录恢复。")
        for row in rows {
            try result.add("订单 \(row.name.debugDescription) · \(amount(row.count, row.bytes))")
            for source in row.projects {
                let m = source.manifest
                let originals = source.files.filter { $0.registryRole == "original" }.count
                let finals = source.files.filter { $0.registryRole == "final" }.count
                let artwork = source.files.filter { ["psd", "psb"].contains($0.url.pathExtension.lowercased()) }.count
                try result.add("来源 \(source.title.debugDescription) · \(amount(m.count, m.bytes))")
                try result.add("工作区 \(m.workspace.path.debugDescription) · 已登记原件 \(originals) 份、终稿 \(finals) 份，已扫描 PSD/PSB \(artwork) 份，版本库 \(m.repositoryPaths?.count ?? 0) 个，内嵌应用 \(m.embeddedApps.count) 个。")
                for entry in m.entries {
                    let path = relativePath(entry.url, root: m.workspace)
                    try result.add("  \(entry.isDirectory ? "目录" : "文件") \(path.debugDescription)")
                }
                for repo in m.repositoryPaths ?? [] {
                    let parent = (repo as NSString).deletingLastPathComponent
                    guard ChatPath.visible(parent) else { throw ProjectFailure("版本库位置无法安全展示，请在应用内核对。") }
                    try result.add("  版本库 \(repo.debugDescription)")
                }
                if let plan = byKey[source.id] {
                    let size = plan.remove.reduce(Int64(0)) { $0 + $1.bytes }
                    try result.add("  留在原处 \(m.count - plan.remove.count) 项，隔离 \(amount(plan.remove.count, size))")
                    for file in plan.keep.filter({ keeping.contains($0.id) }).sorted(by: { $0.id < $1.id }) {
                        try result.add("  指定保留 \(relativePath(file.url, root: m.workspace).debugDescription)")
                    }
                    for file in plan.remove.sorted(by: { $0.id < $1.id }) {
                        let path = relativePath(file.url, root: m.workspace)
                        try ensureProject(ChatPath.visible(path), "隔离清单包含无法安全显示的文件，请在应用内核对。")
                        try result.add("  隔离 \(path.debugDescription)")
                    }
                }
            }
        }
        return result
    }
}

enum CleanupCheck {
    static func projects(_ sources: [ProjectInfo], registry: URL?) throws {
        if let registry {
            let records = try RegistryModel.snapshot(at: registry)
            let files = sources.flatMap(\.files)
            let raw = files.map { file -> SweepFile in
                var copy = file
                copy.registryRole = nil
                copy.registryOrder = nil
                copy.registryClient = nil
                return copy
            }
            let current = AgentBridge.enriched(SweepResult(files: raw, duplicates: [], skipped: 0), using: records)
            try ensureProject(current.files == files, "原件、依赖或终稿等登记已变化，请重新扫描。")
        }
        // Validate every source before the transaction is allowed to start, including
        // keeper-only sources that RetentionStore.collect will not itself quarantine.
        for source in sources { try ProjectManifest.validate(source.manifest) }
        for (workspace, projects) in Dictionary(grouping: sources, by: { $0.manifest.workspace }) {
            try checkSharedParents(workspace, projects: projects)
        }
    }

    // Manifest validation covers every descendant of the original entries. New sibling
    // sources in output, tmp, etc. are outside those entries but belong to the same order.
    private static func checkSharedParents(_ workspace: URL, projects: [ProjectInfo]) throws {
        let titles = Set(projects.map(\.title))
        let known = Set(projects.flatMap { $0.manifest.entries.map { $0.url.path } })
        func visit(_ folder: ProjectFolder, depth: Int) throws {
            for name in try folder.names() {
                try Task.checkCancellation()
                let shared = depth == 0 && WorkspaceScanner.sharedParents.contains(name.lowercased())
                let atelier = name == ".atelier_work" && folder.url.lastPathComponent.lowercased() == "output"
                guard shared || atelier || titles.contains(name) else { continue }
                guard let node = try folder.entry(name), node.st_mode & S_IFMT == S_IFDIR else { continue }
                if shared || atelier {
                    try visit(folder.sub(name), depth: depth + 1)
                } else {
                    try ensureProject(known.contains(folder.url.appendingPathComponent(name, isDirectory: true).path),
                                      "同一项目出现新来源，请重新扫描全部目录。")
                }
            }
        }
        try visit(ProjectFolder(workspace), depth: 0)
    }

    static func restore(_ batches: [RecoveryBatch]) async throws {
        let roots = Array(Set(batches.map(\.workspace)))
        async let files = MultiRecovery(roots: roots).listWithIssues()
        async let projects = ProjectRemoval(roots: roots).listWithIssues()
        async let retained = RetentionStore(roots: roots).listWithIssues()
        let live = await (files.batches + projects.batches + retained.batches)
        try await Task.detached(priority:.userInitiated) {
        var targets = Set<String>()
        for batch in batches {
            if !batch.id.hasPrefix("recent:") {
                try ensureProject(live.contains(batch), "隔离批次已变化，请刷新回收记录。")
            }
            for path in batch.paths {
                try Task.checkCancellation()
                let target = batch.workspace.appendingPathComponent(path, isDirectory: false)
                let parent = try ProjectFolder(target.deletingLastPathComponent())
                let existing = try parent.entry(target.lastPathComponent)
                let key = target.path.precomposedStringWithCanonicalMapping.lowercased()
                try ensureProject(existing == nil && targets.insert(key).inserted,
                                  "原位置已有同名内容或多个批次目标重叠，未恢复。")
            }
        }
        }.value
    }
}
