import SwiftUI
import AppKit

struct FinalIndex: Sendable {
    let files: [SweepFile]
    let forced: Set<String>
    let candidates: [SweepFile]
    init(projects: [ProjectInfo]) {
        let files = projects.flatMap(\.files)
        self.files = files
        forced = RetentionPlan.protectedIDs(files)
        candidates = files.filter { file in
            if file.registryRole == "final" { return true }
            if file.agentProtected || file.registryRole == "process" { return false }
            let relative = relativePath(file.url,root:file.workspace).lowercased()
            let leaf = file.url.lastPathComponent.lowercased()
            guard ["dwg","dxf","skp","3dm","blend","rvt","pdf","png","jpg","jpeg","zip","psd","pptx","xlsx","docx","mp4","mov","7z"].contains(file.url.pathExtension.lowercased()) else { return false }
            if ["旧版","过程","作废","测试","预览","备份","草稿","解压","backup","draft","水印","客户原件","底图","原始资料","贴图","模型依赖","纹理","素材","原图","甲方提供"].contains(where:relative.contains) { return false }
            return ["最终","终稿","定稿","交付","成品","成片","提交版","确认版","final","deliverable"].contains(where:relative.contains)
                || ["总图","成果"].contains(where:leaf.contains)
        }.sorted {
            if ($0.registryRole == "final") != ($1.registryRole == "final") { return $0.registryRole == "final" }
            return $0.modified > $1.modified
        }
    }
}

enum RetentionChoice {
    static func plans(orders: [OrderRow], keeping: Set<String>) throws -> [RetentionPlan] {
        var result = [RetentionPlan]()
        guard !orders.isEmpty else { throw ProjectFailure("找不到需要处理的订单。") }
        for order in orders {
            let files = order.projects.flatMap(\.files)
            let matched = Set(files.lazy.map(\.id)).intersection(keeping)
            guard !matched.isEmpty else { throw ProjectFailure("请为「\(order.name)」至少勾选一份要留下的成果。") }
            let plans = try RetentionPlan.prepareOrder(projects: order.projects.map(\.manifest),files:files,keeping:matched)
            result.append(contentsOf: plans)
        }
        return result
    }
}

@MainActor
final class FinalEditor: ObservableObject {
    @Published var index: FinalIndex?
    @Published var search = ""
    @Published var mode = 0
    @Published var chosen = Set<String>()
    @Published var plans: [RetentionPlan]?
    @Published var issue: String?
    @Published var preparing = false
    @Published var reviewKeep = false

    func load(_ projects:[ProjectInfo]) async {
        let index = await Task.detached(priority:.userInitiated) { FinalIndex(projects:projects) }.value
        if Task.isCancelled { return }
        mode = index.candidates.isEmpty ? 1 : 0
        self.index = index
    }
    func chooseFolders(_ files: [SweepFile]) {
        let chooser = NSOpenPanel()
        chooser.canChooseFiles = true; chooser.canChooseDirectories = true; chooser.allowsMultipleSelection = true
        chooser.directoryURL = files.first?.url.deletingLastPathComponent()
        chooser.prompt = "保留所选内容"
        chooser.message = "选择要保留的文件或文件夹，仅勾选本次扫描中属于这些订单的文件。"
        guard chooser.runModal() == .OK else { return }
        let items = chooser.urls.map(\.path)
        let selection = files.filter { file in
            items.contains { file.id == $0 || file.id.hasPrefix($0 + "/") }
        }
        if selection.isEmpty { issue = "选择内容不在本次扫描清单内。"; return }
        issue = nil
        chosen.formUnion(selection.map(\.id))
        search = ""
        mode = 2
    }
    func review(_ orders: [OrderRow]) {
        guard !preparing else { return }
        preparing = true
        issue = nil
        let keep = chosen
        Task {
            defer { preparing = false }
            do {
                plans = try await Task.detached(priority:.userInitiated) {
                    try RetentionChoice.plans(orders:orders,keeping:keep)
                }.value
                search = ""
                reviewKeep = false
            } catch { issue = error.localizedDescription }
        }
    }
}

