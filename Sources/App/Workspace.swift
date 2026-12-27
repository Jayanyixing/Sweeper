import SwiftUI
import AppKit
import UserNotifications
import Combine

enum Page: String, CaseIterable, Identifiable {
    case home = "总览", registry = "产物登记", locations = "工作区", projects = "项目清理", duplicates = "重复文件", cache = "项目缓存", designCache = "设计软件缓存", growth = "空间变化", recovery = "回收记录", pet = "桌面机器人", preferences = "偏好设置"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .home: "square.grid.2x2"
        case .registry: "tray.full"
        case .locations: "square.stack.3d.up"
        case .projects: "folder"
        case .duplicates: "doc.on.doc"
        case .cache: "externaldrive"
        case .designCache: "square.3.layers.3d"
        case .growth: "chart.xyaxis.line"
        case .recovery: "clock.arrow.circlepath"
        case .pet: "face.smiling"
        case .preferences: "gearshape"
        }
    }
}
enum ProjectPhase: String, Identifiable, CaseIterable, Codable {
    case pending = "待确认", active = "进行中", closed = "已结单"
    var id: String { rawValue }
}
private struct ProjectDecision: Codable {
    let phase: ProjectPhase
    let fingerprint: String
}

enum Operation {
    case retain([RetentionPlan])
    case removeProjects([ProjectManifest])
    case review([CleanupChoice])
    case restore(RecoveryBatch)
    case restoreMany([RecoveryBatch])
    case trash([RecoveryBatch])
}
struct Confirmation: Identifiable {
    let id = UUID()
    let operation: Operation
}

/// The scanner can emit several reports per second. Only the progress views
/// subscribe to them, keeping table layout and the inspector out of this loop.
@MainActor final class WorkspaceScanProgress: ObservableObject {
    struct Reading: Equatable {
        let phase: String
        let count: Int?
        // Per-root counts and byte totals remain available in the tooltip.
        // The readout always uses the total across all workspaces.
        var total: String {
            guard let count else { return phase }
            return "已扫描 \(count.formatted()) 个文件"
        }
        var stagePrefix: String {
            if count == nil || phase.hasPrefix("正在读取") { return "" }
            let stage = phase.components(separatedBy: " · ").first ?? phase
            let short = stage == "正在校验文件" ? "正在校验" : stage.trimmingCharacters(in: CharacterSet(charactersIn: "…"))
            return short.isEmpty ? "" : "\(short) · "
        }
        var headline: String { stagePrefix + total }
        var text: String {
            guard let count else { return phase }
            return "\(phase)  \(count.formatted())"
        }
    }
    @Published private(set) var reading = Reading(phase: "", count: nil)
    @Published private(set) var currentRoot: URL?
    @Published private(set) var position = 0
    @Published private(set) var total = 0
    private(set) var lastChange = Date()
    private(set) var began = Date()
    private var accepting = false
    func visit(_ url:URL, index:Int, total:Int) {
        guard accepting && index >= position else { return }
        currentRoot = url
        position = index
        self.total = total
        lastChange = Date()
    }

    func begin() {
        accepting = true
        currentRoot = nil; position = 0; total = 0; began = Date(); lastChange = began
        reading = Reading(phase: "正在读取文件目录…", count: nil)
    }
    func receive(_ count: Int, _ phase: String) {
        guard accepting, count >= (reading.count ?? 0) else { return }
        let next = Reading(phase: phase, count: count)
        if next != reading { lastChange = Date(); reading = next }
    }
    func verifying(_ count: Int) {
        accepting = false
        lastChange = Date()
        currentRoot = nil
        reading = Reading(phase: "正在核对项目范围…", count: count)
    }
    func cancel() {
        accepting = false
        currentRoot = nil; position = 0; total = 0
        reading = Reading(phase: "", count: nil)
    }
}

@MainActor
final class Workspace: ObservableObject {
    let projectTableState = ProjectTableState()
    let scrollMemory = ScrollMemory()
    let registrySelection = RegistrySelection()
    @Published private(set) var petStatus: PetPatrolStatus = ProcessInfo.processInfo.isLowPowerModeEnabled ? .lowPower : .patrolling
    @Published private(set) var unavailableRoots: [URL] = []
    @Published private(set) var previousOverview: ScanOverview?
    @Published private(set) var latestScanDuration: TimeInterval = 0
    @Published var showScanReport = false
    @Published var facets = ProjectFacets()
    @Published var findRequest = 0
    private(set) var lastCleanup: Page = .projects
    private(set) var lastWorkspace: Page = .locations
    private(set) var lastCache: Page = .designCache
    @Published var page: Page = .home {
        didSet {
            if [.projects, .cache, .duplicates].contains(page) { keywordPage = page }
            if page.area == .cleanup { lastCleanup = page }
            if page.area == .workspaces { lastWorkspace = page }
            if page.cleanupTab == .caches { lastCache = page }
        }
    }
    let designCache = DesignCacheModel()
    let registry = RegistryModel()
    private var cacheObserver: AnyCancellable?
    private var bridgeEnabled = false
    var chatRegistryURL: URL? { bridgeEnabled ? AgentBridge.directory : nil }
    private var cachedBytes: Int64?
    private var cacheTime: Date?
    let monitor: SpaceMonitor
    let artwork: ArtworkModel
    @Published var tool: WorkTool?
    @Published private(set) var links: [OrderLink] = []
    @Published private(set) var orders: [OrderRow] = [] {
        didSet { updateSources(artwork.report) }
    }
    private var sourceObserver: AnyCancellable?
    private(set) var inspectorRevision = UUID()
    @Published private(set) var projectSources = ProjectSources(orders: [], report: nil) {
        didSet { inspectorRevision = UUID() }
    }

