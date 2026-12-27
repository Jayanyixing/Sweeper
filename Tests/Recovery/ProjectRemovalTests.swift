#if PROJECT_REMOVAL_TESTS
import Foundation
import Darwin

@main struct ProjectRemovalTests {
    private static func expect(_ condition: Bool, _ reason: String = "", line: UInt = #line) throws {
        if !condition { throw NSError(domain: "project test \(line) \(reason)", code: Int(line)) }
    }
    static func main() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("工作区", isDirectory: true)
        let trash = base.appendingPathComponent("模拟废纸篓", isDirectory: true)
        try fm.createDirectory(at: trash, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        func url(_ s: String) -> URL { root.appendingPathComponent(s) }
        func put(_ s: String, _ text: String = "测试数据") throws {
            try fm.createDirectory(at: url(s).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url(s))
        }
        func exists(_ path: String) -> Bool { fm.fileExists(atPath: url(path).path) }
        let locations = ["甲", "output/甲", "output/.atelier_work/甲", "tmp/甲", "work/甲","outputs/甲"]
        for path in locations { try put(path + "/原件/平面.dwg", path) }
        try put("output/甲/.隐藏记录")
        try put("output/甲/工具/演算工具.app/Contents/Resources/数据.txt")
        let testTool = url("output/甲/工具/演算工具.app/Contents/MacOS/sleep")
        try fm.createDirectory(at: testTool.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: testTool)
        try put("保护/扫地机器人.app/Contents/Resources/资料")
        try put("保护/图纸.dwg")
        try put("乙/过程/分区.dwg")
        try put("丙/说明.txt")
        try put("单据.pdf")
        try put("仓库/.git/config")
        try put("仓库/图纸.dwg")
        try put("扫地机器人/界面.swift")
        let outsider = base.appendingPathComponent("链接外原件.txt")
        try Data("安全".utf8).write(to: outsider)
        try fm.createSymbolicLink(at: url("甲/仅链接"), withDestinationURL: outsider)
        let files = try await WorkspaceScanner.scan(root: root, minimumBytes: 1) { _, _ in }.files
        let manifests = Dictionary(grouping: files, by: \.project).mapValues { ProjectManifest.make(files: $0) }
        guard let a = manifests["甲"], let b = manifests["乙"], let c = manifests["丙"],
              let standalone = manifests["根目录/单据.pdf"], let repo = manifests["仓库"] else {
            throw NSError(domain: "项目分组错误 \(manifests.keys)", code: 1)
        }
        let vault = ".扫地机器人项目回收站"
        let store = ProjectRemoval(roots: [root])
        try expect(a.entries.count == locations.count && a.blocker == nil, a.blocker ?? "条目缺失")
        try expect(a.embeddedApps == ["output/甲/工具/演算工具.app"])
        try expect(manifests["保护"]?.blocker != nil)
        let runningTool = Process()
        runningTool.executableURL = testTool
        runningTool.arguments = ["20"]
        try runningTool.run()
        do {
            defer { if runningTool.isRunning { runningTool.terminate() }; runningTool.waitUntilExit() }
            let running = await store.collect([a])
            try expect(running.completed == 0 && running.issues.contains { $0.contains("正在使用") },
                       running.issues.description)
        }
        print("PASS 嵌入应用列名、运行中工具拒绝、扫地机器人自身拒绝")
        try expect(await store.listWithIssues().batches.isEmpty && !exists(vault))
        try expect(repo.blocker == nil && repo.repositoryPaths == ["仓库/.git"])
        let movedRepo = await store.collect([repo])
        try expect(movedRepo.completed == 1 && !exists("仓库"), movedRepo.issues.description)
        let repoBatch = await store.listWithIssues().batches[0]
        let repoRestore = await ProjectRemoval(roots: [root]).restore(repoBatch.id)
        try expect(repoRestore.completed == 1 && exists("仓库/.git/config"), repoRestore.issues.description)
        try expect(try Data(contentsOf: url("仓库/.git/config")) == Data("测试数据".utf8))
        try put("丙/新增.dwg")
        try expect((await store.collect([c])).completed == 0 && exists("丙/新增.dwg"))
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep")
        other.arguments = ["15"]
        other.standardInput = try FileHandle(forReadingFrom: url("乙/过程/分区.dwg"))
        try other.run()
        try (other.standardInput as? FileHandle)?.close()
        do {
            defer { if other.isRunning { other.terminate() }; other.waitUntilExit() }
            let busy = await store.collect([b])
            try expect(busy.completed == 0 && !busy.issues.isEmpty, "占用拒绝 \(busy)")
        }
        print("PASS 扫描变更、子进程占用、版本库整单隔离与重启恢复，查询不创建目录")
        let moved = await store.collect([a])
        try expect(moved.completed == 1 && moved.issues.isEmpty, moved.issues.description)
        try expect(locations.allSatisfy { !exists($0) } && exists("output/.atelier_work") && exists("tmp"))
        try expect(exists("乙/过程/分区.dwg") && exists("扫地机器人/界面.swift"))
        try expect(try Data(contentsOf: outsider) == Data("安全".utf8))
        let restarted = ProjectRemoval(roots: [root])
        let history = await restarted.listWithIssues()
        try expect(history.issues.isEmpty && history.batches.count == 1, history.issues.description)
        let record = history.batches[0]
        try expect(record.id.hasPrefix("project:") && Set(record.paths) == Set(locations) && record.count == a.count)
        try put("tmp/甲/冲突.txt")
        let conflict = await restarted.restore(record.id)
        try expect(conflict.completed == 0 && exists("tmp/甲/冲突.txt") && !exists("output/甲"))
        try fm.moveItem(at: url("tmp/甲"), to: url("另存"))
        let restored = await restarted.restore(record.id)
        try expect(restored.completed == 1 && locations.allSatisfy(exists), restored.issues.description)
        try expect(exists("output/甲/.隐藏记录") && exists("甲/仅链接"))
        try expect(exists("output/甲/工具/演算工具.app/Contents/Resources/数据.txt"))
        print("PASS 六处整单隔离、保留隐藏文件与软链自身、重启、冲突整单拒绝与完整恢复")
        let movedAgain = await restarted.collect([a])
        try expect(movedAgain.completed == 1, movedAgain.issues.description)
        let item = await restarted.listWithIssues().batches[0]
        let uuid = String(item.id.split(separator: ":").last!)
        try fm.moveItem(at: url(vault + "/" + uuid + "/0.item"), to: a.entries[0].url)
        let partial = await store.listWithIssues()
        try expect(partial.batches.first?.paths.count == locations.count - 1 && !partial.issues.isEmpty)
        try expect(await store.trash(item.id).completed == 0)
        let resumed = await store.restore(item.id)
        try expect(resumed.completed == 1 && locations.allSatisfy(exists), resumed.issues.description)
        print("PASS 部分移动重启识别、禁止部分批次进废纸篓、恢复未完成部分")
        try expect(await store.collect([standalone]).completed == 1 && !exists("单据.pdf"))
        let old = await store.listWithIssues().batches[0]
        let failure = await store.sendToTrash([b])
        try expect(failure.completed == 0 && !failure.issues.isEmpty && !exists("乙"))
        let pending = await store.listWithIssues().batches
        try expect(pending.count == 2)
        let failed = pending.first { $0.id != old.id }!
        try expect(await store.restore(failed.id).completed == 1)
        await store.useTestTrashWithResult { source in
            let renamed = trash.appendingPathComponent(source.lastPathComponent + " 2", isDirectory: true)
            try FileManager.default.moveItem(at: source, to: renamed)
            return renamed
        }
        let sent = await store.sendToTrash([b, repo])
        try expect(sent.completed == 2 && sent.issues.isEmpty && !exists("乙") && !exists("仓库"), sent.issues.description)
        try expect(await store.listWithIssues().batches.map(\.id) == [old.id])
        let trashedItems = try fm.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil)
        try expect(trashedItems.count == 2)
        try expect(trashedItems.contains { fm.fileExists(atPath: $0.appendingPathComponent("0.item/.git/config").path) })
        try expect(await store.restore(old.id).completed == 1 && exists("单据.pdf"))
        try expect(await store.restore("project:../").completed == 0)
        try expect(try Data(contentsOf: outsider) == Data("安全".utf8))
        print("PASS 单文件订单、模拟废纸篓失败留存、成功仅移动本次指定项目、未影响旧批次")

