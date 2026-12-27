import Foundation
import CryptoKit
import Darwin

struct SweepFile: Identifiable, Hashable, Sendable {
    var id: String { url.path }
    let url: URL
    let bytes: Int64
    let modified: Date
    let device: UInt64
    let inode: UInt64
    let project: String
    let isCache: Bool
    private let ruleProtected: Bool
    var registryRole: String?
    var registryOrder: String?
    var registryClient: String?
    var agentProtected: Bool { registryRole == "original" || registryRole == "dependency" || registryRole == "final" }
    var protected: Bool { ruleProtected || agentProtected }
    let parentInode: UInt64?
    let workspace: URL

    init(url: URL, bytes: Int64, modified: Date, device: UInt64, inode: UInt64, project: String,
         isCache: Bool, protected: Bool, parentInode: UInt64? = nil, workspace: URL? = nil) {
        self.url = url
        self.bytes = bytes
        self.modified = modified
        self.device = device
        self.inode = inode
        self.project = project
        self.isCache = isCache
        self.ruleProtected = protected
        self.parentInode = parentInode
        self.workspace = workspace ?? url.deletingLastPathComponent()
    }
}

struct DuplicateSet: Identifiable, Sendable {
    var id: String { digest }
    let digest: String
    let files: [SweepFile]
}

struct SweepResult: Sendable {
    let files: [SweepFile]
    let duplicates: [DuplicateSet]
    let skipped: Int
    let diagnostics: ScanDiagnostics

    init(files: [SweepFile], duplicates: [DuplicateSet], skipped: Int, diagnostics: ScanDiagnostics = .init()) {
        self.files = files
        self.duplicates = duplicates
        self.skipped = skipped
        self.diagnostics = diagnostics
    }
}

enum WorkspaceScanner {
    // Foundation shortens /private/tmp and /private/var back to their symlink paths,
    // which cannot be passed to open(2) with O_NOFOLLOW_ANY.
    static func canonicalRoot(_ url: URL) -> URL? {
        var before = stat(), after = stat()
        guard url.isFileURL, lstat(url.path, &before) == 0, before.st_mode & S_IFMT == S_IFDIR,
              let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        guard fstatat(AT_FDCWD, resolved, &after, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino else { return nil }
        return URL(fileURLWithFileSystemRepresentation: resolved, isDirectory: true, relativeTo: nil)
    }

    static func scan(root: URL, minimumBytes: Int64,
                     progress: @escaping @Sendable (Int, String) -> Void) async throws -> SweepResult {
        try await scan(roots: [root], minimumBytes: minimumBytes, progress: progress)
    }

    static func scan(roots: [URL], minimumBytes: Int64,
                     visiting: (@Sendable (URL, Int, Int) -> Void)? = nil,
                     progress: @escaping @Sendable (Int, String) -> Void) async throws -> SweepResult {
        try Task.checkCancellation()
        let job = Task.detached(priority: .utility) {
            try ScanJob(roots: roots, threshold: max(1, minimumBytes), visiting: visiting, progress: progress).run()
        }
        return try await withTaskCancellationHandler(operation: { try await job.value },
                                                     onCancel: { job.cancel() })
    }

    // Reused at action time. The caller still needs to validate the file and its ancestors.
    static func classification(root: URL, file: URL) -> (isCache: Bool, protected: Bool) {
        let base = root.standardizedFileURL.pathComponents
        let parts = file.standardizedFileURL.pathComponents
        guard file.isFileURL, root.isFileURL, parts.count > base.count, parts.starts(with: base) else {
            return (false, true)
        }
        return classify(Array(parts.dropFirst(base.count)), rootName: root.lastPathComponent)
    }

    fileprivate static func exclude(_ name: String, parent: String, depth: Int) -> Bool {
        let key = name.lowercased()
        if key == ".扫地机器人成果回收站" || key == ".扫地机器人项目回收站" || key == ".扫地机器人回收站" || key == ".git" || (depth == 1 && name == "扫地机器人") { return true }
        if key == ".atelier_work" && parent.lowercased() == "output" { return false }
        return name.hasPrefix(".") && name != ".DS_Store" && name != ".build"
    }

    private static let dependencyFolders: Set<String> = [
        "node_modules", "vendor", "pods", "venv", "site-packages", "bower_components",
        "carthage", "checkouts", "repositories", "artifacts", "deriveddata", "dependencies",
        "frameworks", "sources", "resources", "assets", "plugins", "lib", "include",
        "textures", "links", "maps", "参考文件", "依赖", "纹理", "贴图", "外部参照"
    ]
    private static let protectedWords = [
        "客户", "甲方", "原始", "原件", "原图", "原稿", "原档", "原版", "源件", "源稿", "源文件", "源图",
        "原文件", "原资料", "微信", "上传", "uploads", "素材", "底图", "备份", "交付", "终稿", "定稿", "模型", "合同",
        "original", "source", "client", "backup", "deliverable", "master", "final"
    ]
    private static let manualExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "gif", "bmp", "webp", "avif", "tif", "tiff",
        "pdf", "txt", "mp4", "mov", "m4v", "mkv", "webm", "avi", "wav", "m4a", "mp3", "aac", "flac"
    ]
    private static let objectExtensions: Set<String> = [
        "o", "pcm", "swiftdeps", "swiftdoc", "swiftsourceinfo", "dia"
    ]

