import SwiftUI

enum WorkTool: Identifiable {
    case merge(Inventory)
    case retention([ProjectInfo])
    case dropped([URL])
    var id: String {
        switch self {
        case .merge: "merge"
        case .retention: "retention"
        case .dropped: "dropped"
        }
    }
}
@MainActor
final class LinkEditor: ObservableObject {
    @Published var keyword = ""
    @Published var name = ""
    @Published var selection = Set<String>()
    @Published var issue: String?
    @Published var tab = 0
    @Published var editing: UUID?
    @Published var saved: String?
    @Published var anchor: [String]?
    private var reviewed: [String]?

    func choose(name: String, keys: [String], id: UUID? = nil, suggestion: [String]? = nil) {
        reviewed = suggestion
        saved = nil
        self.name = name
        keyword = ""
        selection = Set(keys)
        editing = id
        issue = nil
        tab = 1
    }

    func save(in model: Workspace, proposals: [MatchProposal]) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let editingExisting = editing != nil
        let proposedIndex = reviewed.flatMap { key in proposals.firstIndex { $0.id == key } }
        guard model.linkProjects(name: title, ids: selection, editing: editing) else {
            issue = "名称重复或成员有变化，请重新核对。"
            return
        }
        let known = Set(model.links.flatMap(\.members))
        let viable = proposals.filter { $0.members.filter { !known.contains($0) }.count > 1 }
        let search = keyword
        choose(name:"", keys:[])
        if editingExisting {
            tab = 2
        } else if let index = proposedIndex {
            tab = 0
            let following = proposals.dropFirst(index+1).first { item in viable.contains { $0.id == item.id } }
            anchor = following?.id ?? viable.last?.id
        } else {
            keyword = search
        }
        saved = (editingExisting ? "已更新" : "已合并") + "「" + title + "」"
    }
}

struct MergeSheet: View {
    @ObservedObject var model: Workspace
    let inventory: Inventory
    @StateObject private var edit = LinkEditor()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        let known = Set(model.links.filter { $0.id != edit.editing }.flatMap(\.members))
        let available = inventory.projects.filter { !known.contains($0.id) && $0.manifest.blocker == nil }
        let proposed = inventory.proposals.filter { proposal in proposal.members.filter { !known.contains($0) }.count > 1 }
        let members = available.filter { edit.selection.contains($0.id) }
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Text("合并同一订单").font(SweeperType.title)
                Spacer()
                if let saved = edit.saved {
                    Label(saved,systemImage:"checkmark.circle.fill")
                        .foregroundStyle(.green).font(SweeperType.secondary).lineLimit(1).truncationMode(.middle)
                        .transition(.opacity)
                }
                Button("完成") { model.tool = nil }.keyboardShortcut(.cancelAction).buttonStyle(.glass)
            }
            Text("建议仅作线索，核对所有来源后再合并。可以一起确认进度和清理，原目录保持不变。")
                .foregroundStyle(.secondary)
            Picker("管理方式",selection:$edit.tab) {
                Text("建议合并  \(proposed.count)").tag(0)
                Text("选择项目").tag(1)
                Text("已合并  \(model.links.count)").tag(2)
            }.labelsHidden().pickerStyle(.segmented)
            if edit.tab == 0 {
                if proposed.isEmpty {
                    ContentUnavailableView("没有发现明显匹配",systemImage:"square.stack.3d.up",
                       description:Text("可在「选择项目」手动关联同一订单的工作目录。"))
                } else {
                    ScrollView {
                        LazyVStack(alignment:.leading,spacing:14) {
                            ForEach(proposed) { suggestion in
                                let list = available.filter { suggestion.members.contains($0.id) }
                                VStack(alignment:.leading,spacing:6) {
                                    HStack {
                                        Text(suggestion.name).font(SweeperType.heading).lineLimit(1)
                                        Spacer()
                                        Button("核对 \(list.count) 项…") {
                                            edit.choose(name:suggestion.name,keys:list.map(\.id),suggestion:suggestion.id)
                                        }
                                    }
                                    Text(suggestion.evidence).foregroundStyle(.secondary)
                                    ForEach(list.prefix(4)) { item in
                                        Text("\(item.origin) / \(item.title)").lineLimit(1).truncationMode(.middle)
                                    }
                                    if list.count > 4 { Text("另有 \(list.count-4) 项").font(SweeperType.secondary) }
                                }
                                Divider()
                            }
                        }.scrollTargetLayout()
                    }.scrollPosition(id:$edit.anchor,anchor:.top)
                }
            } else if edit.tab == 2 {
                if model.links.isEmpty {
                    ContentUnavailableView("还没有合并订单",systemImage:"folder")
                } else {
                    List(model.links) { link in
                        VStack(alignment:.leading,spacing:5) {
                            HStack {
                                Text(link.name).font(SweeperType.heading)
                                Spacer()
                                Button("调整成员") { edit.choose(name:link.name,keys:link.members,id:link.id) }.buttonStyle(.bordered)
                                Button("拆分") { model.unlink(link.id); edit.choose(name:"",keys:[]); edit.tab = 2 }.buttonStyle(.bordered)
                            }
                            ForEach(link.members,id:\.self) { key in
                                if let item = inventory.projects.first(where: { $0.id == key }) {
                                    Text("\(item.origin) / \(item.title)").lineLimit(1)
                                } else { Text("未扫描  " + key.replacingOccurrences(of:"\u{0}",with:" / ")).foregroundStyle(.secondary) }
                            }
                        }.padding(.vertical,5)
                    }
                }
            } else {
                HStack {
                    TextField("订单名称",text:$edit.name)
                    TextField("按项目名或来源搜索",text:$edit.keyword)
                }.textFieldStyle(.roundedBorder)
                Text("勾选项始终排在前面。合并后需重新确认结单，进行中的项目继续受保护。")
                    .font(SweeperType.secondary).foregroundStyle(.secondary)
                let rest = available.filter { item in
                    !edit.selection.contains(item.id) && (edit.keyword.isEmpty || item.title.localizedCaseInsensitiveContains(edit.keyword) || item.origin.localizedCaseInsensitiveContains(edit.keyword))
                }
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:0) {
                        ForEach(members + rest) { item in
                            HStack {
                                Toggle(item.title,isOn:Binding(get:{edit.selection.contains(item.id)},set:{ value in
                                    if value { edit.selection.insert(item.id); if edit.name.isEmpty { edit.name = item.title } }
                                    else { edit.selection.remove(item.id) }
                                })).toggleStyle(.checkbox).lineLimit(1).help(item.title)
                                Spacer()
                                Text(sizeText(item.manifest.bytes)).monospacedDigit()
                            }.padding(.top,8)
                            Text(item.origin + "  " + Locations.abbreviate(item.manifest.entries.first?.url ?? item.manifest.workspace))
                                .font(SweeperType.secondary).foregroundStyle(.secondary).padding(.leading,21).padding(.bottom,8)
                            Divider()
                        }
                    }
                }
                if edit.selection.count != members.count {
                    Text("部分成员未扫描。如要移除这些成员，请先拆分订单。").foregroundStyle(.orange)
                }
                if let issue = edit.issue { Text(issue).foregroundStyle(.orange) }
                HStack {
                    Text("已选 \(members.count) 项，共 \(sizeText(members.reduce(0){$0 + $1.manifest.bytes}))")
                    Spacer()
                    Button("重选") { edit.choose(name:"",keys:[]) }
                    Button(edit.editing == nil ? "确认合并" : "保存分组") {
                        withAnimation(reduceMotion ? nil : .smooth(duration:0.24)) {
                            edit.save(in:model,proposals:proposed)
                        }
                    }.buttonStyle(.glassProminent).disabled(members.count < 2 || members.count != edit.selection.count || edit.name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                }
            }
        }.padding(22).frame(width:630,height:534)
    }
}