    private func updateSources(_ report: ArtworkIndex?) {
        projectSources = ProjectSources(orders: orders, report: report)
        if let project, !orders.contains(where: { $0.id == project }),
           !projectSources.readOnly.contains(where: { $0.id == project }) {
            self.project = nil
        }
    }
    @Published var dockEnabled: Bool { didSet { prefs.set(dockEnabled, forKey:"dockEnabled"); syncPet() } }
    @Published private(set) var monitorNotice: String?
    private var noticePage: Page = .home
    var previewingDrop: Bool {
        if case .dropped = tool { return true }
        return false
    }
    @Published private(set) var discoveryHint: String?
    @Published private(set) var discovering = false
    @Published private(set) var roots: [URL] = []
    @Published private(set) var locations: [URL] = []
    @Published private(set) var historyIssues: [String] = []
    var root: URL? { roots.first }
    var scopeName: String {
        if roots.count > 1 { return "\(roots.count) 个工作区" }
        return root?.lastPathComponent ?? "选择工作区"
    }
    var scopeDetail: String {
        roots.count > 1 ? "\(roots.count) 个工作区，管理扫描范围" : root?.path ?? "选择工作区"
    }
    @Published private(set) var disk = DiskInfo(Workspace.NSHomeDirectoryURL)
    @Published private(set) var inventory: Inventory?
    @Published private(set) var scanning = false
    @Published private(set) var working = false
    let scanProgress = WorkspaceScanProgress()
    var progressText: String { scanProgress.reading.text }
    @Published private(set) var batches: [RecoveryBatch] = []
    @Published var errorMessage: String?
    @Published var message: String?
    @Published private(set) var offersHistory = false
    private var dismissResult: Task<Void, Never>?
    private var restorationScan: Task<Void, Never>?
    private var restorationID = UUID()
    @Published var confirmation: Confirmation?
    @Published var selected = Set<String>()
    @Published var detailKeyword = ""
    @Published var project: String? {
        didSet {
            if project != oldValue {
                detailKeyword = ""
                closingProject = false
            }
        }
    }
    @Published var closingProject = false
    @Published var readOnlyFilter = false
    @Published var projectFilter: ProjectPhase? {
        didSet { if readOnlyFilter { readOnlyFilter = false } }
    }
    @Published var markedProjects = Set<String>()
    @Published private var decisions: [String: ProjectDecision] = [:]
    @Published var includeProtected = false
    private var keywordPage: Page = .projects
    @Published private var queries: [Page:String] = [:]
    var keyword: String {
        get { queries[keywordPage] ?? "" }
        set { queries[keywordPage] = newValue }
    }
    @Published private(set) var noticeTransparency: Int
    func setNoticeTransparency(_ value: Int) {
        let bounded = min(100, max(0, value))
        guard bounded != noticeTransparency else { return }
        noticeTransparency = bounded
        prefs.set(bounded, forKey:"noticeTransparency")
        robot?.noticeTransparency = bounded
    }
    func previewNotice() { robot?.previewNotice() }
    @Published var petEnabled: Bool { didSet { prefs.set(petEnabled, forKey: "pet"); syncPet() } }
    @Published var paused: Bool { didSet { prefs.set(paused, forKey: "pause"); syncPet() } }
    @Published var minimumMB: Int { didSet { prefs.set(minimumMB, forKey: "minimum") } }
    @Published var interval: Int { didSet { prefs.set(interval, forKey: "minutes"); schedule() } }
    @Published var notifications: Bool { didSet { prefs.set(notifications, forKey: "notify") } }
    @Published var thresholdMB: Int { didSet { prefs.set(thresholdMB, forKey: "threshold") } }
    let chat = ChatControl()
    @Published private(set) var chatChecking = false
    func checkChat(_ value: Bool) { chatChecking = value }
    var busy: Bool { working || scanning || chatChecking || checkingRestore }
    var locked: Bool { busy || showScanReport || confirmation != nil || tool != nil || designCache.working || designCache.review != nil }
    var canQuit: Bool { !working && !designCache.working }
    var openWindow: (() -> Void)?
    private let prefs: UserDefaults
    private var robot: PetController?
    private var retentionStore: RetentionStore?
    private var store: MultiRecovery?
    private var projectStore: ProjectRemoval?
    @Published private var recentTrash: [RecoveryBatch] = []
    @Published private(set) var checkingRestore = false
    let historySelection = HistorySelection()
    var chatBatches: [RecoveryBatch] { batches + recentTrash }
    func validateTrashReceipt(_ batch: RecoveryBatch) async throws {
        guard let projectStore, roots.contains(batch.workspace) else { throw ProjectFailure("项目来源已不可用。") }
        try await projectStore.validateRecentTrash(batch)
    }
    #if CHAT_TESTS
    func mockProjectTrash(_ folder:URL) async {
        await projectStore?.useTestTrashWithResult { source in
            let destination = folder.appendingPathComponent(source.lastPathComponent, isDirectory:true)
            try FileManager.default.moveItem(at:source,to:destination)
            return destination
        }
    }
    #endif
    private var timer: Timer?
    private var scanTask: Task<Void, Never>?
    private var stamp = UUID()
    private var lastNotice: String?
    private var lastAlertDate: Date?
    private var lastAlertBytes: Int64 = -1
    private var backgroundScan = false
    private var needsDiscovery = false
    nonisolated static var NSHomeDirectoryURL: URL { FileManager.default.homeDirectoryForCurrentUser }

