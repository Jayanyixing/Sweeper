import AppKit
import SwiftUI
import Combine

private final class PortraitPower: ObservableObject {
    @Published var low = ProcessInfo.processInfo.isLowPowerModeEnabled
    init() {
        NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)
            .receive(on: RunLoop.main)
            .map { _ in ProcessInfo.processInfo.isLowPowerModeEnabled }
            .assign(to: &$low)
    }
}

struct RobotPortrait: View {
    let scanning: Bool
    let sleeping: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var power = PortraitPower()

    var body: some View {
        let still = reduceMotion || power.low || sleeping
        TimelineView(.animation(minimumInterval: scanning ? 1 / 24 : 1 / 16, paused: still)) { timeline in
            let pose = RobotPose(time: still ? 0 : timeline.date.timeIntervalSinceReferenceDate,
                                 scanning: scanning, sleeping: sleeping || power.low, still: still)
            Canvas { context, size in
                context.withCGContext { pose.draw(in: $0, size: size) }
            }
        }
        .accessibilityHidden(true)
    }
}

/// Both display surfaces draw in the same 256-point, top-left coordinate space.
struct RobotPose {
    var time: Double = 0
    var scanning = false
    var sleeping = false
    var still = false
    var attentive = false
    var lifted = false
    var heading: CGFloat = 0
    var brushAngle: Double?
    private var moving: Bool { !still && !sleeping }

    func draw(in c: CGContext, size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let scale = min(size.width, size.height) / 256
        c.saveGState()
        defer { c.restoreGState() }
        c.translateBy(x: (size.width - scale * 256) / 2, y: (size.height - scale * 256) / 2)
        c.scaleBy(x: scale, y: scale)
        c.setLineCap(.round)
        let lift = lifted && !still
        if lift {
            c.translateBy(x: 128, y: 119)
            c.rotate(by: -0.036)
            c.translateBy(x: -128, y: -128)
        }
        if moving { brushes(c) }
        c.saveGState()
        c.translateBy(x: 0, y: 256)
        c.scaleBy(x: 1, y: -1)
        c.interpolationQuality = .high
        let large = c.convertToDeviceSpace(CGSize(width: 256, height: 0)).width.magnitude > 640
        c.draw(large ? Studio.icon : Studio.shell, in: CGRect(x: 0, y: 0, width: 256, height: 256))
        c.restoreGState()
        sensors(c)
    }

    private func brushes(_ c: CGContext) {
        let phase = brushAngle ?? time * (scanning ? 3.8 : 1.3)
        let reach = scanning ? 29.0 : 25.0
        for side in [-1.0, 1.0] {
            c.saveGState()
            c.translateBy(x: 128 + side * 78, y: 187)
            c.scaleBy(x: side, y: 0.61)
            c.rotate(by: phase)
            for _ in 0..<3 {
                for n in -3...3 {
                    let i = CGFloat(n)
                    c.setStrokeColor(CGColor(gray: 0.16 + 0.025 * (i + 3), alpha: 0.88))
                    c.setLineWidth(1.6)
                    c.move(to: .zero)
                    c.addQuadCurve(to: CGPoint(x: reach - abs(i) * 0.5, y: i * 1.5 + 5),
                                   control: CGPoint(x: 19, y: i * 0.5))
                    c.strokePath()
                }
                c.rotate(by: .pi * 2 / 3)
            }
            c.restoreGState()
        }
    }

