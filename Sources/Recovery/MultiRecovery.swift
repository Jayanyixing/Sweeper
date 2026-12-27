import Foundation
import CryptoKit

/// Keep each workspace's journal and filesystem operations independent. The
/// identifier returned to the UI survives a restart and a different root order.
actor MultiRecovery {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
    private struct Location {
        let token: String
        let store: RecoveryStore
    }
    private let roots: [URL]
    private var locations = [String: Location]()
    private var unavailable = [String]()
    private var initialized = false
    init(roots: [URL]) { self.roots = roots }

    // Opening directories may wait for a system permission dialog. Run on the
    // actor executor, never in the SwiftUI state initializer.
    private func prepare() {
        guard !initialized else { return }
        initialized = true
        var registered = [String: Location]()
        var missing = Set<String>()
        for requested in roots {
            guard let root = WorkspaceScanner.canonicalRoot(requested) else {
                missing.insert(requested.path + "，工作区不可用或含符号链接")
                continue
            }
            guard registered[root.path] == nil else { continue }
            let token = SHA256.hash(data: Data(root.path.utf8)).map { String(format: "%02x", $0) }.joined()
            registered[root.path] = Location(token: token, store: RecoveryStore(root: root))
        }
        locations = registered
        unavailable = missing.sorted()
    }

    func listWithIssues() async -> (batches: [RecoveryBatch], issues: [String]) {
        prepare()
        var batches = [RecoveryBatch]()
        var issues = unavailable
        for (path, location) in locations.sorted(by: { $0.key < $1.key }) {
            do {
                for item in try await location.store.list() {
                    batches.append(RecoveryBatch(id: location.token + "/" + item.id,
                        date: item.date, count: item.count, bytes: item.bytes,
                        paths: item.paths, workspace: item.workspace))
                }
            } catch {
                issues.append(path + "，" + error.localizedDescription)
            }
        }
        return (batches.sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }, issues)
    }

    func list() async throws -> [RecoveryBatch] {
        let result = await listWithIssues()
        if result.batches.isEmpty && !result.issues.isEmpty {
            throw Failure(message: result.issues.joined(separator: "\n"))
        }
        return result.batches
    }

    func collect(_ choices: [CleanupChoice]) async throws -> RecoveryOutcome {
        prepare()
        var groups = [String: [CleanupChoice]]()
        var issues = [String]()
        var completed = 0
        let selected = Set(choices.map { [$0.file.device, $0.file.inode] })
        for choice in choices {
            let path = choice.file.workspace.path
            guard choice.file.workspace.isFileURL, locations[path] != nil,
                  choice.file.url.path.hasPrefix(path + "/") else {
                issues.append(choice.file.url.path + "，文件不属于当前工作区")
                continue
            }
            if let keeper = choice.keeper {
                guard keeper.workspace.isFileURL, keeper.workspace.path == path,
                      keeper.url.path.hasPrefix(path + "/") else {
                    issues.append(choice.file.url.path + "，必须在同一工作区保留一份副本")
                    continue
                }
                guard !selected.contains([keeper.device, keeper.inode]) else {
                    issues.append(choice.file.url.path + "，保留件也已选中")
                    continue
                }
            }
            groups[path, default: []].append(choice)
        }
        for (path, group) in groups.sorted(by: { $0.key < $1.key }) {
            if Task.isCancelled { issues.append("操作已取消"); break }
            guard let location = locations[path] else { continue }
            do {
                let result = try await location.store.collect(group)
                completed += result.completed
                issues += result.issues.map { path + "，" + $0 }
            } catch {
                issues.append(path + "，" + error.localizedDescription)
            }
        }
        return RecoveryOutcome(completed: completed, issues: issues)
    }

    private func route(_ id: String) throws -> (RecoveryStore, String) {
        prepare()
        let pieces = id.components(separatedBy: "/")
        guard pieces.count == 2, UUID(uuidString: pieces[1])?.uuidString == pieces[1],
              let location = locations.values.first(where: { $0.token == pieces[0] }) else {
            throw Failure(message: "无效批次或原工作区已移除")
        }
        return (location.store, pieces[1])
    }

    func restore(_ id: String) async throws -> RecoveryOutcome {
        let (store, batch) = try route(id)
        return try await store.restore(batch)
    }

    func trash(_ id: String) async throws -> RecoveryOutcome {
        let (store, batch) = try route(id)
        return try await store.trash(batch)
    }
}
