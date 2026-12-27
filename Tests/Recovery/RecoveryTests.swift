#if RECOVERY_TESTS
import Foundation
import Darwin
@main struct RecoveryTests {
    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        func url(_ path: String) -> URL { root.appendingPathComponent(path) }
        func put(_ path: String, _ text: String) throws {
            try fm.createDirectory(at: url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url(path))
        }
        func check(_ condition: Bool, _ detail: String = "", line: UInt = #line) throws {
            if !condition { throw NSError(domain: "Recovery test case \(line) \(detail)", code: Int(line)) }
        }
        try put("项目/说明.txt", "sample")
        try put("原件/保留.txt", "sample")
        try put("项目/.DS_Store", "scratch cache")
        let store = RecoveryStore(root: root)
        try check(try await store.list().isEmpty && !fm.fileExists(atPath: url(".扫地机器人回收站").path))
        let scan = try await WorkspaceScanner.scan(root: root, minimumBytes: 1) { _, _ in }
        try check(scan.duplicates.count == 1 && scan.files.count == 3)
        let group = scan.duplicates[0]
        let original = group.files[0]
        let copy = group.files[1]
        let cache = scan.files.first { $0.isCache }!
        let duplicateChoice = CleanupChoice(file: copy, keeper: original, digest: group.digest)
        let cacheChoice = CleanupChoice(file: cache, keeper: nil, digest: nil)
        try check(original.protected && !copy.protected)
        let outcome = try await store.collect([duplicateChoice, cacheChoice])
        try check(outcome.completed == 2 && outcome.issues.isEmpty, outcome.issues.description)
        let reopened = RecoveryStore(root: root)
        let list = try await reopened.list()
        try check(list.count == 1 && list.first?.count == 2 && list.first?.bytes == 19)
        try check(Set(list[0].paths) == Set(["项目/说明.txt", "项目/.DS_Store"]))
        try put("项目/说明.txt", "conflict")
        let partial = try await reopened.restore(list[0].id)
        try check(partial.completed == 1 && partial.issues.count == 1)
        try check(try Data(contentsOf: copy.url) == Data("conflict".utf8))
        try fm.moveItem(at: copy.url, to: url("冲突.txt"))
        try check(try await store.list().first?.count == 1)
        try check(try await store.restore(list[0].id).completed == 1)
        try check(try Data(contentsOf: copy.url) == Data("sample".utf8))
        try check(try await reopened.list().isEmpty)
        print("PASS 只读查询、隔离、重开、冲突拒绝、部分恢复与续恢复")

        func rejected(_ choices: [CleanupChoice], line: UInt = #line) async throws {
            let r = try await store.collect(choices)
            try check(r.completed == 0 && !r.issues.isEmpty, "未拒绝危险操作", line: line)
            try check(try await store.list().isEmpty, line: line)
        }
        try await rejected([CleanupChoice(file: copy, keeper: original, digest: String(repeating: "0", count: 64))])
        try await rejected([CleanupChoice(file: copy, keeper: nil, digest: nil)])
        try await rejected([CleanupChoice(file: original, keeper: copy, digest: group.digest)])
        try await rejected([duplicateChoice, CleanupChoice(file: original, keeper: copy, digest: group.digest)])
        try await rejected([CleanupChoice(file: copy, keeper: copy, digest: group.digest)])
        let fakeCache = SweepFile(url: copy.url, bytes: copy.bytes, modified: copy.modified,
            device: copy.device, inode: copy.inode, project: copy.project, isCache: true, protected: false, parentInode: copy.parentInode)
        try await rejected([CleanupChoice(file: fakeCache, keeper: nil, digest: nil)])
        try fm.linkItem(at: copy.url, to: url("链接.txt"))
        try await rejected([duplicateChoice])
        try fm.removeItem(at: url("链接.txt"))
        let lock = open(copy.url.path, O_RDONLY | O_CLOEXEC)
        try check(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0)
        try await rejected([duplicateChoice])
        close(lock)
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep")
        other.arguments = ["15"]
        other.standardInput = try FileHandle(forReadingFrom: copy.url)
        try other.run()
        do {
            defer { if other.isRunning { other.terminate() }; other.waitUntilExit() }
            try await rejected([duplicateChoice])
        }
        try fm.moveItem(at: copy.url, to: url("真实.txt"))
        try fm.createSymbolicLink(at: copy.url, withDestinationURL: url("真实.txt"))
        try await rejected([duplicateChoice])
        try fm.removeItem(at: copy.url)
        try fm.moveItem(at: url("真实.txt"), to: copy.url)
        try fm.moveItem(at: url("项目"), to: url("旧项目"))
        try fm.createDirectory(at: url("项目"), withIntermediateDirectories: false)
        try fm.moveItem(at: url("旧项目/说明.txt"), to: copy.url)
        try await rejected([duplicateChoice])
        try fm.moveItem(at: copy.url, to: url("旧项目/说明.txt"))
        try fm.removeItem(at: url("项目"))
        try fm.moveItem(at: url("旧项目"), to: url("项目"))
        try check(try await store.collect([duplicateChoice]).completed == 1)
        let batch = try await store.list()[0]
        try fm.moveItem(at: url("项目"), to: url("项目原目录"))
        try fm.createSymbolicLink(at: url("项目"), withDestinationURL: url("项目原目录"))
        try check(try await store.restore(batch.id).completed == 0)
        try fm.removeItem(at: url("项目"))
        try fm.createDirectory(at: url("项目"), withIntermediateDirectories: false)
        try check(try await store.restore(batch.id).completed == 0)
        try fm.removeItem(at: url("项目"))
        try fm.moveItem(at: url("项目原目录"), to: url("项目"))
        try check(try await store.restore(batch.id).completed == 1)
        // Emulate an interrupted operation by leaving only the first payload in the vault.
        try check(try await store.collect([duplicateChoice, cacheChoice]).completed == 2)
        let interrupted = try await store.list()[0]
        let dir = url(".扫地机器人回收站").appendingPathComponent(interrupted.id)
        try fm.moveItem(at: dir.appendingPathComponent("1.item"), to: cache.url)
        let resumed = RecoveryStore(root: root)
        try check(try await resumed.list().first?.paths == ["项目/说明.txt"])
        let log = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first { $0.pathExtension == "json" }!
        let intact = try Data(contentsOf: log)
        try Data("{}".utf8).write(to: log)
        var detected = false
        do { _ = try await resumed.restore(interrupted.id) } catch { detected = true }
        try check(detected && !fm.fileExists(atPath: copy.url.path))
        try intact.write(to: log)
        try check(try await resumed.restore(interrupted.id).completed == 1)
        print("PASS 子进程实际占用、模拟中断、篡改清单拒绝和日志续恢复")
        try put("原件/保留.txt", "edited")
        try await rejected([duplicateChoice])
        try put("项目/.DS_Store", "edited cache")
        try await rejected([cacheChoice])
        do {
            _ = try await store.restore("../项目")
            throw NSError(domain: "escape accepted", code: 1)
        } catch let error as NSError where error.domain != "escape accepted" {}
        print("PASS 保护文件、全选、伪缓存、摘要不符、占用、改动、链接、目录替换和路径越界拒绝")

