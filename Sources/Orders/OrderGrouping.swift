import Foundation

struct OrderLink: Identifiable, Codable, Equatable {
    let id: UUID
    let name: String
    let members: [String]
}

struct OrderRow: Identifiable {
    let link: OrderLink?
    let projects: [ProjectInfo]
    var id: String { link.map { "order/" + $0.id.uuidString } ?? projects[0].id }
    var name: String { link?.name ?? projects[0].title }
    var missing: Int { (link?.members.count ?? 1) - projects.count }
    var bytes: Int64 { projects.reduce(0) { $0 + $1.manifest.bytes } }
    var count: Int { projects.reduce(0) { $0 + $1.manifest.count } }
    var reason: String? {
        if missing > 0 { return "有 \(missing) 个来源未扫描。启用全部工作区或拆分后再处理。" }
        return projects.compactMap { $0.manifest.blocker }.first
    }
    var origin: String {
        guard link != nil else { return projects[0].origin }
        return "\(projects.count) 个来源，" + Set(projects.map(\.origin)).sorted().joined(separator: "、")
    }
    func contains(_ search: String, pathKey: Data? = nil) -> Bool {
        search.isEmpty || name.localizedCaseInsensitiveContains(search) ||
        projects.contains { p in
            p.title.localizedCaseInsensitiveContains(search) || p.origin.localizedCaseInsensitiveContains(search) ||
            p.registeredOrders.contains { $0.localizedCaseInsensitiveContains(search) } ||
            p.containsPath(pathKey ?? ProjectInfo.searchKey(search))
        }
    }

    static func rows(_ inventory: Inventory, links: [OrderLink]) -> [OrderRow] {
        let lookup = Dictionary(uniqueKeysWithValues: inventory.projects.map { ($0.id, $0) })
        var owned = Set<String>()
        var rows: [OrderRow] = []
        for link in links {
            let present = link.members.compactMap { lookup[$0] }.filter { owned.insert($0.id).inserted }
            if !present.isEmpty { rows.append(OrderRow(link: link, projects: present)) }
        }
        rows += inventory.projects.filter { !owned.contains($0.id) }.map { OrderRow(link: nil, projects: [$0]) }
        return rows.sorted { $0.bytes == $1.bytes ? $0.id < $1.id : $0.bytes > $1.bytes }
    }
}

struct MatchProposal: Identifiable {
    let name: String
    let evidence: String
    let members: [String]
    let origins: Int
    var id: [String] { members }
}

enum OrderMatcher {
    private static let common: Set<String> = ["工程图纸","最终成果","工作目录","建筑设计","成果文件","原始资料","项目资料","提交模板","客户资料","项目文件","project","output","source","images","assets","design","drawing","工程文件","项目名称","output文件","untitled","未命名","新建文件夹","官方模板","工作文件","backup","renders","新建项目","deliverables","cases","cache","tests","文件夹","客户原件","客户聊天","聊天截图","客户图片","客户提供","微信截图","屏幕截图","客户截图","屏幕快照","参考图片","设计说明","附件目录","最终交付","项目交付","未命名文件"]
    static func stem(_ title: String) -> String {
        let leaf = (title as NSString).lastPathComponent
        var text = (title.contains("/") ? (leaf as NSString).deletingPathExtension : leaf)
            .folding(options: [.caseInsensitive,.widthInsensitive,.diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
        text = text.replacingOccurrences(of: #"^[\d\s._、-]{1,12}(?=\D)"#, with:"", options:.regularExpression)
        for _ in 0..<3 {
            text = text.replacingOccurrences(of: #"[\s_·.（(\-]*(交付成果|最终交付|提交成果|图纸集|导出图纸|备份|渲染图|效果图|平面图|建筑图|终稿|定稿|工作稿|工作区|过程稿|交付|图纸|设计稿|分析图|排版|展板|模型|汇报|修改版|修订版|副本|版本|初稿|草稿|临时|复核|新版|旧版|打包|归档|初赛|阶段稿|三草|精简|[vV]\d+(?:\.\d+)*|cad|sketchup|blender|claude|codex|antigravity|final|draft|copy|output|render)[)）\s\-_]*$"#, with:"", options:.regularExpression)
        }
        return String(text.filter { $0.isLetter || $0.isNumber })
    }
    private static func useful(_ word: String) -> Bool {
        let hasCJK = word.unicodeScalars.contains { $0.value >= 0x3400 && $0.value <= 0x9fff }
        return word.count >= (hasCJK ? 3 : 5) && !common.contains(word) && word.contains(where: \.isLetter)
    }
    static func proposals(for inventory: Inventory) -> [MatchProposal] {
        var results: [MatchProposal] = []
        var seen = Set<[String]>()
        let valid = inventory.projects.filter { $0.manifest.blocker == nil }
        let index = Dictionary(uniqueKeysWithValues: valid.map { ($0.id,$0) })
        func append(_ ids: Set<String>, name: String, evidence: String) {
            guard ids.count > 1, ids.count <= 80 else { return }
            let keys = ids.sorted()
            guard seen.insert(keys).inserted else { return }
            let origins = Set(keys.compactMap { index[$0]?.manifest.workspace }).count
            results.append(MatchProposal(name: name, evidence: evidence, members: keys, origins: origins))
        }
        var linked = [String:Set<String>]()
        for project in valid {
            for file in project.files {
                if let order = file.registryOrder, !order.isEmpty { linked[order,default:[]].insert(project.id) }
            }
        }
        for (order, ids) in linked.sorted(by: { $0.key < $1.key }) {
            append(ids,name:order,evidence:"Agent 登记了相同的订单编号，合并范围按项目目录计算")
        }
        var exact = [String:Set<String>](), prefixes = [String:Set<String>]()
        for p in valid {
            let root = stem(p.title)
            guard useful(root) else { continue }
            exact[root,default:[]].insert(p.id)
            let first = String(root.prefix(4))
            if first.unicodeScalars.allSatisfy({ $0.value >= 0x3400 && $0.value <= 0x9fff }), useful(first) {
                prefixes[first,default:[]].insert(p.id)
            }
        }
        for (word,keys) in exact.sorted(by: { $0.key < $1.key }) {
            append(keys,name: word,evidence: "去掉版本及交付标记后名称一致")
        }
        for group in inventory.groups {
            let members = Set(group.files.map(\.projectKey).filter { index[$0] != nil })
            guard members.count > 1, let file = group.files.first, file.bytes >= 1_000_000,
                  ["pdf","dwg","dxf","skp","3dm","psd","blend","pptx","docx","zip","mp4","tif"].contains(file.url.pathExtension.lowercased()) else { continue }
            let name = file.url.deletingPathExtension().lastPathComponent
            guard useful(stem(name)) else { continue }
            append(members,name:name,evidence:"包含内容相同的文件「\(file.url.lastPathComponent)」")
        }
        for (word,keys) in prefixes.sorted(by: { $0.key < $1.key }) {
            let names = keys.compactMap { index[$0].map { stem($0.title) } }
            guard names.count > 1 else { continue }
            let prefix = names.dropFirst().reduce(names[0]) { $0.commonPrefix(with:$1) }
            let commonName = useful(prefix) ? prefix : word
            append(keys,name:commonName,evidence:"项目名都以「\(commonName)」开头")
        }
        return results.sorted { lhs,rhs in
            if lhs.evidence.hasPrefix("Agent") != rhs.evidence.hasPrefix("Agent") { return lhs.evidence.hasPrefix("Agent") }
            if (lhs.origins > 1) != (rhs.origins > 1) { return lhs.origins > 1 }
            return lhs.members.count > rhs.members.count
        }
    }
}
