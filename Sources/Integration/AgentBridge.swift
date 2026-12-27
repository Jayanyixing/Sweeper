import Foundation

/// Shared with the local stdio service. Client processes only see the enabled roots
/// and aggregate usage. The application never publishes its project decisions.
enum AgentBridge {
    static var directory: URL {
        if let override = ProcessInfo.processInfo.environment["SWEEPER_HOME"], override.hasPrefix("/") {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/扫地机器人", isDirectory:true)
    }
    static func publish<T: Encodable>(_ data: T, name: String, at base: URL = directory) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: base.appendingPathComponent("sweeper.py").path) else { return }
        let info = try fm.attributesOfItem(atPath:base.path)
        guard info[.type] as? FileAttributeType == .typeDirectory,
              (info[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
              let mode = info[.posixPermissions] as? NSNumber, mode.intValue & 0o022 == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let url = base.appendingPathComponent(name)
        let packet = try JSONEncoder().encode(data)
        try packet.write(to:url,options:.atomic)
        try fm.setAttributes([.posixPermissions:0o600], ofItemAtPath:url.path)
    }

    static func enriched(_ scan: SweepResult, using registry: [RegisteredFile]) -> SweepResult {
        guard !registry.isEmpty else { return scan }
        let records = Dictionary(registry.map { ($0.path, $0) }, uniquingKeysWith: { old, next in
            let roles = ["unknown","process","final","dependency","original"]
            return (roles.firstIndex(of:old.role) ?? 0) >= (roles.firstIndex(of:next.role) ?? 0) ? old : next
        })
        func enrich(_ file: SweepFile) -> SweepFile {
            guard let item = records[file.id], item.root == file.workspace.path else { return file }
            var updated = file
            updated.registryRole = item.role
            updated.registryOrder = item.order
            updated.registryClient = item.client
            return updated
        }
        return SweepResult(files:scan.files.map(enrich),duplicates:scan.duplicates.map {
            DuplicateSet(digest:$0.digest,files:$0.files.map(enrich))
        },skipped:scan.skipped,diagnostics:scan.diagnostics)
    }
    static func recheck(_ files: [SweepFile], at base: URL = directory) throws {
        guard !files.isEmpty else { return }
        let snapshot = try RegistryModel.snapshot(at:base)
        let protected = Set(snapshot.lazy.filter { ["original","dependency","final"].contains($0.role) }.map(\.path))
        guard files.allSatisfy({ !$0.agentProtected && !protected.contains($0.id) }) else {
            throw ProjectFailure("登记信息已更新，有文件已标为原件、依赖或终稿。请重新扫描后再核对。")
        }
    }
}
