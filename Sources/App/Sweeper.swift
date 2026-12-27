import SwiftUI
import AppKit
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var workspace: Workspace?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if workspace?.canQuit == false { NSSound.beep(); return .terminateCancel }
        return .terminateNow
    }
    func applicationWillTerminate(_ notification: Notification) { workspace?.chat.stop() }
    func applicationDidFinishLaunching(_ notification: Notification) {
        if Bundle.main.bundleURL.pathExtension == "app" { UNUserNotificationCenter.current().delegate = self }
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse, withCompletionHandler handler: @escaping () -> Void) {
        let page = (response.notification.request.content.userInfo["page"] as? String).flatMap(Page.init(rawValue:)) ?? .home
        Task { @MainActor in self.workspace?.show(page); handler() }
    }
}

@main
struct SweeperApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var app
    @StateObject private var workspace = Workspace()
    var body: some Scene {
        Window("扫地机器人", id: "main") {
            MainView(model: workspace)
                .onAppear { app.workspace = workspace; workspace.start() }
        }
        .defaultSize(width: 1120, height: 742)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("打开扫地机器人") { workspace.show() }.keyboardShortcut("0")
                Button("搜索项目") {
                    workspace.show(.projects)
                    workspace.findRequest &+= 1
                }.keyboardShortcut("f").disabled(workspace.inventory == nil || workspace.locked)
                Button("扫描报告") { workspace.showScanReport = true }
                    .keyboardShortcut("i",modifiers:[.command,.option]).disabled(workspace.inventory == nil || workspace.locked)
                Button("添加工作区…") { workspace.show(); workspace.choose() }.keyboardShortcut("o")
                    .disabled(workspace.locked)
                Button(workspace.scanning ? "停止扫描" : "扫描工作区") {
                    if workspace.scanning { workspace.cancel() } else { workspace.scan() }
                }.keyboardShortcut("r").disabled(workspace.working || workspace.confirmation != nil)
            }
            CommandGroup(replacing: .appSettings) {
                Button("设置…") { workspace.show(.preferences) }.keyboardShortcut(",")
            }
        }
        MenuBarExtra("扫地机器人", systemImage: workspace.busy ? "circle.dotted" : "circle.hexagongrid.circle") {
            MenuPanel(model: workspace).font(SweeperType.body)
        }.menuBarExtraStyle(.window)
    }
}

struct MenuPanel: View {
    @ObservedObject var model: Workspace
    @Environment(\.openWindow) var openWindow
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                RobotStage(active:model.busy, sleeping:!model.scanning && model.petStatus.wantsRest)
                    .frame(width:56,height:42)
                if model.scanning {
                    ScanReadout(progress:model.scanProgress,style:.compact)
                } else {
                    VStack(alignment:.leading, spacing:4) {
                        Text("扫地机器人").font(SweeperType.heading)
                        Text(model.scopeName).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                    }
                }
                Spacer()
                Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                    .buttonStyle(.plain).disabled(model.working).help("退出扫地机器人")
            }
            if let message = model.monitorNotice {
                Button(message) { dismiss(); model.openNotice() }.lineLimit(2)
            }
            if model.inventory != nil {
                LabeledContent("待确认项目", value: String(model.orders.filter { model.phase($0) == .pending }.count))
                Button("清理已结单项目") {
                    model.page = .projects
                    model.keyword = ""
                    model.project = nil
                    model.facets = ProjectFacets()
                    model.projectFilter = .closed
                    dismiss()
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
            HStack {
                Button("设计软件缓存") { dismiss(); model.show(.designCache) }
                Spacer()
                Button("空间变化") { dismiss(); model.show(.growth) }
            }.buttonStyle(.plain)
            LabeledContent("磁盘可用", value: sizeText(model.disk.free))
            Divider()
            Toggle("桌面机器人", isOn: $model.petEnabled).toggleStyle(.switch).controlSize(.small)
            if model.petEnabled {
                HStack {
                    Button(model.petStatus.actionTitle(dockEnabled: model.dockEnabled)) { if model.petStatus.wantsRest { model.leaveDock() } else { model.goToDock() } }
                        .disabled(model.petStatus == .lowPower)
                    Spacer()
                    Button("召回机器人") { model.summon(); dismiss() }
                }.buttonStyle(.plain)
            }
            GlassRow {
                Button("打开主窗口") { dismiss(); openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
                    .buttonStyle(SweepGlass(height: 36))
                Button(model.scanning ? "停止扫描" : "开始扫描") {
                    if model.scanning { model.cancel() } else { dismiss(); model.scan() }
                }.buttonStyle(.glassProminent).disabled(model.working || model.confirmation != nil)
            }.controlSize(.large).frame(maxWidth: .infinity)
        }.padding(16).frame(width: 320)
    }
}