    private func sensors(_ c: CGContext) {
        let t = moving ? time : 0
        let beat = t.truncatingRemainder(dividingBy: 8.6)
        let blink = min(abs(beat - 2.8), abs(beat - 7.3), abs(beat - 7.58))
        let openness = sleeping ? 0.14 : min(1, max(0.14, blink * 8.8))
        let offset = moving && !attentive ? heading * 4 + sin(t * (scanning ? 3.6 : 1.35)) * 2.4 : 0
        let height = (lifted || attentive ? 11.8 : 9.4) * openness
        let width = sleeping ? 6.5 : 4.2
        c.setFillColor(CGColor(gray: 1, alpha: sleeping ? 0.45 : 0.97))
        for side in [-1.0, 1.0] {
            let x = side * 12.3 + offset
            let y = 151 + sqrt(110 * 110 - x * x) * Studio.sinA - 34.5 * Studio.cosA
            let box = CGRect(x: 128 + x - width / 2, y: y - height / 2, width: width, height: height)
            c.addPath(CGPath(roundedRect: box, cornerWidth: min(width, height) / 2,
                             cornerHeight: min(width, height) / 2, transform: nil))
            c.fillPath()
        }
        let intensity = moving ? (0.75 + 0.23 * sin(t * (scanning ? 4.4 : 1.8))) : 0.92
        let status: CGColor
        if sleeping { status = CGColor(red: 0.78, green: 0.58, blue: 0.31, alpha: 0.87) }
        else if scanning { status = CGColor(red: 0.16, green: 0.67, blue: 0.36, alpha: intensity) }
        else { status = CGColor(gray: 1, alpha: intensity) }
        c.setFillColor(status)
        c.fillEllipse(in: CGRect(x: 125.6, y: 126.6, width: 4.8, height: 3.0))
    }
}

/// Orthographic studio rendering. The ceramic and metal stay cached between frames.
/// Model units match the artboard, with the ground at z = 0 and the camera facing -y.
private enum Studio {
    static let sinA = 0.585
    static let cosA = sqrt(1 - sinA * sinA)
    static let shell = render(scale: 3)
    static let icon = render(scale: 6)

    private struct Hit {
        let x, y, z, r, nx, ny, nz: Double
    }

    /// Intersect a rounded cylinder with the camera ray. The radius of the fillet
    /// determines both the outline and the continuously varying reflection normal.
    private static func hit(_ x: Double, _ py: Double, radius: Double, bottom: Double,
                            top: Double, round: Double, center: Double = 0) -> Hit? {
        guard abs(x) < radius else { return nil }
        var z = top
        var y = (py - 151 + top * cosA) / sinA - center
        let wall = sqrt(radius * radius - x * x)
        if y > wall {
            z -= (y - wall) * sinA / cosA
            y = wall
        }
        for _ in 0..<52 {
            if z < bottom - 0.01 || y < -radius { return nil }
            let r = sqrt(x * x + y * y)
            let a = max(0, r - (radius - round))
            let b = max(0, max(z - top + round, bottom + round - z))
            let d = sqrt(a * a + b * b)
            if d <= round + 0.004 {
                let f = a / (max(0.00001, r) * d)
                return Hit(x: x, y: y, z: z, r: r, nx: x * f, ny: y * f,
                           nz: (z > bottom + round ? b : -b) / d)
            }
            z -= (d - round) * sinA
            y -= (d - round) * cosA
        }
        return nil
    }

    private static func soft(_ x: Double, _ width: Double) -> Double {
        let t = x / width
        return exp(-t * t)
    }

    private static func clamp(_ x: Double) -> Double { min(1, max(0, x)) }

