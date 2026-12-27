import Foundation
import Darwin
import CryptoKit

private let projectVault = ".扫地机器人项目回收站"
private let projectRead = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY
struct ProjectFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

func ensureProject(_ ok: Bool, _ reason: String = "项目或目录已变化，请重新扫描") throws {
    if !ok { throw ProjectFailure(reason) }
}
func checkedProjectIO(_ ok: Bool) throws {
    if !ok { throw ProjectFailure(String(cString: strerror(errno))) }
}
func projectDigest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
struct Node: Codable, Hashable {
    let device: UInt64
    let inode: UInt64
    init(_ s: stat) { device = UInt64(UInt32(bitPattern: s.st_dev)); inode = s.st_ino }
    init(_ s: vinfo_stat) { device = UInt64(s.vst_dev); inode = s.vst_ino }
}

// Pin each directory independently. All moves are descriptor-relative and exclusive.
final class ProjectFolder {
    let fd: Int32
    let url: URL
    let node: Node

    init(_ url: URL, parent: ProjectFolder? = nil, restricted: Bool = false) throws {
        let flags = projectRead | O_DIRECTORY
        let descriptor = parent.map { openat($0.fd, url.lastPathComponent, flags) } ?? open(url.path, flags)
        try checkedProjectIO(descriptor >= 0)
        var s = stat()
        guard fstat(descriptor, &s) == 0 else { close(descriptor); throw ProjectFailure("目录不可读") }
        fd = descriptor; self.url = url; node = Node(s)
        if let parent { try ensureProject(node.device == parent.node.device, "不允许跨卷处理") }
        if restricted {
            try ensureProject(s.st_uid == geteuid() && s.st_mode & 0o077 == 0, "项目回收站权限异常")
        }
        try verify()
    }
    deinit { close(fd) }

    func verify() throws {
        var s = stat()
        try ensureProject(fstatat(AT_FDCWD, url.path, &s, AT_SYMLINK_NOFOLLOW_ANY) == 0 &&
                          Node(s) == node && s.st_mode & S_IFMT == S_IFDIR, "目录已替换、移动或含符号链接")
    }
    func sub(_ name: String, restricted: Bool = false) throws -> ProjectFolder {
        try ProjectFolder(url.appendingPathComponent(name, isDirectory: true), parent: self, restricted: restricted)
    }
    func entry(_ name: String) throws -> stat? {
        var s = stat()
        if fstatat(fd, name, &s, AT_SYMLINK_NOFOLLOW) == 0 { return s }
        if errno == ENOENT { return nil }
        throw ProjectFailure("无法读取" + name)
    }
    func names() throws -> [String] {
        let copy = openat(fd, ".", projectRead | O_DIRECTORY)
        try checkedProjectIO(copy >= 0)
        guard let stream = fdopendir(copy) else { close(copy); throw ProjectFailure("无法读取目录") }
        defer { closedir(stream) }
        var names = [String]()
        while true {
            errno = 0
            guard let e = readdir(stream) else { try checkedProjectIO(errno == 0); return names }
            let name = withUnsafePointer(to: &e.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(validatingCString: $0) }
            }
            guard let name else { throw ProjectFailure("目录内文件名无法安全读取") }
            if name != "." && name != ".." { names.append(name) }
        }
    }
    func read(_ name: String) throws -> Data {
        guard let meta = try entry(name) else { throw ProjectFailure("项目回收日志缺失") }
        try ensureProject(meta.st_mode & S_IFMT == S_IFREG && meta.st_nlink == 1 && meta.st_uid == geteuid()
                          && meta.st_mode & 0o077 == 0 && meta.st_size > 0 && meta.st_size <= 16 * 1024 * 1024,
                          "项目回收日志异常")
        let f = openat(fd, name, projectRead)
        try checkedProjectIO(f >= 0)
        defer { close(f) }
        var now = stat()
        try ensureProject(fstat(f, &now) == 0 && Node(now) == Node(meta))
        let data = try FileHandle(fileDescriptor: f, closeOnDealloc: false).read(upToCount: Int(meta.st_size))
        guard let data, data.count == meta.st_size else { throw ProjectFailure("项目回收日志不完整") }
        return data
    }
    func write(_ name: String, _ data: Data) throws {
        let f = openat(fd, name, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        try checkedProjectIO(f >= 0)
        defer { close(f) }
        let handle = FileHandle(fileDescriptor: f, closeOnDealloc: false)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try checkedProjectIO(fsync(fd) == 0)
        try ensureProject(try read(name) == data)
    }
}

