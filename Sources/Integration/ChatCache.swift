import Foundation

struct ChatCachePlan {
    let summary:String
    let preview:[String:Any]
    let items:[DesignCacheFile]
    let choices:[CleanupChoice]
    let product:String
    let roots:[URL]

    @MainActor static func prepare(_ model:Workspace, product:String?) async throws -> Self {
        guard let product else { throw ProjectFailure("请指定缓存来源。") }
        if product == "project" {
            guard let inventory=model.inventory else { throw ProjectFailure("项目缓存需要先扫描工作区。") }
            let allowed = model.closedSourceIDs
            let files=inventory.caches.filter { allowed.contains($0.projectKey) && !$0.protected && $0.isCache }
            try ensureProject(!files.isEmpty,"没有可隔离的已结单项目缓存。")
            let total=files.reduce(Int64(0)) { $0 + $1.bytes }
            let groups=Dictionary(grouping:files, by:\.projectKey)
            var summary="隔离 \(groups.count) 个已结单项目来源的 \(files.count) 个可再生成缓存，合计 \(sizeText(total))。可从应用回收记录恢复。"
            for key in groups.keys.sorted() {
                guard let group=groups[key], let file=group.first,
                      !(file.workspace.path + file.project).unicodeScalars.contains(where:{CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format}) else {
                    throw ProjectFailure("缓存来源显示不完整，请在应用中操作。")
                }
                summary += "\n\(file.workspace.path.debugDescription) · \(file.project.debugDescription) · \(group.count) 项"
                try ensureProject(summary.utf8.count<=24000,"缓存来源过多，请在应用内核对。")
            }
            return Self(summary:summary,preview:["action":"cache","product":product,"files":files.count,"bytes":total],
                        items:[], choices:files.map{CleanupChoice(file:$0,keeper:nil,digest:nil)},product:product,roots:model.roots)
        }
        let products: [String:DesignProduct] = ["photoshop":.photoshop,"blender":.blender,"autocad":.autocad,"sketchup":.sketchup]
        try ensureProject(product=="all" || products[product] != nil,"未知缓存来源。")
        let report=try await Task.detached(priority:.utility) {
            guard let paths=CacheLocations.current() else { throw ProjectFailure("找不到本机缓存目录。") }
            return DesignCacheEngine(locations:paths).scan()
        }.value
        guard !report.activity.unavailable else { throw ProjectFailure("无法核对运行状态，缓存只读。") }
        let matches=report.files.filter { product=="all" || products[product]==$0.rule.product }
        let selected=matches.filter(report.permitted)
        try ensureProject(!selected.isEmpty,"没有可清理缓存。软件运行期间只监控，请先保存文件并退出对应软件。")
        let total=selected.reduce(Int64(0)) { $0+$1.stamp.allocated }
        var summary="将 \(selected.count) 项软件缓存移入系统废纸篓，已分配 \(sizeText(total))。不清理工程、自动恢复或备份。不会清空废纸篓。"
        let groups=Dictionary(grouping:selected,by:\.rule)
        for rule in groups.keys.sorted(by: { $0.folder.path < $1.folder.path }) {
            guard let group=groups[rule] else { continue }
            let path = rule.folder.path
            try ensureProject(!path.unicodeScalars.contains(where:{CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format}),"缓存路径不能安全显示。")
            summary += "\n\(rule.product.rawValue) · \(rule.kind.rawValue) · \(group.count) 项 · \(sizeText(group.reduce(Int64(0)){$0+$1.stamp.allocated})) · \(path.debugDescription)"
        }
        if matches.count != selected.count { summary += "\n另有 \(matches.count-selected.count) 项正在使用或仅可监控，已排除。" }
        try ensureProject(summary.utf8.count<=24000,"缓存清单过长，请按软件分别核对。")
        return Self(summary:summary, preview:["action":"cache","product":product,"files":selected.count,"bytes":total],
                    items:selected,choices:[],product:product,roots:model.roots)
    }

    @MainActor func validate(_ model:Workspace) async throws {
        let new=try await Self.prepare(model,product:product)
        try ensureProject(roots == model.roots && new.items == items && new.choices.map(\.file) == choices.map(\.file),
                          "缓存位置、内容或软件状态已改变，请重新生成清单。")
    }
    @MainActor func execute(_ model:Workspace) async throws -> RecoveryOutcome {
        if product=="project" { return try await model.runChatOperation(.review(choices),trash:false) }
        guard let paths=CacheLocations.current() else { throw ProjectFailure("软件缓存目录不可用。") }
        return try await model.runChatCache(items,engine:DesignCacheEngine(locations:paths))
    }
}
