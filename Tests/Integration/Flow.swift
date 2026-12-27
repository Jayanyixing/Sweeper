import Foundation
import AppKit

@main
struct FlowTest {
    @MainActor static func main() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("SweeperTest" + UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: base) }
        let directory = WorkspaceScanner.canonicalRoot(base)!
        func put(_ name: String, _ bytes: [UInt8]) throws {
            let url = directory.appendingPathComponent(name)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(bytes).write(to: url)
        }
        try put("output/湖畔/客户原件/原图.png", [1,2,3])
        try put("tmp/湖畔/测试.png", [1,2,3])
        try put("tmp/湖畔/测试二.png", [1,2,3])
        try put("tmp/湖畔/测试二.psd", [44,55])
        try put("tmp/湖畔/测试三.psd", [44,55])
        try put("tmp/湖畔/.DS_Store", [98,99])
        let domain = "SweeperTest." + UUID().uuidString
        let prefs = UserDefaults(suiteName: domain)!
        defer { prefs.removePersistentDomain(forName: domain) }
        let model = Workspace(preferences: prefs, suggest: false)
        model.minimumMB = 0
        model.switchRoot(base)
        precondition(model.root == directory, "invalid selected root")
        precondition(!Workspace.allowed(FileManager.default.homeDirectoryForCurrentUser))
        precondition(!Workspace.allowed(URL(fileURLWithPath: "/")))
        precondition(!Workspace.allowed(directory.appendingPathComponent(".扫地机器人回收站")))
        precondition(!Workspace.allowed(directory.appendingPathComponent("Test.app")))
        model.scan()
        model.cancel()
        precondition(!model.scanning && model.inventory == nil)
        model.scan()
        func waitFor(_ check: () -> Bool) async throws {
            for _ in 0..<800 {
                if check() { return }
                try await Task.sleep(nanoseconds: 15_000_000)
            }
            fatalError("flow timeout")
        }
        try await waitFor { !model.scanning }
        if let message = model.errorMessage { fatalError(message) }
        guard let inv = model.inventory else { fatalError("missing inventory") }
        precondition(inv.count == 6 && inv.groups.count == 2 && inv.protectedGroups == 1)
        precondition(inv.projects.count == 1 && inv.projects[0].reviewable == 8 && inv.available == 8)
        precondition(inv.duplicateBytes == 6 && inv.cacheBytes == 2 && inv.total == 15)
        precondition(!fm.fileExists(atPath: directory.appendingPathComponent(".扫地机器人回收站").path))
        precondition(model.page == .projects && model.phase(inv.projects[0]) == .pending)
        model.reviewProjects(inv.projects)
        precondition(model.confirmation == nil && model.errorMessage != nil)
        model.errorMessage = nil
        model.selected = Set(inv.byPath.keys)
        model.review()
        precondition(model.confirmation == nil && model.errorMessage != nil)
        model.errorMessage = nil
        model.setPhase(.active, for: inv.projects[0])
        precondition(model.selected.isEmpty && model.phase(inv.projects[0]) == .active)
        model.reviewProjects(inv.projects)
        precondition(model.confirmation == nil)
        model.errorMessage = nil
        model.setPhase(.closed, for: inv.projects[0])
        precondition(model.phase(inv.projects[0]) == .closed)
        model.reviewProjects(inv.projects)
        guard case .removeProjects(let sample) = model.confirmation?.operation else { fatalError("缺少整单确认") }
        precondition(sample.count == 1 && sample[0].count == 6 && sample[0].entries.count == 2)
        let cancelledOrder = model.confirmation!
        model.confirmation = nil
        model.perform(cancelledOrder)
        precondition(!model.working && fm.fileExists(atPath: directory.appendingPathComponent("tmp/湖畔").path))
        model.selected = Set(inv.byPath.keys)
        model.review()
        guard let first = model.confirmation else { fatalError("no confirmation") }
        model.confirmation = nil
        model.perform(first)
        precondition(!model.working)
        precondition(!fm.fileExists(atPath: directory.appendingPathComponent(".扫地机器人回收站").path))
        model.review()
        model.perform(model.confirmation!)
        try await waitFor { !model.working && !model.batches.isEmpty }
        precondition(model.batches.count == 1 && model.batches[0].count == 3)
        precondition(model.errorMessage == nil)
        precondition(fm.fileExists(atPath: directory.appendingPathComponent("output/湖畔/客户原件/原图.png").path))
        let reopened = Workspace(preferences: prefs, suggest: false)
        reopened.refreshHistory()
        try await waitFor { !reopened.batches.isEmpty }
        reopened.confirmation = Confirmation(operation: .restore(reopened.batches[0]))
        reopened.perform(reopened.confirmation!)
        try await waitFor { !reopened.working && reopened.batches.isEmpty }
        reopened.scan()
        try await waitFor { !reopened.scanning }
        precondition(reopened.inventory?.available == 8 && reopened.errorMessage == nil)
        let secondBase = fm.temporaryDirectory.appendingPathComponent("SweeperPeer" + UUID().uuidString)
        try fm.createDirectory(at: secondBase, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: secondBase) }
        let other = WorkspaceScanner.canonicalRoot(secondBase)!
        let twin = other.appendingPathComponent("output/湖畔")
        try fm.createDirectory(at: twin, withIntermediateDirectories: true)
        try Data([1,2,3]).write(to: twin.appendingPathComponent("相同.png"))
        try Data([1,2,3]).write(to: twin.appendingPathComponent("副本.png"))
        reopened.add([other,other])
        precondition(reopened.roots.count == 2 && reopened.inventory == nil)
        reopened.add([twin])
        precondition(reopened.roots.count == 2 && reopened.errorMessage != nil)
        reopened.errorMessage = nil
        reopened.scan()
        try await waitFor { !reopened.scanning }
        guard let multi = reopened.inventory else { fatalError("No combined inventory") }
        precondition(multi.projects.count == 2 && multi.crossGroups == 1)
        precondition(multi.storage[directory] == 15 && multi.storage[other] == 6)
        precondition(multi.projects[0].title == multi.projects[1].title)
        precondition(multi.available == 11)
        for project in multi.projects { reopened.setPhase(.closed, for: project) }
        reopened.selected = Set(multi.byPath.keys)
        reopened.review()
        guard case .review(let choices) = reopened.confirmation?.operation else { fatalError("Missing review") }
        precondition(choices.count == 4 && choices.allSatisfy { $0.keeper == nil || $0.keeper?.workspace == $0.file.workspace })
        reopened.perform(reopened.confirmation!)
        try await waitFor { !reopened.working && reopened.batches.count == 2 }
        let third = Workspace(preferences: prefs, suggest: false)
        precondition(third.roots.count == 2)
        third.toggle(other, false)
        try await waitFor { third.batches.count == 1 }
        third.toggle(other, true)
        try await waitFor { third.batches.count == 2 }
        for batch in third.batches {
            let n = third.batches.count
            third.confirmation = Confirmation(operation: .restore(batch))
            third.perform(third.confirmation!)
            try await waitFor { !third.working && third.batches.count == n - 1 }
        }
        precondition(third.errorMessage == nil && third.historyIssues.isEmpty)
        third.scan()
        try await waitFor { !third.scanning }
        let sameName = third.inventory!.projects
        guard let main = sameName.first(where: { $0.manifest.workspace == directory }),
              let peer = sameName.first(where: { $0.manifest.workspace == other }) else { fatalError("分组错误") }
        third.setPhase(.closed, for: main)
        third.setPhase(.active, for: peer)
        third.markedProjects.insert(main.id)
        third.setPhase(.active, for: main)
        precondition(third.markedProjects.isEmpty)
        third.setPhase(.closed, for: main)
        third.reviewProjects([main, peer])
        precondition(third.confirmation == nil && third.errorMessage != nil)
        third.errorMessage = nil
        let saved = Workspace(preferences: prefs, suggest: false)
        saved.scan()
        try await waitFor { !saved.scanning }
        for p in saved.inventory!.projects {
            precondition(saved.phase(p) == (p.id == main.id ? .closed : .active))
        }
        try put("tmp/湖畔/返单新增.dwg", [6,7,8])
        saved.scan()
        try await waitFor { !saved.scanning }
        let afterChange = saved.inventory!.projects.first { $0.id == main.id }!
        precondition(saved.phase(afterChange) == .pending)
        saved.setPhase(.closed, for: afterChange)
        saved.reviewProjects([afterChange])
        guard let orderRequest = saved.confirmation else { fatalError("无法创建整单操作") }
        saved.perform(orderRequest)
        try await waitFor { !saved.working && saved.batches.count == 1 }
        let orderBatch = saved.batches[0]
        precondition(orderBatch.id.hasPrefix("project:") && orderBatch.count == 7)
        precondition(!fm.fileExists(atPath: directory.appendingPathComponent("output/湖畔").path))
        precondition(!fm.fileExists(atPath: directory.appendingPathComponent("tmp/湖畔").path))
        precondition(fm.fileExists(atPath: twin.appendingPathComponent("相同.png").path))
        saved.confirmation = Confirmation(operation: .restore(orderBatch))
        saved.perform(saved.confirmation!)
        try await waitFor { !saved.working && saved.batches.isEmpty }
        precondition(fm.fileExists(atPath: directory.appendingPathComponent("output/湖畔/客户原件/原图.png").path))
        precondition(fm.fileExists(atPath: directory.appendingPathComponent("tmp/湖畔/返单新增.dwg").path))
        saved.scan()
        try await waitFor { !saved.scanning }
        precondition(saved.inventory?.projects.count == 2)
        for p in saved.inventory!.projects {
            precondition(saved.phase(p) == (p.id == main.id ? .pending : .active))
        }
        print("PASS project approval, active lock, cancel, saved decisions, stale reset, whole project removal + restore")
        print("PASS combined roots, separate same-name projects, per-root keeper, isolation, restore, persistence")
        print("PASS select, cancel, compare, exclusions, confirmation, isolate, relaunch, restore, rescan")
    }
}