struct RetentionPicker: View {
    @ObservedObject var model: Workspace
    let projects: [ProjectInfo]
    @StateObject private var edit = FinalEditor()
    private var orders: [OrderRow] {
        let ids = Set(projects.map(\.id))
        return model.orders.filter { row in row.projects.allSatisfy { ids.contains($0.id) } }
    }
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(edit.plans == nil ? "选择要保留的终稿" : "核对保留与隔离清单").font(SweeperType.title)
                Spacer()
                Button("取消") { model.tool = nil }.keyboardShortcut(.cancelAction)
            }
            Text(orders.map(\.name).joined(separator:"、")).font(SweeperType.heading).lineLimit(2)
            if let index = edit.index {
                if let plans = edit.plans { review(index,plans) }
                else { select(index).disabled(edit.preparing) }
                if let issue = edit.issue { Text(issue).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true) }
            } else {
                Spacer()
                ProgressView("正在识别交付件和受保护文件…")
                Spacer()
            }
        }.padding(22).frame(width:700,height:538).task { await edit.load(projects) }
    }

    private var search: some View {
        TextField("搜索名称或路径", text:$edit.search).textFieldStyle(.roundedBorder)
    }

    @ViewBuilder private func select(_ index: FinalIndex) -> some View {
        let candidates = index.candidates
        let matching = edit.mode == 0 ? candidates : edit.mode == 1 ? index.files : index.files.filter {edit.chosen.contains($0.id)}
        let shown = filtered(matching)
        Text("每个订单至少勾选一份终稿。建议优先采用 Agent 的终稿登记，再参考文件名。未勾选的普通文件将被隔离，请检查贴图、外参和源文件。")
            .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        Picker("范围",selection:$edit.mode) {
            Text("建议终稿 \(candidates.count)").tag(0)
            Text("全部文件 \(index.files.count)").tag(1)
            Text("已勾选 \(edit.chosen.count)").tag(2)
        }.labelsHidden().pickerStyle(.segmented)
        HStack {
            search
            Button("从访达选择…") { edit.chooseFolders(index.files) }
            Button("保留所示") { edit.chosen.formUnion(shown.map(\.id)) }.disabled(shown.isEmpty)
            Button("重选") { edit.chosen = []; edit.mode = 1 }.disabled(edit.chosen.isEmpty)
        }
        fileList(shown, forced:index.forced, checking:true)
        HStack {
            Text("已勾选 \(edit.chosen.count) 份，另有 \(index.forced.subtracting(edit.chosen).count) 份自动保留")
                .font(SweeperType.secondary)
            Spacer()
            if edit.preparing { ProgressView().controlSize(.small) }
            Button("核对清单…") { edit.review(orders) }
                .buttonStyle(.borderedProminent).controlSize(.large).disabled(edit.chosen.isEmpty)
        }
    }

    @ViewBuilder private func review(_ index: FinalIndex, _ plans: [RetentionPlan]) -> some View {
        let remove = plans.flatMap(\.remove)
        let keep = plans.flatMap(\.keep)
        Text("终稿和识别到的原件、依赖等保留在原路径。未扫描到的内容不动。其他文件只移到隔离区，可从「回收记录」恢复。")
            .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        Picker("清单",selection:$edit.reviewKeep) {
            Text("将隔离 \(remove.count) 份").tag(false)
            Text("将保留 \(keep.count) 份").tag(true)
        }.labelsHidden().pickerStyle(.segmented)
        search
        fileList(filtered(edit.reviewKeep ? keep : remove),forced:index.forced,checking:false)
        HStack {
            Button("返回修改") { edit.plans = nil; edit.search = "" }
            Spacer()
            Text("共隔离 \(sizeText(remove.reduce(0){ $0 + $1.bytes }))")
            Button("确认隔离 \(remove.count) 份") { model.commitRetention(plans) }
                .buttonStyle(.borderedProminent).controlSize(.large).disabled(remove.isEmpty)
        }
    }
    private func filtered(_ files:[SweepFile]) -> [SweepFile] {
        let text = edit.search.trimmingCharacters(in:.whitespacesAndNewlines)
        return text.isEmpty ? files : files.filter { $0.id.localizedCaseInsensitiveContains(text) }
    }
    @ViewBuilder private func fileList(_ files:[SweepFile], forced:Set<String>,checking:Bool) -> some View {
        if files.isEmpty {
            ContentUnavailableView("此范围没有文件",systemImage:"doc.text.magnifyingglass")
                .frame(maxHeight:.infinity)
        } else {
            ScrollView {
                LazyVStack(spacing:0) {
                    ForEach(files) { file in
                        HStack(spacing:10) {
                            if checking {
                                Toggle("保留 " + file.url.lastPathComponent,isOn:Binding(get:{edit.chosen.contains(file.id)},set:{ flag in
                                    if flag { edit.chosen.insert(file.id) } else { edit.chosen.remove(file.id) }
                                })).toggleStyle(.checkbox).labelsHidden()
                            }
                            VStack(alignment:.leading,spacing:4) {
                                Text(file.url.lastPathComponent).font(SweeperType.medium).lineLimit(1).truncationMode(.middle)
                                Text(file.displayPath).foregroundStyle(.secondary).font(SweeperType.secondary).lineLimit(1).truncationMode(.middle)
                            }.help(file.id)
                            Spacer()
                            if file.registryRole == "final" { Text("已登记终稿").font(SweeperType.secondary).foregroundStyle(.blue) }
                            if forced.contains(file.id) { Text("自动保留").font(SweeperType.secondary).foregroundStyle(.secondary) }
                            Text(sizeText(file.bytes)).font(SweeperType.secondary)
                            Button { NSWorkspace.shared.activateFileViewerSelecting([file.url]) } label: { Image(systemName:"magnifyingglass") }
                                .buttonStyle(.borderless).help("在访达中显示")
                        }.padding(.vertical,7)
                        Divider()
                    }
                }
            }.frame(minHeight:0,maxHeight:.infinity).id("\(edit.mode)/\(edit.search)/\(edit.reviewKeep)/\(checking)")
        }
    }
}
