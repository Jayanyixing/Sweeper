import Darwin
import Foundation

private typealias ChatVerification = @Sendable (pid_t, Data) -> Bool
private typealias ChatHandler = @MainActor @Sendable (Data) async -> Data

@MainActor
final class ChatListener {
    private var server: ChatServer?

    func start(directory: URL,
               verifying: @escaping @Sendable (pid_t, Data) -> Bool = { _, _ in true },
               handler: @escaping @MainActor @Sendable (Data) async -> Data) throws {
        guard server == nil else { throw ChatSocketError.busy }
        server = try ChatServer(directory, verifying, handler)
    }

    func stop() {
        server?.stop()
        server = nil
    }

    deinit { server?.stop() }
}

private enum ChatSocketError: LocalizedError {
    case directory, busy, length, unavailable
    var errorDescription: String? {
        switch self {
        case .directory: return "聊天服务目录须归当前用户所有，权限为 0700，且路径不能含软链接。"
        case .busy: return "聊天服务已运行或端点已被占用。"
        case .length: return "聊天服务目录路径过长。"
        case .unavailable: return "无法建立本机聊天服务。"
        }
    }
}

private enum ChatSocket {
    static let name = "chat.sock"
    private static let tag = "local.yixing.Sweeper.chat"
    private static let flags = O_RDONLY | O_NOFOLLOW_ANY | O_DIRECTORY | O_NONBLOCK | O_CLOEXEC

    static func configure(_ fd: Int32) -> Bool {
        var enabled: Int32 = 1
        return fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fcntl(fd, F_SETFL, O_NONBLOCK) == 0 &&
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled))) == 0
    }

    private static func address(_ path: String, _ operation: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws -> Int32 {
        var address = sockaddr_un()
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw ChatSocketError.length }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(2 + bytes.count)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let length = socklen_t(address.sun_len)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { operation($0, length) }
        }
    }

    private static func entry(_ dir: Int32, _ file: String) throws -> stat? {
        var info = stat()
        guard fstatat(dir, file, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw ChatSocketError.unavailable
        }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid(), info.st_nlink == 1 else {
            throw ChatSocketError.busy
        }
        return info
    }

    static func remove(_ dir: Int32, _ file: String, matching original: stat) {
        guard let current = try? entry(dir, file), original.st_dev == current.st_dev,
              original.st_ino == current.st_ino,
              original.st_birthtimespec.tv_sec == current.st_birthtimespec.tv_sec,
              original.st_birthtimespec.tv_nsec == current.st_birthtimespec.tv_nsec else { return }
        unlinkat(dir, file, 0)
    }

    static func bindSocket(_ directory: URL) throws -> (Int32, Int32, stat) {
        var path = directory.path
        guard directory.isFileURL, path.hasPrefix("/"), !path.utf8.contains(0),
              !path.split(separator: "/").contains("..") else { throw ChatSocketError.directory }
        if path.hasPrefix("/tmp/") || path.hasPrefix("/var/") { path = "/private" + path }
        let target = path + "/" + name
        guard target.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else { throw ChatSocketError.length }
        let parent = open((path as NSString).deletingLastPathComponent, flags)
        guard parent >= 0 else { throw ChatSocketError.directory }
        defer { close(parent) }
        let folder = (path as NSString).lastPathComponent
        guard mkdirat(parent, folder, 0o700) == 0 || errno == EEXIST else { throw ChatSocketError.directory }
        let dir = openat(parent, folder, flags)
        guard dir >= 0 else { throw ChatSocketError.directory }
        var published = false
        defer { if !published { close(dir) } }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else {
            throw ChatSocketError.directory
        }
        guard flock(dir, LOCK_EX | LOCK_NB) == 0 else { throw ChatSocketError.busy }

        // On Darwin a full listen backlog also returns ECONNREFUSED. Only reclaim
        // our marked socket while holding the same directory lock as its creator.
        var mark: UInt8 = 1
        if let previous = try entry(dir, name) {
            guard previous.st_mode & 0o7777 == 0o600,
                  getxattr(target, tag, &mark, 1, 0, XATTR_NOFOLLOW) == 1, mark == 1 else { throw ChatSocketError.busy }
            let probe = socket(AF_UNIX, SOCK_STREAM, 0)
            guard probe >= 0 else { throw ChatSocketError.unavailable }
            defer { close(probe) }
            guard configure(probe), try address(target, { connect(probe, $0, $1) }) == -1,
                  errno == ECONNREFUSED else { throw ChatSocketError.busy }
            remove(dir, name, matching: previous)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ChatSocketError.unavailable }
        defer { if !published { close(fd) } }
        // Publish only after chmod and listen, without changing the process umask.
        let temporary = "." + UUID().uuidString.prefix(8)
        let staging = path + "/" + temporary
        guard configure(fd), try address(staging, { Darwin.bind(fd, $0, $1) }) == 0,
              let id = try entry(dir, temporary) else { throw ChatSocketError.unavailable }
        defer { if !published { remove(dir, temporary, matching: id) } }
        guard fchmodat(dir, temporary, 0o600, AT_SYMLINK_NOFOLLOW) == 0,
              setxattr(staging, tag, &mark, 1, 0, XATTR_NOFOLLOW | XATTR_CREATE) == 0,
              listen(fd, 8) == 0, let check = try entry(dir, temporary),
              id.st_ino == check.st_ino, check.st_mode & 0o7777 == 0o600,
              renameatx_np(dir, temporary, dir, name, UInt32(RENAME_EXCL)) == 0 else { throw ChatSocketError.unavailable }
        published = true
        return (dir, fd, id)
    }
}

