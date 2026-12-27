import AppKit
import SwiftUI

/// The percentage controls the extra vertical shade, not the refractive
/// surface. The blue base stays legible even above a white Finder window.
struct NoticeTint {
    let floorOpacity: CGFloat
    let startOpacity: CGFloat
    let anchor: CGFloat
    let feather: CGFloat
    let exponent: CGFloat

    init(transparency: Int, top: CGFloat = 0.24, anchor: CGFloat = 0.06,
         feather: CGFloat = 0.62, exponent: CGFloat = 2) {
        let floor = CGFloat(100 - min(100, max(0, transparency))) / 100
        floorOpacity = floor
        startOpacity = max(floor, min(top, 1))
        self.anchor = min(1, max(0, anchor))
        self.feather = min(1 - self.anchor, max(0, feather))
        self.exponent = max(0.01, exponent)
    }

    // The blue substrate sits underneath the lens. Bias the lighter end
    // towards the trailing icon, leaving readable contrast across the text.
    static func substrate(contrast: Bool) -> [CGColor] {
        let navy = NSColor(srgbRed: 0.046, green: 0.095, blue: 0.232, alpha: contrast ? 0.94 : 0.80)
        let deep = NSColor(srgbRed: 0.04, green: 0.125, blue: 0.254, alpha: contrast ? 0.94 : 0.78)
        let ocean = NSColor(srgbRed: 0.03, green: 0.235, blue: 0.41, alpha: contrast ? 0.94 : 0.76)
        return [navy.cgColor, deep.cgColor, ocean.cgColor]
    }

    func opacity(at fraction: CGFloat) -> CGFloat {
        guard fraction > anchor else { return startOpacity }
        guard feather > 0, fraction < anchor + feather else { return floorOpacity }
        let x = (fraction - anchor) / feather
        let smooth = x * x * (3 - 2 * x)
        return floorOpacity + (startOpacity - floorOpacity) * pow(1 - smooth, exponent)
    }
}

@MainActor
final class NoticeGlass: NSView {
    nonisolated static let defaultTransparency = 95
    nonisolated static let previewTitle = "桌宠提醒预览"
    private let substrate = CAGradientLayer()
    private let button: NoticeButton
    private let material: NSView
    private let preferredSize: NSSize
    override var intrinsicContentSize: NSSize { preferredSize }

