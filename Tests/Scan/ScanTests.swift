#if SCAN_TESTS
import Foundation
import Darwin
import CryptoKit
import Synchronization

@main
enum ScanTests {
    static func main() async throws {
        let manager = FileManager.default
        guard let temp = WorkspaceScanner.canonicalRoot(manager.temporaryDirectory),
              WorkspaceScanner.canonicalRoot(temp)?.path == temp.path else { fatalError("临时目录规范化失败") }
        let root = temp
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        func write(_ path: String, _ data: Data = Data([17])) throws -> URL {
            let file = root.appendingPathComponent(path)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
            return file
        }
        let big = Data(repeating: 0x61, count: 1_234_567)
        var different = big
        different[120_000] = 0x62
        let first = try write("output/飞鸟/客户原始资料/原始.pdf", big)
        let second = try write("tmp/飞鸟/副本.pdf", big)
        _ = try write("output/.atelier_work/飞鸟/另一个.pdf", different)
        _ = try write("output/飞鸟/不同.pdf", Data(repeating: 0x62, count: big.count))
        _ = try write("output/飞鸟/小文件.txt", Data("a".utf8))
        _ = try write("output/飞鸟/小文件副本.txt", Data("a".utf8))
        for name in [".DS_Store", "飞鸟/__pycache__/foo.cpython-312.pyc", "飞鸟/.build/apple/debug/A.build/mod.o"] {
            _ = try write(name)
        }
        for name in ["飞鸟/.build/checkouts/a/debug/mod.o", "飞鸟/模型.blend", "飞鸟/node_modules/依赖.png",
                     "飞鸟/main.swift", "飞鸟/__pycache__/demo.jpg", "飞鸟/图纸.dwg", "飞鸟/原始资料/.DS_Store"] {
            _ = try write(name)
        }
        for name in ["扫地机器人/不扫描.txt", ".扫地机器人回收站/不扫描.txt", ".git/不扫描.txt",
                     ".hidden/不扫描.txt", ".隐藏文件", "Tool.app/Contents/不扫描.txt", "云.icloud"] {
            _ = try write(name, big)
        }
        let linked = try write("硬链一.pdf", big)
        try manager.linkItem(at: linked, to: root.appendingPathComponent("硬链二.pdf"))
        try manager.createSymbolicLink(at: root.appendingPathComponent("符号链接.pdf"), withDestinationURL: second)
        try manager.createSymbolicLink(at: root.appendingPathComponent("目录链接"), withDestinationURL: root)
        let locked = try write("只读.txt", Data("c".utf8))
        guard chmod(locked.path, 0o444) == 0 else { fatalError("chmod") }
        let unreadable = try write("不可读.txt", big)
        guard chmod(unreadable.path, 0) == 0 else { fatalError("chmod") }
        let result = try await WorkspaceScanner.scan(root: root, minimumBytes: 2, progress: {_,_ in})
        func check(_ success: Bool, _ message: String) {
            if !success { fatalError("\(message) files=\(result.files.map { $0.url.lastPathComponent }) skipped=\(result.skipped)") }
        }
        check(result.files.count == 17, "文件数错误")
        check(result.files.allSatisfy { $0.workspace.path == root.path }, "单工作区归属错误")
        for file in result.files {
            var parent = stat()
            check(lstat(file.url.deletingLastPathComponent().path, &parent) == 0 && file.parentInode == parent.st_ino,
                  "父目录身份错误")
        }
        let diagnostics = result.diagnostics
        let sampledBytes: Int64 = 3 * 32 * 1024
        check(result.skipped == 12 && diagnostics.skipped == 12, "未计入跳过项")
        check(diagnostics.counts == [.excluded: 6, .notDownloaded: 1, .link: 4, .unreadable: 1],
              "跳过原因错误 \(diagnostics.counts)")
        check(diagnostics.workspaces.count == 1 && diagnostics.workspaces[0].fileCount == 17, "工作区计数错误")
        check(diagnostics.issueCount == 1 && diagnostics.workspaces[0].issues.map(\.location) == ["不可读.txt"],
              "正常排除被当成了问题")
        check(diagnostics.sampledFiles == 4 && diagnostics.verifiedFiles == 3, "误计抽样或全文校验")
        check(diagnostics.bytesRead == 4 * sampledBytes + 3 * Int64(big.count), "实际读取量错误")
        check(result.duplicates.count == 1, "比对错误")
        let group = result.duplicates[0]
        let digest = SHA256.hash(data: big).map { String(format: "%02x", $0) }.joined()
        check(group.digest == digest, "哈希不符")
        check(group.files.map { $0.id } == [first.path, second.path], "保留优先级")
        check(group.files[0].protected && !group.files[1].protected, "客户源件保护")
        check(result.files.filter { $0.isCache }.count == 3, "缓存识别")
        check(result.files.filter { $0.protected }.count == 9, "保护数量")
        check(result.files.filter { $0.project == "飞鸟" }.count == 15, "项目错误")
        check(!result.files.contains { $0.protected && $0.isCache }, "保护冲突")
        let small = try await WorkspaceScanner.scan(root: root, minimumBytes: 0, progress: {_,_ in})
        check(small.duplicates.map { $0.files.count }.sorted() == [2, 2, 10], "小文件或全保护组错误")
        do {
            _ = try await WorkspaceScanner.scan(root: root.appendingPathComponent("目录链接"), minimumBytes: 0, progress: {_,_ in})
            fatalError("拒绝符号链接根目录")
        } catch is CocoaError {}
        let task = Task { try await WorkspaceScanner.scan(root: root, minimumBytes: 1, progress: {_,_ in}) }
        task.cancel()
        do { _ = try await task.value; fatalError("取消失败") } catch is CancellationError {}
        do {
            _ = try await WorkspaceScanner.scan(root: root, minimumBytes: 1) { count, _ in
                if count > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
            fatalError("比对阶段取消失败")
        } catch is CancellationError {}
        // Hidden files interspersed with directories must not suppress the next sibling tree.
        let siblings = root.appendingPathComponent("并列文件夹")
        for i in 0..<48 {
            _ = try write("并列文件夹/.ignore\(i)")
            _ = try write("并列文件夹/项目\(i)/可见.txt")
            _ = try write("并列文件夹/项目\(i)/.ignored/不可见.txt")
        }
        let mixed = try await WorkspaceScanner.scan(root: siblings, minimumBytes: 1024) { _, _ in }
        precondition(mixed.files.count == 48 && mixed.files.allSatisfy { $0.url.lastPathComponent == "可见.txt" },
                     "跳过普通文件时漏掉了同级文件夹")
        check(mixed.diagnostics.counts == [.excluded: 96] && mixed.diagnostics.issueCount == 0 &&
              mixed.diagnostics.bytesRead == 0, "排除目录应按入口计数，阈值以下不读取内容")
        try manager.removeItem(at: siblings)
        // Prefix-sharing roots are distinct. Nested and repeated selections are counted once,
        // even when the user selects a child before its parent.
        let firstRoot = root.appendingPathComponent("工作区/CAD", isDirectory: true)
        let nestedRoot = firstRoot.appendingPathComponent("output/飞鸟", isDirectory: true)
        let otherRoot = root.appendingPathComponent("工作区/CAD 副本", isDirectory: true)
        let source = try write("工作区/CAD/output/飞鸟/客户原件.pdf", big)
        let duplicate = try write("工作区/CAD 副本/tmp/飞鸟/预览.pdf", big)
        _ = try write("工作区/CAD 副本/output/.atelier_work/飞鸟/不同.pdf", different)
        _ = try write("工作区/CAD/说明.txt", Data("文字".utf8))
        let visits = Mutex([URL]())
        let combined = try await WorkspaceScanner.scan(
            roots: [nestedRoot, firstRoot, otherRoot, firstRoot, nestedRoot], minimumBytes: 2,
            visiting: { url, index, total in
                visits.withLock {
                    precondition(total == 2 && index == $0.count + 1, "回调顺序或工作区总数错误")
                    $0.append(url)
                }
            }
        ) { _, status in
            precondition(!status.contains("客户原件") && !status.contains("飞鸟") && !status.contains("/private/"),
                         "进度消息泄露路径")
        }
        let reports = combined.diagnostics.workspaces
        check(visits.withLock { $0 == reports.map(\.workspace) } && reports.count == 2, "工作区回调与最终报告不符")
        for report in reports {
            let n = report.workspace == firstRoot ? 1 : 2
            check(report.fileCount == 2 && report.sampledFiles == n && report.verifiedFiles == n &&
                  report.bytesRead == Int64(n) * (sampledBytes + Int64(big.count)), "跨工作区分摊了错误的读取量")
        }
        check(combined.files.count == 4 && Set(combined.files.map(\.id)).count == 4, "父子或重复工作区重复计入")
        check(Set(combined.files.map { $0.workspace.path }) == [firstRoot.path, otherRoot.path], "工作区归属错误")
        check(combined.files.filter { $0.project == "飞鸟" }.count == 3, "同名项目被添加前缀或错分")
        check(combined.files.first { $0.project == "根目录" }?.workspace.path == firstRoot.path, "根文件归属错误")
        check(combined.duplicates.count == 1 && combined.duplicates[0].digest == digest, "跨工作区全文比对错误")
        check(combined.duplicates[0].files.map(\.id) == [source.path, duplicate.path], "跨工作区保留顺序错误")
        do {
            _ = try await WorkspaceScanner.scan(roots: [firstRoot, root.appendingPathComponent("不存在")],
                                                minimumBytes: 1) { _, _ in }
            fatalError("根目录不可读时应报告错误")
        } catch is CocoaError {}
        try manager.removeItem(at: root.appendingPathComponent("工作区"))
        // A denied subtree contributes a single issue. A hidden cloud placeholder
        // and a FIFO are intentionally skipped without reading their contents.
        let checks = root.appendingPathComponent("异常样本", isDirectory: true)
        let folder = try write("异常样本/访问受限/内容.txt").deletingLastPathComponent()
        defer { _ = chmod(folder.path, 0o700) }
        guard chmod(folder.path, 0) == 0 else { fatalError("目录权限设置失败") }
        _ = try write("异常样本/.未下载.pdf.icloud")
        guard mkfifo(checks.appendingPathComponent("管道").path, 0o600) == 0 else { fatalError("创建管道失败") }
        for path in ["凭证/私有记录.txt", "token.json", "名称\u{202E}.txt"] {
            let file = try write("异常样本/" + path)
            guard chmod(file.path, 0) == 0 else { fatalError("设置不可读文件失败") }
        }
        let denied = try await WorkspaceScanner.scan(root: checks, minimumBytes: 1) { _, _ in }
        let deniedReport = denied.diagnostics.workspaces[0]
        check(denied.files.isEmpty && deniedReport.counts == [.unreadable: 4, .notDownloaded: 1, .unsupported: 1],
              "子目录或特殊项计数错误 \(deniedReport.counts)")
        check(deniedReport.issues.filter(\.isDirectory).map(\.location) == ["访问受限"] &&
              deniedReport.issues.filter { !$0.isDirectory }.allSatisfy { $0.location == "文件名已隐藏" },
              "问题样本缺失或暴露敏感名称")
        for i in 0..<9 {
            let file = try write("异常样本/受限文件\(i).txt")
            guard chmod(file.path, 0) == 0 else { fatalError("设置不可读文件失败") }
        }
        let limited = try await WorkspaceScanner.scan(root: checks, minimumBytes: 1) { _, _ in }
        check(limited.diagnostics.issueCount == 13 && limited.diagnostics.workspaces[0].issues.count == 6,
              "问题样本限额影响真实总数")
        guard chmod(folder.path, 0o700) == 0 else { fatalError("恢复目录权限失败") }
        try manager.removeItem(at: checks)

        // Changes just before and after hashing must not leave stale cache or duplicate candidates.
        let changing = root.appendingPathComponent("校验变化", isDirectory: true)
        let deleted = try write("校验变化/已移除.txt", big)
        let replaced = try write("校验变化/改写.txt", big)
        let stable = try write("校验变化/未修改.txt", big)
        let changed = try await WorkspaceScanner.scan(root: changing, minimumBytes: 1) { _, phase in
            if phase == "正在比对同尺寸文件" { precondition(unlink(deleted.path) == 0) }
            if phase == "正在复核重复文件" {
                // Rewrite a byte in place, then restore mtime with nanosecond precision.
                let fd = open(replaced.path, O_WRONLY | O_NOFOLLOW_ANY)
                var info = stat(), byte: UInt8 = 0x42
                precondition(fd >= 0 && fstat(fd, &info) == 0)
                precondition(pwrite(fd, &byte, 1, 120_000) == 1)
                precondition(futimens(fd, [info.st_atimespec, info.st_mtimespec]) == 0)
                precondition(close(fd) == 0)
            }
        }
        check(changed.duplicates.isEmpty && changed.files.map(\.id) == [stable.path], "变动文件仍进入结果")
        check(changed.diagnostics.counts == [.changed: 2] && changed.diagnostics.workspaces[0].fileCount == 1 &&
              changed.diagnostics.verifiedFiles == 2 && changed.diagnostics.bytesRead == 2 * (Int64(big.count) + sampledBytes),
              "变动文件或校验工作量计数错误")
        // Truncate both candidates after the first descriptor is checked. Only one byte
        // is returned before EOF, and the second candidate fails its initial check.
        try big.write(to: replaced)
        let truncated = try await WorkspaceScanner.scan(root: changing, minimumBytes: 1) { _, phase in
            if phase.hasPrefix("正在校验文件") {
                precondition(truncate(replaced.path, 1) == 0 && truncate(stable.path, 1) == 0)
            }
        }
        check(truncated.files.isEmpty && truncated.duplicates.isEmpty && truncated.diagnostics.counts == [.changed: 2] &&
              truncated.diagnostics.sampledFiles == 2 && truncated.diagnostics.verifiedFiles == 0 &&
              truncated.diagnostics.bytesRead == 2 * sampledBytes + 1, "未准确记录中途截断的实际读取量")
        do {
            _ = try await WorkspaceScanner.scan(roots: [changing], minimumBytes: 1,
                visiting: { _, _, _ in withUnsafeCurrentTask { $0?.cancel() } }) { _, _ in
                    fatalError("工作区开始时取消后仍在扫描")
                }
            fatalError("工作区取消无效")
        } catch is CancellationError {}
        do {
            _ = try await WorkspaceScanner.scan(root: changing, minimumBytes: 1) { _, phase in
                if phase.hasPrefix("正在校验文件") { withUnsafeCurrentTask { $0?.cancel() } }
            }
            fatalError("读取前取消无效")
        } catch is CancellationError {}
        do {
            _ = try await WorkspaceScanner.scan(root: changing, minimumBytes: 1) { _, phase in
                if phase == "正在比对同尺寸文件" {
                    let moved = changing.appendingPathExtension("moved")
                    precondition(rename(changing.path, moved.path) == 0)
                    precondition(mkdir(changing.path, 0o700) == 0)
                }
            }
            fatalError("比对中替换根目录应报告错误")
        } catch is CocoaError {}
        try manager.removeItem(at: changing.appendingPathExtension("moved"))
        try manager.removeItem(at: changing)
        print("跳过分类、样本脱敏与上限、读取量、工作区进度和同尺寸改写复核通过。")
        print("跨工作区、嵌套去重、同名项目、不可读根目录及 48 个并列目录回归通过。")
        if CommandLine.arguments.contains("--bulk") {
            for i in 0..<2500 {
                _ = try write("output/飞鸟/中间成果/图纸预览/文件\(i).jpg", Data(String(i).utf8))
            }
            let start = Date()
            let bulk = try await WorkspaceScanner.scan(root: root, minimumBytes: 1_024) { _, _ in }
            check(bulk.files.count == result.files.count + 2500, "大量文件漏扫")
            print("2500 份小文件另加样本扫描用时 \(Date().timeIntervalSince(start)) 秒")
        }
        print("扫描测试通过，\(result.files.count) 个文件，\(result.skipped) 项跳过，\(result.duplicates.count) 组大文件重复。")
    }
}
#endif
