import Foundation
import Darwin

private let retentionVault = ".扫地机器人成果回收站"

// Only individual files that were shown for this project can be moved.
// Unlisted files and directories are never removal candidates, even if empty.
struct RetentionPlan: Sendable {
    let manifest: ProjectManifest
    let keep: [SweepFile]
    let remove: [SweepFile]
    let forced: Set<String>
    // Keep the synthesized initializer private. Automatic protections do not
    // substitute for a deliberate selection in the confirmation sheet.
    fileprivate let witnesses: [SweepFile]

    private static let editable: Set<String> = [
        "dwg", "dxf", "dwf", "dwfx", "dgn", "dwt", "rvt", "rfa", "skp", "3dm", "blend",
        "ifc", "fbx", "obj", "stl", "glb", "gltf", "max", "pln", "psd", "psb", "ai", "indd",
        "pdf", "docx", "xlsx", "pptx", "doc", "xls", "ppt", "zip", "7z", "rar", "tif", "tiff",
        "jpg", "jpeg", "png", "webp", "heic", "bmp", "gif", "svg", "eps", "mp4", "mov", "m4v",
        "avi", "wav", "mp3", "txt", "md", "csv", "bak", "sv$", "blend1", "skb"
    ]
    private static let reserved: Set<String> = [
        "node_modules", "dependencies", "dependency", "vendor", "venv", "site-packages",
        "resources", "frameworks", "plugins", "lib", "include", "maps", "links", "assets", "data",
        "input", "inputs", "raw", "refs", "ref", "library", "libraries", "fonts", "blocks", "cadlib",
        "images", "support", "models", "components", "materials", "externals", "imports", "incoming",
        "扫地机器人", "资料", "图块", "底稿", "附件", "来图", "来件", "参考", "引用", "链接", "字体", "构件", "图层标准", "资料库", "参照", "外部文件"
    ]
    private static let protectedWords = [
        "客户", "甲方", "委托方", "原始", "原件", "原图", "原稿", "原档", "原版", "原文件", "原资料",
        "源件", "源稿", "源文件", "源图", "提供资料", "微信", "上传", "收到", "合同", "底图", "素材",
        "外部参照", "外部引用", "外部链接", "外链", "外参", "依赖", "参考文件", "参照文件", "贴图", "纹理", "材质", "提供文件", "外部资源", "客户资料",
        "族库", "图块库", "链接文件", "项目资源", "original", "source", "client", "customer", "upload",
        "xref", "x-ref", "texture", "reference", "linked", "dependency", "assetlib", "materiallib"
    ]
    private static let packageExtensions: Set<String> = [
        "app", "bundle", "framework", "plugin", "pkg", "appex", "photoslibrary", "rtfd", "playground",
        "xcodeproj", "xcworkspace", "pages", "numbers", "key", "workflow", "prefpane", "sparsebundle"
    ]

    fileprivate static func protectedPath(_ relative: String, rootName: String) -> Bool {
        let text = relative.lowercased()
        let parts = text.components(separatedBy: "/")
        guard let leaf = parts.last, editable.contains((leaf as NSString).pathExtension) else { return true }
        for (i, part) in parts.enumerated() {
            let isWork = part == ".atelier_work" &&
                ((i == 1 && parts[0] == "output") || (i == 0 && rootName.lowercased() == "output"))
            if !isWork && part.hasPrefix(".") { return true }
            if reserved.contains(part) || packageExtensions.contains((part as NSString).pathExtension) { return true }
        }
        return protectedWords.contains { text.contains($0) }
    }
    static func protectedIDs(_ files: [SweepFile]) -> Set<String> {
        var ids = Set<String>()
        for file in files {
            let prefix = file.workspace.path + "/"
            if !file.id.hasPrefix(prefix) || file.agentProtected || file.isCache ||
                protectedPath(String(file.id.dropFirst(prefix.count)), rootName: file.workspace.lastPathComponent) {
                ids.insert(file.id)
            }
        }
        return ids
    }

