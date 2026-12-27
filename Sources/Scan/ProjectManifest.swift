import Foundation
import CryptoKit
import Darwin

struct ProjectEntry: Codable, Sendable {
    let url: URL
    let device: UInt64
    let inode: UInt64
    let parentInode: UInt64
    let isDirectory: Bool
}

struct ProjectManifest: Codable, Sendable {
    let workspace: URL
    let projectKey: String
    let title: String
    let entries: [ProjectEntry]
    let count: Int
    let bytes: Int64
    let fingerprint: String
    let blocker: String?
    let embeddedApps: [String]
    // Absent in older recovery journals. Repository metadata is part of the
    // existing fingerprint, never an independently movable project entry.
    var repositoryPaths: [String]? = nil
    static let repositoryNames: Set<String> = [".git", ".hg", ".svn"]

    static func make(files: [SweepFile]) -> ProjectManifest {
        let workspace = files.first?.workspace ?? URL(fileURLWithPath: "/", isDirectory: true)
        let title = files.first?.project ?? ""
        let key = workspace.path + "\u{0}" + title
        do {
            let snapshot = try ProjectSnapshot(workspace: workspace, title: title)
            let plans = try snapshot.plan(files)
            return try snapshot.capture(plans, expected: files)
        } catch {
            // A partial inventory must not be actionable. Keep only the previously observed
            // lower bound if the filesystem cannot provide a complete snapshot.
            return ProjectManifest(workspace: workspace, projectKey: key, title: title, entries: [],
                                   count: files.count, bytes: files.reduce(0) { $0 + $1.bytes },
                                   fingerprint: "", blocker: error.localizedDescription, embeddedApps: [])
        }
    }

    static func validate(_ manifest: ProjectManifest) throws {
        try validate(manifest, locations: manifest.entries.map(\.url))
    }

    // For interrupted moves and restores, the recovery store supplies one physical location
    // for each original entry, in manifest order. A name change never changes its identity.
    static func validate(_ manifest: ProjectManifest, locations: [URL]) throws {
        if let reason = manifest.blocker { throw ProjectIssue(reason) }
        guard !manifest.entries.isEmpty, locations.count == manifest.entries.count,
              manifest.projectKey == manifest.workspace.path + "\u{0}" + manifest.title else {
            throw ProjectIssue("项目清单不完整，请重新扫描")
        }
        let snapshot = try ProjectSnapshot(workspace: manifest.workspace, title: manifest.title)
        let plans = zip(manifest.entries, locations).map {
            ProjectPlan(url: $0.url, directory: $0.isDirectory, location: $1, previous: $0)
        }
        let current = try snapshot.capture(plans, expected: [])
        if let reason = current.blocker { throw ProjectIssue(reason) }
        guard current.fingerprint == manifest.fingerprint, current.count == manifest.count,
              current.bytes == manifest.bytes, current.embeddedApps == manifest.embeddedApps,
              current.repositoryPaths == manifest.repositoryPaths else {
            throw ProjectIssue.changed
        }
    }
}

private struct ProjectIssue: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
    static let changed = ProjectIssue("项目内容或位置已变更，请重新扫描")
    static let boundary = ProjectIssue("涉及工作区、共享目录或系统文件，不能整单处理")
}

private struct ProjectPlan {
    let url: URL
    let directory: Bool
    let location: URL
    let previous: ProjectEntry?
}

private final class ProjectSnapshot {
    private let workspace: URL
    private let title: String
    private let prefix: String
    private let device: dev_t
    private var expected: [String:SweepFile] = [:]
    private var hash = SHA256()
    private var count = 0
    private var bytes: Int64 = 0
    private var blocker: String?
    private var embeddedApps: [String] = []
    private var repositories: [String] = []
    private static let vault = ".扫地机器人项目回收站"
    private static let reserved: Set<String> = [
        "扫地机器人", "扫地机器人.app", ".扫地机器人成果回收站", ".扫地机器人回收站", vault, ".trash", ".trashes"
    ]
    private static let infrastructure: Set<String> = [
        "node_modules", "__pycache__", "venv", "site-packages", "vendor", "pods", "sources",
        "dependencies", "lib", "bin", "frameworks", "plugins", "library", "applications", "system"
    ]

    init(workspace: URL, title: String) throws {
        try Task.checkCancellation()
        var root = stat()
        guard !title.isEmpty, workspace.path != "/", WorkspaceScanner.canonicalRoot(workspace)?.path == workspace.path,
              !workspace.pathComponents.contains(where: { Self.reserved.contains($0.lowercased()) || ProjectManifest.repositoryNames.contains($0.lowercased()) || $0.lowercased().hasSuffix(".app") }),
              fstatat(AT_FDCWD, workspace.path, &root, AT_SYMLINK_NOFOLLOW_ANY) == 0 else {
            throw ProjectIssue.boundary
        }
        self.workspace = workspace
        self.title = title
        prefix = workspace.path + "/"
        device = root.st_dev
        append(workspace.path)
        append(title)
        append([Self.deviceID(root), root.st_ino])
    }

