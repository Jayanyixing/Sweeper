import Foundation
import Darwin

enum CacheKind: String, Sendable {
    case scratch = "暂存文件", metal = "Metal 编译缓存", network = "网络缓存"
    case cameraRaw = "Camera Raw 缓存", logs = "运行日志", kernels = "渲染内核缓存"
}

private extension String {
    func cacheMatch(_ pattern: String) -> Bool {
        range(of: "\\A(?:" + pattern + ")\\z", options: .regularExpression) != nil
    }
}

struct CacheRule: Hashable, Sendable {
    let folder: URL
    let product: DesignProduct
    let kind: CacheKind

    static func isScratch(_ name: String) -> Bool {
        name.hasPrefix("Photoshop Temp") && name.cacheMatch(#"Photoshop Temp(?:[ _-]?[0-9]{1,24}){1,3}(?:\.tmp)?"#)
    }
    func descend(_ parts: [String]) -> Bool {
        guard let last = parts.last else { return false }
        switch kind {
        case .metal, .kernels:
            switch folder.lastPathComponent {
            case "com.apple.gpuarchiver":
                return (parts.count == 1 && last.cacheMatch(#"gpuarchiver-[0-9a-f]{6,32}"#)) ||
                       (parts.count == 2 && last.cacheMatch(#"applegpu_[a-z0-9]{2,16}"#))
            case "com.apple.metalfe":
                return parts.count == 1 && last.cacheMatch(#"[A-Z0-9]{8,32}"#)
            default:
                return parts.count <= 3 && (last.cacheMatch(#"[a-fA-F0-9][a-fA-F0-9-]{5,95}"#) ||
                    last.cacheMatch(#"[0-9]{4,12}(?:_[0-9]{1,8})?"#))
            }
        case .network: return parts == ["fsCachedData"]
        default: return false
        }
    }
    func matches(_ parts: [String]) -> Bool {
        guard let name = parts.last, !name.hasPrefix("."), parts.count <= 4 else { return false }
        for i in 1..<parts.count {
            guard descend(Array(parts.prefix(i))) else { return false }
        }
        switch kind {
        case .scratch: return Self.isScratch(name)
        case .logs: return name.cacheMatch(#"UXPLogs_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}_[0-9]{1,12}\.log"#)
        case .cameraRaw: return name.cacheMatch(#"(?i:Cache[0-9]{5,16}\.dat)"#)
        case .network:
            if parts.count == 1 { return ["Cache.db", "Cache.db-shm", "Cache.db-wal"].contains(name) }
            return name.cacheMatch(#"[A-Fa-f0-9]{8}(?:-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}"#)
        case .metal:
            if folder.lastPathComponent == "com.apple.gpuarchiver" {
                return parts.count == 3 && name.cacheMatch(#"default-[0-9a-f]{6,32}\.metallib"#)
            }
            if folder.lastPathComponent == "com.apple.metalfe", parts.count == 2,
               name.cacheMatch(#"(?:opencl_c-[A-Z0-9]{6,32}|monolithic_metal)\.pcm"#) { return true }
            return name.cacheMatch(#"(?:functions|libraries|pipelines)[0-9]{0,3}\.(?:data|list)|[0-9a-fA-F]{16,128}\.(?:bin|metallib|cache)"#)
        case .kernels:
            return name.cacheMatch(#"(?:kernel_)?[0-9a-fA-F]{16,128}\.(?:bin|cubin|ptx|cache|metalbin)"#)
        }
    }
}

struct CacheLocations: Sendable {
    let temp: URL
    let darwinCache: URL
    let library: URL
    let disks: [URL]

    static func current() -> CacheLocations? {
        func path(_ key: Int32) -> URL? {
            let size = confstr(key, nil, 0)
            guard size > 1 else { return nil }
            var text = [CChar](repeating: 0, count: size)
            guard confstr(key, &text, size) == size, let raw = realpath(text, nil) else { return nil }
            defer { free(raw) }
            return URL(fileURLWithFileSystemRepresentation: raw, isDirectory: true, relativeTo: nil)
        }
        guard let t = path(_CS_DARWIN_USER_TEMP_DIR), let c = path(_CS_DARWIN_USER_CACHE_DIR) else { return nil }
        let manager = FileManager.default
        let volumes = manager.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsLocalKey],
                                                options: [.skipHiddenVolumes]) ?? []
        let disks = volumes.filter { url in
            url.path.hasPrefix("/Volumes/") && (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
        }
        return CacheLocations(temp: t, darwinCache: c,
                              library: manager.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true),
                              disks: [URL(fileURLWithPath: "/", isDirectory: true)] + disks)
    }

    func rules(scratchOnly: Bool) -> [CacheRule] {
        var result = [CacheRule]()
        func add(_ root: URL, _ path: String, _ product: DesignProduct, _ kind: CacheKind) {
            let folder = path.isEmpty ? root : root.appendingPathComponent(path, isDirectory: true)
            result.append(CacheRule(folder: folder, product: product, kind: kind))
        }
        for folder in [temp] + disks { add(folder, "", .photoshop, .scratch) }
        for year in 2020...2032 {
            add(temp, "Adobe Photoshop \(year)", .photoshop, .scratch)
            if !scratchOnly { add(library, "Logs/Adobe/Adobe Photoshop \(year)", .photoshop, .logs) }
        }
        if scratchOnly { return result }
        add(library, "Caches/Adobe Camera Raw 2", .photoshop, .cameraRaw)
        for (app, identifiers) in [
            (DesignProduct.photoshop, ["com.adobe.Photoshop"]),
            (.blender, ["org.blenderfoundation.blender"]),
            (.autocad, ["com.autodesk.AutoCAD"] + (2021...2032).map { "com.autodesk.AutoCAD\($0)" }),
            (.sketchup, ["com.sketchup.SketchUp"] + (2021...2032).map { "com.sketchup.SketchUp.\($0)" })
        ] {
            for identifier in identifiers {
                add(library, "Caches/" + identifier, app, .network)
                for folder in ["com.apple.metal", "com.apple.metalfe", "com.apple.gpuarchiver"] {
                    add(darwinCache, identifier + "/" + folder, app, .metal)
                }
            }
        }
        add(library, "Caches/Blender/cycles/kernels", .blender, .kernels)
        return result
    }
}

struct CacheStamp: Equatable, Sendable {
    let node: CacheIdentity
    let size: Int64
    let allocated: Int64
    let seconds: Int
    let nanos: Int
    let change: Int
    let changeNanos: Int
    init?(_ s: stat) {
        guard s.st_mode & S_IFMT == S_IFREG, s.st_nlink == 1, s.st_uid == geteuid(),
              s.st_flags & UInt32(SF_DATALESS | SF_NOUNLINK | SF_RESTRICTED | SF_IMMUTABLE | SF_APPEND |
                                    UF_APPEND | UF_IMMUTABLE | UF_HIDDEN) == 0,
              s.st_mode & 0o7111 == 0, s.st_mode & 0o600 == 0o600, s.st_size >= 0, s.st_blocks >= 0 else { return nil }
        node = CacheIdentity(s); size = s.st_size; allocated = s.st_blocks * 512
        seconds = s.st_mtimespec.tv_sec; nanos = s.st_mtimespec.tv_nsec
        change = s.st_ctimespec.tv_sec; changeNanos = s.st_ctimespec.tv_nsec
    }
}

struct DesignCacheFile: Identifiable, Equatable, Sendable {
    let rule: CacheRule
    let url: URL
    let root: CacheIdentity
    let parent: CacheIdentity
    let stamp: CacheStamp
    var id: String { url.path }
    var database: Bool { rule.kind == .network && url.lastPathComponent.hasPrefix("Cache.db") }
}

struct DesignCacheReport: Sendable {
    var files = [DesignCacheFile]()
    var activity = CacheActivity()
    var missed = 0
    var scratchBytes: Int64 {
        var sizes = activity.anonymous
        for (key, bytes) in activity.activeScratch { sizes[key] = bytes }
        for file in files where file.rule.kind == .scratch { sizes[file.stamp.node] = file.stamp.allocated }
        return sizes.values.reduce(0, +)
    }
    func permitted(_ item: DesignCacheFile) -> Bool {
        !activity.restricted(item.rule.product, kind: item.rule.kind)
            && activity.activeScratch[item.stamp.node] == nil
    }
}

struct CacheRefusal: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

struct DesignCacheEngine: Sendable {
    let locations: CacheLocations
    var activity: @Sendable (Bool) -> CacheActivity = { CacheActivity.current(descriptors: $0) }
    var occupied: @Sendable (URL) -> Bool = { CacheActivity.occupied($0) }
    var move: @Sendable (DesignCacheFile) throws -> Void = { item in
        let url = item.url, expected = item.stamp
        let parent = open(url.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY)
        guard parent >= 0 else { throw CacheRefusal("缓存父目录不可访问") }
        defer { close(parent) }
        var current = stat()
        guard fstat(parent, &current) == 0, CacheIdentity(current) == item.parent,
              fstatat(parent, url.lastPathComponent, &current, AT_SYMLINK_NOFOLLOW) == 0,
              CacheStamp(current) == expected else { throw CacheRefusal("缓存位置或内容已更改") }
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        // Keep Finder's Put Back destination intact. A different inode in the Trash
        // indicates that the source path raced the system move. Never overwrite a replacement.
        guard let destination = result as URL?,
              fstatat(AT_FDCWD, destination.path, &current, AT_SYMLINK_NOFOLLOW_ANY) == 0 else {
            throw CacheRefusal("已请求移入废纸篓，无法复核结果，请核对废纸篓")
        }
        if CacheIdentity(current) != expected.node || current.st_size != expected.size ||
            current.st_mtimespec.tv_sec != expected.seconds || current.st_mtimespec.tv_nsec != expected.nanos {
            if renameatx_np(AT_FDCWD, destination.path, parent, url.lastPathComponent, UInt32(RENAME_EXCL)) == 0 {
                throw CacheRefusal("操作时内容变化，已放回原位")
            }
            throw CacheRefusal("操作时内容变化，请核对系统废纸篓中的 " + destination.lastPathComponent)
        }
    }

    func scan(scratchOnly: Bool = false) -> DesignCacheReport {
        var report = DesignCacheReport()
        var seen = Set<CacheIdentity>()
        for rule in locations.rules(scratchOnly: scratchOnly) {
            if Task.isCancelled { break }
            enumerate(rule, [], root: nil, seen: &seen, report: &report)
        }
        report.activity = activity(true)
        report.files.sort {
            if $0.rule.product != $1.rule.product { return $0.rule.product == .photoshop ||
                ($1.rule.product != .photoshop && $0.rule.product.rawValue < $1.rule.product.rawValue) }
            if $0.rule.kind != $1.rule.kind { return $0.rule.kind == .scratch ||
                ($1.rule.kind != .scratch && $0.rule.kind.rawValue < $1.rule.kind.rawValue) }
            return $0.stamp.allocated == $1.stamp.allocated ? $0.id < $1.id : $0.stamp.allocated > $1.stamp.allocated
        }
        return report
    }

    private func enumerate(_ rule: CacheRule, _ parts: [String], root: CacheIdentity?,
                           seen: inout Set<CacheIdentity>, report: inout DesignCacheReport) {
        let folder = parts.reduce(rule.folder) { $0.appendingPathComponent($1, isDirectory: true) }
        var dir = stat()
        guard fstatat(AT_FDCWD, folder.path, &dir, AT_SYMLINK_NOFOLLOW_ANY) == 0 else {
            if errno != ENOENT { report.missed += 1 }
            return
        }
        guard dir.st_mode & S_IFMT == S_IFDIR, dir.st_flags & UInt32(SF_DATALESS) == 0,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else {
            report.missed += 1; return
        }
        let anchor = root ?? CacheIdentity(dir)
        guard CacheIdentity(dir).disk == anchor.disk else { report.missed += 1; return }
        for name in names where !Task.isCancelled {
            let path = parts + [name]
            if rule.descend(path) {
                enumerate(rule, path, root: anchor, seen: &seen, report: &report)
            } else if rule.matches(path) {
                let url = folder.appendingPathComponent(name, isDirectory: false)
                var s = stat()
                guard fstatat(AT_FDCWD, url.path, &s, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                      s.st_dev == dir.st_dev, let stamp = CacheStamp(s) else { report.missed += 1; continue }
                if seen.insert(stamp.node).inserted {
                    report.files.append(DesignCacheFile(rule: rule, url: url, root: anchor, parent: CacheIdentity(dir), stamp: stamp))
                }
            }
        }
    }

    func remove(_ selection: [DesignCacheFile]) -> (done: Int, errors: [String]) {
        let rules = Set(locations.rules(scratchOnly: false))
        var errors = [String](), done = 0
        let selected = Set(selection.map(\.id))
        let databases = Dictionary(grouping: selection.filter(\.database), by: \.rule)
        var checked = Set<CacheRule>(), failed = Set<CacheRule>()
        for item in selection {
            if Task.isCancelled { break }
            do {
                guard rules.contains(item.rule) else { throw CacheRefusal("位置不在白名单中") }
                if item.database {
                    guard !failed.contains(item.rule) else { throw CacheRefusal("同组缓存未通过核对") }
                    if checked.insert(item.rule).inserted {
                        for related in databases[item.rule] ?? [] {
                            try removeOne(related, selected: selected, checking: true)
                        }
                    }
                }
                try removeOne(item, selected: selected, checking: false)
                done += 1
            } catch {
                if item.database { failed.insert(item.rule) }
                errors.append(item.url.lastPathComponent + "，" + error.localizedDescription)
            }
        }
        return (done, errors)
    }

    private func removeOne(_ item: DesignCacheFile, selected: Set<String>, checking: Bool) throws {
        let url = item.url, rule = item.rule
        let root = rule.folder.pathComponents
        let path = url.pathComponents
        let parent = url.deletingLastPathComponent()
        let changed = CacheRefusal("文件或目录已更改，请刷新后重试")
        let busy = CacheRefusal("软件仍在运行或文件被占用")
        guard url.isFileURL, path.starts(with: root), path.count > root.count,
              rule.matches(Array(path.dropFirst(root.count))), !url.path.utf8.contains(0) else { throw changed }
        var info = stat()
        func verify() throws {
            guard fstatat(AT_FDCWD, rule.folder.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0, CacheIdentity(info) == item.root,
                  fstatat(AT_FDCWD, parent.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0, CacheIdentity(info) == item.parent,
                  info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() || rule.kind == .scratch,
                  access(parent.path, W_OK | X_OK) == 0, access(url.path, R_OK | W_OK) == 0,
                  fstatat(AT_FDCWD, url.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                  CacheStamp(info) == item.stamp, item.stamp.node.disk == item.root.disk else { throw changed }
        }
        try verify()
        if item.database {
            for name in ["Cache.db", "Cache.db-shm", "Cache.db-wal"] {
                let file = parent.appendingPathComponent(name, isDirectory: false)
                if fstatat(AT_FDCWD, file.path, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                    guard selected.contains(file.path) else { throw CacheRefusal("数据库缓存需整组核对") }
                } else if errno != ENOENT { throw changed }
            }
        }
        guard !activity(false).restricted(rule.product, kind: rule.kind), !occupied(url) else { throw busy }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { throw changed }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw busy }
        guard fstat(fd, &info) == 0, CacheStamp(info) == item.stamp else { throw changed }
        guard !activity(false).restricted(rule.product, kind: rule.kind), !occupied(url) else { throw busy }
        try verify()
        if !checking { try move(item) }
    }
}