        let recent = await store.recentTrashBatches()
        try expect(recent.count == 2 && recent.allSatisfy { $0.id.hasPrefix("recent:project:") }, "缺少整单回执")
        let batch = recent.first { $0.paths == ["乙"] }!
        let repoItem = recent.first { $0.paths == ["仓库"] }!
        func returned(_ receipt: RecoveryBatch) -> URL {
            trash.appendingPathComponent(String(receipt.id.split(separator: ":").last!) + " 2")
        }
        func rejected(_ receipt: RecoveryBatch, _ why: String) async throws {
            do { try await store.validateRecentTrash(receipt) }
            catch {
                try expect(await store.restoreRecentTrash(receipt).completed == 0, why)
                return
            }
            throw NSError(domain: why, code: 2)
        }
        let exact = returned(batch)
        let file = exact.appendingPathComponent("0.item/过程/分区.dwg")
        let uuidInVault = vault + "/" + String(batch.id.split(separator: ":").last!)
        try expect(fm.fileExists(atPath: file.path) && !exists(uuidInVault))
        try expect(await restarted.restoreRecentTrash(batch).completed == 0, "其他会话不能使用回执")
        let forged = RecoveryBatch(id: batch.id, date: batch.date, count: batch.count, bytes: batch.bytes,
                                   paths: ["../其他位置"], workspace: root)
        try await rejected(forged, "伪造回执")
        try await store.validateRecentTrash(batch)
        let unavailable = base.appendingPathComponent("暂时离线")
        try fm.moveItem(at: root, to: unavailable)
        try await rejected(batch, "原工作区离线")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        try await rejected(batch, "工作区同名替换")
        try fm.removeItem(at: root)
        try fm.moveItem(at: unavailable, to: root)
        let openFile = try FileHandle(forReadingFrom: file)
        try await rejected(batch, "占用文件")
        try openFile.close()
        try put("乙/同名冲突")
        try await rejected(batch, "原位置冲突")
        try expect(exists("乙/同名冲突") && fm.fileExists(atPath: file.path) && !exists(uuidInVault))
        try fm.moveItem(at: url("乙"), to: url("冲突保留"))
        try fm.createDirectory(at: url(uuidInVault), withIntermediateDirectories: false)
        try await rejected(batch, "隔离区冲突")
        try fm.removeItem(at: url(uuidInVault))
        let displaced = trash.appendingPathComponent("移动后")
        try fm.moveItem(at: exact, to: displaced)
        try await rejected(batch, "不搜索移动过的批次")
        try fm.createSymbolicLink(at: exact, withDestinationURL: displaced)
        try await rejected(batch, "批次软链接")
        try fm.removeItem(at: exact)
        try fm.copyItem(at: displaced, to: exact)
        try await rejected(batch, "同名副本")
        try fm.removeItem(at: exact)
        try fm.moveItem(at: displaced, to: exact)
        let restoredRecent = await store.restoreRecentTrash(batch)
        try expect(restoredRecent.completed == 1 && exists("乙/过程/分区.dwg"), restoredRecent.issues.description)
        try expect(try Data(contentsOf: url("乙/过程/分区.dwg")) == Data("测试数据".utf8))
        try await rejected(batch, "回执不得重复使用")
        try expect(await store.recentTrashBatches() == [repoItem])
        let payload = returned(repoItem).appendingPathComponent("0.item/.git/config")
        let changed = try FileHandle(forWritingTo: payload)
        try changed.write(contentsOf: Data("篡改记录".utf8))
        try changed.close()
        try await rejected(repoItem, "同长度改写")
        try expect(await store.recentTrashBatches().isEmpty && !exists("仓库"))
        try expect(fm.fileExists(atPath: payload.path))
        try fm.removeItem(at: returned(repoItem))
        try await rejected(repoItem, "批次已清空")
        await store.useTestTrash { source in
            try FileManager.default.moveItem(at: source, to: trash.appendingPathComponent("没有系统回执"))
        }
        try expect(await store.sendToTrash([standalone]).completed == 1)
        try expect(await store.recentTrashBatches().isEmpty, "系统未返回地址，不得推测路径")
        print("PASS 系统返回改名批次按原路径恢复，拒绝占用、换名、同名冲突、软链接、替换、改写、清空、无地址及跨会话回执")
    }
}
#endif
