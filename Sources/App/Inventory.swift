import Foundation

struct ProjectInfo: Identifiable, Sendable {
    let id: String
    var title: String { files.first?.project ?? "" }
    var origin: String { files.first.map { Locations.label($0.workspace) } ?? "" }
    let files: [SweepFile]
    let bytes: Int64
    let reviewable: Int64
    let manifest: ProjectManifest
    let lastModified: Date?
    let registeredOrders: Set<String>
    private let searchData: Data
    let extensions: Set<String>

    // Constructed on the inventory worker. The NUL boundary cannot occur in a
    // filesystem path and prevents a query matching the end and start of two paths.
    static func searchKey(_ input: String) -> Data {
        Data(input.folding(options:.caseInsensitive,locale:.current).precomposedStringWithCanonicalMapping.utf8)
    }
    func containsPath(_ key: Data) -> Bool {
        !key.isEmpty && !key.contains(0) && searchData.range(of:key) != nil
    }


    init(id: String, files: [SweepFile], bytes: Int64, reviewable: Int64, manifest: ProjectManifest) {
        self.id = id
        self.files = files
        self.bytes = bytes
        self.reviewable = reviewable
        self.manifest = manifest
        var paths = String()
        var formats = Set<String>()
        for file in files {
            paths += file.id
            paths.append("\0")
            formats.insert(file.url.pathExtension.lowercased())
        }
        searchData = Self.searchKey(paths)
        extensions = formats
        lastModified = files.lazy.map(\.modified).max()
        registeredOrders = Set(files.lazy.compactMap(\.registryOrder).filter { !$0.isEmpty })
    }
}

struct Inventory: Sendable {
    let projects: [ProjectInfo]
    let groups: [DuplicateSet]
    let caches: [SweepFile]
    let total: Int64
    let count: Int
    let skipped: Int
    let diagnostics: ScanDiagnostics
    let minimum: Int64
    let duplicateBytes: Int64
    let cacheBytes: Int64
    let byPath: [String: SweepFile]
    let protectedGroups: Int
    let retain: [String: SweepFile]
    let storage: [URL: Int64]
    let crossGroups: Int
    let scanned: Date
    private(set) var proposals: [MatchProposal] = []
    var available: Int64 { duplicateBytes + cacheBytes }

    init(_ result: SweepResult, minimum: Int64, reusing: [String:ProjectInfo] = [:], scanned: Date = Date()) {
        self.scanned = scanned
        self.minimum = minimum
        count = result.files.count
        skipped = result.skipped
        diagnostics = result.diagnostics
        var projectBytes: [String: Int64] = [:]
        var grouped: [String: [SweepFile]] = [:]
        var eligible: [String: SweepFile] = [:]
        var duplicates = Set<String>()
        var redundant: Int64 = 0
        var locked = 0
        var retained: [String: SweepFile] = [:]
        var cross = 0
        for group in result.duplicates {
            let local = Dictionary(grouping: group.files, by: \.workspace)
            if local.count > 1 { cross += 1 }
            let keepers = local.compactMapValues { $0.first(where: { $0.protected }) ?? $0.first }
            var allLocked = true
            for file in group.files {
                duplicates.insert(file.id)
                guard let keep = keepers[file.workspace] else { continue }
                retained[file.id] = keep
                if file.id != keep.id && !file.protected {
                    eligible[file.id] = file
                    projectBytes[file.projectKey, default: 0] += file.bytes
                    redundant += file.bytes
                    allLocked = false
                }
            }
            if allLocked { locked += 1 }
        }
        var temporary: [SweepFile] = []
        var size: Int64 = 0
        var totals: [URL:Int64] = [:]
        for file in result.files {
            totals[file.workspace, default: 0] += file.bytes
            grouped[file.projectKey, default: []].append(file)
            size += file.bytes
            // A duplicate (even the last remaining copy) never appears a second time as cache.
            if file.isCache && !file.protected && !duplicates.contains(file.id) {
                eligible[file.id] = file
                temporary.append(file)
                projectBytes[file.projectKey, default: 0] += file.bytes
            }
        }
        groups = result.duplicates.sorted {
            ($0.files.first?.bytes ?? 0) * Int64($0.files.count - 1) >
            ($1.files.first?.bytes ?? 0) * Int64($1.files.count - 1)
        }
        protectedGroups = locked
        storage = totals
        retain = retained
        crossGroups = cross
        duplicateBytes = redundant
        byPath = eligible
        total = size
        caches = temporary.sorted { $0.bytes > $1.bytes }
        cacheBytes = temporary.reduce(0) { $0 + $1.bytes }
        projects = grouped.map { name, files in
            if let unchanged = reusing[name], unchanged.reviewable == (projectBytes[name] ?? 0) { return unchanged }
            return ProjectInfo(id: name, files: files.sorted { $0.bytes > $1.bytes },
                        bytes: files.reduce(0) { $0 + $1.bytes }, reviewable: projectBytes[name] ?? 0,
                        manifest: reusing[name]?.manifest ?? ProjectManifest.make(files: files))
        }.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
        proposals = OrderMatcher.proposals(for: self)
    }
}

