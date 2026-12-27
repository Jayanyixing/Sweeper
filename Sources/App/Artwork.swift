import SwiftUI
import AppKit

extension ArtworkIndex {
    var used: Int64 { files.reduce(0) { $0 + $1.allocated } }
}

@MainActor
final class ArtworkModel: ObservableObject {
    @Published private(set) var report: ArtworkIndex?
    @Published private(set) var loading = false
    @Published private(set) var extra: [URL]
    @Published var error: String?
    private var task: Task<Void,Never>?
    private var revision = UUID()
    private let preferences: UserDefaults
    private static let preference = "readOnlyArtworkFolders"
    init(preferences:UserDefaults, includeDesktop:Bool) {
        self.preferences = preferences
        if let saved = preferences.stringArray(forKey:Self.preference) {
            extra = Locations.unique(saved.map { URL(fileURLWithPath:$0,isDirectory:true) })
        } else {
            let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/接单项目",isDirectory:true)
            extra = includeDesktop ? [folder] : []
        }
    }
    func invalidate() {
        cancel()
        report = nil
    }
    func cancel() {
        task?.cancel()
        revision = UUID()
        loading = false
    }
    func refresh(roots:[URL]) {
        cancel()
        let ticket = revision
        let extras = extra
        loading = true
        error = nil
        task = Task { [weak self] in
            let worker = Task.detached(priority:.utility) {
                try ArtworkIndex.scan(roots:roots,supplemental:extras)
            }
            do {
                let index = try await withTaskCancellationHandler(operation:{ try await worker.value },
                                                                  onCancel:{ worker.cancel() })
                guard let self, self.revision == ticket else { return }
                self.report = index
                self.loading = false
            } catch {
                guard let self, self.revision == ticket, !Task.isCancelled else { return }
                self.error = "未能核对 PSD 与 PSB。请检查目录权限。"
                self.loading = false
            }
        }
    }
    func add(roots:[URL]) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "加入只读盘点"
        panel.message = "只统计 PSD、PSB，不启用整单删除或 Agent 登记。"
        guard panel.runModal() == .OK else { return }
        guard panel.urls.allSatisfy(ArtworkIndex.allowedRoot) else {
            error = "请选择具体的项目目录，避开系统文件夹、主目录、应用和链接。"
            return
        }
        extra = Locations.unique(extra + panel.urls.filter { !roots.contains($0) })
        update(roots)
    }
    func forget(_ url: URL, roots:[URL]) {
        extra.removeAll { $0 == url }
        update(roots)
    }
    private func update(_ roots:[URL]) {
        preferences.set(extra.map(\.path),forKey:Self.preference)
        refresh(roots:roots)
    }
}

struct SupplementalFolders: View {
    @ObservedObject var model: ArtworkModel
    let roots: [URL]
    var body: some View {
        HStack(spacing: 10) {
            Menu {
                Button("添加只读目录…") { model.add(roots: roots) }
                ForEach(model.extra, id: \.path) { url in
                    Menu(Locations.abbreviate(url)) {
                        Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        Button("移出盘点范围") { model.forget(url, roots: roots) }
                    }
                }
                Divider()
                Button("刷新源文件统计") { model.refresh(roots: roots) }.disabled(model.loading)
                if let index = model.report, !index.inaccessible.isEmpty {
                    Menu("无法读取的目录（\(index.inaccessible.count)）") {
                        ForEach(index.inaccessible, id: \.path) { url in
                            Button(Locations.abbreviate(url)) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        }
                    }
                }
            } label: { Label("只读目录 \(model.extra.count)",systemImage: "folder.badge.gearshape") }
                .fixedSize()
            if model.loading {
                ProgressView().controlSize(.small)
            } else if let index = model.report {
                Text("含 \(index.files.count) 份 PSD / PSB，共 \(sizeText(index.used))")
                    .monospacedDigit().font(SweeperType.secondary).foregroundStyle(.secondary)
                    .help("工作区与只读目录合计，已按文件去重。工作区内的源文件已包含在相应项目中。")
                if !index.inaccessible.isEmpty {
                    Label("\(index.inaccessible.count) 个位置无法读取",systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).font(SweeperType.secondary)
                }
            } else {
                Text("补充目录仅盘点 PSD 和 PSB，不用于清理或登记。")
                    .font(SweeperType.secondary).foregroundStyle(.secondary)
            }
        }
        .alert("请核对目录",isPresented:Binding(get:{ model.error != nil },set:{ if !$0 {model.error=nil} })) {
            Button("好") { model.error=nil }
        } message: { Text(model.error ?? "") }
    }
}

/// Hidden source files supplement the detail list without becoming cleanup choices.
enum ProjectDocument: Identifiable {
    case scanned(SweepFile)
    case source(ArtworkFile)

    var id: String {
        switch self {
        case .scanned(let file): file.id
        case .source(let file): file.id
        }
    }
    var bytes: Int64 {
        switch self {
        case .scanned(let file): file.bytes
        case .source(let file): file.bytes
        }
    }
    static func documents(_ files: [SweepFile], adding sources: [ArtworkFile]) -> [ProjectDocument] {
        guard !sources.isEmpty else { return files.map(Self.scanned) }
        let scanned = Set(files.lazy.map(\.id))
        let additional = sources.filter { !scanned.contains($0.id) }
        let documents = files.map(Self.scanned) + additional.map(Self.source)
        guard !additional.isEmpty else { return documents }
        return documents.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
    }
}
