import SwiftUI
import AppKit

private enum AgentName: String, CaseIterable {
    case codex, claude, antigravity

    var title: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude Code"
        case .antigravity: return "Antigravity"
        }
    }
}

private enum ArtifactRole: String, CaseIterable {
    case original, process, final, dependency, unknown

    var title: String {
        switch self {
        case .original: return "原始资料"
        case .process: return "过程文件"
        case .final: return "最终成果"
        case .dependency: return "依赖文件"
        case .unknown: return "未分类"
        }
    }

    var color: Color {
        switch self {
        case .original: return .blue
        case .process: return .secondary
        case .final: return .green
        case .dependency: return .orange
        case .unknown: return .secondary
        }
    }
}

private extension RegisteredFile {
    var agentName: String { AgentName(rawValue: client)?.title ?? client }
    var kind: ArtifactRole { ArtifactRole(rawValue: role) ?? .unknown }
    var projectKey: String { root + "\u{0}" + project }
    var displayProject: String {
        if !project.isEmpty { return project }
        if !root.isEmpty { return (root as NSString).lastPathComponent }
        return "未归入项目"
    }
    var sourceTitle: String {
        switch source {
        case "hook": return "自动登记"
        case "manual": return "手动登记"
        case "mcp": return "MCP"
        case "": return "来源未记录"
        default: return source
        }
    }
}

struct RegistryGroup: Identifiable, Sendable {
    let id: String
    let name: String
    let root: String
    var files: [RegisteredFile]

    /// Preserve the most recently updated project's position without merging namesakes.
    static func make(from records: [RegisteredFile], search: String, agent: String, role: String) -> [RegistryGroup] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var result: [RegistryGroup] = []
        var offsets: [String: Int] = [:]
        for record in records {
            if Task.isCancelled { return [] }
            guard agent.isEmpty || agent == record.client, role.isEmpty || role == record.kind.rawValue else { continue }
            if !query.isEmpty {
                let fields = [record.path, record.root, record.project, record.order, record.source,
                              record.sourceTitle, record.agentName, record.kind.title]
                guard fields.contains(where: { $0.localizedCaseInsensitiveContains(query) }) else { continue }
            }
            let id = record.projectKey
            if let index = offsets[id] {
                result[index].files.append(record)
            } else {
                offsets[id] = result.count
                result.append(RegistryGroup(id: id, name: record.displayProject, root: record.root, files: [record]))
            }
        }
        return result
    }
}

struct RegistryQuery: Equatable, Sendable {
    let revision: Date?
    let search: String
    let agent: String
    let role: String
}

@MainActor
final class RegistrySelection: ObservableObject {
    @Published var search = ""
    @Published var agent = ""
    @Published var role = ""
    @Published var collapsed: Set<String> = []
    @Published var revealError: String?
    @Published private(set) var groups: [RegistryGroup] = []
    @Published private(set) var shownQuery: RegistryQuery?

    func apply(_ query: RegistryQuery, to records: [RegisteredFile]) async {
        if !query.search.isEmpty && records.count > 1000 {
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        guard !Task.isCancelled else { return }
        let work = Task.detached(priority: .userInitiated) {
            RegistryGroup.make(from: records, search: query.search, agent: query.agent, role: query.role)
        }
        let result = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
        guard !Task.isCancelled else { return }
        groups = result
        shownQuery = query
    }

    func clear() {
        search = ""
        agent = ""
        role = ""
        collapsed = []
    }
}

struct RegistryView: View {
    @ObservedObject var model: RegistryModel
    @ObservedObject var selection: RegistrySelection

    var body: some View {
        let query = RegistryQuery(revision: model.lastRefresh, search: selection.search,
                                  agent: selection.agent, role: selection.role)
        let groups = selection.groups
        let count = groups.reduce(0) { $0 + $1.files.count }
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("本机登记 \(model.total.formatted()) 项").font(SweeperType.title).lineLimit(1)
                Spacer()
                if model.isRefreshing { ProgressView().controlSize(.small) }
                Button { model.refresh() } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.glass).disabled(model.isRefreshing)
            }

