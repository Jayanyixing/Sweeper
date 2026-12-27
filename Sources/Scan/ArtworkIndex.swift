import Foundation
import Darwin

struct ArtworkFile: Identifiable, Sendable {
    var id: String { url.path }
    let url: URL
    let root: URL
    let bytes: Int64
    let allocated: Int64
    let modified: Date
    let supplemental: Bool
    var device: UInt64? = nil
    var inode: UInt64? = nil
}

struct ArtworkIndex: Sendable {
    let files: [ArtworkFile]
    let skipped: Int
    let inaccessible: [URL]

    static func allowedRoot(_ url: URL) -> Bool {
        guard let path = ArtworkWalk.physical(url) else { return false }
        return ArtworkWalk.permitted(path)
    }

    // Synchronous worker. Keep the no-download policy on this thread for the
    // entire walk. No image is opened, mapped, hashed or decoded.
    static func scan(roots: [URL], supplemental: [URL]) throws -> ArtworkIndex {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let scope = IOPOL_SCOPE_THREAD
        let previous = getiopolicy_np(type, scope)
        let changed = previous >= 0 && setiopolicy_np(type, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0
        defer { if changed { _ = setiopolicy_np(type, scope, previous) } }
        let walk = ArtworkWalk()
        try walk.collect(roots, additional: false)
        try walk.collect(supplemental, additional: true)
        try Task.checkCancellation()
        return ArtworkIndex(files: walk.files.sorted {
            if $0.allocated != $1.allocated { return $0.allocated > $1.allocated }
            return $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes
        }, skipped: walk.skipped, inaccessible: walk.unavailable.values.sorted { $0.path < $1.path })
    }
}

private final class ArtworkWalk {
    private struct Identity: Hashable {
        let device: dev_t
        let inode: ino_t
        init(_ s: stat) { device = s.st_dev; inode = s.st_ino }
    }
    private static let excluded: Set<String> = [
        ".git", ".gitmodules", ".svn", ".hg", ".codex", ".claude", ".agents", ".config", ".cache",
        ".ssh", ".aws", ".gnupg", ".kube", ".docker", ".azure", ".password-store", ".secrets",
        ".trash", ".trashes", ".spotlight-v100", ".fseventsd", ".documentrevisions-v100", ".timemachine",
        "$recycle.bin", "system volume information", "trash", "回收站", "废纸篓", "隔离区",
        "library", "applications", "system", "keychains", "credentials", "passwords", "secrets",
        "钥匙串", "凭证", "密码", "密钥", "mail", "messages", "聊天记录", "聊天", "通讯录", "媒体库",
        "node_modules", ".venv", "venv", "site-packages", ".build", "deriveddata", "pods",
        "扫地机器人", ".扫地机器人回收站", ".扫地机器人项目回收站", ".扫地机器人成果回收站"
    ]
    private static let packages: Set<String> = [
        "app", "framework", "pkg", "bundle", "plugin", "appex", "xcodeproj", "xcworkspace",
        "photoslibrary", "photolibrary", "musiclibrary", "imovielibrary", "fcpbundle", "sparsebundle",
        "rtfd", "playground", "keychain", "keychain-db", "pages", "key", "numbers", "prefpane"
    ]
    private static func excluded(_ name: String) -> Bool {
        let folded = name.lowercased()
        return excluded.contains(folded) || folded.hasPrefix(".扫地机器人") ||
            packages.contains((folded as NSString).pathExtension)
    }

    // macOS exposes /tmp and /var as system aliases. No project-created link
    // is resolved, including through an ancestor of a supplemental directory.
    static func physical(_ url: URL) -> String? {
        guard url.isFileURL, !url.path.utf8.contains(0) else { return nil }
        let path = url.path
        guard path.hasPrefix("/"), !path.components(separatedBy: "/").contains(where: { $0 == ".." || $0 == "." })
        else { return nil }
        return path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
    }

    static func permitted(_ path: String) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let temporary = physical(FileManager.default.temporaryDirectory) ?? "/private/tmp"
        let parts = path.split(separator: "/").map(String.init)
        guard !parts.isEmpty, !parts.contains(where: excluded) else { return false }
        if path.hasPrefix(home + "/") {
            let relative = String(path.dropFirst(home.count + 1))
            let broad: Set<String> = ["desktop", "documents", "downloads", "pictures", "movies", "music",
                                      "public", "sites", "developer", ".gemini", "documents/chatgpt", "documents/codex"]
            return !relative.isEmpty && !broad.contains(relative.lowercased())
        }
        if path.hasPrefix("/Volumes/") { return parts.count >= 3 }
        return path.hasPrefix("/private/tmp/") || path.hasPrefix(temporary + "/")
    }

