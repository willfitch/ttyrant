import AppKit

/// Says where a search result led: a line around the pane and what was found
/// at its top, for a moment. It takes no clicks.
@MainActor
final class FoundMark: NSView {
    static let duration: TimeInterval = 2.5
    private static let fade: TimeInterval = 0.4

    private let title: String
    private let detail: String

    /// Marks a pane, in place of any mark still on it.
    static func show(title: String, detail: String, on view: NSView) {
        view.subviews.filter { $0 is FoundMark }.forEach { $0.removeFromSuperview() }
        let mark = FoundMark(title: title, detail: detail)
        mark.frame = view.bounds
        mark.autoresizingMask = [.width, .height]
        view.addSubview(mark)
        // Over the terminal's own layer, the focus ring and the broadcast chip.
        mark.layer?.zPosition = 3
        Task { [weak mark] in
            try? await Task.sleep(for: .seconds(duration))
            guard let mark else { return }
            await NSAnimationContext.runAnimationGroup { context in
                context.duration = fade
                mark.animator().alphaValue = 0
            }
            mark.removeFromSuperview()
        }
    }

    private init(title: String, detail: String) {
        self.title = title
        self.detail = detail
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let accent = NSColor.part(.accent)
        let line = NSBezierPath(roundedRect: bounds.insetBy(dx: 2.5, dy: 2.5), xRadius: 6, yRadius: 6)
        line.lineWidth = 3
        accent.setStroke()
        line.stroke()

        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let text = NSMutableAttributedString(
            string: title,
            attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.part(.text)])
        if !detail.isEmpty {
            text.append(NSAttributedString(
                string: "\n" + detail, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.part(.text)]))
        }
        text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
        let size = text.size()
        let width = min(size.width.rounded(.up) + 28, bounds.width - 24)
        let height = size.height.rounded(.up) + 16
        guard width > 60, bounds.height > height + 24 else { return }
        let box = NSRect(x: ((bounds.width - width) / 2).rounded(), y: bounds.maxY - height - 12, width: width, height: height)
        let shape = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        NSColor.part(.tabBar).setFill()
        shape.fill()
        accent.setStroke()
        shape.stroke()
        text.draw(with: box.insetBy(dx: 14, dy: 8), options: [.usesLineFragmentOrigin])
    }
}
