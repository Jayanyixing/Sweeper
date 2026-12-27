#if ORDER_TESTS
import Foundation

enum ProjectSourcesTests {
    static func run() throws {
        let a = URL(fileURLWithPath: "/甲工作区", isDirectory: true)
        let b = URL(fileURLWithPath: "/乙工作区", isDirectory: true)
        let extra = URL(fileURLWithPath: "/补充", isDirectory: true)
        func source(_ root: URL, _ path: String, _ allocated: Int64, extra: Bool = false) -> ArtworkFile {
            ArtworkFile(url: root.appendingPathComponent(path, isDirectory: false), root: root,
                        bytes: 1000 - allocated, allocated: allocated, modified: .distantPast, supplemental: extra)
        }
        func project(_ file: ArtworkFile, _ title: String, folder: String? = nil, blocked: Bool = false) -> ProjectInfo {
            let item = SweepFile(url: file.url, bytes: file.bytes, modified: file.modified, device: 1, inode: 1,
                                 project: title, isCache: false, protected: true, workspace: file.root)
            let url = folder.map { file.root.appendingPathComponent($0, isDirectory: true) } ?? file.url
            let entry = ProjectEntry(url: url, device: 1, inode: 1, parentInode: 2, isDirectory: folder != nil)
            let snapshot = ProjectManifest(workspace: file.root, projectKey: item.projectKey, title: title,
                                           entries: blocked ? [] : [entry], count: 1, bytes: file.bytes,
                                           fingerprint: "", blocker: blocked ? "清单不完整" : nil, embeddedApps: [])
            return ProjectInfo(id: item.projectKey, files: [item], bytes: file.bytes, reviewable: 0, manifest: snapshot)
        }

        let main = source(a, "output/庭院/项目.psd", 90)
        let hidden = source(a, "output/庭院/.过程/图.Psb", 80)
        let loose = source(b, "交付.psd", 70)
        let blocked = source(b, "工作室/草稿.psd", 60)
        let members = [project(main, "庭院", folder: "output/庭院"), project(loose, "根目录/交付.psd")]
        let link = OrderLink(id: UUID(), name: "合并", members: members.map(\.id))
        let merged = OrderRow(link: link, projects: members)
        let partial = OrderRow(link: nil, projects: [project(blocked, "工作室", blocked: true)])
        let orders = [merged, partial]
        let empty = ProjectSources(orders: orders, report: nil)
        precondition(empty.associated.isEmpty && empty.readOnly.isEmpty)

        let files = [main, hidden, loose, blocked,
                     source(extra, "庭院/排版/总图.PSD", 50, extra: true),
                     source(extra, "庭院/素材/二.psb", 40, extra: true),
                     source(a, "output/庭院二/三.psd", 30),
                     source(a, "output/.atelier_work/庭院/四.psd", 20),
                     source(b, "工作室/.隐藏.psd", 15),
                     source(extra, "零散.psd", 12, extra: true),
                     source(extra, "第二份.psb", 11, extra: true),
                     source(a, ".隐藏项目/归档/五.psd", 9),
                     source(a, "output/庭院/另加.psd", 8, extra: true)]
        let report = ArtworkIndex(files: files, skipped: 0, inaccessible: [])
        let sources = ProjectSources(orders: orders, report: report)
        precondition(sources.associated[merged.id]?.map(\.id) == [main.id, hidden.id, loose.id])
        precondition(sources.associated[partial.id]?.map(\.id) == [blocked.id])
        let groups = sources.readOnly
        precondition(groups.map(\.bytes) == [90, 30, 23, 20, 15, 9, 8])
        precondition(groups[0].name == "庭院" && groups[0].root.path == "/补充/庭院")
        precondition(groups[0].contains("总图.psd") && groups[0].contains("补充/庭院") && !groups[0].contains("三.psd"))
        precondition(groups[2].root.path == extra.path && groups[2].files.count == 2)
        precondition(groups[3].root.path == "/甲工作区/output/.atelier_work/庭院")
        precondition(groups[5].root.path == "/甲工作区/.隐藏项目")
        precondition(Set(groups.map(\.id) + orders.map(\.id)).count == groups.count + orders.count)
        let all = sources.associated.values.flatMap { $0 } + groups.flatMap(\.files)
        precondition(all.map(\.id).sorted() == files.map(\.id).sorted())
        let split = ProjectSources(orders: members.map { OrderRow(link: nil, projects: [$0]) } + [partial], report: report)
        precondition(split.associated[members[0].id]?.count == 2 && split.associated[members[1].id]?.count == 1)
        precondition(split.readOnly.map(\.id) == groups.map(\.id))
        print("PASS 项目源文件归属、合并拆分、目录边界、隐藏文件、只读散件归组及分配空间")
    }
}
#endif
