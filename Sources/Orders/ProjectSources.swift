import Foundation

/// A display-only projection. Neither a source nor a read-only group is a cleanup target.
struct ProjectSources {
    let associated: [String: [ArtworkFile]]
    let readOnly: [ReadOnlyProject]

    init(orders: [OrderRow], report: ArtworkIndex?) {
        guard let report, !report.files.isEmpty else {
            associated = [:]
            readOnly = []
            return
        }

        var directories = [String: String]()
        var paths = [String: String]()
        var incomplete = [String: (id: String, files: [SweepFile])]()
        for order in orders {
            let id = order.id
            for project in order.projects {
                if project.manifest.entries.isEmpty {
                    incomplete[project.id] = (id, project.files)
                }
                for entry in project.manifest.entries {
                    if entry.isDirectory { directories[entry.url.path] = id }
                    else { paths[entry.url.path] = id }
                }
            }
        }

        func owner(_ file: ArtworkFile) -> String? {
            guard !file.supplemental else { return nil }
            if let id = paths[file.id] { return id }
            var parent = file.id[...]
            while let slash = parent.lastIndex(of: "/") {
                parent = parent[..<slash]
                if let id = directories[String(parent)] { return id }
            }
            return nil
        }

        var linked = [String: [ArtworkFile]]()
        var groups = [URL: [ArtworkFile]]()
        // The scan already deduplicated physical files and sorted them by allocation.
        for file in report.files {
            if let id = owner(file) {
                linked[id, default: []].append(file)
                continue
            }
            let parts = Array(file.url.pathComponents.dropFirst(file.root.pathComponents.count))
            let scope = WorkspaceScanner.projectScope(parts, rootName: file.root.lastPathComponent)
            // If snapshotting failed, only an exact scanned path is evidence of ownership.
            // Consult each affected project at most once, never the full sweep inventory.
            if !file.supplemental, let project = incomplete.removeValue(forKey: file.root.path + "\u{0}" + scope.title) {
                for item in project.files {
                    switch item.url.pathExtension.lowercased() {
                    case "psd", "psb": paths[item.id] = project.id
                    default: continue
                    }
                }
                if let id = paths[file.id] {
                    linked[id, default: []].append(file)
                    continue
                }
            }
            let depth = scope.directory ? scope.depth : nil
            let root = depth.map {
                file.root.appendingPathComponent(parts.prefix($0).joined(separator: "/"), isDirectory: true)
            } ?? file.url.deletingLastPathComponent()
            groups[root, default: []].append(file)
        }
        associated = linked
        readOnly = groups.map { ReadOnlyProject(root: $0.key, files: $0.value) }.sorted {
            $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes
        }
    }
}

struct ReadOnlyProject: Identifiable {
    let id: String
    let name: String
    let root: URL
    let files: [ArtworkFile]
    let bytes: Int64

    init(root: URL, files: [ArtworkFile]) {
        id = "readOnly/" + root.path
        name = root.lastPathComponent
        self.root = root
        self.files = files
        bytes = files.reduce(0) { $0 + $1.allocated }
    }

    func contains(_ search: String) -> Bool {
        search.isEmpty || name.localizedCaseInsensitiveContains(search) ||
            files.contains { $0.id.localizedCaseInsensitiveContains(search) }
    }
}
