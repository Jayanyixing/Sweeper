import Foundation
import Darwin
import AppKit

enum DesignProduct: String, CaseIterable, Sendable {
    case photoshop = "Photoshop", blender = "Blender", autocad = "AutoCAD", sketchup = "SketchUp"
}

struct CacheIdentity: Hashable, Sendable {
    let disk: UInt32
    let inode: UInt64
    init(_ s: stat) { disk = UInt32(bitPattern: s.st_dev); inode = s.st_ino }
    init(_ s: vinfo_stat) { disk = s.vst_dev; inode = s.vst_ino }
}

struct CacheActivity: Sendable {
    var running = Set<DesignProduct>()
    var rawInUse = false
    var unavailable = false
    var partial = false
    var activeScratch: [CacheIdentity:Int64] = [:]
    var anonymous: [CacheIdentity:Int64] = [:]

    func restricted(_ app: DesignProduct, kind: CacheKind) -> Bool {
        unavailable || running.contains(app) || (kind == .cameraRaw && rawInUse)
    }

    // Only Photoshop descriptors are inspected. No document names or process lists are retained.
    static func current(descriptors: Bool) -> CacheActivity {
        var result = CacheActivity()
        var adobe = Set<pid_t>()
        let apps = NSWorkspace.shared.runningApplications
        for item in apps where !item.isTerminated {
            let bundle = item.bundleIdentifier?.lowercased() ?? ""
            let name = item.localizedName?.lowercased() ?? ""
            if bundle.hasPrefix("com.adobe.photoshop") || name.hasPrefix("adobe photoshop") {
                result.running.insert(.photoshop)
                adobe.insert(item.processIdentifier)
            } else if bundle.hasPrefix("com.adobe.bridge") || bundle.hasPrefix("com.adobe.lightroom") {
                result.rawInUse = true
            } else if bundle.contains("sketchup") { result.running.insert(.sketchup) }
            else if bundle.contains("autocad") { result.running.insert(.autocad) }
            else if bundle.contains("blender") { result.running.insert(.blender) }
        }
        // A CLI Blender process or an application starting up may not be registered in Launch Services yet.
        let kind = UInt32(PROC_UID_ONLY)
        let needed = proc_listpids(kind, geteuid(), nil, 0)
        guard needed > 0 else { result.unavailable = true; return result }
        var pids = [pid_t](repeating: 0, count: Int(needed) / 4 + 64)
        let size = Int32(pids.count * 4)
        let received = proc_listpids(kind, geteuid(), &pids, size)
        guard received > 0, received < size else { result.unavailable = true; return result }
        var buffer = [CChar](repeating: 0, count: 256)
        for pid in pids.prefix(Int(received) / 4) where pid > 0 {
            guard proc_name(pid, &buffer, 256) > 0, let value = String(validatingCString: buffer)?.lowercased() else { continue }
            if value.hasPrefix("adobe photoshop") || value.hasPrefix("photoshop") {
                result.running.insert(.photoshop)
                adobe.insert(pid)
            } else if value.hasPrefix("blender") { result.running.insert(.blender) }
            else if value.hasPrefix("autocad") { result.running.insert(.autocad) }
            else if value.hasPrefix("sketchup") { result.running.insert(.sketchup) }
            else if value.contains("lightroom") || value.hasPrefix("adobe bridge") { result.rawInUse = true }
        }
        if descriptors { for pid in adobe where pid > 0 { result.inspect(pid) } }
        return result
    }

    private mutating func inspect(_ pid: pid_t) {
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { partial = true; return }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var handles = [proc_fdinfo](repeating: proc_fdinfo(), count: min(65536, Int(needed) / stride + 32))
        let capacity = Int32(handles.count * stride)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &handles, capacity)
        guard used > 0 else { partial = true; return }
        if used == capacity { partial = true }
        for item in handles.prefix(Int(used) / stride) where item.proc_fdtype == PROX_FDTYPE_VNODE {
            var info = vnode_fdinfo()
            let size = Int32(MemoryLayout<vnode_fdinfo>.size)
            guard proc_pidfdinfo(pid, item.proc_fd, PROC_PIDFDVNODEINFO, &info, size) == size else {
                partial = true; continue
            }
            let s = info.pvi.vi_stat
            guard s.vst_mode & S_IFMT == S_IFREG, s.vst_uid == geteuid(), s.vst_blocks > 0 else { continue }
            let id = CacheIdentity(s)
            let bytes = s.vst_blocks * 512
            if s.vst_nlink == 0 {
                anonymous[id] = bytes
                continue
            }
            var named = vnode_fdinfowithpath()
            let length = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, item.proc_fd, PROC_PIDFDVNODEPATHINFO, &named, length) == length,
                  CacheIdentity(named.pvip.vip_vi.vi_stat) == id else { continue }
            let path = withUnsafeBytes(of: named.pvip.vip_path) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            if let name = path.split(separator: "/").last, CacheRule.isScratch(String(name)) {
                activeScratch[id] = bytes
            }
        }
    }

    // This path-specific query runs only for files the user explicitly confirmed.
    static func occupied(_ url: URL) -> Bool {
        let flags = UInt32(PROC_LISTPIDSPATH_EXCLUDE_EVTONLY)
        var pids = [pid_t](repeating: 0, count: 64)
        let amount = proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, url.path, flags, &pids, 256)
        if amount < 0 || amount >= 256 { return true }
        return pids.prefix(Int(amount) / 4).contains { $0 != getpid() && $0 > 0 }
    }
}

struct ScratchAlarm {
    private var above = false
    mutating func check(_ bytes: Int64, complete: Bool) -> Bool {
        if bytes > 10_000_000_000 {
            if above { return false }
            above = true
            return true
        }
        if complete { above = false }
        return false
    }
}
