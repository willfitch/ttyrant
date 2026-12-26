import AppKit
import SwiftUI

/// macOS's color well. The Appearance page can have over fifty, and SwiftUI's
/// `ColorPicker` takes long enough to make for that to be felt.
struct ColorWell: NSViewRepresentable {
    let title: String
    /// `#rrggbb`; nil shows the system's selection color.
    let hex: String?
    let pick: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSColorWell {
        let well = NSColorWell(style: .default)
        well.supportsAlpha = false
        well.target = context.coordinator
        well.action = #selector(Coordinator.changed)
        return well
    }

    func updateNSView(_ well: NSColorWell, context: Context) {
        context.coordinator.view = self
        let color = hex.flatMap { NSColor(hex: $0) } ?? .selectedControlColor
        if well.color != color { well.color = color }
        well.isEnabled = context.environment.isEnabled
        well.toolTip = title
        well.setAccessibilityLabel(title)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSColorWell, context: Context) -> CGSize? {
        CGSize(width: 36, height: 22)
    }

    /// The color panel must not go on changing a theme that is no longer on show.
    static func dismantleNSView(_ well: NSColorWell, coordinator: Coordinator) { well.deactivate() }

    @MainActor
    final class Coordinator: NSObject {
        var view: ColorWell?

        @objc func changed(_ well: NSColorWell) {
            // The well reports its color back as it opens; that is not a choice.
            let shown = view?.hex ?? NSColor.selectedControlColor.hex
            guard let view, let hex = well.color.hex, hex != shown else { return }
            view.pick(hex)
        }
    }
}

/// A pop-up button of font families that lists them only as it opens.
struct FontFamilyPicker: NSViewRepresentable {
    /// What no family is called.
    let system: String
    let families: () -> [String]
    @Binding var family: String?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton()
        context.coordinator.button = button
        button.menu?.delegate = context.coordinator
        button.menu?.autoenablesItems = false
        button.target = context.coordinator
        button.action = #selector(Coordinator.chosen)
        button.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.setAccessibilityLabel("Font")
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.view = self
        button.isEnabled = context.environment.isEnabled
        context.coordinator.showCurrent(in: button)
    }

    @MainActor
    final class Coordinator: NSObject, NSMenuDelegate {
        var view: FontFamilyPicker?
        weak var button: NSPopUpButton?

        private func item(_ family: String?) -> NSMenuItem {
            guard let view else { return NSMenuItem() }
            let isInstalled = family.map { NSFontManager.shared.availableMembers(ofFontFamily: $0) != nil } ?? true
            let title = family.map { isInstalled ? $0 : "\($0) (not installed)" } ?? view.system
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = family
            return item
        }

        /// Until it opens, the menu has only the family in use.
        func showCurrent(in button: NSPopUpButton) {
            guard let view, let menu = button.menu else { return }
            if let shown = button.selectedItem, shown.representedObject as? String == view.family { return }
            menu.items = [item(view.family)]
            button.selectItem(at: 0)
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            guard let view else { return }
            let families = view.families()
            var items = [item(nil), .separator()]
            items += families.map { family in
                let item = NSMenuItem(title: family, action: nil, keyEquivalent: "")
                item.representedObject = family
                return item
            }
            if let family = view.family, !families.contains(family) { items.append(item(family)) }
            let current = items.first { !$0.isSeparatorItem && $0.representedObject as? String == view.family }
            menu.items = items
            button?.select(current)
        }

        @objc func chosen(_ button: NSPopUpButton) {
            guard let view, let item = button.selectedItem else { return }
            let family = item.representedObject as? String
            if family != view.family { view.family = family }
        }
    }
}