    static func prepare(project: ProjectManifest, files: [SweepFile], keeping: Set<String>) throws -> RetentionPlan {
        let plans = try prepareOrder(projects: [project], files: files, keeping: keeping)
        guard let plan = plans.first else { throw ProjectFailure("项目清单为空") }
        return plan
    }

    static func prepareOrder(projects: [ProjectManifest], files: [SweepFile], keeping: Set<String>) throws -> [RetentionPlan] {
        try ensureProject(!keeping.isEmpty, "请先明确勾选至少一份要保留的成果")
        let groups = Dictionary(grouping: files) { $0.workspace.path + "\u{0}" + $0.project }
        let keys = Set(projects.map(\.projectKey))
        try ensureProject(keys.count == projects.count && keys == Set(groups.keys), "订单项目与文件清单不符")
        var matched = Set<String>()
        let drafts = try projects.map { project in
            try draft(project: project, files: groups[project.projectKey] ?? [], keeping: keeping, matched: &matched)
        }
        guard let witness = drafts.lazy.compactMap({ $0.witnesses.first }).first, matched == keeping else {
            throw ProjectFailure("保留清单含未知文件或目录，请重新选择")
        }
        try ensureProject(drafts.contains { !$0.remove.isEmpty }, "所有文件均已保留，无需清理")
        // An order can have one final deliverable and process-only sources.
        // Persist a concrete, independently verifiable keeper for each such source.
        return drafts.map { plan in
            if !plan.witnesses.isEmpty { return plan }
            return RetentionPlan(manifest: plan.manifest, keep: plan.keep, remove: plan.remove,
                                 forced: plan.forced, witnesses: [witness])
        }
    }

    private static func draft(project: ProjectManifest, files: [SweepFile], keeping: Set<String>,
                              matched: inout Set<String>) throws -> RetentionPlan {
        if let blocker = project.blocker { throw ProjectFailure(blocker) }
        try ensureProject(!keeping.isEmpty, "请先明确勾选至少一份要保留的成果")
        let prefix = project.workspace.path + "/"
        let boundaries = Set(project.entries.filter(\.isDirectory).map { $0.url.path })
        let singles = Set(project.entries.filter { !$0.isDirectory }.map { $0.url.path })
        try ensureProject(!project.entries.isEmpty && !files.isEmpty && !project.fingerprint.isEmpty,
                          "项目缺少可分别处理的文件")
        let forced = protectedIDs(files)
        var witnesses = [SweepFile](), seen = Set<String>()
        var keep = [SweepFile](), remove = [SweepFile]()
        for file in files {
            try Task.checkCancellation()
            let id = file.id
            try ensureProject(file.url.isFileURL && file.workspace.path == project.workspace.path &&
                              file.project == project.title && id.hasPrefix(prefix) && seen.insert(id).inserted,
                              "清单含重复项或其他项目的文件")
            let parts = id.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
            try ensureProject(parts.allSatisfy { !$0.isEmpty && $0 != ".." && $0 != "." && !$0.utf8.contains(0) })
            var path = id, belongs = false, chosen = false
            while true {
                if keeping.contains(path) { matched.insert(path); chosen = true }
                if path == id && singles.contains(id) { belongs = true; break }
                if boundaries.contains(path) { belongs = path != id; break }
                guard let last = path.lastIndex(of: "/"), path.count > prefix.count else { break }
                path.removeSubrange(last...)
                if path == project.workspace.path { break }
            }
            try ensureProject(belongs, "文件超出本项目范围")
            if chosen { witnesses.append(file) }
            if chosen || forced.contains(id) { keep.append(file) }
            else { remove.append(file) }
        }
        return RetentionPlan(manifest: project, keep: keep, remove: remove, forced: forced, witnesses: witnesses)
    }
}

private struct RetentionItem: Codable {
    let path: String
    let parent: UInt64
    let node: Node
    let bytes: Int64
    let modified: Int
    let nanos: Int
    let birth: Int
    let birthNanos: Int
    let mode: UInt16
    let flags: UInt32

