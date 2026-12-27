import AppKit
import SwiftUI

private enum ProjectField: String, CaseIterable {
    case mark, name, origin, phase, modified, bytes, detail
    var key: NSUserInterfaceItemIdentifier { .init(rawValue) }
    var title: String {
        switch self {
        case .mark, .detail: ""
        case .name: "项目名称"
        case .origin: "工作区"
        case .phase: "状态"
        case .modified: "修改时间"
        case .bytes: "大小"
        }
    }
    var ascending: Bool { self != .bytes && self != .modified }
}

private struct ProjectLine: Equatable {
    let id: String
    let name: String
    let origin: String
    let bytes: Int64
    let modified: Date?
    var phase: ProjectPhase?
    var subtitle = ""
    var reason: String?
    var symbol = "folder.fill"
    var nested = false
    var group = false
    var expanded = false
    var pinned = false
    var inspecting = false
    var checked = false
    var editable = false

    private var rank: Int {
        if group { return 4 }
        switch phase {
        case .pending: return 0
        case .active: return 1
        case .closed: return 2
        case nil: return 3
        }
    }

    func precedes(_ other: Self, field: ProjectField, ascending: Bool) -> Bool {
        let comparison: ComparisonResult
        switch field {
        case .origin: comparison = origin.localizedStandardCompare(other.origin)
        case .phase: comparison = NSNumber(value: rank).compare(NSNumber(value: other.rank))
        case .modified: comparison = (modified ?? .distantPast).compare(other.modified ?? .distantPast)
        case .bytes: comparison = NSNumber(value: bytes).compare(NSNumber(value: other.bytes))
        default: comparison = name.localizedStandardCompare(other.name)
        }
        if comparison == .orderedSame { return id < other.id }
        return comparison == (ascending ? .orderedAscending : .orderedDescending)
    }

    @MainActor static func item(_ item: ProjectResults.Item, model: Workspace, allowed: Set<String>) -> Self {
        var line: Self
        let files: [ArtworkFile]
        switch item {
        case .order(let order):
            let phase = model.phase(order)
            line = Self(id: item.id, name: order.name, origin: order.origin, bytes: item.bytes,
                        modified: item.modified, phase: phase)
            line.editable = order.missing == 0 && !model.locked
            line.subtitle = "\(order.count.formatted()) 个文件"
            if order.link != nil {
                line.symbol = "square.stack.3d.up.fill"
                line.subtitle = "已合并 · " + line.subtitle
            }
            let apps = order.projects.reduce(0) { $0 + $1.manifest.embeddedApps.count }
            if apps > 0 { line.subtitle += " · \(apps) 个内嵌应用" }
            if !allowed.contains(item.id) {
                line.reason = order.reason ?? (phase == .active ? "进行中，暂停清理" : "项目受保护")
            }
            files = model.projectSources.associated[item.id] ?? []
        case .readOnly(let group):
            line = Self(id: item.id, name: group.name,
                        origin: Locations.abbreviate(group.root.deletingLastPathComponent()),
                        bytes: item.bytes, modified: item.modified)
            line.reason = "只读源文件"
            line.symbol = "folder.badge.lock"
            files = group.files
        }
        if !files.isEmpty {
            let psb = files.contains { $0.url.pathExtension.lowercased() == "psb" }
            let format = psb ? (files.contains { $0.url.pathExtension.lowercased() == "psd" } ? "PSD / PSB" : "PSB") : "PSD"
            let artwork = "\(files.count) 份 \(format) " + sizeText(files.reduce(0){$0+$1.allocated})
            line.subtitle = line.subtitle.isEmpty ? artwork : artwork + " · " + line.subtitle
        }
        line.inspecting = model.project == item.id
        line.checked = allowed.contains(item.id) && model.markedProjects.contains(item.id)
        return line
    }
}

