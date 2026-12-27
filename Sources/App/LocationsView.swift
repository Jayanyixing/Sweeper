import SwiftUI

struct LocationsView: View {
    @ObservedObject var model: Workspace
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("扫描范围").font(SweeperType.title)
                Spacer()
                GlassRow {
                    Button("查找 CAD 目录") { model.findCAD() }.disabled(model.discovering)
                    Button("添加文件夹…", systemImage: "folder.badge.plus") { model.choose() }
                }.buttonStyle(SweepGlass())
            }.disabled(model.locked)
            HStack {
                Text("跨工作区比对重复文件，每个工作区至少保留一份。")
                    .foregroundStyle(.secondary)
                Spacer()
                if model.inventory != nil {
                    Button("扫描报告",systemImage:"doc.text.magnifyingglass") { model.showScanReport = true }
                        .buttonStyle(.link).disabled(model.locked)
                }
            }
            if !model.unavailableRoots.isEmpty {
                Label("有 \(model.unavailableRoots.count) 个工作区未计入扫描。检查设备连接和文件夹权限后可直接重扫。",systemImage:"exclamationmark.triangle")
                    .font(SweeperType.secondary).foregroundStyle(.orange)
            }
            if model.discovering {
                HStack { ProgressView().controlSize(.small); Text("正在查找 CAD 工作目录…") }
            } else if let hint = model.discoveryHint { Text(hint).foregroundStyle(.secondary) }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(model.locations, id: \.path) { url in
                        location(url)
                        Divider().padding(.leading, 44)
                    }
                }
            }.rememberScroll(model, key:"locations")
            SupplementalFolders(model: model.artwork, roots: model.roots).disabled(model.locked)
            Text("停用或移除只改变扫描范围。重新启用同一目录后，可以继续查看此前的回收记录。")
                .foregroundStyle(.secondary).font(SweeperType.secondary)
            HStack {
                Text("已启用 \(model.roots.count) 个工作区").font(SweeperType.medium)
                Spacer()
                Button("扫描所选工作区") { model.page = .home; model.scan() }
                    .buttonStyle(.glassProminent).controlSize(.large).disabled(model.locked || model.roots.isEmpty)
            }
        }.padding(24)
    }

    private func location(_ url: URL) -> some View {
        let enabled = model.roots.contains(url)
        let unavailable = model.unavailableRoots.contains(url)
        let report = model.inventory?.diagnostics.workspaces.first { $0.workspace == url }
        return HStack(spacing: 14) {
            Image(systemName: unavailable ? "folder.badge.questionmark" : "folder.fill").font(.title).foregroundStyle(unavailable ? Color.orange : (enabled ? Color.sea : Color.secondary))
            VStack(alignment: .leading, spacing: 5) {
                Text(Locations.label(url)).font(SweeperType.heading).lineLimit(1).truncationMode(.middle)
                Text(Locations.abbreviate(url)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary).font(SweeperType.secondary).help(url.path).textSelection(.enabled)
            }
            Spacer()
            if unavailable {
                Text("未扫描").foregroundStyle(.orange).font(SweeperType.medium)
            } else if enabled, let inventory = model.inventory {
                VStack(alignment:.trailing,spacing:4) {
                    Text(sizeText(inventory.storage[url] ?? 0)).monospacedDigit()
                    if let report, report.issueCount > 0 {
                        Text("\(report.issueCount) 项需核对").font(SweeperType.secondary).foregroundStyle(.orange)
                    }
                }
                Button { model.openProjects(matching:ProjectFacets(workspace:url)) } label: {
                    Image(systemName:"arrow.up.right.circle").font(.title3)
                }.buttonStyle(.borderless).help("查看此工作区的项目").accessibilityLabel("查看" + Locations.label(url) + "的项目")
            }
            if !enabled {
                Button("移除") { model.forget(url) }.buttonStyle(.borderless)
            }
            Toggle(Locations.label(url), isOn: Binding(get: { enabled }, set: { model.toggle(url, $0) }))
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
        }.padding(.vertical, 13).disabled(model.locked)
    }
}
