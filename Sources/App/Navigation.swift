import SwiftUI

/// Keep the original leaf routes intact for notifications, menu shortcuts and cleanup state.
enum SidebarArea: String, CaseIterable, Identifiable {
    case overview = "总览", cleanup = "清理中心", workspaces = "工作区", recovery = "回收记录", settings = "设置"
    var id: Self { self }
    var icon: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .cleanup: "sparkles"
        case .workspaces: "square.stack.3d.up"
        case .recovery: "clock.arrow.circlepath"
        case .settings: "gearshape"
        }
    }
    var first: Page {
        switch self {
        case .overview: .home
        case .cleanup: .projects
        case .workspaces: .locations
        case .recovery: .recovery
        case .settings: .preferences
        }
    }
}

enum CleanupTab: String, CaseIterable, Identifiable {
    case projects = "项目清理", duplicates = "重复文件", caches = "缓存清理"
    var id: Self { self }
}

extension Page {
    var area: SidebarArea {
        switch self {
        case .home, .growth: .overview
        case .projects, .duplicates, .cache, .designCache: .cleanup
        case .locations, .registry: .workspaces
        case .recovery: .recovery
        case .preferences, .pet: .settings
        }
    }
    var cleanupTab: CleanupTab? {
        switch self {
        case .projects: .projects
        case .duplicates: .duplicates
        case .designCache, .cache: .caches
        default: nil
        }
    }
}

enum CacheScope: Hashable {
    case projects
    case software(DesignProduct?)
    static var all: [CacheScope] { [.projects, .software(nil)] + DesignProduct.allCases.map { .software($0) } }
    var title: String {
        switch self {
        case .projects: "项目缓存"
        case .software(let app): app?.rawValue ?? "全部软件"
        }
    }
}

extension Workspace {
    func openArea(_ area: SidebarArea) {
        if area == page.area {
            if area == .overview && page == .growth { page = .home }
            if area == .cleanup && page == .projects && project != nil { project = nil }
            return
        }
        switch area {
        case .cleanup: page = lastCleanup
        case .workspaces: page = lastWorkspace
        default: page = area.first
        }
    }

    func openCleanup(_ tab: CleanupTab) {
        switch tab {
        case .projects: page = .projects
        case .duplicates: page = .duplicates
        case .caches: page = lastCache
        }
    }
}

struct CacheScopeBar: View {
    @ObservedObject var workspace: Workspace
    @ObservedObject var cache: DesignCacheModel
    var body: some View {
        SweepSegments(label: "缓存来源", choices: CacheScope.all, selection: Binding(
            get: { workspace.page == .cache ? .projects : .software(cache.product) },
            set: { source in
                switch source {
                case .projects: workspace.page = .cache
                case .software(let app):
                    cache.product = app
                    workspace.page = .designCache
                }
            }), title: { $0.title })
            .padding(.horizontal, 20).padding(.top, 14)
            .disabled(cache.working || workspace.working)
    }
}

extension View {
    func rememberScroll(_ workspace: Workspace, key: String) -> some View {
        rememberScroll(key: key).environment(\.sweepScrollMemory, workspace.scrollMemory)
    }
}
