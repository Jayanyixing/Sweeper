import Foundation

enum ProjectSize: Int64, CaseIterable {
    case any = 0, medium = 100_000_000, large = 500_000_000, huge = 1_000_000_000, massive = 5_000_000_000
    var title:String { self == .any ? "所有大小" : "至少 " + sizeText(rawValue) }
}

enum ProjectAge: Int, CaseIterable {
    case any = 0, week = 7, month = 30, quarter = 90, half = 180
    var title:String { self == .any ? "不限时间" : "\(rawValue) 天未修改" }
}

enum ProjectFormat: String, CaseIterable {
    case any = "所有类型", artwork = "PSD / PSB", cad = "CAD 图纸", model = "三维模型", pdf = "PDF 文档", footage = "视频"
    fileprivate var types:Set<String> {
        switch self {
        case .any: []
        case .artwork: ["psd","psb"]
        case .cad: ["dwg","dxf","dwf","dwfx","dgn","dwt"]
        case .model: ["skp","3dm","blend","obj","stl","fbx","rvt","rfa","ifc","max","gltf","glb","pln","stp","step"]
        case .pdf: ["pdf"]
        case .footage: ["mp4","mov","m4v","avi","webm","mkv","mxf"]
        }
    }
}

/// These constraints select *orders*, not files inside them. The very same
/// predicate is used for the visible rows, select all and deletion previews.
struct ProjectFacets: Equatable {
    var workspace:URL?
    var size:ProjectSize = .any
    var age:ProjectAge = .any
    var format:ProjectFormat = .any
    var isEmpty:Bool { self == Self() }
    var key:String {
        [workspace?.path ?? "",String(size.rawValue),String(age.rawValue),format.rawValue].joined(separator:"\0")
    }
    func matches(_ item: ProjectResults.Item, sources:ProjectSources, asOf:Date) -> Bool {
        if isEmpty { return true }
        guard item.bytes >= size.rawValue else { return false }
        if age != .any {
            guard let date=item.modified, asOf.timeIntervalSince(date) >= Double(age.rawValue)*86400 else { return false }
        }
        switch item {
        case .order(let order):
            if let workspace, !order.projects.contains(where:{ $0.manifest.workspace.path == workspace.path }) { return false }
            if format == .any { return true }
            if format == .artwork, sources.associated[order.id]?.isEmpty == false { return true }
            return order.projects.contains { !$0.extensions.isDisjoint(with:format.types) }
        case .readOnly(let group):
            if let workspace, !group.files.contains(where:{$0.root.path == workspace.path}) { return false }
            return format == .any || format == .artwork
        }
    }
}