    init(file: SweepFile, root: ProjectFolder, folder: ProjectFolder) throws {
        let leaf = file.url.lastPathComponent
        guard let s = try folder.entry(leaf), let inode = file.parentInode else {
            throw ProjectFailure(leaf + " 已移走或缺少扫描记录")
        }
        path = String(file.id.dropFirst(root.url.path.count + 1))
        node = Node(s); parent = inode; bytes = s.st_size
        modified = s.st_mtimespec.tv_sec; nanos = s.st_mtimespec.tv_nsec
        birth = s.st_birthtimespec.tv_sec; birthNanos = s.st_birthtimespec.tv_nsec
        mode = s.st_mode; flags = s.st_flags
        let time = Date(timeIntervalSince1970: Double(modified) + Double(nanos) / 1e9)
        try ensureProject(node.device == root.node.device && node.device == file.device && node.inode == file.inode &&
                          parent == folder.node.inode && bytes == file.bytes && file.modified == time,
                          path + " 扫描后已变化")
        try verify(s)
    }
    func verify(_ s: stat) throws {
        try ensureProject(Node(s) == node && s.st_mode == mode && s.st_flags == flags && s.st_size == bytes &&
            s.st_mode & S_IFMT == S_IFREG && s.st_nlink == 1 && s.st_uid == geteuid() &&
            s.st_mtimespec.tv_sec == modified && s.st_mtimespec.tv_nsec == nanos &&
            s.st_birthtimespec.tv_sec == birth && s.st_birthtimespec.tv_nsec == birthNanos,
            path + " 已变更、替换或被链接")
    }
    func movable(_ root: ProjectFolder) throws {
        let blocked = UInt32(UF_IMMUTABLE | UF_APPEND | UF_HIDDEN | SF_IMMUTABLE | SF_APPEND | SF_NOUNLINK | SF_RESTRICTED | SF_DATALESS)
        try ensureProject(mode & 0o7311 == 0o200 && flags & blocked == 0 &&
                          !RetentionPlan.protectedPath(path, rootName: root.url.lastPathComponent),
                          path + " 是受保护文件")
    }
    func url(_ root: ProjectFolder) -> URL { root.url.appendingPathComponent(path, isDirectory: false) }
}

// Keep the number of open folders bounded regardless of project size.
private final class RetentionFolders {
    let root: ProjectFolder
    private var previous: ProjectFolder?
    private var checked = Set<String>()
    init(_ root: ProjectFolder) { self.root = root }
    func parent(of url: URL, checkPackages: Bool = false) throws -> ProjectFolder {
        let dir = url.deletingLastPathComponent()
        // Reject substituted ancestors before requesting Finder metadata.
        let folder: ProjectFolder
        if let previous, previous.url.path == dir.path {
            try previous.verify()
            folder = previous
        } else {
            folder = try ProjectFolder(dir)
            try ensureProject(folder.node.device == root.node.device)
            previous = folder
        }
        if checkPackages {
            var d = dir
            while d.path != root.url.path && !checked.contains(d.path) {
                try ensureProject(d.path.hasPrefix(root.url.path + "/"))
                let attrs = try d.resourceValues(forKeys: [.isPackageKey, .isHiddenKey])
                let work = d.lastPathComponent == ".atelier_work" &&
                    d.deletingLastPathComponent().lastPathComponent.lowercased() == "output"
                try ensureProject(attrs.isPackage == false && (attrs.isHidden == false || work),
                                  "不允许拆分隐藏目录或应用包")
                checked.insert(d.path)
                d = d.deletingLastPathComponent()
            }
        }
        return folder
    }
    func original(_ item: RetentionItem, checkPackages: Bool = false) throws -> ProjectFolder {
        let folder = try parent(of: item.url(root), checkPackages: checkPackages)
        try ensureProject(folder.node.inode == item.parent, item.path + " 原目录已变化")
        return folder
    }
}