    fileprivate static func classify(_ path: [String], rootName: String) -> (isCache: Bool, protected: Bool) {
        guard let name = path.last else { return (false, true) }
        let directories = path.dropLast()
        let folders = ([rootName] + directories).map { $0.lowercased() }
        let ext = (name as NSString).pathExtension.lowercased()
        for (index, component) in path.enumerated() {
            let parent = index == 0 ? rootName : path[index - 1]
            if exclude(component, parent: parent, depth: index + 1) { return (false, true) }
        }
        let location = folders.joined(separator: "/") + "/" + name.lowercased()
        if folders.contains(where: dependencyFolders.contains)
            || protectedWords.contains(where: { location.contains($0) }) { return (false, true) }
        if name == ".DS_Store" { return (true, false) }
        if folders.last == "__pycache__" && ext == "pyc" { return (true, false) }
        if let build = folders.firstIndex(of: ".build") {
            let compiled = folders.dropFirst(build + 1).contains { $0 == "debug" || $0 == "release" }
            let cache = compiled && objectExtensions.contains(ext)
            return (cache, !cache)
        }
        return (false, !manualExtensions.contains(ext) || folders.contains("__pycache__"))
    }

    static let sharedParents: Set<String> = ["output", "outputs", "tmp", "work"]
    private static let standaloneExtensions: Set<String> = [
        "dwg", "dxf", "dwt", "dgn", "rvt", "rfa", "skp", "3dm", "blend", "ifc", "fbx", "obj",
        "stl", "glb", "gltf", "max", "pln", "psd", "psb", "ai", "indd", "pdf", "docx", "xlsx",
        "pptx", "doc", "xls", "ppt", "zip", "7z", "rar", "tif", "tiff", "jpg", "jpeg", "png", "mp4", "mov"
    ]

    // The same boundary is used for display and again when constructing a project manifest.
    // A loose file gets a slash in its title so it cannot collide with a directory name.
    static func projectScope(_ parts: [String], rootName: String) -> (title: String, depth: Int?, directory: Bool) {
        guard let name = parts.last else { return ("根目录", nil, false) }
        var prefix = 0
        if parts.count > 1, sharedParents.contains(parts[0].lowercased()) { prefix = 1 }
        if parts.count > prefix + 1, parts[prefix] == ".atelier_work",
           (prefix == 0 ? rootName : parts[0]).lowercased() == "output" { prefix += 1 }
        if parts.count > prefix + 1 {
            let title = parts[prefix]
            return (title, prefix + 1, true)
        }
        let container = prefix == 0 ? "根目录" : parts.prefix(prefix).joined(separator: "/")
        if !name.hasPrefix("."), standaloneExtensions.contains((name as NSString).pathExtension.lowercased()) {
            return (container + "/" + name, parts.count, false)
        }
        return (container, nil, false)
    }
}

