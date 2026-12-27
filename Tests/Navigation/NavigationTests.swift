#if NAVIGATION_TESTS
import Foundation
import Combine
import Darwin

/// Exercise the same Workspace commands as the views, without starting the app,
/// loading the user's saved locations, or invoking the system Trash.
@main @MainActor
struct NavigationTests {
    private enum Scenario: String, CaseIterable {
        case detailSearch = "项目详情往返及独立搜索"
        case pending = "未结单核对"
        case duplicate = "重复文件隔离"
        case cache = "缓存隔离"
        case project = "整单隔离"
        case retention = "仅留终稿"
        case failed = "文件变更拒绝"
        case partial = "部分成功保留未处理勾选"
        case navigated = "清理过程中手动换页"
        case restore = "恢复隔离文件"
    }

    private struct FixtureError: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    private static func wait(_ model: Workspace, _ ready: () -> Bool) async throws {
        for _ in 0..<750 {
            if !model.busy && ready() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw FixtureError("等待操作超时，" + (model.errorMessage ?? "未收到错误信息"))
    }

    private static func run(_ scenario: Scenario) async throws -> [String] {
        let manager = FileManager.default
        guard let temp = WorkspaceScanner.canonicalRoot(manager.temporaryDirectory) else {
            throw FixtureError("无法确定临时目录")
        }
        let root = temp.appendingPathComponent("Navigation" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        func fixture(_ relative: String, _ contents: String) throws -> URL {
            let path = root.appendingPathComponent(relative, isDirectory: false)
            try manager.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: path)
            return path
        }
        let source = try fixture("output/湖畔甲/客户原件/底图.png", "same image")
        let duplicate = try fixture("tmp/湖畔甲/副本.png", "same image")
        let drawing = try fixture("output/湖畔甲/交付/定稿.dwg", "approved drawing")
        let cache = try fixture("tmp/湖畔甲/.DS_Store", "cache A")
        let otherCache = try fixture("tmp/湖畔乙/.DS_Store", "cache B different")
        let otherFile = try fixture("output/湖畔乙/图纸.pdf", "other drawing")
        let domain = "Navigation." + UUID().uuidString
        guard let prefs = UserDefaults(suiteName: domain) else { throw FixtureError("无法创建测试偏好") }
        defer { prefs.removePersistentDomain(forName: domain) }
        let model = Workspace(preferences: prefs, suggest: false)
        model.minimumMB = 0
        model.switchRoot(root)
        guard model.roots == [root] else { throw FixtureError("测试范围有误") }
        model.scan()
        try await wait(model) { model.inventory != nil || model.errorMessage != nil }
        guard let before = model.inventory, before.count == 6, before.groups.count == 1,
              before.byPath[duplicate.path] != nil, before.byPath[cache.path] != nil,
              before.byPath[otherCache.path] != nil,
              let first = model.orders.first(where: { $0.name == "湖畔甲" }),
              let peer = model.orders.first(where: { $0.name == "湖畔乙" }) else {
            throw FixtureError("初次扫描不符合样本，" + (model.errorMessage ?? "项目或文件计数异常"))
        }
        model.setPhase(.closed, for: peer)
        if scenario != .pending { model.setPhase(.closed, for: first) }

        func submit() throws {
            guard let request = model.confirmation else {
                throw FixtureError("没有确认请求，" + (model.errorMessage ?? ""))
            }
            // The default mode isolates whole projects inside this test root.
            model.perform(request, sendProjectsToTrash: false)
        }
        if scenario == .restore {
            model.selected = [cache.path]
            model.review()
            try submit()
            try await wait(model) { !model.batches.isEmpty || model.errorMessage != nil }
            guard model.batches.count == 1, !manager.fileExists(atPath: cache.path) else {
                throw FixtureError("未能创建恢复样本")
            }
        }

        let page: Page
        switch scenario {
        case .cache, .failed, .partial: page = .cache
        case .navigated: page = .growth
        case .project, .retention, .detailSearch: page = .projects
        case .restore: page = .recovery
        case .duplicate, .pending: page = .duplicates
        }
        model.page = scenario == .navigated ? .cache : page
        model.keyword = "湖畔"
        model.projectFilter = .closed
        model.includeProtected = true
        model.markedProjects = [peer.id]
        if scenario == .project { model.markedProjects.insert(first.id) }
        if scenario == .retention || scenario == .project { model.project = first.id }
        var jumps: [String] = []
        let observer = model.$page.dropFirst().sink { next in
            if next != page { jumps.append(next.rawValue) }
        }
        defer { observer.cancel() }

        var removed = Set<String>()
        var failures = [String]()
        var held: Int32 = -1
        defer { if held >= 0 { close(held) } }
        func check(_ passed: Bool, _ text: String) {
            if !passed { failures.append(text) }
        }
        switch scenario {
        case .detailSearch:
            let marked: Set<String> = [first.id, peer.id]
            model.markedProjects = marked
            func verifyList(_ step: String) {
                check(model.page == .projects, step + "离开项目清理")
                check(model.keyword == "湖畔", step + "覆盖列表搜索词")
                check(model.projectFilter == .closed, step + "清空列表状态筛选")
                check(model.markedProjects == marked, step + "改变批量勾选")
            }
            // Visit both rows in both directions. Each one returns once through
            // the detail back control and once via the already-selected sidebar.
            for (row, term, sidebar) in [(first, "定稿", false), (peer, "图纸", true),
                                         (peer, "pdf", false), (first, "底图", true)] {
                model.project = row.id
                check(model.project == row.id && model.detailKeyword.isEmpty, row.name + "进入时仍有上次搜索词")
                model.detailKeyword = term
                check(model.detailKeyword == term, row.name + "未保存详情搜索词")
                verifyList(row.name + "详情搜索时")
                if sidebar { model.openArea(.cleanup) } else { model.project = nil }
                let action = sidebar ? "点击当前清理中心" : "从详情返回"
                check(model.project == nil && model.detailKeyword.isEmpty, action + "未退出详情或清空详情搜索")
                verifyList(action)
            }
        case .pending:
            model.selected = [duplicate.path]
            model.review()
            check(model.confirmation == nil && model.errorMessage?.isEmpty == false, "未提示订单状态")
            check(model.selected == [duplicate.path], "未结单提示清空了文件选择")
        case .cache, .duplicate, .failed, .navigated:
            let file = scenario == .duplicate ? duplicate : cache
            model.selected = [file.path]
            model.review()
            if scenario == .failed {
                // A real identity mismatch after confirmation must refuse the stale choice.
                try Data("replacement".utf8).write(to: file, options: .atomic)
            } else {
                removed = [file.path]
            }
            try submit()
            if scenario == .navigated {
                guard model.working else { throw FixtureError("未进入清理流程") }
                model.page = .growth
            }
        case .partial:
            model.selected = [cache.path, otherCache.path]
            model.review()
            held = open(otherCache.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard held >= 0, flock(held, LOCK_EX | LOCK_NB) == 0 else { throw FixtureError("未能锁定临时缓存") }
            removed = [cache.path]
            try submit()
        case .project:
            model.selected = [otherCache.path]
            removed = Set(first.projects.flatMap(\.files).map(\.id))
            model.reviewProjects(first.projects)
            try submit()
        case .retention:
            model.selected = [otherCache.path]
            let plans = try RetentionChoice.plans(orders: [first], keeping: [drawing.path])
            removed = Set(plans.flatMap(\.remove).map(\.id))
            guard removed.contains(duplicate.path), !removed.contains(source.path), !removed.contains(drawing.path) else {
                throw FixtureError("留存样本不正确")
            }
            model.beginRetention(first.projects)
            model.commitRetention(plans)
        case .restore:
            model.selected = [otherCache.path]
            model.confirmation = Confirmation(operation: .restore(model.batches[0]))
            try submit()
        }
        try await wait(model) {
            if scenario == .restore {
                let refreshed = model.inventory == nil || model.inventory?.byPath[cache.path] != nil
                return (model.batches.isEmpty && refreshed) || model.errorMessage != nil
            }
            if !removed.isEmpty { return !model.batches.isEmpty || model.errorMessage != nil }
            return true
        }
        check(model.page == page && jumps.isEmpty, "从" + page.rawValue + "跳到" + jumps.joined(separator: "、"))
        check(model.keyword == "湖畔", "搜索词丢失")
        check(model.projectFilter == .closed && model.includeProtected, "筛选丢失")
        check(model.markedProjects.contains(peer.id), "未处理订单的勾选丢失")
        if [.project, .retention, .partial, .restore].contains(scenario) {
            check(model.selected == [otherCache.path], "未处理文件的勾选丢失")
        }
        if scenario == .failed {
            check(model.errorMessage?.isEmpty == false, "拒绝操作后没有错误提示")
            let bytes = try Data(contentsOf: cache)
            check(bytes == Data("replacement".utf8) && model.batches.isEmpty, "替换文件被误移")
        } else if scenario == .partial {
            check(model.errorMessage?.isEmpty == false, "未提示被占用的文件")
        } else if scenario != .pending {
            check(model.errorMessage == nil, model.errorMessage ?? "")
        }
        if scenario == .restore {
            check(manager.fileExists(atPath: cache.path) && model.batches.isEmpty, "原位恢复或回收列表更新失败")
            check(model.inventory?.byPath[cache.path] != nil, "已恢复的缓存未重新显示")
            return failures
        }
        for path in removed { check(!manager.fileExists(atPath: path), "磁盘上仍存在已隔离项") }
        check(manager.fileExists(atPath: otherFile.path) && manager.fileExists(atPath: otherCache.path), "无关订单被修改")
        guard let remaining = model.inventory else {
            failures.append("扫描列表被清空")
            return failures
        }
        let beforePaths = Set(before.projects.flatMap(\.files).map(\.id))
        let afterPaths = Set(remaining.projects.flatMap(\.files).map(\.id))
        check(afterPaths == beforePaths.subtracting(removed), "项目文件清单错误")
        check(remaining.count == before.count - removed.count, "文件总数错误")
        check(remaining.byPath[otherCache.path] != nil && model.orders.contains { $0.id == peer.id }, "无关可用项丢失")
        check(Set(remaining.byPath.keys).isDisjoint(with: removed), "可选项含已移走的文件")
        check(Set(remaining.groups.flatMap(\.files).map(\.id)).isDisjoint(with: removed), "重复组含已移走的文件")
        check(Set(remaining.caches.map(\.id)).isDisjoint(with: removed), "缓存列表含已移走的文件")
        check(model.selected.isDisjoint(with: removed), "已移走的文件仍保持勾选")
        if scenario == .project {
            check(!model.orders.contains { $0.id == first.id } && !model.markedProjects.contains(first.id), "已移走订单仍在列表或勾选中")
            check(model.project == nil, "已移走订单的详情仍打开")
        }
        if scenario == .retention {
            check(model.project == first.id, "留存后离开项目详情")
            check(afterPaths.contains(source.path) && afterPaths.contains(drawing.path), "原件或终稿丢失")
        }
        return failures
    }

    private static func checkProjectBatch() async throws {
        let manager = FileManager.default
        guard let temp = WorkspaceScanner.canonicalRoot(manager.temporaryDirectory) else {
            throw FixtureError("无法确定临时目录")
        }
        let root = temp.appendingPathComponent("Batch" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        let paths = ["output/湖畔甲/展板.psd", "output/湖畔乙/图纸.pdf", "output/湖畔丙/底图.png"]
        let repository = "output/湖畔乙/upstream/.git/config"
        for path in paths + [repository] {
            let file = root.appendingPathComponent(path)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(path.utf8).write(to: file)
        }
        let domain = "Batch." + UUID().uuidString
        guard let prefs = UserDefaults(suiteName: domain) else { throw FixtureError("无法创建测试偏好") }
        defer { prefs.removePersistentDomain(forName: domain) }
        let model = Workspace(preferences: prefs, suggest: false)
        model.switchRoot(root)
        guard model.roots == [root] else { throw FixtureError("批量测试范围有误") }
        model.scan()
        try await wait(model) { model.inventory != nil || model.errorMessage != nil }
        func row(_ name: String) throws -> OrderRow {
            guard let order = model.orders.first(where: { $0.name == name }) else {
                throw FixtureError("扫描清单缺少" + name)
            }
            return order
        }
        func expect(_ ok: Bool, _ message: String) throws {
            if !ok { throw FixtureError(message + (model.errorMessage.map { "，" + $0 } ?? "")) }
        }
        func checkFiles(_ present: Set<String>) throws {
            let files = model.inventory?.projects.flatMap(\.files).map(\.id) ?? []
            try expect(Set(files) == Set(present.map { root.appendingPathComponent($0).path }), "项目清单与隔离结果不符")
            // The file scanner excludes .git, but the whole project must move and restore it intact.
            for path in paths + [repository] {
                let file = root.appendingPathComponent(path)
                if present.contains(path == repository ? paths[1] : path) {
                    try expect(try Data(contentsOf: file) == Data(path.utf8), path + " 内容变化")
                } else {
                    try expect(!manager.fileExists(atPath: file.path), path + " 未隔离")
                }
            }
        }
        func reject(_ projects: [ProjectInfo], _ reason: String) throws {
            model.reviewProjects(projects)
            try expect(model.confirmation == nil && !model.busy && model.errorMessage?.isEmpty == false, reason)
            model.errorMessage = nil
        }
        func review(_ projects: [ProjectInfo]) throws -> Confirmation {
            model.reviewProjects(projects)
            guard let request = model.confirmation, case .removeProjects(let items) = request.operation,
                  items.count == projects.count, Set(items.map(\.projectKey)) == Set(projects.map(\.id)) else {
                throw FixtureError("批量确认清单与所选项目不符")
            }
            return request
        }
        let first = try row("湖畔甲"), second = try row("湖畔乙"), third = try row("湖畔丙")
        let pair = first.projects + second.projects
        model.setPhase(.closed, for: first)
        model.setPhase(.closed, for: third)
        try reject(second.projects, "含版本库的待确认订单仍可单独删除")
        try reject(pair, "混入待确认订单仍可提交")
        model.setPhase(.closed, for: second)
        model.markedProjects = [first.id, second.id]
        let stale = try review(pair)
        model.setPhase(.active, for: second)
        model.reviewProjects(third.projects)
        try expect(model.locked && model.phase(second) == .closed && model.confirmation?.id == stale.id,
                   "确认期间可修改订单状态或替换批次")
        model.confirmation = nil
        model.setPhase(.active, for: second)
        try expect(model.markedProjects == [first.id], "返单后未单独取消勾选")
        try reject(second.projects, "含版本库的进行中订单仍可单独删除")
        try reject(pair, "混入进行中订单仍可提交")
        // Replay an old confirmation to exercise the final authorization check independently of the UI lock.
        model.confirmation = stale
        model.perform(stale)
        try expect(!model.busy && model.confirmation == nil && model.errorMessage != nil, "过期的已结单状态仍可执行")
        model.errorMessage = nil
        model.setPhase(.closed, for: second)
        model.markedProjects.insert(second.id)
        model.reviewCheckedProjects(keep: false)
        guard let current = model.confirmation, case .removeProjects(let selected) = current.operation,
              selected.count == pair.count, Set(selected.map(\.projectKey)) == [first.id, second.id] else {
            throw FixtureError("勾选已结单项目后未能一起确认含嵌套版本库的订单")
        }
        model.perform(stale)
        try expect(!model.busy && model.confirmation?.id == current.id, "旧请求触发了新批次")
        try checkFiles(Set(paths))
        model.perform(current, sendProjectsToTrash: false)
        try expect(model.working && model.locked && model.confirmation == nil, "未锁定执行中的批次")
        try await wait(model) { model.batches.count == 2 || model.errorMessage != nil }
        try expect(model.errorMessage == nil && model.markedProjects.isEmpty && model.orders.map(\.id) == [third.id],
                   "批量隔离后订单或勾选错误")
        try checkFiles([paths[2]])
        try expect(Set(model.batches.flatMap(\.paths)) == ["output/湖畔甲", "output/湖畔乙"], "隔离记录范围异常")
        for (index, name) in ["湖畔甲", "湖畔乙"].enumerated() {
            guard let batch = model.batches.first(where: { $0.paths == ["output/" + name] && $0.id.hasPrefix("project:") }) else {
                throw FixtureError("缺少单独恢复记录 " + name)
            }
            let restore = Confirmation(operation: .restore(batch))
            model.confirmation = restore
            model.perform(restore)
            try await wait(model) {
                (model.batches.count == 1 - index && model.orders.count == 2 + index) || model.errorMessage != nil
            }
            let restored = try row(name)
            try expect(model.errorMessage == nil && model.phase(restored) == .pending, "恢复后未经确认即已结单")
            try checkFiles(Set(paths.prefix(index + 1)).union([paths[2]]))
        }

        try expect(model.linkProjects(name: "湖畔合单", ids: [first.id, second.id]), "无法合并已恢复来源")
        let merged = try row("湖畔合单")
        model.setPhase(.closed, for: merged)
        try reject(Array(merged.projects.prefix(1)) + third.projects, "混合批次放行了不完整的合并订单")
        model.markedProjects = [merged.id, third.id]
        let mixed = try review(third.projects + merged.projects)
        // One changed source must stay in place without suppressing later, independent orders.
        let added = root.appendingPathComponent("output/湖畔丙/新增.txt")
        try Data("changed".utf8).write(to: added)
        model.perform(mixed)
        try await wait(model) { model.batches.count == 2 }
        try expect(model.errorMessage?.contains(third.name) == true && model.markedProjects == [third.id],
                   "部分失败未明确提示或未保留失败订单的勾选")
        try expect(manager.fileExists(atPath: added.path) && model.orders.map(\.id) == [third.id], "部分失败影响其他来源")
        try checkFiles([paths[2]])
        model.errorMessage = nil
        model.scan()
        try await wait(model) { true }
        let changed = try row("湖畔丙")
        try expect(model.errorMessage == nil && model.phase(changed) == .pending && model.markedProjects.isEmpty,
                   "重扫后变化的订单仍可批量处理")
    }

    private static func checkAreas() {
        let suite = "SweepRouting." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let app = Workspace(preferences:prefs,suggest:false)
        precondition(SidebarArea.allCases.count == 5)
        precondition(Set(Page.allCases.map(\.area)) == Set(SidebarArea.allCases))
        for page in Page.allCases {
            precondition(Page(rawValue:page.rawValue) == page)
            precondition((page.cleanupTab != nil) == (page.area == .cleanup))
        }
        app.openArea(.cleanup)
        precondition(app.page == .projects)
        precondition(CleanupTab.allCases == [.projects, .duplicates, .caches])
        precondition(Set(Page.allCases.filter { $0.area == .cleanup }) == [.projects, .duplicates, .cache, .designCache])
        app.openCleanup(.duplicates)
        app.openCleanup(.projects)
        precondition(app.page == .projects && app.page.cleanupTab == .projects)
        app.openCleanup(.caches)
        precondition(app.page == .designCache)
        app.page = .cache
        app.openCleanup(.duplicates)
        precondition(app.page == .duplicates)
        app.openArea(.workspaces)
        precondition(app.page == .locations)
        app.page = .registry
        app.openArea(.cleanup)
        precondition(app.page == .duplicates)
        app.openCleanup(.caches)
        precondition(app.page == .cache)
        app.openArea(.workspaces)
        precondition(app.page == .registry)
        app.page = .growth
        app.openArea(.overview)
        precondition(app.page == .home)
        app.page = .pet
        precondition(app.page.area == .settings && Page.preferences.area == .settings)
        app.openArea(.recovery)
        precondition(app.page == .recovery)
        precondition(CacheScope.all.count == DesignProduct.allCases.count + 2)
        print("PASS 清理中心三页签、5 个侧栏分区、缓存来源与页签记忆")
    }

    private static func checkScanProgress() async throws {
        let domain = "scan-ui." + UUID().uuidString
        let prefs = UserDefaults(suiteName:domain)!
        let app = Workspace(preferences:prefs,suggest:false)
        precondition(app.noticeTransparency == 95)
        app.setNoticeTransparency(47)
        let reloaded = Workspace(preferences:prefs,suggest:false)
        precondition(reloaded.noticeTransparency == 47)
        app.setNoticeTransparency(128)
        precondition(app.noticeTransparency == 100)
        app.setNoticeTransparency(-5)
        precondition(app.noticeTransparency == 0)
        app.setNoticeTransparency(95)
        print("PASS 提醒透明度默认值、范围、偏好持久化")
        let progress = app.scanProgress
        var refreshes = 0
        let token = app.objectWillChange.sink { refreshes += 1 }
        defer { token.cancel(); prefs.removePersistentDomain(forName:domain) }
        progress.begin()
        precondition(app.progressText == "正在读取文件目录…" && progress.reading.count == nil)
        typealias Reading = WorkspaceScanProgress.Reading
        let fileTotal = "已扫描 \(61_267.formatted()) 个文件"
        let verify = Reading(phase: "正在校验文件 · 累计读取 442 MiB", count: 61_267)
        precondition(verify.total == fileTotal)
        precondition(verify.headline == "正在校验 · " + fileTotal && verify.text.contains("442 MiB"))
        precondition(Reading(phase: "正在读取工作区 24 · 34 个文件", count: 61_267).headline == fileTotal)
        precondition(Reading(phase: "正在抽样 · 累计读取 10 MiB", count: 61_267).headline == "正在抽样 · " + fileTotal)
        precondition(progress.reading.headline == progress.reading.phase)
        progress.receive(23_335,"正在读取 uvcache")
        precondition(app.progressText == "正在读取 uvcache  " + 23_335.formatted())
        progress.receive(23_330, "落后回调")
        precondition(progress.reading.phase == "正在读取 uvcache" && refreshes == 0)
        progress.verifying(25_000)
        progress.receive(25_000,"过期回调")
        precondition(progress.reading.phase=="正在核对项目范围…" && progress.reading.count==25_000)
        precondition(progress.reading.headline.hasPrefix("正在核对项目范围 · 已扫描"))
        progress.cancel()
        progress.receive(25_001,"取消后回调")
        precondition(app.progressText.isEmpty && refreshes == 0)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:root) }
        let folder = root.appendingPathComponent("uvcache")
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        for number in 0..<48 { try Data([42]).write(to:folder.appendingPathComponent("\(number).txt")) }
        app.switchRoot(root)
        app.page = .projects
        app.scan()
        precondition(app.scanning)
        app.cancel()
        precondition(!app.scanning && app.progressText.isEmpty)
        app.scan()
        for _ in 0..<500 {
            if !app.scanning { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        precondition(!app.scanning && app.inventory?.count == 48 && app.page == .projects)
        precondition(progress.reading.count == 48 && progress.reading.phase=="正在核对项目范围…")
        print("PASS 扫描进度独立刷新、计数不倒退、核对阶段、取消与重扫")
    }

    static func main() async {
        do { try await checkScanProgress() } catch { print("FAIL 扫描进度 \(error)"); exit(1) }
        checkAreas()
        var failed = false
        do {
            try await checkProjectBatch()
            print("PASS 含嵌套版本库的项目批量隔离与恢复、确认锁定、返单拒绝、合单完整性及部分失败")
        } catch {
            print("FAIL 批量整单操作  \(error)")
            failed = true
        }
        for scenario in Scenario.allCases {
            let errors: [String]
            do { errors = try await run(scenario) }
            catch { errors = [String(describing: error)] }
            if errors.isEmpty { print("PASS " + scenario.rawValue) }
            else {
                print("FAIL " + scenario.rawValue + "  " + errors.joined(separator: "，"))
                failed = true
            }
        }
        if failed { exit(1) }
    }
}
#endif