/// Only presentation state survives tab changes. Workspace owns all decisions and checkmarks.
@MainActor final class ProjectTableState {
    fileprivate var sort: ProjectField = .bytes
    fileprivate var ascending = false
    fileprivate var expanded = Set<String>()
    fileprivate var anchor: String?
    fileprivate struct Position {
        let id: String
        let offset: CGFloat
        let index: Int
    }
    private var positions: [String: Position] = [:]
    private var recentScopes = [String]()
    fileprivate subscript(scope: String) -> Position? {
        get { positions[scope] }
        set {
            recentScopes.removeAll { $0 == scope }
            positions[scope] = newValue
            if newValue != nil { recentScopes.append(scope) }
            if recentScopes.count > 32 { positions[recentScopes.removeFirst()] = nil }
        }
    }
    init() {}

    fileprivate func lines(_ results: ProjectResults, model: Workspace) -> [ProjectLine] {
        let filtered = !model.facets.isEmpty || model.readOnlyFilter || model.projectFilter != nil ||
            !model.keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var items = Dictionary(uniqueKeysWithValues: results.items.map {
            ($0.id, ProjectLine.item($0, model: model, allowed: results.allowed))
        })
        var roots = [ProjectLine]()
        var children = [String: [ProjectLine]]()
        let before: (ProjectLine, ProjectLine) -> Bool = { [sort, ascending] in
            $0.precedes($1, field: sort, ascending: ascending)
        }
        for cluster in results.clusters {
            let members = cluster.items.compactMap { items.removeValue(forKey: $0.id) }
            guard !members.isEmpty else { continue }
            var group = ProjectLine(id: "cluster/" + cluster.id, name: cluster.name,
                                    origin: Set(members.map(\.origin)).sorted().joined(separator: "、"),
                                    bytes: cluster.bytes, modified: cluster.modified)
            group.group = true
            group.symbol = "folder.fill"
            let affiliation = cluster.id.hasPrefix("workspace-group/registered/") ? "按登记订单归组" : "按来源归组"
            group.subtitle = "\(members.count) 个项目 · \(affiliation)"
            if members.contains(where: \.inspecting) { expanded.insert(group.id) }
            group.pinned = filtered || members.contains { $0.checked || $0.inspecting }
            group.expanded = group.pinned || expanded.contains(group.id)
            if group.expanded {
                children[group.id] = members.sorted(by: before).map {
                    var member = $0
                    member.nested = true
                    return member
                }
            }
            roots.append(group)
        }
        roots.append(contentsOf: items.values)
        var lines = [ProjectLine]()
        for root in roots.sorted(by: before) {
            lines.append(root)
            if let members = children[root.id] { lines.append(contentsOf: members) }
        }
        return lines
    }
}

@MainActor struct ProjectTable: NSViewRepresentable {
    let model: Workspace
    let results: ProjectResults

    func makeCoordinator() -> Coordinator { Coordinator(model, results) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = ProjectScrollView()
        let grid = ProjectGrid()
        grid.style = .plain
        grid.rowHeight = 49
        grid.intercellSpacing = .zero
        grid.allowsMultipleSelection = true
        grid.allowsEmptySelection = true
        grid.allowsColumnReordering = false
        grid.allowsColumnResizing = false
        grid.columnAutoresizingStyle = .noColumnAutoresizing
        grid.usesAlternatingRowBackgroundColors = true
        grid.setAccessibilityLabel("项目列表")
        for field in ProjectField.allCases {
            let column = NSTableColumn(identifier: field.key)
            column.minWidth = 1
            column.title = field.title
            if field == .bytes { column.headerCell.alignment = .right }
            if !field.title.isEmpty {
                column.sortDescriptorPrototype = NSSortDescriptor(key: field.rawValue, ascending: field.ascending)
            }
            grid.addTableColumn(column)
        }
        let state = model.projectTableState
        grid.sortDescriptors = [NSSortDescriptor(key: state.sort.rawValue, ascending: state.ascending)]
        let coordinator = context.coordinator
        grid.owner = coordinator
        grid.delegate = coordinator
        grid.dataSource = coordinator
        coordinator.table = grid
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.hasHorizontalScroller = false
        scroll.borderType = .noBorder
        scroll.documentView = grid
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.update(results)
    }

