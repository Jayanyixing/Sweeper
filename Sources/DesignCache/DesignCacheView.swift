import SwiftUI
import AppKit

private func cacheSize(_ size: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: size, countStyle: .decimal)
}

struct CacheReview: Identifiable {
    let id = UUID()
    let items: [DesignCacheFile]
    var bytes: Int64 { items.reduce(0) { $0 + $1.stamp.allocated } }
}

@MainActor
final class DesignCacheModel: ObservableObject {
    @Published var product: DesignProduct? { didSet { if product != oldValue { selected = [] } } }
    var shown: [DesignCacheFile] { report.files.filter { product == nil || $0.rule.product == product } }
    var onAlert: ((String) -> Void)?
    @Published private(set) var working = false
    @Published private(set) var loading = false
    @Published private(set) var report = DesignCacheReport()
    @Published private(set) var selected = Set<String>()
    @Published private(set) var updated: Date?
    @Published var review: CacheReview?
    @Published var message: String?
    private var monitor: Task<Void, Never>?
    private var alarm = ScratchAlarm()
    private var pendingRefresh = false
    private var fullScan = false
    var hasFullReport: Bool { fullScan }
    private(set) var fullReportTime: Date?
    var chosen: [DesignCacheFile] {
        report.files.filter { selected.contains($0.id) && report.permitted($0) }
    }
    var monitorOnly: Bool { report.activity.running.contains(.photoshop) || report.activity.unavailable }

    init() {}
    deinit { monitor?.cancel() }

    func startMonitoring() {
        guard monitor == nil else { return }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                self?.load(scratchOnly: true)
                do { try await Task.sleep(for: .seconds(90)) } catch { return }
            }
        }
    }
    func refresh() { load(scratchOnly: false) }

    private func load(scratchOnly: Bool) {
        guard !working else { return }
        if loading {
            if !scratchOnly { pendingRefresh = true }
            return
        }
        loading = true
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) { () -> DesignCacheReport? in
                guard let paths = CacheLocations.current() else { return nil }
                return DesignCacheEngine(locations: paths).scan(scratchOnly: scratchOnly)
            }.value
            guard let self else { return }
            loading = false
            if var result {
                if scratchOnly && fullScan {
                    result.files += report.files.filter { $0.rule.kind != .scratch }
                }
                if !scratchOnly { fullScan = true; fullReportTime = Date() }
                let old = Dictionary(uniqueKeysWithValues: chosen.map { ($0.id, $0) })
                selected = Set(result.files.filter { old[$0.id] == $0 && result.permitted($0) }.map(\.id))
                report = result
                updated = Date()
                let complete = !(result.activity.unavailable || result.activity.partial || result.missed > 0)
                if alarm.check(result.scratchBytes, complete: complete) {
                    onAlert?("Photoshop 暂存已占用约 " + cacheSize(result.scratchBytes) + "。请先保存文档，退出 Photoshop 后再核对。")
                }
            } else {
                report.activity.unavailable = true
                selected = []
                if !scratchOnly { message = "无法访问当前用户的暂存目录。" }
            }
            if pendingRefresh { pendingRefresh = false; refresh() }
        }
    }

    func toggle(_ entry: DesignCacheFile, to state: Bool) {
        guard !working, review == nil, report.permitted(entry) else { return }
        let group = entry.database ? report.files.filter { $0.rule == entry.rule && $0.database } : [entry]
        if state { selected.formUnion(group.map(\.id)) } else { selected.subtract(group.map(\.id)) }
    }
    func selectShown() {
        guard !working, !loading else { return }
        selected = Set(shown.filter { report.permitted($0) }.map(\.id))
    }
    func clear() { selected = [] }
    func prepare() {
        let list = chosen
        guard !working, !loading, !list.isEmpty else { return }
        review = CacheReview(items: list)
    }

    func confirm(_ request: CacheReview) {
        guard !working, !loading, review?.id == request.id, !request.items.isEmpty else { return }
        review = nil
        guard request.items == chosen else {
            message = "软件状态或所选文件已变化，请重新核对。"
            return
        }
        working = true
        selected = []
        Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) { () -> (Int, [String]) in
                guard let paths = CacheLocations.current() else { return (0, ["无法确认缓存位置"]) }
                return DesignCacheEngine(locations: paths).remove(request.items)
            }.value
            guard let self else { return }
            working = false
            message = "已将 \(outcome.0) 项移到系统废纸篓。" +
                (outcome.1.isEmpty ? "" : "\n未处理 \(outcome.1.count) 项。\n" + outcome.1.prefix(4).joined(separator: "\n"))
            refresh()
        }
    }
}

