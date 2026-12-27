import Foundation
import CoreGraphics

/// Keep the user's saved pause preference distinct from a temporary system pause.
enum PetPatrolStatus: Equatable {
    case patrolling, resting, lowPower

    init(paused: Bool, automaticRest: Bool, lowPower: Bool) {
        self = lowPower ? .lowPower : paused || automaticRest ? .resting : .patrolling
    }

    var wantsRest: Bool { self != .patrolling }

    func actionTitle(dockEnabled: Bool) -> String {
        switch self {
        case .lowPower: return "低电量模式，已暂停巡扫"
        case .resting: return "开始巡扫"
        case .patrolling: return dockEnabled ? "回站充电" : "休息一下"
        }
    }
}

/// A reset can arrive from a scan, a display notification or a power change.
struct PetInteraction {
    var press: PetDrag?
    var targeting = false
    var inMenu = false
    var suspended = false
    var glide: PetGlide?
    var placedDuringLowPower = false
    var holdPositionUntil: TimeInterval = 0

    var busy: Bool { press != nil || targeting || inMenu || suspended || glide != nil }

    func mayRestAfterScan(at time: TimeInterval) -> Bool {
        glide == nil && !placedDuringLowPower && time >= holdPositionUntil
    }

    func mayReturn(_ status: PetPatrolStatus) -> Bool {
        !busy && status.wantsRest && !(status == .lowPower && placedDuringLowPower)
    }
}

struct PetDrag {
    let station: Bool
    let carryRobot: Bool
    private let pointer: CGPoint
    private let origin: CGPoint
    private var samples: [(point: CGPoint, time: TimeInterval)]
    private(set) var moved = false

    init(pointer: CGPoint, origin: CGPoint, time: TimeInterval, station: Bool, docked: Bool) {
        self.pointer = pointer
        self.origin = origin
        self.station = station
        self.carryRobot = station && docked
        samples = [(origin, time)]
    }

    mutating func update(pointer point: CGPoint, time: TimeInterval) -> CGPoint? {
        let dx = point.x - pointer.x, dy = point.y - pointer.y
        guard moved || hypot(dx, dy) >= 3 else { return nil }
        moved = true
        let raw = CGPoint(x: origin.x + dx, y: origin.y + dy)
        // Short history smooths event jitter. Drop old samples after a pause or reversal.
        samples.removeAll { time - $0.time > 0.075 }
        if samples.count >= 2, let previous = samples.last {
            let before = samples[samples.count - 2].point
            let dot = (previous.point.x - before.x) * (raw.x - previous.point.x)
                    + (previous.point.y - before.y) * (raw.y - previous.point.y)
            if dot < 0 { samples = [previous] }
        }
        samples.append((raw, time))
        return raw
    }

    var velocity: CGPoint {
        guard let first = samples.first, let last = samples.last, last.time - first.time >= 0.004 else { return .zero }
        let dx = last.point.x - first.point.x, dy = last.point.y - first.point.y
        let scale = min(1 / (last.time - first.time), 2200 / max(1, hypot(dx, dy)))
        return CGPoint(x: dx * scale, y: dy * scale)
    }
}

/// Resist inside the visible frame so even the overshoot never covers the Dock.
struct PetBounds {
    let area: CGRect
    let size: CGSize

    func position(_ raw: CGPoint, elastic: Bool) -> CGPoint {
        func axis(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
            let high = max(lower, upper)
            let inset = min(14, (high - lower) / 2)
            guard elastic, inset > 0 else { return min(high, max(lower, value)) }
            let rest = min(high - inset, max(lower + inset, value))
            let excess = value - rest
            return rest + excess / (1 + abs(excess) / inset)
        }
        return CGPoint(x: axis(raw.x, area.minX, area.maxX - size.width),
                       y: axis(raw.y, area.minY, area.maxY - size.height))
    }

    /// A short flick away from the contacts should not be recaptured as a drop.
    func dropAtStation(origin: CGPoint, velocity: CGPoint, dock: CGPoint, subdued: Bool) -> Bool {
        let dx = origin.x - dock.x, dy = origin.y - dock.y
        guard hypot(dx, dy) < 42 else { return false }
        guard !subdued, dx * velocity.x + dy * velocity.y > 0 else { return true }
        let end = destination(origin, velocity: velocity)
        return hypot(end.x - dock.x, end.y - dock.y) < 42
    }

    func destination(_ raw: CGPoint, velocity: CGPoint) -> CGPoint {
        func project(_ value: CGFloat, _ speed: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
            let high = max(lower, upper)
            let inset = min(14, (high - lower) / 2)
            return min(high - inset, max(lower + inset, value + speed * 0.115))
        }
        return CGPoint(x: project(raw.x, velocity.x, area.minX, area.maxX - size.width),
                       y: project(raw.y, velocity.y, area.minY, area.maxY - size.height))
    }
}

/// A closed-form spring keeps the same path on 60 Hz and ProMotion displays.
/// Integrate in pointer coordinates, then use the same soft edge as direct tracking.
struct PetGlide {
    let bounds: PetBounds
    let start: CGPoint
    let velocity: CGPoint
    let destination: CGPoint
    let time: TimeInterval

    init?(bounds: PetBounds, origin: CGPoint, velocity: CGPoint, time: TimeInterval, subdued: Bool) {
        guard !subdued else { return nil }
        self.bounds = bounds
        self.start = origin
        self.velocity = velocity
        self.time = time
        destination = bounds.destination(origin, velocity: velocity)
        guard hypot(destination.x - origin.x, destination.y - origin.y) > 0.5 else { return nil }
    }

    func sample(at now: TimeInterval) -> (point: CGPoint, done: Bool) {
        let elapsed = max(0, now - time)
        if elapsed >= 0.6 { return (destination, true) }
        let omega = 2 * Double.pi / 0.36
        let decay = omega * 0.84
        let frequency = sqrt(omega * omega - decay * decay)
        let scale = exp(-decay * elapsed)
        let a = scale * cos(frequency * elapsed)
        let b = scale * sin(frequency * elapsed) / frequency
        func axis(_ value: CGFloat, _ speed: CGFloat, _ target: CGFloat) -> CGFloat {
            let offset = value - target
            return target + offset * a + (speed + decay * offset) * b
        }
        let raw = CGPoint(x: axis(start.x, velocity.x, destination.x), y: axis(start.y, velocity.y, destination.y))
        return (bounds.position(raw, elastic: true), false)
    }
}
