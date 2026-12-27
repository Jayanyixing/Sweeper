import AppKit

@main
struct Icon {
    static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        for edge in [16,32,128,256,512] {
            for multiple in 1...2 {
                let n = edge * multiple
                let c = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                let scale = CGFloat(n) / 1024
                c.translateBy(x: 0, y: CGFloat(n))
                c.scaleBy(x: scale, y: -scale)
                let shape = CGPath(roundedRect: CGRect(x: 93, y: 93, width: 838, height: 838),
                                   cornerWidth: 198, cornerHeight: 198, transform: nil)
                c.saveGState()
                c.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: CGColor(gray: 0.12, alpha: 0.27))
                c.addPath(shape)
                c.setFillColor(CGColor(gray: 1, alpha: 1))
                c.fillPath()
                c.restoreGState()
                c.saveGState()
                c.addPath(shape); c.clip()
                let gradient = CGGradient(colorsSpace: space,
                    colors: [CGColor(red: 0.93, green: 0.97, blue: 1, alpha: 1),
                             CGColor(red: 0.72, green: 0.84, blue: 0.96, alpha: 1),
                             CGColor(red: 0.39, green: 0.61, blue: 0.83, alpha: 1)] as CFArray, locations: nil)!
                c.drawLinearGradient(gradient, start: CGPoint(x: 415, y: 80), end: CGPoint(x: 620, y: 950), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                c.addPath(shape); c.setStrokeColor(CGColor(gray: 1, alpha: 0.7)); c.setLineWidth(10); c.strokePath()
                c.restoreGState()
                c.translateBy(x: 88, y: 90)
                RobotPose(time: 0, still: true).draw(in: c, size: CGSize(width: 848, height: 848))
                let data = NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
                try data.write(to: folder.appendingPathComponent("icon_\(edge)x\(edge)\(multiple == 2 ? "@2x" : "").png"))
            }
        }
    }
}