// All mutable transport state is confined to this queue. Neither verification
// nor a slow client can block the main actor or the accept loop.
private final class ChatServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.yixing.Sweeper.chat")
    private let source: DispatchSourceRead
    private let directory: Int32
    private let identity: stat
    private static let limit = 4
    private let jobs = DispatchSemaphore(value: ChatServer.limit)
    private var clients: [Int32: ChatConnection] = [:]

    init(_ root: URL, _ verify: @escaping ChatVerification, _ handler: @escaping ChatHandler) throws {
        let (dir, fd, id) = try ChatSocket.bindSocket(root)
        directory = dir
        identity = id
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [weak self] in self?.acceptClients(fd, verify, handler) }
        source.activate()
    }

    private func acceptClients(_ listener: Int32, _ verify: @escaping ChatVerification, _ handler: @escaping ChatHandler) {
        for _ in 0..<8 {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            var uid = uid_t(), gid = gid_t(), pid = pid_t()
            var size = socklen_t(MemoryLayout<pid_t>.size)
            guard clients.count < Self.limit, ChatSocket.configure(fd), getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
                  getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { close(fd); continue }
            clients[fd] = ChatConnection(queue, fd, pid, jobs, verify, handler) { [weak self] in
                self?.clients.removeValue(forKey: fd)
            }
        }
    }

    func stop() {
        queue.sync {
            source.cancel()
            for client in clients.values { client.finish() }
            ChatSocket.remove(directory, ChatSocket.name, matching: identity)
            close(directory)
        }
    }
}

