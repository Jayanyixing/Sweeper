import Darwin
import Foundation

enum ListenerTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ reason: String) { description = reason }
    }

    private static func check(_ ok: Bool, _ reason: String) throws {
        if !ok { throw Failure(reason) }
    }

    // Independent client, with a finite timeout even if the server breaks.
    private static func openSocket(_ path: String, listening: Bool = false) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure("无法创建测试端点") }
        var keep = false
        defer { if !keep { close(fd) } }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        var value: Int32 = 1
        try check(setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &value, socklen_t(MemoryLayout<Int32>.size)) == 0 &&
                  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 &&
                  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0, "端点设置失败")
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        try check(path.utf8.count < MemoryLayout.size(ofValue: address.sun_path), "临时目录过长")
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                listening ? Darwin.bind(fd, $0, length) : connect(fd, $0, length)
            }
        }
        try check(status == 0 && (!listening || listen(fd, 1) == 0), "测试连接失败 (\(errno))")
        keep = true
        return fd
    }

    private static func exchange(_ path: String, _ request: Data, disconnect: Bool = false,
                                 abortReply: Bool = false) async throws -> Data {
        try await Task.detached {
            let fd = try openSocket(path)
            defer { close(fd) }
            try request.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let n = send(fd, bytes.baseAddress?.advanced(by: offset), bytes.count - offset, 0)
                    try check(n > 0, "无法写入测试请求")
                    offset += n
                }
            }
            if disconnect { return Data() }
            var reply = Data()
            var bytes = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = recv(fd, &bytes, bytes.count, 0)
                try check(n >= 0 && reply.count <= 1024 * 1024, "响应未按时结束或过长")
                if n == 0 || abortReply { return reply }
                reply.append(contentsOf: bytes.prefix(n))
            }
        }.value
    }

    @MainActor
    static func run() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("Chat" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let directory = root.appendingPathComponent("扫地机器人")
        let endpoint = directory.appendingPathComponent("chat.sock")
        let path = endpoint.path
        let server = ChatListener()
        defer { server.stop() }
        let request = Data("{\"text\":\"核对\"}\n".utf8)
        let result = Data("{\"ok\":true}\n".utf8)
        var calls = 0
        func start() throws {
            try server.start(directory: directory, verifying: { pid, data in
                if data == Data("[0]".utf8) { Thread.sleep(forTimeInterval: 0.1) }
                return pid == getpid() && data != Data("[1]".utf8)
            }) { data in
                calls += 1
                if data == Data("[2]".utf8) { return Data(repeating: 65, count: 1024 * 1024) }
                if data == Data("[3]".utf8) { return Data(("{\"data\":\"" + String(repeating: "a", count: 300_000) + "\"}").utf8) }
                return data == request.dropLast() ? result.dropLast() : Data("{}".utf8)
            }
        }
        func refuse(_ folder: URL) throws {
            let other = ChatListener()
            defer { other.stop() }
            do { try other.start(directory: folder) { _ in Data() } }
            catch { return }
            throw Failure("错误接管了目录或既有端点")
        }
        func metadata() throws -> stat {
            var s = stat()
            try check(lstat(path, &s) == 0, "本机端点丢失")
            return s
        }

        try start()
        let initial = try metadata()
        try check(initial.st_mode & S_IFMT == S_IFSOCK && initial.st_uid == geteuid() &&
                  initial.st_mode & 0o7777 == 0o600, "套接字权限不符")
        try refuse(directory)
        try check(try metadata().st_ino == initial.st_ino, "重复启动替换了服务")
        try check(try await exchange(path, request) == result, "未收到单行响应")
        try check(try await exchange(path, Data("[1]\n".utf8)).starts(with: Data(#"{"ok":false"#.utf8)), "端点未核验调用方")
        for invalid in [Data([0xff, 10]), Data(" \t\n".utf8), Data("{}\n{}\n".utf8), Data(repeating: 65, count: 65536)] {
            let response = try await exchange(path, invalid)
            try check(response.starts(with: Data(#"{"ok":false"#.utf8)) && response.last == 10, "非法帧未被拒绝")
        }
        _ = try await exchange(path, Data("[0]\n".utf8), disconnect: true)
        _ = try await exchange(path, Data("{".utf8), disconnect: true)
        try await Task.sleep(for: .milliseconds(150))
        try check(calls == 1, "断开、未授权或非法请求触发了业务")
        let fragmented = Data(("{\"value\":\"" + String(repeating: "核", count: 10_000) + "\"}\n").utf8)
        try check(try await exchange(path, fragmented) == Data("{}\n".utf8), "分段请求未完成")
        try check(try await exchange(path, Data("[2]\n".utf8)).starts(with: Data(#"{"ok":false"#.utf8)), "未限制响应长度")
        _ = try await exchange(path, Data("[3]\n".utf8), abortReply: true)
        let large = try await exchange(path, Data("[3]\n".utf8))
        try check(large.count == 300012 && large.last == 10, "大响应写入不完整")

        // Four idle peers consume all slots. The next one must be closed promptly.
        try await Task.detached {
            var idle = [Int32]()
            defer { for fd in idle { close(fd) } }
            for _ in 0..<4 { idle.append(try openSocket(path)) }
            let overflow = try openSocket(path)
            defer { close(overflow) }
            var byte: UInt8 = 0
            let start = DispatchTime.now().uptimeNanoseconds
            try check(recv(overflow, &byte, 1, 0) == 0 && DispatchTime.now().uptimeNanoseconds - start < 1_500_000_000,
                      "未限制并发连接数")
            for fd in idle { try check(recv(fd, &byte, 1, 0) == 0, "空闲连接未到期") }
        }.value
        try check(try await exchange(path, request) == result, "空闲连接超时后未释放名额")

        // Restore our marked socket after its descriptor closed to emulate a crash.
        let waiting = try openSocket(path)
        defer { close(waiting) }
        try check(try await exchange(path, request) == result, "等待中的连接阻塞了其他请求")
        let abandoned = directory.appendingPathComponent("旧端点")
        try fm.moveItem(at: endpoint, to: abandoned)
        try request.write(to: endpoint)
        server.stop()
        var byte: UInt8 = 0
        try check(recv(waiting, &byte, 1, MSG_DONTWAIT) == 0, "停服没有断开等待中的连接")
        try check(try Data(contentsOf: endpoint) == request, "退出误删了替换文件")
        try refuse(directory)
        try check(try Data(contentsOf: endpoint) == request, "启动误写了既有文件")
        try fm.removeItem(at: endpoint)
        try fm.moveItem(at: abandoned, to: endpoint)
        // The cancelled dispatch source closes its listener asynchronously. The
        // moved socket is still live and must remain protected until then.
        for attempt in 0...50 {
            do { try start(); break }
            catch {
                if attempt == 50 { throw error }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        try check(try await exchange(path, request) == result, "未回收本应用的遗留端点")
        server.stop()
        server.stop()
        try check(!fm.fileExists(atPath: path), "退出未清理端点")

        let foreign = try openSocket(path, listening: true)
        defer { close(foreign) }
        let peer = try openSocket(path)
        defer { close(peer) }
        let occupied = try metadata()
        try refuse(directory)
        try check(try metadata().st_ino == occupied.st_ino, "活跃端点被替换")
        try fm.removeItem(at: endpoint)
        try fm.createSymbolicLink(at: endpoint, withDestinationURL: root.appendingPathComponent("不存在"))
        try refuse(directory)
        try check(try metadata().st_mode & S_IFMT == S_IFLNK, "软链接被替换")
        try fm.removeItem(at: endpoint)
        let alias = root.appendingPathComponent("别名")
        try fm.createSymbolicLink(at: alias, withDestinationURL: directory)
        try refuse(alias)
        try refuse(alias.appendingPathComponent("子目录"))
        try check(!fm.fileExists(atPath: directory.appendingPathComponent("子目录").path), "沿软链接创建了目录")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        try refuse(directory)
        try refuse(root.appendingPathComponent(String(repeating: "x", count: 110)))
        print("已验证聊天服务的端点保护、同用户进程核验、请求分帧、超时、限流与退出清理")
    }
}
