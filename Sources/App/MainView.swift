import AppKit
import SwiftUI

extension Color {
    static var sea: Color { SweepPalette.blue }
    static var lagoon: Color { SweepPalette.emerald }
}

struct MainView: View {
    @ObservedObject var model: Workspace
    @Namespace private var actions
    private var motion = SweepMotion()
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(SidebarArea.allCases) { area in
                            if area == .settings { Divider().padding(.vertical, 8).padding(.horizontal, 8) }
                            side(area)
                        }
                    }.padding(.horizontal, 10).padding(.vertical, 8)
                        .modifier(SelectionLens(sidebar: true))
                        .animation(motion.move, value: model.page.area)
                }
                Button { model.page = .growth } label: {
                    DiskMeter(disk: model.disk)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .modifier(DiskGlass())
                .help("查看空间变化")
                .padding([.horizontal, .bottom], 10)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 196, max: 244)
        } detail: {
            // Keep the split view's safe area stable. Only the page yields space
            // when the selection or operation bar appears.
            VStack(spacing: 0) {
                if model.page.cleanupTab == .caches {
                    CacheScopeBar(workspace: model, cache: model.designCache)
                        .transition(motion.detail)
                }
                ZStack(alignment: .top) {
                    content
                        .id(model.page)
                        .transition(motion.detail)
                }
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
                .clipped()
                .animation(motion.move, value: model.page)
                if showsScanBar {
                    WorkspaceScanBar(model:model)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .frame(maxWidth:.infinity)
                        .transition(motion.reveal)
                } else if showsFooter {
                    footer
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity)
                        .transition(motion.reveal)
                }
            }
            .animation(motion.move, value: showsFooter)
            .animation(motion.response, value: showsScanBar)
            .navigationTitle(model.page == .growth ? "空间变化" : model.page.area.rawValue)
            .toolbar {
                if model.page.area == .cleanup {
                    ToolbarItem(placement: .principal) {
                        Picker("清理类型", selection: Binding(
                            get: { model.page.cleanupTab ?? .projects },
                            set: { model.openCleanup($0) }
                        )) {
                            ForEach(CleanupTab.allCases) { tab in Text(tab.rawValue).tag(tab) }
                        }.labelsHidden().pickerStyle(.segmented).fixedSize()
                    }
                } else if model.page.area == .workspaces {
                    ToolbarItem(placement: .principal) {
                        Picker("工作区内容", selection: $model.page) {
                            Text("扫描目录").tag(Page.locations)
                            Text("产物登记").tag(Page.registry)
                        }.labelsHidden().pickerStyle(.segmented).fixedSize()
                    }
                }
                if model.page == .growth {
                    ToolbarItem(placement: .navigation) {
                        Button { model.page = .home } label: {
                            Label("返回总览", systemImage: "chevron.left")
                        }.help("返回总览")
                    }
                }
                if model.page.area == .cleanup || model.page == .home {
                    ToolbarItem {
                        Button { model.page = .locations } label: {
                            ViewThatFits(in: .horizontal) {
                                Label(model.roots.count == 1 ? "1 个工作区" : model.scopeName, systemImage: "folder")
                                    .labelStyle(.titleAndIcon).fixedSize()
                                Label(model.roots.count.formatted(), systemImage: "folder")
                                    .labelStyle(.titleAndIcon).fixedSize()
                                Image(systemName: "folder")
                            }
                        }.disabled(model.locked).help(model.scopeDetail).accessibilityLabel(model.scopeDetail)
                    }
                }
                if model.page != .home && model.page.area != .settings && model.page != .registry && model.page != .recovery {
                    ToolbarItem {
                        Button {
                            if model.scanning { model.cancel() } else { model.scan() }
                        } label: {
                            Label(model.scanning ? "停止扫描" : "扫描工作区",
                                  systemImage: model.scanning ? "stop.fill" : "arrow.clockwise")
                        }.disabled(model.working || model.confirmation != nil)
                    }
                }
            }
        }
        .font(SweeperType.body)
        .environment(\.sweepScrollMemory, model.scrollMemory)
        .frame(minWidth: 890, minHeight: 600)
        .onAppear { model.openWindow = { openWindow(id: "main") } }
        .onChange(of: model.selected) { _, _ in
            if !model.working && model.message != nil && !model.selected.isEmpty { model.dismissMessage() }
        }
        .onChange(of: model.markedProjects) { _, ids in
            if !model.working && model.message != nil && !ids.isEmpty { model.dismissMessage() }
        }
        .onChange(of: model.page) { _, page in
            if !model.working { model.dismissMessage() }
            if page == .recovery { model.refreshAllHistory() }
        }
        .sheet(isPresented:$model.showScanReport) {
            if let inventory = model.inventory { ScanReport(model:model,inventory:inventory) }
        }
        .sheet(item: $model.confirmation) { request in
            ReviewSheet(model: model, request: request).font(SweeperType.body)
        }
        .sheet(item: $model.tool, onDismiss: { model.finishTool() }) { tool in
            switch tool {
            case .merge(let inventory): MergeSheet(model: model, inventory: inventory).font(SweeperType.body)
            case .dropped(let roots): DropPreview(model: model, roots: roots).font(SweeperType.body)
            case .retention(let projects): RetentionPicker(model: model, projects: projects).font(SweeperType.body)
            }
        }
        .alert("请核对", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("好") { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
    }

    private func side(_ area: SidebarArea) -> some View {
        let current = area == model.page.area
        return Button {
            model.openArea(area)
        } label: {
            HStack(spacing: 9) {
                Image(systemName: area.icon)
                    .symbolVariant(current ? .fill : .none)
                    .font(.system(size: 16, weight: .medium)).frame(width: 20)
                    .foregroundStyle(current ? Color.accentColor : Color.secondary)

                Text(area.rawValue).font(current ? SweeperType.heading : SweeperType.body)
                Spacer(minLength: 0)
                if area == .recovery && !model.chatBatches.isEmpty {
                    Text(model.chatBatches.count.formatted()).font(SweeperType.secondary).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .foregroundStyle(.primary)
            .contentShape(Rectangle())
        }
        .anchorPreference(key: SelectionAnchor.self, value: .bounds) { current ? $0 : nil }
        .accessibilityAddTraits(current ? .isSelected : [])
        .buttonStyle(SweepPress())
    }
    @ViewBuilder private var content: some View {
        switch model.page {
        case .registry: RegistryView(model:model.registry, selection:model.registrySelection)
        case .growth: SpaceView(monitor:model.monitor, model:model)
        case .designCache: DesignCacheView(model:model.designCache).disabled(model.working)
        case .locations: LocationsView(model: model)
        case .home: Dashboard(model: model)
        case .recovery: HistoryView(model: model)
        case .pet, .preferences: PreferencesView(model: model)
        default:
            if let inventory = model.inventory {
                FileBrowser(model: model, inventory: inventory)
            } else if model.scanning {
                VStack(spacing: 14) {
                    RobotStage(active:true, sleeping:false).frame(width:156, height:110)
                    ScanReadout(progress:model.scanProgress, style:.centered)
                    ScanButton(model:model)
                }.padding(24).frame(maxWidth:.infinity, maxHeight:.infinity)
            } else {
                ContentUnavailableView {
                    Label("还没有扫描结果", systemImage: "folder.badge.magnifyingglass")
                } description: {
                    Text("选择项目文件夹，查看空间占用和可以核对的文件。")
                } actions: { ScanButton(model: model) }
            }
        }
    }
    // Give the glass its own row. The table never scrolls underneath the text.
    private var showsScanBar: Bool {
        guard model.scanning else { return false }
        switch model.page {
        case .projects, .duplicates, .cache: return model.inventory != nil
        case .growth, .locations, .designCache: return true
        default: return false
        }
    }
    private var showsFooter: Bool {
        if model.working || model.message != nil { return true }
        return !model.selected.isEmpty && [.duplicates, .projects, .cache].contains(model.page)
    }
    private var footerState: Int {
        if model.working { return 1 }
        return model.message != nil ? 2 : 0
    }
    private var footer: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 10) {
                    if model.working {
                        ProgressView().controlSize(.small)
                        Text("正在核对并处理文件…")
                    } else if let result = model.message {
                        Label(result,systemImage:"checkmark.circle.fill").foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button { model.dismissMessage() } label: {
                            Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary)
                        }.buttonStyle(SweepPress()).help("关闭提示")
                    } else {
                        let bytes = model.selected.reduce(Int64(0)) { $0 + (model.inventory?.byPath[$1]?.bytes ?? 0) }
                        Text("已选 \(model.selected.count) 项，共 \(sizeText(bytes))")
                            .monospacedDigit().lineLimit(1).contentTransition(.numericText())
                        Button("清空选择") { model.selected = [] }.buttonStyle(SweepPress()).foregroundStyle(.secondary)
                    }
                }
                .modifier(ActionSurface())
                .glassEffectID("selection", in: actions)
                if !model.working && model.message == nil {
                    Button("核对清单…") { model.review() }
                        .buttonStyle(.glassProminent).controlSize(.large)
                        .glassEffectID("submit", in: actions)
                        .disabled(model.locked)
                } else if !model.working && model.offersHistory && model.page != .recovery {
                    Button("查看回收记录") { model.dismissMessage(); model.page = .recovery }
                        .buttonStyle(SweepGlass(height: 36))
                        .glassEffectID("submit", in: actions)
                }
            }
            .animation(motion.response,value:model.selected.count)
            .animation(motion.move,value:footerState)
        }
    }

}

