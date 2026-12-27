import Foundation
import CryptoKit
import Darwin

struct CleanupChoice: Sendable {
    let file: SweepFile
    let keeper: SweepFile?
    let digest: String?
}

struct RecoveryBatch: Identifiable, Sendable, Equatable {
    let id: String
    let date: Date
    let count: Int
    let bytes: Int64
    let paths: [String]
    let workspace: URL
}

struct RecoveryOutcome: Sendable {
    let completed: Int
    let issues: [String]
}

private let vaultName = ".扫地机器人回收站"
private let readFlags = O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK
private let dirFlags = readFlags | O_DIRECTORY
private struct Refusal: LocalizedError {
    let errorDescription: String?
    init(_ reason: String = "文件、目录或权限已变，已停止操作") { errorDescription = reason }
}
private func require(_ ok: Bool, _ reason: String = "文件、目录或权限已变，已停止操作") throws {
    if !ok { throw Refusal(reason) }
}
private func check(_ ok: Bool) throws {
    if !ok { throw Refusal(String(cString: strerror(errno))) }
}
private struct Identity: Codable, Hashable {
    let device, inode: UInt64
    init(_ s: stat) { device = UInt64(UInt32(bitPattern: s.st_dev)); inode = s.st_ino }
}
private struct Stamp: Codable, Equatable {
    let id: Identity
    let size, seconds, nanos, birth, birthNanos: Int64
    let mode: UInt16
    init(_ s: stat, keeper: Bool = false) throws {
        try require((s.st_mode & S_IFMT) == S_IFREG && s.st_nlink == 1 && s.st_flags & UInt32(SF_DATALESS) == 0
                    && (keeper || (s.st_uid == geteuid() && s.st_mode & 0o7311 == 0o200
                    && s.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND | UF_HIDDEN | SF_IMMUTABLE | SF_APPEND | SF_RESTRICTED | SF_NOUNLINK) == 0)),
                    "文件受保护、只读或存在硬链接")
        id = Identity(s); size = s.st_size; mode = s.st_mode
        seconds = Int64(s.st_mtimespec.tv_sec); nanos = Int64(s.st_mtimespec.tv_nsec)
        birth = Int64(s.st_birthtimespec.tv_sec); birthNanos = Int64(s.st_birthtimespec.tv_nsec)
    }
}
private func validName(_ s: String) -> Bool {
    !s.isEmpty && s != ".." && s != "." && !s.contains("/") && !s.utf8.contains(0)
}
private func hex(_ digest: SHA256.Digest) -> String {
    digest.map { String(format: "%02x", $0) }.joined()
}

