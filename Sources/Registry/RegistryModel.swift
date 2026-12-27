import Foundation
import Combine

struct RegisteredFile: Codable, Identifiable, Sendable, Hashable {
    let path: String
    let root: String
    let project: String
    let client: String
    let role: String
    let source: String
    let order: String
    let bytes: Int64
    let updated: Double

    // A single path may have evidence from multiple clients and different runs.
    var id: String {
        [root, project, path, client, source, order, role, String(updated.bitPattern), String(bytes)]
            .joined(separator: "\u{0}")
    }
}

private struct RegistrySnapshot: Decodable, Sendable {
    let artifacts: [RegisteredFile]
    let connections: [String: Double]
    let total: Int
}

private struct RegistryStamp: Equatable, Sendable {
    struct File: Equatable, Sendable {
        let inode: UInt64
        let bytes: UInt64
        let modified: Date
    }

    let script: File?
    let database: File?
    let log: File?
    let roots: File?

    init(in home: URL) throws {
        func stat(_ name: String) throws -> File? {
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: home.appendingPathComponent(name).path)
                guard attrs[.type] as? FileAttributeType == .typeRegular else {
                    throw RegistryIssue.invalidFile
                }
                return File(inode: (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
                            bytes: (attrs[.size] as? NSNumber)?.uint64Value ?? 0,
                            modified: attrs[.modificationDate] as? Date ?? .distantPast)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                return nil
            }
        }
        script = try stat("sweeper.py")
        database = try stat("登记.sqlite3")
        log = try stat("登记.sqlite3-wal")
        roots = try stat("roots.json")
    }
}

private enum RegistryIssue: LocalizedError, Sendable {
    case invalidFile, permissions, read, launch, snapshot, format

    var message: String {
        switch self {
        case .invalidFile: return "登记工具缺失或文件类型异常，请检查本机安装。"
        case .permissions: return "登记目录或工具的所有者、写入权限异常，已停止读取。"
        case .read: return "无法读取本机登记目录，请检查访问权限。"
        case .launch: return "无法启动本机登记工具，请检查系统 Python 环境。"
        case .snapshot: return "登记快照读取失败或超时，请稍后刷新。"
        case .format: return "登记快照格式不匹配，请检查登记工具版本。"
        }
    }
    var errorDescription: String? { message }
}

private enum RegistryRead: Sendable {
    case unchanged
    case missing(RegistryStamp)
    case loaded(RegistryStamp, RegistrySnapshot)
    case failed(RegistryIssue, RegistryStamp?)

    static func read(home: URL, previous: RegistryStamp?) -> RegistryRead {
        do {
            let stamp = try RegistryStamp(in: home)
            guard stamp != previous else { return .unchanged }
            // Never invoke the tool on an uninitialized registry: SQLite can create it.
            guard stamp.database != nil else { return .missing(stamp) }
            guard let script = stamp.script, script.bytes > 0 else { return .failed(.invalidFile, stamp) }

            let tool = home.appendingPathComponent("sweeper.py")
            // Match the bridge's private-directory policy before executing local code.
            for item in [home, tool] {
                let info = try FileManager.default.attributesOfItem(atPath: item.path)
                let kind = item == home ? FileAttributeType.typeDirectory : .typeRegular
                guard info[.type] as? FileAttributeType == kind,
                      (info[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
                      let mode = (info[.posixPermissions] as? NSNumber)?.intValue, mode & 0o022 == 0 else {
                    return .failed(.permissions, stamp)
                }
            }
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-E", "-s", "-S", "-B", tool.path, "--snapshot"]
            process.environment = ["SWEEPER_HOME": home.path, "HOME": NSHomeDirectory(),
                                   "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return .failed(.launch, stamp) }
            let timeout = DispatchWorkItem { [weak process] in
                if let process, process.isRunning { process.terminate() }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 90, execute: timeout)
            defer { timeout.cancel() }
            // Drain the pipe before waiting. A long project list can exceed the pipe capacity.
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return .failed(.snapshot, stamp) }
            guard let result = try? JSONDecoder().decode(RegistrySnapshot.self, from: data),
                  result.total == result.artifacts.count else {
                return .failed(.format, stamp)
            }
            var seen = Set<RegisteredFile>()
            let records = result.artifacts.filter { seen.insert($0).inserted }.sorted {
                if $0.updated != $1.updated { return $0.updated > $1.updated }
                if $0.path != $1.path { return $0.path < $1.path }
                return $0.client < $1.client
            }
            return .loaded(stamp, RegistrySnapshot(artifacts: records, connections: result.connections, total: result.total))
        } catch let issue as RegistryIssue {
            return .failed(issue, nil)
        } catch {
            return .failed(.read, nil)
        }
    }
}

@MainActor
final class RegistryModel: ObservableObject {
    @Published private(set) var artifacts: [RegisteredFile] = []
    @Published private(set) var connections: [String: Double] = [:]
    @Published private(set) var total = 0
    @Published private(set) var isInstalled = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastError: String?
    @Published private(set) var lastRefresh: Date?

    private let home: URL
    private var stamp: RegistryStamp?
    private var timer: Timer?
    private var reading = false
    private var refreshQueued = false

    init() {
        if let folder = ProcessInfo.processInfo.environment["SWEEPER_HOME"], !folder.isEmpty {
            home = URL(fileURLWithPath: folder, isDirectory: true).standardizedFileURL
        } else {
            home = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/扫地机器人", isDirectory: true)
        }
    }

    /// Always read fresh evidence for cleanup decisions. Call from a background task.
    nonisolated static func snapshot(at home: URL) throws -> [RegisteredFile] {
        switch RegistryRead.read(home: home.standardizedFileURL, previous: nil) {
        case .loaded(_, let snapshot): return snapshot.artifacts
        case .missing: return []
        case .failed(let issue, _): throw issue
        case .unchanged: throw RegistryIssue.read
        }
    }

    func start() {
        guard timer == nil else { return }
        refresh()
        let poll = Timer(timeInterval: 8, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.read(force: false)
            }
        }
        poll.tolerance = 1.5
        RunLoop.main.add(poll, forMode: .common)
        timer = poll
    }

    func refresh() { read(force: true) }

    private func read(force: Bool) {
        guard !reading else {
            if force { refreshQueued = true }
            return
        }
        reading = true
        if force { isRefreshing = true }
        let previous = force ? nil : stamp
        let directory = home
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                RegistryRead.read(home: directory, previous: previous)
            }.value
            guard let self else { return }
            switch result {
            case .unchanged:
                break
            case .missing(let current):
                stamp = current
                isInstalled = (current.script?.bytes ?? 0) > 0
                artifacts = []
                connections = [:]
                total = 0
                lastError = nil
                lastRefresh = nil
            case .loaded(let current, let snapshot):
                stamp = current
                isInstalled = true
                artifacts = snapshot.artifacts
                connections = snapshot.connections
                total = snapshot.total
                lastRefresh = Date()
                lastError = nil
            case .failed(let issue, let attempted):
                stamp = attempted
                isInstalled = attempted?.script != nil
                lastError = issue.message
            }
            reading = false
            if isRefreshing { isRefreshing = false }
            if refreshQueued {
                refreshQueued = false
                refresh()
            }
        }
    }
}