// Keep only device/inode numbers. A single best-effort snapshot avoids a systemwide
// process walk per drawing. macOS may hide some processes from an ordinary user.
func occupiedProjectNodes(under workspace: URL) -> Set<Node> {
    var result = Set<Node>()
    let type = UInt32(PROC_UID_ONLY)
    let size = proc_listpids(type, geteuid(), nil, 0)
    guard size > 0 else { return result }
    var pids = [Int32](repeating: 0, count: Int(size) / 4 + 64)
    let bytes = Int32(pids.count * 4)
    let used = proc_listpids(type, geteuid(), &pids, bytes)
    guard used > 0 else { return result }
    let stride = MemoryLayout<proc_fdinfo>.stride
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
    let capacity = UInt32(buffer.count)
    let prefix = workspace.path + "/"
    for pid in pids.prefix(Int(used) / 4) where pid > 0 {
        // Executables can be mapped without an open descriptor. Only stat
        // paths inside this workspace, and never resolve a link in the tree.
        if proc_pidpath(pid, &buffer, capacity) > 0, let path = String(validatingCString: buffer),
           path.hasPrefix(prefix) {
            var executable = stat()
            if fstatat(AT_FDCWD, path, &executable, AT_SYMLINK_NOFOLLOW_ANY) == 0 {
                result.insert(Node(executable))
            }
        }
        let length = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard length > 0 else { continue }
        var list = [proc_fdinfo](repeating: proc_fdinfo(), count: min(65536, Int(length) / stride + 32))
        let capacity = Int32(list.count * stride)
        let n = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &list, capacity)
        guard n > 0 else { continue }
        for item in list.prefix(Int(n) / stride) where item.proc_fdtype == PROX_FDTYPE_VNODE {
            var info = vnode_fdinfo()
            let needed = Int32(MemoryLayout<vnode_fdinfo>.size)
            if proc_pidfdinfo(pid, item.proc_fd, PROC_PIDFDVNODEINFO, &info, needed) == needed,
               info.pfi.fi_openflags & UInt32(O_EVTONLY) == 0 {
                result.insert(Node(info.pvi.vi_stat))
            }
        }
    }
    return result
}

private struct ProjectLog: Codable {
    let id: String
    let date: Date
    let root, vault, batch: Node
    let manifest: ProjectManifest
}
private struct ProjectBatch {
    let folder: ProjectFolder
    let log: ProjectLog
    let journal: String
    let active: [Int]
    func payload(_ i: Int) -> URL {
        folder.url.appendingPathComponent("\(i).item", isDirectory: log.manifest.entries[i].isDirectory)
    }
    var locations: [URL] {
        let held = Set(active)
        return log.manifest.entries.enumerated().map { held.contains($0.offset) ? payload($0.offset) : $0.element.url }
    }
}

// The system can rename a batch on its way to Trash. Remember only the URL it
// actually returned, with the identities captured before and after that move.
private struct RecentProjectTrash {
    let batch: RecoveryBatch
    let location: URL
    let parent, folder: Node
    let digest: SHA256.Digest
}

// While in Trash the batch is outside the workspace, so the ordinary manifest
// validator must not be given those paths. Seal the journal name (its data hash)
// and all contained node metadata before moving the enclosing directory.
private final class ProjectTreeStamp {
    var hash = SHA256()
    func append(_ name: String, _ file: stat) {
        name.withCString { hash.update(bufferPointer: UnsafeRawBufferPointer(start: $0, count: name.utf8.count + 1)) }
        let values = [UInt64(UInt32(bitPattern: file.st_dev)), file.st_ino, UInt64(file.st_mode),
                      UInt64(file.st_uid), UInt64(file.st_gid), UInt64(file.st_flags), UInt64(file.st_nlink),
                      UInt64(bitPattern: file.st_size), UInt64(truncatingIfNeeded: file.st_mtimespec.tv_sec),
                      UInt64(file.st_mtimespec.tv_nsec), UInt64(truncatingIfNeeded: file.st_ctimespec.tv_sec),
                      UInt64(file.st_ctimespec.tv_nsec)]
        values.withUnsafeBytes { hash.update(bufferPointer: $0) }
    }
}
struct ProjectMove {
    let source, target: ProjectFolder
    let oldName, newName: String
    let entry: ProjectEntry

