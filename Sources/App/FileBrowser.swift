import SwiftUI
import AppKit

struct FileBrowser: View {
    @ObservedObject var model: Workspace
    let inventory: Inventory
    private var motion = SweepMotion()
    private var term: String { model.keyword.trimmingCharacters(in: .whitespacesAndNewlines) }
    var body: some View {
        Group {
            if model.page == .projects {
                ProjectList(model: model, inventory: inventory)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(model.page == .duplicates ? "\(inventory.groups.count) 组重复文件" : "\(sizeText(inventory.cacheBytes)) 项目缓存")
                            .font(SweeperType.title).monospacedDigit().contentTransition(.numericText())
                        Spacer()
                        ProjectSearch(text: $model.keyword, prompt: "搜索名称或路径")
                            .frame(width: 206)
                    }
                    Text(model.page == .duplicates ?
                         "已核对不小于 \(sizeText(inventory.minimum)) 的文件。\(inventory.crossGroups) 组跨工作区，每个工作区都保留一份。" :
                         "仅已结单项目可清理。移走访达目录记录后，文件夹的显示方式可能重置。")
                        .font(SweeperType.secondary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if model.page == .duplicates { duplicates } else { caches }
                }.padding(.horizontal, 22).padding(.top, 16)
            }
        }
        .disabled(model.busy)
    }
    private func matches(_ file: SweepFile) -> Bool {
        term.isEmpty || file.displayPath.localizedCaseInsensitiveContains(term)
    }
    @ViewBuilder private var duplicates: some View {
        let available = inventory.groups.filter { group in group.files.contains { inventory.byPath[$0.id] != nil } }
        let shown = model.includeProtected || available.isEmpty ? inventory.groups : available
        let groups = term.isEmpty ? shown : shown.filter { $0.files.contains(where: matches) }
        let closed = model.closedSourceIDs
        let selectableCopies = Set(groups.flatMap(\.files).filter {
            inventory.byPath[$0.id] != nil && closed.contains($0.projectKey) && matches($0)
        }.map(\.id))
        if (inventory.protectedGroups > 0 && !available.isEmpty) || !selectableCopies.isEmpty {
            HStack {
                if inventory.protectedGroups > 0 && !available.isEmpty {
                    Toggle("显示另外 \(inventory.protectedGroups) 组受保护的文件", isOn: $model.includeProtected)
                        .toggleStyle(.checkbox)
                }
                Spacer()
                if !selectableCopies.isEmpty {
                    toggleGroup(selectableCopies, label: "全选已结单副本（\(selectableCopies.count)）", cancel: "取消全选")
                }
            }
        }
        if groups.isEmpty { empty("没有符合条件的重复文件") }
        else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(groups) { group in
                        let files = group.files
                        let keeper = files.first(where: { $0.protected }) ?? files[0]
                        let selectable = Set(files.filter { !model.isActive($0) }.compactMap { inventory.byPath[$0.id]?.id })
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("每份 \(sizeText(keeper.bytes))").font(SweeperType.heading)
                                Text("共 \(files.count) 份").foregroundStyle(.secondary)
                                Spacer()
                                if !selectable.isEmpty { toggleGroup(selectable, label: "选中此组副本") }
                                else { Label("全部保护", systemImage: "lock").font(SweeperType.secondary).foregroundStyle(.secondary) }
                            }.padding(.bottom, 5)
                            ForEach(files) { file in row(file, keep: file.id == inventory.retain[file.id]?.id) }
                            Divider()
                        }
                    }
                }.padding(.bottom, 20)
            }.rememberScroll(model,key:"duplicates/" + term).id(term).animation(motion.move,value:inventory.groups.count)
        }
    }
    @ViewBuilder private var caches: some View {
        let files = term.isEmpty ? inventory.caches : inventory.caches.filter(matches)
        if files.isEmpty { empty("没有符合条件的缓存") }
        else {
            HStack {
                Text("\(files.count) 项").foregroundStyle(.secondary)
                Spacer()
                let closed = model.closedSourceIDs
                toggleGroup(Set(files.filter { closed.contains($0.projectKey) }.map(\.id)), label: "全选已结单缓存", cancel: "取消全选")
            }
            ScrollView { LazyVStack(spacing: 0) { ForEach(files) { f in row(f) } }.padding(.bottom, 20) }.rememberScroll(model,key:"cache/" + term).id(term)
        }
    }
    private func toggleGroup(_ ids: Set<String>, label: String, cancel: String = "取消这组选择") -> some View {
        let selected = !ids.isEmpty && ids.isSubset(of: model.selected)
        return Button(selected ? cancel : label) {
            if selected { model.selected.subtract(ids) } else { model.selected.formUnion(ids) }
        }.buttonStyle(.glass).controlSize(.regular).disabled(ids.isEmpty)
    }
    private func empty(_ title: String) -> some View {
        ContentUnavailableView(title, systemImage: "checkmark.circle")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private func row(_ f: SweepFile, keep: Bool = false) -> some View {
        let selectable = inventory.byPath[f.id] != nil && !model.isActive(f)
        return HStack(spacing: 11) {
            if selectable {
                Toggle("选择 \(f.url.lastPathComponent)", isOn: Binding(get: { model.selected.contains(f.id) }, set: { value in
                    if value { model.selected.insert(f.id) } else { model.selected.remove(f.id) }
                })).labelsHidden().toggleStyle(.checkbox)
            } else {
                Image(systemName: "lock.fill").foregroundStyle(.secondary).frame(width: 16)
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(f.url.lastPathComponent).font(SweeperType.medium).lineLimit(1).truncationMode(.middle)
                    if keep || f.protected {
                        Text(keep ? "保留" : "保护").font(SweeperType.badge).foregroundStyle(Color.sea)
                    }
                }
                Text(f.displayPath).font(SweeperType.secondary)
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }.help(f.url.path)
            Spacer(minLength: 0)
            Text(sizeText(f.bytes)).foregroundStyle(.secondary).monospacedDigit()
            Button { NSWorkspace.shared.activateFileViewerSelecting([f.url]) } label: { Image(systemName: "magnifyingglass") }
                .buttonStyle(.borderless).help("在访达中显示")
        }
        .padding(.vertical, 9).padding(.horizontal, 7)
        .background(model.selected.contains(f.id) ? Color.accentColor.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 9))
        .animation(motion.response,value:model.selected.contains(f.id))
        .contextMenu {
            Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([f.url]) }
            Button("复制完整路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(f.url.path, forType: .string)
            }
        }
    }
}