            connections
            if let message = model.lastError {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(message)
                        if let last = model.lastRefresh {
                            Text("当前显示 \(last.formatted(date: .abbreviated, time: .standard)) 的快照")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(SweeperType.secondary)
                }
            }
            filters.disabled(model.artifacts.isEmpty)
            if query != selection.shownQuery && (groups.isEmpty || query.revision == selection.shownQuery?.revision) {
                ProgressView().controlSize(.small)
                    .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            } else if groups.isEmpty || model.artifacts.isEmpty {
                empty
                    .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            } else {
                HStack {
                    Text("\(groups.count.formatted()) 个项目，显示 \(count.formatted()) 项")
                        .font(SweeperType.secondary).foregroundStyle(.secondary)
                    Spacer()
                    if groups.count > 1 {
                        Button(selection.collapsed.isEmpty ? "全部收起" : "全部展开") {
                            selection.collapsed = selection.collapsed.isEmpty ? Set(groups.map(\.id)) : []
                        }
                        .buttonStyle(.link).font(SweeperType.secondary)
                    }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(groups) { group in
                            projectHeader(group)
                            if !selection.collapsed.contains(group.id) {
                                ForEach(group.files) { record in
                                    fileRow(record)
                                    Divider().padding(.leading, 28)
                                }
                            }
                        }
                    }
                    .padding(.bottom, 16)
                }
                .frame(minHeight: 0, maxHeight: .infinity)
                .rememberScroll(key: "registry/" + [selection.search, selection.agent, selection.role].joined(separator:"/"))
                .id([selection.search, selection.agent, selection.role])
            }
        }
        .padding(.horizontal, 22).padding(.top, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { model.start() }
        .task(id: query) { await selection.apply(query, to: model.artifacts) }
        .onChange(of: [selection.search, selection.agent, selection.role]) { _, _ in
            selection.collapsed = []
        }
        .alert("无法在访达中定位", isPresented: Binding(
            get: { selection.revealError != nil },
            set: { if !$0 { selection.revealError = nil } }
        )) {
            Button("好") { selection.revealError = nil }
        } message: { Text(selection.revealError ?? "") }
    }

    private var connections: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("最近连接").font(SweeperType.secondary).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                ForEach(AgentName.allCases, id: \.self) { agent in
                    if agent != .codex { Divider().frame(height: 32) }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(agent.title).font(SweeperType.medium)
                        Text(timestamp(model.connections[agent.rawValue], missing: "暂无记录"))
                            .font(SweeperType.secondary).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 16))
    }

    private var filters: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索项目或路径", text: $selection.search).textFieldStyle(.plain)
                if !selection.search.isEmpty {
                    Button { selection.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清空搜索")
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7).glassEffect()
            Picker("登记端", selection: $selection.agent) {
                Text("全部登记端").tag("")
                ForEach(AgentName.allCases, id: \.self) { agent in Text(agent.title).tag(agent.rawValue) }
            }
            .frame(width: 126)
            Picker("文件角色", selection: $selection.role) {
                Text("全部角色").tag("")
                ForEach(ArtifactRole.allCases, id: \.self) { role in Text(role.title).tag(role.rawValue) }
            }
            .frame(width: 106)
        }
        .pickerStyle(.menu).labelsHidden()
    }

    @ViewBuilder private var empty: some View {
        if model.isRefreshing {
            Text("正在读取登记记录…").foregroundStyle(.secondary)
        } else if model.lastError != nil && model.artifacts.isEmpty {
            Label("暂时无法显示登记记录", systemImage: "doc.badge.clock").foregroundStyle(.secondary)
        } else if !model.artifacts.isEmpty {
            VStack(spacing: 12) {
                Label("没有符合条件的文件", systemImage: "magnifyingglass").font(SweeperType.heading)
                Button("清除筛选") { selection.clear() }
            }
        } else {
            VStack(spacing: 9) {
                Image(systemName: "tray").font(.largeTitle).foregroundStyle(.secondary)
                Text(model.isInstalled ? "还没有登记文件" : "未找到本机登记工具").font(SweeperType.heading)
                Text(model.isInstalled ? "连接的工具登记产物后，文件会按项目显示在这里。" : "安装登记工具后，点击刷新即可读取本机记录。")
                    .font(SweeperType.secondary).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
    }

    private func projectHeader(_ group: RegistryGroup) -> some View {
        let collapsed = selection.collapsed.contains(group.id)
        return Button {
            if collapsed { selection.collapsed.remove(group.id) }
            else { selection.collapsed.insert(group.id) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(SweeperType.badge).frame(width: 12).foregroundStyle(.secondary)
                Image(systemName: "folder.fill").foregroundStyle(Color.accentColor).font(.title3)
                VStack(alignment: .leading, spacing: 3) {
                    Text(group.name).font(SweeperType.heading)
                    if !group.root.isEmpty { Text(group.root).font(SweeperType.secondary).foregroundStyle(.secondary) }
                }.lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                Text("\(group.files.count.formatted()) 项").font(SweeperType.secondary).foregroundStyle(.secondary).fixedSize()
            }
            .padding(.horizontal, 10).padding(.vertical, 9)
            .background(.quaternary.opacity(0.42), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).padding(.bottom, 2).padding(.top, 6)
        .help(group.root)
    }

    private func fileRow(_ file: RegisteredFile) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Text((file.path as NSString).lastPathComponent).font(SweeperType.medium).truncationMode(.middle)
                    Text(file.kind.title).font(SweeperType.secondary).foregroundStyle(file.kind.color)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(file.kind.color.opacity(0.1), in: Capsule()).fixedSize()
                }
                Text(file.path).truncationMode(.middle).font(SweeperType.secondary).foregroundStyle(.secondary)
                Text([file.agentName, file.sourceTitle, file.order].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(SweeperType.secondary).foregroundStyle(.secondary)
            }
            .lineLimit(1).help(file.path)
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 5) {
                Text(file.bytes.formatted(.byteCount(style: .file))).font(SweeperType.medium)
                Text(timestamp(file.updated, missing: "时间未记录")).font(SweeperType.secondary).foregroundStyle(.secondary)
            }
            .monospacedDigit().fixedSize()
            Button {
                guard file.path.hasPrefix("/"), !file.path.contains("\u{0}"),
                      FileManager.default.fileExists(atPath: file.path) else {
                    selection.revealError = "文件已移走或无法访问。\n" + file.path
                    return
                }
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)])
            } label: {
                Label("在访达中定位", systemImage: "magnifyingglass").labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless).help("在访达中定位")
        }
        .padding(.leading, 28).padding(.trailing, 8).padding(.vertical, 10)
    }

    private func timestamp(_ seconds: Double?, missing: String) -> String {
        guard let seconds, seconds > 0 else { return missing }
        return Date(timeIntervalSince1970: seconds)
            .formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute())
    }
}
