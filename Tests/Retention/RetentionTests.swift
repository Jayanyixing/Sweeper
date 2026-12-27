#if RETENTION_TESTS
import Foundation
import Darwin

@main struct RetentionTests {
    static func expect(_ ok: Bool, _ reason: String = "", line: UInt = #line) throws {
        if !ok { throw NSError(domain: "retention \(line) \(reason)", code: Int(line)) }
    }
    static func main() async throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temp) }
        let base = WorkspaceScanner.canonicalRoot(temp)!
        func url(_ path: String) -> URL { base.appendingPathComponent(path) }
        func exists(_ path: String) -> Bool { fm.fileExists(atPath: url(path).path) }
        func put(_ path: String, _ text: String = "内容") throws {
            try fm.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url(path))
        }
        let roots = [url("甲"), url("乙")]
        let final = "甲/output/庭院/终稿"
        let fixed = [final + "/方案.dwg", final + "/展板.psd", "甲/庭院/甲方原件/总图.dwg",
                     "甲/庭院/外部参照/底图.dwg", "甲/庭院/textures/map.jpg", "甲/庭院/.未扫描/资料.png",
                     "甲/庭院/附件.app/Contents/旧稿.dwg", "甲/庭院/脚本.py", "甲/庭院/排除.pdf"]
        let drafts = ["甲/tmp/庭院/草图.dwg", "甲/output/.atelier_work/庭院/旧模.3dm",
                      "甲/output/庭院/终稿副本/试排.psd", "甲/庭院/草稿.blend", "甲/庭院/过程.skp"]
        for path in fixed + drafts { try put(path, path) }
        try put("甲/独立/成果.pdf")
        try put("乙/前期/手绘.dwg")
        try put("乙/前期/客户原件/任务书.pdf")
        try put("乙/前期/旧版.dxf")
        try put("乙/前期/引用/占位.dat")
        let target = url("外部文件.txt")
        try Data("安全".utf8).write(to: target)
        try fm.createSymbolicLink(at: url("甲/庭院/链接"), withDestinationURL: target)
        func scan() async throws -> [SweepFile] {
            try await WorkspaceScanner.scan(roots: roots, minimumBytes: 1_000_000) { _, _ in }.files
        }
        func prepare() async throws -> RetentionPlan {
            let files = try await scan().filter { $0.project == "庭院" }
            let manifest = ProjectManifest.make(files: files)
            let shown = files.filter { $0.url.lastPathComponent != "排除.pdf" }
            return try RetentionPlan.prepare(project: manifest, files: shown, keeping: [url(final).path])
        }
        let store = RetentionStore(roots: roots)
        try expect(await store.listWithIssues().batches.isEmpty && !exists("甲/.扫地机器人成果回收站"))
        let plan = try await prepare()
        try expect(Set(plan.remove.map(\.id)) == Set(drafts.map { url($0).path }), plan.remove.map(\.id).description)
        try expect((try? RetentionPlan.prepare(project: plan.manifest, files: plan.keep + plan.remove, keeping: [])) == nil)
        try expect((try? RetentionPlan.prepare(project: plan.manifest, files: plan.keep + plan.remove,
                                               keeping: [url("乙/前期").path])) == nil)
        let collected = await store.collect([plan])
        try expect(collected.completed == drafts.count && collected.issues.isEmpty, collected.issues.description)
        try expect(fixed.allSatisfy(exists) && drafts.allSatisfy { !exists($0) })
        try expect(try Data(contentsOf: target) == Data("安全".utf8))
        let reboot = RetentionStore(roots: roots.reversed())
        let records = await reboot.listWithIssues()
        try expect(records.batches.count == 1 && records.issues.isEmpty, records.issues.description)
        let batch = records.batches[0]
        try expect(batch.id.hasPrefix("retain:") && Set(batch.paths) == Set(drafts.map { String($0.dropFirst(2)) }))
        try put(drafts[0], "新稿")
        try expect(await reboot.restore(batch.id).completed == 0 && !exists(drafts[1]))
        try expect(try Data(contentsOf: url(drafts[0])) == Data("新稿".utf8))
        try fm.moveItem(at: url(drafts[0]), to: url("另外保存.dwg"))
        let dir = url("甲/.扫地机器人成果回收站/" + String(batch.id.split(separator: ":").last!))
        try fm.moveItem(at: dir.appendingPathComponent("0.item"), to: roots[0].appendingPathComponent(batch.paths[0]))
        let interrupted = await reboot.listWithIssues()
        try expect(interrupted.batches.first?.count == drafts.count - 1 && !interrupted.issues.isEmpty)
        try expect(await store.trash(batch.id).completed == 0)
        let restored = await store.restore(batch.id)
        try expect(restored.completed == drafts.count - 1 && drafts.allSatisfy(exists), restored.issues.description)
        print("PASS 目录边界、跨目录旧稿隔离、隐藏与依赖保留、未展示项、重启冲突和中断续恢复")

        let changed = try await prepare()
        try put(drafts[1], "重写")
        try expect(await store.collect([changed]).completed == 0 && drafts.allSatisfy(exists))
        let inUse = try await prepare()
        let fd = open(url(drafts[2]).path, O_RDONLY | O_EXLOCK | O_NONBLOCK)
        try expect(fd >= 0)
        try expect(await store.collect([inUse]).completed == 0 && drafts.allSatisfy(exists))
        close(fd)
        try fm.linkItem(at: url(drafts[1]), to: url("硬链"))
        try expect(await store.collect([inUse]).completed == 0)
        try fm.removeItem(at: url("硬链"))
        let substitute = try await prepare()
        try fm.moveItem(at: url("甲/tmp/庭院"), to: url("目录本体"))
        try fm.createSymbolicLink(at: url("甲/tmp/庭院"), withDestinationURL: url("目录本体"))
        try expect(await store.collect([substitute]).completed == 0 && drafts.allSatisfy(exists))
        try fm.removeItem(at: url("甲/tmp/庭院"))
        try fm.moveItem(at: url("目录本体"), to: url("甲/tmp/庭院"))
        print("PASS 空选择、越界、变更、硬链、目录链接、占用拒绝")

        let merged = try await scan().filter { ["独立", "前期"].contains($0.project) }
        let manifests = Dictionary(grouping: merged, by: \.project).values.map { ProjectManifest.make(files: $0) }
        let orders = try RetentionPlan.prepareOrder(projects: manifests, files: merged,
                                                    keeping: [url("甲/独立/成果.pdf").path])
        try expect(orders.count == 2 && orders.contains { $0.remove.isEmpty })
        try expect((try? RetentionPlan.prepareOrder(projects: manifests, files: merged, keeping: [])) == nil)
        let order = await store.collect(orders)
        try expect(order.completed == 2 && exists("甲/独立/成果.pdf") && exists("乙/前期/客户原件/任务书.pdf"),
                   order.issues.description)
        let history = await reboot.listWithIssues()
        try expect(history.batches.count == 1 && history.issues.isEmpty, history.issues.description)
        let old = history.batches[0]
        let offline = RetentionStore(roots: [roots[1]])
        try expect(await offline.trash(old.id).completed == 0)
        try expect(await offline.restore(old.id).completed == 2 && exists("乙/前期/手绘.dwg"))
        let latest = try await scan().filter { ["独立", "前期"].contains($0.project) }
        let newPlans = try RetentionPlan.prepareOrder(
            projects: Dictionary(grouping: latest, by: \.project).values.map { ProjectManifest.make(files: $0) },
            files: latest, keeping: [url("甲/独立/成果.pdf").path])
        try expect(await store.collect(newPlans).completed == 2)
        let current = await store.listWithIssues().batches[0]
        let mock = url("模拟废纸篓")
        await store.useTestTrash { source in try FileManager.default.moveItem(at: source, to: mock) }
        try fm.moveItem(at: url("甲/独立/成果.pdf"), to: url("暂存"))
        try expect(await store.trash(current.id).completed == 0 && !exists("模拟废纸篓"))
        try fm.moveItem(at: url("暂存"), to: url("甲/独立/成果.pdf"))
        let trashed = await store.trash(current.id)
        try expect(trashed.completed == 2 && exists("模拟废纸篓") && exists("甲/独立/成果.pdf"), trashed.issues.description)
        print("PASS 多工作区订单、纯过程来源、保留件离线与移走拒绝、原位恢复、模拟废纸篓")

        let start = Date()
        let sampleCount = 2050
        try put("甲/批量/定稿.pdf")
        for i in 0..<sampleCount { try put("甲/批量/旧稿/草图\(i).dwg", "版本\(i)") }
        let large = try await scan().filter { $0.project == "批量" }
        let bigPlan = try RetentionPlan.prepare(project: ProjectManifest.make(files: large),
                                               files: large, keeping: [url("甲/批量/定稿.pdf").path])
        let bulk = await store.collect([bigPlan])
        try expect(bulk.completed == sampleCount && exists("甲/批量/定稿.pdf"), bulk.issues.description)
        let recovered = await reboot.listWithIssues()
        try expect(recovered.batches.count == 1 && recovered.batches.first?.count == sampleCount,
                   recovered.issues.description)
        let reopenedBatch = recovered.batches[0]
        let rollback = await reboot.restore(reopenedBatch.id)
        try expect(rollback.completed == sampleCount && exists("甲/批量/旧稿/草图2049.dwg"), rollback.issues.description)
        print("PASS 2050 份旧稿分批日志与恢复，共计 \(Date().timeIntervalSince(start)) 秒")
    }
}
#endif