private struct RetentionHeader: Codable {
    let id: String
    let date: Date
    let root, vault, batch: Node
    let title: String
    let keeperPath, keeperTitle: String
    let keeperRoot: Node
    let removalCount: Int
    let total: Int
    let pages: [String]
}
private struct RetentionBatch {
    let folder: ProjectFolder
    let header: RetentionHeader
    let items: [RetentionItem] // process files first, then explicit selections
    let active: [Int]
    let headerName: String
    func file(_ i: Int) -> String { "\(i).item" }
    func occupied(_ i: Int) throws {
        guard let s = try folder.entry(file(i)) else { throw ProjectFailure("隔离文件缺失") }
        try items[i].verify(s)
    }
}

actor RetentionStore {
    private let roots: [URL]
    private var folders = [String: ProjectFolder]()
    private var unavailable = [String]()
    private var ready = false
    init(roots: [URL]) { self.roots = roots }

    private func prepare() {
        guard !ready else { return }
        ready = true
        for url in roots {
            do {
                guard let root = WorkspaceScanner.canonicalRoot(url), root.path != "/",
                      !root.pathComponents.contains(where: {
                          [retentionVault, ".扫地机器人项目回收站", ".扫地机器人回收站", ".git", ".trash", ".trashes"]
                              .contains($0.lowercased()) || $0.lowercased().hasSuffix(".app")
                      }) else { throw ProjectFailure("工作区不可用或路径不安全") }
                if folders[root.path] == nil { folders[root.path] = try ProjectFolder(root) }
            } catch { unavailable.append(url.path + "，" + error.localizedDescription) }
        }
    }
    private func key(_ root: ProjectFolder, _ uuid: String) -> String {
        "retain:" + projectDigest(Data(root.url.path.utf8)) + ":" + uuid
    }
    private func vault(_ root: ProjectFolder, create: Bool) throws -> ProjectFolder? {
        try root.verify()
        let fresh = try root.entry(retentionVault) == nil
        if fresh && !create { return nil }
        let name = fresh ? retentionVault + "." + UUID().uuidString : retentionVault
        if fresh { try checkedProjectIO(mkdirat(root.fd, name, 0o700) == 0) }
        let v = try root.sub(name, restricted: true)
        let signature = [root.node, v.node]
        if fresh {
            try v.write("标识", JSONEncoder().encode(signature))
            try checkedProjectIO(renameatx_np(root.fd, name, root.fd, retentionVault, UInt32(RENAME_EXCL)) == 0)
            try checkedProjectIO(fsync(root.fd) == 0)
            return try vault(root, create: false)
        }
        try ensureProject(flock(v.fd, LOCK_EX | LOCK_NB) == 0, "成果回收站正在使用")
        try ensureProject(try JSONDecoder().decode([Node].self, from: v.read("标识")) == signature, "成果回收站身份异常")
        return v
    }

    // The log is split into bounded pages and flushed before a single move.
    // Payload presence records completed renames, even after an abrupt exit.
    private func journal(root: ProjectFolder, vault: ProjectFolder, title: String,
                         items: [RetentionItem], count: Int, keeper: ProjectFolder, keeperTitle: String) throws -> RetentionBatch {
        let uuid = UUID().uuidString
        try checkedProjectIO(mkdirat(vault.fd, uuid, 0o700) == 0)
        let b = try vault.sub(uuid, restricted: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        var pages = [String]()
        for start in stride(from: 0, to: items.count, by: 2048) {
            try Task.checkCancellation()
            let data = try encoder.encode(Array(items[start..<min(items.count, start + 2048)]))
            let name = projectDigest(data) + ".page"
            try b.write(name, data)
            pages.append(name)
        }
        let header = RetentionHeader(id: uuid, date: Date(), root: root.node, vault: vault.node, batch: b.node,
                                     title: title, keeperPath: keeper.url.path, keeperTitle: keeperTitle, keeperRoot: keeper.node,
                                     removalCount: count, total: items.count, pages: pages)
        let index = try encoder.encode(header)
        let name = projectDigest(index) + ".index"
        try b.write(name, index)
        try checkedProjectIO(fsync(vault.fd) == 0)
        return RetentionBatch(folder: b, header: header, items: items, active: Array(0..<count), headerName: name)
    }

    private func load(_ uuid: String, root: ProjectFolder, vault: ProjectFolder) throws -> RetentionBatch? {
        let b = try vault.sub(uuid, restricted: true)
        var names = Set(try b.names())
        guard names.contains(where: { $0.hasSuffix(".item") }) else { return nil }
        guard let index = names.first(where: { $0.hasSuffix(".index") }) else { throw ProjectFailure("成果回收日志缺失") }
        let bytes = try b.read(index)
        try ensureProject(projectDigest(bytes) + ".index" == index, "成果回收日志已更改")
        names.remove(index)
        let decoder = PropertyListDecoder()
        let h = try decoder.decode(RetentionHeader.self, from: bytes)
        try ensureProject(h.id == uuid && h.root == root.node && h.vault == vault.node && h.batch == b.node &&
                          h.removalCount > 0 && h.total > h.removalCount, "成果回收批次身份异常")
        var items = [RetentionItem](), ids = Set<Node>(), paths = Set<String>()
        for page in h.pages {
            try ensureProject(names.remove(page) != nil && page.hasSuffix(".page"), "成果日志分页缺失")
            let data = try b.read(page)
            try ensureProject(projectDigest(data) + ".page" == page, "成果回收记录已更改")
            for item in try decoder.decode([RetentionItem].self, from: data) {
                let parts = item.path.components(separatedBy: "/")
                try ensureProject(parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) })
                let removing = items.count < h.removalCount
                let rootName = removing ? root.url.lastPathComponent : (h.keeperPath as NSString).lastPathComponent
                let scope = WorkspaceScanner.projectScope(parts, rootName: rootName)
                let fullPath = (removing ? root.url.path : h.keeperPath) + "/" + item.path
                try ensureProject(scope.depth != nil && scope.title == (removing ? h.title : h.keeperTitle) &&
                                  item.node.device == (removing ? root.node.device : h.keeperRoot.device) &&
                                  item.bytes >= 0 && ids.insert(item.node).inserted && paths.insert(fullPath).inserted)
                if items.count < h.removalCount { try item.movable(root) }
                items.append(item)
            }
        }
        try ensureProject(items.count == h.total)
        let active = (0..<h.removalCount).filter { names.remove("\($0).item") != nil }
        try ensureProject(!active.isEmpty && names.isEmpty, "成果批次含未登记的文件")
        return RetentionBatch(folder: b, header: h, items: items, active: active, headerName: index)
    }

    func listWithIssues() async -> (batches: [RecoveryBatch], issues: [String]) {
        prepare()
        var batches = [RecoveryBatch](), issues = unavailable
        for root in folders.values {
            do {
                guard let v = try vault(root, create: false) else { continue }
                for uuid in try v.names() where UUID(uuidString: uuid)?.uuidString == uuid {
                    do {
                        guard let b = try load(uuid, root: root, vault: v) else { continue }
                        var bytes: Int64 = 0
                        for i in b.active {
                            try ensureProject(b.items[i].bytes <= Int64.max - bytes)
                            bytes += b.items[i].bytes
                        }
                        if b.active.count != b.header.removalCount { issues.append(b.header.title + " 部分隔离，请先恢复") }
                        batches.append(RecoveryBatch(id: key(root, uuid), date: b.header.date, count: b.active.count,
                                                     bytes: bytes, paths: b.active.map { b.items[$0].path }, workspace: root.url))
                    } catch { issues.append(root.url.path + "，" + error.localizedDescription) }
                }
            } catch { issues.append(root.url.path + "，" + error.localizedDescription) }
        }
        return (batches.sorted { $0.date > $1.date }, issues)
    }

    private func move(_ b: RetentionBatch, _ i: Int, folders: RetentionFolders, restoring: Bool) throws -> ProjectMove {
        let item = b.items[i]
        let parent = try folders.original(item, checkPackages: true)
        let url = item.url(folders.root)
        let entry = ProjectEntry(url: url, device: item.node.device, inode: item.node.inode,
                                 parentInode: item.parent, isDirectory: false)
        let action = ProjectMove(source: parent, target: b.folder, oldName: url.lastPathComponent,
                                 newName: b.file(i), entry: entry)
        return restoring ? action.reversed : action
    }
    private func verifyKept(_ b: RetentionBatch) throws {
        guard let root = folders[b.header.keeperPath], root.node == b.header.keeperRoot else {
            throw ProjectFailure("保留成果所在的工作区不可用，请重新连接")
        }
        try root.verify()
        let folders = RetentionFolders(root)
        for item in b.items.dropFirst(b.header.removalCount) {
            let parent = try folders.original(item)
            guard let s = try parent.entry(item.url(folders.root).lastPathComponent) else {
                throw ProjectFailure("保留的成果已移走，已停止清理")
            }
            try item.verify(s)
        }
    }

    private func apply(_ b: RetentionBatch, folders: RetentionFolders, restoring: Bool) throws {
        let busy = occupiedProjectNodes(under: folders.root.url)
        for i in b.active {
            try Task.checkCancellation()
            let item = b.items[i]
            let action = try move(b, i, folders: folders, restoring: restoring)
            try action.check()
            try ensureProject(!busy.contains(item.node), item.path + " 正在使用，请关闭后重试")
            guard let s = try action.source.entry(action.oldName) else { throw ProjectFailure("文件已变化") }
            try item.verify(s)
        }
        if !restoring { try verifyKept(b) }
        var committed = [Int]()
        do {
            var last: ProjectFolder?
            for i in b.active {
                try Task.checkCancellation()
                let action = try move(b, i, folders: folders, restoring: restoring)
                let original = restoring ? action.target : action.source
                if let last, last.node != original.node { try checkedProjectIO(fsync(last.fd) == 0) }
                last = original
                let fd = openat(action.source.fd, action.oldName, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_EXLOCK | O_CLOEXEC)
                try ensureProject(fd >= 0, b.items[i].path + " 正在使用或已变化")
                defer { close(fd) }
                var current = stat()
                try checkedProjectIO(fstat(fd, &current) == 0)
                try b.items[i].verify(current)
                try action.execute()
                committed.append(i)
                guard let moved = try action.target.entry(action.newName) else { throw ProjectFailure("移动后无法核对文件") }
                try b.items[i].verify(moved)
            }
            if let last { try checkedProjectIO(fsync(last.fd) == 0) }
            try checkedProjectIO(fsync(b.folder.fd) == 0)
            if !restoring { try verifyKept(b) }
        } catch {
            var incomplete = false
            for i in committed.reversed() {
                do { try move(b, i, folders: folders, restoring: !restoring).execute() }
                catch { incomplete = true }
            }
            if incomplete { throw ProjectFailure("仅完成部分移动，剩余过程稿可在回收记录恢复") }
            throw error
        }
    }

    private func quarantine(_ plan: RetentionPlan) throws -> Int {
        guard let root = folders[plan.manifest.workspace.path] else { throw ProjectFailure("工作区不可用") }
        try root.verify()
        guard let first = plan.witnesses.first, let keeper = folders[first.workspace.path], !plan.remove.isEmpty
        else { throw ProjectFailure("保留成果所在的工作区不可用") }
        try keeper.verify()
        try ProjectManifest.validate(plan.manifest)
        let pool = RetentionFolders(root)
        var items = [RetentionItem](), nodes = Set<Node>()
        let witnessFolders = RetentionFolders(keeper)
        let files = plan.remove.sorted { $0.id < $1.id } + plan.witnesses
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            let removing = index < plan.remove.count
            let poolForFile = removing ? pool : witnessFolders
            let parent = try poolForFile.parent(of: file.url, checkPackages: removing)
            let item = try RetentionItem(file: file, root: poolForFile.root, folder: parent)
            try ensureProject(nodes.insert(item.node).inserted, "清单包含重复文件")
            if removing {
                try item.movable(root)
                let properties = try file.url.resourceValues(forKeys: [.isAliasFileKey, .isHiddenKey, .isPackageKey])
                try ensureProject(properties.isAliasFile == false && properties.isHidden == false && properties.isPackage == false,
                                  item.path + " 是隐藏文件、别名或系统包")
            }
            items.append(item)
        }
        guard let v = try vault(root, create: true) else { throw ProjectFailure("成果回收站无法创建") }
        defer { withExtendedLifetime(v) {} }
        let b = try journal(root: root, vault: v, title: plan.manifest.title, items: items,
                            count: plan.remove.count, keeper: keeper, keeperTitle: first.project)
        try ProjectManifest.validate(plan.manifest)
        try apply(b, folders: pool, restoring: false)
        return b.active.count
    }
    func collect(_ plans: [RetentionPlan]) async -> RecoveryOutcome {
        prepare()
        var done = 0, issues = [String]()
        let protected = Set(plans.flatMap { ($0.keep + $0.witnesses).map(\.id) })
        let targets = plans.flatMap { $0.remove.map(\.id) }
        guard !targets.isEmpty, Set(targets).count == targets.count, protected.isDisjoint(with: targets) else {
            return RecoveryOutcome(completed: 0, issues: ["订单含重复、冲突或空的清理清单"])
        }
        for plan in plans where !plan.remove.isEmpty {
            if Task.isCancelled { issues.append("操作已取消"); break }
            do { done += try quarantine(plan) }
            catch { issues.append(plan.manifest.title + "，" + error.localizedDescription) }
        }
        return RecoveryOutcome(completed: done, issues: issues)
    }

    private func finish(_ id: String, trash: Bool) throws -> Int {
        let parts = id.components(separatedBy: ":")
        guard parts.count == 3, UUID(uuidString: parts[2])?.uuidString == parts[2],
              let root = folders.values.first(where: { key($0, parts[2]) == id }),
              let v = try vault(root, create: false), let b = try load(parts[2], root: root, vault: v) else {
            throw ProjectFailure("成果批次不存在或工作区不可用")
        }
        defer { withExtendedLifetime(v) {} }
        let pool = RetentionFolders(root)
        if trash {
            try ensureProject(b.active.count == b.header.removalCount, "批次未完整隔离，请先恢复")
            let busy = occupiedProjectNodes(under: root.url)
            for i in b.active {
                try Task.checkCancellation()
                try b.occupied(i)
                try ensureProject(!busy.contains(b.items[i].node), "隔离文件正在使用")
            }
            try verifyKept(b)
            try b.folder.verify()
            try ensureProject(try load(parts[2], root: root, vault: v)?.headerName == b.headerName)
            try Task.checkCancellation()
            #if RETENTION_TESTS
            guard let simulatedTrash else { throw ProjectFailure("测试模式已禁用系统废纸篓") }
            try simulatedTrash(b.folder.url)
            #else
            try FileManager.default.trashItem(at: b.folder.url, resultingItemURL: nil)
            #endif
        } else {
            try apply(b, folders: pool, restoring: true)
        }
        return b.active.count
    }
    #if RETENTION_TESTS
    private var simulatedTrash: (@Sendable (URL) throws -> Void)?
    func useTestTrash(_ action: @escaping @Sendable (URL) throws -> Void) { simulatedTrash = action }
    #endif
    func restore(_ id: String) async -> RecoveryOutcome { complete(id, trash: false) }
    func trash(_ id: String) async -> RecoveryOutcome { complete(id, trash: true) }
    private func complete(_ id: String, trash: Bool) -> RecoveryOutcome {
        prepare()
        do { return RecoveryOutcome(completed: try finish(id, trash: trash), issues: []) }
        catch { return RecoveryOutcome(completed: 0, issues: [error.localizedDescription]) }
    }
}
