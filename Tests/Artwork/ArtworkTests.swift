#if ARTWORK_TESTS
import Foundation
import Darwin

@main struct ArtworkTests {
    private static func check(_ valid: Bool, _ detail: String = "", line: UInt = #line) throws {
        if !valid { throw NSError(domain: "ArtworkIndex \(line) \(detail)", code: Int(line)) }
    }
    static func main() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: base) }
        func p(_ name: String) -> URL { base.appendingPathComponent(name) }
        func sample(_ name: String) throws {
            let file = p(name)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("任意样本".utf8).write(to: file)
        }
        let wanted = ["主/.北京钢梯复核/一.PSD", "主/output/.atelier_work/庭院/二.psB",
                      "主/嵌套/.三.pSd", "补/四.psd", "主/空文件.psd"]
        for name in wanted { try sample(name) }
        try Data().write(to: p(wanted.last!))
        for folder in [".git", ".codex", "Library", ".Trash", ".ssh", ".扫地机器人回收站", ".扫地机器人成果回收站",
                       ".扫地机器人项目回收站", "工具.app", "图库.photoslibrary", "node_modules", "扫地机器人"] {
            try sample("主/" + folder + "/排除.psd")
        }
        try sample("主/._元数据.psd")
        try sample("主/无扩展名")
        try sample("主/图纸.psd.bak")
        try sample("外/链接目标.psd")
        try fm.createSymbolicLink(at: p("主/外部链接.psd"), withDestinationURL: p("外/链接目标.psd"))
        try fm.createSymbolicLink(at: p("主/外部目录"), withDestinationURL: p("外"))
        try fm.linkItem(at: p(wanted[0]), to: p("补/同一个文件.psb"))
        try check(chmod(p(wanted[0]).path, 0) == 0)
        try sample("主/不可读/保护.psd")
        try check(chmod(p("主/不可读").path, 0) == 0)
        defer { _ = chmod(p("主/不可读").path, 0o700) }
        let index = try ArtworkIndex.scan(roots: [p("主"), p("主/嵌套"), p("主")],
                                           supplemental: [p("主"), p("补"), p("补"), p("主/外部目录"), p("不存在")])
        try check(index.files.count == wanted.count, "\(index.files.map(\.id)) \(index.inaccessible)")
        try check(index.files.filter(\.supplemental).count == 1)
        try check(index.files.first { $0.url.lastPathComponent == ".三.pSd" }?.root.lastPathComponent == "嵌套")
        try check(Set(index.inaccessible.map(\.lastPathComponent)) == ["不可读", "外部目录", "不存在"])
        for file in index.files {
            var st = stat()
            try check(lstat(file.id, &st) == 0 && st.st_size == file.bytes && st.st_blocks * 512 == file.allocated)
        }
        let home = fm.homeDirectoryForCurrentUser
        for folder in [home, home.appendingPathComponent("Library"), home.appendingPathComponent("Desktop"),
                       home.appendingPathComponent("Documents"), URL(fileURLWithPath: "/System"),
                       URL(fileURLWithPath: "/"), p("主/.codex"), p("主/图.app/内部")] {
            try check(!ArtworkIndex.allowedRoot(folder))
        }
        try check(ArtworkIndex.allowedRoot(p("主/.北京钢梯复核")))
        print("PASS 混合大小写、隐藏项目与工作目录、嵌套来源、硬链接去重、软链接与系统包排除、不可读目录提示、实际分配空间")
    }
}
#endif
