import AppKit
import QuickLook
import SwiftUI

/// Changing the project drops focus, preview and cached rows together. Workspace
/// still owns search, the cleanup scope and the actual cleanup checkboxes.
struct ProjectInspector: View {
    let model: Workspace
    let inventory: Inventory
    let id: String

    var body: some View {
        InspectorPanel(model: model, inventory: inventory, id: id).id(id)
    }
}

@MainActor private final class InspectorBrowser: ObservableObject {
    let index = InspectorIndex()
    @Published var category = InspectorCategory.all
    @Published var sort = InspectorSort.size
    @Published var result: InspectorResult?
    @Published var preview: URL?
    @Published var warning: String?
    private var validation: Task<Void, Never>?

    private func availableRoots(_ model: Workspace) -> [URL] {
        model.roots.filter { !model.unavailableRoots.contains($0) }
    }

    func dismissPreview() {
        validation?.cancel()
        validation = nil
        preview = nil
        warning = nil
    }

    func inspect(_ file: InspectorFile, in model: Workspace, request: InspectorRequest) {
        dismissPreview()
        let roots = availableRoots(model)
        let extra = model.artwork.extra
        validation = Task { [weak self, weak model] in
            let work = Task.detached(priority: .userInitiated) {
                file.previewURL(roots: roots, extra: extra)
            }
            let url = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
            guard !Task.isCancelled, let self, let model, !model.locked, model.page == .projects,
                  model.project == request.project, model.inspectorRevision == request.revision,
                  result?.request == request, model.detailKeyword.trimmingCharacters(in: .whitespacesAndNewlines) == request.term,
                  sort == request.sort, (model.closingProject ? .review : category) == request.category else { return }
            guard let url, file.authorized(roots: availableRoots(model), extra: model.artwork.extra) else {
                warning = "文件已变化、未下载或无权读取。请核对位置后重新扫描。"
                return
            }
            preview = url
        }
    }
}

private struct InspectorPanel: View {
    @ObservedObject var model: Workspace
    let inventory: Inventory
    let id: String
    @StateObject private var browser = InspectorBrowser()
    @FocusState private var focused: Int?

