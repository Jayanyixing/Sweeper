#if CHAT_TESTS
import Foundation

@main enum ChatTests {
    @MainActor static func main() async throws {
        try await PlanTests.run()
        try await ControlTests.run()
        try await ListenerTests.run()
        try await bridge()
    }

    /// A disposable host exercising the same Swift command handler, Python flags,
    /// IPC and peer argument checks. Only the test runner replaces the host app.
    @MainActor private static func bridge() async throws {
        let fm = FileManager.default
        let base = URL(fileURLWithPath:"/private/tmp/SweeperChat" + UUID().uuidString,isDirectory:true)
        let home=base.appendingPathComponent("MCP",isDirectory:true)
        let root=base.appendingPathComponent("订单",isDirectory:true)
        let project=URL(fileURLWithPath:fm.currentDirectoryPath,isDirectory:true)
        let directory=project.appendingPathComponent("Bridge",isDirectory:true)
        let suite="ChatRoundTrip." + UUID().uuidString
        let prefs=UserDefaults(suiteName:suite)!
        try fm.createDirectory(at:base,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? fm.removeItem(at:base); prefs.removePersistentDomain(forName:suite) }
        try fm.createDirectory(at:home,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        try JSONEncoder().encode([root.path]).write(to:home.appendingPathComponent("roots.json"))
        let clients=["codex","claude","antigravity","prompt-codex","prompt-claude","prompt-antigravity"]
        for client in clients {
            let file=root.appendingPathComponent("output/ChatTest-\(client)/原件.psd")
            try fm.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
            try Data(client.utf8).write(to:file)
        }
        let model=Workspace(preferences:prefs,suggest:false)
        model.switchRoot(root)
        model.scan()
        for _ in 0..<500 {
            if !model.scanning { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        precondition(model.orders.count==clients.count && !model.scanning && model.roots == [root])
        for row in model.orders { model.setPhase(.closed,for:row) }
        let server=ChatListener()
        try server.start(directory:home,verifying: { pid,request in
            guard !ChatPeer.allowed(pid:pid,data:request,directory:directory) else { return false }
            return ChatPeer.allowed(pid:pid,data:request,directory:directory) { _, host in
                host.hasSuffix("/Python.app/Contents/MacOS/Python")
            }
        }) { request in
            await model.chat.handle(request,model:model)
        }
        defer { server.stop() }
        let host=Process()
        host.executableURL=URL(fileURLWithPath:"/usr/bin/python3")
        host.arguments=["-E","-s","-S","-B",project.appendingPathComponent("Tests/Chat/BridgeFlow.py").path]
        host.environment=["SWEEPER_HOME":home.path,"HOME":base.path,"LANG":"en_US.UTF-8"]
        try host.run()
        for _ in 0..<2400 {
            if !host.isRunning { break }
            try await Task.sleep(for:.milliseconds(50))
        }
        if host.isRunning { host.terminate(); throw ProjectFailure("临时对话测试超时") }
        guard host.terminationStatus == 0 else { throw ProjectFailure("临时客户端未完成联调") }
        for client in clients {
            let restored=try Data(contentsOf:root.appendingPathComponent("output/ChatTest-\(client)/原件.psd"))
            precondition(restored == Data(client.utf8))
        }
        print("PASS 三端真实 stdio、原生清理引擎、两种确认路径、临时样本完整恢复")
    }
}
#endif
