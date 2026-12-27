import AppKit
import SwiftUI

@MainActor
private final class PetPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(size: NSSize) {
        super.init(contentRect: NSRect(origin: .zero, size: size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        isMovable = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenNone, .transient, .ignoresCycle]
        animationBehavior = .none
        isExcludedFromWindowsMenu = true
    }
}

@MainActor
private final class PetSurface: FolderDropView {
    var stationState: ChargingStation.State? {
        didSet { if oldValue != stationState { needsDisplay = true } }
    }
    weak var owner: PetController?
    var pressed = false { didSet { if oldValue != pressed { needsDisplay = true } } }
    var powerFeedback = false { didSet { if oldValue != powerFeedback { needsDisplay = true } } }
    var pose = RobotPose() { didSet { needsDisplay = true } }
    private var zone: NSTrackingArea?
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let zone { removeTrackingArea(zone) }
        let tracker = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                     owner: self, userInfo: nil)
        addTrackingArea(tracker)
        zone = tracker
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.clear(dirtyRect)
        defer {
            if pressed {
                NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
                NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 19, yRadius: 19).fill()
            }
            if powerFeedback { drawBadge("低电量暂停", centerY: 19) }
            drawDropFeedback(centerY: stationState == nil ? bounds.midY : 20)
        }
        if let stationState {
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ChargingStation(state: stationState, dark: dark).draw(in: context, size: bounds.size)
            return
        }
        context.saveGState()
        // Crop only transparent artboard margins so the panel hugs the chassis.
        let side: CGFloat = 116
        context.translateBy(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2 - 1)
        pose.draw(in: context, size: CGSize(width: side, height: side))
        context.restoreGState()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    override func mouseEntered(with event: NSEvent) { if stationState == nil { owner?.hover(true) } }
    override func mouseExited(with event: NSEvent) { if stationState == nil { owner?.hover(false) } }
    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event) }
        else { owner?.press(station: stationState != nil) }
    }
    override func mouseDragged(with event: NSEvent) { owner?.drag() }
    override func mouseUp(with event: NSEvent) { owner?.release() }
    override func rightMouseDown(with event: NSEvent) { owner?.menu(with: event, source: self) }
    override func accessibilityPerformPress() -> Bool { owner?.activate(station: stationState != nil); return true }
}

