import Foundation
import CoreGraphics

/// Headless pointer samples in AppKit screen coordinates. No windows, defaults or files.
@main
struct PetMotionTests {
    private static let size = CGSize(width: 106, height: 88)
    private static let screen = CGRect(x: -1440, y: -180, width: 1440, height: 850)

    static func main() {
        testPatrol()
        testTracking()
        testBounds()
        testMomentum()
        print("桌宠通过，已核对低电量巡扫、手势优先、拖动反向与中断、跨屏边界、惯性和静态模式")
    }

    private static func testPatrol() {
        for paused in [true, false] {
            for auto in [true, false] {
                let low = PetPatrolStatus(paused: paused, automaticRest: auto, lowPower: true)
                precondition(low == .lowPower && low.wantsRest)
                precondition(low.actionTitle(dockEnabled: true).contains("低电量"))
                let normal = PetPatrolStatus(paused: paused, automaticRest: auto, lowPower: false)
                precondition(normal == (paused || auto ? .resting : .patrolling))
            }
        }
        precondition(PetPatrolStatus.patrolling.actionTitle(dockEnabled: false) == "休息一下")
        precondition(PetPatrolStatus.resting.actionTitle(dockEnabled: true) == "开始巡扫")
        var state = PetInteraction()
        let rest = PetPatrolStatus(paused: false, automaticRest: true, lowPower: false)
        precondition(state.mayReturn(rest) && state.mayReturn(.lowPower))
        precondition(!state.mayReturn(.patrolling))
        state.press = PetDrag(pointer: .zero, origin: .zero, time: 0, station: false, docked: false)
        precondition(!state.mayReturn(rest) && !state.mayReturn(.lowPower))
        _ = state.press?.update(pointer: CGPoint(x: 180, y: -16), time: 0.06)
        precondition(!state.mayReturn(rest) && !state.mayReturn(.lowPower))
        state.press = nil
        state.placedDuringLowPower = true
        precondition(!state.mayReturn(.lowPower))
        precondition(!state.mayRestAfterScan(at: 200))
        state.placedDuringLowPower = false
        state.holdPositionUntil = 15
        precondition(!state.mayRestAfterScan(at: 14) && state.mayRestAfterScan(at: 16))
        state.targeting = true
        precondition(!state.mayReturn(rest) && !state.mayReturn(.lowPower))
        state.targeting = false
        state.inMenu = true
        precondition(!state.mayReturn(rest))
        state.inMenu = false
        state.suspended = true
        precondition(!state.mayReturn(.lowPower))
        state.suspended = false
        precondition(state.mayReturn(rest))
    }

    private static func testTracking() {
        var press = PetDrag(pointer: CGPoint(x: -100, y: 45), origin: CGPoint(x: -130, y: 5),
                            time: 0, station: false, docked: true)
        precondition(!press.carryRobot)
        precondition(press.update(pointer: CGPoint(x: -99, y: 46), time: 0.01) == nil)
        precondition(!press.moved)
        let point = press.update(pointer: CGPoint(x: -180, y: 60), time: 0.05)
        precondition(press.moved && point == CGPoint(x: -210, y: 20))
        precondition(press.velocity.x < 0 && press.velocity.y > 0)
        _ = press.update(pointer: CGPoint(x: -164, y: 60), time: 0.07)
        precondition(press.velocity.x > 0 && press.velocity.y == 0)
        _ = press.update(pointer: CGPoint(x: -164, y: 60), time: 0.3)
        precondition(press.velocity == .zero)
        let station = PetDrag(pointer: .zero, origin: .zero, time: 0, station: true, docked: true)
        precondition(station.carryRobot)
        precondition(!PetDrag(pointer: .zero, origin: .zero, time: 0, station: true, docked: false).carryRobot)
    }

    private static func testBounds() {
        let bounds = PetBounds(area: screen, size: size)
        let left = screen.minX
        let position: (CGFloat) -> CGFloat = { x in
            bounds.position(CGPoint(x: left + x, y: 70), elastic: true).x - left
        }
        let dock = CGPoint(x: -710, y: 220)
        let near = CGPoint(x: -690, y: 220)
        let away = CGPoint(x: 500, y: 0)
        precondition(bounds.dropAtStation(origin: near, velocity: .zero, dock: dock, subdued: false))
        precondition(!bounds.dropAtStation(origin: near, velocity: away, dock: dock, subdued: false))
        precondition(bounds.dropAtStation(origin: near, velocity: away, dock: dock, subdued: true))
        precondition(position(40) == 40)
        precondition(position(-20) > position(-40) && position(-40) > 0)
        precondition(position(-20) - position(-40) < position(0) - position(-20))
        precondition(bounds.position(CGPoint(x: -1600, y: 700), elastic: false) == CGPoint(x: left, y: 582))
        for area in [screen, CGRect(x: 0, y: 25, width: 1728, height: 1050)] {
            let bounds = PetBounds(area: area, size: size)
            for edge in [CGPoint(x: area.minX - 100, y: area.maxY + 20), CGPoint(x: area.maxX, y: area.minY - 20)] {
                let fling = PetGlide(bounds: bounds, origin: edge, velocity: CGPoint(x: 1700, y: -1300),
                                     time: 9, subdued: false)!
                for frame in 0...90 {
                    let sample = fling.sample(at: 9 + Double(frame) / 120)
                    precondition(area.contains(CGRect(origin: sample.point, size: size)))
                }
                precondition(fling.sample(at: 10).point == fling.destination)
            }
        }
    }

    private static func testMomentum() {
        let bounds = PetBounds(area: screen, size: size)
        let start = CGPoint(x: -700, y: 300), speed = CGPoint(x: 820, y: -300)
        precondition(PetGlide(bounds: bounds, origin: start, velocity: speed, time: 1, subdued: true) == nil)
        precondition(PetGlide(bounds: bounds, origin: start, velocity: .zero, time: 1, subdued: false) == nil)
        let fling = PetGlide(bounds: bounds, origin: start, velocity: speed, time: 1, subdued: false)!
        precondition(fling.sample(at: 1).point == start)
        let dt = 0.00001
        let next = fling.sample(at: 1 + dt).point
        precondition(abs((next.x - start.x) / dt - speed.x) < 0.1)
        precondition(abs((next.y - start.y) / dt - speed.y) < 0.1)
        precondition(fling.destination.x > start.x && fling.destination.y < start.y)
        var state = PetInteraction()
        state.glide = fling
        precondition(!state.mayReturn(.resting))
        let shown = fling.sample(at: 1.09).point
        state.glide = nil
        state.press = PetDrag(pointer: .zero, origin: shown, time: 1.09, station: false, docked: false)
        let redirected = state.press?.update(pointer: CGPoint(x: -12, y: 10), time: 1.1)
        precondition(redirected == CGPoint(x: shown.x - 12, y: shown.y + 10))
        precondition(!state.mayReturn(.resting))
        precondition(fling.sample(at: 2).done)
    }
}
