import Darwin
import Foundation

@main struct InspectorTests {
    static func main() async throws {
        try await checkFiltering()
        try await checkBulk()
        try checkPreview()
        print("Inspector checks passed")
    }

    private static func checkFiltering() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/Inspector", isDirectory: true)
        func file(_ name: String, _ bytes: Int64, _ time: TimeInterval, protected: Bool = false) -> SweepFile {
            SweepFile(url: root.appendingPathComponent(name, isDirectory: false), bytes: bytes,
                modified: Date(timeIntervalSince1970: time), device: 1, inode: 2, project: "Tests",
                isCache: false, protected: protected, workspace: root)
        }
        let copy = file("copy2.pdf", 22, 3)
        let other = file("copy12.PDF", 55, 2)
        let keeper = InspectorFile(other, eligible: [other.id: other], retained: [other.id: other])
        precondition(!keeper.reviewable && keeper.badge == "保留")
        var dependency = copy
        dependency.registryRole = "dependency"
        precondition(!InspectorFile(dependency, eligible: [copy.id: dependency]).reviewable)
        var final = copy
        final.registryRole = "final"
        precondition(!InspectorFile(final, eligible: [copy.id: final]).reviewable)
        let drawing = file("Drawing.dwg", 100_000_000, 1, protected: true)
        var original = file("原件.PSD", 75, 4)
        original.registryRole = "original"
        let source = ArtworkFile(url: original.url, root: root, bytes: 75, allocated: 4096,
                                 modified: original.modified, supplemental: false)
        let hidden = ArtworkFile(url: root.appendingPathComponent(".隐藏/展板.pSb", isDirectory: false),
                                 root: root, bytes: 1000, allocated: 8192, modified: .distantPast, supplemental: false)
        let index = InspectorIndex()
        let revision = UUID()
        func result(_ category: InspectorCategory, _ term: String = "", _ sort: InspectorSort = .size) async throws -> InspectorResult {
            let request = InspectorRequest(project: "Tests", revision: revision, category: category, sort: sort, term: term)
            return try await index.result(for: request, projects: [[copy, drawing], [other, original]],
                artwork: [source, hidden], readOnly: false,
                eligible: [copy.id: copy, original.id: original, drawing.id: drawing, other.id: copy])
        }
        let all = try await result(.all)
        precondition(all.rows.count == 5 && all.rows.first?.id == drawing.id && all.reviewIDs.isEmpty)
        precondition(all.counts[.design] == 3 && all.counts[.review] == 1 && all.artworkBytes == 12288)
        let art = try await result(.photoshop, "", .recent)
        precondition(art.rows.map(\.badge) == ["原件·保护", "保护"] && art.bytes == 1075)
        let review = try await result(.review, "COPY")
        precondition(review.reviewIDs == [copy.id] && review.rows.count == 1)
        let noMatch = try await result(.review, "no match")
        precondition(noMatch.rows.isEmpty && noMatch.reviewIDs.isEmpty)
        let pdf = try await result(.pdf, "", .name)
        precondition(pdf.rows.map(\.id) == [copy.id, other.id])
        let big = try await result(.large)
        precondition(big.rows.map(\.id) == [drawing.id])
        let replacement = InspectorRequest(project: "Tests", revision: UUID(), category: .all, sort: .size, term: "")
        let replaced = try await index.result(for: replacement, projects: [[copy]], artwork: [hidden], readOnly: true,
                                              eligible: [copy.id: copy])
        precondition(replaced.rows.count == 1 && replaced.rows[0].badge == "只读" && replaced.bytes == 8192)
        let switchProject = InspectorRequest(project: "Other", revision: replacement.revision, category: .all, sort: .size, term: "")
        let changed = try await index.result(for: switchProject, projects: [], artwork: [], readOnly: false, eligible: [:])
        precondition(changed.rows.isEmpty)
    }

    private static func checkBulk() async throws {
        let index = InspectorIndex()
        let root = URL(fileURLWithPath: "/private/tmp/Inspector", isDirectory: true)
        let files = (0..<20_001).map { i in
            SweepFile(url: root.appendingPathComponent("文件\(i).pdf", isDirectory: false), bytes: Int64(i),
                      modified: .distantPast, device: 1, inode: UInt64(i), project: "Bulk", isCache: false,
                      protected: false, workspace: root)
        }
        let id = UUID()
        func query(_ term: String) -> InspectorRequest {
            InspectorRequest(project: "Bulk", revision: id, category: .pdf, sort: .size, term: term)
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await index.result(for: query(""), projects: [files], artwork: [], readOnly: false, eligible: [:])
        }
        do { _ = try await cancelled.value; preconditionFailure("Cancelled work was published") }
        catch is CancellationError {}
        let start = ContinuousClock.now
        let all = try await index.result(for: query(""), projects: [files], artwork: [], readOnly: false, eligible: [:])
        let ready = ContinuousClock.now
        precondition(all.rows.count == files.count && all.rows[0].displayBytes == 20_000)
        let subset = try await index.result(for: query("件19999.PDF"), projects: [files], artwork: [], readOnly: false, eligible: [:])
        precondition(subset.rows.count == 1 && subset.rows[0].name == "文件19999.pdf")
        print("20,001 rows, index \(start.duration(to: ready)), filter \(ready.duration(to: .now))")
    }

    // Only synthetic files in a unique temporary directory. No preview UI is invoked.
    private static func checkPreview() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp/Inspector\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let url = root.appendingPathComponent("Sample.psd", isDirectory: false)
        try Data([1, 2, 3]).write(to: url)
        let scan = try ArtworkIndex.scan(roots: [], supplemental: [root])
        guard let item = scan.files.first else { preconditionFailure("Missing synthetic artwork") }
        let source = InspectorFile(item, readOnly: true)
        precondition(source.previewURL(roots: [], extra: [root]) == url, "Valid local file unavailable")
        precondition(source.previewURL(roots: [root], extra: []) == nil, "Read-only permission was removed")
        var folder = stat()
        precondition(lstat(root.path, &folder) == 0)
        let scanned = SweepFile(url: url, bytes: item.bytes, modified: item.modified, device: item.device!, inode: item.inode!,
                                project: "Preview", isCache: false, protected: true, parentInode: UInt64(folder.st_ino), workspace: root)
        let file = InspectorFile(scanned, eligible: [:])
        precondition(file.previewURL(roots: [root], extra: []) == url)
        precondition(file.previewURL(roots: [], extra: [root]) == nil)
        let stale = SweepFile(url: url, bytes: item.bytes, modified: item.modified.addingTimeInterval(-60),
                              device: scanned.device, inode: scanned.inode, project: "Preview", isCache: false,
                              protected: true, parentInode: UInt64(folder.st_ino), workspace: root)
        precondition(InspectorFile(stale, eligible: [:]).previewURL(roots: [root], extra: []) == nil)
        var noIdentity = item
        noIdentity.inode = nil
        precondition(InspectorFile(noIdentity, readOnly: true).previewURL(roots: [], extra: [root]) == nil)
        let moved = root.appendingPathComponent("Moved.psd", isDirectory: false)
        try fm.moveItem(at: url, to: moved)
        precondition(file.previewURL(roots: [root], extra: []) == nil)
        try fm.createSymbolicLink(at: url, withDestinationURL: moved)
        precondition(file.previewURL(roots: [root], extra: []) == nil)
        try fm.removeItem(at: url)
        try fm.copyItem(at: moved, to: url)
        precondition(source.previewURL(roots: [], extra: [root]) == nil)
        precondition(file.previewURL(roots: [root], extra: []) == nil)
    }
}
