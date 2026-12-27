import SwiftUI

struct HistoryView: View {
    @ObservedObject var model: Workspace
    @ObservedObject private var selection: HistorySelection

    init(model: Workspace) {
        self.model = model
        selection = model.historySelection
    }

    var body: some View {
        let batches = model.chatBatches
        let rows = selection.filter.rows(in: batches)
        let chosen = HistorySummary(batches: rows.map(\.batch).filter(selection.isChecked))
        VStack(alignment: .leading, spacing: 12) {
            header(total: batches.count)
            if !batches.isEmpty || selection.filter != HistoryFilter() {
                filters(rows, selected: chosen.batches.count)
            }
            if rows.isEmpty && model.historyIssues.isEmpty {
                empty
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(model.historyIssues, id: \.self) { issue in
                            Label(issue, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true).padding(.vertical, 6)
                        }
                        if rows.isEmpty { empty }
                        ForEach(rows) { row in
                            record(row)
                            if selection.expanded.contains(row.id) {
                                ForEach(HistoryLine.paths(row.batch)) { line in
                                    ReviewPath(path: line.text)
                                        .padding(.leading, 32).padding(.vertical, 4)
                                }
                            }
                            Divider()
                        }
                    }
                }.rememberScroll(model, key: "history")
            }
            if !chosen.batches.isEmpty { actions(chosen) }
        }
        .padding(.horizontal, 22).padding(.vertical, 16)
        .onChange(of: rows, initial: true) { _, visible in
            selection.reconcile(rows: visible, batches: batches)
        }
    }

    private func header(total: Int) -> some View {
        let vault = HistorySummary(batches: model.batches)
        let receipts = total - vault.batches.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("已隔离 \(vault.batches.count) 批 · \(sizeText(vault.bytes))")
                    .font(SweeperType.title).monospacedDigit()
                if receipts > 0 {
                    Label("废纸篓 \(receipts) 批", systemImage: "trash")
                        .font(SweeperType.medium).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if model.checkingRestore {
                    ProgressView().controlSize(.small)
                    Text("正在核对原位置…").foregroundStyle(.secondary)
                } else {
                    Button("刷新", systemImage: "arrow.clockwise") { model.refreshAllHistory() }
                        .disabled(model.locked)
                }
            }
            Text("隔离仍占用磁盘空间。系统废纸篓中仅显示本次运行可恢复的整单。")
                .font(SweeperType.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func filters(_ rows: [HistoryRow], selected: Int) -> some View {
        let all = !rows.isEmpty && rows.count == selected
        return HStack(spacing: 10) {
            ProjectSearch(text: $selection.filter.query, prompt: "搜索工作区、名称或路径")
            Picker("批次类型", selection: $selection.filter.kind) {
                Text("全部类型").tag(HistoryKind?.none)
                ForEach(HistoryKind.allCases, id: \.self) { kind in Text(kind.rawValue).tag(Optional(kind)) }
            }.labelsHidden().fixedSize()
            Picker("当前位置", selection: $selection.filter.location) {
                Text("全部位置").tag(HistoryLocation?.none)
                ForEach(HistoryLocation.allCases, id: \.self) { location in Text(location.rawValue).tag(Optional(location)) }
            }.labelsHidden().fixedSize()
            Button(all ? "取消全选" : "全选 \(rows.count) 批") {
                selection.setAll(!all, rows: rows)
            }.fixedSize().disabled(rows.isEmpty)
        }.disabled(model.locked)
    }

    @ViewBuilder private var empty: some View {
        if selection.filter != HistoryFilter() {
            ContentUnavailableView {
                Label("没有匹配的批次", systemImage: "magnifyingglass")
            } actions: {
                Button("清除筛选") { selection.filter = HistoryFilter() }.disabled(model.locked)
            }
        } else if model.historyIssues.isEmpty {
            ContentUnavailableView("没有可恢复的批次", systemImage: "tray",
                description: Text("启用工作区后，可在这里查看隔离记录并恢复到原位置。"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func record(_ row: HistoryRow) -> some View {
        let batch = row.batch
        let expanded = selection.expanded.contains(row.id)
        let description = batch.historyLabel + "，" + batch.timestamp + "，" + row.preview
        return HStack(alignment: .top, spacing: 10) {
            Toggle("选择批次", isOn: Binding(
                get: { selection.isChecked(batch) },
                set: { selection.setChecked($0, for: batch) }
            )).toggleStyle(.checkbox).labelsHidden().disabled(model.locked)
                .accessibilityLabel("选择批次，" + description)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Label(batch.historyLabel, systemImage: batch.historyLocation == .trash ? "trash" : "tray")
                        .font(SweeperType.heading)
                    Text(batch.timestamp).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Text("\(batch.count.formatted()) 个文件 · \(sizeText(batch.bytes))")
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                if !expanded { ReviewPath(path: row.preview) }
                HStack(spacing: 12) {
                    if batch.paths.count > 1 {
                        Button(expanded ? "收起路径" : "展开全部 \(batch.paths.count) 条路径",
                               systemImage: expanded ? "chevron.down" : "chevron.right") {
                            if expanded { selection.expanded.remove(row.id) }
                            else { selection.expanded.insert(row.id) }
                        }.buttonStyle(.plain).foregroundStyle(Color.accentColor)
                    }
                    Spacer(minLength: 0)
                    if batch.historyLocation == .vault {
                        Button("移入系统废纸篓…", role: .destructive) { reviewTrash([batch]) }
                            .accessibilityLabel("将此批次移入系统废纸篓，" + description)
                    }
                    Button("恢复…") { model.reviewRestore([batch]) }
                        .accessibilityLabel("恢复此批次，" + description)
                }.disabled(model.locked)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 12)
        .background(selection.isChecked(batch) ? Color.accentColor.opacity(0.08) : .clear,
                    in: RoundedRectangle(cornerRadius: 10))
    }

    private func actions(_ chosen: HistorySummary) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("已选 " + chosen.text).monospacedDigit().fixedSize(horizontal: false, vertical: true)
                if !chosen.canTrash {
                    Text("含废纸篓记录，只能恢复").font(SweeperType.secondary).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            GlassRow {
                Button("取消选择") { selection.clearSelection() }.buttonStyle(.plain)
                if chosen.canTrash {
                    Button("移入系统废纸篓…", role: .destructive) { reviewTrash(chosen.batches) }
                        .buttonStyle(.glass)
                }
                Button("恢复所选…") { model.reviewRestore(chosen.batches) }.buttonStyle(.glassProminent)
            }
        }
        .disabled(model.locked).padding(.top, 10).overlay(alignment: .top) { Divider() }
    }

    private func reviewTrash(_ batches: [RecoveryBatch]) {
        guard !model.locked, HistorySummary(batches: batches).canTrash else { return }
        model.confirmation = Confirmation(operation: .trash(batches))
    }
}

private struct ReviewPath: View {
    let path: String
    var icon: String? = nil
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let icon { Image(systemName: icon).accessibilityHidden(true) }
            Text(verbatim: path).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }.font(SweeperType.secondary)
    }
}

struct ReviewSheet: View {
    @ObservedObject var model: Workspace
    let request: Confirmation

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch request.operation {
            case .retain:
                ProgressView("正在核对保留清单…")
            case .removeProjects(let items):
                projects(items)
            case .review(let choices):
                files(choices)
            case .restoreMany(let batches):
                recovery(HistorySummary(batches: batches), trash: false)
            case .restore(let batch):
                recovery(HistorySummary(batches: [batch]), trash: false)
            case .trash(let batches):
                recovery(HistorySummary(batches: batches), trash: true)
            }
        }
        .padding(24)
        .frame(minWidth: 540, idealWidth: 628, maxWidth: 820,
               minHeight: 406, idealHeight: 486, maxHeight: 680)
    }

    private func projects(_ items: [ProjectManifest]) -> some View {
        let orders = RemovalOrder.group(items, by: model.orders)
        let count = items.reduce(0) { $0 + $1.count }
        let bytes = items.reduce(Int64(0)) { $0 + $1.bytes }
        let merged = orders.filter { $0.sources.count > 1 }.count
        let apps = items.reduce(0) { $0 + $1.embeddedApps.count }
        let repositories = items.reduce(0) { $0 + ($1.repositoryPaths?.count ?? 0) }
        var scope = "\(items.count) 个来源"
        if merged > 0 { scope += "（含 \(merged) 个合并订单）" }
        scope += "，\(count.formatted()) 个文件，共 \(sizeText(bytes))"
        if apps > 0 { scope += " · \(apps) 个内嵌应用" }
        if repositories > 0 { scope += " · \(repositories) 个版本库" }
        return Group {
            heading("整单移走 \(orders.count) 个已结单项目？", summary: scope)
            warning("将移走所列路径下的全部内容，包括客户原件、PSD 源文件、终稿、依赖和隐藏文件。要保留交付件，请取消后选择「仅留终稿」。")
            List {
                ForEach(orders) { order in
                    if order.sources.count > 1 {
                        Text(verbatim: "\(order.name) · \(order.sources.count) 个来源")
                            .font(SweeperType.heading).foregroundStyle(Color.accentColor)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                    ForEach(order.sources, id: \.projectKey) { item in
                        source(item).padding(.leading, order.sources.count > 1 ? 12 : 0)
                    }
                }
            }
            footnote("仅隔离可从「回收记录」恢复。移入系统废纸篓后，只有本次运行中仍可核验的整单能在应用内恢复。")
            HStack {
                cancel
                Spacer()
                Button("仅隔离") { model.perform(request) }
                Button("移入系统废纸篓", role: .destructive) { model.perform(request, sendProjectsToTrash: true) }
            }.controlSize(.large)
        }
    }

    private func source(_ item: ProjectManifest) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: item.title).font(SweeperType.heading).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Text("\(item.count.formatted()) 个文件 · \(sizeText(item.bytes))").monospacedDigit().fixedSize()
            }
            ForEach(item.entries, id: \.url) { entry in
                ReviewPath(path: entry.url.path, icon: entry.isDirectory ? "folder" : "doc")
            }
            ForEach(item.repositoryPaths ?? [], id: \.self) { path in
                ReviewPath(path: "包含版本库  " + item.workspace.path + "/" + path, icon: "arrow.triangle.branch")
                    .foregroundStyle(.orange)
            }
            ForEach(item.embeddedApps, id: \.self) { path in
                ReviewPath(path: "包含应用  " + item.workspace.path + "/" + path, icon: "app.badge")
                    .foregroundStyle(.orange)
            }
        }.padding(.vertical, 6)
    }

    private func files(_ choices: [CleanupChoice]) -> some View {
        let bytes = choices.reduce(Int64(0)) { $0 + $1.file.bytes }
        return Group {
            heading("核对隔离清单", summary: "\(choices.count.formatted()) 个文件，共 \(sizeText(bytes))")
            footnote("所选文件将移入工作区内的隔离目录，原路径的引用可能失效。可从「回收记录」恢复。")
            List(choices, id: \.file.id) { choice in
                VStack(alignment: .leading, spacing: 6) {
                    ReviewPath(path: choice.file.url.path, icon: "doc")
                    if let keeper = choice.keeper {
                        ReviewPath(path: "保留  " + keeper.url.path, icon: "checkmark.circle").foregroundStyle(.secondary)
                    } else { Text("项目缓存").foregroundStyle(.secondary) }
                }.padding(.vertical, 5)
            }
            controls("确认隔离")
        }
    }

    private func recovery(_ summary: HistorySummary, trash: Bool) -> some View {
        let includesProjects = summary.batches.contains { $0.historyKind == .project }
        return Group {
            heading(trash ? "移入系统废纸篓？" : "恢复到原位置？", summary: summary.text)
            if trash {
                if !summary.canTrash {
                    warning("所选批次含已移入废纸篓的内容。请取消后重新选择隔离区中的批次。")
                } else if includesProjects {
                    warning("整单内的原件、PSD 源文件和终稿也会移入系统废纸篓。只有本次运行中仍可核验的整单能在应用内恢复。")
                } else {
                    warning("所选批次将连同清单移入系统废纸篓，之后只能通过访达找回。")
                }
                footnote("以下是文件的原位置。清空系统废纸篓才可能释放空间。")
            } else {
                footnote("恢复前会核对原目录和同名冲突。现有文件和文件夹不会被覆盖。")
            }
            List(summary.lines) { line in
                if line.isHeading {
                    Text(verbatim:line.text).font(SweeperType.heading).fixedSize(horizontal:false,vertical:true)
                } else {
                    ReviewPath(path:line.text).padding(.vertical,3)
                }
            }
            controls(trash ? "移入系统废纸篓" : "确认恢复", destructive: trash,
                     enabled: trash ? summary.canTrash : !summary.batches.isEmpty)
        }
    }

    private func heading(_ title: String, summary: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(SweeperType.title)
            Text(summary).font(SweeperType.medium).monospacedDigit().fixedSize(horizontal: false, vertical: true)
        }
    }

    private func footnote(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func warning(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                .accessibilityLabel("注意")
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var cancel: some View {
        Button("取消") { model.confirmation = nil }.keyboardShortcut(.cancelAction)
    }

    private func controls(_ label: String, destructive: Bool = false, enabled: Bool = true) -> some View {
        HStack(spacing: 10) {
            if model.checkingRestore {
                ProgressView().controlSize(.small)
                Text("正在核对原位置…").foregroundStyle(.secondary)
            }
            Spacer()
            cancel
            Button(label, role: destructive ? .destructive : nil) { model.perform(request) }
                .buttonStyle(.borderedProminent).tint(destructive ? Color.red : Color.accentColor)
                .disabled(!enabled || model.checkingRestore)
        }.controlSize(.large)
    }
}
