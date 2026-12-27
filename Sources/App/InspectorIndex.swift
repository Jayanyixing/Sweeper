import Darwin
import Foundation

enum InspectorCategory: String, CaseIterable, Sendable {
    case all = "全部文件", photoshop = "PSD / PSB", design = "设计源文件"
    case pdf = "PDF", large = "大文件", review = "副本与缓存"

    static let largeBytes: Int64 = 100_000_000
    private static let designTypes: Set<String> = [
        "dwg", "dxf", "dwf", "dwfx", "dwt", "dgn", "rvt", "rfa", "skp", "3dm", "blend", "ifc",
        "fbx", "obj", "stl", "glb", "gltf", "max", "pln", "psd", "psb", "ai", "indd",
        "c4d", "3ds", "stp", "step", "gh", "afdesign", "afphoto", "sketch", "fig"
    ]

    func includes(_ item: InspectorFile) -> Bool {
        switch self {
        case .all: true
        case .photoshop: item.ext == "psd" || item.ext == "psb"
        case .design: Self.designTypes.contains(item.ext)
        case .pdf: item.ext == "pdf"
        case .large: item.displayBytes >= Self.largeBytes
        case .review: item.reviewable
        }
    }
}

enum InspectorSort: String, CaseIterable, Sendable {
    case size = "大小", name = "名称", recent = "最近修改"

    func precedes(_ a: InspectorFile, _ b: InspectorFile) -> Bool {
        switch self {
        case .size:
            if a.displayBytes != b.displayBytes { return a.displayBytes > b.displayBytes }
        case .name:
            let comparison = a.name.localizedStandardCompare(b.name)
            if comparison != .orderedSame { return comparison == .orderedAscending }
        case .recent:
            if a.modified != b.modified { return a.modified > b.modified }
        }
        return a.id < b.id
    }
}

struct InspectorRequest: Equatable, Sendable {
    let project: String
    let revision: UUID
    let category: InspectorCategory
    let sort: InspectorSort
    let term: String

    var scrollKey: String {
        ["inspector", project, category.rawValue, sort.rawValue, term].joined(separator: "\u{0}")
    }
}

struct InspectorFile: Identifiable, Sendable {
    let id: String
    let url: URL
    let root: URL
    let name: String
    let ext: String
    let displayBytes: Int64
    let modified: Date
    let badge: String?
    let reviewable: Bool
    private let supplemental: Bool
    private let bytes: Int64
    private let device: UInt64?
    private let inode: UInt64?
    private let parent: UInt64?

    init(_ file: SweepFile, eligible: [String: SweepFile], retained: [String: SweepFile] = [:]) {
        id = file.id
        url = file.url
        name = file.url.lastPathComponent
        ext = file.url.pathExtension.lowercased()
        root = file.workspace
        bytes = file.bytes
        displayBytes = file.bytes
        modified = file.modified
        device = file.device
        inode = file.inode
        parent = file.parentInode
        supplemental = false
        reviewable = !file.protected && eligible[file.id] == file && retained[file.id]?.id != file.id
        switch file.registryRole {
        case "original": badge = "原件·保护"
        case "dependency": badge = "依赖·保护"
        case "final": badge = "终稿·保护"
        default:
            if file.protected { badge = "保护" }
            else if retained[file.id]?.id == file.id { badge = "保留" }
            else if reviewable { badge = file.isCache && retained[file.id] == nil ? "缓存" : "副本" }
            else { badge = nil }
        }
    }

    init(_ source: ArtworkFile, readOnly: Bool) {
        id = source.id
        url = source.url
        name = source.url.lastPathComponent
        ext = source.url.pathExtension.lowercased()
        root = source.root
        bytes = source.bytes
        displayBytes = readOnly ? source.allocated : source.bytes
        modified = source.modified
        device = source.device
        inode = source.inode
        parent = nil
        supplemental = source.supplemental
        reviewable = false
        badge = readOnly ? "只读" : "保护"
    }

