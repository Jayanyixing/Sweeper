import SwiftUI

struct ProjectSearch: View {
    @Binding var text: String
    let prompt: String
    var request: Int = 0
    @FocusState private var focused: Bool
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $text).textFieldStyle(.plain).focused($focused)
                .task(id:request) {
                    guard request > 0 else { return }
                    // When ⌘F also switches panes the field is attached next run loop.
                    // Wait for that commit before asking SwiftUI to make it first responder.
                    await withCheckedContinuation { continuation in
                        DispatchQueue.main.async { continuation.resume() }
                    }
                    if !Task.isCancelled { focused = true }
                }
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清空搜索")
            }
        }
        .padding(.horizontal, 10).frame(minHeight: 28)
        .background(.primary.opacity(0.07), in: .rect(cornerRadius: 10, style: .continuous))
        .overlay {
            if focused {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 1).allowsHitTesting(false)
            }
        }
    }
}

struct ProjectList: View {
    @ObservedObject var model: Workspace
    let inventory: Inventory
    @Namespace private var actions
    private var motion = SweepMotion()
    private var term: String { model.keyword.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var filter: Binding<Int> {
        Binding(get: {
            if model.readOnlyFilter { return 4 }
            guard let phase = model.projectFilter else { return 0 }
            return (ProjectPhase.allCases.firstIndex(of: phase) ?? 0) + 1
        }, set: { choice in
            model.projectFilter = (1...3).contains(choice) ? ProjectPhase.allCases[choice - 1] : nil
            model.readOnlyFilter = choice == 4
        })
    }

    var body: some View {
        let results = ProjectResults(model)
        let visible = Set(results.items.map(\.id))
        let hasInspector = model.project.map(visible.contains) == true
        VStack(spacing: 0) {
            header(results)
            GeometryReader { proxy in
                let width = min(392, max(320, (proxy.size.width * 0.425).rounded()))
                let inset = min(width, max(0, proxy.size.width - 350))
                ZStack(alignment: .trailing) {
                    if results.items.isEmpty {
                        ContentUnavailableView {
                            Label("没有匹配的项目", systemImage:"folder")
                        } actions: {
                            if !term.isEmpty || filter.wrappedValue != 0 || !model.facets.isEmpty {
                                Button("显示全部项目") { model.openProjects() }
                            }
                        }
                    } else {
                        ProjectTable(model:model, results:results)
                            .frame(maxWidth:.infinity,maxHeight:.infinity)
                            .padding(.trailing, hasInspector ? inset : 0)
                    }
                    if hasInspector, let id = model.project {
                        ProjectInspector(model:model, inventory:inventory, id:id)
                            .frame(width:width)
                            .frame(maxHeight:.infinity,alignment:.top)
                            .background(Color(nsColor:.controlBackgroundColor))
                            .overlay(alignment:.leading) { Rectangle().fill(Color(nsColor:.separatorColor)).frame(width:0.5) }
                            .shadow(color:inset < width ? .black.opacity(0.09) : .clear, radius:9, x:-4)
                            .transition(motion.subdued ? .opacity : .move(edge:.trailing).combined(with:.opacity))
                    }
                }
                .frame(width:proxy.size.width, height:proxy.size.height, alignment:.trailing)
                .animation(motion.subdued ? nil : .spring(response:0.35,dampingFraction:1), value:hasInspector)
                .clipped()
            }

            if model.message == nil && !model.working && !model.scanning && model.selected.isEmpty,
               !results.selected.isEmpty || (!hasInspector && !results.closed.isEmpty && model.markedProjects.isEmpty) {
                projectActions(results).transition(motion.reveal)
            }
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
        .animation(motion.response, value:results.selected.isEmpty)
        .onDisappear { model.findRequest = 0 }
        .onChange(of: results.allowed, initial:true) { _, allowed in
            if !model.markedProjects.isSubset(of:allowed) { model.markedProjects.formIntersection(allowed) }
        }
        .onChange(of: visible, initial:true) { _, visibleIDs in
            if let id = model.project, !visibleIDs.contains(id) { model.project = nil }
        }
    }

    private func header(_ results: ProjectResults) -> some View {
        VStack(alignment:.leading,spacing:10) {
            HStack(spacing:12) {
                Text("\(results.items.count.formatted()) 个项目").font(SweeperType.title)
                    .monospacedDigit().contentTransition(.numericText()).lineLimit(1)
                if !results.clusters.isEmpty {
                    Text("\(results.clusters.count) 个分组").font(SweeperType.secondary).foregroundStyle(.secondary)
                        .help("按登记订单或 Agent 任务目录归组展示，不改变清理范围。")
                }
                Spacer(minLength:4)
                if model.unavailableRoots.isEmpty {
                    Button {
                        model.showScanReport = true
                    } label: {
                        Image(systemName:inventory.diagnostics.issueCount==0 ? "doc.text.magnifyingglass" : "exclamationmark.triangle.fill")
                            .foregroundStyle(inventory.diagnostics.issueCount==0 ? Color.secondary : Color.orange)
                            .frame(width:28,height:28)
                    }
                    .buttonStyle(.plain).accessibilityLabel("扫描报告").help("查看扫描报告（⌥⌘I）")
                    .disabled(model.locked)
                }
                Button("合并订单",systemImage:"square.stack.3d.up") { model.tool = .merge(inventory) }
                    .buttonStyle(SweepGlass()).disabled(model.locked)
                ProjectSearch(text:$model.keyword, prompt:"搜索项目或路径",request:model.findRequest).frame(minWidth:132,idealWidth:185,maxWidth:220)
            }
            HStack(spacing:12) {
                let all = !results.allowed.isEmpty && results.allowed.isSubset(of:model.markedProjects)
                Button { model.toggleVisibleProjects() } label: {
                    Label(all ? "取消全选" : "全选", systemImage: all ? "checkmark.square.fill" :
                            results.selected.isEmpty ? "square" : "minus.square.fill")
                        .foregroundStyle(all || !results.selected.isEmpty ? Color.accentColor : Color.primary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(SweepPress()).disabled(results.allowed.isEmpty)
                .help("当前可选 \(results.allowed.count) 项。跳过进行中、只读和范围不明确的项目。")
                ProjectFilterMenu(model:model)
                Spacer(minLength:0)
                ViewThatFits(in:.horizontal) {
                    phasePicker(results).pickerStyle(.segmented).fixedSize()
                    phasePicker(results).pickerStyle(.menu).fixedSize()
                }
            }.frame(minHeight:28)
            if !model.facets.isEmpty {
                FilterStrip(model:model, bytes:results.items.reduce(0){$0+$1.bytes})
            }
            if !model.unavailableRoots.isEmpty {
                Button { model.showScanReport = true } label: {
                    Label("\(model.unavailableRoots.count) 个工作区未扫描，查看详情",systemImage:"exclamationmark.triangle")
                        .foregroundStyle(.orange).font(SweeperType.secondary)
                }.buttonStyle(.plain)
            }
            if ["psd",".psd","psb",".psb"].contains(term.lowercased()), let report=model.artwork.report {
                let ext=term.lowercased().trimmingCharacters(in:CharacterSet(charactersIn:"."))
                let matches=report.files.filter { $0.url.pathExtension.lowercased() == ext }
                Text("共 \(matches.count) 份 \(ext.uppercased())，占用 \(sizeText(matches.reduce(0){$0+$1.allocated}))。整单清理包含项目的全部文件。")
                    .font(SweeperType.secondary).foregroundStyle(.secondary)
            }
        }.padding(.top,14).padding(.horizontal,18).padding(.bottom,10)
    }

    private func phasePicker(_ results: ProjectResults) -> some View {
        Picker("状态筛选",selection:filter) {
            Text("全部 \(results.count)").tag(0)
            ForEach(Array(ProjectPhase.allCases.enumerated()),id:\.offset) { index, phase in
                Text("\(phase.rawValue) \(results.counts[phase,default:0])").tag(index + 1)
            }
            if results.readOnlyCount > 0 || model.readOnlyFilter {
                Text("只读 \(results.readOnlyCount)").tag(4)
            }
        }
        .labelsHidden()
    }

    // Keep the summary in place. Its neighbours merge or separate as the
    // selection changes, without a glass backdrop beneath the whole group.
    private func projectActions(_ results: ProjectResults) -> some View {
        let selected = !results.selected.isEmpty
        let projects = selected ? results.selected : results.closed
        let bytes = projects.reduce(Int64(0)) { $0 + $1.bytes }
        let pending = selected && results.pending > 0
        return GlassRow {
            HStack(spacing: 10) {
                if selected {
                    Button { model.markedProjects.removeAll() } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            .font(.title3).frame(width: 20, height: 20).contentShape(Circle())
                    }.buttonStyle(SweepPress()).help("清空选择").accessibilityLabel("清空选择")
                } else {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(selected ? "已选" : "已结单") \(projects.count) 项  ·  \(sizeText(bytes))")
                        .font(SweeperType.medium).monospacedDigit()
                        .contentTransition(motion.subdued ? .identity : .numericText())
                    if pending {
                        Text("\(results.pending) 项待确认，结单后可批量删除")
                            .font(SweeperType.secondary).foregroundStyle(.secondary)
                    }
                }
            }
            .modifier(ActionSurface())
            .glassEffectID("scope", in: actions)
            if pending {
                Button("标为已结单") { model.closeCheckedProjects() }
                    .buttonStyle(.glassProminent).controlSize(.extraLarge)
                    .glassEffectID("close", in: actions)
                    .help("确认所选 \(results.pending) 项已完成，不移动文件。")
            } else if selected {
                Button("仅留终稿…") { model.reviewCheckedProjects(keep: true) }
                    .buttonStyle(SweepGlass(height: 36))
                    .glassEffectID("keep", in: actions)
                Button("删除所选…", role: .destructive) { model.reviewCheckedProjects(keep: false) }
                    .buttonStyle(SweepGlass(height: 36))
                    .glassEffectID("delete", in: actions)
            } else {
                Button("删除已结单…", role: .destructive) { model.reviewClosedProjects(projects) }
                    .buttonStyle(SweepGlass(height: 36))
                    .glassEffectID("delete", in: actions)
                    .help("核对当前结果中 \(projects.count) 个已结单项目的完整清单")
            }
        }
        .animation(motion.response, value: pending)
        .animation(motion.response, value: selected)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 16).padding(.vertical, 12)
    }
}