    init(preferences: UserDefaults = .standard, suggest: Bool = true) {
        prefs = preferences
        artwork = ArtworkModel(preferences: preferences, includeDesktop: suggest)
        monitor = SpaceMonitor(preferences: preferences)
        dockEnabled = (preferences.object(forKey:"dockEnabled") as? Bool) ?? true
        if let saved = preferences.data(forKey: "orders"),
           let decoded = try? JSONDecoder().decode([OrderLink].self, from: saved) { links = decoded }
        if let saved = preferences.data(forKey: "projectDecisions"),
           let decoded = try? JSONDecoder().decode([String: ProjectDecision].self, from: saved) {
            decisions = decoded
        }
        let percent = preferences.object(forKey:"noticeTransparency") as? Int ?? NoticeGlass.defaultTransparency
        noticeTransparency = min(100, max(0, percent))
        petEnabled = (preferences.object(forKey: "pet") as? Bool) ?? true
        paused = preferences.bool(forKey: "pause")
        notifications = preferences.bool(forKey: "notify")
        interval = preferences.integer(forKey: "minutes")
        minimumMB = (preferences.object(forKey: "minimum") as? Int) ?? 10
        thresholdMB = (preferences.object(forKey: "threshold") as? Int) ?? 500
        let saved = preferences.stringArray(forKey: "locations")
        let picked = preferences.stringArray(forKey: "enabledRoots")
        needsDiscovery = suggest && saved == nil
        let old = preferences.string(forKey: "root").map { [URL(fileURLWithPath: $0, isDirectory: true)] } ?? []
        let initial = saved?.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? old
        let all = Locations.unique(initial).filter { Self.allowed($0) }
        locations = all
        roots = all.filter { picked?.contains($0.path) ?? true }
        if let saved = preferences.data(forKey:"lastCompleteOverview"),
           let overview = try? JSONDecoder().decode(ScanOverview.self, from:saved),
           overview.matches(roots) { previousOverview = overview }
        sourceObserver = artwork.$report.sink { [weak self] report in self?.updateSources(report) }
        setupStore()
    }
    private func setupStore() {
        recentTrash = []
        historySelection.reset()
        store = roots.isEmpty ? nil : MultiRecovery(roots: roots)
        projectStore = roots.isEmpty ? nil : ProjectRemoval(roots: roots)
        retentionStore = roots.isEmpty ? nil : RetentionStore(roots: roots)
        let first = root
        Task {
            let info = await Task.detached(priority: .utility) { DiskInfo(first ?? Workspace.NSHomeDirectoryURL) }.value
            if self.root == first { self.disk = info }
        }
    }
    func start() {
        guard robot == nil else { return }
        bridgeEnabled = true
        chat.start(model:self, preferences:prefs)
        if !needsDiscovery { publishRoots() }
        registry.start()
        cacheObserver = designCache.$updated.compactMap { $0 }.receive(on:RunLoop.main).sink { [weak self] update in
            guard let self else { return }
            let current = self.designCache.report
            if self.designCache.hasFullReport {
                self.cachedBytes = current.files.reduce(0) { $0 + $1.stamp.allocated }
                self.cacheTime = self.designCache.fullReportTime
            }
            self.publishStatus()
        }
        robot = PetController(onOpen: { [weak self] in self?.openNotice() },
            onScan: { [weak self] in self?.scan() },
            onHide: { [weak self] in self?.petEnabled = false })
        robot?.noticeTransparency = noticeTransparency
        robot?.onPatrolStatusChanged = { [weak self] in self?.petStatus = $0 }
        robot?.onDropFolders = { [weak self] urls in self?.acceptDrop(urls) }
        robot?.onPauseChanged = { [weak self] pause in
            if self?.paused != pause { self?.paused = pause }
        }
        monitor.onRead = { [weak self] disk in
            guard let self else { return }
            if !(self.root?.path.hasPrefix("/Volumes/") ?? false) { self.disk = disk }
            self.publishStatus()
        }
        monitor.onAlert = { [weak self] text in self?.warn(text, page:.growth) }
        designCache.onAlert = { [weak self] text in self?.warn(text, page:.designCache) }
        monitor.start()
        designCache.startMonitoring()
        designCache.refresh()
        syncPet()
        if needsDiscovery {
            needsDiscovery = false
            discover(initial: true)
        } else { refreshHistory() }
        schedule()
    }
    private func publishRoots() {
        guard bridgeEnabled else { return }
        do { try AgentBridge.publish(roots.map(\.path), name:"roots.json") }
        catch { errorMessage = "未能同步 MCP 的工作区授权范围，请检查本机登记目录权限。" }
        registry.refresh()
        publishStatus()
    }
    private func publishStatus() {
        guard bridgeEnabled else { return }
        var payload: [String:Int64] = ["updated":Int64(Date().timeIntervalSince1970),
            "workspace_count":Int64(roots.count), "disk_free_bytes":disk.free,"disk_total_bytes":disk.total]
        if let updated = designCache.updated, !designCache.report.activity.unavailable {
            payload["ps_scratch_bytes"] = designCache.report.scratchBytes
            payload["cache_updated"] = Int64((cacheTime ?? updated).timeIntervalSince1970)
            payload["cache_bytes"] = cachedBytes
        }
        do { try AgentBridge.publish(payload,name:"status.json") }
        catch { monitorNotice = "本机登记服务未能更新磁盘状态。" }
    }
    func show(_ target: Page? = nil) {
        if let target {
            if target == .designCache && designCache.selected.isEmpty { designCache.product = nil }
            page = target
        }
        openWindow?()
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
    func summon() {
        petEnabled = true
        paused = false
        robot?.summon()
    }
    func goToDock() { paused = true; robot?.returnToDock() }
    func leaveDock() {
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
        petEnabled = true
        paused = false
        robot?.patrol()
    }
    private func syncPet() {
        robot?.setDockEnabled(dockEnabled)
        robot?.update(visible: petEnabled, paused: paused, scanning: scanning || working || previewingDrop, notice: lastNotice)
    }
    private func schedule() {
        timer?.invalidate()
        guard interval > 0 else { return }
        let t = Timer.scheduledTimer(withTimeInterval: Double(max(15, interval)) * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.roots.isEmpty, self.prefs.stringArray(forKey:"enabledRoots") == self.roots.map(\.path), !self.locked,
                      self.selected.isEmpty, self.markedProjects.isEmpty, !self.chat.hasPlans, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return }
                self.scan(background: true)
            }
        }
        t.tolerance = 45
        timer = t
    }
    func choose() {
        guard !locked else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.directoryURL = root
        panel.message = "选择要检查的项目文件夹，扫描不会移动文件。"
        panel.prompt = "添加工作区"
        guard panel.runModal() == .OK else { return }
        add(panel.urls)
    }
    func add(_ selectedURLs: [URL]) {
        guard !locked else { return }
        var proposed = roots
        var known = locations
        for input in selectedURLs {
            guard let url = WorkspaceScanner.canonicalRoot(input), Self.allowed(url) else {
                errorMessage = "请选一个具体的工作文件夹，避开主目录、系统目录、应用和隔离区。"
                return
            }
            if proposed.contains(url) { continue }
            guard !proposed.contains(where: { Locations.overlaps($0, url) }) else {
                errorMessage = "所选文件夹和现有工作区存在包含关系，请先停用其中一个。"
                return
            }
            proposed.append(url)
            known.append(url)
        }
        locations = Locations.unique(known)
        changeRoots(proposed)
    }
    func switchRoot(_ chosen: URL) {
        guard !locked, let url = WorkspaceScanner.canonicalRoot(chosen), Self.allowed(url) else { return }
        locations = Locations.unique(locations + [url])
        changeRoots([url])
    }
    func toggle(_ url: URL, _ enable: Bool) {
        guard !locked else { return }
        if enable { add([url]) } else { changeRoots(roots.filter { $0 != url }) }
    }
    func forget(_ url: URL) {
        guard !locked, !roots.contains(url) else { return }
        locations.removeAll { $0 == url }
        persist()
    }
    func findCAD() {
        guard !locked else { return }
        discover(initial: false)
    }
    private func discover(initial: Bool) {
        guard !discovering else { return }
        discovering = true
        let before = locations
        Task {
            let result = await Task.detached(priority: .utility) { Locations.suggested(discover: !initial) }.value
            discovering = false
            let activate = initial && before == locations && !busy && inventory == nil
            let oldCount = locations.count
            locations = Locations.unique(locations + result.filter { Self.allowed($0) })
            if activate {
                var proposed = roots
                for url in locations where !proposed.contains(where: { Locations.overlaps(url, $0) }) { proposed.append(url) }
                roots = proposed
                setupStore()
                publishRoots()
            }
            if !initial {
                persist()
                discoveryHint = locations.count > oldCount ? "找到 \(locations.count - oldCount) 个新目录，勾选后加入扫描。" : "没有发现新的 CAD 目录。"
            }
            refreshHistory()
        }
    }
    private func persist() {
        prefs.set(locations.map(\.path), forKey: "locations")
        prefs.set(roots.map(\.path), forKey: "enabledRoots")
        prefs.removeObject(forKey: "root")
        publishRoots()
    }
    private func changeRoots(_ urls: [URL]) {
        chat.invalidate()
        stopRestoreRefresh()
        roots = locations.filter { urls.contains($0) }
        persist()
        setupStore()
        historyIssues = []
        forgetOverview()
        unavailableRoots = []
        facets = ProjectFacets()
        inventory = nil
        queries.removeAll()
        scrollMemory.clear()
        artwork.invalidate()
        orders = []
        markedProjects = []
        projectFilter = nil
        project = nil
        selected = []
        keyword = ""
        lastNotice = nil
        lastAlertDate = nil
        batches = []
        message = nil
        if page != .locations { page = .home }
        refreshHistory()
        syncPet()
    }
    nonisolated static func allowed(_ url: URL) -> Bool {
        let path = url.path
        let blocked = ["/System","/Library","/Applications","/usr","/bin","/sbin","/private/etc","/private/var/db",
                       NSHomeDirectoryURL.appendingPathComponent("Library").path, Bundle.main.bundleURL.path]
        let components = url.pathComponents
        guard components.count >= 3, path != NSHomeDirectoryURL.path,
              !path.hasPrefix("/Users/") || components.count >= 4,
              !path.hasPrefix("/Volumes/") || components.count >= 4 else { return false }
        return !blocked.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) &&
            !components.contains(where: { [".扫地机器人成果回收站", ".扫地机器人回收站", ".扫地机器人项目回收站", ".Trash", ".Trashes", ".git"].contains($0) || $0.hasSuffix(".app") })
    }
    private func recordScan(_ inventory:Inventory) {
        guard unavailableRoots.isEmpty else { return }
        let summary = ScanOverview(roots:roots, orders:orders, inventory:inventory)
        previousOverview = summary
        prefs.set(try? JSONEncoder().encode(summary), forKey:"lastCompleteOverview")
    }
    func forgetOverview() {
        previousOverview = nil
        prefs.removeObject(forKey:"lastCompleteOverview")
    }
    func openProjects(matching constraints:ProjectFacets = ProjectFacets(), phase:ProjectPhase? = nil,
                      inspecting item:OrderRow? = nil) {
        page = .projects
        keyword = ""
        projectFilter = phase
        facets = constraints
        project = item?.id
        revealProjectID = item?.id
    }
    @Published var revealProjectID: String?

    func scan(background: Bool = false) {
        guard !locked else { return }
        if root == nil && discovering { show(.locations); return }
        if root == nil && !background { show(.locations); if !locations.isEmpty { return }; choose() }
        guard let root else { return }
        chat.invalidate()
        let scanRoots = roots
        let started = ContinuousClock.now
        persist()
        lastNotice = nil
        backgroundScan = background
        stopRestoreRefresh()
        let startingPage = page
        if !background { dismissMessage() }
        scanProgress.begin()
        scanning = true
        let token = UUID()
        stamp = token
        syncPet()
        let minimum = Int64(minimumMB) * 1_000_000
        scanTask = Task { [weak self] in
            do {
                let usable = await Task.detached(priority: .utility) {
                    scanRoots.filter { url in
                        Workspace.allowed(url) && WorkspaceScanner.canonicalRoot(url)?.path == url.path &&
                        FileManager.default.isReadableFile(atPath:url.path)
                    }
                }.value
                try Task.checkCancellation()
                guard self?.stamp == token else { return }
                let missing = scanRoots.filter { !usable.contains($0) }
                guard !usable.isEmpty else {
                    self?.unavailableRoots = missing
                    self?.inventory = nil
                    self?.orders = []
                    self?.artwork.invalidate()
                    self?.selected.removeAll()
                    self?.markedProjects.removeAll()
                    throw ProjectFailure("没有可读取的工作区。请检查设备连接和文件夹访问权限，原有目录配置已保留。")
                }
                self?.artwork.refresh(roots:usable)
                let result = try await WorkspaceScanner.scan(roots: usable, minimumBytes: minimum, visiting: { [weak self] url, index, total in
                    Task { @MainActor in
                        guard let self, self.stamp == token, self.scanning else { return }
                        self.scanProgress.visit(url, index:index, total:total)
                    }
                }) { [weak self] n, phase in
                    Task { @MainActor in
                        guard let self, self.stamp == token, self.scanning else { return }
                        self.scanProgress.receive(n, phase)
                    }
                }
                try Task.checkCancellation()
                guard self?.stamp == token else { return }
                self?.scanProgress.verifying(result.files.count)
                let withRegistry = self?.bridgeEnabled == true
                let inventory = try await Task.detached(priority: .utility) {
                    let records = withRegistry ? try RegistryModel.snapshot(at:AgentBridge.directory) : []
                    return Inventory(AgentBridge.enriched(result,using:records),minimum:minimum)
                }.value
                try Task.checkCancellation()
                guard let self, self.stamp == token else { return }
                self.unavailableRoots = missing
                let elapsed = started.duration(to: .now).components
                self.latestScanDuration = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                self.replaceResults(inventory)
                if missing.isEmpty { self.monitor.update(inventory,roots:scanRoots) }
                self.recordScan(inventory)

                if !background && startingPage == .home && self.page == startingPage && missing.isEmpty && (!inventory.projects.isEmpty || !self.projectSources.readOnly.isEmpty) {
                    self.openProjects()
                }
                self.disk = DiskInfo(usable.first ?? root)
                self.scanning = false
                self.notify(inventory)
                self.syncPet()
                self.refreshHistory()
            } catch {
                guard let self, self.stamp == token else { return }
                self.scanning = false
                self.artwork.cancel()
                self.syncPet()
                if !Task.isCancelled && !(error is CancellationError) { self.errorMessage = error.localizedDescription }
            }
        }
    }
    func cancel() {
        scanTask?.cancel()
        artwork.cancel()
        stamp = UUID()
        scanning = false
        scanProgress.cancel()
        syncPet()
    }
    func enableNotifications(_ enabled: Bool) {
        if !enabled { notifications = false; return }
        guard Bundle.main.bundleURL.pathExtension == "app" else { errorMessage = "请使用打包后的应用开启通知。"; return }
        Task {
            do {
                let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
                notifications = allowed
                if !allowed { errorMessage = "通知尚未授权，可前往系统设置的通知面板开启。" }
            } catch { errorMessage = error.localizedDescription }
        }
    }
    private func notify(_ inv: Inventory) {
        guard inv.available > 0 else { lastAlertBytes = -1; return }
        let bytes = inv.available
        let repeatAlert = bytes == lastAlertBytes && -(lastAlertDate?.timeIntervalSinceNow ?? -99999) < 86400
        guard !repeatAlert, !backgroundScan || bytes >= Int64(thresholdMB) * 1_000_000 else { return }
        let text = "发现 \(sizeText(bytes)) 待核对，点我查看"
        lastNotice = text
        noticePage = .home
        lastAlertDate = Date()
        lastAlertBytes = bytes
        guard notifications, bytes >= Int64(thresholdMB) * 1_000_000, !NSApp.isActive,
              Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        content.title = "扫地机器人"
        content.body = text
        let req = UNNotificationRequest(identifier: "sweep", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { error in
            if let error { Task { @MainActor in self.errorMessage = error.localizedDescription } }
        }
    }
    func phase(_ project: ProjectInfo) -> ProjectPhase {
        guard let record = decisions[project.id] else { return .pending }
        if record.phase == .closed && record.fingerprint != project.manifest.fingerprint { return .pending }
        return record.phase
    }
    private func persistDecisions() {
        chat.invalidate()
        do { prefs.set(try JSONEncoder().encode(decisions), forKey: "projectDecisions") }
        catch { errorMessage = "无法保存项目状态。" }
    }
    private func resetChangedProjects(_ inventory: Inventory) {
        var updated = decisions
        for project in inventory.projects where phase(project) == .pending {
            updated.removeValue(forKey: project.id)
        }
        if updated.count != decisions.count {
            decisions = updated
            persistDecisions()
        }
    }
    func setPhase(_ phase: ProjectPhase, for project: ProjectInfo) {
        guard !locked, let current = inventory?.projects.first(where: { $0.id == project.id }),
              current.manifest.fingerprint == project.manifest.fingerprint else { return }
        if phase == .pending { decisions.removeValue(forKey: project.id) }
        else { decisions[project.id] = ProjectDecision(phase: phase, fingerprint: project.manifest.fingerprint) }
        if phase != .closed {
            markedProjects.remove(project.id)
            selected = selected.filter { inventory?.byPath[$0]?.projectKey != project.id }
        }
        persistDecisions()
    }
    func closeCheckedProjects() {
        guard !locked else { return }
        let current = ProjectResults(self)
        guard current.pending > 0, Set(current.selected.map(\.id)) == markedProjects else { return }
        var updated = decisions
        for row in current.selected {
            for item in row.projects {
                updated[item.id] = ProjectDecision(phase: .closed, fingerprint: item.manifest.fingerprint)
            }
        }
        decisions = updated
        // Keep the just-closed selection in view for one shared review.
        if projectFilter == .pending { projectFilter = .closed }
        persistDecisions()
    }

    func isActive(_ file: SweepFile) -> Bool {
        let key = file.projectKey
        if decisions[key]?.phase == .active { return true }
        guard !links.isEmpty, let related = links.first(where: { $0.members.contains(key) }) else { return false }
        return related.members.contains { decisions[$0]?.phase == .active }
    }
    func closedProjects(_ inventory: Inventory) -> [ProjectInfo] {
        inventory.projects.filter { phase($0) == .closed && $0.manifest.blocker == nil }
    }
    private func authorizedProjects(_ manifests: [ProjectManifest]) -> Bool {
        guard let inventory, !manifests.isEmpty,
              Set(manifests.map(\.projectKey)).count == manifests.count else { return false }
        let selected = Set(manifests.map(\.projectKey))
        guard links.allSatisfy({ link in
            selected.isDisjoint(with: link.members) || selected.isSuperset(of: link.members)
        }) else { return false }
        return manifests.allSatisfy { manifest in
            guard let current = inventory.projects.first(where: { $0.id == manifest.projectKey }) else { return false }
            return phase(current) == .closed && current.manifest.blocker == nil && !manifest.entries.isEmpty &&
                roots.contains(manifest.workspace) && current.manifest.fingerprint == manifest.fingerprint &&
                current.manifest.entries.map(\.url) == manifest.entries.map(\.url)
        }
    }
    func reviewProjects(_ projects: [ProjectInfo]) {
        guard !locked, let inventory else { return }
        let manifests = projects.compactMap { project in
            inventory.projects.first(where: { $0.id == project.id && $0.manifest.fingerprint == project.manifest.fingerprint })?.manifest
        }
        guard manifests.count == projects.count, authorizedProjects(manifests) else {
            errorMessage = "只能删除已结单、范围明确且未变化的项目。请先核对项目状态。"
            return
        }
        confirmation = Confirmation(operation: .removeProjects(manifests))
    }
    /// Both entry points validate the entire selection before any restore.
    /// The stores repeat identity and no-overwrite checks at the time of the move.
    private func verifyRestore(_ chosen:[RecoveryBatch]) async throws {
        try ensureProject(!chosen.isEmpty && Set(chosen.map(\.id)).count == chosen.count,"没有可恢复的批次。")
        await readChatHistory()
        let live = Dictionary(uniqueKeysWithValues: chatBatches.map { ($0.id, $0) })
        try ensureProject(chosen.allSatisfy { live[$0.id] == $0 && roots.contains($0.workspace) },
                          "回收记录有变化，请刷新后重新选择。")
        for batch in chosen where batch.id.hasPrefix("recent:") { try await validateTrashReceipt(batch) }
        try await CleanupCheck.restore(chosen)
    }

    func reviewRestore(_ chosen:[RecoveryBatch]) {
        guard !locked, !chosen.isEmpty else { return }
        checkingRestore = true
        Task {
            defer { checkingRestore = false }
            do {
                try await verifyRestore(chosen)
                guard page == .recovery, confirmation == nil, tool == nil else { return }
                confirmation = Confirmation(operation:.restoreMany(chosen))
            } catch { errorMessage = error.localizedDescription }
        }
    }
    func refreshAllHistory() {
        Task { await readChatHistory() }
    }
    func refreshHistory() {
        Task { await readHistory() }
    }
    func readChatHistory() async {
        guard let projectStore else { return }
        await readHistory()
        let recent = await projectStore.recentTrashBatches()
        if self.projectStore === projectStore { recentTrash = recent }
    }
    func readHistory() async {
        guard let store, let projectStore, let retentionStore else { return }
        historyRevision &+= 1
        let revision = historyRevision
        async let fileResult = store.listWithIssues()
        async let projectResult = projectStore.listWithIssues()
        async let keptResult = retentionStore.listWithIssues()
        let (files, projects, kept) = await (fileResult, projectResult, keptResult)
        guard historyRevision == revision, self.store === store, self.projectStore === projectStore else { return }
        batches = (files.batches + projects.batches + kept.batches).sorted { $0.date > $1.date }
        historyIssues = Array(Set(files.issues + projects.issues + kept.issues)).sorted()
    }
    private var historyRevision: UInt64 = 0
    private func canMoveFiles(_ files: [SweepFile]) -> Bool {
        guard let inventory else { return false }
        let keys = Set(files.map(\.projectKey))
        let projects = inventory.projects.filter { keys.contains($0.id) }
        return keys.count == projects.count && projects.allSatisfy { phase($0) == .closed } &&
            orders.allSatisfy { row in row.link == nil || row.projects.allSatisfy { !keys.contains($0.id) } || phase(row) == .closed }
    }
    func review() {
        guard !locked, let inventory else { return }
        var choices: [CleanupChoice] = []
        for group in inventory.groups {
            for f in group.files where selected.contains(f.id) && !f.protected {
                guard let keeper = inventory.retain[f.id], keeper.id != f.id, keeper.workspace == f.workspace else { continue }
                choices.append(CleanupChoice(file: f, keeper: keeper, digest: group.digest))
            }
        }
        for f in inventory.caches where selected.contains(f.id) {
            choices.append(CleanupChoice(file: f, keeper: nil, digest: nil))
        }
        guard !choices.isEmpty else { return }
        guard canMoveFiles(choices.map(\.file)) else {
            let ids = Set(choices.map { $0.file.projectKey })
            let names = inventory.projects.filter { ids.contains($0.id) && phase($0) != .closed }.prefix(5).map(\.title)
            errorMessage = "所选文件包含未结单项目。请在「清理中心」的「项目清理」中确认。\n" + names.joined(separator: "、")
            return
        }
        confirmation = Confirmation(operation: .review(choices))
    }
    func perform(_ request: Confirmation, sendProjectsToTrash: Bool = false) {
        guard !busy, let queued = confirmation, request.id == queued.id else { return }
        _ = enqueue(queued, sendProjectsToTrash:sendProjectsToTrash, completion:nil)
    }

    // The caller supplies the exact immutable plan approved by the host. This
    // path shares the UI's final validation, busy gate, stores and reconciliation.
    func runChatOperation(_ operation: Operation, trash: Bool) async throws -> RecoveryOutcome {
        guard chatChecking, !working, !scanning, confirmation == nil, tool == nil,
              !designCache.working, designCache.review == nil else { throw ProjectFailure("应用正在处理其他任务") }
        return try await withCheckedThrowingContinuation { continuation in
            let accepted = enqueue(Confirmation(operation:operation), sendProjectsToTrash:trash) { continuation.resume(with:$0) }
            if !accepted { continuation.resume(throwing:ProjectFailure("项目、目录或清理范围已变化，请重新生成清单")) }
        }
    }
    private func enqueue(_ queued: Confirmation, sendProjectsToTrash: Bool,
                         completion: ((Result<RecoveryOutcome,Error>)->Void)?) -> Bool {
        guard !working, !scanning, let store, let projectStore, let retentionStore else { return false }
        if case .removeProjects(let items) = queued.operation, !authorizedProjects(items) {
            confirmation = nil
            errorMessage = "项目状态发生变化，请重新核对。"
            return false
        }
        if case .retain(let plans) = queued.operation,
           plans.isEmpty || !plans.allSatisfy({ plan in
               inventory?.projects.contains(where: { $0.id == plan.manifest.projectKey &&
                   phase($0) == .closed && $0.manifest.fingerprint == plan.manifest.fingerprint }) == true
           }) {
            confirmation = nil
            errorMessage = "状态或留存清单已改变，请重新核对。"
            return false
        }
        if case .review(let items) = queued.operation, !canMoveFiles(items.map(\.file)) {
            confirmation = nil
            errorMessage = "所选文件包含未结单项目，已停止操作。"
            return false
        }
        let recoverySelection: [RecoveryBatch]?
        switch queued.operation {
        case .trash(let chosen), .restoreMany(let chosen): recoverySelection = chosen
        default: recoverySelection = nil
        }
        if let chosen = recoverySelection {
            let known: [RecoveryBatch]
            if case .restoreMany = queued.operation { known = chatBatches } else { known = batches }
            let current = Dictionary(uniqueKeysWithValues: known.map { ($0.id, $0) })
            guard !chosen.isEmpty, Set(chosen.map(\.id)).count == chosen.count,
                  chosen.allSatisfy({ current[$0.id] == $0 && roots.contains($0.workspace) }) else {
                confirmation = nil
                errorMessage = "回收记录有变化，请刷新后重新选择。"
                return false
            }
        }
        // A still-running restore refresh must not republish paths removed by
        // this operation. Restart that refresh against the final disk state.
        let refreshOwed = restorationScan != nil
        if refreshOwed { stopRestoreRefresh() }
        confirmation = nil
        working = true
        lastNotice = nil
        dismissMessage()
        syncPet()
        Task {
            defer {
                working = false
                if let root { disk = DiskInfo(root) }
                syncPet()
                registryIfRunning()
                refreshAllHistory()
                if refreshOwed && restorationScan == nil { refreshAfterRestore() }
            }
            do {
                let outcome: RecoveryOutcome
                let action: String
                if bridgeEnabled {
                    let candidates: [SweepFile]
                    switch queued.operation {
                    case .retain(let plans): candidates = plans.flatMap(\.remove)
                    case .review(let choices): candidates = choices.map(\.file)
                    default: candidates = []
                    }
                    try await Task.detached(priority:.userInitiated) { try AgentBridge.recheck(candidates) }.value
                }
                switch queued.operation {
                case .retain(let plans):
                    outcome = await retentionStore.collect(plans)
                    action = "已隔离过程文件"

                case .removeProjects(let manifests):
                    if sendProjectsToTrash {
                        outcome = await projectStore.sendToTrash(manifests)
                        action = "已移到系统废纸篓"
                    } else {
                        outcome = await projectStore.collect(manifests)
                        action = "已隔离"
                    }

                case .review(let choices): outcome = try await store.collect(choices); action = "已隔离"
                case .restore(let batch):
                    if batch.id.hasPrefix("retain:") { outcome = await retentionStore.restore(batch.id) }
                    else if batch.id.hasPrefix("project:") { outcome = await projectStore.restore(batch.id) }
                    else { outcome = try await store.restore(batch.id) }
                    action = "已恢复"
                case .restoreMany(let requested):
                    if completion == nil { try await verifyRestore(requested) }
                    var restored = 0, errors = [String]()
                    for batch in requested {
                        do {
                            let result: RecoveryOutcome
                            if batch.id.hasPrefix("recent:") { result = await projectStore.restoreRecentTrash(batch) }
                            else if batch.id.hasPrefix("retain:") { result = await retentionStore.restore(batch.id) }
                            else if batch.id.hasPrefix("project:") { result = await projectStore.restore(batch.id) }
                            else { result = try await store.restore(batch.id) }
                            if result.completed > 0 { restored += 1 }
                            errors += result.issues
                        } catch { errors.append(error.localizedDescription) }
                    }
                    outcome = RecoveryOutcome(completed:restored,issues:errors)
                    action = "已恢复"
                case .trash(let selectedBatches):
                    var done = Set<String>()
                    var issues: [String] = []
                    for batch in selectedBatches {
                        let result: RecoveryOutcome
                        do {
                            if batch.id.hasPrefix("retain:") { result = await retentionStore.trash(batch.id) }
                            else if batch.id.hasPrefix("project:") { result = await projectStore.trash(batch.id) }
                            else { result = try await store.trash(batch.id) }
                        } catch {
                            issues.append("\(Locations.label(batch.workspace)) · \(error.localizedDescription)")
                            continue
                        }
                        if result.completed > 0 { done.insert(batch.id) }
                        issues += result.issues.map { "\(Locations.label(batch.workspace)) · \($0)" }
                    }
                    batches.removeAll { done.contains($0.id) }
                    outcome = RecoveryOutcome(completed: done.count, issues: issues)
                    action = "已移入系统废纸篓"
                }
                // Stay on the user's current page, including if they navigated during the operation.
                if outcome.completed > 0 || !outcome.issues.isEmpty { forgetOverview() }
                await reconcile(queued.operation, outcome: outcome)
                if outcome.completed > 0 {
                    switch queued.operation {
                    case .review, .retain: showMessage("\(action) \(outcome.completed) 项", history: true)
                    case .removeProjects: showMessage("\(action) \(outcome.completed) 个项目来源", history: !sendProjectsToTrash)
                    case .trash, .restoreMany: showMessage("\(action) \(outcome.completed) 批", history: false)
                    case .restore: showMessage("\(action) \(outcome.completed) 项", history: false)
                    }
                }
                if !outcome.issues.isEmpty && completion == nil {
                    errorMessage = "有 \(outcome.issues.count) 项需要核对。\n" + outcome.issues.prefix(5).joined(separator: "\n")
                }
                completion?(.success(outcome))
            } catch {
                if let completion { completion(.failure(error)) }
                else { errorMessage = error.localizedDescription }
            }
        }
        return true
    }

    func runChatCache(_ items:[DesignCacheFile], engine:DesignCacheEngine) async throws -> RecoveryOutcome {
        guard chatChecking, !scanning, !working, !designCache.working, designCache.review == nil,
              !items.isEmpty else { throw ProjectFailure("软件缓存状态已变化") }
        working = true
        syncPet()
        defer {
            working = false
            syncPet()
            disk = DiskInfo(root ?? Self.NSHomeDirectoryURL)
            designCache.refresh()
        }
        let result = await Task.detached(priority:.userInitiated) { engine.remove(items) }.value
        showMessage("已移入系统废纸篓 \(result.done) 项缓存",history:false)
        return RecoveryOutcome(completed: result.done, issues:result.errors)
    }
}

