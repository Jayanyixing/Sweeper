#if ORDER_TESTS
import Foundation
import AppKit

@main struct OrderTests {
    @MainActor static func main() async throws {
        try HistoryTests.run()
        try await WorkflowTests.run()
        try ProjectSourcesTests.run()
        try await SelectionTests.run()
        var disk = DiskLog()
        let firstTime = Date(timeIntervalSince1970:1_800_000_000)
        func record(_ mins:Double,_ free:Int64) -> String? {
            disk.record(SpaceSample(time:firstTime.addingTimeInterval(mins * 60), free:free * 1_000_000_000, total:500_000_000_000),
                        rapid:10_000_000_000,low:30_000_000_000)
        }
        precondition(record(0,100) == nil && record(1,95) == nil)
        precondition(record(5,90)?.contains("近半小时") == true && record(6,87) == nil)
        precondition(record(40,87) == nil && record(44,29)?.contains("仅剩") == true)
        precondition(record(60,28) == nil && record(61,37) == nil && record(62,28) != nil)
        precondition(record(1800,25) != nil && disk.history.count == 1)
        print("PASS 30 分钟增长、低空间、冷却、恢复后再次提醒和采样过期")
        let fm = FileManager.default
        let area = WorkspaceScanner.canonicalRoot(fm.temporaryDirectory)!.appendingPathComponent("订单" + UUID().uuidString)
        try fm.createDirectory(at:area,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:area) }
        let a = area.appendingPathComponent("甲工作区",isDirectory:true)
        let b = area.appendingPathComponent("乙工作区",isDirectory:true)
        let c = area.appendingPathComponent("速查", isDirectory:true)
        let output = a.appendingPathComponent("output/锦岸里院终稿/客户交付/定稿.dwg")
        let source = a.appendingPathComponent("output/锦岸里院终稿/客户原件/素材.png")
        let draft = b.appendingPathComponent("tmp/锦岸里院渲染图/测试.jpg")
        let other = b.appendingPathComponent("tmp/其他项目/原始资料.txt")
        for url in [output,source,draft,other] {
            try fm.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
            try Data(url.path.utf8).write(to:url)
        }
        try fm.createDirectory(at:c,withIntermediateDirectories:false)
        let alias = area.appendingPathComponent("入口")
        try fm.createSymbolicLink(at:alias,withDestinationURL:c)
        let domain = UUID().uuidString
        let prefs = UserDefaults(suiteName:domain)!
        defer { prefs.removePersistentDomain(forName:domain) }
        let workspace = Workspace(preferences:prefs,suggest:false)
        func waitFor(_ check: ()->Bool) async throws {
            for _ in 0..<500 { if check() {return}; try await Task.sleep(for:.milliseconds(20)) }
            fatalError("timeout \(String(describing:workspace.errorMessage))")
        }
        workspace.add([a,b])
        workspace.scan()
        try await waitFor { !workspace.scanning }
        let inv = workspace.inventory!
        let choice = inv.proposals.first { $0.origins == 2 && $0.members.count == 2 }!
        let ids = Set(choice.members)
        precondition(workspace.orders.count==3 && workspace.links.isEmpty)
        precondition(workspace.linkProjects(name:"锦岸里院",ids:ids))
        let row = workspace.orders.first { $0.link != nil }!
        precondition(row.projects.count==2 && workspace.orders.count==2)
        precondition(!workspace.linkProjects(name:"二次合并",ids:ids))
        workspace.setPhase(.closed,for:row)
        precondition(workspace.phase(row) == .closed)
        workspace.reviewProjects([row.projects.first!])
        precondition(workspace.confirmation == nil)
        workspace.errorMessage = nil
        let reloaded = Workspace(preferences:prefs,suggest:false)
        reloaded.toggle(b,false)
        reloaded.scan()
        try await waitFor { !reloaded.scanning }
        precondition(reloaded.orders[0].missing==1 && reloaded.phase(reloaded.orders[0]) == .pending)
        reloaded.toggle(b,true)
        reloaded.scan()
        try await waitFor { !reloaded.scanning }
        let combined = reloaded.orders.first { $0.link != nil }!
        precondition(reloaded.phase(combined) == .closed)
        let otherRow = reloaded.orders.first { $0.link == nil }!
        do { _ = try RetentionChoice.plans(orders:[combined,otherRow],keeping:[output.path]); fatalError("跨单无留存放行") } catch {}
        let suggestions = FinalIndex(projects:combined.projects)
        precondition(suggestions.candidates.map(\.id) == [output.path])
        let plans = try RetentionChoice.plans(orders:[combined],keeping:[output.path])
        precondition(plans.flatMap(\.remove).map(\.id)==[draft.path])
        precondition(Set(plans.flatMap(\.keep).map(\.id)) == Set([source.path,output.path]))
        reloaded.beginRetention(combined.projects)
        reloaded.commitRetention(plans)
        try await waitFor { !reloaded.working && reloaded.batches.count==1 }
        let hold = reloaded.batches[0]
        precondition(hold.id.hasPrefix("retain:") && !fm.fileExists(atPath:draft.path) && fm.fileExists(atPath:output.path))
        reloaded.confirmation = Confirmation(operation:.restore(hold))
        reloaded.perform(reloaded.confirmation!)
        try await waitFor { !reloaded.working && reloaded.batches.isEmpty }
        precondition(fm.fileExists(atPath:draft.path))
        try Data(repeating:0,count:12345).write(to:draft)
        workspace.scan()
        try await waitFor { !workspace.scanning }
        let changed = workspace.orders.first { $0.link != nil }!
        precondition(workspace.phase(changed) == .pending)
        precondition(workspace.monitor.log.deltas.contains { $0.delta>0 && !$0.isNew })
        workspace.unlink(changed.link!.id)
        precondition(workspace.orders.count == 3 && workspace.links.isEmpty)
        // Saving a suggestion or editing a group must not dismiss the merge sheet.
        let savedGroups = Workspace(preferences: UserDefaults(suiteName:domain)!, suggest:false)
        savedGroups.add([a,b])
        savedGroups.scan()
        try await waitFor { !savedGroups.scanning }
        let current = savedGroups.inventory!
        let editor = LinkEditor()
        savedGroups.tool = .merge(current)
        editor.choose(name:choice.name,keys:Array(ids),suggestion:choice.id)
        editor.save(in:savedGroups,proposals:current.proposals)
        precondition(savedGroups.tool?.id == "merge" && editor.tab == 0 && editor.selection.isEmpty)
        let link = savedGroups.links.first!
        editor.choose(name:"新名称",keys:link.members,id:link.id)
        editor.save(in:savedGroups,proposals:current.proposals)
        precondition(savedGroups.tool?.id == "merge" && editor.tab == 2 && savedGroups.links.first?.name == "新名称")
        savedGroups.unlink(link.id)
        editor.choose(name:"手动选择",keys:Array(ids))
        editor.keyword = "锦岸"
        editor.save(in:savedGroups,proposals:current.proposals)
        precondition(savedGroups.tool?.id == "merge" && editor.tab == 1 && editor.selection.isEmpty &&
                     editor.name.isEmpty && editor.keyword == "锦岸")
        editor.choose(name:"重复",keys:Array(ids))
        editor.save(in:savedGroups,proposals:current.proposals)
        precondition(editor.issue != nil && editor.selection == ids && savedGroups.tool?.id == "merge")
        print("PASS 建议合并、调整成员、手动合并保留搜索、重复提交保留编辑状态")
        let accepted = FolderDrop.accepted([c,alias,draft,c])
        precondition(accepted.count == 1)
        workspace.selected = [output.path]
        workspace.acceptDrop(accepted)
        precondition(workspace.previewingDrop && workspace.selected == [output.path] && workspace.roots == [a,b])
        let preview = DropReader()
        await preview.scan(accepted,minimum:10)
        precondition(preview.result?.count == 0 && workspace.inventory?.count == 4)
        print("PASS 跨 Agent 匹配、手动合并拆分、进度持久化、来源缺失保护、跨来源保留终稿及原位恢复、返单重置、增量、速查不改原选项")
    }
}
#endif
