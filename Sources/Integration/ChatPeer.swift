import Darwin
import Foundation

/// This is a local IPC boundary, not a grant to every process of this uid.
/// Inspect just the executable and arguments of peers using the installed bridge.
/// No command, prompt, transcript or environment is read from the agent host.
enum ChatPeer {
    static func allowed(pid:pid_t, data:Data, directory:URL,
                        hostCheck:(String,String) -> Bool = knownHost) -> Bool {
        guard pid > 1, let request = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              let client = request["client"] as? String, let command = request["command"] as? String,
              let path = executable(pid), path.hasSuffix("/Python.app/Contents/MacOS/Python"),
              (path.hasPrefix("/Library/Developer/CommandLineTools/") || path.hasPrefix("/Applications/Xcode.app/Contents/Developer/")),
              let args = arguments(pid), let parent = parentOf(pid) else { return false }
        let hook = command == "bind_prompt" || command == "authorize_prompt"
        let name = hook ? "hooks.py" : "sweeper.py"
        let script = directory.appendingPathComponent(name)
        guard script.path == script.resolvingSymlinksInPath().path,
              let stat = try? FileManager.default.attributesOfItem(atPath:script.path),
              stat[.type] as? FileAttributeType == .typeRegular,
              (stat[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
              let perms = stat[.posixPermissions] as? NSNumber, perms.intValue & 0o022 == 0 else { return false }
        var expected = ["-E","-s","-S","-B",script.path,"--client",client]
        if hook { expected += ["--event",command == "bind_prompt" ? "after" : "confirm"] }
        guard Array(args.dropFirst()) == expected else { return false }
        var host = parent
        if hook, let shell = executable(host), ["/bin/sh","/bin/bash","/bin/zsh","/bin/dash"].contains(shell) {
            guard let grandparent = parentOf(host) else { return false }
            host = grandparent
        }
        guard let app = executable(host) else { return false }
        return hostCheck(client, app)
    }

    private static func knownHost(_ client:String, _ app:String) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let local = home.appendingPathComponent(".local/bin/" +
            (client == "antigravity" ? "agy" : client)).resolvingSymlinksInPath().path
        if app == local { return true }
        switch client {
        case "codex":
            return app == "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
                || (app.hasPrefix("/Applications/Codex.app/Contents/") && app.hasSuffix("/codex"))
                || app == URL(fileURLWithPath:"/opt/homebrew/bin/codex").resolvingSymlinksInPath().path
        case "claude":
            return (app.hasPrefix(home.path + "/Library/Application Support/Claude/claude-code/") && app.hasSuffix("/claude.app/Contents/MacOS/claude"))
                || app.hasPrefix("/Applications/Claude.app/Contents/")
        case "antigravity":
            return app.hasPrefix("/Applications/Antigravity.app/Contents/") ||
                (app.hasPrefix(home.path + "/.antigravity/") && app.hasSuffix("/agy"))
        default: return false
        }
    }

    private static func executable(_ pid:pid_t) -> String? {
        var buffer = [CChar](repeating:0,count:4096)
        guard proc_pidpath(pid,&buffer,UInt32(buffer.count)) > 0 else { return nil }
        return String(cString:buffer)
    }
    private static func parentOf(_ pid:pid_t) -> pid_t? {
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue:bsd))
        guard proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&bsd,size) == size, bsd.pbi_uid == geteuid() else { return nil }
        return pid_t(bsd.pbi_ppid)
    }
    private static func arguments(_ pid:pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN,KERN_PROCARGS2,pid]
        var count = 0
        guard sysctl(&mib,3,nil,&count,nil,0)==0, count > 4, count <= 2_097_152 else { return nil }
        var bytes = [UInt8](repeating:0,count:count)
        guard sysctl(&mib,3,&bytes,&count,nil,0)==0, count>4 else { return nil }
        let argc = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard argc == 8 || argc == 10 else { return nil }
        var cursor = 4
        while cursor < count && bytes[cursor] != 0 { cursor += 1 }
        while cursor < count && bytes[cursor] == 0 { cursor += 1 }
        var output:[String]=[]
        for _ in 0..<argc {
            guard cursor<count, let end=bytes[cursor..<count].firstIndex(of:0),
                  let arg=String(bytes:bytes[cursor..<end],encoding:.utf8) else { return nil }
            output.append(arg)
            cursor=end+1
        }
        return output
    }
}