extension Workspace {
    func phase(_ row: OrderRow) -> ProjectPhase {
        let states = row.projects.map { phase($0) }
        if states.contains(.active) { return .active }
        return row.missing == 0 && states.allSatisfy { $0 == .closed } ? .closed : .pending
    }
    func setPhase(_ stage: ProjectPhase, for row: OrderRow) {
        guard !locked, row.missing == 0, let current = orders.first(where: { $0.id == row.id }),
              current.projects.map(\.id) == row.projects.map(\.id) else { return }
        for item in row.projects { setPhase(stage,for:item) }
        if stage != .closed { markedProjects.remove(row.id) }
    }
    private func saveLinks() {
        chat.invalidate()
        markedProjects = []
        if let inventory { orders = OrderRow.rows(inventory,links:links) }
        prefs.set(try? JSONEncoder().encode(links), forKey:"orders")
        persistDecisions()
        projectFilter = nil
        project = nil
        keyword = ""
    }
    func linkProjects(name: String, ids: Set<String>, editing: UUID? = nil) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, let inventory, ids.count > 1, !name.isEmpty, name.count <= 120,
              !links.contains(where: { $0.id != editing && (!ids.isDisjoint(with:$0.members) || $0.name == name) }),
              inventory.projects.filter({ ids.contains($0.id) && $0.manifest.blocker == nil }).count == ids.count else { return false }
        let former = links.first { $0.id == editing }
        if editing != nil && former == nil { return false }
        let affected = ids.union(former?.members ?? [])
        for key in affected where decisions[key]?.phase == .closed { decisions.removeValue(forKey:key) }
        links.removeAll { $0.id == editing }
        links.append(OrderLink(id: editing ?? UUID(), name:name, members:ids.sorted()))
        saveLinks()
        return true
    }
    func unlink(_ id: UUID) {
        guard !busy, let link = links.first(where: { $0.id == id }) else { return }
        for key in link.members where decisions[key]?.phase == .closed { decisions.removeValue(forKey:key) }
        links.removeAll { $0.id == id }
        saveLinks()
    }
    func beginRetention(_ projects: [ProjectInfo]) {
        guard !locked, authorizedProjects(projects.map(\.manifest)) else {
            errorMessage = "请先确认订单所有来源均已结单，并核对文件是否可处理。"
            return
        }
        tool = .retention(projects)
    }
    func commitRetention(_ plans: [RetentionPlan]) {
        guard case .retention(let projects) = tool, !plans.isEmpty, !busy,
              authorizedProjects(projects.map(\.manifest)),
              Set(plans.map { $0.manifest.projectKey }) == Set(projects.map(\.id)) else { return }
        tool = nil
        let request = Confirmation(operation:.retain(plans))
        confirmation = request
        perform(request)
    }
    func acceptDrop(_ urls: [URL]) {
        guard !locked else { warn("有任务正在进行，完成后请再拖入。",page:page); return }
        let canonical = urls.compactMap { WorkspaceScanner.canonicalRoot($0) }
        guard !urls.isEmpty, canonical.count == urls.count, canonical.allSatisfy(Self.allowed) else {
            errorMessage = "请拖入可访问的具体项目文件夹，避开系统目录、回收区、链接和应用。"
            if robot != nil { show() }
            return
        }
        let roots = Locations.unique(canonical)
        if robot != nil { show() }
        tool = .dropped(roots)
        syncPet()
    }
    func finishTool() { syncPet() }
    func openNotice() {
        let page = lastNotice == nil ? Page.home : noticePage
        lastNotice = nil
        monitorNotice = nil
        show(page)
        syncPet()
    }
    func warn(_ text: String, page: Page) {
        monitorNotice = text
        noticePage = page
        lastNotice = text
        syncPet()
        guard notifications, Bundle.main.bundleURL.pathExtension == "app", !NSApp.isActive else { return }
        let content = UNMutableNotificationContent()
        content.title = "扫地机器人"
        content.body = text
        content.userInfo = ["page":page.rawValue]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier:page.rawValue,content:content,trigger:nil)) { error in
            if let error { Task { @MainActor in self.errorMessage = error.localizedDescription } }
        }
    }
}

