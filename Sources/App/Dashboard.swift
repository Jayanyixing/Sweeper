import AppKit
import SwiftUI
import Combine

struct Dashboard: View {
    @ObservedObject var model: Workspace
    private var motion = SweepMotion()

    @Namespace private var glass

    var body: some View {
        GeometryReader { proxy in
            let compact = proxy.size.width < 670 || proxy.size.height < 590
            let gap: CGFloat = compact ? 20 : 24
            ScrollView {
                VStack(alignment: .leading, spacing: gap) {
                    console(compact: compact)
                    VStack(alignment: .leading, spacing: compact ? 24 : 32) {
                        if let inventory = model.inventory {
                            projects(inventory)
                        } else if let recent = model.previousOverview {
                            lastScan(recent)
                        } else if !model.scanning {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(model.roots.isEmpty ? "还未选择工作区" : "扫描工作区").font(SweeperType.title)
                                Text(model.roots.isEmpty ? "选择存放项目的文件夹，查看文件占用。" :
                                     "扫描后可以按项目核对文件。确认结单后才能清理整单。")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        files(model.inventory)
                    }
                    .padding(.horizontal, compact ? 8 : 12)
                }
                .padding(.horizontal, compact ? 16 : 24)
                .padding(.top, 12)
                .padding(.bottom, 24)
                .frame(maxWidth: 960).frame(maxWidth: .infinity)
                .animation(motion.move, value: model.inventory != nil)
            }
            .rememberScroll(model, key: "overview")
        }
    }

    private func console(compact: Bool) -> some View {
        let shell = RoundedRectangle(cornerRadius: 22, style: .continuous)
        let stage: CGFloat = compact ? 112 : 132
        return HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 16) {
                ZStack(alignment: .leading) {
                    if model.scanning {
                        ScanReadout(progress: model.scanProgress, style: .dashboard)
                            .transition(motion.labelSwap)
                    } else {
                        DashboardStorage(monitor: model.monitor) { model.page = .growth }
                            .transition(motion.labelSwap)
                    }
                }.frame(minHeight: 96, alignment: .leading)
                controls
                    // Maintain clear glass over the dark artwork when Finder is
                    // active. The rest of the window retains system activation.
                    .environment(\.appearsActive, true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { model.page = .pet } label: {
                RobotStage(active: model.busy, sleeping: !model.scanning && (model.petStatus.wantsRest || !model.petEnabled))
                    .frame(width: stage * 1.42, height: stage)
                    .contentShape(Ellipse())
            }
            .buttonStyle(.plain)
            .modifier(DashboardHover(scale: 1.04))
            .help("桌面机器人").accessibilityLabel("设置桌面机器人")
        }
        .padding(.horizontal, compact ? 20 : 24).padding(.vertical, 20)
        .background {
            ZStack(alignment: .bottomLeading) {
                SweepBackdrop()
                if !motion.solid && !motion.increased {
                    ConsoleLight(scanning: model.scanning)
                        .frame(maxWidth: 480, maxHeight: 88, alignment: .bottomLeading)
                }
            }
            .clipShape(shell)
        }
        .overlay {
            if motion.increased { shell.strokeBorder(.white.opacity(0.30), lineWidth: 0.5).allowsHitTesting(false) }
        }
        .foregroundStyle(.white.opacity(0.96))
        .environment(\.colorScheme, .dark)
        .animation(motion.move, value: model.scanning)
    }

    private var controls: some View {
        let scanning = model.scanning
        let hasResults = model.inventory != nil
        let choose = model.roots.isEmpty
        return GlassRow {
            Button {
                if scanning { model.cancel() } else { model.scan() }
            } label: {
                Label(scanning ? "停止扫描" : choose ? "选择工作区" : hasResults ? "重新扫描" : "开始扫描",
                      systemImage: scanning ? "stop.fill" : choose ? "folder.fill" : hasResults ? "arrow.clockwise" : "viewfinder")
            }
            .buttonStyle(SweepGlass(!scanning && hasResults ? .secondary : .primary, height: 44))
            .glassEffectID("scan", in: glass)
            .disabled(scanning ? model.working : model.locked)
            if !scanning && hasResults {
                Button("查看项目", systemImage: "arrow.right") { model.openProjects() }
                    .buttonStyle(SweepGlass(.primary, height: 44))
                    .glassEffectID("projects", in: glass)
                    .disabled(model.locked)
            }
        }
    }

    private func lastScan(_ recent: ScanOverview) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text("上次完整扫描  ·  " + recent.date.formatted(date:.abbreviated,time:.shortened))
                    .font(SweeperType.medium)
                Text("\(recent.projects) 个项目  ·  \(recent.files.formatted()) 个文件  ·  \(sizeText(recent.bytes))")
                    .monospacedDigit().font(SweeperType.secondary).foregroundStyle(.secondary)
            }
            Spacer()
            Button { model.forgetOverview() } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("清除上次扫描摘要")
                .accessibilityLabel("清除上次扫描摘要")
        }
    }

    private func projects(_ inventory: Inventory) -> some View {
        let rows = model.orders
        let stats = ProjectPhase.allCases.map { phase in
            let matches = rows.filter { model.phase($0) == phase }
            return (phase, matches.count, matches.reduce(Int64(0)) { $0+$1.bytes })
        }
        let total = stats.reduce(Int64(0)) { $0+$1.2 }
        let ready = rows.filter { model.phase($0) == .closed && $0.reason == nil }
        let extra = model.projectSources.readOnly.count
        let problems = inventory.diagnostics.issueCount
        let partial = !model.unavailableRoots.isEmpty
        return VStack(alignment:.leading,spacing:12) {
            HStack(alignment:.center,spacing:12) {
                VStack(alignment:.leading,spacing:5) {
                    HStack(alignment:.firstTextBaseline,spacing:9) {
                        Text("项目占用").font(SweeperType.title)
                        SpaceAmount(bytes:total).font(SweeperType.title)
                    }
                    Text("\(rows.count) 个工作区项目" + (extra>0 ? "  ·  另有 \(extra) 个只读项目" : "")
                         + "  ·  \(inventory.count.formatted()) 个文件  ·  " + inventory.scanned.formatted(date:.omitted, time:.shortened))
                        .font(SweeperType.secondary).foregroundStyle(.secondary)
                }
                Spacer(minLength:0)
                Button {
                    model.showScanReport = true
                } label: {
                    Label(partial ? "\(model.unavailableRoots.count) 个工作区未扫描" :
                            problems > 0 ? "\(problems) 项需核对" : "扫描报告",
                          systemImage:partial || problems > 0 ? "exclamationmark.triangle" : "doc.text.magnifyingglass")
                    .foregroundStyle(partial || problems > 0 ? Color.orange : Color.accentColor)
                }.buttonStyle(.plain).fixedSize().disabled(model.locked)
            }
            GeometryReader { geo in
                HStack(spacing:0) {
                    ForEach(stats,id:\.0) { phase,_,amount in
                        if amount > 0 {
                            Rectangle().fill(tint(phase))
                                .frame(width:geo.size.width * CGFloat(amount)/CGFloat(max(1,total)))
                        }
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
                    .background(.primary.opacity(0.07)).clipShape(Capsule())
            }.frame(height:8).accessibilityHidden(true)
            HStack(spacing:10) {
                ForEach(stats,id:\.0) { phase, count, amount in
                    Button { model.openProjects(phase:phase) } label: {
                        VStack(alignment:.leading,spacing:5) {
                            HStack(spacing:6) {
                                Circle().fill(tint(phase)).frame(width:8,height:8)
                                Text("\(phase.rawValue) \(count)").font(SweeperType.medium)
                                Image(systemName:"chevron.right").font(.caption2).foregroundStyle(.secondary)
                            }
                            SpaceAmount(bytes:amount).font(SweeperType.title)
                        }.frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(count == 0 || model.locked)
                        .modifier(DashboardHover(scale:1,highlight:true))
                }
            }
            if !ready.isEmpty && ready.count != stats.first(where: { $0.0 == .closed })?.1 {
                Button { model.openProjects(phase:.closed) } label: {
                    Label("已结单可核对 \(ready.count) 项  ·  \(sizeText(ready.reduce(0){$0+$1.bytes}))",systemImage:"checkmark.circle")
                        .font(SweeperType.medium).lineLimit(1)
                }.buttonStyle(.link).disabled(model.locked)
            }
            if !rows.isEmpty { largeProjects(rows).padding(.top, 12) }
        }
    }

    private func tint(_ phase:ProjectPhase) -> Color {
        switch phase {
        case .pending: SweepPalette.blue
        case .active: SweepPalette.amber
        case .closed: SweepPalette.emerald
        }
    }

    private func largeProjects(_ orders:[OrderRow]) -> some View {
        let large = orders.filter { $0.bytes >= ProjectSize.large.rawValue }
        let size = large.reduce(Int64(0)) { $0+$1.bytes }
        let shown = (large.isEmpty ? orders : large).sorted { $0.bytes > $1.bytes }
        let maximum = max(1, shown.first?.bytes ?? 0)
        return VStack(alignment:.leading,spacing:6) {
            HStack {
                Text(large.isEmpty ? "占用最多的项目" : "大项目").font(SweeperType.title)
                if !large.isEmpty {
                    Text("\(large.count) 项  ·  \(sizeText(size))").font(SweeperType.secondary).foregroundStyle(.secondary)
                }
                Spacer()
                Button(large.isEmpty ? "查看全部" : "查看 500 MB 以上") {
                    model.openProjects(matching: ProjectFacets(size:large.isEmpty ? .any : .large))
                }.buttonStyle(.link)
            }
            ForEach(shown.prefix(3)) { row in
                Button { model.openProjects(inspecting:row) } label: {
                    HStack(spacing:10) {
                        Image(systemName:"folder.fill").foregroundStyle(SweepPalette.blue).frame(width:22)
                        Text(row.name).font(SweeperType.medium).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength:2)
                        Text(model.phase(row).rawValue).foregroundStyle(.secondary).font(SweeperType.secondary)
                        GeometryReader { geometry in
                            Capsule().fill(SweepPalette.blue)
                                .frame(width:geometry.size.width * CGFloat(row.bytes) / CGFloat(maximum))
                        }
                        .frame(width: 88, height: 4)
                        .background(.primary.opacity(0.07), in: .capsule).accessibilityHidden(true)
                        Text(sizeText(row.bytes)).frame(width:84,alignment:.trailing).monospacedDigit()
                        Image(systemName:"chevron.right").font(SweeperType.badge).foregroundStyle(.secondary)
                    }.frame(minHeight:30).contentShape(Rectangle())
                }.buttonStyle(.plain).modifier(DashboardHover(scale:1,highlight:true))
                    .help("查看 \(row.name)  ·  \(row.origin)")
            }
        }.disabled(model.locked)
    }

    private func files(_ inventory: Inventory?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(inventory == nil ? "扫描内容" : "待核对文件").font(SweeperType.title)
                Spacer(minLength: 8)
                if let inventory {
                    SpaceAmount(bytes: inventory.available).font(SweeperType.heading)
                }
            }.padding(.bottom, 6)
            if let inventory {
                let protected = inventory.protectedGroups
                let groups = "\(inventory.groups.count.formatted()) 组"
                    + (protected > 0 ? "，\(protected.formatted()) 组只读" : "")
                row(.duplicates, groups + "  ·  检测下限 " + sizeText(inventory.minimum), inventory.duplicateBytes)
                row(.cache, "\(inventory.caches.count.formatted()) 项", inventory.cacheBytes)
            } else {
                row(.duplicates, "每个工作区至少保留一份", nil)
                row(.cache, "访达目录记录和编译缓存", nil)
            }
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(inventory == nil ? "扫描只读取文件，移动前会请你确认。"
                    : "待核对文件已计入项目占用。清空废纸篓后才能确认实际释放量。")
                    .font(SweeperType.secondary).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("设计软件缓存", systemImage: Page.designCache.icon) { model.page = .designCache }
                    .buttonStyle(.link).fixedSize()
            }.padding(.top, 14)
        }
    }

    private func row(_ page: Page, _ detail: String, _ bytes: Int64?) -> some View {
        Button { model.page = page } label: {
            HStack(spacing: 12) {
                Image(systemName: page.icon).font(.system(size: 17, weight: .medium))
                    .foregroundStyle(Color.accentColor).frame(width: 24)
                Text(page.rawValue).font(SweeperType.heading).fixedSize()
                Text(detail).font(SweeperType.secondary).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if let bytes { SpaceAmount(bytes: bytes).font(SweeperType.medium) }
                Image(systemName: "chevron.right").font(SweeperType.badge).foregroundStyle(.secondary)
            }.frame(minHeight: 36).contentShape(Rectangle())
        }
        .buttonStyle(.plain).modifier(DashboardHover(scale: 1, highlight: true))
        .disabled(model.busy)
    }
}

