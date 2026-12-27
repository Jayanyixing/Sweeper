import AppKit

enum FolderDrop {
    /// Read only resource metadata. The workspace owns scanning and access policy.
    static func accepted(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.compactMap { source in
            guard source.isFileURL, (source.host ?? "").isEmpty || source.host?.lowercased() == "localhost",
                  let values = try? source.resourceValues(forKeys: [
                    .isDirectoryKey, .isReadableKey, .isPackageKey, .isAliasFileKey,
                    .isSymbolicLinkKey, .volumeIsLocalKey
                  ]),
                  values.isDirectory == true, values.isReadable == true,
                  values.isSymbolicLink != true, values.isPackage != true,
                  values.isAliasFile != true, values.volumeIsLocal == true else { return nil }
            let url = source.standardizedFileURL
            guard seen.insert(url.path).inserted else { return nil }
            return url
        }
    }
}

@MainActor
class FolderDropView: NSView {
    var receive: (([URL]) -> Void)?
    var targeting: ((Bool) -> Void)?
    private var dragOperation: NSDragOperation = []
    private(set) var highlighted = false {
        didSet {
            if oldValue != highlighted { targeting?(highlighted); needsDisplay = true }
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) { nil }

    private func folders(_ sender: NSDraggingInfo) -> [URL] {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                         options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return FolderDrop.accepted(urls)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let accepted = folders(sender)
        let choices = sender.draggingSourceOperationMask
        dragOperation = choices.contains(.copy) ? .copy : choices.contains(.generic) ? .generic : []
        guard !accepted.isEmpty, !dragOperation.isEmpty, receive != nil else { clearDrop(); return [] }
        sender.numberOfValidItemsForDrop = accepted.count
        highlighted = true
        return dragOperation
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingSourceOperationMask.intersection(dragOperation)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { clearDrop() }
    override func draggingEnded(_ sender: NSDraggingInfo) { clearDrop() }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        highlighted && !draggingUpdated(sender).isEmpty
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { clearDrop() }
        guard highlighted, !draggingUpdated(sender).isEmpty, let receive else { return false }
        let accepted = folders(sender)
        guard !accepted.isEmpty else { return false }
        receive(accepted)
        return true
    }

    func clearDrop() {
        dragOperation = []
        highlighted = false
    }

    func drawDropFeedback(centerY: CGFloat) {
        guard highlighted else { return }
        let badge = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 19, yRadius: 19)
        NSColor.controlAccentColor.withAlphaComponent(0.15).setFill()
        badge.fill()
        NSColor.controlAccentColor.setStroke()
        badge.lineWidth = 2
        badge.stroke()
        drawBadge("松开扫描", centerY: centerY)
    }

    func drawBadge(_ title: String, centerY: CGFloat) {
        let text = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white
        ])
        let size = text.size()
        let label = NSRect(x: bounds.midX - size.width / 2, y: centerY - size.height / 2,
                           width: size.width, height: size.height)
        NSColor.black.withAlphaComponent(0.8).setFill()
        NSBezierPath(roundedRect: label.insetBy(dx: -9, dy: -5), xRadius: 13, yRadius: 13).fill()
        text.draw(in: label)
    }
}