struct DiskInfo {
    var total: Int64 = 0
    var free: Int64 = 0
    init(_ url: URL) {
        if let a = try? FileManager.default.attributesOfFileSystem(forPath: url.path) {
            total = (a[.systemSize] as? NSNumber)?.int64Value ?? 0
            free = (a[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        }
    }
}

func sizeText(_ n: Int64) -> String {
    if n < 1000 { return "\(n) B" }
    let units: [(Double, String)] = [(1e12,"TB"), (1e9,"GB"), (1e6,"MB"), (1e3,"KB")]
    for (base, unit) in units where Double(n) >= base {
        let value = Double(n) / base
        return value.formatted(.number.precision(.fractionLength(0...(value >= 100 ? 1 : 2)))) + " " + unit
    }
    return "0 B"
}
func relativePath(_ url: URL, root: URL?) -> String {
    if let root, url.path.hasPrefix(root.path + "/") { return String(url.path.dropFirst(root.path.count + 1)) }
    return url.path
}

extension Inventory {
    /// Use the scan's verified duplicate sets. Dropping a removed member never
    /// promotes a new path to a verified duplicate or changes unrelated manifests.
    func checkingMovedItems(_ requested: [SweepFile]) -> Inventory? {
        var gone = Set<String>()
        var changed = Set<String>()
        for file in requested {
            var metadata = stat()
            if lstat(file.id, &metadata) != 0 && (errno == ENOENT || errno == ENOTDIR) {
                gone.insert(file.id)
                changed.insert(file.projectKey)
            }
        }
        guard !gone.isEmpty else { return nil }
        let preserved = Dictionary(uniqueKeysWithValues: projects.compactMap { project in
            changed.contains(project.id) ? nil : (project.id,project)
        })
        let live = projects.flatMap(\.files).filter { !gone.contains($0.id) }
        let sets = groups.compactMap { group -> DuplicateSet? in
            let files = group.files.filter { !gone.contains($0.id) }
            return files.count > 1 ? DuplicateSet(digest:group.digest,files:files) : nil
        }
        return Inventory(SweepResult(files:live, duplicates:sets, skipped:skipped, diagnostics:diagnostics), minimum:minimum,
                         reusing:preserved, scanned:scanned)
    }
}


/// Read-only startup hint for the same root set. No project paths, mutable
/// manifests or actionable decisions are recovered from this summary.
struct ScanOverview: Codable {
    let scope: String
    let date: Date
    let projects: Int
    let files: Int
    let bytes: Int64
    let issues: Int
    init(roots:[URL],orders:[OrderRow], inventory:Inventory) {
        scope = Self.identity(roots)
        date = inventory.scanned
        projects = orders.count
        files = inventory.count
        bytes = orders.reduce(0) { $0 + $1.bytes }
        issues = inventory.diagnostics.issueCount
    }
    func matches(_ roots:[URL]) -> Bool { !roots.isEmpty && scope == Self.identity(roots) }
    private static func identity(_ roots:[URL]) -> String {
        projectDigest(Data(roots.map(\.path).sorted().joined(separator:"\0").utf8))
    }
}
