#if REGISTRY_TESTS
import Foundation
@main struct BridgeTests {
    static func main() async throws {
        let fm = FileManager.default
        let temp = WorkspaceScanner.canonicalRoot(fm.temporaryDirectory)!.appendingPathComponent(UUID().uuidString,isDirectory:true)
        let home = temp.appendingPathComponent("登记",isDirectory:true)
        try fm.createDirectory(at:home,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        defer { try? fm.removeItem(at:temp) }
        let script = home.appendingPathComponent("sweeper.py")
        try fm.copyItem(at:URL(fileURLWithPath:fm.currentDirectoryPath).appendingPathComponent("Bridge/sweeper.py"),to:script)
        let alpha = temp.appendingPathComponent("甲工作区",isDirectory:true)
        let beta = temp.appendingPathComponent("乙工作区",isDirectory:true)
        let roots = [alpha,beta]
        let a = alpha.appendingPathComponent("output/江边空间/a.pdf")
        let b = beta.appendingPathComponent("tmp/灯光测试/b.pdf")
        let c = beta.appendingPathComponent("tmp/灯光测试/c.dwg")
        let draft = beta.appendingPathComponent("tmp/灯光测试/d.pdf")
        for f in [a,b,c,draft] {
            try fm.createDirectory(at:f.deletingLastPathComponent(),withIntermediateDirectories:true)
            try Data("contents".utf8).write(to:f)
        }
        try AgentBridge.publish(roots.map(\.path),name:"roots.json",at:home)
        func tag(_ client:String,_ path:URL,_ role:String) throws {
            let proc = Process()
            proc.executableURL=URL(fileURLWithPath:"/usr/bin/python3")
            proc.arguments=["-E","-s","-S","-B","-c","import sweeper,sys; out=sweeper.register(sys.argv[1],'','',[dict(path=sys.argv[2],role=sys.argv[3])],source='mcp',order='联合订单'); assert out['registered']==1",client,path.path,role]
            proc.environment=["SWEEPER_HOME":home.path,"HOME":NSHomeDirectory(),"LANG":"en_US.UTF-8"]
            proc.currentDirectoryURL=home
            try proc.run();proc.waitUntilExit()
            precondition(proc.terminationStatus==0)
        }
        try tag("codex",a,"final")
        try tag("claude",b,"original")
        try tag("antigravity",c,"dependency")
        let raw=try await WorkspaceScanner.scan(roots:roots, minimumBytes:1) {_,_ in}
        let records = try RegistryModel.snapshot(at:home)
        precondition(records.count==3)
        let scan = AgentBridge.enriched(raw,using:records)
        let inv = Inventory(scan,minimum:1)
        precondition(inv.projects.count==2 && inv.proposals.contains(where:{$0.name=="联合订单" && $0.origins==2}))
        precondition(inv.byPath.count==1 && inv.byPath[draft.path] != nil)
        let recommendations = FinalIndex(projects:inv.projects)
        precondition(recommendations.candidates.map(\.id)==[a.path])
        let plans = try RetentionPlan.prepareOrder(projects:inv.projects.map(\.manifest), files:scan.files,keeping:[a.path])
        let removal = plans.flatMap(\.remove)
        precondition(removal.map(\.id)==[draft.path])
        try AgentBridge.recheck(removal,at:home)
        try tag("claude",draft,"final")
        do { try AgentBridge.recheck(removal,at:home); fatalError("late change accepted") } catch {}
        try AgentBridge.publish([alpha.path],name:"roots.json",at:home)
        let reduced = try RegistryModel.snapshot(at:home)
        precondition(reduced.map(\.path)==[a.path])
        print("PASS 真实 Python 登记库到 Swift 读取、跨来源建议、原件/依赖/终稿保护、清理前复查和撤回工作区")
    }
}
#endif