// Every mutation is relative to a pinned directory. Never follow a link or replace an entry.
private final class Handle {
    let fd: Int32
    let id: Identity
    init(_ descriptor: Int32) throws {
        try check(descriptor >= 0)
        var s = stat()
        guard fstat(descriptor, &s) == 0 else { close(descriptor); throw Refusal() }
        fd = descriptor; id = Identity(s)
    }
    deinit { close(fd) }
    func info() throws -> stat {
        var s = stat()
        try check(fstat(fd, &s) == 0)
        return s
    }
    func entry(_ name: String) throws -> stat? {
        try require(validName(name))
        var s = stat()
        if fstatat(fd, name, &s, AT_SYMLINK_NOFOLLOW) == 0 { return s }
        if errno == ENOENT { return nil }
        throw Refusal()
    }
    func child(_ name: String, directory: Bool = false) throws -> Handle {
        try require(validName(name))
        let h = try Handle(openat(fd, name, directory ? dirFlags : readFlags))
        try require(h.id.device == id.device)
        return h
    }
    func secure() throws {
        let s = try info()
        try require(s.st_uid == geteuid() && s.st_mode & 0o077 == 0, "回收目录或清单权限异常")
    }
    func verifyPath(_ url: URL) throws {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        try check(fcntl(fd, F_GETPATH, &buf) == 0)
        try require(String(cString: buf) == url.path, "路径被替换或含链接")
    }
    func names() throws -> Set<String> {
        let copy = openat(fd, ".", dirFlags)
        try check(copy >= 0)
        guard let d = fdopendir(copy) else { close(copy); throw Refusal() }
        defer { closedir(d) }
        var result = Set<String>()
        while true {
            errno = 0
            guard let e = readdir(d) else { try check(errno == 0); return result }
            let name = withUnsafePointer(to: &e.pointee.d_name) { p in
                p.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            if name != "." && name != ".." { try require(result.insert(name).inserted) }
        }
    }
    func readData(_ name: String) throws -> Data {
        let h = try child(name)
        try h.secure()
        defer { withExtendedLifetime(h) {} }
        let size = try Stamp(h.info()).size
        try require(size > 0 && size <= 64 * 1024 * 1024, "回收清单异常")
        let data = try FileHandle(fileDescriptor: h.fd, closeOnDealloc: false).read(upToCount: Int(size))
        guard let data, data.count == size else { throw Refusal("回收清单不完整") }
        return data
    }
    func record(_ name: String, data: Data) throws {
        try require(data.count <= 64 * 1024 * 1024, "请分批操作")
        let h = try Handle(openat(fd, name, O_CREAT | O_WRONLY | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600))
        defer { withExtendedLifetime(h) {} }
        let file = FileHandle(fileDescriptor: h.fd, closeOnDealloc: false)
        try file.write(contentsOf: data)
        try file.synchronize()
        try check(fsync(fd) == 0)
        try require(try readData(name) == data)
    }
    func digest() throws -> String {
        var sha = SHA256()
        let f = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        while let data = try f.read(upToCount: 1 << 20), !data.isEmpty {
            try Task.checkCancellation()
            sha.update(data: data)
        }
        return hex(sha.finalize())
    }
}

private struct Source: Codable {
    let path: String
    let parent: Identity
    let stamp: Stamp
}
private struct Item: Codable {
    let source: Source
    let keeper: Source?
    let digest: String?
}
private struct Journal: Codable {
    let root, vault, batch: Identity
    let id: String
    let date: Date
    let items: [Item]
}
private struct VaultMark: Codable, Equatable {
    let root, vault: Identity
}
private struct OpenFile {
    let folder, file: Handle
    let source: Source
    let url: URL
    let keeper: Bool
    var name: String { url.lastPathComponent }
    func validate() throws {
        try folder.verifyPath(url.deletingLastPathComponent())
        try file.verifyPath(url)
        guard let s = try folder.entry(name) else { throw Refusal() }
        try require(try Stamp(s, keeper: keeper) == source.stamp && Stamp(file.info(), keeper: keeper) == source.stamp)
        var holders = [Int32](repeating: 0, count: 128)
        let capacity = Int32(holders.count * MemoryLayout<Int32>.size)
        let bytes = proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, url.path, UInt32(PROC_LISTPIDSPATH_EXCLUDE_EVTONLY), &holders, capacity)
        try require(bytes >= 0 && bytes < capacity && !holders.contains(where: { $0 > 0 && $0 != getpid() }),
                    "文件可能正在使用，请关闭后重试")
    }
}