    var files = [ArtworkFile]()
    var skipped = 0
    var unavailable = [String: URL]()
    private var seenFolders = Set<Identity>()
    private var seenFiles = Set<Identity>()
    private var requested = Set<String>()

    private func failed(_ url: URL) {
        unavailable[url.path] = url
        skipped += 1
    }

    func collect(_ urls: [URL], additional: Bool) throws {
        // Main workspaces take precedence. Within each category prefer the most
        // specific root, with stable ownership for overlaps and hard links.
        for input in urls.sorted(by: { $0.path.count == $1.path.count ? $0.path < $1.path : $0.path.count > $1.path.count }) {
            try Task.checkCancellation()
            guard let path = Self.physical(input), Self.permitted(path) else { failed(input); continue }
            guard requested.insert(path).inserted else { continue }
            let root = URL(fileURLWithPath: path, isDirectory: true)
            var s = stat()
            guard fstatat(AT_FDCWD, path, &s, AT_SYMLINK_NOFOLLOW_ANY) == 0, s.st_mode & S_IFMT == S_IFDIR,
                  s.st_flags & UInt32(SF_DATALESS) == 0 else { failed(input); continue }
            try walk(root: root, start: Identity(s), additional: additional)
        }
    }

    private func walk(root: URL, start: Identity, additional: Bool) throws {
        var stack = [(root, start)]
        while let (url, expected) = stack.popLast() {
            try Task.checkCancellation()
            if seenFolders.contains(expected) { continue }
            try autoreleasepool {
                let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW_ANY | O_NONBLOCK)
                guard fd >= 0 else { failed(url); return }
                guard let stream = fdopendir(fd) else { close(fd); failed(url); return }
                defer { closedir(stream) }
                var s = stat()
                guard fstat(fd, &s) == 0, Identity(s) == expected,
                      s.st_flags & UInt32(SF_DATALESS) == 0 else { failed(url); return }
                guard let metadata = try? url.resourceValues(forKeys: [.isPackageKey, .isAliasFileKey]) else {
                    failed(url); return
                }
                guard metadata.isPackage != true, metadata.isAliasFile != true else {
                    skipped += 1; return
                }
                seenFolders.insert(expected)
                while true {
                    try Task.checkCancellation()
                    errno = 0
                    guard let entry = readdir(stream) else {
                        if errno != 0 { failed(url) }
                        break
                    }
                    let kind = Int32(entry.pointee.d_type)
                    if kind == DT_LNK { skipped += 1; continue }
                    guard kind == DT_DIR || kind == DT_REG || kind == DT_UNKNOWN else { continue }
                    let name = withUnsafePointer(to: &entry.pointee.d_name) {
                        String(validatingCString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
                    }
                    guard let name else { skipped += 1; continue }
                    if name == "." || name == ".." { continue }
                    let suffix = name.suffix(4).lowercased()
                    let candidate = (suffix == ".psd" || suffix == ".psb") && !name.hasPrefix("._")
                    if kind == DT_REG && !candidate { continue }
                    if kind != DT_REG && Self.excluded(name) { skipped += 1; continue }
                    var node = stat()
                    guard fstatat(fd, name, &node, AT_SYMLINK_NOFOLLOW) == 0 else { failed(url); continue }
                    guard node.st_dev == start.device && node.st_flags & UInt32(SF_DATALESS) == 0 else {
                        skipped += 1; continue
                    }
                    let id = Identity(node)
                    if node.st_mode & S_IFMT == S_IFDIR {
                        stack.append((url.appendingPathComponent(name, isDirectory: true), id))
                    } else if candidate, node.st_mode & S_IFMT == S_IFREG {
                        guard seenFiles.insert(id).inserted else { skipped += 1; continue }
                        let date = Date(timeIntervalSince1970: Double(node.st_mtimespec.tv_sec) +
                                        Double(node.st_mtimespec.tv_nsec) / 1e9)
                        let blocks = max(Int64(0), Int64(node.st_blocks))
                        let allocated = blocks > Int64.max / 512 ? Int64.max : blocks * 512
                        files.append(ArtworkFile(url: url.appendingPathComponent(name, isDirectory: false),
                                                 root: root, bytes: node.st_size, allocated: allocated,
                                                 modified: date, supplemental: additional,
                                                 device: UInt64(UInt32(bitPattern: node.st_dev)),
                                                 inode: UInt64(node.st_ino)))
                    }
                }
            }
        }
    }
}