        // Three independent workspaces have matching relative names. An invalid
        // vault in one must leave the other two readable and independently restorable.
        let roots = ["甲", "乙", "丙"].map { url($0) }
        for name in ["甲", "乙", "丙"] {
            try put(name + "/留存.txt", "Identical")
            try put(name + "/副本.txt", "Identical")
        }
        let combined = try await WorkspaceScanner.scan(roots: roots, minimumBytes: 1) { _, _ in }
        try check(combined.files.count == 6 && combined.duplicates.count == 1)
        let hash = combined.duplicates[0].digest
        func document(_ workspace: String, _ name: String) -> SweepFile {
            combined.files.first { $0.workspace.lastPathComponent == workspace && $0.url.lastPathComponent == name }!
        }
        let choices = ["甲", "乙", "丙"].map {
            CleanupChoice(file: document($0, "副本.txt"), keeper: document($0, "留存.txt"), digest: hash)
        }
        let stores = MultiRecovery(roots: roots)
        let across = CleanupChoice(file: choices[0].file, keeper: choices[1].keeper, digest: hash)
        let refused = try await stores.collect([across])
        try check(refused.completed == 0 && refused.issues.count == 1)
        try check(try await stores.list().isEmpty)
        let badVault = roots[2].appendingPathComponent(".扫地机器人回收站")
        try fm.createSymbolicLink(at: badVault, withDestinationURL: roots[0])
        let collected = try await stores.collect(choices)
        try check(collected.completed == 2 && collected.issues.count == 1, collected.issues.description)
        let reordered = MultiRecovery(roots: [roots[1], roots[0], roots[0], roots[2], url("离线")])
        let history = await reordered.listWithIssues()
        try check(history.batches.count == 2 && history.issues.count == 2)
        try check(Set(history.batches.map(\.id)).count == 2)
        try check(Set(history.batches.map { $0.workspace.lastPathComponent }) == ["甲", "乙"])
        try check(try await stores.list().map(\.id) == history.batches.map(\.id))
        let a = history.batches.first { $0.workspace.lastPathComponent == "甲" }!
        let b = history.batches.first { $0.workspace.lastPathComponent == "乙" }!
        let onlyB = MultiRecovery(roots: [roots[1]])
        var invalid = false
        do { _ = try await onlyB.restore(a.id) } catch { invalid = true }
        try check(invalid)
        try check(try await reordered.restore(a.id).completed == 1)
        try check(fm.fileExists(atPath: choices[0].file.url.path) && !fm.fileExists(atPath: choices[1].file.url.path))
        try check(try await onlyB.restore(b.id).completed == 1)
        try check(choices.allSatisfy { fm.fileExists(atPath: $0.file.url.path) })
        try fm.removeItem(at: badVault)
        try check(try await stores.list().isEmpty)
        print("PASS 多根同名分批、跨根拒绝、坏回收区与离线目录隔离、重排后独立恢复")
    }
}
#endif