    static func dismantleNSView(_ view: NSScrollView, coordinator: Coordinator) {
        coordinator.remember()
        coordinator.table?.delegate = nil
        coordinator.table?.dataSource = nil
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDelegate, NSTableViewDataSource {
        private let model: Workspace
        private var results: ProjectResults
        private var state: ProjectTableState { model.projectTableState }
        fileprivate weak var table: ProjectGrid?
        private var rows: [ProjectLine] = []
        private var displayedScope = ""
        private var applying = false
        private var restorePending = false
        private let dateFormat: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy/MM/dd HH:mm"
            return formatter
        }()

        init(_ model: Workspace, _ results: ProjectResults) {
            self.model = model
            self.results = results
        }

        // NSTableView places its floating header inside the clip view.
        // At the top, the clip view origin is negative by the header height.
        private func firstOrigin(_ clip: NSClipView) -> CGFloat {
            var first = clip.bounds
            first.origin.y = -max(clip.bounds.height, 256)
            return clip.constrainBoundsRect(first).minY
        }

        fileprivate func remember() {
            guard !restorePending, let table, !rows.isEmpty, table.visibleRect.height > 0 else { return }
            guard let clip = table.enclosingScrollView?.contentView else { return }
            let top = max(0, clip.bounds.minY - firstOrigin(clip))
            let index = table.row(at: NSPoint(x: 1, y: top))
            guard rows.indices.contains(index) else { return }
            state[displayedScope] = .init(id: rows[index].id, offset: top - table.rect(ofRow: index).minY, index: index)
        }

        fileprivate func restore() {
            guard restorePending, let table, let scroll = table.enclosingScrollView,
                  scroll.contentSize.height > 0, scroll.contentSize.width > 0, !rows.isEmpty else { return }
            restorePending = false
            let position = state[displayedScope]
            let index = position.flatMap { saved in rows.firstIndex { $0.id == saved.id } }
            let fallback = min(position?.index ?? 0, rows.count - 1)
            let y = table.rect(ofRow: index ?? fallback).minY + (position?.offset ?? 0)
            let clip = scroll.contentView
            var rect = clip.bounds
            rect.origin.y = y + firstOrigin(clip)
            clip.scroll(to: clip.constrainBoundsRect(rect).origin)
            scroll.reflectScrolledClipView(clip)
        }

        fileprivate func update(_ results: ProjectResults, fromTop: Bool = false) {
            guard let table else { return }
            self.results = results
            let scope = (model.readOnlyFilter ? "只读" : (model.projectFilter?.rawValue ?? "")) + "\u{0}" + model.keyword + "\u{0}" + model.facets.key
            let reset = fromTop || displayedScope != scope
            let next = state.lines(results, model: model)
            let changedOrder = reset || !rows.elementsEqual(next, by: { $0.id == $1.id })
            applying = true
            defer { applying = false }
            if changedOrder {
                remember()
                if fromTop { state[scope] = nil }
                if reset { state.anchor = nil }
                displayedScope = scope
                rows = next
                restorePending = true
                table.reloadData()
                table.enclosingScrollView?.needsLayout = true
                restore()
            } else if rows != next {
                let changed = IndexSet(rows.indices.filter { rows[$0] != next[$0] })
                rows = next
                table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
            }
            let indexes = IndexSet(rows.indices.filter { rows[$0].checked })
            if table.selectedRowIndexes != indexes { table.selectRowIndexes(indexes, byExtendingSelection: false) }
            if let reveal = model.revealProjectID {
                DispatchQueue.main.async { [weak self,weak table] in
                    guard let self, let table, self.model.revealProjectID == reveal else { return }
                    self.model.revealProjectID = nil
                    if self.model.project == reveal, let index = self.rows.firstIndex(where: { $0.id == reveal }) {
                        table.scrollRowToVisible(index)
                    }
                }
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard let descriptor = tableView.sortDescriptors.first, let key = descriptor.key,
                  let field = ProjectField(rawValue: key) else { return }
            state.sort = field
            state.ascending = descriptor.ascending
            update(results, fromTop: true)
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let id = NSUserInterfaceItemIdentifier("ProjectRow")
            let view = tableView.makeView(withIdentifier: id, owner: nil) as? ProjectRowView ?? ProjectRowView()
            view.identifier = id
            return view
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard rows.indices.contains(row), let key = column?.identifier,
                  let field = ProjectField(rawValue: key.rawValue) else { return nil }
            let line = rows[row]
            let cell = tableView.makeView(withIdentifier: key, owner: nil) as? ProjectCell ?? ProjectCell(field)
            cell.show(line, owner: self, dateFormat: dateFormat, width: tableView.bounds.width)
            return cell
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            !model.locked && rows.indices.contains(row) && results.allowed.contains(rows[row].id)
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applying, let table, !model.locked else { return }
            let selected = table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil }
            if selected.count == 1 { state.anchor = selected.first }
            mark(Set(selected))
        }

        private func mark(_ ids: Set<String>) {
            guard !model.locked else { return }
            let valid = ids.intersection(results.allowed)
            if model.markedProjects != valid { model.markedProjects = valid }
        }

        fileprivate func selectAll() {
            state.anchor = nil
            mark(results.allowed)
        }

        fileprivate func click(_ row: Int, modifiers: NSEvent.ModifierFlags, toggle: Bool) {
            guard rows.indices.contains(row), !model.locked else { return }
            let line = rows[row]
            if line.group {
                guard !line.pinned, modifiers.intersection([.command, .shift]).isEmpty else { return }
                if line.expanded { state.expanded.remove(line.id) }
                else { state.expanded.insert(line.id) }
                update(results)
                return
            }
            guard results.allowed.contains(line.id) else { return }
            var ids = model.markedProjects
            if modifiers.contains(.shift), let anchor = rows.firstIndex(where: { $0.id == state.anchor }) {
                if !modifiers.contains(.command) { ids.removeAll() }
                ids.formUnion(rows[min(row, anchor)...max(row, anchor)].map(\.id))
            } else {
                state.anchor = line.id
                if toggle || modifiers.contains(.command) {
                    if !ids.insert(line.id).inserted { ids.remove(line.id) }
                } else { ids = [line.id] }
            }
            mark(ids)
        }

        @objc fileprivate func activate(_ sender: NSControl) {
            guard let cell = sender.superview as? ProjectCell, let table,
                  let index = rows.firstIndex(where: { $0.id == cell.rowID }) else { return }
            let line = rows[index]
            table.window?.makeFirstResponder(table)
            if line.group || cell.field == .mark {
                click(index, modifiers: [], toggle: true)
            } else if let popup = sender as? NSPopUpButton {
                guard line.editable, let stage = ProjectPhase(rawValue: popup.title), stage != line.phase,
                      let item = results.items.first(where: { $0.id == line.id }),
                      case .order(let order) = item else { return }
                model.setPhase(stage, for: order)
            } else {
                model.project = model.project == line.id ? nil : line.id
            }
        }
    }
}

