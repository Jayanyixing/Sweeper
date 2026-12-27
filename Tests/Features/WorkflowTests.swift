#if ORDER_TESTS
import Foundation

/// All operations stay in a unique disposable workspace, including the two
/// recovery batches. The test never requests moving anything to system Trash.
@MainActor enum WorkflowTests {
    static func run() async throws {
        let fm = FileManager.default
        let temp = WorkspaceScanner.canonicalRoot(fm.temporaryDirectory)!.appendingPathComponent(UUID().uuidString,isDirectory:true)
        let root = temp.appendingPathComponent("工作室",isDirectory:true)
        let volume = temp.appendingPathComponent("外接盘",isDirectory:true)
        let offline = temp.appendingPathComponent("暂时离线",isDirectory:true)
        let suite = "Workflow." + UUID().uuidString
        let prefs = UserDefaults(suiteName:suite)!
        defer { try? fm.removeItem(at:temp); prefs.removePersistentDomain(forName:suite) }
        let model = Workspace(preferences:prefs,suggest:false)
        func wait(_ condition:()->Bool) async throws {
            for _ in 0..<700 {
                if condition() { return }
                try await Task.sleep(for:.milliseconds(12))
            }
            throw ProjectFailure("工作流等待超时")
        }
        for (r,path) in [(root,"海棠/Plan.PSD"), (root,"海棠/文件.pln"), (root,"小院/详图.pdf"), (volume,"项目三/总平.dwg")] {
            let target = r.appendingPathComponent(path)
            try fm.createDirectory(at:target.deletingLastPathComponent(),withIntermediateDirectories:true)
            try Data(path.utf8).write(to:target)
            if path.contains("PSD") {
                let file = try FileHandle(forWritingTo:target)
                try file.truncate(atOffset:500_000_000)
                try file.close()
            }
            if path.hasPrefix("海棠") {
                try fm.setAttributes([.modificationDate:Date(timeIntervalSinceNow:-95*86400)],ofItemAtPath:target.path)
            }
        }
        let link = root.appendingPathComponent("旁路")
        try fm.createSymbolicLink(at:link,withDestinationURL:volume)
        model.add([root,volume])
        model.scan()
        try await wait { !model.scanning && !model.artwork.loading }
        let overview = model.previousOverview!
        precondition(overview.projects == 3 && overview.files == 4 && overview.matches([volume,root]))
        precondition(model.inventory!.diagnostics.workspaces.count == 2 && model.inventory!.diagnostics.counts[.link] == 1)
        let reopened = Workspace(preferences:prefs,suggest:false)
        precondition(reopened.previousOverview?.projects == 3 && reopened.inventory == nil)
        model.openProjects(matching:ProjectFacets(workspace:root,size:.large,age:.quarter,format:.artwork))
        precondition(ProjectResults(model).items.count == 1)
        model.keyword = "plan.psd"
        precondition(ProjectResults(model).items.count == 1)
        model.keyword = "文件.PLN"
        precondition(ProjectResults(model).items.count == 1)
        model.keyword = ""
        model.toggleVisibleProjects()
        model.closeCheckedProjects()
        model.facets = ProjectFacets(format:.pdf)
        model.reviewCheckedProjects(keep:false)
        precondition(model.confirmation == nil)
        precondition(ProjectResults(model).items.count == 1)
        model.markedProjects.removeAll()
        model.openProjects()
        try fm.moveItem(at:volume,to:offline)
        model.scan()
        try await wait { !model.scanning }
        precondition(model.roots.count==2 && model.unavailableRoots == [volume] && model.orders.count==2)
        precondition(model.previousOverview?.projects == 3 && model.errorMessage==nil)
        do {
            _ = try await CleanupPlanner.prepare(model,ChatArgs(action:"trash",all_closed:true))
            fatalError("未扫描到所有工作区时不得批量提交全部结单")
        } catch { precondition(error.localizedDescription.contains("未扫描")) }
        try fm.moveItem(at:offline,to:volume)
        model.scan()
        try await wait { !model.scanning }
        precondition(model.unavailableRoots.isEmpty && model.orders.count==3)
        model.openProjects(matching:ProjectFacets(workspace:root))
        model.toggleVisibleProjects()
        model.closeCheckedProjects()
        model.reviewCheckedProjects(keep:false)
        guard let confirm=model.confirmation, case .removeProjects(let manifests)=confirm.operation else { fatalError() }
        precondition(manifests.count==2)
        model.perform(confirm)
        try await wait { !model.working && model.batches.count==2 }
        precondition(model.orders.count==1 && model.previousOverview==nil)
        model.page = .recovery
        let batches = model.batches
        model.reviewRestore(batches)
        try await wait { !model.checkingRestore }
        guard let restore=model.confirmation, case .restoreMany(let selected)=restore.operation else { fatalError() }
        precondition(selected.count==2)
        let occupied = root.appendingPathComponent("海棠")
        try Data("同名新件".utf8).write(to:occupied)
        model.perform(restore)
        try await wait { !model.working }
        precondition(model.errorMessage != nil && !fm.fileExists(atPath:root.appendingPathComponent("小院").path))
        try fm.moveItem(at:occupied,to:temp.appendingPathComponent("移动冲突样本"))
        model.errorMessage = nil
        model.reviewRestore(batches)
        try await wait { !model.checkingRestore }
        model.perform(model.confirmation!)
        try await wait { !model.working && model.batches.isEmpty && model.orders.count == 3 }
        precondition(model.errorMessage == nil && model.page == .recovery)
        print("PASS 搜索索引、组合筛选、离线保留、重连、启动摘要、恢复前冲突整批拦截、两单恢复与刷新")
    }
}
#endif