struct DesignCacheView: View {
    @ObservedObject var model: DesignCacheModel
    private var motion = SweepMotion()
    var body: some View {
        VStack(spacing: 0) {
            header.padding(.horizontal, 22).padding(.vertical, 14)
            Divider()
            if model.shown.isEmpty {
                ContentUnavailableView {
                    Label(model.loading ? "正在核对缓存" : "没有可列出的缓存", systemImage: "externaldrive")
                } description: {
                    Text("仅列出能确认用途的文件。自动恢复、备份与原件始终保留。")
                }.frame(minHeight: 0, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.shown) { entry in
                            row(entry)
                            Divider().padding(.leading, 36)
                        }
                    }.padding(.horizontal, 20)
                }.rememberScroll(key: "software/" + (model.product?.rawValue ?? "all"))
                .frame(minHeight: 0, maxHeight: .infinity).id(model.product).transition(motion.detail)
            }
            Divider()
            footer.padding(.horizontal, 20).padding(.vertical, 13).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(motion.move, value:model.product)
        .animation(motion.response,value:model.working)
        .onAppear { model.refresh() }
        .sheet(item: $model.review) { request in
            VStack(alignment: .leading, spacing: 14) {
                Text("核对缓存清单").font(SweeperType.title)
                Text("共 \(request.items.count) 项，已分配 \(cacheSize(request.bytes))。移到系统废纸篓后，可从那里放回。")
                    .foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(request.items) { entry in
                            Text(entry.rule.product.rawValue + "  " + entry.rule.kind.rawValue + "  " + cacheSize(entry.stamp.allocated))
                                .font(SweeperType.medium)
                            Text(entry.url.path).foregroundStyle(.secondary).textSelection(.enabled)
                            Divider()
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Spacer()
                    Button("取消") { model.review = nil }.keyboardShortcut(.cancelAction)
                    Button("移到系统废纸篓", role: .destructive) { model.confirm(request) }
                        .buttonStyle(.glassProminent).disabled(model.working || model.loading || model.chosen != request.items)
                }
            }.padding(24).frame(width: 540, height: 430).font(SweeperType.body)
        }
        .alert("设计软件缓存", isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })) {
            Button("好") { model.message = nil }
        } message: { Text(model.message ?? "") }
    }

    private var header: some View {
        let r = model.report
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Label("Photoshop 暂存", systemImage: "internaldrive").font(SweeperType.title)
                Text(cacheSize(r.scratchBytes)).font(SweeperType.title).monospacedDigit()
                    .foregroundStyle(r.scratchBytes > 10_000_000_000 ? Color.orange : Color.primary)
                Spacer()
                if model.loading { ProgressView().controlSize(.small) }
                GlassRow {
                    Button("刷新缓存", systemImage: "arrow.clockwise") { model.refresh() }
                        .disabled(model.working || model.loading)
                    Button("选中可清理项") { model.selectShown() }
                        .disabled(!model.shown.contains(where: { r.permitted($0) }) || model.loading || model.working)
                }.buttonStyle(SweepGlass())
            }
            let visible = model.shown
            Text("已识别 \(visible.count) 项，\(cacheSize(visible.reduce(0) { $0 + $1.stamp.allocated }))")
                .monospacedDigit()
            if r.activity.unavailable {
                Label("无法核实软件状态，暂时只监控。", systemImage: "lock.fill").foregroundStyle(.orange)
            } else if model.monitorOnly {
                Label("Photoshop 正在运行。请先保存文档并退出，再刷新缓存。", systemImage: "lock.fill")
                    .foregroundStyle(.secondary)
            } else {
                Text("每 90 秒检查一次，超过 10 GB 时提醒。").foregroundStyle(.secondary)
            }
            if !r.activity.anonymous.isEmpty {
                Text("其中约 \(cacheSize(r.activity.anonymous.values.reduce(0, +))) 来自已删除但仍被 Photoshop 占用的文件，退出后由系统释放。")
                    .foregroundStyle(.secondary)
            }
            if r.missed > 0 || r.activity.partial {
                Text("部分位置或打开的文件无法核实，显示的占用量可能偏低。").foregroundStyle(.orange)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ entry: DesignCacheFile) -> some View {
        let allowed = model.report.permitted(entry)
        return HStack(spacing: 12) {
            Toggle(entry.url.lastPathComponent, isOn: Binding(
                get: { model.selected.contains(entry.id) }, set: { model.toggle(entry, to: $0) }
            )).toggleStyle(.checkbox).labelsHidden().disabled(!allowed || model.working || model.loading)
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.url.lastPathComponent).font(SweeperType.medium)
                Text(entry.rule.product.rawValue + "  " + entry.rule.kind.rawValue + (entry.database ? "  整组勾选" : ""))
                    .foregroundStyle(.secondary)
                Text(entry.url.deletingLastPathComponent().path).font(SweeperType.secondary).foregroundStyle(.secondary)
            }.lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            if !allowed { Label("仅监控", systemImage: "lock").foregroundStyle(.secondary).fixedSize() }
            Text(cacheSize(entry.stamp.allocated)).monospacedDigit().fixedSize()
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([entry.url])
            } label: { Image(systemName: "folder") }.buttonStyle(.plain).help("在访达中显示")
        }.padding(.vertical, 12).padding(.horizontal,8)
            .background(model.selected.contains(entry.id) ? Color.accentColor.opacity(0.09) : .clear, in:.rect(cornerRadius:12))
            .animation(motion.response,value:model.selected.contains(entry.id))
            .help(entry.url.path)
    }

    private var footer: some View {
        let selected = model.chosen
        return HStack(spacing: 12) {
            if model.working {
                ProgressView().controlSize(.small)
                Text("正在复核并移至废纸篓…")
            } else if selected.isEmpty {
                Text("仅处理手动勾选的缓存，不清理自动恢复文件。").foregroundStyle(.secondary)
            } else {
                Text("已选 \(selected.count) 项，\(cacheSize(selected.reduce(0) { $0 + $1.stamp.allocated }))")
                Button("清空") { model.clear() }.buttonStyle(.plain)
            }
            Spacer(minLength: 0)
            Button("核对清单…") { model.prepare() }.buttonStyle(.glassProminent)
                .disabled(selected.isEmpty || model.working || model.loading)
        }
    }
}
