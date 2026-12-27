#if MANIFEST_TESTS
import Foundation
import Darwin

@main enum ManifestTests {
    static func main() async throws {
        let fm = FileManager.default
        let temp = WorkspaceScanner.canonicalRoot(fm.temporaryDirectory)!.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = temp.appendingPathComponent("工作甲", isDirectory: true)
        let other = temp.appendingPathComponent("工作乙", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }
        func write(_ path: String, data: String = "abc", in base: URL? = nil) throws -> URL {
            let url = (base ?? root).appendingPathComponent(path, isDirectory: false)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(data.utf8).write(to: url)
            return url
        }
        func expectFailure(_ work: () throws -> Void) {
            do { try work(); fatalError("未拦截异常项目") } catch {}
        }
        let source = try write("output/飞鸟/图纸.dwg")
        let hidden = try write("output/飞鸟/.未列出/.文件.txt", data: "hidden")
        let target = try write("飞鸟/其他工作区.dwg", data: "other", in: other)
        let link = source.deletingLastPathComponent().appendingPathComponent("外链")
        try fm.createSymbolicLink(at: link, withDestinationURL: other)
        var linkInfo = stat()
        precondition(lstat(link.path, &linkInfo) == 0)
        for file in ["tmp/飞鸟/过程稿.pdf", "output/.atelier_work/飞鸟/渲染.png", "work/飞鸟/项目.blend",
                     "outputs/飞鸟/预览.pdf", "飞鸟/备注.txt", "output/飞鸟副本/其他.pdf", "output/草图/预览.pdf",
                     "tmp/草图/.仅隐藏文件", "output/独立.dwg", "独立.dwg", "散文件.log", "tmp/杂项.log",
                     "outputs/单件.psd", "work/单件.psd", "output/.atelier_work/散项.log",
                     "output/版本库/说明.txt", "output/版本库/.git/config", "共享硬链/可见.txt",
                     "含应用/可见.txt", "含应用/测试.app/Contents/Info.plist", "含回收站/可见.txt",
                     "自身/说明.txt", "自身/工具/扫地机器人.app/Contents/Info.plist",
                     "云项目/说明.txt", "云项目/.云端文件.icloud", "顶层.app/Contents/Info.plist",
                     "含回收站/.扫地机器人项目回收站/旧批次/0.item", "含硬链/说明.txt"] {
            _ = try write(file)
        }
        let hard = try write("含硬链/硬链.png")
        try fm.linkItem(at: hard, to: root.appendingPathComponent("共享硬链/硬链.png"))
        let scan = try await WorkspaceScanner.scan(roots: [root, other], minimumBytes: 1_000) { _, _ in }
        let local = scan.files.filter { $0.workspace.path == root.path }
        func project(_ name: String) -> ProjectManifest {
            ProjectManifest.make(files: local.filter { $0.project == name })
        }
        let manifest = project("飞鸟")
        precondition(manifest.blocker == nil, manifest.blocker ?? "")
        precondition(manifest.entries.count == 6 && manifest.count == 8)
        precondition(manifest.bytes == 6 * 3 + 6 + linkInfo.st_size)
        precondition(manifest.projectKey == root.path + "\u{0}飞鸟")
        precondition(manifest.fingerprint == project("飞鸟").fingerprint)
        precondition(manifest.entries.allSatisfy { $0.isDirectory && $0.url.lastPathComponent == "飞鸟" })
        let encoded = try JSONEncoder().encode(manifest)
        try ProjectManifest.validate(try JSONDecoder().decode(ProjectManifest.self, from: encoded))
        precondition(ProjectManifest.make(files: scan.files.filter { $0.project == "飞鸟" }).blocker != nil)
        precondition(project("草图").entries.count == 1)
        let embedded = project("含应用")
        precondition(embedded.blocker == nil && embedded.embeddedApps == ["含应用/测试.app"] && embedded.count == 2)
        try ProjectManifest.validate(embedded)
        var fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(embedded)) as! [String:Any]
        fields["embeddedApps"] = [String]()
        let altered = try JSONDecoder().decode(ProjectManifest.self, from: JSONSerialization.data(withJSONObject: fields))
        expectFailure { try ProjectManifest.validate(altered) }
        let forged = SweepFile(url: root.appendingPathComponent("顶层.app/Contents/Info.plist"),
                               bytes: 3, modified: Date(), device: 0, inode: 0, project: "顶层.app",
                               isCache: false, protected: true, workspace: root)
        precondition(ProjectManifest.make(files: [forged]).blocker != nil)
        let repository = project("版本库")
        precondition(repository.blocker == nil && repository.repositoryPaths == ["output/版本库/.git"])
        precondition(repository.count == 2 && !local.contains { $0.id.contains("/.git/") })
        try ProjectManifest.validate(repository)
        var hiddenHistory = try JSONSerialization.jsonObject(with: JSONEncoder().encode(repository)) as! [String: Any]
        hiddenHistory.removeValue(forKey: "repositoryPaths")
        let omitted = try JSONDecoder().decode(ProjectManifest.self, from: JSONSerialization.data(withJSONObject: hiddenHistory))
        expectFailure { try ProjectManifest.validate(omitted) }
        _ = try write("output/版本库/.git/HEAD", data:"updated")
        expectFailure { try ProjectManifest.validate(repository) }
        precondition(project("版本库").fingerprint != repository.fingerprint)
        print("PASS 项目内版本库纳入整单清单，单文件模式不列内部文件，版本变更重新核对")
        for name in ["自身", "云项目", "含硬链", "含回收站", "根目录", "tmp", "output/.atelier_work"] {
            let blocked = project(name)
            precondition(!blocked.title.isEmpty && blocked.blocker != nil, name)
            expectFailure { try ProjectManifest.validate(blocked) }
        }
        for name in ["根目录/独立.dwg", "output/独立.dwg", "outputs/单件.psd", "work/单件.psd"] {
            let one = project(name)
            precondition(one.blocker == nil && one.entries.count == 1 && !one.entries[0].isDirectory, name)
            try ProjectManifest.validate(one)
        }
        _ = try write("output/飞鸟副本/新增.pdf")
        try Data("changed other workspace".utf8).write(to: target)
        try ProjectManifest.validate(manifest)
        let vault = root.appendingPathComponent(".扫地机器人项目回收站/批次", isDirectory: true)
        try fm.createDirectory(at: vault, withIntermediateDirectories: true)
        let heldApp = vault.appendingPathComponent("0.item", isDirectory: true)
        try fm.moveItem(at: embedded.entries[0].url, to: heldApp)
        try ProjectManifest.validate(embedded, locations: [heldApp])
        try fm.moveItem(at: heldApp, to: embedded.entries[0].url)
        try ProjectManifest.validate(embedded)
        var locations = manifest.entries.map(\.url)
        for index in locations.indices {
            let isolation = vault.appendingPathComponent("\(index).item", isDirectory: true)
            try fm.moveItem(at: locations[index], to: isolation)
            locations[index] = isolation
            try ProjectManifest.validate(manifest, locations: locations)
        }
        expectFailure { try ProjectManifest.validate(manifest) }
        for index in locations.indices.reversed() {
            let original = manifest.entries[index].url
            try fm.moveItem(at: locations[index], to: original)
            locations[index] = original
            try ProjectManifest.validate(manifest, locations: locations)
        }
        try ProjectManifest.validate(manifest)
        try Data("changed".utf8).write(to: hidden)
        expectFailure { try ProjectManifest.validate(manifest) }
        let fresh = project("飞鸟")
        precondition(fresh.blocker == nil)
        _ = try write("output/飞鸟/新增.txt")
        expectFailure { try ProjectManifest.validate(fresh) }
        try Data("abc".utf8).write(to: source, options: .atomic)
        precondition(project("飞鸟").blocker != nil)
        print("整单测试通过，六个项目目录，八个文件含隐藏项及一条软链接，跨区、散件、保护、隔离恢复、替换及新增校验通过。")

        if CommandLine.arguments.contains("--bulk") {
            let bulkFile = try write("大项目/锚点.txt")
            let data = Data("x".utf8)
            let folder = bulkFile.deletingLastPathComponent()
            for i in 0..<50_000 {
                try data.write(to: folder.appendingPathComponent("文件\(i).txt"))
            }
            let batch = try await WorkspaceScanner.scan(root: root, minimumBytes: 100_000) { _, _ in }
            let group = batch.files.filter { $0.project == "大项目" }
            precondition(group.count == 50_001)
            let start = Date()
            let large = ProjectManifest.make(files: group)
            precondition(large.blocker == nil && large.count == 50_001)
            let validate = Date()
            try ProjectManifest.validate(large)
            print("50001 个文件生成清单 \(validate.timeIntervalSince(start)) 秒，复核 \(Date().timeIntervalSince(validate)) 秒。")
        }
    }
}
#endif