    /// A warm softbox high on the left, a cool strip at the right edge and the
    /// reflected dark studio floor. The front window is inset into the cylinder.
    private static func finish(_ h: Hit, turret: Bool) -> (Double, Double, Double) {
        let nx = h.nx, ny = h.ny, nz = h.nz
        let view = max(0, ny * cosA + nz * sinA)
        let rx = 2 * view * nx
        let rz = 2 * view * nz - sinA
        let radius = turret ? 30.0 : 110.0
        let u = h.x / radius, v = h.y / radius
        let sky = clamp(0.54 + nz * 0.52 - nx * 0.32)
        let edge = 1 - view
        let roll = 0.5 + 0.5 * tanh((nz + 0.04) * 2.1)
        let box = soft(rx + 0.68, 0.42) * soft(rz - 0.36, 0.72)
        let strip = soft(nx - 0.92, 0.088) * soft(nz - 0.24, 0.65)
        let front = soft(nx + 0.46, 0.25) * soft(nz, 0.25)
        var l = 115 + 65 * sky + 66 * roll
        l += 30 * box + 31 * strip + 17 * front
        l -= 35 * edge * edge + 18 * soft(nz + 0.55, 0.34)
        l -= (u * 7 + v * 6) * max(0, nz)
        l += 8 * soft(u + 0.6, 0.6) * soft(v + 0.23, 0.68) * max(0, nz)
        var cool = 3.4 + 2.1 * nx - 4.2 * nz
        if turret {
            if h.z < 62.1 {
                l = 86 + 16 * front + 12 * strip
                cool = 2
            }
        } else {
            if h.z < 17.8 {
                let sheen = 0.55 + 0.45 * cos(6 * nx + 1.2)
                l = 98 + 72 * sheen + 34 * soft(nx + 0.74, 0.12) + 42 * strip + 38 * soft(nx - 0.38, 0.17)
                l -= 32 * clamp(-nz)
                l += 60 * soft(h.z - 16.8, 0.6)
                l -= 53 * soft(h.z - 17.6, 0.36)
                cool = 3
            }
            if h.z > 58 {
                let d = hypot(h.x, h.y + 31)
                l -= 42 * soft(d - 29, 2.4)
                l -= 21 * soft(hypot(h.x - 3, h.y + 25) - 25, 11)
                l -= 9 * soft(hypot(h.x - 6, h.y + 21), 40)
                let port = hypot(h.x, h.y - 42.3)
                l -= 96 * clamp(3.6 - port)
                l += 24 * soft(port - 3.8, 0.56)
            }
            if h.y > 0 && abs(h.x) < 53 && abs(h.z - 34.5) < 17 {
                let dx = max(0, abs(h.x) - 33)
                let dz = (h.z - 34.5) * cosA
                let dist = hypot(dx, dz) - 10.5
                if dist < 0 {
                    let reflection = soft(h.x + 33, 16) * soft(dz - 7, 9)
                    l = 10 + 21 * reflection + 7 * soft(h.x - 38, 8)
                    l += 8 * soft(dz - 9, 4)
                    l += 62 * soft(dist + 1.3, 0.55) * clamp(0.12 + dz * 0.05 - h.x * 0.011)
                    cool = 2.7
                } else {
                    l -= 114 * soft(dist, 0.8)
                    l += 37 * soft(dist - 1.28, 0.7) * clamp(0.35 - dz * 0.07)
                }
            }
        }
        return (l - cool, l - cool * 0.28, l + cool * 0.75)
    }

    private static func render(scale: Int) -> CGImage {
        let n = scale * 256
        var pixels = [UInt8](repeating: 0, count: n * n * 4)
        for row in 0..<n {
            let py = (Double(row) + 0.5) / Double(scale)
            guard py >= 29, py < 240 else { continue }
            for col in 0..<n {
                let x = (Double(col) + 0.5) / Double(scale) - 128
                let i = 4 * (col + row * n)
                var light: (Double, Double, Double)
                if let turret = hit(x, py, radius: 30, bottom: 59, top: 68.4, round: 3.15, center: -31) {
                    light = finish(turret, turret: true)
                } else if let shell = hit(x, py, radius: 110, bottom: 7.5, top: 59, round: 12) {
                    light = finish(shell, turret: false)
                } else if py >= 128, hypot(x / 97, (py - 148) / 59) < 1 {
                    let l = 43 + 15 * soft(x + 45, 28)
                    light = (l, l + 1, l + 3)
                } else {
                    let d = hypot(x - 2, (py - 155) / 0.61)
                    let alpha = (0.22 * soft(max(0, d - 83), 20) + 0.21 * soft(max(0, d - 92), 7))
                        * clamp((126 - abs(x)) / 17)
                    pixels[i + 3] = UInt8(alpha * 255)
                    continue
                }
                let dither = Double((row * 743 + col * 337 + row * col * 13) % 127) / 127 - 0.5
                pixels[i] = UInt8(min(255, max(0, light.0 + dither)))
                pixels[i + 1] = UInt8(min(255, max(0, light.1 + dither)))
                pixels[i + 2] = UInt8(min(255, max(0, light.2 + dither)))
                pixels[i + 3] = 255
            }
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(width: n, height: n, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: n * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
    }
}