actor RecoveryStore {
    private let root: URL
    private let anchor: Handle?
    private var base: URL { root.appendingPathComponent(vaultName, isDirectory: true) }
    init(root: URL) {
        let resolved = WorkspaceScanner.canonicalRoot(root)
        self.root = resolved ?? root
        self.anchor = resolved.flatMap { url in
            guard url.path != "/", !url.pathComponents.contains(where: {
                [vaultName, ".git", ".trash", ".trashes"].contains($0.lowercased())
            }) else { return nil }
            return try? Handle(open(url.path, dirFlags))
        }
    }
    private func folder(_ path: String) throws -> (Handle, URL) {
        guard var parent = anchor else { throw Refusal("工作目录不可用或含符号链接") }
        let parts = path.components(separatedBy: "/")
        try require(parts.allSatisfy(validName) && parts.first?.lowercased() != vaultName.lowercased())
        var url = root
        for part in parts.dropLast() {
            url = url.appendingPathComponent(part, isDirectory: true)
            parent = try parent.child(part, directory: true)
        }
        try parent.verifyPath(url)
        return (parent, url.appendingPathComponent(parts.last!, isDirectory: false))
    }

    private func vault(create: Bool) throws -> Handle? {
        guard let a = anchor else { throw Refusal("工作目录不可用或含符号链接") }
        try a.verifyPath(root)
        let new = try a.entry(vaultName) == nil
        // Publish a fully initialized vault, so a crash before writing its
        // identity cannot leave an unrecognizable directory in the active slot.
        let name = new ? vaultName + "." + UUID().uuidString : vaultName
        if new {
            guard create else { return nil }
            try check(mkdirat(a.fd, name, 0o700) == 0)
        }
        let v = try a.child(name, directory: true)
        try v.verifyPath(root.appendingPathComponent(name, isDirectory: true))
        try v.secure()
        try require(flock(v.fd, LOCK_EX | LOCK_NB) == 0, "另一个回收操作正在进行")
        let mark = VaultMark(root: a.id, vault: v.id)
        if new {
            try v.record("标识", data: JSONEncoder().encode(mark))
            try check(renameatx_np(a.fd, name, a.fd, vaultName, UInt32(RENAME_EXCL)) == 0)
            try check(fsync(a.fd) == 0)
            try v.verifyPath(base)
        }
        try require(try JSONDecoder().decode(VaultMark.self, from: v.readData("标识")) == mark, "回收目录身份不符")
        return v
    }

    private func inspect(_ scan: SweepFile, cache: Bool, keeper: Bool = false) throws -> Source {
        let prefix = root.path + "/"
        try require(scan.url.isFileURL && scan.url.path.hasPrefix(prefix) && (keeper || !scan.protected))
        let path = String(scan.url.path.dropFirst(prefix.count))
        let (parent, url) = try folder(path)
        try require(parent.id.inode == scan.parentInode, "扫描后父目录已更改，请重新扫描")
        let policy = WorkspaceScanner.classification(root: root, file: url)
        try require(keeper || (!policy.protected && (!cache || (scan.isCache && policy.isCache))), "不属于可处理的文件")
        guard let s = try parent.entry(url.lastPathComponent) else { throw Refusal() }
        let stamp = try Stamp(s, keeper: keeper)
        let date = Date(timeIntervalSince1970: Double(stamp.seconds) + Double(stamp.nanos) / 1_000_000_000)
        try require(stamp.id.device == scan.device && stamp.id.inode == scan.inode && stamp.size == scan.bytes
                    && date == scan.modified && stamp.id.device == parent.id.device, "扫描后文件已更改，请重新扫描")
        return Source(path: path, parent: parent.id, stamp: stamp)
    }

    private func opened(_ src: Source, in batch: Handle? = nil, at url: URL? = nil, keeper: Bool = false) throws -> OpenFile {
        let (parent, path): (Handle, URL)
        if let batch, let url { (parent, path) = (batch, url) }
        else {
            (parent, path) = try folder(src.path)
            try require(parent.id == src.parent)
        }
        guard let s = try parent.entry(path.lastPathComponent) else { throw Refusal("文件已不存在") }
        try require(try Stamp(s, keeper: keeper) == src.stamp)
        let h = try parent.child(path.lastPathComponent)
        try require(flock(h.fd, LOCK_EX | LOCK_NB) == 0, "文件正在使用")
        let op = OpenFile(folder: parent, file: h, source: src, url: path, keeper: keeper)
        try op.validate()
        return op
    }

    private func verify(_ file: OpenFile, _ item: Item) throws -> OpenFile? {
        guard let keeper = item.keeper, let digest = item.digest else {
            try require(item.keeper == nil && item.digest == nil)
            return nil
        }
        let k = try opened(keeper, keeper: true)
        try require(try file.file.digest() == digest && k.file.digest() == digest, "两份文件的 SHA256 校验不一致")
        try k.validate()
        return k
    }

    private func move(_ file: OpenFile, into dest: Handle, as url: URL) throws {
        try file.validate()
        try dest.verifyPath(url.deletingLastPathComponent())
        let name = url.lastPathComponent
        guard let now = try file.folder.entry(file.name) else { throw Refusal() }
        try require(try Stamp(now) == file.source.stamp)
        if renameatx_np(file.folder.fd, file.name, dest.fd, name, UInt32(RENAME_EXCL)) != 0 {
            if errno == EEXIST { throw Refusal("原位置已有同名项，未覆盖") }
            throw Refusal(String(cString: strerror(errno)))
        }
        guard let target = try dest.entry(name), Identity(target) == file.file.id else {
            throw Refusal("移动过程中目录内容变化，请核对回收站")
        }
        try check(fsync(dest.fd) == 0 && fsync(file.folder.fd) == 0)
    }

    func collect(_ choices: [CleanupChoice]) throws -> RecoveryOutcome {
        var issues = [String](), items = [Item](), seen = Set<Identity>()
        let selected = Set(choices.map { [$0.file.device, $0.file.inode] })
        for choice in choices {
            do {
                let src = try inspect(choice.file, cache: choice.keeper == nil)
                try require(seen.insert(src.stamp.id).inserted, "已选相同文件")
                var copy: Source?
                if let keeper = choice.keeper {
                    try require(!selected.contains([keeper.device, keeper.inode]) && choice.digest?.utf8.count == 64,
                                "必须保留至少一份未选中的副本")
                    copy = try inspect(keeper, cache: false, keeper: true)
                } else { try require(choice.digest == nil) }
                items.append(Item(source: src, keeper: copy, digest: choice.digest?.lowercased()))
            } catch { issues.append("\(choice.file.url.lastPathComponent)，\(error.localizedDescription)") }
        }
        guard !items.isEmpty, let v = try vault(create: true), let anchor else {
            return RecoveryOutcome(completed: 0, issues: issues)
        }
        defer { withExtendedLifetime(v) {} }
        let id = UUID().uuidString
        try check(mkdirat(v.fd, id, 0o700) == 0)
        let b = try v.child(id, directory: true)
        try b.secure()
        let url = base.appendingPathComponent(id, isDirectory: true)
        try b.verifyPath(url)
        // The journal is durable before the first rename. Presence of each payload
        // is the commit record, including after a crash during collect or restore.
        let log = Journal(root: anchor.id, vault: v.id, batch: b.id, id: id, date: Date(), items: items)
        let data = try JSONEncoder().encode(log)
        try b.record(hex(SHA256.hash(data: data)) + ".json", data: data)
        try check(fsync(v.fd) == 0)
        var done = 0
        for (index, item) in items.enumerated() {
            if Task.isCancelled { issues.append("操作已取消"); break }
            do {
                let file = try opened(item.source)
                let keeper = try verify(file, item)
                try withExtendedLifetime(keeper) {
                    try move(file, into: b, as: url.appendingPathComponent("\(index).item"))
                }
                done += 1
            } catch { issues.append("\(item.source.path)，\(error.localizedDescription)") }
        }
        return RecoveryOutcome(completed: done, issues: issues)
    }

    private struct Pending {
        let dir: Handle
        let url: URL
        let summary: RecoveryBatch
        let files: [(String, Item)]
    }

    private func pending(_ id: String, in vault: Handle) throws -> Pending? {
        try require(UUID(uuidString: id)?.uuidString == id)
        let url = base.appendingPathComponent(id, isDirectory: true)
        let b = try vault.child(id, directory: true)
        try b.verifyPath(url)
        try b.secure()
        var names = try b.names()
        guard names.contains(where: { $0.hasSuffix(".item") }) else { return nil }
        guard let json = names.first(where: { $0.hasSuffix(".json") }) else { throw Refusal("回收清单缺失") }
        let data = try b.readData(json)
        try require(hex(SHA256.hash(data: data)) + ".json" == json, "回收清单已更改")
        names.remove(json)
        let log = try JSONDecoder().decode(Journal.self, from: data)
        try require(log.id == id && log.batch == b.id && log.vault == vault.id && log.root == anchor?.id)
        var files = [(String, Item)](), size: Int64 = 0
        for (index, item) in log.items.enumerated() {
            let name = "\(index).item"
            guard names.remove(name) != nil else { continue }
            let path = item.source.path
            try require(path.components(separatedBy: "/").allSatisfy(validName))
            try require(item.source.stamp.size >= 0 && item.source.stamp.size <= Int64.max - size)
            files.append((name, item)); size += item.source.stamp.size
        }
        try require(names.isEmpty, "回收批次有未登记的文件，已停止操作")
        return Pending(dir: b, url: url, summary: RecoveryBatch(id: id, date: log.date, count: files.count,
                            bytes: size, paths: files.map { $0.1.source.path }, workspace: root), files: files)
    }

    func list() throws -> [RecoveryBatch] {
        guard let v = try vault(create: false) else { return [] }
        return try v.names().filter { UUID(uuidString: $0) != nil }
            .compactMap { try pending($0, in: v)?.summary }.sorted { $0.date > $1.date }
    }
    func restore(_ id: String) throws -> RecoveryOutcome {
        guard let v = try vault(create: false), let batch = try pending(id, in: v) else { throw Refusal("批次已不存在") }
        defer { withExtendedLifetime(v) {} }
        var done = 0, issues = [String]()
        for (name, item) in batch.files {
            do {
                let file = try opened(item.source, in: batch.dir, at: batch.url.appendingPathComponent(name))
                let (parent, dest) = try folder(item.source.path)
                try require(parent.id == item.source.parent, "原目录已被替换")
                if let digest = item.digest {
                    try require(try file.file.digest() == digest, "隔离副本内容已改变")
                }
                try move(file, into: parent, as: dest)
                done += 1
            } catch { issues.append("\(item.source.path)，\(error.localizedDescription)") }
        }
        return RecoveryOutcome(completed: done, issues: issues)
    }
    func trash(_ id: String) throws -> RecoveryOutcome {
        guard let v = try vault(create: false), let batch = try pending(id, in: v) else { throw Refusal("批次已不存在") }
        defer { withExtendedLifetime(v) {} }
        let names = try batch.dir.names()
        for (name, item) in batch.files {
            let file = try opened(item.source, in: batch.dir, at: batch.url.appendingPathComponent(name))
            _ = try verify(file, item)
            try file.validate()
        }
        try Task.checkCancellation()
        try batch.dir.verifyPath(batch.url)
        try require(try batch.dir.names() == names && v.entry(id).map(Identity.init) == batch.dir.id)
        try FileManager.default.trashItem(at: batch.url, resultingItemURL: nil)
        return RecoveryOutcome(completed: batch.files.count, issues: [])
    }
}