/// Only the application decides whether to scan, hide, or open its main window.
@MainActor
final class PetController: NSObject {
    private let onOpen: () -> Void
    private let onScan: () -> Void
    private let onHide: () -> Void
    private let robot = PetPanel(size: NSSize(width: 106, height: 88))
    private let surface = PetSurface(frame: .zero)
    private let station = PetPanel(size: NSSize(width: 104, height: 73))
    private let cradle = PetSurface(frame: .zero)
    var onDropFolders: (([URL]) -> Void)? {
        didSet { surface.receive = onDropFolders; cradle.receive = onDropFolders }
    }
    var onPauseChanged: ((Bool) -> Void)?
    var onPatrolStatusChanged: ((PetPatrolStatus) -> Void)? {
        didSet { onPatrolStatusChanged?(patrolStatus) }
    }
    private var patrolStatus: PetPatrolStatus {
        PetPatrolStatus(paused: paused, automaticRest: automaticRest, lowPower: lowPower)
    }
    private var publishedStatus: PetPatrolStatus?
    private var interaction = PetInteraction()
    private var displayLink: CADisplayLink?
    private var feedbackTimer: Timer?
    private var dockEnabled = true
    private var dockPlaced = false
    private var customDock = false
    private var automaticRest = false
    private var nextRest = 0.0
    private var wakeTimer: Timer?
    private var returnPosition: NSPoint?
    private var dockPoint: NSPoint {
        NSPoint(x: station.frame.midX - robot.frame.width / 2, y: station.frame.minY - 50)
    }
    private var docked: Bool {
        dockEnabled && dockPlaced &&
        hypot(robot.frame.minX - dockPoint.x, robot.frame.minY - dockPoint.y) < 1.5
    }
    private var wantsRest: Bool { patrolStatus.wantsRest }
    private var returning: Bool { interaction.mayReturn(patrolStatus) && dockEnabled && dockPlaced && !docked }
    var noticeTransparency = NoticeGlass.defaultTransparency {
        didSet {
            (bubble.contentView as? NoticeGlass)?.updateTransparency(noticeTransparency)
        }
    }
    private let bubble = PetPanel(size: NSSize(width: 220, height: 48))
    private var animation: Timer?
    private var dismiss: Timer?
    private var lastNotice: String?
    private var presentationObservation: NSKeyValueObservation?
    private var requestedVisible = false
    private var requestedNotice: String?
    private var fullScreen = false
    private var visible = false
    private var paused = false
    private var scanning = false
    private var reduced = false
    private var lowPower = false
    private var atRest: Bool { wantsRest && !returning }
    private var frozen: Bool { atRest || reduced || lowPower || interaction.suspended }
    private var active = false
    private var hasPosition = false
    private var lastTick = 0.0
    private var resumeAfter = 0.0
    private var angle = 0.55
    private var velocity: CGFloat = 0
    private var direction: CGFloat = -1
    private var remaining: CGFloat = 0
    private var travelX: CGFloat = 0
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    init(onOpen: @escaping () -> Void, onScan: @escaping () -> Void, onHide: @escaping () -> Void) {
        self.onOpen = onOpen
        self.onScan = onScan
        self.onHide = onHide
        super.init()
        surface.owner = self
        surface.frame = NSRect(origin: .zero, size: robot.frame.size)
        surface.setAccessibilityElement(true)
        surface.setAccessibilityRole(.button)
        surface.setAccessibilityLabel("扫地机器人")
        surface.setAccessibilityHelp("点击打开，拖动换位置，拖入文件夹扫描，右键查看更多操作")
        // The housing stays behind the robot even after the user clicks it.
        station.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
        robot.contentView = surface
        robot.title = "扫地机器人"
        cradle.owner = self
        cradle.stationState = .ready
        cradle.frame = NSRect(origin: .zero, size: station.frame.size)
        cradle.setAccessibilityElement(true)
        cradle.setAccessibilityRole(.button)
        cradle.setAccessibilityLabel("充电基站")
        station.contentView = cradle
        station.title = "充电基站"
        for target in [surface, cradle] {
            target.targeting = { [weak self] _ in
                guard let self else { return }
                self.interaction.targeting = self.surface.highlighted || self.cradle.highlighted
                if self.interaction.targeting {
                    self.stopGlide()
                    self.clearPowerFeedback()
                } else { self.resumeAfter = max(self.interaction.holdPositionUntil, self.now + 1) }
                self.resetAnimation()
            }
        }

        bubble.title = "扫描提醒"

        let local = NotificationCenter.default
        local.addObserver(self, selector: #selector(screenChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        local.addObserver(self, selector: #selector(powerChanged), name: .NSProcessInfoPowerStateDidChange, object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(powerChanged), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(sleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(wake), name: NSWorkspace.screensDidWakeNotification, object: nil)
        fullScreen = NSApp.currentSystemPresentationOptions.contains(.fullScreen)
        presentationObservation = NSApp.observe(\.currentSystemPresentationOptions, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.presentationChanged() }
        }
        powerChanged()
    }

    private func presentationChanged() {
        let current = NSApp.currentSystemPresentationOptions.contains(.fullScreen)
        guard fullScreen != current else { return }
        fullScreen = current
        update(visible: requestedVisible, paused: paused, scanning: scanning, notice: requestedNotice)
    }

