import SwiftUI
import AppKit
import ImageIO
import Combine

struct PreferencesView: View {
    @ObservedObject var model: Workspace
    private var motion = SweepMotion()
    var body: some View {
        Form {
            Section("桌面机器人") {
                HStack(spacing: 12) {
                    RobotStage(active:model.busy, sleeping:model.petStatus.wantsRest || !model.petEnabled)
                        .frame(width:84, height:66)
                    VStack(alignment:.leading, spacing:4) {
                        Text(!model.petEnabled ? "已隐藏" : model.petStatus == .lowPower ? "低电量模式，已暂停巡扫" : model.petStatus.wantsRest ? "正在休息" : model.busy ? "正在工作" : "正在巡逻")
                            .font(SweeperType.heading)
                        Text("拖入文件夹即可速查").font(SweeperType.secondary).foregroundStyle(.secondary)
                    }
                    Spacer()
                    GlassRow {
                        if model.petEnabled {
                            Button(model.petStatus.actionTitle(dockEnabled: model.dockEnabled)) {
                                if model.petStatus.wantsRest { model.leaveDock() } else { model.goToDock() }
                            }.disabled(model.petStatus == .lowPower)
                        }
                        Button("召回机器人") { model.summon() }
                    }.buttonStyle(SweepGlass())
                }
                Toggle("显示桌面机器人", isOn:$model.petEnabled)
                Toggle("充电基站", isOn:$model.dockEnabled).disabled(!model.petEnabled)
                VStack(alignment: .leading, spacing: 12) {
                    ReminderSample(transparency: model.noticeTransparency) { model.previewNotice() }
                        .allowsHitTesting(model.petEnabled)
                    HStack(spacing: 10) {
                        Text("提醒玻璃通透度").fixedSize()
                            .help("100% 时仅保留蓝色玻璃本身的色调，向左拖动可加深底色。")
                        Spacer(minLength: 0)
                        Slider(value:Binding(get:{ Double(model.noticeTransparency) },
                                             set:{ model.setNoticeTransparency(Int($0.rounded())) }),
                               in:0...100)
                            .accessibilityLabel("提醒玻璃通透度")
                            .accessibilityValue("\(model.noticeTransparency)%")
                            .frame(minWidth:92,idealWidth:160,maxWidth:200)
                            .disabled(motion.solid)
                        Text("\(model.noticeTransparency)%").monospacedDigit().frame(width:44,alignment:.trailing)
                        Button("桌面预览") { model.previewNotice() }.buttonStyle(SweepGlass())
                            .disabled(!model.petEnabled)
                            .help(model.petEnabled ? "在桌面机器人上方预览提醒" : "先开启桌面机器人")
                    }
                    if motion.solid {
                        Text("系统已开启减少透明度，提醒使用实色背景。")
                            .font(SweeperType.secondary).foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 4)
            }
            ChatPreferences(model:model, chat:model.chat)
            Section("扫描选项") {
                LabeledContent {
                    Button("管理…") { model.page = .locations }.disabled(model.locked)
                } label: {
                    Text(model.scopeName).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                }
                Picker("重复检测下限", selection: $model.minimumMB) {
                    Text("全部非空文件").tag(0)
                    ForEach([1, 10, 50, 100], id: \.self) { n in Text("\(n) MB").tag(n) }
                }.disabled(model.locked)
                Text("下次扫描时生效。所有大小的文件都会计入项目空间。").foregroundStyle(.secondary).font(SweeperType.secondary)
            }
            Section {
                Picker("自动扫描", selection: $model.interval) {
                    Text("关闭").tag(0)
                    Text("每 15 分钟").tag(15)
                    Text("每小时").tag(60)
                    Text("每 4 小时").tag(240)
                    Text("每天").tag(1440)
                }
                Toggle("允许系统通知", isOn: Binding(get: { model.notifications }, set: model.enableNotifications))
                Picker("待清理容量提醒", selection: $model.thresholdMB) {
                    Text("有结果就提醒").tag(0)
                    Text("100 MB").tag(100)
                    Text("500 MB").tag(500)
                    Text("1 GB").tag(1000)
                    Text("5 GB").tag(5000)
                }
            } header: { Text("后台巡检") } footer: {
                Text("先选定工作区或手动扫描一次。关闭主窗口后可在菜单栏继续巡检。低电量模式和有待确认的文件时暂停自动扫描。提醒只提供核对入口。")
            }
            Section("文件保护") {
                Label("仅在本机扫描，文件内容不会上传。", systemImage: "lock.shield")
                Text("每个项目由你确认状态。进行中和待确认的项目不会被清理。删除整单会包含项目目录内的源文件与交付物，请核对范围。")
                    .foregroundStyle(.secondary)
                Text("回收区位于当前工作区的隐藏目录内。请在移动工作区或同步到云盘前，先检查回收记录。")
                    .foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).rememberScroll(model, key:"settings")
    }
}

private struct ChatPreferences: View {
    @ObservedObject var model: Workspace
    @ObservedObject var chat: ChatControl
    var body: some View {
        Section {
            Toggle("允许在对话中核对和清理",isOn:Binding(
                get:{chat.enabled},set:{chat.setEnabled($0,model:model)}
            )).disabled(model.working || model.chatChecking)
            if chat.enabled {
                HStack {
                    Label(chat.info, systemImage:chat.connected ? "checkmark.circle.fill" : "exclamationmark.triangle")
                        .foregroundStyle(chat.connected ? Color.secondary : Color.orange)
                    Spacer()
                    if !chat.connected {
                        Button("重新连接") { chat.setEnabled(true,model:model) }
                    } else if chat.pendingCount > 0 {
                        Button("取消待确认清单（\(chat.pendingCount)）") { chat.invalidate() }
                    }
                }
                if let status=chat.lastEvent { Text(status).font(SweeperType.secondary) }
            }
        } header: { Text("对话清理") } footer: {
            Text("Codex、Claude Code 和 Antigravity 可查询已启用工作区的项目及回收批次。核对清单后，在原对话确认一次。仅已结单项目能整单清理。清单 5 分钟有效，关闭此功能会撤销待确认清单。")
        }
    }
}

/// Both samples use the exact desktop panel content. VoiceOver uses the
/// single, labelled desktop preview button alongside the slider.
private struct ReminderLens: NSViewRepresentable {
    let transparency: Int
    let preview: () -> Void
    func makeNSView(context: Context) -> NoticeGlass {
        NoticeGlass(text: NoticeGlass.previewTitle, transparency: transparency, action: preview)
    }
    func updateNSView(_ view: NoticeGlass, context: Context) {
        view.updateTransparency(transparency,
                                solid: context.environment.accessibilityReduceTransparency,
                                highContrast: context.environment.colorSchemeContrast == .increased,
                                reduceMotion: context.environment.accessibilityReduceMotion)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NoticeGlass, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }
}

@MainActor private final class PreviewBackdrop: ObservableObject {
    @Published private(set) var image: CGImage?

    func load() async {
        guard let screen = NSScreen.main, let url = NSWorkspace.shared.desktopImageURL(for: screen),
              url.isFileURL else { return }
        // Bound the decode cost independently of wallpaper resolution.
        let bitmap = await Task.detached(priority: .utility) { () -> CGImage? in
            guard let resource = try? url.resourceValues(forKeys: [.isRegularFileKey, .isUbiquitousItemKey,
                                                                    .volumeIsLocalKey, .isSymbolicLinkKey]),
                  resource.isRegularFile == true, resource.volumeIsLocal == true,
                  resource.isUbiquitousItem != true, resource.isSymbolicLink != true,
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1440
            ] as CFDictionary)
        }.value
        if !Task.isCancelled { image = bitmap }
    }
}

private struct ReminderSample: View {
    let transparency: Int
    let preview: () -> Void
    @StateObject private var wallpaper = PreviewBackdrop()

    var body: some View {
        // Show the light-window case at all times. A dark wallpaper alone
        // concealed lost contrast when the pet crossed a white document.
        HStack(spacing: 0) {
            specimen.background(Color.white)
            specimen.background {
                if let image = wallpaper.image {
                    Image(decorative: image, scale: 2).resizable().scaledToFill()
                } else {
                    SweepBackdrop()
                }
            }.clipped()
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityHidden(true)
        .task { await wallpaper.load() }
    }

    private var specimen: some View {
        ReminderLens(transparency: transparency, preview: preview)
            .fixedSize()
            .frame(maxWidth: .infinity, minHeight: 88)
    }
}
