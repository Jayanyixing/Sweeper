import Foundation

/// The same filtered snapshot drives the list, Select All, and the final action.
struct ProjectResults {
    enum Item: Identifiable {
        case order(OrderRow)
        case readOnly(ReadOnlyProject)
        var id: String {
            switch self {
            case .order(let row): row.id
            case .readOnly(let group): group.id
            }
        }
        var modified: Date? {
            switch self {
            case .order(let row): row.projects.compactMap(\.lastModified).max()
            case .readOnly(let group): group.files.lazy.map(\.modified).max()
            }
        }
        var bytes: Int64 {
            switch self {
            case .order(let row): row.bytes
            case .readOnly(let group): group.bytes
            }
        }
    }
    let items: [Item]
    let clusters: [ProjectCluster]
    let counts: [ProjectPhase: Int]
    let count: Int
    let readOnlyCount: Int
    let allowed: Set<String>
    let closed: [OrderRow]
    let selected: [OrderRow]
    let pending: Int

    @MainActor init(_ model: Workspace) {
        let term = model.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        let sources = model.projectSources
        let filters = model.facets
        let asOf = model.inventory?.scanned ?? Date()
        let key = ProjectInfo.searchKey(term)
        let extra = sources.readOnly.filter { filters.matches(.readOnly($0),sources:sources,asOf:asOf) && $0.contains(term) }
        var visible: [Item] = model.projectFilter == nil ? extra.map(Item.readOnly) : []
        var totals = [ProjectPhase: Int]()
        var valid = Set<String>()
        var finished = [OrderRow]()
        var checked = [OrderRow]()
        var open = 0
        for row in model.orders {
            guard filters.matches(.order(row),sources:sources,asOf:asOf), row.contains(term, pathKey:key) || sources.associated[row.id]?.contains(where: {
                $0.id.localizedCaseInsensitiveContains(term)
            }) == true else { continue }
            let phase = model.phase(row)
            totals[phase, default: 0] += 1
            guard !model.readOnlyFilter, model.projectFilter == nil || model.projectFilter == phase else { continue }
            visible.append(.order(row))
            guard phase != .active, row.reason == nil else { continue }
            valid.insert(row.id)
            if phase == .closed { finished.append(row) }
            if model.markedProjects.contains(row.id) {
                checked.append(row)
                if phase == .pending { open += 1 }
            }
        }
        items = visible.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
        clusters = ProjectCluster.make(from: items)
        counts = totals
        readOnlyCount = extra.count
        count = totals.values.reduce(0,+) + extra.count
        allowed = valid
        closed = finished
        selected = checked
        pending = open
    }
}

extension Workspace {
    func toggleVisibleProjects() {
        guard !locked else { return }
        let valid = ProjectResults(self).allowed
        markedProjects = valid.isSubset(of: markedProjects) ? [] : valid
    }

    func reviewClosedProjects(_ visible: [OrderRow]) {
        guard !locked, page == .projects, markedProjects.isEmpty, !visible.isEmpty else { return }
        let current = ProjectResults(self).closed
        guard current.map(\.id) == visible.map(\.id) else {
            errorMessage = "筛选结果或结单状态已变化，请重新核对。"
            return
        }
        // Review the original manifests, not replacements at the same paths.
        reviewProjects(visible.flatMap(\.projects))
    }

    func reviewCheckedProjects(keep: Bool) {
        guard !locked else { return }
        let current = ProjectResults(self)
        guard current.pending == 0, !current.selected.isEmpty,
              Set(current.selected.map(\.id)) == markedProjects else { return }
        let items = current.selected.flatMap(\.projects)
        if keep { beginRetention(items) } else { reviewProjects(items) }
    }

    /// Bulk file selection is restricted to closed orders, including every
    /// source of a merged order. Individual review still rechecks the state.
    var closedSourceIDs: Set<String> {
        Set(orders.filter { phase($0) == .closed }.flatMap { $0.projects.map(\.id) })
    }
}

/// Only a presentation hierarchy. Never synthesize an order or pass the parent
/// path to the removal store. Keep manually linked orders at the top level.
struct ProjectCluster: Identifiable {
    let id: String
    let name: String
    let items: [ProjectResults.Item]
    let bytes: Int64
    let modified: Date?

    static func make(from items: [ProjectResults.Item]) -> [Self] {
        var buckets: [String:[ProjectResults.Item]] = [:]
        var labels: [String:String] = [:]
        for item in items {
            guard case .order(let row) = item, row.link == nil, row.projects.count == 1,
                  let root = row.projects.first?.manifest.workspace else { continue }
            // A declared order is stronger evidence than a parent folder.
            // Ambiguous memberships stay separate for manual review.
            let orders = row.projects[0].registeredOrders
            if !orders.isEmpty {
                if orders.count == 1, let order = orders.first {
                    let key = "registered/" + order
                    buckets[key,default:[]].append(item)
                    labels[key] = order
                }
                continue
            }
            let parent = root.deletingLastPathComponent()
            let date = parent.lastPathComponent
            let client = parent.deletingLastPathComponent().lastPathComponent.lowercased()
            let dated = date.utf8.count == 10 && date.filter(\.isNumber).count == 8 &&
                date.split(separator:"-").map(\.count) == [4,2,2]
            let isTask = dated && ["codex","claude code","antigravity","workbuddy"].contains(client)
            let scratch = root.path.contains("/.gemini/antigravity/scratch/") || root.path.contains("/.gemini/scratch/")
            guard isTask || scratch else { continue }
            let key = root.path
            buckets[key, default: []].append(item)
            labels[key] = root.lastPathComponent + (isTask ? " · " + date : "")
        }
        return buckets.keys.sorted().compactMap { key in
            guard let group = buckets[key], group.count >= 2, let label = labels[key] else { return nil }
            return Self(id: "workspace-group/" + key, name: label, items: group,
                        bytes: group.reduce(0) { $0 + $1.bytes }, modified: group.compactMap(\.modified).max())
        }
    }
}
