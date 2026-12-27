import SwiftUI
import AppKit

struct ScanReport: View {
    @ObservedObject var model:Workspace
    let inventory:Inventory
    private var diagnostics:ScanDiagnostics { inventory.diagnostics }

    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                VStack(alignment:.leading,spacing:4) {
                    Text("扫描报告").font(SweeperType.title)
                    Text(inventory.scanned.formatted(date:.abbreviated,time:.standard))
                        .font(SweeperType.secondary).foregroundStyle(.secondary)
                }
                Spacer()
                Button("完成") { model.showScanReport = false }.keyboardShortcut(.cancelAction)
            }
            HStack(spacing:16) {
                value("完成的工作区","\(diagnostics.workspaces.count) / \(model.roots.count)")
                value("全文校验","\(diagnostics.verifiedFiles.formatted()) 份")
                value("比对读取量",sizeText(diagnostics.bytesRead))
                value("扫描用时",String(format:"%.1f 秒",model.latestScanDuration))
            }
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    if !model.unavailableRoots.isEmpty {
                        Label("以下工作区未计入本次结果",systemImage:"exclamationmark.triangle.fill")
                            .foregroundStyle(.orange).font(SweeperType.heading)
                        ForEach(model.unavailableRoots,id:\.path) { url in
                            Text(Locations.abbreviate(url)).textSelection(.enabled)
                        }
                        Text("请检查外置磁盘、文件夹权限和原路径，再重新扫描。原有项目状态和授权范围均已保留。")
                            .font(SweeperType.secondary).foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("跳过的文件和目录").font(SweeperType.heading)
                        Spacer()
                        Text("共 \(diagnostics.skipped.formatted()) 项").foregroundStyle(.secondary)
                    }
                    if diagnostics.skipped == 0 {
                        Text("未跳过文件或目录").foregroundStyle(.secondary)
                    }
                    ForEach(ScanSkipReason.allCases,id:\.rawValue) { reason in
                        let count=diagnostics.counts[reason,default:0]
                        if count > 0 {
                            HStack(spacing:10) {
                                Text(reason.title).foregroundStyle(reason.isIssue ? Color.orange : .primary)
                                    .frame(width:100,alignment:.leading)
                                ProgressView(value:Double(count),total:Double(max(1,diagnostics.skipped)))
                                    .tint(reason.isIssue ? .orange : .accentColor)
                                Text(count.formatted()).monospacedDigit().frame(minWidth:60,alignment:.trailing)
                            }
                        }
                    }
                    Text("目录按一项计数。比对读取量包含抽样和全文校验的读取，不能作为可释放空间。扫描后移动的项目会更新当前列表，报告保留扫描时的统计。")
                        .foregroundStyle(.secondary).font(SweeperType.secondary)
                    Divider().padding(.vertical,2)
                    HStack {
                        Text("工作区明细").font(SweeperType.heading)
                        Spacer()
                        Text("\(diagnostics.issueCount.formatted()) 项需核对")
                            .foregroundStyle(diagnostics.issueCount == 0 ? Color.secondary : .orange)
                            .monospacedDigit()
                    }
                    ForEach(diagnostics.workspaces.sorted { a,b in
                        a.issueCount == b.issueCount ? a.fileCount > b.fileCount : a.issueCount > b.issueCount
                    },id:\.workspace.path) { group in
                        DisclosureGroup {
                            VStack(alignment:.leading,spacing:6) {
                                Text(Locations.abbreviate(group.workspace)).textSelection(.enabled)
                                Text("抽样 \(group.sampledFiles) 份，全文校验 \(group.verifiedFiles) 份，读取 \(sizeText(group.bytesRead))")
                                let reasons = ScanSkipReason.allCases.compactMap { key in
                                    group.counts[key].map { "\(key.title) \($0)" }
                                }
                                if !reasons.isEmpty { Text(reasons.joined(separator:"  ·  ")) }
                                ForEach(Array(group.issues.enumerated()),id:\.offset) { _, issue in
                                    Label(issue.reason.title + "  " + issue.location,systemImage:issue.isDirectory ? "folder" : "doc")
                                }
                                if group.issueCount > group.issues.count { Text("只显示前 \(group.issues.count) 项异常") }
                                Button("在访达中查看工作区") { NSWorkspace.shared.activateFileViewerSelecting([group.workspace]) }
                                    .buttonStyle(.link)
                            }.font(SweeperType.secondary).foregroundStyle(.secondary)
                            .frame(maxWidth:.infinity,alignment:.leading).padding(.top,5)
                        } label: {
                            HStack {
                                Text(Locations.label(group.workspace)).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text("\(group.fileCount.formatted()) 个文件").monospacedDigit().foregroundStyle(.secondary)
                                if group.issueCount > 0 {
                                    Label(String(group.issueCount),systemImage:"exclamationmark.triangle")
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                }.padding(.trailing,10).frame(maxWidth:.infinity,alignment:.leading)
            }
            Divider()
            HStack {
                Button("管理工作区") { model.showScanReport = false; model.page = .locations }
                Spacer()
                Button("重新扫描", systemImage:"arrow.clockwise") {
                    model.showScanReport = false
                    model.scan()
                }.buttonStyle(.glassProminent).disabled(model.busy)
            }
        }.padding(24).frame(width:610,height:512).font(SweeperType.body)
    }

    private func value(_ title:String,_ number:String) -> some View {
        VStack(alignment:.leading,spacing:5) {
            Text(title).font(SweeperType.secondary).foregroundStyle(.secondary)
            Text(number).font(SweeperType.title).monospacedDigit().lineLimit(1)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}
