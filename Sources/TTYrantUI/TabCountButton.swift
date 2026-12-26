import AppKit

/// The tab bar's count of tabs, shown when they do not all fit: a pill
/// that opens the search panel on the tabs.
@MainActor
final class TabCountButton: NSView {
    var count = 0 {
        didSet {
            guard count != oldValue else { return }
            setAccessibilityLabel("All \(count) Tabs")
            toolTip = "All Tabs"
            needsDisplay = true
        }
    }
    var onClick: () -> Void = {}
    private var isHovered = false { didSet { needsDisplay = true } }
    private var isPressed = false { didSet { needsDisplay = true } }

    static let pillHeight: CGFloat = 24

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var label: NSAttributedString {
        let color = NSColor.part(.text)
        let text = NSMutableAttributedString(
            string: "\(count)",
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: color,
            ])
        let attachment = NSTextAttachment()
        attachment.image = Icon.chevronDown.image(size: 12, color: color)
        attachment.bounds = NSRect(x: 0, y: -2, width: 12, height: 12)
        text.append(NSAttributedString(string: " "))
        text.append(NSAttributedString(attachment: attachment))
        return text
    }

    /// How wide the pill is for the count it shows.
    var pillWidth: CGFloat { (label.size().width + 18).rounded(.up) }

    override func draw(_ dirtyRect: NSRect) {
        let width = min(pillWidth, bounds.width)
        let pill = NSRect(
            x: (bounds.width - width) / 2, y: (bounds.height - Self.pillHeight) / 2, width: width,
            height: Self.pillHeight)
        NSColor.part(.text).withAlphaComponent(isPressed ? 0.22 : isHovered ? 0.17 : 0.11).setFill()
        NSBezierPath(roundedRect: pill, xRadius: Self.pillHeight / 2, yRadius: Self.pillHeight / 2).fill()
        let label = label
        let size = label.size()
        label.draw(at: NSPoint(x: pill.midX - size.width / 2, y: pill.midY - size.height / 2))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackHover(.activeAlways)
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseDown(with event: NSEvent) { isPressed = true }
    override func mouseUp(with event: NSEvent) {
        isPressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }
    override func accessibilityPerformPress() -> Bool {
        onClick()
        return true
    }
}