private final class ChatConnection: @unchecked Sendable {
    // Keep the descriptor alive through cancellation of both dispatch sources
    // and the nonblocking peer check immediately before running the handler.
    private final class Peer: @unchecked Sendable {
        let fd: Int32
        init(_ fd: Int32) { self.fd = fd }
        deinit { close(fd) }
        var ready: Bool {
            var byte: UInt8 = 0
            return recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) < 0 && errno == EAGAIN
        }
    }

    private let queue: DispatchQueue
    private let peer: Peer
    private let jobs: DispatchSemaphore
    private let reader: DispatchSourceRead
    private let timer: DispatchSourceTimer
    private let done: @Sendable () -> Void
    private var task: Task<Void, Never>?
    private var writer: DispatchSourceWrite?
    private var input = Data()
    private var output = Data()
    private var offset = 0

    init(_ queue: DispatchQueue, _ fd: Int32, _ pid: pid_t, _ jobs: DispatchSemaphore, _ verify: @escaping ChatVerification,
         _ handler: @escaping ChatHandler, _ done: @escaping @Sendable () -> Void) {
        self.queue = queue
        self.jobs = jobs
        self.done = done
        peer = Peer(fd)
        reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        timer = DispatchSource.makeTimerSource(queue: queue)
        reader.setEventHandler { [weak self] in self?.readRequest(pid, verify, handler) }
        reader.setCancelHandler { [peer] in withExtendedLifetime(peer) {} }
        timer.setEventHandler { [weak self] in self?.finish() }
        timer.schedule(deadline: .now() + 2)
        timer.activate()
        reader.activate()
    }

    func finish() {
        guard !reader.isCancelled else { return }
        task?.cancel()
        timer.cancel()
        reader.cancel()
        writer?.cancel()
        shutdown(peer.fd, SHUT_RDWR)
        done()
    }

    private func readRequest(_ pid: pid_t, _ verify: @escaping ChatVerification, _ handler: @escaping ChatHandler) {
        var buffer = [UInt8](repeating: 0, count: 8192)
        let count = recv(peer.fd, &buffer, buffer.count, 0)
        if count < 0 && (errno == EINTR || errno == EAGAIN) { return }
        guard count > 0, task == nil, writer == nil else { finish(); return }
        input.append(contentsOf: buffer.prefix(count))
        let limit = 64 * 1024
        if input.count < limit && !buffer.prefix(count).contains(10) { return }
        guard input.count <= limit, input.last == 10, input.firstIndex(of: 10) == input.count - 1,
              let line = String(data: input, encoding: .utf8),
              !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            respond(Data(#"{"ok":false,"error":"需要一行不超过 64 KiB 的 UTF-8 请求"}"#.utf8))
            return
        }
        input.removeLast()
        let request = input
        // A disconnected client's verification or handler may still be winding
        // down. Count it until it actually returns, without blocking this queue.
        guard jobs.wait(timeout: .now()) == .success else { finish(); return }
        timer.schedule(deadline: .now() + 90)
        task = Task.detached { [weak self, queue, jobs] in
            defer { jobs.signal() }
            guard !Task.isCancelled else { return }
            let reply: Data?
            if verify(pid, request) {
                reply = await self?.invoke(handler, request)
            } else {
                reply = Data(#"{"ok":false,"error":"仅允许已连接客户端的扫地机器人服务"}"#.utf8)
            }
            queue.async { [weak self] in
                if let reply { self?.respond(reply) } else { self?.finish() }
            }
        }
    }

    @MainActor
    private func invoke(_ handler: ChatHandler, _ request: Data) async -> Data? {
        guard !Task.isCancelled, peer.ready else { return nil }
        return await handler(request)
    }

    private func respond(_ packet: Data) {
        guard !reader.isCancelled else { return }
        if packet.isEmpty || packet.count >= 1024 * 1024 || packet.contains(10) || packet.contains(13) {
            output = Data(#"{"ok":false,"error":"聊天服务响应过长或格式异常"}"#.utf8)
        } else {
            output = packet
        }
        output.append(10)
        timer.schedule(deadline: .now() + 2)
        let source = DispatchSource.makeWriteSource(fileDescriptor: peer.fd, queue: queue)
        writer = source
        source.setEventHandler { [weak self] in self?.writeResponse() }
        source.setCancelHandler { [peer] in withExtendedLifetime(peer) {} }
        source.activate()
    }

    private func writeResponse() {
        let count = output.withUnsafeBytes { bytes in
            send(peer.fd, bytes.baseAddress?.advanced(by: offset), bytes.count - offset, 0)
        }
        if count < 0 && (errno == EINTR || errno == EAGAIN) { return }
        guard count > 0 else { finish(); return }
        offset += count
        if offset == output.count { finish() }
    }
}
