import SwiftUI

/// Consistent indeterminate progress in the dashboard, menu and cleanup list.
/// Keep the stage and units still while the file count rolls.
struct ScanReadout: View {
    enum Style { case compact, dashboard, centered }
    @ObservedObject var progress: WorkspaceScanProgress
    let style: Style
    private var motion = SweepMotion()

    @ViewBuilder private func headline(_ value: WorkspaceScanProgress.Reading, showStage: Bool) -> some View {
        if let count = value.count {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(verbatim: (showStage ? value.stagePrefix : "") + "已扫描 ")
                Text(verbatim: count.formatted())
                    .monospacedDigit()
                    .contentTransition(motion.subdued ? .identity : .numericText(value: Double(count)))
                    .animation(motion.subdued ? nil : .spring(response: 0.28, dampingFraction: 0.84), value: count)
                Text(" 个文件")
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(showStage ? value.headline : value.total)
        } else {
            Text(verbatim: value.phase)
        }
    }

    var body: some View {
        let value = progress.reading
        let compact = style == .compact
        let centered = style == .centered
        VStack(alignment: centered ? .center : .leading, spacing: compact ? 4 : 8) {
            ViewThatFits(in: .horizontal) {
                headline(value, showStage: true).fixedSize()
                headline(value, showStage: false).minimumScaleFactor(0.80)
            }
            .font(compact ? SweeperType.medium : SweeperType.title.weight(.medium))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .accessibilityHint(value.phase)
            TimelineView(.periodic(from:progress.began, by:1)) { tick in
                let elapsed = max(0,Int(tick.date.timeIntervalSince(progress.began)))
                let idle = tick.date.timeIntervalSince(progress.lastChange) >= 8
                HStack(spacing:6) {
                    if idle && progress.currentRoot != nil && value.phase.hasPrefix("正在读取") {
                        Label(compact ? "等待目录响应" : "等待目录响应，请检查权限提示",systemImage:"clock").foregroundStyle(.orange)
                            .help(progress.currentRoot?.path ?? "")
                    } else if let root=progress.currentRoot, progress.total > 0 {
                        Text("\(progress.position)/\(progress.total) · \(Locations.label(root))")
                            .lineLimit(1).truncationMode(.middle).help(Locations.abbreviate(root))
                    }
                    Text(String(format:"%d:%02d",elapsed/60,elapsed%60)).monospacedDigit().fixedSize()
                }
                .font(SweeperType.secondary).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
        .accessibilityElement(children: .combine)
        .help(value.text)
    }
}

struct WorkspaceScanBar: View {
    @ObservedObject var model: Workspace
    var body: some View {
        HStack(spacing: 10) {
            RobotStage(active:true, sleeping:false)
                .frame(width:56,height:40)
            ScanReadout(progress:model.scanProgress,style:.compact)
                .frame(width: 254,alignment:.leading)
            Button { model.cancel() } label: {
                Image(systemName:"stop.fill")
                    .font(.system(size:11, weight:.semibold))
                    .foregroundStyle(.primary)
                    .frame(width:28,height:28)
                    .background(.primary.opacity(0.08), in:.circle)
                    .contentShape(Circle())
            }
            .buttonStyle(SweepPress(factor:0.96))
            .help("停止扫描（⌘R）")
            .accessibilityLabel("停止扫描")
        }
        .fixedSize(horizontal:false, vertical:true)
        .modifier(ActionSurface())
    }
}