private struct DiskGlass: ViewModifier {
    private var motion = SweepMotion()
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        content
            .background { if motion.solid { shape.fill(Color(nsColor: .controlBackgroundColor)) } }
            .glassEffect(motion.solid ? .identity : .regular.interactive(!motion.subdued), in: shape)
            .overlay {
                if motion.increased || motion.solid {
                    shape.strokeBorder(.primary.opacity(0.30), lineWidth: 0.5).allowsHitTesting(false)
                }
            }
    }
}

struct DiskMeter: View {
    private var motion = SweepMotion()
    let disk: DiskInfo
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("磁盘空间", systemImage: "internaldrive").font(SweeperType.medium)
            if disk.total > 0 {
                let used = max(0, min(1, 1 - Double(disk.free) / Double(disk.total)))
                ProgressView(value: used).tint(used > 0.9 ? Color.orange : Color.sea).animation(motion.move,value:used)
                Text("可用 \(sizeText(disk.free))")
                    .contentTransition(.numericText()).animation(motion.response,value:disk.free)
                    .font(SweeperType.secondary).monospacedDigit().foregroundStyle(.secondary)
                    .help("磁盘总容量 " + sizeText(disk.total))
            } else { Text("磁盘不可用").foregroundStyle(.secondary) }
        }
    }
}

struct ScanButton: View {
    @ObservedObject var model: Workspace
    var body: some View {
        Button {
            if model.scanning { model.cancel() } else { model.scan() }
        } label: {
            Label(model.scanning ? "停止扫描" : (model.inventory == nil ? "开始扫描" : "重新扫描"),
                  systemImage: model.scanning ? "stop.fill" : "viewfinder")
                .font(SweeperType.medium).padding(.horizontal, 10).padding(.vertical, 3)
        }.buttonStyle(.glassProminent).controlSize(.extraLarge).disabled(model.working)
    }
}
