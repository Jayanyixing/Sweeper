import AppKit

/// The cradle and robot share an orthographic camera and studio lighting.
struct ChargingStation {
    enum State { case ready, charging, returning, scanning }
    var state: State = .ready
    var dark = false

    func draw(in c: CGContext, size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        c.saveGState()
        defer { c.restoreGState() }
        c.scaleBy(x: size.width / 256, y: size.height / 180)
        c.saveGState()
        c.translateBy(x: 0, y: 180)
        c.scaleBy(x: 1, y: -1)
        c.interpolationQuality = .high
        c.draw(Self.image, in: CGRect(x: 0, y: 0, width: 256, height: 180))
        c.restoreGState()

        let light: CGColor
        switch state {
        case .ready: light = CGColor(gray: dark ? 0.34 : 0.46, alpha: 1)
        case .charging: light = CGColor(red: 0.08, green: dark ? 0.61 : 0.57, blue: 0.33, alpha: 1)
        case .returning: light = CGColor(red: 0.83, green: 0.48, blue: 0.11, alpha: 1)
        case .scanning: light = CGColor(red: 0.09, green: 0.46, blue: 0.86, alpha: 1)
        }
        c.setFillColor(light)
        c.setStrokeColor(light)
        c.setLineJoin(.round)
        c.setLineWidth(2.8)
        c.move(to: CGPoint(x: 131.5, y: 40))
        for (x, y) in [(119, 55), (127, 55), (124, 65), (137, 50), (129, 50)] {
            c.addLine(to: CGPoint(x: x, y: y))
        }
        c.closePath()
        c.drawPath(using: .fillStroke)
        c.setLineCap(.round)
        c.setLineWidth(4)
        c.setStrokeColor(state == .ready ? CGColor(gray: dark ? 0.88 : 0.73, alpha: 1) : light)
        c.move(to: CGPoint(x: 118, y: 103))
        c.addLine(to: CGPoint(x: 138, y: 103))
        c.strokePath()
    }

    private static let image: CGImage = {
        let w = 768, h = 540
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        for row in 0..<h {
            let y = (Double(row) + 0.5) / 3
            for col in 0..<w {
                let x = (Double(col) + 0.5) / 3 - 128
                let i = 4 * (row * w + col)
                let body = shade(x, y, tray: false)
                let tray = shade(x, y, tray: true)
                if let l = tray ?? body {
                    let grain = Double((row * 743 + col * 337 + row * col * 13) % 127) / 127 - 0.5
                    let cool = l > 234 ? -0.7 : 2.5
                    pixels[i] = byte(l + grain - cool)
                    pixels[i + 1] = byte(l + grain)
                    pixels[i + 2] = byte(l + grain + cool)
                    pixels[i + 3] = 255
                } else {
                    let r = hypot(max(0, abs(x) - 82), max(0, abs(y - 143) - 9))
                    pixels[i + 3] = byte(90 * soft(max(0, r - 14), 11) * min(1, (180 - y) / 7))
                }
            }
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
    }()

    private static func byte(_ value: Double) -> UInt8 { UInt8(max(0, min(255, value))) }

    private static func soft(_ value: Double, _ scale: Double) -> Double {
        let t = value / scale
        return exp(-t * t)
    }

    /// Rounded porcelain housing and a shallow brushed-metal contact tray.
    private static func shade(_ x: Double, _ py: Double, tray: Bool) -> Double? {
        let a = 0.585, b = sqrt(1 - a * a)
        let width = tray ? 113.0 : 104.0
        let depth = tray ? 29.0 : 30.0
        let height = tray ? 14.0 : 141.0
        let radius = tray ? 6.7 : 21.0
        let floorY = tray ? 147.0 : 134.0
        guard abs(x) < width, py >= floorY - depth * a - height * b, py < floorY + depth * a else { return nil }
        var z = height
        var y = (py - floorY + height * b) / a
        if y > depth { z -= (y - depth) * a / b; y = depth }
        let dx = max(0, abs(x) - width + radius)
        for _ in 0..<40 {
            if z < 0 || y < -depth { break }
            let dy = max(0, abs(y) - depth + radius)
            let dz = max(0, abs(z - height / 2) - height / 2 + radius)
            let d = sqrt(dx * dx + dy * dy + dz * dz)
            if d > radius + 0.004 {
                z -= (d - radius) * a
                y -= (d - radius) * b
                continue
            }
            let nx = (x < 0 ? -dx : dx) / d
            let nz = (z < height / 2 ? -dz : dz) / d
            let u = x / width
            if tray {
                var l = 157 + 65 * nz + 26 * cos(u * 6 + 2) - 19 * nx
                l -= 47 * soft(y + 7, 10) * max(0, nz)
                l += 27 * soft(nz - 0.44, 0.21)
                if nz > 0.95 {
                    let pin = hypot(max(0, abs(abs(x) - 54) - 9), (y - 6) * 0.61)
                    l -= 85 * soft(pin, 4)
                    l += 64 * soft(pin, 1.9)
                }
                return l
            }
            var l = 220 - 15 * nx + 24 * nz - 11 * u + 8 * soft(x + 42, 50)
            l += 29 * soft(nz - 0.72, 0.32) + 12 * soft(nx + 0.74, 0.24)
            l -= 25 * soft(nx - 0.62, 0.35) + 48 * soft(z - 20, 14)
            let window = hypot(max(0, abs(x) - 65), max(0, abs(py - 102) - 5)) - 19
            if window < 0 {
                let reflection = 19 * soft(x + 53, 36) * soft(py - 87, 15)
                l = 13 + reflection + 11 * soft(x - 72, 15)
                l += 51 * soft(window + 1.5, 0.66) * soft(py - 82, 14)
                for offset in [41.0, 61.0] {
                    let lens = hypot(abs(x) - offset, py - 103)
                    l += 11 * soft(lens, 5) + 13 * soft(lens - 4, 0.48)
                }
            } else {
                l -= 109 * soft(window, 1)
                l += 30 * soft(window - 1.5, 0.8)
            }
            return l
        }
        return nil
    }
}
