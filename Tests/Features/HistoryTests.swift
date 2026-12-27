#if ORDER_TESTS
import Foundation

@MainActor enum HistoryTests {
    static func run() throws {
        let root = URL(fileURLWithPath: "/甲工作区", isDirectory: true)
        let other = URL(fileURLWithPath: "/乙工作区", isDirectory: true)
        func batch(_ id: String, _ second: Double, _ paths: [String], _ count: Int, in workspace: URL) -> RecoveryBatch {
            RecoveryBatch(id: id, date: Date(timeIntervalSince1970: second), count: count, bytes: Int64(count * 100),
                          paths: paths, workspace: workspace)
        }
        let receipt = batch("recent:project:A", 4, ["交付/整单"], 23, in: other)
        let project = batch("project:B", 3, ["设计/庭院", "tmp/庭院"], 7, in: root)
        let files = batch("B/1", 2, ["a", "b", "c", "庭院/终稿.PSD"], 4, in: root)
        let drafts = batch("retain:C", 1, ["tmp/检查稿"], 1, in: other)
        let batches = [drafts, files, project, receipt]
        let selection = HistorySelection()
        let rows = selection.filter.rows(in: batches)
        precondition(rows.map(\.batch) == [receipt, project, files, drafts])
        precondition(HistoryFilter(kind: .project).rows(in: batches).map(\.batch) == [receipt, project])
        precondition(HistoryFilter(kind: .project, location: .vault).rows(in: batches).map(\.batch) == [project])
        precondition(HistoryFilter(query: " 乙工作区 ", kind: .retain).rows(in: batches).map(\.batch) == [drafts])
        let matched = HistoryFilter(query: "甲工作区/庭院/终稿.psd").rows(in: batches)
        precondition(matched.count == 1 && matched.first?.preview == "/甲工作区/庭院/终稿.PSD")
        precondition(HistoryFilter(query: "不存在").rows(in: batches).isEmpty)

        let summary = HistorySummary(batches: batches)
        precondition(Set(summary.lines.map(\.id)).count == summary.lines.count)
        precondition(summary.lines.filter { !$0.isHeading }.map(\.text) == summary.batches.flatMap { b in b.paths.map(b.originalPath) })
        precondition(summary.count == 35 && summary.bytes == 3500 && !summary.canTrash)
        precondition(!HistorySummary(batches: [receipt]).canTrash && !HistorySummary(batches: []).canTrash)
        precondition(HistorySummary(batches: [project, drafts, files]).canTrash)
        selection.setAll(true, rows: rows)
        selection.expanded.insert(project.id)
        selection.filter.location = .trash
        selection.reconcile(rows: selection.filter.rows(in: batches), batches: batches)
        precondition(selection.checked == [receipt.id: receipt] && selection.expanded.contains(project.id))
        selection.filter = HistoryFilter()
        selection.reconcile(rows: rows, batches: batches)
        precondition(selection.checked.count == 1, "清除筛选不能重新勾选曾隐藏的批次")
        selection.setChecked(true, for: files)
        let changed = batch(files.id, 2, ["b","c","d","e"], 4, in: root)
        precondition(!selection.isChecked(changed))
        selection.reconcile(rows: selection.filter.rows(in: [changed]), batches: [changed])
        precondition(selection.checked.isEmpty && selection.expanded.isEmpty)
        selection.filter.query = "庭院"
        selection.reset()
        precondition(selection.filter == HistoryFilter())

        func manifest(_ id: String, _ workspace: URL, _ name: String) -> ProjectManifest {
            let entry = ProjectEntry(url: workspace.appendingPathComponent(name, isDirectory: true),
                                     device: 1, inode: 1, parentInode: 2, isDirectory: true)
            return ProjectManifest(workspace: workspace, projectKey: id, title: name, entries: [entry],
                                   count: 7, bytes: 700, fingerprint: name, blocker: nil, embeddedApps: [])
        }
        let original = manifest("A", root, "确认时的原件")
        let second = manifest("B", other, "终稿")
        let extra = manifest("C", other, "独立来源")
        let members = [manifest("A", root, "刷新后的路径"), second].map {
            ProjectInfo(id: $0.projectKey, files: [], bytes: $0.bytes, reviewable: 0, manifest: $0)
        }
        let order = OrderRow(link: OrderLink(id: UUID(), name: "合并订单", members: ["A", "B"]), projects: members)
        let groups = RemovalOrder.group([extra, second, original], by: [order])
        precondition(groups.count == 2 && groups[0].name == order.name && groups[0].sources.count == 2)
        precondition(groups.flatMap(\.sources).flatMap(\.entries).map(\.url) == [original, second, extra].flatMap(\.entries).map(\.url))
        print("PASS 回收记录搜索、类型与位置、选择过期、会话恢复限制、整单确认范围")
    }
}
#endif