    // The artwork walker expands the two system aliases before recording a root.
    func authorized(roots: [URL], extra: [URL]) -> Bool {
        guard url.isFileURL, root.isFileURL, url.host?.isEmpty != false, root.host?.isEmpty != false,
              root.path != "/", id.hasPrefix(root.path + "/"), !id.utf8.contains(0),
              !id.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) else { return false }
        return (supplemental ? extra : roots).contains { folder in
            guard folder.isFileURL else { return false }
            let path = folder.path
            return path == root.path ||
                ((path.hasPrefix("/var/") || path.hasPrefix("/tmp/")) && "/private" + path == root.path)
        }
    }

    /// Called only for an explicit preview. Do not inspect content or resolve links,
    /// and keep the no-materialization policy scoped to this synchronous worker.
    func previewURL(roots: [URL], extra: [URL]) -> URL? {
        guard !Task.isCancelled, authorized(roots: roots, extra: extra),
              let device, let inode, ext != "icloud" else { return nil }
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let scope = IOPOL_SCOPE_THREAD
        let previous = getiopolicy_np(type, scope)
        guard previous >= 0, setiopolicy_np(type, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else { return nil }
        defer { _ = setiopolicy_np(type, scope, previous) }

        func matchesScan() -> Bool {
            var node = stat(), folder = stat()
            guard fstatat(AT_FDCWD, id, &node, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                  node.st_mode & S_IFMT == S_IFREG, node.st_flags & UInt32(SF_DATALESS) == 0,
                  UInt64(UInt32(bitPattern: node.st_dev)) == device, UInt64(node.st_ino) == inode,
                  node.st_size == bytes,
                  Date(timeIntervalSince1970: Double(node.st_mtimespec.tv_sec) +
                       Double(node.st_mtimespec.tv_nsec) / 1e9) == modified else { return false }
            if let parent {
                guard fstatat(AT_FDCWD, url.deletingLastPathComponent().path, &folder, AT_SYMLINK_NOFOLLOW_ANY) == 0,
                      folder.st_dev == node.st_dev, UInt64(folder.st_ino) == parent else { return false }
            }
            return true
        }

        let fresh = URL(fileURLWithPath: id, isDirectory: false)
        guard matchesScan(), let values = try? fresh.resourceValues(forKeys: [
            .isReadableKey, .isAliasFileKey, .isPackageKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey
        ]), values.isReadable == true, values.isAliasFile == false, values.isPackage == false else { return nil }
        if values.isUbiquitousItem == true {
            let status = values.ubiquitousItemDownloadingStatus
            guard status == .current || status == .downloaded else { return nil }
        }
        return !Task.isCancelled && matchesScan() ? fresh : nil
    }
}

struct InspectorResult: Sendable {
    let request: InspectorRequest
    let rows: [InspectorFile]
    let bytes: Int64
    let reviewIDs: Set<String>
    let counts: [InspectorCategory: Int]
    let artworkBytes: Int64
}

/// Owned by one inspector. Nested project arrays, artwork and eligibility are
/// copy-on-write snapshots. No UI object or mutable workspace enters this actor.
actor InspectorIndex {
    private var project: String?
    private var revision: UUID?
    private var documents = [InspectorFile]()
    private var counts = [InspectorCategory: Int]()
    private var artworkBytes: Int64 = 0
    private var order: InspectorSort?
    private var positions = [Int]()

    func result(for request: InspectorRequest, projects: [[SweepFile]], artwork: [ArtworkFile],
                readOnly: Bool, eligible: [String: SweepFile],
                retained: [String: SweepFile] = [:]) throws -> InspectorResult {
        try Task.checkCancellation()
        if project != request.project || revision != request.revision {
            var files = [InspectorFile]()
            var seen = Set<String>()
            var totals = [InspectorCategory: Int]()
            var allocation: Int64 = 0
            func append(_ entry: InspectorFile) {
                files.append(entry)
                for kind in InspectorCategory.allCases where kind.includes(entry) {
                    totals[kind, default: 0] += 1
                }
            }
            if !readOnly {
                for batch in projects {
                    for file in batch {
                        try Task.checkCancellation()
                        if seen.insert(file.id).inserted {
                            append(InspectorFile(file, eligible: eligible, retained: retained))
                        }
                    }
                }
            }
            for source in artwork {
                try Task.checkCancellation()
                allocation += source.allocated
                if seen.insert(source.id).inserted { append(InspectorFile(source, readOnly: readOnly)) }
            }
            try Task.checkCancellation()
            documents = files
            counts = totals
            artworkBytes = allocation
            project = request.project
            revision = request.revision
            order = nil
        }
        if order != request.sort {
            // Only the index vector is sorted, never a copy of every file record.
            let sorted = try documents.indices.sorted { a, b in
                try Task.checkCancellation()
                return request.sort.precedes(documents[a], documents[b])
            }
            positions = sorted
            order = request.sort
        }
        var shown = [InspectorFile]()
        var total: Int64 = 0
        var choices = Set<String>()
        for i in positions {
            try Task.checkCancellation()
            let file = documents[i]
            guard request.category.includes(file),
                  request.term.isEmpty || file.id.localizedCaseInsensitiveContains(request.term) else { continue }
            shown.append(file)
            total += file.displayBytes
            if request.category == .review && file.reviewable { choices.insert(file.id) }
        }
        return InspectorResult(request: request, rows: shown, bytes: total, reviewIDs: choices,
                               counts: counts, artworkBytes: artworkBytes)
    }
}