@MainActor
final class DropReader: ObservableObject {
    @Published var text = "正在读取文件夹…"
    @Published var result: Inventory?
    func scan(_ roots: [URL], minimum: Int64) async {
        do {
            let summary = try await WorkspaceScanner.scan(roots: roots, minimumBytes: minimum) { [weak self] count, name in
                Task { @MainActor in self?.text = "\(name)  \(count) 个文件" }
            }
            try Task.checkCancellation()
            let inventory = await Task.detached(priority:.utility) { Inventory(summary,minimum:minimum) }.value
            try Task.checkCancellation()
            result = inventory
        } catch { if !Task.isCancelled { text = "读取失败  " + error.localizedDescription } }
    }
}

struct DropPreview: View {
    @ObservedObject var model: Workspace
    let roots: [URL]
    @StateObject private var reader = DropReader()
    var body: some View {
        VStack(alignment:.leading,spacing:15) {
            HStack {
                Text("文件夹速查").font(SweeperType.title)
                Spacer()
                Button("关闭") { model.tool = nil }.keyboardShortcut(.cancelAction)
            }
            Text(roots.map(Locations.abbreviate).joined(separator:"\n")).foregroundStyle(.secondary).lineLimit(3).truncationMode(.middle)
            if let inv = reader.result {
                Text("\(sizeText(inv.total))    \(inv.count) 个文件").font(SweeperType.display)
                Text("\(inv.groups.count) 组重复文件，可核对副本 \(sizeText(inv.duplicateBytes))，缓存 \(sizeText(inv.cacheBytes))")
                List(inv.projects.flatMap(\.files).sorted { $0.bytes > $1.bytes }.prefix(30)) { item in
                    HStack {
                        Text(item.displayPath).lineLimit(1).truncationMode(.middle).help(item.id)
                        Spacer()
                        Text(sizeText(item.bytes))
                        Button { NSWorkspace.shared.activateFileViewerSelecting([item.url]) } label: { Image(systemName:"magnifyingglass") }
                            .buttonStyle(.borderless).help("在访达中显示")
                    }
                }
                Text("按大小列出前 30 项。已跳过 \(inv.skipped) 个文件或目录。").foregroundStyle(.secondary)
            } else {
                Spacer()
                Text(reader.text).lineLimit(2)
                if !reader.text.hasPrefix("读取失败") { ProgressView().controlSize(.small) }
                Spacer()
            }
            Text("仅做本次只读扫描，不会新增工作区或更改已选内容。").foregroundStyle(.secondary)
        }.padding(24).frame(width:610,height:475)
        .task { await reader.scan(roots,minimum:Int64(model.minimumMB) * 1_000_000) }
    }
}