private final class ProjectScrollView: NSScrollView {
    override func layout() {
        super.layout()
        guard let grid = documentView as? ProjectGrid else { return }
        grid.fit(contentSize.width)
        grid.owner?.restore()
    }
}

private final class ProjectGrid: NSTableView {
    weak var owner: ProjectTable.Coordinator?
    private var previousWidth: CGFloat = 0

    func fit(_ width: CGFloat) {
        let width = floor(width)
        guard width > 0, width != previousWidth else { return }
        let previous = previousWidth
        previousWidth = width
        let source = width >= 680 ? min(180, floor(width * 0.165)) : 0
        let date: CGFloat = width >= 548 ? 128 : 0
        let size: CGFloat = width >= 425 ? 80 : 0
        let title = max(1, width - source - date - size - 34 - 90 - 28)
        let widths: [CGFloat] = [34, title, source, 90, date, size, 28]
        for (column, value) in zip(tableColumns, widths) {
            if column.isHidden != (value == 0) { column.isHidden = value == 0 }
            if value > 0 && column.width != value { column.width = value }
        }
        if frame.width != width { setFrameSize(NSSize(width: width, height: frame.height)) }
        if (previous >= 680) != (width >= 680) || (previous >= 425) != (width >= 425) {
            reloadData(forRowIndexes: IndexSet(integersIn: 0..<numberOfRows), columnIndexes: [1])
        }
    }

