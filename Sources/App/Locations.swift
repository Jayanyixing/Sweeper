import Foundation

enum Locations {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static func label(_ root: URL) -> String {
        let path = root.path
        if path == home.appendingPathComponent("Documents/ChatGPT/Auto cad").path { return "ChatGPT / Codex" }
        if path == home.appendingPathComponent("cad").path { return "共享 CAD" }
        if path == home.appendingPathComponent("Claude cad").path { return "Claude CAD" }
        if path.contains("/.gemini/antigravity/scratch/") { return "Antigravity / " + root.lastPathComponent }
        if path.contains("/Documents/Skydive/") { return "Skydive / " + root.lastPathComponent }
        if path.contains("/Documents/Codex/") { return "Codex / " + root.lastPathComponent }
        return root.lastPathComponent
    }
    static func abbreviate(_ url: URL) -> String {
        let path = url.path
        return path.hasPrefix(home.path + "/") ? "~" + path.dropFirst(home.path.count) : path
    }
    static func suggested(at base: URL = home, discover: Bool = false) -> [URL] {
        let fm = FileManager.default
        var candidates = ["Documents/ChatGPT/Auto cad", "Claude cad", "cad"]
        // Initial suggestions are known CAD locations. Only enumerate agent folders
        // when the user explicitly requests discovery, after the window is visible.
        if !discover {
            return candidates.compactMap { suffix in
                let url = base.appendingPathComponent(suffix, isDirectory: true)
                guard let resolved = WorkspaceScanner.canonicalRoot(url), resolved.path == url.path else { return nil }
                return resolved
            }
        }
        func childFolders(_ parent: String) -> [String] {
            let url = base.appendingPathComponent(parent, isDirectory: true)
            guard let canonical = WorkspaceScanner.canonicalRoot(url), canonical.path == url.path else { return [] }
            let urls = (try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey],
                                                   options: [.skipsHiddenFiles])) ?? []
            return urls.filter { $0.hasDirectoryPath }.map(\.lastPathComponent).sorted()
        }
        // Recognize dated CAD projects without including the rest of an agent's tasks.
        for day in childFolders("Documents/Codex") where day.count == 10 && day.filter({ $0 == "-" }).count == 2 {
            let dated = "Documents/Codex/" + day
            candidates.append(dated + "/auto-cad")
            if fm.fileExists(atPath: base.appendingPathComponent(dated + "/sou/work/autocad-skill-smoke.dwg").path) {
                candidates.append(dated + "/sou")
            }
        }
        for directory in ["Documents/Skydive", ".gemini/antigravity/scratch", ".gemini/scratch", "Documents/antigravity"] {
            for child in childFolders(directory) {
                let name = child.lowercased()
                if name.hasSuffix("_cfd") || name.hasSuffix("-cfd") || name.hasSuffix("-cad") ||
                    name.hasSuffix(" cad") || name.contains("钢结构") || name.contains("建筑制图") {
                    candidates.append(directory + "/" + child)
                }
            }
        }
        // Limit discovery to named project folders. Do not enumerate app state, sessions,
        // message stores, plug-ins, home directories or unrelated scratch projects.
        for parent in ["Claude desktop","Documents/ChatGPT","Documents/antigravity",
                       "Documents/Skydive","Antigravity","Hermes/工作","Deepseek","WorkBuddy","Documents/Qoder",
                       ".gemini/antigravity/scratch",".gemini/scratch"] {
            for suffix in ["cad", "Auto cad", "CAD工作区"] { candidates.append(parent + "/" + suffix) }
        }
        return unique(candidates.compactMap { suffix in
            let value = base.appendingPathComponent(suffix, isDirectory: true)
            guard fm.isReadableFile(atPath: value.path),
                  let root = WorkspaceScanner.canonicalRoot(value),
                  root.path.compare(value.path, options: [.caseInsensitive]) == .orderedSame else { return nil }
            return root
        })
    }
    static func unique(_ list: [URL]) -> [URL] {
        var seen = Set<String>()
        return list.filter { seen.insert($0.path).inserted }
    }
    static func overlaps(_ a: URL, _ b: URL) -> Bool {
        a.path == b.path || a.path.hasPrefix(b.path + "/") || b.path.hasPrefix(a.path + "/")
    }
}
extension SweepFile {
    var displayPath: String {
        Locations.label(workspace) + " / " + relativePath(url, root: workspace)
    }
    var projectKey: String { workspace.path + "\u{0}" + project }
}