// This is a synchronous worker on one utility thread. No suspension while its file-provider
// policy is active. Each scan owns its counters, buffer and short-lived size buckets.
private final class ScanJob {
    private let requested: [URL]
    private let threshold: Int64
    private let visiting: (@Sendable (URL, Int, Int) -> Void)?
    private let progress: @Sendable (Int, String) -> Void
    private var files: [SweepFile] = []
    private var reports: [WorkspaceScanReport] = []
    private var invalid = Set<Int>()
    private var nextReport: UInt64 = 0
    private var beganVerification = false
    private struct Candidate {
        let index: Int
        let workspace: Int
        let changeTime: timespec
    }
    private var buckets: [Int64: [Candidate]] = [:]
    private let chunkSize = 1024 * 1024
    private let window: Int64 = 32 * 1024

    init(roots: [URL], threshold: Int64, visiting: (@Sendable (URL, Int, Int) -> Void)?,
         progress: @escaping @Sendable (Int, String) -> Void) {
        requested = roots
        self.threshold = threshold
        self.visiting = visiting
        self.progress = progress
    }

    private func report(_ status: @autoclosure () -> String, force: Bool = false) {
        let time = DispatchTime.now().uptimeNanoseconds
        if force || time >= nextReport {
            progress(files.count, status())
            nextReport = time + 100_000_000
        }
    }

