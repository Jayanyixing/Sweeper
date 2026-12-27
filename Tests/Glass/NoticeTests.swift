import AppKit
import QuartzCore

/// Exercise the real view hierarchy without opening a panel or posting an alert.
@main @MainActor enum NoticeTests {
    // Test the effective contrast of the lightest setting on a pure white
    // document. Looking for black outline pixels previously passed even
    // though white glyphs and icons had no readable backing.
    static func checkContrast(_ stops: [CGColor], ink: NSColor, minimum: CGFloat) {
        func luminance(_ rgb: [CGFloat]) -> CGFloat {
            let channels = rgb.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return channels[0] * 0.2126 + channels[1] * 0.7152 + channels[2] * 0.0722
        }
        let text = ink.usingColorSpace(.sRGB)!
        let white = [text.redComponent, text.greenComponent, text.blueComponent]
        for stop in stops {
            let c = NSColor(cgColor: stop)!.usingColorSpace(.sRGB)!
            let base = [c.redComponent, c.greenComponent, c.blueComponent]
            precondition(c.alphaComponent < 1 && c.blueComponent > c.redComponent)
            for background: CGFloat in [0, 0.5, 1] {
                let paper = base.map { $0 * c.alphaComponent + background * (1 - c.alphaComponent) }
                let glyph = zip(white, paper).map { $0 * text.alphaComponent + $1 * (1 - text.alphaComponent) }
                let ratio = (luminance(glyph) + 0.05) / (luminance(paper) + 0.05)
                precondition(ratio >= minimum, "字色和衬底对比不足 \(ratio)")
            }
        }
    }

    static func main() {
        let short = "发现 52.73 MB 待核对，点我查看"
        let long = "Photoshop 暂存已占用 42.62 GB，保存文件并退出 Photoshop 后再检查缓存。"
        let preview = NoticeGlass.previewTitle
        precondition(NoticeGlass.defaultTransparency == 95)
        let tint = NoticeTint(transparency: 95, top: 0.4, anchor: 0.2, feather: 0.6, exponent: 1)
        precondition(tint.opacity(at: 0.1) == 0.4 && tint.opacity(at: 0.9) == 0.05)
        precondition(abs(tint.opacity(at: 0.5) - 0.225) < 0.0001)
        for text in [short, long, preview, String(repeating: "字", count: 180)] {
            var clicks = 0
            let notice = NoticeGlass(text: text, preview: text == preview) { clicks += 1 }
            notice.updateTransparency(95, solid: false, highContrast: false, reduceMotion: false)
            guard let tintBase = notice.layer?.sublayers?.compactMap({ $0 as? CAGradientLayer }).first,
                  let glass = notice.subviews.first as? NSGlassEffectView,
                  let button = glass.contentView as? NSButton,
                  let wash = button.layer?.sublayers?.compactMap({ $0 as? CAGradientLayer }).first,
                  let label = button.subviews.compactMap({ $0 as? NSTextField }).first else {
                fatalError("系统玻璃内必须含可点击的提醒、独立底染和文字")
            }
            func checkTint(_ opacity: CGFloat) {
                guard let colors = wash.colors as? [CGColor], let last = colors.last else { fatalError("没有底染") }
                precondition(abs(last.alpha - opacity) < 0.0001)
                precondition(zip(colors, colors.dropFirst()).allSatisfy { $0.alpha >= $1.alpha })
                precondition(!tintBase.isHidden && tintBase.frame == notice.bounds)
                precondition(glass.style == .clear && glass.tintColor == nil && !glass.isHidden)
                precondition(glass.alphaValue == 1 && notice.alphaValue == 1)
                precondition(button.alphaValue == 1 && button.subviews.allSatisfy { $0.alphaValue == 1 })
            }
            checkTint(0.05)
            precondition(wash.borderWidth == 0 && label.shadow != nil)
            precondition(label.attributedStringValue.attribute(.strokeWidth, at: 0, effectiveRange: nil) == nil)
            precondition(tintBase.cornerRadius == glass.cornerRadius)
            checkContrast(tintBase.colors as! [CGColor], ink: label.textColor!, minimum: 4.5)
            precondition(glass.cornerRadius == 22 && wash.cornerRadius == glass.cornerRadius)
            precondition(notice.intrinsicContentSize == button.bounds.size && button.bounds.size == glass.bounds.size)
            precondition(!button.isBordered && button.acceptsFirstMouse(for: nil))
            precondition(button.accessibilityLabel() == text && label.stringValue == text)
            precondition(button.accessibilityHelp() == (text == preview ? "收起预览" : "打开扫地机器人，查看详情"))
            if #available(macOS 27.0, *) { precondition(glass.effectIsInteractive) }
            for (value, expected) in [(101, 0.0), (100, 0.0), (47, 0.53), (0, 1.0), (-1, 1.0)] {
                notice.updateTransparency(value, solid: false, highContrast: false)
                checkTint(expected)
            }
            notice.updateTransparency(95, solid: false, highContrast: true, reduceMotion: true)
            checkTint(0.05)
            checkContrast(tintBase.colors as! [CGColor], ink: label.textColor!, minimum: 7)
            precondition(wash.borderWidth == 0.5)
            if #available(macOS 27.0, *) { precondition(!glass.effectIsInteractive) }
            notice.updateTransparency(95, solid: true, highContrast: false)
            precondition(tintBase.isHidden && glass.isHidden && glass.contentView == nil && button.superview === notice)
            precondition(wash.colors == nil && wash.backgroundColor?.alpha == 1 && label.shadow == nil)
            precondition(notice.hitTest(NSPoint(x: notice.bounds.midX, y: notice.bounds.midY)) === button)
            notice.updateTransparency(95, solid: false, highContrast: false, reduceMotion: false)
            checkTint(0.05)
            precondition(glass.contentView === button && wash.borderWidth == 0 && label.shadow != nil)
            let icons = button.subviews.compactMap { $0 as? NSImageView }.sorted { $0.frame.minX < $1.frame.minX }
            precondition(icons.count == 2 && icons[0].frame.maxX < label.frame.minX)
            precondition(icons[1].frame.minX > label.frame.maxX && icons[1].frame.maxX + 16 <= glass.bounds.maxX)
            precondition(button.bounds.contains(label.frame))
            precondition(label.frame.height >= label.fittingSize.height - 1)
            precondition(text == short || text == preview ? notice.frame.height == 44 : notice.frame.height > 44)
            precondition(button.hitTest(.zero) == nil)
            precondition(notice.hitTest(.zero) == nil)
            for view in button.subviews {
                let center = NSPoint(x: view.frame.midX, y: view.frame.midY)
                precondition(button.hitTest(center) === button)
                precondition(notice.hitTest(center) === button)
            }
            button.highlight(true)
            precondition(wash.backgroundColor != nil)
            button.highlight(false)
            precondition(wash.backgroundColor == nil)
            button.performClick(nil)
            precondition(clicks == 1)
        }
        let embedded = NoticeGlass(text: preview, transparency: 100) {}
        let floating = NoticeGlass(text: preview, transparency: 100, preview: true) {}
        precondition(embedded.bounds.size == floating.bounds.size)
        print("PASS 原生清透玻璃、蓝色衬底、预览同尺寸、无文字描边、深浅底色对比度、按压、长文和辅助功能")
    }
}
