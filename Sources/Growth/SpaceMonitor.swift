import Foundation
import Combine

struct SpaceSample: Codable, Identifiable, Equatable {
    let time: Date
    let free: Int64
    let total: Int64
    var id: Date { time }
}
struct ProjectDelta: Identifiable, Codable {
    let id: String
    let title: String
    let origin: String
    let delta: Int64
    let size: Int64
    let isNew: Bool
}

struct DiskLog: Codable {
    var history: [SpaceSample] = []
    var lowSince: Date?
    var rapidSince: Date?
    var previous: [String:Int64] = [:]
    var priorDate: Date?
    var lastDate: Date?
    var scope: [String] = []
    var deltas: [ProjectDelta] = []
    var growth: Int64 {
        guard let current = history.last else { return 0 }
        let recent = history.filter { current.time.timeIntervalSince($0.time) <= 1800 }
        return max(0, (recent.map(\.free).max() ?? 0) - current.free)
    }

    mutating func record(_ sample: SpaceSample, rapid: Int64, low: Int64) -> String? {
        guard sample.total > 0, sample.free >= 0, sample.free <= sample.total else { return nil }
        if let last = history.last, sample.time < last.time || last.total != sample.total {
            history.removeAll()
            rapidSince = nil
            lowSince = nil
        }
        history.removeAll { sample.time.timeIntervalSince($0.time) > 86400 }
        if let last = history.last, sample.time.timeIntervalSince(last.time) < 5 { history.removeLast() }
        history.append(sample)
        if history.count > 1500 { history = Array(history.suffix(1500)) }
        var alerts = [String]()
        if low > 0 && sample.free <= low {
            if lowSince == nil || sample.time.timeIntervalSince(lowSince!) >= 21600 {
                alerts.append("启动盘仅剩 " + sizeText(sample.free))
                lowSince = sample.time
            }
        } else if sample.free > low + 1_000_000_000 || low == 0 { lowSince = nil }
        if rapid > 0, growth >= rapid,
           rapidSince == nil || sample.time.timeIntervalSince(rapidSince!) >= 1800 {
            alerts.append("近半小时磁盘占用增加 " + sizeText(growth))
            rapidSince = sample.time
        }
        return alerts.isEmpty ? nil : alerts.joined(separator:"，")
    }

    mutating func update(_ inventory: Inventory, roots: [URL]) {
        let currentScope = roots.map(\.path).sorted()
        let same = currentScope == scope && lastDate != nil
        priorDate = same ? lastDate : nil
        scope = currentScope
        var rows = [ProjectDelta]()
        for item in inventory.projects {
            let was = previous[item.id]
            let diff = item.bytes - (was ?? 0)
            if same && diff != 0 {
                rows.append(.init(id: item.id, title: item.title, origin: item.origin, delta: diff,
                                  size: item.bytes, isNew: was == nil))
            }
        }
        deltas = rows.sorted { $0.delta > $1.delta }.prefix(100).map { $0 }
        previous = Dictionary(uniqueKeysWithValues: inventory.projects.map { ($0.id, $0.bytes) })
        lastDate = inventory.scanned
    }
}

@MainActor
final class SpaceMonitor: ObservableObject {
    @Published private(set) var log: DiskLog
    @Published private(set) var latestAlert: String?
    @Published var enabled: Bool { didSet { prefs.set(enabled, forKey:"monitorSpace"); start() } }
    @Published var rapidGB: Int { didSet { prefs.set(rapidGB, forKey:"monitorRapid"); log.rapidSince = nil; poll() } }
    @Published var lowGB: Int { didSet { prefs.set(lowGB, forKey:"monitorLow"); log.lowSince = nil; poll() } }
    private let prefs: UserDefaults
    private var timer: Timer?
    private var polling = false
    var onAlert: ((String)->Void)?
    var onRead: ((DiskInfo)->Void)?
    init(preferences: UserDefaults) {
        prefs = preferences
        enabled = (preferences.object(forKey: "monitorSpace") as? Bool) ?? true
        rapidGB = (preferences.object(forKey: "monitorRapid") as? Int) ?? 10
        lowGB = (preferences.object(forKey: "monitorLow") as? Int) ?? 30
        log = preferences.data(forKey:"diskLog").flatMap { try? JSONDecoder().decode(DiskLog.self, from: $0) } ?? DiskLog()
    }
    func start() {
        timer?.invalidate()
        guard enabled else { timer = nil; return }
        poll()
        let tick = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        tick.tolerance = 8
        timer = tick
    }
    func poll() {
        guard enabled, !polling else { return }
        polling = true
        Task {
            let disk = await Task.detached(priority:.utility) { DiskInfo(URL(fileURLWithPath: "/System/Volumes/Data")) }.value
            polling = false
            guard enabled, disk.total > 0 else { return }
            onRead?(disk)
            let warning = log.record(.init(time:Date(), free:disk.free, total:disk.total),
                                     rapid: Int64(rapidGB) * 1_000_000_000, low: Int64(lowGB) * 1_000_000_000)
            persist()
            if let warning { latestAlert = warning; onAlert?(warning) }
        }
    }
    func update(_ inventory: Inventory, roots: [URL]) {
        guard enabled else { return }
        log.update(inventory, roots: roots)
        persist()
        poll()
    }
    private func persist() {
        if let data = try? JSONEncoder().encode(log) { prefs.set(data, forKey: "diskLog") }
    }
    func clear() {
        log = DiskLog()
        latestAlert = nil
        prefs.removeObject(forKey: "diskLog")
        poll()
    }
}
