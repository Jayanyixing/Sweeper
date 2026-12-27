import Foundation
import Combine

enum HistoryKind: String, CaseIterable {
    case project = "整单", retain = "过程稿", file = "文件"
}

enum HistoryLocation: String, CaseIterable {
    case vault = "隔离区", trash = "系统废纸篓"
}

extension RecoveryBatch {
    var historyLocation: HistoryLocation { id.hasPrefix("recent:") ? .trash : .vault }
    var historyKind: HistoryKind {
        if historyLocation == .trash || id.hasPrefix("project:") { return .project }
        return id.hasPrefix("retain:") ? .retain : .file
    }
    var historyLabel: String { historyKind.rawValue + " · " + historyLocation.rawValue }
    var timestamp: String { date.formatted(date: .abbreviated, time: .standard) }
    func originalPath(_ relative: String) -> String {
        workspace.path + (workspace.path == "/" ? "" : "/") + relative
    }
}

struct HistoryRow: Identifiable, Equatable {
    let batch: RecoveryBatch
    let preview: String
    var id: String { batch.id }
}

struct HistoryFilter: Equatable {
    var query = ""
    var kind: HistoryKind?
    var location: HistoryLocation?

    func rows(in batches: [RecoveryBatch]) -> [HistoryRow] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let includesFolder = term.contains("/")
        return batches.compactMap { batch -> HistoryRow? in
            guard kind == nil || kind == batch.historyKind,
                  location == nil || location == batch.historyLocation else { return nil }
            let preview: String
            if term.isEmpty || batch.workspace.path.localizedStandardContains(term) ||
                Locations.label(batch.workspace).localizedStandardContains(term) {
                preview = batch.paths.first.map(batch.originalPath) ?? batch.workspace.path
            } else {
                // Include the boundary between the workspace and the relative path in a pasted search.
                let prefix = includesFolder ? batch.originalPath("") : ""
                guard let match = batch.paths.first(where: {
                    (includesFolder ? prefix + $0 : $0).localizedStandardContains(term)
                }) else { return nil }
                preview = batch.originalPath(match)
            }
            return HistoryRow(batch: batch, preview: preview)
        }.sorted {
            $0.batch.date == $1.batch.date ? $0.id < $1.id : $0.batch.date > $1.batch.date
        }
    }
}

@MainActor final class HistorySelection: ObservableObject {
    @Published var filter = HistoryFilter()
    @Published var expanded = Set<String>()
    // A partially restored batch may keep the same ID. Never transfer a checkmark to its new contents.
    @Published private(set) var checked = [String: RecoveryBatch]()

    func isChecked(_ batch: RecoveryBatch) -> Bool { checked[batch.id] == batch }

    func setChecked(_ value: Bool, for batch: RecoveryBatch) {
        checked[batch.id] = value ? batch : nil
    }

    func setAll(_ value: Bool, rows: [HistoryRow]) {
        guard value else { clearSelection(); return }
        checked = Dictionary(rows.map { ($0.id, $0.batch) }, uniquingKeysWith: { first, _ in first })
    }

    func clearSelection() { checked.removeAll() }

    func reconcile(rows: [HistoryRow], batches: [RecoveryBatch]) {
        let valid = Set(rows.lazy.filter { self.isChecked($0.batch) }.map(\.id))
        if checked.count != valid.count { checked = checked.filter { valid.contains($0.key) } }
        let existing = expanded.intersection(batches.lazy.filter { $0.paths.count > 1 }.map(\.id))
        if expanded != existing { expanded = existing }
    }

    func reset() {
        filter = HistoryFilter()
        clearSelection()
        expanded.removeAll()
    }
}

/// SwiftUI flattens nested ForEach views inside a List. A per-batch
/// integer index alone would alias the first path from every other batch.
struct HistoryLine: Identifiable {
    struct Identity: Hashable {
        let batchID: String
        let ordinal: Int
    }
    let id: Identity
    let text: String
    var isHeading: Bool { id.ordinal < 0 }
    static func paths(_ batch:RecoveryBatch) -> [Self] {
        batch.paths.enumerated().map { index, path in
            Self(id:Identity(batchID:batch.id,ordinal:index),text:batch.originalPath(path))
        }
    }
}

struct HistorySummary {
    let batches: [RecoveryBatch]
    var lines: [HistoryLine] {
        batches.flatMap { batch in
            let text = "\(batch.historyLabel) · \(batch.timestamp) · \(batch.count.formatted()) 个文件 · \(sizeText(batch.bytes))"
            return [HistoryLine(id:.init(batchID:batch.id,ordinal:-1),text:text)] + HistoryLine.paths(batch)
        }
    }
    var count: Int { batches.reduce(0) { $0 + $1.count } }
    var bytes: Int64 { batches.reduce(0) { $0 + $1.bytes } }
    var canTrash: Bool { !batches.isEmpty && batches.allSatisfy { $0.historyLocation == .vault } }
    var text: String { "\(batches.count.formatted()) 批，\(count.formatted()) 个文件，共 \(sizeText(bytes))" }
}

struct RemovalOrder: Identifiable {
    let id: String
    let name: String
    let sources: [ProjectManifest]

    // Use the live order only for grouping. The confirmation must show the exact, frozen manifests.
    static func group(_ items: [ProjectManifest], by orders: [OrderRow]) -> [Self] {
        var remaining = Dictionary(grouping: items, by: \.projectKey)
        var result = [Self]()
        for row in orders {
            let sources = row.projects.flatMap { remaining.removeValue(forKey: $0.id) ?? [] }
            if !sources.isEmpty { result.append(Self(id: row.id, name: row.name, sources: sources)) }
        }
        for item in items {
            if let sources = remaining.removeValue(forKey: item.projectKey) {
                result.append(Self(id: item.projectKey, name: item.title, sources: sources))
            }
        }
        return result
    }
}
