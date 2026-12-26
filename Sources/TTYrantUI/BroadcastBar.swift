import AppKit
import TTYrantKit

/// A pane's number while its tab's broadcast bar is open: filled when the
/// bar sends to the pane, an outline when it leaves it out. A click
/// switches it. The bar shows one for each pane, and each pane shows its
/// own in its corner.
@MainActor
final class BroadcastChip: NSView {
    static let size = NSSize(width: 22, height: 18)
    private let label = NSTextField(labelWithString: "")
    var onClick: (() -> Void)?

    var number = 0 {
        didSet {
            label.stringValue = "\(number)"
            describe()
        }
    }
    /// The pane's.
    var title = "" { didSet { describe() } }
    var isTarget = true {
        didSet { if isTarget != oldValue { paintChrome() } }
    }

    override init(frame: NSRect) {
        super.init(frame: NSRect(origin: frame.origin, size: Self.size))
        wantsLayer = true
        layer?.cornerRadius = 5
        layer?.borderWidth = 1.5
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        label.alignment = .center
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        paintChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private func describe() { setAccessibilityLabel(title.isEmpty ? "Pane \(number)" : "Pane \(number), \(title)") }

    override var intrinsicContentSize: NSSize { Self.size }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // The click is the chip's, not the terminal's under it.
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }

    override func layout() {
        super.layout()
        let height = label.intrinsicContentSize.height
        label.frame = NSRect(x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paintChrome()
    }

    func paintChrome() {
        let accent = NSColor.part(.warning, on: .center)
        layer?.borderColor = (isTarget ? accent : NSColor.part(.faintText, on: .center)).cgColor
        layer?.backgroundColor = isTarget ? accent.cgColor : NSColor.part(.tabBar, on: .center).withAlphaComponent(0.85).cgColor
        label.textColor = isTarget ? .over(.warning, on: .center) : .part(.secondaryText, on: .center)
        setAccessibilityValue(isTarget)
    }
}

/// The strip under a tab's panes that sends to several of them at once:
/// a chip for each terminal pane, a command field, and a switch between
/// sending lines and sending keys as they are pressed. Typing in a pane
/// still goes to that pane alone.
@MainActor
final class BroadcastBar: NSView, NSTextFieldDelegate {
    static let height: CGFloat = 38

    struct Pane: Equatable {
        let id: PaneID
        let number: Int
        let title: String
        let isTarget: Bool
    }

    /// Return in the field: the line to send.
    var onSend: ((String) -> Void)?
    /// A control key that goes through in line mode, as its byte.
    var onControl: ((UInt8) -> Void)?
    /// A key in live mode.
    var onKey: ((NSEvent) -> Void)?
    var onToggle: ((PaneID) -> Void)?
    var onLiveChange: ((Bool) -> Void)?
    var onClose: (() -> Void)?
    /// Up and Down in the field: the line before, or after, the one shown.
    var onOlder: ((_ draft: String) -> String?)?
    var onNewer: (() -> String?)?

    private let icon = NSImageView()
    private let chipStack = NSStackView()
    private let field = NSTextField()
    private let liveSwitch = NSButton(checkboxWithTitle: "Live", target: nil, action: nil)
    private let closeButton: NSButton
    private var chips: [PaneID: BroadcastChip] = [:]
    private var panes: [Pane] = []
    private var isLive = false
    private var monitor: Any?