    // Route controls directly so opening an inspector or a menu never changes checkmarks.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        guard let event = NSApp.currentEvent, event.type == .leftMouseDown else { return hit }
        let location = convert(point, from: superview)
        let r = row(at: location), c = column(at: location)
        guard r >= 0, c >= 0 else { return hit }
        if !event.modifierFlags.intersection([.command, .shift]).isEmpty { return self }
        if let cell = view(atColumn: c, row: r, makeIfNecessary: false) as? ProjectCell,
           let control = cell.control { return control }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        let r = row(at: point), c = column(at: point)
        guard r >= 0, c >= 0 else { return }
        if event.modifierFlags.intersection([.command, .shift]).isEmpty,
           let cell = view(atColumn: c, row: r, makeIfNecessary: false) as? ProjectCell,
           let control = cell.control {
            if control.isEnabled { control.mouseDown(with: event) }
            return
        }
        owner?.click(r, modifiers: event.modifierFlags, toggle: c == 0)
    }

    override func selectAll(_ sender: Any?) { owner?.selectAll() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self,
           event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
           event.charactersIgnoringModifiers == "a" {
            owner?.selectAll()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private final class ProjectRowView: NSTableRowView {
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override func drawSelection(in dirtyRect: NSRect) {
        NSColor.systemBlue.withAlphaComponent(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.28 : 0.16).setFill()
        bounds.fill()
    }
}

private final class ProjectCell: NSTableCellView {
    let field: ProjectField
    var rowID = ""
    private var primary: NSTextField?
    private var secondary: NSTextField?
    private var icon: NSImageView?
    private var button: NSButton?
    private var menuButton: NSPopUpButton?
    private var inset: CGFloat = 0
    override var isFlipped: Bool { true }
    var control: NSControl? {
        if let button, !button.isHidden { return button }
        if let menuButton, !menuButton.isHidden { return menuButton }
        return nil
    }

    init(_ field: ProjectField) {
        self.field = field
        super.init(frame: .zero)
        identifier = field.key
        func label(_ font: NSFont, color: NSColor = .secondaryLabelColor) -> NSTextField {
            let view = NSTextField(labelWithString: "")
            view.font = font
            view.textColor = color
            view.lineBreakMode = .byTruncatingTail
            view.maximumNumberOfLines = 1
            addSubview(view)
            return view
        }
        if field == .mark || field == .name {
            let image = NSImageView()
            image.imageScaling = .scaleProportionallyUpOrDown
            addSubview(image)
            icon = image
        }
        switch field {
        case .name:
            primary = label(.systemFont(ofSize: 13, weight: .medium), color: .labelColor)
            primary?.lineBreakMode = .byTruncatingMiddle
            secondary = label(.systemFont(ofSize: 11.5))
        case .phase:
            primary = label(.systemFont(ofSize: 12))
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            popup.isBordered = false
            popup.controlSize = .small
            popup.font = .systemFont(ofSize: 12)
            popup.addItems(withTitles: ProjectPhase.allCases.map(\.rawValue))
            popup.action = #selector(ProjectTable.Coordinator.activate(_:))
            addSubview(popup)
            menuButton = popup
        case .origin:
            primary = label(.systemFont(ofSize: 12))
            primary?.lineBreakMode = .byTruncatingMiddle
        case .modified:
            primary = label(.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular))
        case .bytes:
            primary = label(.monospacedDigitSystemFont(ofSize: 12, weight: .regular), color: .labelColor)
            primary?.alignment = .right
        default: break
        }
        if [.mark, .name, .detail].contains(field) {
            let action = NSButton(title: "", target: nil, action: #selector(ProjectTable.Coordinator.activate(_:)))
            if field == .mark { action.setButtonType(.switch) }
            else { action.isBordered = false }
            action.imagePosition = .imageOnly
            addSubview(action)
            button = action
        }
    }
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let w = bounds.width
        let y = floor(bounds.midY)
        icon?.frame = field == .name ? NSRect(x: inset + 3, y: y - 11, width: 22, height: 22)
                                     : NSRect(x: floor((w - 14) / 2), y: y - 7, width: 14, height: 14)
        if field == .name {
            let x = inset + 33
            primary?.frame = NSRect(x: x, y: y - 18, width: max(0, w - x - 6), height: 18)
            secondary?.frame = NSRect(x: x, y: y + 2, width: max(0, w - x - 6), height: 17)
        } else {
            primary?.frame = NSRect(x: 5, y: y - 8, width: max(0, w - 10), height: 17)
        }
        button?.frame = field == .mark ? NSRect(x: floor((w - 18) / 2), y: y - 9, width: 18, height: 18) : bounds
        menuButton?.frame = NSRect(x: 0, y: y - 12, width: max(0, w - 6), height: 24)
    }

    func show(_ line: ProjectLine, owner: ProjectTable.Coordinator, dateFormat: DateFormatter, width: CGFloat) {
        rowID = line.id
        button?.target = owner
        menuButton?.target = owner
        let inspect = (line.inspecting ? "收起详情" : "查看详情") + "，" + line.name
        let disclosure = line.pinned ? "筛选、已选或查看中的项目保持展开" : (line.expanded ? "收起" : "展开") + line.name
        switch field {
        case .mark:
            button?.isHidden = line.reason != nil || line.group
            button?.isEnabled = line.editable
            icon?.isHidden = line.reason == nil && !line.group
            let symbol = line.group ? (line.expanded ? "chevron.down" : "chevron.right") : "lock.fill"
            icon?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: line.group ? disclosure : line.reason)
            icon?.contentTintColor = .secondaryLabelColor
            button?.state = line.checked ? .on : .off
            toolTip = line.reason ?? (line.group ? disclosure : "选择项目 · ⇧ 连选 · ⌘ 多选")
            button?.setAccessibilityLabel(line.group ? disclosure : "选择项目，" + line.name)
        case .name:
            inset = line.nested ? 16 : 0
            icon?.image = NSImage(systemSymbolName: line.symbol, accessibilityDescription: nil)
            icon?.setAccessibilityElement(false)
            icon?.contentTintColor = line.phase == nil && !line.group ? .secondaryLabelColor : .systemBlue
            primary?.stringValue = line.name
            primary?.textColor = line.inspecting ? .systemBlue : .labelColor
            var parts = [String]()
            if let reason = line.reason, line.phase != .active { parts.append(reason) }
            if width < 425 { parts.append(sizeText(line.bytes)) }
            parts.append(line.subtitle)
            if width < 680 { parts.append(line.origin) }
            secondary?.stringValue = parts.filter { !$0.isEmpty }.joined(separator: " · ")
            toolTip = ([line.name, line.origin, line.subtitle, sizeText(line.bytes)] + [line.reason].compactMap { $0 }).joined(separator: "\n")
            button?.setAccessibilityLabel(line.group ? disclosure : inspect)
            button?.setAccessibilityHelp(toolTip)
        case .origin:
            primary?.stringValue = line.origin
            toolTip = line.origin
        case .phase:
            menuButton?.isHidden = line.phase == nil
            primary?.isHidden = line.phase != nil
            primary?.stringValue = line.group ? "" : "只读"
            if let phase = line.phase {
                menuButton?.selectItem(withTitle: phase.rawValue)
                menuButton?.isEnabled = line.editable
                menuButton?.setAccessibilityLabel(line.name + " 的项目状态")
            }
            toolTip = line.group ? nil : line.reason
        case .modified:
            primary?.stringValue = line.modified.map { dateFormat.string(from: $0) } ?? "—"
            toolTip = line.modified?.formatted(date: .long, time: .standard)
        case .bytes:
            primary?.stringValue = sizeText(line.bytes)
            toolTip = line.bytes.formatted() + " 字节"
        case .detail:
            button?.isHidden = line.group
            button?.image = NSImage(systemSymbolName: line.inspecting ? "chevron.left" : "chevron.right", accessibilityDescription: inspect)
            button?.contentTintColor = line.inspecting ? .systemBlue : .secondaryLabelColor
            button?.setAccessibilityLabel(inspect)
            toolTip = line.group ? nil : inspect
        }
        needsLayout = true
    }
}