    func run() throws -> SweepResult {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let scope = IOPOL_SCOPE_THREAD
        let previous = getiopolicy_np(type, scope)
        let changed = previous >= 0 && setiopolicy_np(type, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        defer { if changed { _ = setiopolicy_np(type, scope, previous) } }

        try Task.checkCancellation()
        guard !requested.isEmpty else { throw CocoaError(.fileReadNoSuchFile) }
        // Validate every requested root before starting. An unavailable workspace must
        // never look like an empty tree in an otherwise successful combined scan.
        let validated = try requested.map(Self.validateRoot).sorted {
            $0.url.pathComponents.count < $1.url.pathComponents.count
        }
        var roots: [Root] = []
        for candidate in validated {
            try Task.checkCancellation()
            if roots.contains(where: { $0.contains(candidate) }) { continue }
            roots.append(candidate)
        }
        for (index, root) in roots.enumerated() {
            try Task.checkCancellation()
            reports.append(WorkspaceScanReport(workspace: root.url))
            visiting?(root.url, index + 1, roots.count)
            try Task.checkCancellation()
            report(roots.count > 1 ? "正在读取工作区 \(index + 1)/\(roots.count)" : "正在读取目录", force: true)
            try readWorkspace(root, index: index)
        }
        try Task.checkCancellation()
        let duplicates = try compare()
        // A failed comparison must never turn a stale entry into a cleanup candidate.
        if !invalid.isEmpty {
            files = try files.enumerated().compactMap { index, file in
                if index.isMultiple(of: 1024) { try Task.checkCancellation() }
                return invalid.contains(index) ? nil : file
            }
        }
        // A workspace can disappear or be replaced while the other roots are
        // compared. A partial tree must not be reported as a successful scan.
        for root in roots { try root.revalidate() }
        try Task.checkCancellation()
        report("已完成比对", force: true)
        try Task.checkCancellation()
        let diagnostics = ScanDiagnostics(workspaces: reports)
        return SweepResult(files: files, duplicates: duplicates, skipped: diagnostics.skipped, diagnostics: diagnostics)
    }

    private struct Root {
        let url: URL
        let device: dev_t
        let inode: ino_t

        func revalidate() throws {
            let current = try ScanJob.validateRoot(url)
            guard current.device == device, current.inode == inode else {
                throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
        }

        func contains(_ child: Root) -> Bool {
            guard device == child.device else { return false }
            if inode == child.inode { return true }
            let depth = url.pathComponents.count
            let parts = child.url.pathComponents
            guard depth < parts.count else { return false }
            if parts.starts(with: url.pathComponents) { return true }
            // Case-insensitive volumes can have several spellings for the same ancestor.
            let ancestor = NSString.path(withComponents: Array(parts.prefix(depth)))
            var info = stat()
            return fstatat(AT_FDCWD, ancestor, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0
                && info.st_dev == device && info.st_ino == inode
        }
    }

    private static func validateRoot(_ requested: URL) throws -> Root {
        try Task.checkCancellation()
        guard requested.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        var info = stat()
        guard let base = WorkspaceScanner.canonicalRoot(requested),
              fstatat(AT_FDCWD, base.path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              info.st_flags & UInt32(SF_DATALESS) == 0, access(base.path, R_OK | X_OK) == 0,
              !base.pathComponents.contains(where: { [".扫地机器人成果回收站", ".扫地机器人项目回收站", ".扫地机器人回收站", ".git"].contains($0.lowercased()) }),
              base.lastPathComponent != "扫地机器人",
              try base.resourceValues(forKeys: [.isPackageKey]).isPackage != true else {
            throw CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: requested.path])
        }
        return Root(url: base, device: info.st_dev, inode: info.st_ino)
    }

    private static let keys: Set<URLResourceKey> = [
        .isDirectoryKey, .isPackageKey, .isHiddenKey, .isAliasFileKey,
        .isReadableKey, .isExecutableKey, .isUbiquitousItemKey
    ]

    private func readWorkspace(_ root: Root, index: Int) throws {
        try root.revalidate()
        let base = root.url
        var rootError: Error?
        guard let walk = FileManager.default.enumerator(at: base, includingPropertiesForKeys: Array(Self.keys),
                options: [.skipsPackageDescendants], errorHandler: { [weak self] url, error in
                    if url.path == base.path { rootError = error; return false }
                    self?.reports[index].record(Self.failure(error), at: url, isDirectory: url.hasDirectoryPath)
                    return !Task.isCancelled
                }) else { throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: base.path]) }

        let baseDepth = base.pathComponents.count
        let baseName = base.lastPathComponent
        while true {
            try Task.checkCancellation()
            let more: Bool = autoreleasepool {
                guard let url = walk.nextObject() as? URL else { return false }
                let path = Array(url.pathComponents.dropFirst(baseDepth))
                guard let name = path.last else {
                    reports[index].record(.unreadable, at: url, isDirectory: url.hasDirectoryPath)
                    return true
                }
                var item = stat()
                let parentInode: UInt64
                do throws(ScanSkipReason) {
                    parentInode = try Self.inspect(url, root: root, path: path, name: name, item: &item)
                } catch {
                    // NSDirectoryEnumerator also skips a subsequent sibling tree if this is
                    // called for a regular file. Only prune entries that can have children.
                    let folder = url.hasDirectoryPath || item.st_mode & S_IFMT == S_IFDIR
                    if folder { walk.skipDescendants() }
                    reports[index].record(error, at: url, isDirectory: folder)
                    return true
                }
                if item.st_mode & S_IFMT == S_IFDIR { return true }
                let rule = WorkspaceScanner.classify(path, rootName: baseName)
                let locked = item.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND | SF_NOUNLINK | SF_RESTRICTED) != 0
                let blocked = rule.protected || locked || item.st_uid != geteuid() || item.st_mode & 0o7311 != 0o200
                let file = SweepFile(url: URL(fileURLWithPath: url.path, isDirectory: false), bytes: item.st_size,
                                     modified: Self.modified(item), device: Self.device(item), inode: UInt64(item.st_ino),
                                     project: WorkspaceScanner.projectScope(path, rootName: baseName).title, isCache: rule.isCache && !blocked,
                                     protected: blocked, parentInode: parentInode, workspace: base)
                if file.bytes >= threshold {
                    buckets[file.bytes, default: []].append(Candidate(index: files.count, workspace: index,
                                                                      changeTime: item.st_ctimespec))
                }
                files.append(file)
                reports[index].fileCount += 1
                report("正在读取工作区 \(index + 1) · \(reports[index].fileCount) 个文件")
                return true
            }
            if !more { break }
        }
        if let rootError { throw rootError }
        try root.revalidate()
    }

    private static func failure(_ code: Int32) -> ScanSkipReason {
        switch code {
        case ELOOP: return .link
        case ENOENT, ENOTDIR, ESTALE: return .changed
        default: return .unreadable
        }
    }

    private static func failure(_ error: Error) -> ScanSkipReason {
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain { return failure(Int32(ns.code)) }
        if let cocoa = error as? CocoaError, cocoa.code == .fileNoSuchFile || cocoa.code == .fileReadNoSuchFile {
            return .changed
        }
        return .unreadable
    }

    private static func inspect(_ url: URL, root: Root, path: [String], name: String,
                                item: inout stat) throws(ScanSkipReason) -> UInt64 {
        // Legacy iCloud placeholders may also have a leading dot.
        if name.hasPrefix(".") && !url.hasDirectoryPath && name.lowercased().hasSuffix(".icloud") {
            throw .notDownloaded
        }
        let parent = path.dropLast().last ?? root.url.lastPathComponent
        if WorkspaceScanner.exclude(name, parent: parent, depth: path.count) { throw .excluded }
        let inode = try readMetadata(url, name: name, item: &item)
        guard item.st_dev == root.device else { throw .otherVolume }
        if item.st_flags & UInt32(SF_DATALESS) != 0 { throw .notDownloaded }
        if item.st_flags & UInt32(UF_HIDDEN) != 0 { throw .excluded }
        let kind = item.st_mode & S_IFMT
        if kind == S_IFLNK || (kind == S_IFREG && item.st_nlink > 1) { throw .link }
        guard kind == S_IFDIR || kind == S_IFREG else { throw .unsupported }
        if kind == S_IFREG && item.st_nlink != 1 { throw .changed }
        if kind == S_IFREG && name.lowercased().hasSuffix(".icloud") { throw .notDownloaded }
        let values: URLResourceValues
        do { values = try url.resourceValues(forKeys: keys) }
        catch { throw failure(error) }
        if values.isAliasFile == true { throw .link }
        if values.isPackage == true { throw .excluded }
        if values.isHidden == true && name != ".DS_Store" && name != ".build" && name != ".atelier_work" {
            throw .excluded
        }
        if values.isUbiquitousItem == true {
            let status: URLUbiquitousItemDownloadingStatus?
            do { status = try url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus }
            catch { throw failure(error) }
            guard let status else { throw .unreadable }
            guard status == .current || status == .downloaded else { throw .notDownloaded }
        }
        guard values.isReadable == true, kind != S_IFDIR || values.isExecutable == true else { throw .unreadable }
        return inode
    }

    // Read the entry relative to the same open directory whose identity we record.
    // A path replacement between two independent stat calls cannot pair unrelated objects.
    private static func readMetadata(_ url: URL, name: String, item: inout stat) throws(ScanSkipReason) -> UInt64 {
        let parent = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else { throw failure(errno) }
        defer { close(parent) }
        var directory = stat()
        guard fstat(parent, &directory) == 0,
              fstatat(parent, name, &item, AT_SYMLINK_NOFOLLOW_ANY) == 0 else { throw failure(errno) }
        guard directory.st_dev == item.st_dev else { throw .otherVolume }
        return UInt64(directory.st_ino)
    }

    private static func device(_ info: stat) -> UInt64 {
        UInt64(UInt32(bitPattern: info.st_dev))
    }

    private static func modified(_ info: stat) -> Date {
        Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000)
    }

    private func compare() throws -> [DuplicateSet] {
        report("正在比对同尺寸文件", force: true)
        guard !buckets.isEmpty else { return [] }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 64)
        defer { buffer.deallocate() }
        var matches: [(SHA256.Digest, [Candidate])] = []
        for (size, indices) in buckets {
            try Task.checkCancellation()
            guard indices.count > 1 else { continue }
            var candidates = indices
            if size > 3 * window {
                let sampled = try hashGroups(indices, sample: true, buffer: buffer)
                candidates = []
                for group in sampled.values {
                    try Task.checkCancellation()
                    if group.count > 1 { candidates.append(contentsOf: group) }
                }
            }
            if candidates.isEmpty { continue }
            let verified = try hashGroups(candidates, sample: false, buffer: buffer)
            for (digest, group) in verified where group.count > 1 {
                try Task.checkCancellation()
                matches.append((digest, group))
            }
        }
        // An early match may have changed while other (possibly large) files were being read.
        if !matches.isEmpty { report("正在复核重复文件", force: true) }
        var result: [DuplicateSet] = []
        for (digest, group) in matches {
            var members: [SweepFile] = []
            for candidate in group {
                try Task.checkCancellation()
                do {
                    try checkPath(candidate)
                    members.append(files[candidate.index])
                } catch {
                    reject(candidate, reason: error)
                }
            }
            guard members.count > 1 else { continue }
            members.sort(by: Self.keepFirst)
            let id = digest.map { String(format: "%02x", $0) }.joined()
            result.append(DuplicateSet(digest: id, files: members))
        }
        return result.sorted {
            let lhs = $0.files[0].bytes * Int64($0.files.count - 1)
            let rhs = $1.files[0].bytes * Int64($1.files.count - 1)
            return lhs == rhs ? $0.digest < $1.digest : lhs > rhs
        }
    }

    private static func keepFirst(_ a: SweepFile, _ b: SweepFile) -> Bool {
        if a.protected != b.protected { return a.protected }
        if a.isCache != b.isCache { return !a.isCache }
        if a.modified != b.modified { return a.modified < b.modified }
        if a.id.count != b.id.count { return a.id.count < b.id.count }
        return a.id < b.id
    }

    private func reject(_ candidate: Candidate, reason: ScanSkipReason) {
        guard invalid.insert(candidate.index).inserted else { return }
        reports[candidate.workspace].fileCount -= 1
        reports[candidate.workspace].record(reason, at: files[candidate.index].url, isDirectory: false)
    }

    private func hashGroups(_ indices: [Candidate], sample: Bool,
                            buffer: UnsafeMutableRawPointer) throws -> [SHA256.Digest: [Candidate]] {
        var bins: [SHA256.Digest: [Candidate]] = [:]
        for candidate in indices {
            try Task.checkCancellation()
            do {
                let digest = try hash(candidate, sample: sample, buffer: buffer)
                if sample { reports[candidate.workspace].sampledFiles += 1 }
                else { reports[candidate.workspace].verifiedFiles += 1 }
                bins[digest, default: []].append(candidate)
            } catch let reason as ScanSkipReason {
                reject(candidate, reason: reason)
            }
        }
        return bins
    }

    private func checkIdentity(_ info: stat, candidate: Candidate) throws(ScanSkipReason) {
        let file = files[candidate.index]
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              Self.device(info) == file.device, UInt64(info.st_ino) == file.inode,
              info.st_size == file.bytes, Self.modified(info) == file.modified,
              info.st_ctimespec.tv_sec == candidate.changeTime.tv_sec,
              info.st_ctimespec.tv_nsec == candidate.changeTime.tv_nsec,
              info.st_flags & UInt32(SF_DATALESS) == 0 else { throw .changed }
    }

    private func checkPath(_ candidate: Candidate) throws(ScanSkipReason) {
        let file = files[candidate.index]
        var info = stat()
        let parent: UInt64
        do { parent = try Self.readMetadata(file.url, name: file.url.lastPathComponent, item: &info) }
        catch { throw error == .unreadable ? .unreadable : .changed }
        guard parent == file.parentInode else { throw .changed }
        try checkIdentity(info, candidate: candidate)
    }

    private func hash(_ candidate: Candidate, sample: Bool, buffer: UnsafeMutableRawPointer) throws -> SHA256.Digest {
        let file = files[candidate.index]
        let fd = open(file.url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else {
            throw Self.failure(errno) == .unreadable ? ScanSkipReason.unreadable : ScanSkipReason.changed
        }
        defer { close(fd) }
        var start = stat()
        guard fstat(fd, &start) == 0 else { throw ScanSkipReason.unreadable }
        try checkIdentity(start, candidate: candidate)
        var sha = SHA256()
        let starts: [Int64] = sample ? [0, (file.bytes - window) / 2, file.bytes - window] : [0]
        var consumed: Int64 = 0
        defer { reports[candidate.workspace].bytesRead += consumed }
        for offset in starts {
            var position = offset
            let end = sample ? offset + window : file.bytes
            while position < end {
                let firstFullRead = !sample && !beganVerification
                if firstFullRead { beganVerification = true }
                report(readStatus(sample: sample, consumed: consumed), force: firstFullRead)
                try Task.checkCancellation()
                let length = Int(min(Int64(chunkSize), end - position))
                let n = pread(fd, buffer, length, position)
                if n < 0 && errno == EINTR { continue }
                guard n >= 0 else { throw ScanSkipReason.unreadable }
                guard n > 0 else { throw ScanSkipReason.changed }
                consumed += Int64(n)
                sha.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: n))
                position += Int64(n)
            }
        }
        try checkPath(candidate)
        return sha.finalize()
    }

    private func readStatus(sample: Bool, consumed: Int64) -> String {
        let phase = sample ? "正在抽样" : "正在校验文件"
        let total = reports.reduce(consumed) { $0 + $1.bytesRead }
        guard total >= 1_048_576 else { return phase }
        return "\(phase) · 累计读取 \(total / 1_048_576) MiB"
    }
}