    init(text: String, transparency: Int = NoticeGlass.defaultTransparency,
         preview: Bool = false, action: @escaping () -> Void) {
        button = NoticeButton(text: text, preview: preview, action: action)
        preferredSize = button.bounds.size
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: button.bounds)
            glass.style = .clear
            glass.appearance = NSAppearance(named: .darkAqua)
            glass.cornerRadius = button.radius
            glass.contentView = button
            material = glass
        } else {
            let fallback = NSHostingView(rootView: RoundedRectangle(cornerRadius: button.radius, style: .continuous)
                .fill(.ultraThinMaterial).accessibilityHidden(true))
            fallback.frame = button.bounds
            material = fallback
        }
        super.init(frame: NSRect(origin: .zero, size: preferredSize))
        // The standalone panel and the in-window sample have the same backing.
        // Keep it beneath AppKit's glass, never above the native edge highlight.
        wantsLayer = true
        substrate.frame = bounds
        substrate.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        substrate.cornerRadius = button.radius
        substrate.cornerCurve = .continuous
        substrate.startPoint = CGPoint(x: 0, y: 0.6)
        substrate.endPoint = CGPoint(x: 1, y: 0.4)
        layer?.insertSublayer(substrate, at: 0)
        material.autoresizingMask = [.width, .height]
        material.setAccessibilityElement(false)
        addSubview(material)
        if #unavailable(macOS 26.0) { addSubview(button) }
        updateTransparency(transparency)
    }

    func updateTransparency(_ percent: Int, solid: Bool? = nil, highContrast: Bool? = nil,
                            reduceMotion: Bool? = nil) {
        let system = NSWorkspace.shared
        let opaque = solid ?? system.accessibilityDisplayShouldReduceTransparency
        let contrast = highContrast ?? system.accessibilityDisplayShouldIncreaseContrast
        let reduced = reduceMotion ?? system.accessibilityDisplayShouldReduceMotion
        if #available(macOS 26.0, *), let glass = material as? NSGlassEffectView {
            if #available(macOS 27.0, *) { glass.effectIsInteractive = !reduced && !opaque }
            // In solid mode remove the material from compositing entirely.
            if opaque && glass.contentView != nil {
                glass.contentView = nil
                addSubview(button)
            } else if !opaque && glass.contentView == nil {
                button.removeFromSuperview()
                glass.contentView = button
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        substrate.isHidden = opaque
        substrate.colors = NoticeTint.substrate(contrast: contrast)
        CATransaction.commit()
        material.isHidden = opaque
        button.configure(tint: NoticeTint(transparency: percent), opaque: opaque, contrast: contrast)
    }

    // Exclude transparent corners, including the material's private subviews.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, let parent = button.superview else { return nil }
        return button.hitTest(parent.convert(point, from: superview))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// Track native press, drag-out and cancel without resizing the click target.
@MainActor
private final class NoticeCell: NSButtonCell {
    override var isHighlighted: Bool {
        didSet { (controlView as? NoticeButton)?.showPress(isHighlighted) }
    }
}

@MainActor
private final class NoticeButton: NSButton {
    private let openNotice: () -> Void
    private let wash = CAGradientLayer()
    private let label: NSTextField
    private var inkStyle: (opaque: Bool, contrast: Bool)?
    let radius: CGFloat = 22
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { false }

    init(text: String, preview: Bool, action: @escaping () -> Void) {
        openNotice = action
        label = NSTextField(wrappingLabelWithString: text)
        let font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        label.font = font
        label.textColor = .white.withAlphaComponent(0.96)
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 0
        let measured = (text as NSString).size(withAttributes: [.font:font])
        let width = min(280, max(88, ceil(measured.width) + 8))
        label.preferredMaxLayoutWidth = width
        let measuredHeight = ceil(label.fittingSize.height)
        let height = max(44, measuredHeight + 20)
        let pad: CGFloat = 16, gap: CGFloat = 8, icon: CGFloat = 16
        let fullWidth = (pad + icon + gap) * 2 + width
        super.init(frame: NSRect(x:0, y:0, width:fullWidth, height:height))
        cell = NoticeCell(textCell: "")
        isBordered = false
        focusRingType = .none
        imagePosition = .noImage
        setButtonType(.momentaryChange)
        target = self
        self.action = #selector(open)
        autoresizingMask = [.width, .height]
        setAccessibilityLabel(text)
        setAccessibilityHelp(preview ? "收起预览" : "打开扫地机器人，查看详情")

        wantsLayer = true
        wash.frame = bounds
        wash.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        wash.cornerRadius = radius
        wash.cornerCurve = .continuous
        wash.startPoint = CGPoint(x: 0.5, y: 1)
        wash.endPoint = CGPoint(x: 0.5, y: 0)
        layer?.insertSublayer(wash, at: 0)

        let center = floor((height - icon) / 2)
        let symbol = NSImageView(frame: NSRect(x: pad, y: center, width: icon, height: icon))
        symbol.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
        symbol.symbolConfiguration = .init(pointSize: 16, weight: .semibold)
        symbol.contentTintColor = .white
        let arrow = NSImageView(frame: NSRect(x: fullWidth - pad - icon, y: center, width: icon, height: icon))
        arrow.image = NSImage(systemSymbolName: preview ? "xmark" : "chevron.right", accessibilityDescription: nil)
        arrow.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        arrow.contentTintColor = .white.withAlphaComponent(0.96)
        label.frame = NSRect(x:pad + icon + gap, y:floor((height - measuredHeight) / 2),
                             width:width, height:measuredHeight)
        for view in [symbol, label, arrow] as [NSView] {
            view.setAccessibilityElement(false)
            addSubview(view)
        }
    }

    func configure(tint: NoticeTint, opaque: Bool, contrast: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if opaque {
            wash.colors = nil
            wash.backgroundColor = NSColor(white: 0.055, alpha: 1).cgColor
        } else {
            wash.backgroundColor = nil
            wash.colors = (0...32).map { step in
                NSColor(white: 0, alpha: tint.opacity(at: CGFloat(step) / 32)).cgColor
            }
        }
        let stroke: CGFloat
        if contrast || opaque { stroke = 0.30 }
        else if #available(macOS 26.0, *) { stroke = 0 }
        else { stroke = 0.24 }
        wash.borderColor = NSColor.white.withAlphaComponent(stroke).cgColor
        wash.borderWidth = stroke == 0 ? 0 : 0.5

        if let inkStyle, inkStyle == (opaque, contrast) { return }
        inkStyle = (opaque, contrast)
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.32)
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        for view in subviews { view.shadow = opaque ? nil : shadow }
        label.textColor = contrast ? .white : .white.withAlphaComponent(0.96)
    }

    func showPress(_ pressed: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if wash.colors == nil {
            wash.backgroundColor = NSColor(white: pressed ? 0.08 : 0.055, alpha: 1).cgColor
        } else {
            wash.backgroundColor = pressed ? NSColor.white.withAlphaComponent(0.18).cgColor : nil
        }
        CATransaction.commit()
    }

    // The label and symbols belong to one accessible, first-click action.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let parent = superview else { return nil }
        let local = convert(point, from: parent)
        return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: bounds)
            .contains(local) ? self : nil
    }

    @objc private func open() { openNotice() }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