    private var row: OrderRow? { model.orders.first { $0.id == id } }
    private var readOnly: ReadOnlyProject? { model.projectSources.readOnly.first { $0.id == id } }
    private var request: InspectorRequest {
        InspectorRequest(project: id, revision: model.inspectorRevision,
                         category: model.closingProject ? .review : browser.category, sort: browser.sort,
                         term: model.detailKeyword.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var body: some View {
        let order = row
        let group = order == nil ? readOnly : nil
        let key = request
        let source = group?.files ?? model.projectSources.associated[id] ?? []
        let indexed = browser.result.flatMap { $0.request.revision == key.revision ? $0 : nil }
        let result = indexed.flatMap { $0.request == key ? $0 : nil }
        let title = order?.name ?? group?.name ?? ""
        let location = order?.origin ?? group.map { Locations.abbreviate($0.root) } ?? ""
        VStack(alignment: .leading, spacing: 10) {
            heading(title, location: location, merged: order?.link != nil)
            if let order {
                orderHeader(order)
                if !source.isEmpty {
                    let size = indexed.map { "  ·  " + sizeText($0.artworkBytes) } ?? ""
                    Label("\(source.count.formatted()) 份 PSD / PSB" + size, systemImage: "square.3.layers.3d")
                        .font(SweeperType.secondary).foregroundStyle(.secondary)
                        .help("源文件磁盘占用，与项目大小有重合。")
                }
            } else if let group {
                Label("只读  ·  \(group.files.count.formatted()) 份源文件  ·  \(sizeText(group.bytes))", systemImage: "lock")
                    .font(SweeperType.medium).monospacedDigit()
                Text("按磁盘占用统计。要管理整单，请在工作区中添加项目的上一级目录。")
                    .font(SweeperType.secondary).foregroundStyle(.secondary)
            }
            Divider()
            controls(key, indexed: indexed, result: result, readOnly: group != nil)
            if let warning = browser.warning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(SweeperType.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let result {
                documents(result, order: order)
            } else {
                ProgressView("正在整理文件…").controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 14).padding(.top, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
        .task(id: key) {
            do {
                if !key.term.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
                let next = try await browser.index.result(for: key, projects: order?.projects.map(\.files) ?? [],
                    artwork: source, readOnly: group != nil, eligible: inventory.byPath, retained: inventory.retain)
                try Task.checkCancellation()
                guard request == key, model.project == id else { return }
                browser.result = next
            } catch is CancellationError {
                return
            } catch {
                model.errorMessage = "无法整理项目文件，请重新扫描。"
            }
        }
        .onChange(of: key) { focused = nil; browser.dismissPreview() }
        .onChange(of: model.locked) { if model.locked { browser.dismissPreview() } }
        .onDisappear { browser.dismissPreview() }
        .quickLookPreview($browser.preview)
    }

    private func heading(_ title: String, location: String, merged: Bool) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: merged ? "square.stack.3d.up.fill" : "folder.fill")
                .font(.title2).foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(SweeperType.title).lineLimit(2).truncationMode(.middle)
                    .textSelection(.enabled).help(title)
                Text(location).lineLimit(1).truncationMode(.middle).help(location)
                    .foregroundStyle(.secondary).font(SweeperType.secondary)
            }
            Spacer(minLength: 2)
            Button { model.project = nil } label: {
                Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.secondary)
                    .frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(SweepPress()).keyboardShortcut(.cancelAction)
            .accessibilityLabel("关闭检查器").help("关闭检查器（Esc）")
        }
    }

    @ViewBuilder private func orderHeader(_ order: OrderRow) -> some View {
        let phase = model.phase(order)
        HStack(spacing: 7) {
            Text("\(order.count.formatted()) 个文件  ·  \(sizeText(order.bytes))")
                .font(SweeperType.medium).monospacedDigit().lineLimit(1)
            Spacer(minLength: 2)
            Picker("项目状态", selection: Binding(get: { model.phase(order) }, set: { model.setPhase($0, for: order) })) {
                ForEach(ProjectPhase.allCases) { status in Text(status.rawValue).tag(status) }
            }.labelsHidden().frame(width: 94).disabled(order.missing > 0 || model.locked)
        }
        if let reason = order.reason {
            Label(reason, systemImage: "lock").font(SweeperType.secondary).foregroundStyle(.secondary)
        } else if phase == .active {
            Label("进行中的项目不参与清理", systemImage: "lock").font(SweeperType.secondary).foregroundStyle(.secondary)
        }
        HStack(spacing: 6) {
            Menu {
                ForEach(order.projects) { source in
                    if source.manifest.entries.isEmpty {
                        Button(source.origin + " / " + source.title) { reveal(source.manifest.workspace) }
                    } else {
                        ForEach(source.manifest.entries, id: \.url) { entry in
                            Button(Locations.abbreviate(entry.url)) { reveal(entry.url) }
                        }
                    }
                }
                if let link = order.link {
                    Divider()
                    Button("拆分订单") { model.unlink(link.id) }
                }
            } label: {
                Label(order.link == nil ? "位置" : "来源 \(order.projects.count)", systemImage: "folder")
            }.menuStyle(.borderlessButton).fixedSize()
            Spacer(minLength: 0)
            if phase == .closed && order.reason == nil {
                ViewThatFits(in: .horizontal) {
                    GlassRow { orderActions(order) }.buttonStyle(.glass).fixedSize()
                    Menu("整单操作") { orderActions(order) }.fixedSize()
                }
                .help("整单操作包含全部文件，不受下方筛选或单文件保护标记限制。")
            }
        }.disabled(model.locked)
    }

    @ViewBuilder private func orderActions(_ order: OrderRow) -> some View {
        Button("仅留终稿…") { model.beginRetention(order.projects) }
        Button("删除整单…", role: .destructive) { model.reviewProjects(order.projects) }
    }

    @ViewBuilder private func controls(_ key: InspectorRequest, indexed: InspectorResult?,
                                       result: InspectorResult?, readOnly: Bool) -> some View {
        ProjectSearch(text: $model.detailKeyword, prompt: "在项目内搜索名称或路径")
        HStack(spacing: 8) {
            Menu {
                Picker("文件类别", selection: Binding(get: { request.category }, set: { category in
                    browser.category = category == .review ? .all : category
                    model.closingProject = category == .review
                })) {
                    ForEach(InspectorCategory.allCases, id: \.self) { kind in
                        if !readOnly || kind != .review {
                            let title = kind == .large ? "大文件 ≥ 100 MB" : kind.rawValue
                            let count = indexed.map { "  " + $0.counts[kind, default: 0].formatted() } ?? ""
                            Text(title + count).tag(kind)
                        }
                    }
                }.pickerStyle(.inline).labelsHidden()
            } label: {
                Label(key.category == .large ? "≥ 100 MB" : key.category.rawValue, systemImage: "line.3.horizontal.decrease")
            }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("文件类别，" + key.category.rawValue)
            Spacer(minLength: 0)
            Menu {
                Picker("排序", selection: $browser.sort) {
                    Text("大小，从大到小").tag(InspectorSort.size)
                    Text("名称，按自然顺序").tag(InspectorSort.name)
                    Text("修改时间，从新到旧").tag(InspectorSort.recent)
                }.pickerStyle(.inline).labelsHidden()
            } label: {
                Label(key.sort.rawValue, systemImage: "arrow.up.arrow.down")
            }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("排序，" + key.sort.rawValue)
        }
        if let result, !result.rows.isEmpty {
            HStack(spacing: 6) {
                Text("\(result.rows.count.formatted()) 项  ·  \(sizeText(result.bytes))")
                    .monospacedDigit().lineLimit(1).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if !result.reviewIDs.isEmpty, canSelect(key) {
                    Button("全选结果") { select(result, checked: true) }
                        .help("只勾选当前筛选结果，不改变其他已选项。")
                    Button("取消勾选") { select(result, checked: false) }
                        .help("只取消当前筛选结果的勾选。")
                        .disabled(model.selected.isEmpty)
                }
            }
            .font(SweeperType.secondary).buttonStyle(.link)
        }
    }

    private func canSelect(_ key: InspectorRequest) -> Bool {
        guard !model.locked, model.project == id, request == key, key.category == .review,
              let order = row else { return false }
        // A manifest can block moving an entire shared directory. Single-file
        // review has its own verified set, with the same phase gate as Workspace.
        return model.phase(order) == .closed &&
            order.projects.allSatisfy { !model.unavailableRoots.contains($0.manifest.workspace) }
    }

    private func select(_ result: InspectorResult, checked: Bool) {
        guard canSelect(result.request) else { return }
        if checked { model.selected.formUnion(result.reviewIDs) }
        else { model.selected.subtract(result.reviewIDs) }
    }

    @ViewBuilder private func documents(_ result: InspectorResult, order: OrderRow?) -> some View {
        let key = result.request
        let selectable = canSelect(key)
        if result.rows.isEmpty {
            ContentUnavailableView {
                Label(key.term.isEmpty ? "此类别没有文件" : "没有匹配的文件",
                      systemImage: "doc.text.magnifyingglass")
            } actions: {
                if !key.term.isEmpty || key.category != .all {
                    Button("显示全部文件") {
                        model.detailKeyword = ""
                        browser.category = .all
                        model.closingProject = false
                    }
                }
            }
        } else {
            if key.category == .review, let order, model.phase(order) == .pending, order.missing == 0 {
                Text("确认结单后可单独清理副本和缓存。").foregroundStyle(.secondary).font(SweeperType.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    // This immutable result owns the offsets for exactly one scope.
                    ForEach(0..<result.rows.count, id: \.self) { index in
                        document(result.rows[index], index: index, key: key, selectable: selectable)
                    }
                }.padding(.bottom, 14)
            }.rememberScroll(model, key: key.scrollKey).id(key.scrollKey)
                .frame(minHeight: 0, maxHeight: .infinity)
        }
    }

    private func document(_ file: InspectorFile, index: Int, key: InspectorRequest, selectable: Bool) -> some View {
        let checked = selectable && model.selected.contains(file.id)
        let folder = file.url.deletingLastPathComponent()
        let path = folder.path == file.root.path ? folder.lastPathComponent : relativePath(folder, root: file.root)
        return HStack(spacing: 5) {
            if selectable && file.reviewable {
                Toggle("勾选清理 " + file.name, isOn: Binding(get: { model.selected.contains(file.id) }, set: { value in
                    guard canSelect(key), file.reviewable else { return }
                    if value { model.selected.insert(file.id) } else { model.selected.remove(file.id) }
                })).toggleStyle(.checkbox).labelsHidden()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(file.name).font(SweeperType.medium).lineLimit(2).truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 5) {
                    Text(path).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if let badge = file.badge {
                        Text(badge).foregroundStyle(.secondary).fixedSize()
                    }
                    Text(sizeText(file.displayBytes)).monospacedDigit().fixedSize()
                }.font(SweeperType.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { focused = index }
            .focusable().focusEffectDisabled().focused($focused, equals: index)
            .onKeyPress(.space) {
                guard !model.locked else { return .ignored }
                inspect(file, key)
                return .handled
            }
            .accessibilityElement(children: .combine)
            .accessibilityHint("按空格快速查看")
            Button { focused = index; inspect(file, key) } label: {
                Image(systemName: "eye").frame(width: 23, height: 26)
            }.accessibilityLabel("快速查看 " + file.name).help("快速查看（空格）").disabled(model.locked)
            Button { reveal(file.url) } label: {
                Image(systemName: "magnifyingglass").frame(width: 23, height: 26)
            }.accessibilityLabel("在访达中显示 " + file.name).help("在访达中显示")
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 4).padding(.vertical, 8)
        .background(focused == index ? Color.accentColor.opacity(0.14) : checked ? Color.primary.opacity(0.055) : .clear,
                    in: .rect(cornerRadius: 8))
        .help(file.id)
        .contextMenu {
            Button("快速查看") { focused = index; inspect(file, key) }.disabled(model.locked)
            Button("在访达中显示") { reveal(file.url) }
            Button("复制完整路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(file.id, forType: .string)
            }
        }
    }

    private func inspect(_ file: InspectorFile, _ key: InspectorRequest) {
        guard request == key, model.project == id, !model.locked else { return }
        browser.inspect(file, in: model, request: key)
    }
    private func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
}