extension Workspace {
    private func registryIfRunning() {
        if bridgeEnabled { registry.refresh(); publishStatus() }
        artwork.refresh(roots: roots.filter { !unavailableRoots.contains($0) })
    }

    func dismissMessage() {
        dismissResult?.cancel()
        message = nil
        offersHistory = false
    }

    private func showMessage(_ text: String, history: Bool) {
        dismissResult?.cancel()
        offersHistory = history
        message = text
        dismissResult = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            self?.message = nil
            self?.offersHistory = false
        }
    }

    private func replaceResults(_ new: Inventory) {
        chat.invalidate()
        // A replacement at the same path must not inherit a previous checkbox.
        let old = inventory
        let preserved = selected.filter { key in
            guard let current = new.byPath[key], let past = old?.byPath[key] else { return false }
            return past == current
        }
        let rows = OrderRow.rows(new,links:links)
        inventory = new
        orders = rows
        resetChangedProjects(new)
        if preserved != selected { selected = preserved }
        let allowed = Set(rows.filter { phase($0) == .closed && $0.reason == nil }.map(\.id))
        if !markedProjects.isSubset(of: allowed) { markedProjects.formIntersection(allowed) }
    }

    private func reconcile(_ action: Operation, outcome: RecoveryOutcome) async {
        guard let old = inventory else { return }
        let candidates: [SweepFile]
        switch action {
        case .review(let choices): candidates = choices.map(\.file)
        case .retain(let groups): candidates = groups.flatMap(\.remove)
        case .removeProjects(let manifests):
            let keys = Set(manifests.map(\.projectKey))
            candidates = old.projects.filter { keys.contains($0.id) }.flatMap(\.files)
        case .restore, .restoreMany:
            if outcome.completed > 0 { refreshAfterRestore() }
            return
        case .trash: return
        }
        // Even a failed move to the system Trash can leave a recoverable quarantine.
        // Reconcile only the requested paths, never infer success from a total.
        let update = await Task.detached(priority:.userInitiated) {
            old.checkingMovedItems(candidates)
        }.value
        guard let update else { return }
        if case .removeProjects(let items) = action {
            let remaining = Set(update.projects.map(\.id))
            for entry in items where !remaining.contains(entry.projectKey) {
                decisions.removeValue(forKey:entry.projectKey)
            }
            persistDecisions()
        }
        replaceResults(update)
    }

    private func stopRestoreRefresh() {
        restorationScan?.cancel()
        restorationScan = nil
        restorationID = UUID()
    }

    // A restore can introduce previously unknown duplicates. Refresh in the background
    // without blocking the next batch, navigating, or issuing another "cleanup" alert.
    private func refreshAfterRestore() {
        stopRestoreRefresh()
        let version = restorationID
        let scope = roots
        let available = roots.filter { !unavailableRoots.contains($0) }
        let minimum = inventory?.minimum ?? Int64(minimumMB)*1_000_000
        let useRegistry = bridgeEnabled
        restorationScan = Task { [weak self] in
            defer { if self?.restorationID == version { self?.restorationScan = nil } }
            do {
                let result = try await WorkspaceScanner.scan(roots:available,minimumBytes:minimum) { _,_ in }
                try Task.checkCancellation()
                let fresh = try await Task.detached(priority:.utility) {
                    let records = useRegistry ? try RegistryModel.snapshot(at:AgentBridge.directory) : []
                    return Inventory(AgentBridge.enriched(result,using:records),minimum:minimum)
                }.value
                while self?.locked == true {
                    try await Task.sleep(for: .milliseconds(140))
                }
                guard let self, !Task.isCancelled, self.restorationID == version, self.roots == scope else { return }
                self.replaceResults(fresh)
            } catch {
                if let self, !Task.isCancelled, self.restorationID == version {
                    self.errorMessage = "文件已恢复，但未能刷新列表。请重新扫描。"
                }
            }
        }
    }
}
