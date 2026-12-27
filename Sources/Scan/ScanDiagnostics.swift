import Foundation

enum ScanSkipReason: String, CaseIterable, Error, Sendable {
    case excluded, notDownloaded, link, otherVolume, unsupported, unreadable, changed

    var title: String {
        switch self {
        case .excluded: return "按规则排除"
        case .notDownloaded: return "云端未下载"
        case .link: return "链接或替身"
        case .otherVolume: return "其他卷"
        case .unsupported: return "特殊文件"
        case .unreadable: return "无法读取"
        case .changed: return "扫描时已变化"
        }
    }

    var isIssue: Bool { self == .unreadable || self == .changed }
}

struct ScanIssue: Sendable {
    let reason: ScanSkipReason
    let location: String
    let isDirectory: Bool

    // Do not retain NSError descriptions, absolute paths or parent names. Names
    // are untrusted text even in local UI (newlines, bidi overrides, secrets).
    fileprivate init(reason: ScanSkipReason, url: URL, workspace: URL, isDirectory: Bool) {
        self.reason = reason
        self.isDirectory = isDirectory
        let parts = url.pathComponents
        let root = workspace.pathComponents
        guard parts.starts(with: root), parts.count > root.count,
              let leaf = parts.last, parts.dropFirst(root.count).allSatisfy(Self.visible) else {
            location = isDirectory ? "目录名已隐藏" : "文件名已隐藏"
            return
        }
        location = leaf.count <= 64 ? leaf : String(leaf.prefix(42)) + "…" + leaf.suffix(18)
    }

    private static let privateNames = [
        "keychain", "credential", "secret", "password", "token", "cookie", "auth.json", "login data",
        "id_rsa", "id_ed25519", "id_ecdsa", "authorized_keys", "known_hosts", "local state", "environment.plist",
        "钥匙串", "凭证", "密码", "密钥", "身份证", "隐私"
    ]
    private static let privateExtensions: Set<String> = [
        "pem", "p12", "pfx", "cer", "der", "key", "mobileprovision", "env", "sqlite3", "kdbx"
    ]

    private static func visible(_ name: String) -> Bool {
        let key = name.lowercased()
        guard !name.isEmpty, !name.hasPrefix("."), !privateNames.contains(where: key.contains),
              !privateExtensions.contains((key as NSString).pathExtension) else { return false }
        return !name.unicodeScalars.contains {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: return true
            default: return $0.properties.isDefaultIgnorableCodePoint
            }
        }
    }
}

struct WorkspaceScanReport: Sendable {
    let workspace: URL
    var fileCount = 0
    private(set) var counts: [ScanSkipReason: Int] = [:]
    private(set) var issues: [ScanIssue] = []
    var sampledFiles = 0
    var verifiedFiles = 0
    var bytesRead: Int64 = 0

    var skipped: Int { counts.values.reduce(0, +) }
    var issueCount: Int { counts[.unreadable, default: 0] + counts[.changed, default: 0] }

    mutating func record(_ reason: ScanSkipReason, at url: URL, isDirectory: Bool) {
        counts[reason, default: 0] += 1
        if reason.isIssue && issues.count < 6 {
            issues.append(ScanIssue(reason: reason, url: url, workspace: workspace, isDirectory: isDirectory))
        }
    }
}

struct ScanDiagnostics: Sendable {
    let workspaces: [WorkspaceScanReport]
    let counts: [ScanSkipReason: Int]
    var skipped: Int { counts.values.reduce(0, +) }
    var issueCount: Int { workspaces.reduce(0) { $0 + $1.issueCount } }
    var sampledFiles: Int { workspaces.reduce(0) { $0 + $1.sampledFiles } }
    var verifiedFiles: Int { workspaces.reduce(0) { $0 + $1.verifiedFiles } }
    // Includes sampling, full checks and bytes consumed before a failed read.
    var bytesRead: Int64 { workspaces.reduce(0) { $0 + $1.bytesRead } }

    init(workspaces: [WorkspaceScanReport] = []) {
        self.workspaces = workspaces
        counts = workspaces.reduce(into: [:]) { total, report in
            total.merge(report.counts, uniquingKeysWith: +)
        }
    }
}
