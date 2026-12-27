import SwiftUI

struct ProjectFilterMenu: View {
    @ObservedObject var model: Workspace
    var body: some View {
        Menu {
            Picker("工作区",selection:$model.facets.workspace) {
                Text("全部工作区").tag(nil as URL?)
                ForEach(model.roots,id:\.path) { url in
                    Text(Locations.abbreviate(url)).tag(Optional(url))
                }
            }
            Picker("项目占用",selection:$model.facets.size) {
                ForEach(ProjectSize.allCases,id:\.self) { Text($0.title).tag($0) }
            }
            Picker("最后修改",selection:$model.facets.age) {
                ForEach(ProjectAge.allCases,id:\.self) { Text($0.title).tag($0) }
            }
            Picker("包含文件",selection:$model.facets.format) {
                ForEach(ProjectFormat.allCases,id:\.self) { Text($0.rawValue).tag($0) }
            }
            Divider()
            Button("清除附加筛选") { model.facets = ProjectFacets() }.disabled(model.facets.isEmpty)
        } label: {
            Image(systemName:model.facets.isEmpty ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                .font(.title3).foregroundStyle(model.facets.isEmpty ? Color.secondary : Color.accentColor)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("筛选工作区、大小、修改时间和文件类型")
        .help("按工作区、项目占用、修改时间和文件类型筛选")
    }
}

struct FilterStrip: View {
    @ObservedObject var model: Workspace
    let bytes: Int64
    var body: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal,showsIndicators:false) {
                HStack(spacing:6) {
                    if let root = model.facets.workspace {
                        token(Locations.label(root)) { model.facets.workspace = nil }
                            .help(Locations.abbreviate(root))
                    }
                    if model.facets.size != .any { token(model.facets.size.title) { model.facets.size = .any } }
                    if model.facets.age != .any { token(model.facets.age.title) { model.facets.age = .any } }
                    if model.facets.format != .any { token(model.facets.format.rawValue) { model.facets.format = .any } }
                }
            }
            Text("共 \(sizeText(bytes))").font(SweeperType.medium).monospacedDigit().fixedSize()
            Button("清除筛选") { model.facets = ProjectFacets() }.buttonStyle(.link).fixedSize()
        }.help("按完整订单计算，筛选不会缩小订单内的清理范围。")
    }
    private func token(_ title:String,action:@escaping ()->Void) -> some View {
        Button(action:action) {
            HStack(spacing:5) {
                Text(title).lineLimit(1).truncationMode(.middle).frame(maxWidth:176)
                Image(systemName:"xmark").font(.system(size:9,weight:.semibold))
            }.font(SweeperType.secondary).foregroundStyle(Color.accentColor)
             .padding(.horizontal,9).padding(.vertical,5)
             .background(Color.accentColor.opacity(0.10),in:.capsule)
        }.buttonStyle(SweepPress()).accessibilityLabel("移除筛选，" + title)
    }
}
