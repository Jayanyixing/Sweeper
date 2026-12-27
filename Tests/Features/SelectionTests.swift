#if ORDER_TESTS
import Foundation

@MainActor
enum SelectionTests {
    static func run() async throws {
        let fm = FileManager.default
        let root = WorkspaceScanner.canonicalRoot(fm.temporaryDirectory)!.appendingPathComponent("选择" + UUID().uuidString, isDirectory: true)
        let workspace = root.appendingPathComponent("工作区", isDirectory: true)
        let other = root.appendingPathComponent("只读盘点", isDirectory: true)
        let domain = "Selection." + UUID().uuidString
        let preferences = UserDefaults(suiteName: domain)!
        defer { preferences.removePersistentDomain(forName: domain); try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let repository = "工作区/output/海湾西/upstream/.git/config"
        for path in ["工作区/output/海湾东/a.PsD", "工作区/output/海湾东/.草稿/备份.psb",
                     "工作区/output/海湾西/b.pdf", repository, "工作区/output/海湾南/c.pdf",
                     "工作区/output/城北/d.pdf", "工作区/output/.隐蔽/展板.psd",
                     "只读盘点/海湾东/外部.psd", "工作区/说明.txt"] {
            let target = root.appendingPathComponent(path)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(path.utf8).write(to: target)
        }
        preferences.set([other.path], forKey: "readOnlyArtworkFolders")
        let model = Workspace(preferences: preferences, suggest: false)
        model.switchRoot(workspace)
        model.scan()
        for _ in 0..<500 {
            if !model.scanning && !model.artwork.loading { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(!model.scanning && !model.artwork.loading)
        let east = model.orders.first { $0.name == "海湾东" }!
        let west = model.orders.first { $0.name == "海湾西" }!
        let south = model.orders.first { $0.name == "海湾南" }!
        let north = model.orders.first { $0.name == "城北" }!
        let sources = model.projectSources.associated[east.id]!
        let documents = ProjectDocument.documents(east.projects.flatMap(\.files), adding:sources)
        precondition(sources.count == 2 && documents.count == 2 && Set(documents.map(\.id)).count == 2)
        precondition(model.projectSources.readOnly.count == 2)
        model.keyword = "psd"
        precondition(ProjectResults(model).items.count == 3 && ProjectResults(model).allowed == [east.id])
        model.keyword = "备份.psb"
        precondition(ProjectResults(model).allowed == [east.id])
        model.setPhase(.active, for: south)
        model.setPhase(.closed, for: west)
        precondition(model.phase(west) == .closed, "含嵌套版本库的项目无法单独确认结单")
        model.keyword = ""
        model.page = .projects
        let firstClosed = ProjectResults(model).closed
        precondition(firstClosed.map(\.id) == [west.id])
        model.reviewClosedProjects(firstClosed)
        guard case .removeProjects(let one) = model.confirmation?.operation else { fatalError("缺少已结单快捷确认") }
        precondition(one.map(\.projectKey) == [west.id] && one[0].repositoryPaths == ["output/海湾西/upstream/.git"])
        model.confirmation = nil
        model.keyword = "城北"
        model.reviewClosedProjects(firstClosed)
        precondition(model.confirmation == nil && model.errorMessage != nil)
        model.errorMessage = nil
        model.keyword = ""
        model.toggleVisibleProjects()
        precondition(model.markedProjects == [east.id,west.id,north.id])
        model.toggleVisibleProjects()
        precondition(model.markedProjects.isEmpty)
        model.keyword = "海湾"
        model.toggleVisibleProjects()
        precondition(model.markedProjects == [east.id, west.id])
        model.reviewCheckedProjects(keep: false)
        precondition(model.confirmation == nil)
        model.closeCheckedProjects()
        precondition(model.phase(east) == .closed && model.phase(south) == .active && model.phase(north) == .pending)
        precondition(model.closedSourceIDs == [east.id,west.id] && model.confirmation == nil)
        model.keyword = "海湾东"
        model.reviewCheckedProjects(keep: false)
        precondition(model.confirmation == nil, "不得使用已被过滤的勾选")
        model.keyword = "海湾"
        model.projectFilter = .closed
        model.toggleVisibleProjects()
        precondition(model.markedProjects.isEmpty)
        model.toggleVisibleProjects()
        precondition(model.markedProjects == [east.id, west.id], "已结单筛选全选漏掉了含嵌套版本库的项目")
        model.reviewCheckedProjects(keep: false)
        guard case .removeProjects(let list) = model.confirmation?.operation else { fatalError("缺少批量确认") }
        precondition(Set(list.map(\.projectKey)) == [east.id, west.id])
        model.confirmation = nil
        model.markedProjects.removeAll()
        model.projectFilter = nil
        let visibleClosed = ProjectResults(model).closed
        model.reviewClosedProjects(visibleClosed)
        guard case .removeProjects(let both) = model.confirmation?.operation else { fatalError("批量入口未生成清单") }
        precondition(Set(both.map(\.projectKey)) == [east.id,west.id] && model.markedProjects.isEmpty)
        model.confirmation = nil
        model.keyword = ""
        model.projectFilter = .pending
        model.toggleVisibleProjects()
        precondition(model.markedProjects == [north.id])
        model.closeCheckedProjects()
        precondition(model.projectFilter == .closed && ProjectResults(model).selected.map(\.id) == [north.id])
        precondition(model.phase(south) == .active && model.phase(north) == .closed)
        for path in ["工作区/output/海湾东/a.PsD", repository, "只读盘点/海湾东/外部.psd"] {
            precondition(fm.fileExists(atPath: root.appendingPathComponent(path).path))
        }
        model.page = .projects
        model.keyword = "海湾"
        model.page = .duplicates
        precondition(model.keyword.isEmpty)
        model.keyword = "材料"
        model.page = .cache
        precondition(model.keyword.isEmpty)
        model.keyword = "DS_Store"
        model.openArea(.workspaces)
        model.openArea(.cleanup)
        precondition(model.page == .cache && model.keyword == "DS_Store")
        model.openCleanup(.duplicates)
        precondition(model.keyword == "材料")
        model.openCleanup(.projects)
        precondition(model.keyword == "海湾")
        model.projectFilter = nil
        model.readOnlyFilter = true
        precondition(ProjectResults(model).items.count == 1 && ProjectResults(model).allowed.isEmpty)
        model.projectFilter = .closed
        precondition(!model.readOnlyFilter && ProjectResults(model).items.count == 2)
        model.scrollMemory.save(217,for:"history")
        precondition(model.scrollMemory.read("history") == 217 && model.scrollMemory.read("cache") == 0)
        let agent = root.appendingPathComponent("Documents/Codex/2026-12-27/小院",isDirectory:true)
        for name in ["media","uvcache","cut"] {
            let file = agent.appendingPathComponent("work/\(name)/测试.pdf")
            try fm.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
            try Data(name.utf8).write(to:file)
        }
        model.add([agent])
        precondition(model.scrollMemory.read("history") == 0)
        model.scan()
        for _ in 0..<500 {
            if !model.scanning && !model.artwork.loading { break }
            try await Task.sleep(for:.milliseconds(20))
        }
        let grouped = ProjectResults(model)
        precondition(grouped.clusters.count == 1 && grouped.clusters[0].items.count == 3)
        precondition(grouped.clusters[0].modified != nil && !grouped.allowed.contains(grouped.clusters[0].id))
        precondition(!model.orders.contains { $0.link != nil })
        func named(_ row:OrderRow, _ orders:[String]) -> ProjectResults.Item {
            let p = row.projects[0]
            var files = p.files
            for index in files.indices { files[index].registryOrder = orders[index % orders.count] }
            let annotated = ProjectInfo(id:p.id,files:files,bytes:p.bytes,reviewable:p.reviewable,manifest:p.manifest)
            return .order(OrderRow(link:nil,projects:[annotated]))
        }
        let byOrder = ProjectCluster.make(from:[named(west,["新街区"]),named(north,["新街区"]),named(east,["南区"])])
        precondition(byOrder.count == 1 && byOrder[0].name == "新街区" && byOrder[0].items.count == 2)
        precondition(ProjectCluster.make(from:[named(west,["其他"]),named(north,["新街区"])]).isEmpty)
        model.keyword = "uvcache"
        let filtered = ProjectResults(model)
        precondition(filtered.clusters.isEmpty && filtered.items.count == 1)
        model.project = filtered.items[0].id
        model.toggleVisibleProjects()
        precondition(model.markedProjects.count == 1 && model.markedProjects == filtered.allowed)
        model.closeCheckedProjects()
        model.reviewCheckedProjects(keep:false)
        guard case .removeProjects(let chosen) = model.confirmation?.operation else { fatalError("检查器打开时不能批量核对") }
        precondition(chosen.count == 1 && chosen[0].title == "uvcache")
        model.confirmation = nil
        print("PASS 独立页签记忆、只读筛选、同一任务归组、检查器中仅核对选中子项")
        print("PASS 按项目合并源文件、搜索筛选、全选与取消、跳过进行中和只读项目、批量结单、一次确认、取消不动文件")
    }
}
#endif