private struct ConsoleLight: View {
    let scanning: Bool
    private var motion = SweepMotion()
    var body: some View {
        // Only the background art changes. No view capture, extra glass
        // surface or continuous rendering loop is needed behind the controls.
        MeshGradient(width: 4, height: 5, points: [
            [0, 0],    [0.24, 0],    [0.60, 0],    [1, 0],
            [0, 0.57], [0.24, 0.23], [0.60, 0.44], [1, 0.15],
            [0, 0.78], [0.24, 0.52], [0.60, 0.70], [1, 0.28],
            [0, 0.87], [0.24, 0.65], [0.60, 0.79], [1, 0.42],
            [0, 1],    [0.24, 1],    [0.60, 1],    [1, 1]
        ], colors: [
            .clear, .clear, .clear, .clear,
            SweepPalette.indigo.opacity(0.22), SweepPalette.ocean.opacity(0.30), .clear, .clear,
            SweepPalette.blue.opacity(0.30), SweepPalette.sky.opacity(0.46), SweepPalette.blue.opacity(0.38), .clear,
            SweepPalette.indigo.opacity(0.30), SweepPalette.ocean.opacity(0.46), SweepPalette.indigo.opacity(0.24), .clear,
            .clear, .clear, .clear, .clear
        ])
        .scaleEffect(x: scanning && !motion.subdued ? 1.4 : 1, y: 1, anchor: .leading)
        .opacity(scanning ? 1 : 0.80)
        .animation(motion.move, value: scanning)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct DashboardStorage: View {
    @ObservedObject var monitor: SpaceMonitor
    let open: () -> Void
    private var motion = SweepMotion()

    var body: some View {
        let last = monitor.log.history.last
        let current = monitor.enabled && (last.map { Date().timeIntervalSince($0.time) <= 180 } ?? false)
        let low = current && monitor.lowGB > 0 && (last?.free ?? .max) <= Int64(monitor.lowGB) * 1_000_000_000
        return Button(action: open) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: low ? "exclamationmark.triangle.fill" : "internaldrive.fill")
                        .foregroundStyle(low ? Color.orange : Color.secondary)
                    Text(current || last == nil ? "启动盘可用空间" : "启动盘上次可用空间")
                        .font(SweeperType.heading)
                    Image(systemName: "chevron.right").font(SweeperType.badge).foregroundStyle(.secondary)
                }
                if let last {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(sizeText(last.free)).font(SweeperType.hero).tracking(-1.2)
                            .lineLimit(1).minimumScaleFactor(0.65).monospacedDigit()
                            .contentTransition(motion.subdued ? .identity : .numericText(value: Double(last.free)))
                        Text("共 " + sizeText(last.total)).foregroundStyle(.white.opacity(0.62)).fixedSize()
                    }
                    let recent = monitor.log.history.filter { last.time.timeIntervalSince($0.time) <= 1800 }
                    HStack(spacing: 9) {
                        if !current {
                            Text(monitor.enabled ? "上次采样" : "监控已关闭")
                            Text(last.time.formatted(date: .abbreviated, time: .shortened))
                        } else if let first = recent.first, recent.count > 1 {
                            let delta = last.free - first.free
                            trend(recent).frame(width: 80, height: 21)
                            Text(changeText(delta, span: last.time.timeIntervalSince(first.time)))
                                .contentTransition(motion.subdued ? .identity : .numericText())
                                .animation(motion.response, value: delta)
                                .help("从 " + first.time.formatted(date: .omitted, time: .shortened)
                                      + " 到 " + last.time.formatted(date: .omitted, time: .shortened) + " 的净变化")
                        } else {
                            Text("采样于 " + last.time.formatted(date: .omitted, time: .shortened))
                        }
                    }
                    .font(SweeperType.secondary).foregroundStyle(.white.opacity(0.62)).monospacedDigit()
                } else {
                    Text(monitor.enabled ? "正在读取…" : "监控已关闭").font(SweeperType.title)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(DashboardHover(scale: 1.01))
        .help("查看空间变化和监控设置")
        .accessibilityHint("查看空间变化和监控设置")
    }