    func update(visible: Bool, paused: Bool, scanning: Bool, notice: String?) {
        requestedVisible = visible
        requestedNotice = notice
        let show = visible && !fullScreen
        let entering = show && !self.visible
        let finished = self.scanning && !scanning
        if entering || self.paused != paused || scanning && !self.scanning { cancelAutomaticRest() }
        let changed = entering || self.paused != paused || self.scanning != scanning
        self.visible = show
        self.paused = paused
        self.scanning = scanning
        guard show else {
            cancelAutomaticRest()
            cancelPress()
            stopGlide()
            clearPowerFeedback()
            surface.clearDrop()
            cradle.clearDrop()
            hideNotice()
            station.orderOut(nil)
            robot.orderOut(nil)
            active = false
            resetAnimation()
            return
        }
        if entering {
            positionStation()
            if dockEnabled { station.orderFrontRegardless() }
            if hasPosition { screenChanged() } else { park() }
            robot.orderFrontRegardless()
            resumeAfter = now + 2.5
        }
        if finished && !entering && !paused && dockEnabled && interaction.mayRestAfterScan(at: now) {
            automaticRest = true
        }
        if changed { resetAnimation() }
        if let text = notice?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            if lastNotice != text {
                lastNotice = text
                showNotice(text)
            }
        } else {
            lastNotice = nil
            hideNotice()
        }
    }

    func setDockEnabled(_ enabled: Bool) {
        guard enabled != dockEnabled else { return }
        dockEnabled = enabled
        if !enabled && interaction.press?.station == true { cancelPress() }
        cancelAutomaticRest()
        if visible && enabled {
            positionStation()
            station.orderFrontRegardless()
            robot.orderFrontRegardless()
        } else {
            cradle.clearDrop()
            station.orderOut(nil)
        }
        resetAnimation()
    }

    @objc func returnToDock() { requestRest(true) }
    @objc func patrol() {
        guard patrolStatus != .lowPower else { showPowerFeedback(); return }
        requestRest(false)
    }

    private func requestRest(_ rest: Bool) {
        let changed = paused != rest
        if rest { stopGlide() }
        interaction.placedDuringLowPower = false
        interaction.holdPositionUntil = 0
        cancelAutomaticRest()
        paused = rest
        resumeAfter = now + 0.35
        remaining = 0
        resetAnimation()
        if changed { onPauseChanged?(rest) }
    }

    private func cancelAutomaticRest() {
        wakeTimer?.invalidate()
        wakeTimer = nil
        automaticRest = false
        nextRest = now + 110
    }

    private func scheduleDeparture() {
        guard automaticRest, wakeTimer == nil, !paused, !lowPower, !interaction.busy else { return }
        wakeTimer = Timer.scheduledTimer(withTimeInterval: 22, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.cancelAutomaticRest()
                self.resetAnimation()
            }
        }
    }

    func summon() {
        if !visible { update(visible: true, paused: paused, scanning: scanning, notice: requestedNotice) }
        guard visible, interaction.press == nil, !interaction.targeting else { return }
        stopGlide()
        interaction.placedDuringLowPower = lowPower
        cancelAutomaticRest()
        park()
        resetAnimation()
        robot.orderFrontRegardless()
        if bubble.isVisible { positionNotice(); bubble.orderFrontRegardless() }
        resumeAfter = now + 4
    }

    private var pointerScreen: NSScreen? { display(at: NSEvent.mouseLocation) }

    private func display(at point: NSPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func screen(containing rect: NSRect) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(NSPoint(x: rect.midX, y: rect.midY)) }
    }

    private static func clamp(_ p: NSPoint, size: NSSize, in area: NSRect) -> NSPoint {
        NSPoint(x: max(area.minX, min(area.maxX - size.width, p.x)),
                y: max(area.minY, min(area.maxY - size.height, p.y)))
    }

    private func positionStation() {
        guard dockEnabled, let display = (dockPlaced ? screen(containing: station.frame) : nil) ?? pointerScreen else { return }
        let area = display.visibleFrame
        let leftDock = area.minX > display.frame.minX + 10
        let standard = NSPoint(x: leftDock ? area.minX + 18 : area.maxX - station.frame.width - 18,
                               y: area.minY + 58)
        let retained = customDock && screen(containing: station.frame) != nil
        moveStation(retained ? station.frame.origin : standard, in: area)
    }

    private func moveStation(_ origin: NSPoint, in area: NSRect) {
        // Leave room for the robot in front of the charging contacts.
        let zone = NSRect(x: area.minX + 4, y: area.minY + 54,
                          width: max(0, area.width - 8), height: max(0, area.height - 58))
        station.setFrameOrigin(Self.clamp(origin, size: station.frame.size, in: zone))
        dockPlaced = true
    }

    private func park() {
        guard let display = pointerScreen else { return }
        let area = display.visibleFrame
        direction = -1
        velocity = 0
        remaining = 0
        if dockEnabled && screen(containing: station.frame) == display {
            place(dockPoint, in: area)
            direction = robot.frame.midX > area.midX ? -1 : 1
        } else {
            place(NSPoint(x: area.maxX - robot.frame.width - 35, y: area.minY + 12), in: area)
        }
        active = robot.frame.contains(NSEvent.mouseLocation)
        hasPosition = true
    }

    private func place(_ point: NSPoint, in area: NSRect) {
        let origin = Self.clamp(point, size: robot.frame.size, in: area)
        travelX = origin.x
        if robot.frame.origin != origin { robot.setFrameOrigin(origin) }
    }

    private func attach() {
        guard dockEnabled, dockPlaced, let area = screen(containing: station.frame)?.visibleFrame else { return }
        place(dockPoint, in: area)
        direction = robot.frame.midX > area.midX ? -1 : 1
        velocity = 0
        remaining = 0
        returnPosition = nil
        if bubble.isVisible { positionNotice() }
    }

    @objc private func screenChanged() {
        guard visible else { return }
        stopGlide()
        let keepTogether = docked
        positionStation()
        if keepTogether && !interaction.busy { attach() }
        else if let screen = screen(containing: robot.frame) { place(robot.frame.origin, in: screen.visibleFrame) }
        else if interaction.busy, let display = pointerScreen {
            place(robot.frame.origin, in: display.visibleFrame)
        } else { park() }
        if bubble.isVisible { positionNotice() }
        resetAnimation()
    }

    @objc private func sleep() {
        interaction.suspended = true
        cancelPress()
        stopGlide()
        surface.clearDrop()
        cradle.clearDrop()
        resetAnimation()
    }

    @objc private func wake() {
        interaction.suspended = false
        screenChanged()
        powerChanged()
    }

    @objc private func powerChanged() {
        (bubble.contentView as? NoticeGlass)?.updateTransparency(noticeTransparency)
        reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        if !lowPower {
            interaction.placedDuringLowPower = false
            clearPowerFeedback()
        }
        if reduced || lowPower {
            if interaction.glide != nil && lowPower { interaction.placedDuringLowPower = true }
            stopGlide()
        }
        resetAnimation()
    }

    private func resetAnimation() {
        animation?.invalidate()
        animation = nil
        velocity = 0
        returnPosition = nil
        if publishedStatus != patrolStatus {
            publishedStatus = patrolStatus
            let help = lowPower ? "低电量模式下暂停巡扫，仍可拖动基站或拖入文件夹扫描" : "点击切换回站或巡扫，拖动基站调整位置，也可拖入文件夹扫描"
            cradle.setAccessibilityHelp(help)
            cradle.toolTip = lowPower ? help : nil
            onPatrolStatusChanged?(patrolStatus)
        }
        guard visible else { return }
        if interaction.busy {
            if bubble.isVisible { positionNotice() }
            redraw()
            return
        }
        lastTick = now
        if returning && (reduced || lowPower || screen(containing: robot.frame) != screen(containing: station.frame)) {
            attach()
        }
        if atRest { scheduleDeparture() }
        redraw()
        guard !frozen else { return }
        setFrameRate(scanning ? 30 : 12)
    }

    private func setFrameRate(_ rate: Double) {
        let interval = 1 / rate
        if animation?.timeInterval == interval { return }
        animation?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.tick()
            }
        }
        timer.tolerance = 0.005
        RunLoop.main.add(timer, forMode: .default)
        animation = timer
    }

    private func tick() {
        let t = now
        let dt = min(0.1, max(0, t - lastTick))
        lastTick = t
        guard !interaction.busy else { return }
        if returning {
            setFrameRate(30)
            approachStation(dt)
            return
        }
        let canWalk = !active && !bubble.isVisible && t > resumeAfter
        if canWalk && dockEnabled && !scanning && t >= nextRest {
            automaticRest = true
            resetAnimation()
            return
        }
        setFrameRate(scanning ? 30 : canWalk ? 24 : 12)
        if canWalk, let area = robot.screen?.visibleFrame {
            if remaining <= 0 {
                remaining = .random(in: 130...330)
                if docked { direction = robot.frame.midX > area.midX ? -1 : 1 }
                else if robot.frame.minX < area.minX + 5 { direction = 1 }
                else if robot.frame.maxX > area.maxX - 5 { direction = -1 }
                else if Bool.random() { direction = -direction }
            }
            let speed: CGFloat = scanning ? 47 : 25
            velocity = min(speed, velocity + dt * 45, sqrt(remaining * 90))
            let dx = min(remaining, dt * velocity)
            remaining -= dx
            place(NSPoint(x: travelX + direction * dx, y: robot.frame.minY), in: area)
            if remaining <= 0.1 || robot.frame.minX <= area.minX + 0.5 && direction < 0 ||
                robot.frame.maxX >= area.maxX - 0.5 && direction > 0 {
                remaining = 0
                resumeAfter = t + (scanning ? 1 : .random(in: 4...10))
                velocity = 0
            }
        } else { velocity = 0 }
        angle += dt * (scanning ? 5.6 : velocity > 0 ? 3.4 : 0.56)
        redraw()
    }

    private func approachStation(_ dt: Double) {
        let p = returnPosition ?? robot.frame.origin
        let dx = dockPoint.x - p.x, dy = dockPoint.y - p.y
        let distance = hypot(dx, dy)
        let limit = max(190, distance * 2.1)
        velocity = min(limit, velocity + dt * 1100, sqrt(distance * 1700))
        let step = velocity * dt
        guard distance > max(1.5, step), let display = screen(containing: station.frame),
              display == screen(containing: robot.frame) else {
            attach()
            resetAnimation()
            return
        }
        let next = NSPoint(x: p.x + dx * step / distance, y: p.y + dy * step / distance)
        direction = dx / distance
        returnPosition = next
        place(next, in: display.visibleFrame)
        angle += dt * 3.1
        if bubble.isVisible { positionNotice() }
        if docked { attach(); resetAnimation() }
        else { redraw() }
    }

    private func redraw() {
        cradle.stationState = scanning ? .scanning : returning ? .returning : docked && atRest ? .charging : .ready
        surface.pose = RobotPose(time: frozen ? 0 : now, scanning: scanning, sleeping: atRest,
                                 still: frozen, attentive: active || bubble.isVisible || interaction.targeting,
                                 lifted: interaction.press?.moved == true && interaction.press?.station == false,
                                 heading: direction * min(1, velocity / 24), brushAngle: angle)
    }

    fileprivate func hover(_ inside: Bool) {
        active = inside
        if !inside { resumeAfter = max(interaction.holdPositionUntil, now + 1.2) }
        redraw()
    }

    private func clearPowerFeedback() {
        feedbackTimer?.invalidate()
        feedbackTimer = nil
        cradle.powerFeedback = false
    }

    private func showPowerFeedback() {
        guard visible, dockEnabled else { return }
        clearPowerFeedback()
        cradle.powerFeedback = true
        NSAccessibility.post(element: cradle, notification: .announcementRequested, userInfo: [
            .announcement: patrolStatus.actionTitle(dockEnabled: dockEnabled),
            .priority: NSAccessibilityPriorityLevel.medium.rawValue
        ])
        feedbackTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.clearPowerFeedback() }
        }
    }

    private func stopGlide() {
        displayLink?.invalidate()
        displayLink = nil
        interaction.glide = nil
    }

    @objc private func advanceGlide(_ link: CADisplayLink) {
        guard link === displayLink, let glide = interaction.glide else { return }
        let step = glide.sample(at: now)
        place(step.point, in: glide.bounds.area)
        if bubble.isVisible { positionNotice() }
        if step.done {
            stopGlide()
            active = robot.frame.contains(NSEvent.mouseLocation)
            resetAnimation()
        }
    }

    private func cancelPress() {
        interaction.press = nil
        surface.pressed = false
        cradle.pressed = false
    }

    fileprivate func press(station isStation: Bool) {
        stopGlide()
        clearPowerFeedback()
        let panel = isStation ? station : robot
        interaction.press = PetDrag(pointer: NSEvent.mouseLocation, origin: panel.frame.origin,
                                    time: now, station: isStation, docked: docked)
        (isStation ? cradle : surface).pressed = true
        resetAnimation()
    }

    @discardableResult
    fileprivate func drag() -> NSPoint? {
        let point = NSEvent.mouseLocation
        guard let display = display(at: point),
              let raw = interaction.press?.update(pointer: point, time: now),
              let press = interaction.press else { return nil }
        surface.pressed = false
        cradle.pressed = false
        if press.station {
            customDock = true
            moveStation(raw, in: display.visibleFrame)
            if press.carryRobot { attach() }
        } else {
            let bounds = PetBounds(area: display.visibleFrame, size: robot.frame.size)
            place(bounds.position(raw, elastic: !reduced && !lowPower), in: display.visibleFrame)
        }
        if bubble.isVisible { positionNotice() }
        redraw()
        return raw
    }

    fileprivate func release() {
        guard interaction.press != nil else { return }
        let raw = drag()
        guard let press = interaction.press else { return }
        cancelPress()
        remaining = 0
        active = robot.frame.contains(NSEvent.mouseLocation)
        guard press.moved else {
            activate(station: press.station)
            resetAnimation()
            return
        }

        if press.station {
            if let area = screen(containing: station.frame)?.visibleFrame {
                var origin = station.frame.origin
                if origin.y < area.minY + 74 { origin.y = area.minY + 58 }
                if origin.x < area.minX + 24 { origin.x = area.minX + 10 }
                if station.frame.maxX > area.maxX - 24 { origin.x = area.maxX - station.frame.width - 10 }
                moveStation(origin, in: area)
                if press.carryRobot { attach() }
            }
            resetAnimation()
        } else {
            releaseRobot(origin: raw ?? robot.frame.origin, velocity: press.velocity)
        }
        resumeAfter = now + 6
    }

    private func releaseRobot(origin: NSPoint, velocity: NSPoint) {
        guard let display = screen(containing: robot.frame) else { screenChanged(); return }
        let bounds = PetBounds(area: display.visibleFrame, size: robot.frame.size)
        let subdued = reduced || lowPower
        if dockEnabled && dockPlaced && display == screen(containing: station.frame) &&
            bounds.dropAtStation(origin: robot.frame.origin, velocity: velocity, dock: dockPoint, subdued: subdued) {
            attach()
            returnToDock()
            return
        }

        if lowPower {
            // Keep this location through scans and resets without changing the saved pause preference.
            cancelAutomaticRest()
            interaction.placedDuringLowPower = true
            resetAnimation()
        } else {
            if let glide = PetGlide(bounds: bounds, origin: origin, velocity: velocity, time: now, subdued: subdued) {
                interaction.glide = glide
                let link = robot.displayLink(target: self, selector: #selector(advanceGlide(_:)))
                displayLink = link
                link.add(to: .main, forMode: .common)
            }
            patrol()
        }
        interaction.holdPositionUntil = now + 6
    }

    fileprivate func activate(station: Bool) {
        if station {
            if wantsRest { patrol() } else { returnToDock() }
        } else { open() }
    }

    fileprivate func menu(with event: NSEvent, source: PetSurface) {
        stopGlide()
        interaction.inMenu = true
        resetAnimation()
        defer {
            interaction.inMenu = false
            hover(robot.frame.contains(NSEvent.mouseLocation))
            resetAnimation()
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let pause = patrolStatus.actionTitle(dockEnabled: dockEnabled)
        let action = wantsRest ? #selector(patrol) : #selector(returnToDock)
        for (label, task) in [("打开扫地机器人", #selector(open)), ("立即扫描", #selector(scan)),
                              (pause, action), ("隐藏桌宠", #selector(hide))] {
            if task == #selector(hide) { menu.addItem(.separator()) }
            let item = menu.addItem(withTitle: label, action: task, keyEquivalent: "")
            item.target = self
            item.isEnabled = (task != #selector(scan) || !scanning) && (task != #selector(patrol) || !lowPower)
        }
        NSMenu.popUpContextMenu(menu, with: event, for: source)
    }

    @objc fileprivate func open() { hideNotice(); onOpen() }
    @objc private func scan() { hideNotice(); onScan() }
    @objc private func hide() { onHide() }

    func previewNotice() {
        guard visible else { return }
        if bubble.isVisible { bubble.orderFrontRegardless(); return }
        showNotice(NoticeGlass.previewTitle, preview: true)
    }

    private func showNotice(_ text: String, preview: Bool = false) {
        dismiss?.invalidate()
        let glass = NoticeGlass(text:text, transparency:noticeTransparency, preview:preview) { [weak self] in
            if preview { self?.hideNotice() } else { self?.open() }
        }
        bubble.setContentSize(glass.bounds.size)
        bubble.contentView = glass
        positionNotice()
        bubble.orderFrontRegardless()
        redraw()
        dismiss = Timer.scheduledTimer(withTimeInterval: 14, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hideNotice() }
        }
    }

    private func positionNotice() {
        guard let area = (screen(containing: robot.frame) ?? robot.screen ?? pointerScreen)?.visibleFrame else { return }
        // A notice should remain a stable click target while the robot comes home.
        let chassis = returning ? NSRect(origin: dockPoint, size: robot.frame.size) : robot.frame
        let body = dockEnabled && chassis.intersects(station.frame) ? chassis.union(station.frame) : chassis
        let size = bubble.frame.size
        let above = body.maxY + 3
        let y = above + size.height <= area.maxY ? above : body.minY - size.height - 3
        bubble.setFrameOrigin(NSPoint(x: max(area.minX, min(area.maxX - size.width, body.midX - size.width / 2)),
                                      y: max(area.minY, min(area.maxY - size.height, y))))
    }

    private func hideNotice() {
        dismiss?.invalidate()
        dismiss = nil
        if bubble.isVisible { bubble.orderOut(nil); redraw() }
    }
}