    override init(frame: NSRect) {
        let image = Icon.dismiss.image(size: 14, description: "Close Broadcast Bar")
        closeButton = NSButton(image: image, target: nil, action: nil)
        super.init(frame: frame)
        wantsLayer = true

        icon.image = Icon.broadcast.image(description: "Broadcast")
        icon.contentTintColor = .part(.warning)
        icon.toolTip = "Broadcast to the panes picked here"
        addSubview(icon)

        chipStack.orientation = .horizontal
        chipStack.spacing = 4
        addSubview(chipStack)

        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.bezelStyle = .roundedBezel
        field.focusRingType = .none
        field.delegate = self
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        addSubview(field)

        liveSwitch.target = self
        liveSwitch.action = #selector(liveChanged)
        liveSwitch.toolTip = "Send each key as it is pressed, for completion, arrows and full-screen programs"
        addSubview(liveSwitch)

        closeButton.isBordered = false
        closeButton.imageScaling = .scaleProportionallyDown
        closeButton.target = self
        closeButton.action = #selector(close)
        closeButton.toolTip = "Close (Esc)"
        addSubview(closeButton)
        paintChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows a tab's broadcast: its panes, their numbers, which are sent to.
    func show(_ panes: [Pane], live: Bool) {
        // The theme may have changed while the bar was closed.
        paintChrome()
        if live != isLive {
            isLive = live
            liveSwitch.state = live ? .on : .off
            field.stringValue = ""
        }
        let targets = panes.filter(\.isTarget).count
        let count = targets == 1 ? "1 pane" : "\(targets) panes"
        field.placeholderString = live
            ? "Keys go to \(count) as you press them"
            : "A command for \(count): Return sends it"
        guard panes != self.panes else { return }
        self.panes = panes
        let wanted = Set(panes.map(\.id))
        for (id, chip) in chips where !wanted.contains(id) {
            chip.removeFromSuperview()
            chips[id] = nil
        }
        for (index, pane) in panes.enumerated() {
            let chip = chips[pane.id] ?? BroadcastChip()
            chips[pane.id] = chip
            chip.number = pane.number
            chip.isTarget = pane.isTarget
            chip.toolTip = pane.title
            chip.title = pane.title
            chip.onClick = { [weak self] in self?.onToggle?(pane.id) }
            if chipStack.arrangedSubviews.firstIndex(of: chip) != index {
                chip.removeFromSuperview()
                chipStack.insertArrangedSubview(chip, at: min(index, chipStack.arrangedSubviews.count))
            }
        }
        needsLayout = true
    }

    /// Whether the field has the keyboard.
    var hasKeyboard: Bool {
        guard let editor = field.currentEditor() else { return false }
        return window?.firstResponder === editor
    }

    func takeKeyboard() {
        window?.makeFirstResponder(field)
    }

    override func layout() {
        super.layout()
        let middle = bounds.height / 2
        var x: CGFloat = 12
        icon.frame = NSRect(x: x, y: middle - 8, width: 16, height: 16)
        x = icon.frame.maxX + 10
        let chipsWidth = chipStack.fittingSize.width
        chipStack.frame = NSRect(x: x, y: middle - BroadcastChip.size.height / 2, width: chipsWidth, height: BroadcastChip.size.height)
        x = chipStack.frame.maxX + 10
        closeButton.frame = NSRect(x: bounds.width - 26, y: middle - 7, width: 14, height: 14)
        let liveSize = liveSwitch.fittingSize
        liveSwitch.frame = NSRect(
            x: closeButton.frame.minX - 12 - liveSize.width, y: middle - liveSize.height / 2,
            width: liveSize.width, height: liveSize.height)
        let fieldHeight = field.fittingSize.height
        field.frame = NSRect(
            x: x, y: middle - fieldHeight / 2, width: max(liveSwitch.frame.minX - 12 - x, 40), height: fieldHeight)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paintChrome()
    }

    func paintChrome() {
        layer?.backgroundColor = NSColor.part(.tabBar).cgColor
        icon.contentTintColor = .part(.warning)
        liveSwitch.contentTintColor = .part(.warning)
        closeButton.contentTintColor = NSColor.part(.secondaryText)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        // A line along the top, between the bar and the panes.
        NSColor.part(.separator).setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }

    // MARK: Keys

    /// The keys the field must not take while it has the keyboard: all of
    /// them in live mode, and Return, the arrows, Esc and a few control
    /// keys in line mode. Command keys stay with the menu.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === window, hasKeyboard else { return event }
            return handle(event) ? nil : event
        }
    }

    private static let returnKeys: Set<UInt16> = [36, 76]
    private static let upKey: UInt16 = 126
    private static let downKey: UInt16 = 125
    private static let escapeKey: UInt16 = 53
    /// Control keys that go through in line mode: interrupt, end of input,
    /// suspend and clear screen.
    private static let passedControls: [String: UInt8] = ["c": 0x03, "d": 0x04, "z": 0x1a, "l": 0x0c]

    private func handle(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) { return false }
        if isLive {
            onKey?(event)
            return true
        }
        if Self.returnKeys.contains(event.keyCode) {
            let line = field.stringValue
            field.stringValue = ""
            onSend?(line)
            return true
        }
        if flags.subtracting([.function, .numericPad, .capsLock]).isEmpty {
            switch event.keyCode {
            case Self.upKey:
                if let line = onOlder?(field.stringValue) { show(line) }
                return true
            case Self.downKey:
                if let line = onNewer?() { show(line) }
                return true
            case Self.escapeKey:
                close()
                return true
            default: return false
            }
        }
        if flags.subtracting(.capsLock) == .control, let key = event.charactersIgnoringModifiers?.lowercased(),
            let byte = Self.passedControls[key]
        {
            if byte == 0x03 { field.stringValue = "" }
            onControl?(byte)
            return true
        }
        return false
    }

    /// A line from the history, with the caret at its end.
    private func show(_ line: String) {
        field.stringValue = line
        field.currentEditor()?.selectedRange = NSRange(location: (line as NSString).length, length: 0)
    }

    @objc private func liveChanged() {
        onLiveChange?(liveSwitch.state == .on)
        takeKeyboard()
    }

    @objc private func close() { onClose?() }
}