    private func changeText(_ delta: Int64, span: TimeInterval) -> String {
        let minutes = Int((span / 60).rounded())
        let period = minutes > 0 ? "近 \(minutes) 分钟" : "较上次采样"
        return period + (delta == 0 ? "无变化" : (delta > 0 ? " +" : " −") + sizeText(abs(delta)))
    }

    private func trend(_ points: [SpaceSample]) -> some View {
        Canvas { context, size in
            guard let first = points.first, let last = points.last else { return }
            let duration = last.time.timeIntervalSince(first.time)
            guard duration > 0 else { return }
            let values = points.map(\.free)
            let minimum = Double(values.min() ?? 0)
            let maximum = Double(values.max() ?? 0)
            let span = max(maximum - minimum, 500_000_000)
            let center = (minimum + maximum) / 2
            var line = Path()
            for (i, sample) in points.enumerated() {
                let x = sample.time.timeIntervalSince(first.time) / duration * (size.width - 4) + 2
                let y = size.height / 2 - (Double(sample.free) - center) / span * (size.height - 6)
                if i == 0 || sample.time.timeIntervalSince(points[i - 1].time) > 180 {
                    line.move(to: CGPoint(x: x, y: y))
                } else { line.addLine(to: CGPoint(x: x, y: y)) }
            }
            context.stroke(line, with: .color(SweepPalette.cyan), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
            if let end = line.currentPoint {
                context.fill(Path(ellipseIn: CGRect(x: end.x - 2, y: end.y - 2, width: 4, height: 4)), with: .color(SweepPalette.cyan))
            }
        }.accessibilityHidden(true)
    }
}

private struct DashboardHover: ViewModifier {
    let scale: CGFloat
    var highlight = false
    @StateObject private var pointer = SweepPointer()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .background {
                if highlight {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primary.opacity(pointer.inside ? 0.055 : 0))
                        .padding(.horizontal, -9)
                }
            }
            .scaleEffect(pointer.inside && !reduceMotion ? scale : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: pointer.inside)
            .onHover { pointer.inside = $0 }
    }
}

