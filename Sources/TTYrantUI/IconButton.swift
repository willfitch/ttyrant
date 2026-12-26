import AppKit
import SwiftUI

/// How a button that is only an icon looks, the same in SwiftUI and in AppKit:
/// a patch comes up behind it under the pointer, and it is dimmed when turned
/// off. Ours, as the ones of macOS either tint their icon with the accent
/// color, have a box around them at all times, or do not take the theme's colors.
enum IconButtonLook {
    static let hovered: CGFloat = 0.1
    static let pressed: CGFloat = 0.2
    static let disabled: CGFloat = 0.35
    static let corner: CGFloat = 5
}

/// A button that is only an icon, in a panel's header or a designer's toolbar.
/// What it does is in its tooltip, which is also what VoiceOver calls it.
struct IconButton: View {
    enum Place {
        case header, toolbar

        var iconSize: CGFloat { self == .header ? 16 : 18 }
        var size: CGSize { self == .header ? CGSize(width: 24, height: 24) : CGSize(width: 28, height: 26) }
        /// The toolbars are on the terminals' background, which can be light while the panels are dark.
        @MainActor var color: Color { self == .header ? .part(.text) : .primary }
    }

    var place = Place.header
    let icon: Icon
    let help: String
    /// The color of its icon, when not that of the text. It has none when turned off.
    var color: Color?
    /// How far the icon is turned.
    var angle = Angle.zero
    /// Whether what it switches is on: drawn in the accent color then.
    var isOn = false
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            IconView(icon, size: place.iconSize)
                .rotationEffect(angle)
                .foregroundStyle(isOn ? Color.part(.accent) : isEnabled ? color ?? place.color : place.color)
        }
        .buttonStyle(IconButtonStyle(place: place))
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

private struct IconButtonStyle: ButtonStyle {
    let place: IconButton.Place

    func makeBody(configuration: Configuration) -> some View { Patch(place: place, configuration: configuration) }

    /// A view, as a style itself is not told of the pointer.
    private struct Patch: View {
        let place: IconButton.Place
        let configuration: Configuration
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled

        private var patch: CGFloat {
            guard isEnabled else { return 0 }
            return configuration.isPressed ? IconButtonLook.pressed : isHovered ? IconButtonLook.hovered : 0
        }

        var body: some View {
            configuration.label
                .opacity(isEnabled ? 1 : IconButtonLook.disabled)
                .frame(width: place.size.width, height: place.size.height)
                .background(place.color.opacity(patch), in: RoundedRectangle(cornerRadius: IconButtonLook.corner))
                .contentShape(Rectangle())
                .onHover { isHovered = $0 }
        }
    }
}

/// The same in AppKit, for the toolbar over a query's results.
final class ToolbarButton: NSButton {
    private let icon: Icon
    private var text = NSColor.textColor
    private var isHovered = false { didSet { needsDisplay = true } }
    private static let side: CGFloat = 24

    init(icon: Icon, help: String) {
        self.icon = icon
        super.init(frame: .zero)
        title = ""
        isBordered = false
        imagePosition = .imageOnly
        setButtonType(.momentaryChange)
        toolTip = help
        setAccessibilityLabel(help)
        render()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func style(text: NSColor) {
        self.text = text
        render()
    }

    override var isEnabled: Bool { didSet { render() } }

    private func render() {
        image = icon.image(size: 16, color: text.withAlphaComponent(isEnabled ? 1 : IconButtonLook.disabled))
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize { NSSize(width: Self.side, height: Self.side) }
    override var fittingSize: NSSize { intrinsicContentSize }

    override func draw(_ dirtyRect: NSRect) {
        if isEnabled, isHighlighted || isHovered {
            text.withAlphaComponent(isHighlighted ? IconButtonLook.pressed : IconButtonLook.hovered).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: IconButtonLook.corner, yRadius: IconButtonLook.corner).fill()
        }
        super.draw(dirtyRect)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackHover()
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
}
