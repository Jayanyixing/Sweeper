#if DESIGN_CACHE_TESTS
import Darwin
import Foundation

@main enum DesignCacheTests {
    static func main() throws {
        let fm = FileManager.default
        let raw = realpath(fm.temporaryDirectory.path, nil)!
        defer { free(raw) }
        let base = URL(fileURLWithFileSystemRepresentation: raw, isDirectory: true, relativeTo: nil)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        func directory(_ path: String) throws -> URL {
            let url = base.appendingPathComponent(path, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        let temp = try directory("T")
        defer { try? fm.removeItem(at: base) }
        let locations = CacheLocations(temp: temp, darwinCache: try directory("C"), library: try directory("Library"),
                                       disks: [try directory("测试盘")])
        let bin = try directory("模拟回收")
        func file(_ path: String) throws -> URL {
            let url = base.appendingPathComponent(path, isDirectory: false)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("cache".utf8).write(to: url)
            return url
        }
        let paths = [
            "T/Photoshop Temp123456", "T/Adobe Photoshop 2027/Photoshop Temp 01234.tmp", "测试盘/Photoshop Temp987654",
            "C/com.adobe.Photoshop/com.apple.metal/abcdef123456/functions.data",
            "C/com.adobe.Photoshop/com.apple.metal/16777235_339/functions.data",
            "C/org.blenderfoundation.blender/com.apple.metal/32024/libraries5.data",
            "C/org.blenderfoundation.blender/com.apple.gpuarchiver/gpuarchiver-eadcdd/applegpu_g17g/default-a3cd4e.metallib",
            "C/com.adobe.Photoshop/com.apple.metalfe/JGES2JFF4KJ7/opencl_c-1WMQKKQLDYBI6.pcm",
            "C/com.adobe.Photoshop/com.apple.metalfe/libraries.list",
            "Library/Caches/com.adobe.Photoshop/Cache.db", "Library/Caches/com.adobe.Photoshop/Cache.db-wal",
            "Library/Caches/com.adobe.Photoshop/fsCachedData/8A69712B-7721-45CD-A71F-398028BAE3FD",
            "Library/Caches/Adobe Camera Raw 2/Cache000001.dat",
            "Library/Logs/Adobe/Adobe Photoshop 2027/UXPLogs_2026-12-25_21-10-05_323930.log",
            "Library/Caches/org.blenderfoundation.blender/Cache.db",
            "Library/Caches/com.autodesk.AutoCAD2027/Cache.db",
            "Library/Caches/com.sketchup.SketchUp.2026/Cache.db"
        ]
        let allowed = try paths.map(file)
        let ignored = try [
            "T/Photoshop Temp1234.psd", "T/Adobe Photoshop 2027/AutoRecover/Photoshop Temp123",
            "T/Adobe Photoshop 2027/原件.psb", "T/Adobe Photoshop 2027/备份.tmp", "T/Photoshop Temp123~",
            "Library/Caches/com.adobe.Photoshop/WebKit/Cache.db", "Library/Caches/Adobe Camera Raw 2/IMG001.xmp",
            "Library/Caches/com.adobe.Photoshop/AutoRecover/Cache.db", "Library/Caches/com.adobe.Photoshop/Cache.db.bak",
            "Library/Caches/org.blenderfoundation.blender/scene.blend1", "Library/Caches/com.autodesk.AutoCAD2027/model.sv$",
            "C/com.adobe.Photoshop/com.apple.metal/AutoRecover/functions.data", "测试盘/Photoshop TempABC"
        ].map(file)
        try fm.createSymbolicLink(at: temp.appendingPathComponent("Photoshop Temp987"), withDestinationURL: ignored[0])
        try fm.linkItem(at: ignored[1], to: temp.appendingPathComponent("Photoshop Temp888"))
        var engine = DesignCacheEngine(locations: locations)
        engine.activity = { _ in CacheActivity() }
        engine.occupied = { _ in false }
        engine.move = { item in
            let url = item.url
            guard url.path.hasPrefix(base.path + "/") else { fatalError("测试越界") }
            try FileManager.default.moveItem(at: url, to: bin.appendingPathComponent(UUID().uuidString))
        }
        let result = engine.scan()
        precondition(Set(result.files.map(\.id)) == Set(allowed.map(\.path)), "白名单误识别 \(result.files.map(\.id))")
        let scratch = engine.scan(scratchOnly: true)
        precondition(scratch.files.count == 3 && scratch.files.allSatisfy { $0.rule.kind == .scratch })
        let first = scratch.files[0]
        var mock = scratch
        mock.activity.activeScratch[first.stamp.node] = first.stamp.allocated
        precondition(mock.scratchBytes == scratch.scratchBytes)
        let unlinked = try file("待取消链接")
        var s = stat()
        guard lstat(unlinked.path, &s) == 0 else { fatalError() }
        mock.activity.anonymous[CacheIdentity(s)] = 10_000_000_001
        precondition(mock.scratchBytes == scratch.scratchBytes + 10_000_000_001)
        var alarm = ScratchAlarm()
        precondition(!alarm.check(10_000_000_000, complete: true))
        precondition(alarm.check(mock.scratchBytes, complete: true))
        precondition(!alarm.check(0, complete: false))
        precondition(!alarm.check(mock.scratchBytes, complete: true))
        precondition(!alarm.check(0, complete: true) && alarm.check(mock.scratchBytes, complete: true))
        var occupied = engine
        occupied.occupied = { _ in true }
        precondition(occupied.remove([first]).done == 0)
        var running = engine
        running.activity = { _ in CacheActivity(running: [.photoshop]) }
        let active = running.scan()
        let ps = active.files.filter { $0.rule.product == .photoshop }
        precondition(ps.allSatisfy { !active.permitted($0) })
        precondition(running.remove(ps).done == 0)
        let db = ps.filter { $0.database }
        precondition(engine.remove([db[0]]).done == 0)
        var blockedDB = engine
        blockedDB.occupied = { $0.path == db[1].id }
        precondition(blockedDB.remove(db).done == 0 && db.allSatisfy { fm.fileExists(atPath: $0.id) })
        try Data("changed".utf8).write(to: first.url)
        precondition(engine.remove([first]).done == 0)
        let replaced = scratch.files[1]
        try Data("cache".utf8).write(to: replaced.url, options: .atomic)
        precondition(engine.remove([replaced]).done == 0)
        let metal = result.files.first { $0.url.path.contains("abcdef123456") }!
        let parent = metal.url.deletingLastPathComponent()
        let original = base.appendingPathComponent("旧目录")
        try fm.moveItem(at: parent, to: original)
        try fm.createSymbolicLink(at: parent, withDestinationURL: original)
        precondition(engine.remove([metal]).done == 0)
        let okay = scratch.files[2]
        let cleaned = engine.remove([okay])
        precondition(cleaned.done == 1 && cleaned.errors.isEmpty)
        precondition(!fm.fileExists(atPath: okay.id) && ignored.allSatisfy { fm.fileExists(atPath: $0.path) })
        let removedDB = engine.remove(db)
        precondition(removedDB.done == 2)
        print("设计缓存测试通过。\(paths.count) 个白名单文件、13 个保护样本、硬链接、符号链接、运行锁、占用拒绝、父目录与原件替换、数据库整组确认、重复计量和 10 GB 告警。只使用模拟回收目录。")
    }
}
#endif