private final class StagePower: ObservableObject {
    @Published var low = ProcessInfo.processInfo.isLowPowerModeEnabled
    init() {
        NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
            .receive(on: RunLoop.main)
            .map { _ in ProcessInfo.processInfo.isLowPowerModeEnabled }
            .assign(to: &$low)
    }
}

struct RobotStage: View {
    let active: Bool
    let sleeping: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorScheme) private var scheme
    @StateObject private var power = StagePower()

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let side = min(size.height * 1.2, size.width * 1.04)
            let resting = sleeping || power.low
            let sweep = active && !resting && !reduceMotion
            ZStack {
                if sweep {
                    ScanPulse(dark: scheme == .dark, opaque: opaque)
                        .transition(.opacity)
                }
                RobotPortrait(scanning: active && !resting, sleeping: resting)
                    .frame(width: side, height: side)
                    .offset(y: sweep ? -3 : 0)
            }
            .frame(width: size.width, height: size.height)
            .animation(reduceMotion || resting ? nil : .smooth(duration: 0.35), value: sweep)
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// An indeterminate sweep projected onto the floor, independent of file counts.
private struct ScanPulse: View {
    let dark: Bool
    let opaque: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 24)) { clock in
            Canvas { context, size in
                let t = clock.date.timeIntervalSinceReferenceDate
                let cycle = t.truncatingRemainder(dividingBy: 2.4) / 2.4
                let width = min(size.width * 0.96, size.height * 1.81)
                for i in 0..<2 {
                    let phase = (cycle + Double(i) * 0.5).truncatingRemainder(dividingBy: 1)
                    let w = width * (0.59 + 0.41 * phase)
                    let h = w * 0.26
                    let rect = CGRect(x: (size.width - w) / 2, y: size.height * 0.74 - h / 2, width: w, height: h)
                    let intensity = sin(.pi * phase) * (dark ? 0.63 : 0.48)
                    let ink = dark ? SweepPalette.cyan : Color.sea
                    context.stroke(Path(ellipseIn: rect), with: .color(ink.opacity(intensity)), lineWidth: 1.7)
                }
            }
        }
    }
}