    func check() throws {
        try source.verify()
        try target.verify()
        guard let s = try source.entry(oldName) else { throw ProjectFailure("项目内容缺失，请重新扫描") }
        let node = Node(s)
        try ensureProject(node.device == entry.device && node.inode == entry.inode &&
                          s.st_mode & S_IFMT == (entry.isDirectory ? S_IFDIR : S_IFREG) &&
                          (entry.isDirectory || s.st_nlink == 1), "项目条目已替换或含硬链接")
        try ensureProject(try target.entry(newName) == nil, newName + " 已存在，未覆盖")
    }
    func execute() throws {
        try check()
        try checkedProjectIO(renameatx_np(source.fd, oldName, target.fd, newName, UInt32(RENAME_EXCL)) == 0)
    }
    var reversed: ProjectMove {
        ProjectMove(source: target, target: source, oldName: newName, newName: oldName, entry: entry)
    }
}

actor ProjectRemoval {
    private let roots: [URL]
    private var recent = [String: RecentProjectTrash]()
    private var workspaces = [String: ProjectFolder]()
    private var unavailable = [String]()
    private var prepared = false
    init(roots: [URL]) { self.roots = roots }

    private func prepare() {
        guard !prepared else { return }
        prepared = true
        for url in roots {
            do {
                guard let resolved = WorkspaceScanner.canonicalRoot(url), resolved.path != "/",
                      !resolved.pathComponents.contains(where: {
                          [projectVault, ".扫地机器人回收站", ".扫地机器人成果回收站", ".trash", ".trashes"].contains($0.lowercased())
                              || ProjectManifest.repositoryNames.contains($0.lowercased())
                              || $0.lowercased().hasSuffix(".app")
                      }) else { throw ProjectFailure("工作区不可用或位置不安全") }
                if workspaces[resolved.path] == nil { workspaces[resolved.path] = try ProjectFolder(resolved) }
            } catch { unavailable.append(url.path + "，" + error.localizedDescription) }
        }
    }

    private func key(_ root: ProjectFolder, _ uuid: String) -> String {
        "project:" + projectDigest(Data(root.url.path.utf8)) + ":" + uuid
    }
    private func route(_ id: String) throws -> (ProjectFolder, String) {
        let parts = id.components(separatedBy: ":")
        guard parts.count == 3, UUID(uuidString: parts[2])?.uuidString == parts[2],
              let root = workspaces.values.first(where: { key($0, parts[2]) == id }) else {
            throw ProjectFailure("项目批次标识无效或工作区已移除")
        }
        return (root, parts[2])
    }

    private func vault(_ root: ProjectFolder, create: Bool) throws -> ProjectFolder? {
        try root.verify()
        let fresh = try root.entry(projectVault) == nil
        if fresh && !create { return nil }
        let name = fresh ? projectVault + "." + UUID().uuidString : projectVault
        if fresh { try checkedProjectIO(mkdirat(root.fd, name, 0o700) == 0) }
        let v = try root.sub(name, restricted: true)
        let marker = [root.node, v.node]
        if fresh {
            try v.write("标识", JSONEncoder().encode(marker))
            try checkedProjectIO(renameatx_np(root.fd, name, root.fd, projectVault, UInt32(RENAME_EXCL)) == 0)
            try checkedProjectIO(fsync(root.fd) == 0)
            return try vault(root, create: false)
        }
        try ensureProject(flock(v.fd, LOCK_EX | LOCK_NB) == 0, "项目回收站正在使用")
        try ensureProject(try JSONDecoder().decode([Node].self, from: v.read("标识")) == marker, "项目回收站目录身份不符")
        return v
    }

    private func paths(_ manifest: ProjectManifest, root: ProjectFolder) throws -> [String] {
        if let reason = manifest.blocker { throw ProjectFailure(reason) }
        try ensureProject(manifest.workspace.isFileURL && manifest.workspace.path == root.url.path &&
                          !manifest.entries.isEmpty && !manifest.fingerprint.isEmpty &&
                          manifest.count > 0 && manifest.bytes >= 0, "项目清单不完整")
        let prefix = root.url.path + "/"
        var seen = Set<UInt64>()
        return try manifest.entries.map { entry in
            try ensureProject(entry.url.isFileURL && entry.url.path.hasPrefix(prefix) &&
                              entry.device == root.node.device && entry.inode != root.node.inode &&
                              seen.insert(entry.inode).inserted, "项目路径越界、跨卷或重复")
            let path = String(entry.url.path.dropFirst(prefix.count))
            let parts = path.components(separatedBy: "/")
            let parents = parts.dropLast().map { $0.lowercased() }
            let name = (parts.last ?? "").lowercased()
            let top = parents.isEmpty || (parents.count == 1 && WorkspaceScanner.sharedParents.contains(parents[0])) ||
                parents == ["output", ".atelier_work"] ||
                (root.url.lastPathComponent.lowercased() == "output" && parents == [".atelier_work"])
            try ensureProject(top && !name.isEmpty && !name.hasPrefix(".") && !name.hasSuffix(".app") &&
                !WorkspaceScanner.sharedParents.contains(name) && !["扫地机器人", "agents.md"].contains(name) && !path.utf8.contains(0),
                "不允许移动共用目录、隐藏根目录或应用")
            let candidate = entry.url.path
            let protected = Array(workspaces.keys) + [Bundle.main.bundleURL.path, Bundle.main.executableURL?.path ?? ""]
            try ensureProject(!protected.contains { $0 == candidate || $0.hasPrefix(candidate + "/") },
                              "项目内含工作区或正在运行的程序")
            return path
        }
    }

    private func original(_ root: ProjectFolder, _ entry: ProjectEntry) throws -> ProjectFolder {
        let parent = try ProjectFolder(entry.url.deletingLastPathComponent())
        try ensureProject(parent.node.device == root.node.device && parent.node.inode == entry.parentInode,
                          "原目录已变化，请核对后重试")
        return parent
    }

    // Never descend through a symbolic link. Interior links travel as links when
    // their containing directory is renamed; no operation targets a link's referent.
    private func inspect(_ parent: ProjectFolder, _ name: String, busy: Set<Node>,
                         stamp: ProjectTreeStamp? = nil) throws -> (Int, Int64) {
        try Task.checkCancellation()
        guard let s = try parent.entry(name) else { throw ProjectFailure(name + " 已不存在") }
        let id = Node(s)
        stamp?.append(name, s)
        try ensureProject(id.device == parent.node.device, "项目内含其他卷")
        try ensureProject(!busy.contains(id), name + " 正在使用，请关闭后重试")
        let key = name.lowercased()
        try ensureProject(!["扫地机器人", "扫地机器人.app", projectVault, ".trash", ".trashes",
                            ".扫地机器人回收站", ".扫地机器人成果回收站"].contains(key), "项目内含扫地机器人或回收站")
        switch s.st_mode & S_IFMT {
        case S_IFDIR:
            let folder = try parent.sub(name)
            try ensureProject(folder.node == id)
            var count = 0, bytes: Int64 = 0
            let children = try folder.names()
            for child in stamp == nil ? children : children.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
                let amount = try inspect(folder, child, busy: busy, stamp: stamp)
                count += amount.0
                try ensureProject(amount.1 <= Int64.max - bytes)
                bytes += amount.1
            }
            stamp?.hash.update(data: Data([0]))
            return (count, bytes)
        case S_IFREG:
            try ensureProject(s.st_nlink == 1, name + " 存在硬链接")
            return (1, s.st_size)
        case S_IFLNK: return (1, s.st_size)
        default: throw ProjectFailure(name + " 不是普通文件")
        }
    }

    private func apply(_ moves: [ProjectMove], verify: () throws -> Void) throws {
        // Check every destination before changing any path. If a later rename
        // fails, roll back in reverse order without replacing a conflicting file.
        for move in moves { try move.check() }
        var committed = [ProjectMove]()
        do {
            for move in moves {
                try Task.checkCancellation()
                try move.execute()
                committed.append(move)
                try move.reversed.check()
                try checkedProjectIO(fsync(move.source.fd) == 0 && fsync(move.target.fd) == 0)
            }
            try verify()
        } catch {
            var incomplete = false
            for move in committed.reversed() {
                do { try move.reversed.execute() } catch { incomplete = true }
            }
            if incomplete { throw ProjectFailure("项目部分移动，已保留隔离记录，请核对后恢复") }
            throw error
        }
    }

    private func quarantine(_ manifest: ProjectManifest) throws -> String {
        guard let root = workspaces[manifest.workspace.path] else { throw ProjectFailure("工作区已移除或不可用") }
        try root.verify()
        _ = try paths(manifest, root: root)
        try ProjectManifest.validate(manifest)
        let busy = occupiedProjectNodes(under: root.url)
        let parents = try manifest.entries.map { entry in
            let parent = try original(root, entry)
            _ = try inspect(parent, entry.url.lastPathComponent, busy: busy)
            return parent
        }
        guard let v = try vault(root, create: true) else { throw ProjectFailure("无法创建项目回收站") }
        defer { withExtendedLifetime(v) {} }
        let id = UUID().uuidString
        try checkedProjectIO(mkdirat(v.fd, id, 0o700) == 0)
        let b = try v.sub(id, restricted: true)
        let log = ProjectLog(id: id, date: Date(), root: root.node, vault: v.node, batch: b.node, manifest: manifest)
        let data = try JSONEncoder().encode(log)
        try b.write(projectDigest(data) + ".json", data)
        try checkedProjectIO(fsync(v.fd) == 0)
        try ProjectManifest.validate(manifest)
        try apply(manifest.entries.enumerated().map { i, entry in
            ProjectMove(source: parents[i], target: b, oldName: entry.url.lastPathComponent, newName: "\(i).item", entry: entry)
        }) {
            let placed = ProjectBatch(folder: b, log: log, journal: projectDigest(data) + ".json", active: Array(manifest.entries.indices))
            try ProjectManifest.validate(manifest, locations: placed.locations)
        }
        return key(root, id)
    }

    private func readBatch(_ id: String, root: ProjectFolder, vault: ProjectFolder,
                           returned: ProjectFolder? = nil) throws -> ProjectBatch? {
        let b = try returned ?? vault.sub(id, restricted: true)
        var names = Set(try b.names())
        guard names.contains(where: { $0.hasSuffix(".item") }) else { return nil }
        guard let file = names.first(where: { $0.hasSuffix(".json") }) else { throw ProjectFailure("缺少项目日志") }
        let data = try b.read(file)
        try ensureProject(projectDigest(data) + ".json" == file, "项目日志已更改")
        let log = try JSONDecoder().decode(ProjectLog.self, from: data)
        try ensureProject(log.id == id && log.batch == b.node && log.vault == vault.node && log.root == root.node,
                          "项目批次目录被替换")
        _ = try paths(log.manifest, root: root)
        names.remove(file)
        let active = log.manifest.entries.indices.filter { names.remove("\($0).item") != nil }
        try ensureProject(names.isEmpty && !active.isEmpty, "项目批次存在未登记文件")
        return ProjectBatch(folder: b, log: log, journal: file, active: active)
    }

    func listWithIssues() async -> (batches: [RecoveryBatch], issues: [String]) {
        prepare()
        var batches = [RecoveryBatch](), issues = unavailable
        for root in workspaces.values {
            do {
                guard let v = try vault(root, create: false) else { continue }
                for id in try v.names() where UUID(uuidString: id)?.uuidString == id {
                    do {
                        guard let b = try readBatch(id, root: root, vault: v) else { continue }
                        let manifest = b.log.manifest
                        let names = try paths(manifest, root: root)
                        var count = manifest.count, bytes = manifest.bytes
                        if b.active.count != names.count {
                            count = 0; bytes = 0
                            for i in b.active {
                                let size = try inspect(b.folder, "\(i).item", busy: [])
                                count += size.0; bytes += size.1
                            }
                            issues.append(manifest.title + " 仅部分隔离，请先恢复")
                        }
                        batches.append(RecoveryBatch(id: key(root, id), date: b.log.date, count: count, bytes: bytes,
                                                     paths: b.active.map { names[$0] }, workspace: root.url))
                    } catch { issues.append(root.url.path + "，" + error.localizedDescription) }
                }
            } catch { issues.append(root.url.path + "，" + error.localizedDescription) }
        }
        return (batches.sorted { $0.date > $1.date }, issues)
    }

    private func restoreMoves(_ b: ProjectBatch, root: ProjectFolder) throws -> [ProjectMove] {
        try b.active.map { i in
            let entry = b.log.manifest.entries[i]
            return ProjectMove(source: b.folder, target: try original(root, entry),
                               oldName: "\(i).item", newName: entry.url.lastPathComponent, entry: entry)
        }
    }

    private func seal(_ b: ProjectBatch, busy: Set<Node>) throws -> SHA256.Digest {
        try ensureProject(b.active.count == b.log.manifest.entries.count, "仅部分隔离，请先恢复")
        let stamp = ProjectTreeStamp()
        _ = try inspect(b.folder, b.journal, busy: busy, stamp: stamp)
        for i in b.active { _ = try inspect(b.folder, "\(i).item", busy: busy, stamp: stamp) }
        try b.folder.verify()
        return stamp.hash.finalize()
    }

    private func remember(_ location: URL?, id: String, batch b: ProjectBatch,
                          root: ProjectFolder, digest: SHA256.Digest) {
        // A successful trashItem can still return no URL, or macOS may deny
        // access afterwards. In that case the move succeeded but has no undo.
        guard let location, location.isFileURL, !location.path.utf8.contains(0) else { return }
        var path = location.path
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") { path = "/private" + path }
        guard path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return }
        let item = URL(fileURLWithPath: path, isDirectory: true)
        guard let parent = try? ProjectFolder(item.deletingLastPathComponent(), restricted: true),
              parent.node != b.log.vault, parent.node.device == root.node.device,
              let moved = try? parent.sub(item.lastPathComponent, restricted: true), moved.node == b.folder.node,
              let originals = try? paths(b.log.manifest, root: root) else { return }
        let record = RecoveryBatch(id: "recent:" + id, date: Date(), count: b.log.manifest.count,
                                   bytes: b.log.manifest.bytes, paths: originals, workspace: root.url)
        recent[record.id] = RecentProjectTrash(batch: record, location: item, parent: parent.node,
                                              folder: moved.node, digest: digest)
    }

    private func processRecent(_ batch: RecoveryBatch, restore: Bool) throws {
        guard let receipt = recent[batch.id], receipt.batch == batch else {
            throw ProjectFailure("此批次不属于本次运行或回执已失效")
        }
        let (root, uuid) = try route(String(batch.id.dropFirst("recent:".count)))
        guard let v = try vault(root, create: false), try v.entry(uuid) == nil else {
            throw ProjectFailure("项目隔离区已变化或批次名称已占用")
        }
        defer { withExtendedLifetime(v) {} }
        let item = receipt.location
        let busy = occupiedProjectNodes(under: item)
        try ensureProject(!busy.contains(receipt.folder), "批次正在使用")
        let parent = try ProjectFolder(item.deletingLastPathComponent(), restricted: true)
        try ensureProject(parent.node == receipt.parent && parent.node.device == v.node.device, "废纸篓位置已改变")
        let folder = try parent.sub(item.lastPathComponent, restricted: true)
        try ensureProject(folder.node == receipt.folder, "废纸篓批次已替换")
        func verified(_ directory: ProjectFolder) throws -> ProjectBatch {
            guard directory.node == receipt.folder,
                  let held = try readBatch(uuid, root: root, vault: v, returned: directory),
                  try seal(held, busy: busy) == receipt.digest else {
                throw ProjectFailure("批次内容或日志已变化，无法恢复")
            }
            return held
        }
        let held = try verified(folder)
        for move in try restoreMoves(held, root: root) { try move.check() }
        guard restore else { return }
        try Task.checkCancellation()
        try root.verify()
        let entry = ProjectEntry(url: item, device: folder.node.device, inode: folder.node.inode,
                                 parentInode: parent.node.inode, isDirectory: true)
        let transfer = ProjectMove(source: parent, target: v, oldName: item.lastPathComponent, newName: uuid, entry: entry)
        try transfer.execute()
        recent.removeValue(forKey: batch.id)
        do {
            try checkedProjectIO(fsync(v.fd) == 0)
            let staged = try verified(v.sub(uuid, restricted: true))
            try ProjectManifest.validate(staged.log.manifest, locations: staged.locations)
            try apply(restoreMoves(staged, root: root)) { try ProjectManifest.validate(staged.log.manifest) }
        } catch {
            throw ProjectFailure("批次已移回项目隔离区，恢复未完成，请核对应用回收记录。" + error.localizedDescription)
        }
    }

    func recentTrashBatches() -> [RecoveryBatch] {
        recent.values.compactMap { item in
            do { try validateRecentTrash(item.batch); return item.batch }
            catch { return nil }
        }.sorted { $0.date > $1.date }
    }

    func validateRecentTrash(_ batch: RecoveryBatch) throws {
        try processRecent(batch, restore: false)
    }

    func restoreRecentTrash(_ batch: RecoveryBatch) async -> RecoveryOutcome {
        do {
            try processRecent(batch, restore: true)
            return RecoveryOutcome(completed: 1, issues: [])
        } catch { return RecoveryOutcome(completed: 0, issues: [error.localizedDescription]) }
    }

    private func process(_ id: String, trash: Bool) throws {
        let (root, uuid) = try route(id)
        guard let v = try vault(root, create: false), let b = try readBatch(uuid, root: root, vault: v)
        else { throw ProjectFailure("项目批次不存在") }
        defer { withExtendedLifetime(v) {} }
        let manifest = b.log.manifest
        let busy = occupiedProjectNodes(under: root.url)
        if trash {
            let digest = try seal(b, busy: busy)
            try ProjectManifest.validate(manifest, locations: b.locations)
            try Task.checkCancellation()
            try b.folder.verify()
            guard let checked = try readBatch(uuid, root: root, vault: v) else { throw ProjectFailure("项目批次已变化") }
            try ensureProject(checked.folder.node == b.folder.node && checked.active == b.active && checked.journal == b.journal)
            #if PROJECT_REMOVAL_TESTS
            guard let simulatedTrash else { throw ProjectFailure("测试模式已禁用系统废纸篓") }
            let location = try simulatedTrash(b.folder.url)
            #else
            var returned: NSURL?
            try FileManager.default.trashItem(at: b.folder.url, resultingItemURL: &returned)
            let location = returned as URL?
            #endif
            remember(location, id: id, batch: b, root: root, digest: digest)
        } else {
            for i in b.active { _ = try inspect(b.folder, "\(i).item", busy: busy) }
            try ProjectManifest.validate(manifest, locations: b.locations)
            try apply(restoreMoves(b, root: root)) { try ProjectManifest.validate(manifest) }
        }
    }

    #if PROJECT_REMOVAL_TESTS
    private var simulatedTrash: (@Sendable (URL) throws -> URL?)?
    func useTestTrash(_ action: @escaping @Sendable (URL) throws -> Void) {
        simulatedTrash = { try action($0); return nil }
    }
    func useTestTrashWithResult(_ action: @escaping @Sendable (URL) throws -> URL?) { simulatedTrash = action }
    #endif

    private func submit(_ manifests: [ProjectManifest], trash: Bool) -> RecoveryOutcome {
        prepare()
        var done = 0, issues = [String]()
        for manifest in manifests {
            if Task.isCancelled { issues.append("操作已取消"); break }
            do {
                let id = try quarantine(manifest)
                if trash {
                    do { try process(id, trash: true) }
                    catch {
                        throw ProjectFailure("未能移到系统废纸篓，项目已隔离，可在回收记录恢复。" + error.localizedDescription)
                    }
                }
                done += 1
            } catch { issues.append(manifest.title + "，" + error.localizedDescription) }
        }
        return RecoveryOutcome(completed: done, issues: issues)
    }

    func collect(_ manifests: [ProjectManifest]) async -> RecoveryOutcome { submit(manifests, trash: false) }
    func sendToTrash(_ manifests: [ProjectManifest]) async -> RecoveryOutcome { submit(manifests, trash: true) }

    private func finish(_ id: String, trash: Bool) -> RecoveryOutcome {
        prepare()
        do { try process(id, trash: trash); return RecoveryOutcome(completed: 1, issues: []) }
        catch { return RecoveryOutcome(completed: 0, issues: [error.localizedDescription]) }
    }
    func restore(_ id: String) async -> RecoveryOutcome { finish(id, trash: false) }
    func trash(_ id: String) async -> RecoveryOutcome { finish(id, trash: true) }
}
