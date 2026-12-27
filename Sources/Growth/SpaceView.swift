import SwiftUI
import Charts

/// Capacity readouts share a transition and retain their units as the value changes.
struct SpaceAmount: View {
    let bytes: Int64
    private var motion = SweepMotion()

    var body: some View {
        Text(sizeText(bytes))
            .monospacedDigit().fixedSize()
            .contentTransition(motion.subdued ? .identity : .numericText(value: Double(bytes)))
            .animation(motion.move, value: bytes)
    }
}

struct SpaceView: View {
    @ObservedObject var monitor: SpaceMonitor
    @ObservedObject var model: Workspace
    private var motion = SweepMotion()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                disk
                alerts
                projects
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
            .frame(maxWidth: 920).frame(maxWidth: .infinity)
        }
        .rememberScroll(model, key: "growth")
    }

    private var disk: some View {
        let history = monitor.log.history
        let last = history.last
        let current = monitor.enabled && (last.map { Date().timeIntervalSince($0.time) <= 180 } ?? false)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(current || last == nil ? "启动盘可用空间" : "启动盘上次可用空间")
                    .font(SweeperType.title)
                Spacer()
                Toggle("监控", isOn: $monitor.enabled).toggleStyle(.switch)
                    .help("应用运行时每分钟采样一次")
            }
            if let last {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    SpaceAmount(bytes: last.free).font(.system(size: 34, weight: .semibold))
                    Text("共 " + sizeText(last.total)).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    if current && history.dropLast().last.map({ last.time.timeIntervalSince($0.time) <= 1800 }) == true {
                        Text("较近半小时峰值减少").foregroundStyle(.secondary)
                        SpaceAmount(bytes: monitor.log.growth).font(SweeperType.heading)
                    }
                }
                FreeSpaceChart(samples: history)
                    .equatable()
                    .frame(height: 166)
                HStack {
                    Text("最近 24 小时的采样记录（GB）")
                    Spacer(minLength: 6)
                    Text("最后采样 " + last.time.formatted(date: current ? .omitted : .abbreviated, time: .shortened))
                }
                .font(SweeperType.secondary).foregroundStyle(.secondary).monospacedDigit()
            } else {
                Text(monitor.enabled ? "正在读取启动盘空间…" : "开启监控后，每分钟记录一次可用空间。")
                    .foregroundStyle(.secondary).padding(.vertical, 8)
            }
            if let alert = monitor.latestAlert {
                Label("最近提醒  " + alert, systemImage: "bell.badge.fill")
                    .symbolRenderingMode(.multicolor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .animation(motion.move, value: history.isEmpty)
    }

    private var alerts: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("空间提醒").font(SweeperType.heading)
            GroupBox {
                VStack(spacing: 9) {
                    threshold("30 分钟内可用空间减少", $monitor.rapidGB, [1, 5, 10, 20, 50])
                    Divider()
                    threshold("可用空间低至", $monitor.lowGB, [10, 20, 30, 50, 100])
                    Divider()
                    HStack {
                        Label(model.notifications ? "系统通知已开启" : "系统通知已关闭",
                              systemImage: model.notifications ? "bell" : "bell.slash")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("通知设置…") { model.page = .preferences }
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
            }
        }
    }

    private func threshold(_ label: String, _ selection: Binding<Int>, _ levels: [Int]) -> some View {
        HStack {
            Text(label)
            Spacer()
            Picker(label, selection: selection) {
                Text("不提醒").tag(0)
                ForEach(levels, id: \.self) { n in Text("\(n) GB").tag(n) }
            }
            .labelsHidden().pickerStyle(.menu).frame(width: 114)
        }.disabled(!monitor.enabled)
    }

    private var projects: some View {
        let log = monitor.log
        let sameScope = log.scope == model.roots.map(\.path).sorted()
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("项目占用变化").font(SweeperType.heading)
                Spacer(minLength: 8)
                if !model.scanning, sameScope, let from = log.priorDate, let to = log.lastDate {
                    Text(from.formatted(date: .abbreviated, time: .shortened) + " 至 "
                         + to.formatted(date: .abbreviated, time: .shortened))
                        .font(SweeperType.secondary).foregroundStyle(.secondary)
                }
            }
            if !monitor.enabled {
                Text("监控已关闭，新的扫描结果不会记入趋势。").foregroundStyle(.secondary)
            }
            if sameScope, log.priorDate != nil {
                if log.deltas.isEmpty {
                    Text("扫描范围内的现有项目占用没有变化。").foregroundStyle(.secondary)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(log.deltas) { row in
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(row.title).font(SweeperType.medium)
                                    Text(row.origin).font(SweeperType.secondary).foregroundStyle(.secondary)
                                }
                                .lineLimit(1).truncationMode(.middle)
                                .help(row.title + "\n" + row.origin)
                                Spacer(minLength: 0)
                                if row.isNew {
                                    Text("首次发现").foregroundStyle(.secondary).fixedSize()
                                    SpaceAmount(bytes: row.size).font(SweeperType.medium)
                                } else {
                                    Text((row.delta > 0 ? "+" : "−") + sizeText(abs(row.delta)))
                                        .monospacedDigit().fixedSize().font(SweeperType.medium)
                                        .contentTransition(motion.subdued ? .identity : .numericText(value: Double(row.delta)))
                                        .animation(motion.move, value: row.delta)
                                }
                            }.padding(.vertical, 9).accessibilityElement(children: .combine)
                            Divider()
                        }
                    }
                    Text("仅列出本次仍可见的项目，最多 100 项。首次发现显示当前大小。")
                        .font(SweeperType.secondary).foregroundStyle(.secondary)
                }
            } else if monitor.enabled {
                Text(sameScope && log.lastDate != nil ? "再扫描一次相同的工作区，即可对比占用变化。"
                     : "在相同的工作区完成两次扫描后，即可对比项目占用。")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct FreeSpaceChart: View, Equatable {
    let samples: [SpaceSample]

    /// Split at gaps in the one-minute sampling schedule, including sleep and paused monitoring.
    private struct Reading: Identifiable {
        let sample: SpaceSample
        let segment: Int
        let isolated: Bool
        var id: Date { sample.time }
    }

    private var readings: [Reading] {
        var segment = 0
        return samples.indices.map { index in
            let point = samples[index]
            let starts = index == 0 || point.time.timeIntervalSince(samples[index - 1].time) > 180
            let ends = index == samples.count - 1 || samples[index + 1].time.timeIntervalSince(point.time) > 180
            if starts { segment += 1 }
            return Reading(sample: point, segment: segment, isolated: starts && ends)
        }
    }

    var body: some View {
        if let first = samples.first, let last = samples.last {
            let low = Double(samples.map(\.free).min() ?? 0) / 1e9
            let high = Double(samples.map(\.free).max() ?? 0) / 1e9
            let margin = max(0.25, (high - low) * 0.12)
            let start = min(first.time, last.time.addingTimeInterval(-1800))
            Chart(readings) { reading in
                let item = reading.sample
                let x = PlottableValue.value("时间", item.time)
                let y = PlottableValue.value("可用 GB", Double(item.free) / 1e9)
                if !reading.isolated {
                    LineMark(x: x, y: y, series: .value("连续采样", reading.segment))
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
                if reading.isolated || item.id == last.id {
                    PointMark(x: x, y: y).symbolSize(38)
                }
            }
            .foregroundStyle(Color.accentColor)
            .chartXScale(domain: start...last.time, range: .plotDimension(startPadding: 4, endPadding: 5))
            .chartYScale(domain: max(0, low - margin)...(high + margin))
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.hour().minute())
                }
            }
            .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) }
            .accessibilityLabel("启动盘可用空间，单位 GB")
        }
    }
}