    private func relative(_ url: URL) throws -> [String] {
        guard url.isFileURL, url.path.hasPrefix(prefix), !url.path.utf8.contains(0) else { throw ProjectIssue.boundary }
        let parts = url.path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw ProjectIssue.boundary
        }
        return parts
    }

    func plan(_ files: [SweepFile]) throws -> [ProjectPlan] {
        var units: [String:Bool] = [:]
        for file in files {
            try Task.checkCancellation()
            guard file.workspace.path == workspace.path, file.project == title else { throw ProjectIssue.boundary }
            let parts = try relative(file.url)
            let scope = WorkspaceScanner.projectScope(parts, rootName: workspace.lastPathComponent)
            guard let depth = scope.depth else { throw ProjectIssue("共享位置的散文件需单独核对，不能整单处理") }
            guard scope.title == title else { throw ProjectIssue.boundary }
            units[parts.prefix(depth).joined(separator: "/")] = scope.directory
        }
        return units.keys.sorted().map {
            let directory = units[$0] == true
            let url = URL(fileURLWithPath: prefix + $0, isDirectory: directory)
            return ProjectPlan(url: url, directory: directory, location: url, previous: nil)
        }
    }

    func capture(_ plans: [ProjectPlan], expected files: [SweepFile]) throws -> ProjectManifest {
        guard !plans.isEmpty else { throw ProjectIssue.boundary }
        for file in files {
            guard expected.updateValue(file, forKey: file.id) == nil else { throw ProjectIssue.changed }
        }
        var entries: [ProjectEntry] = []
        var seen = Set<UInt64>()
        for (index, plan) in plans.enumerated() {
            try Task.checkCancellation()
            let parts = try relative(plan.url)
            let scope = WorkspaceScanner.projectScope(parts + (plan.directory ? ["文件"] : []),
                                                       rootName: workspace.lastPathComponent)
            guard scope.title == title, scope.directory == plan.directory, scope.depth == parts.count,
                  let name = parts.last, !name.hasPrefix("."), !Self.reserved.contains(name.lowercased()),
                  !Self.infrastructure.contains(name.lowercased()), !name.lowercased().hasSuffix(".app"),
                  !WorkspaceScanner.sharedParents.contains(name.lowercased()) else {
                throw ProjectIssue.boundary
            }
            if let executable = Bundle.main.executableURL?.path,
               [plan.url, plan.location].contains(where: { executable == $0.path || executable.hasPrefix($0.path + "/") }) {
                throw ProjectIssue("不能处理扫地机器人自身的文件")
            }
            let moved = plan.url.path != plan.location.path
            if moved {
                let location = try relative(plan.location)
                guard location.count == 3, location[0] == Self.vault, location.last == "\(index).item",
                      plan.previous != nil else { throw ProjectIssue.boundary }
            }
            let entry = try inspect(plan)
            guard seen.insert(entry.inode).inserted else { throw ProjectIssue.boundary }
            entries.append(entry)
        }
        guard expected.isEmpty else { throw ProjectIssue.changed }
        let fingerprint = hash.finalize().map { String(format: "%02x", $0) }.joined()
        return ProjectManifest(workspace: workspace, projectKey: workspace.path + "\u{0}" + title,
                               title: title, entries: entries, count: count, bytes: bytes,
                               fingerprint: fingerprint, blocker: blocker, embeddedApps: embeddedApps,
                               repositoryPaths: repositories.isEmpty ? nil : repositories)
    }

    private func inspect(_ plan: ProjectPlan) throws -> ProjectEntry {
        let location = plan.location
        let parent = open(location.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else { throw ProjectIssue.changed }
        defer { close(parent) }
        var dir = stat(), node = stat()
        let name = location.lastPathComponent
        guard fstat(parent, &dir) == 0, dir.st_dev == device,
              fstatat(parent, name, &node, AT_SYMLINK_NOFOLLOW) == 0, node.st_dev == device,
              node.st_mode & S_IFMT == (plan.directory ? S_IFDIR : S_IFREG) else { throw ProjectIssue.changed }
        let originalParent = plan.previous?.parentInode ?? dir.st_ino
        if let prior = plan.previous {
            guard prior.inode == node.st_ino, prior.device == Self.deviceID(node),
                  location.path != plan.url.path || dir.st_ino == originalParent else { throw ProjectIssue.changed }
        }
        append(plan.url.path)
        append([originalParent])
        try visit(parent: parent, parentInode: dir.st_ino, name: name, path: plan.url.path, node: node, top: true)
        var end = stat()
        guard fstatat(parent, name, &end, AT_SYMLINK_NOFOLLOW) == 0, Self.stable(node, end) else { throw ProjectIssue.changed }
        return ProjectEntry(url: plan.url, device: Self.deviceID(node), inode: node.st_ino,
                            parentInode: originalParent, isDirectory: plan.directory)
    }

    private func visit(parent: Int32, parentInode: UInt64, name: String, path: String, node: stat, top: Bool) throws {
        try Task.checkCancellation()
        let mode = node.st_mode & S_IFMT
        guard node.st_dev == device else { throw ProjectIssue("项目跨越磁盘，不能整单处理") }
        guard node.st_flags & UInt32(SF_DATALESS) == 0 else { throw ProjectIssue("项目中有尚未下载的文件") }
        let key = name.lowercased()
        if !top && ProjectManifest.repositoryNames.contains(key) {
            // Record the relative name for review. Still walk every descendant
            // and validate metadata on both sides of the whole-folder move.
            repositories.append(String(path.dropFirst(prefix.count)))
        } else if key == "扫地机器人" || key == "扫地机器人.app" {
            forbid("项目内包含扫地机器人自身")
        } else if Self.reserved.contains(key) {
            forbid("项目内包含回收站或隔离区")
        } else if key.hasSuffix(".icloud") {
            forbid("项目中有尚未下载的云端占位文件")
        } else if !top && mode == S_IFDIR && key.hasSuffix(".app") {
            embeddedApps.append(String(path.dropFirst(prefix.count)))
        }
        if node.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND | SF_NOUNLINK | SF_RESTRICTED) != 0 {
            forbid("项目中有受系统保护或锁定的文件")
        }
        if node.st_uid != geteuid() { forbid("项目中有其他用户的文件") }
        if mode != S_IFDIR && node.st_nlink != 1 { forbid("项目中存在硬链接，不能整单处理") }
        // Use the original absolute name. Top-level ctime changes when moved to a vault,
        // but nested names and inode metadata must match exactly through a restore.
        append(path)
        append([Self.deviceID(node), node.st_ino, UInt64(node.st_mode), UInt64(node.st_flags),
                UInt64(node.st_uid), UInt64(node.st_gid), UInt64(node.st_nlink), UInt64(bitPattern: node.st_size),
                UInt64(truncatingIfNeeded: node.st_mtimespec.tv_sec), UInt64(node.st_mtimespec.tv_nsec),
                top ? 0 : UInt64(truncatingIfNeeded: node.st_ctimespec.tv_sec),
                top ? 0 : UInt64(node.st_ctimespec.tv_nsec)])
        if mode == S_IFDIR {
            try descend(parent: parent, name: name, path: path, node: node)
            return
        }
        guard mode == S_IFREG || mode == S_IFLNK else { throw ProjectIssue("目录包含设备、套接字等特殊文件") }
        if let file = expected.removeValue(forKey: path) {
            let modified = Date(timeIntervalSince1970: Double(node.st_mtimespec.tv_sec) + Double(node.st_mtimespec.tv_nsec) / 1e9)
            guard mode == S_IFREG, file.inode == node.st_ino, file.parentInode == parentInode,
                  file.device == Self.deviceID(node), file.bytes == node.st_size, file.modified == modified else {
                throw ProjectIssue.changed
            }
        }
        guard node.st_size >= 0, node.st_size <= Int64.max - bytes else { throw ProjectIssue.changed }
        count += 1
        bytes += node.st_size
    }

    private func descend(parent: Int32, name: String, path: String, node: stat) throws {
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ProjectIssue("目录不可读取，无法完整核对项目") }
        guard let stream = fdopendir(fd) else { close(fd); throw ProjectIssue.changed }
        defer { closedir(stream) }
        var current = stat()
        guard fstat(fd, &current) == 0, Self.stable(node, current) else { throw ProjectIssue.changed }
        var names: [String] = []
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let item = readdir(stream) else {
                if errno != 0 { throw ProjectIssue.changed }
                break
            }
            let child = withUnsafePointer(to: &item.pointee.d_name) {
                String(validatingCString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            guard let name = child else { throw ProjectIssue("目录中存在不可识别的文件名") }
            if name != "." && name != ".." { names.append(name) }
        }
        names.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        for name in names {
            var child = stat()
            guard fstatat(fd, name, &child, AT_SYMLINK_NOFOLLOW) == 0 else { throw ProjectIssue.changed }
            try visit(parent: fd, parentInode: node.st_ino, name: name, path: path + "/" + name, node: child, top: false)
        }
        guard fstat(fd, &current) == 0, Self.stable(node, current) else { throw ProjectIssue.changed }
    }

    private func forbid(_ reason: String) { if blocker == nil { blocker = reason } }

    private static func stable(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size
            && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
            && a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }

    private static func deviceID(_ info: stat) -> UInt64 { UInt64(UInt32(bitPattern: info.st_dev)) }
    private func append(_ text: String) {
        text.withCString { hash.update(bufferPointer: UnsafeRawBufferPointer(start: $0, count: text.utf8.count + 1)) }
    }
    private func append(_ values: [UInt64]) {
        values.withUnsafeBytes { hash.update(bufferPointer: $0) }
    }
}
