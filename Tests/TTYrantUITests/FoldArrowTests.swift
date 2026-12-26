import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

/// Runs `body` with the elements of SwiftUI's views there to be looked at.
/// It makes them only once something such as VoiceOver asks the app for them.
@MainActor func withAccessibility(_ body: () async throws -> Void) async rethrows {
    func ask(_ on: Bool) {
        _ = NSApplication.shared.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: on as NSNumber, with: "AXEnhancedUserInterface")
    }
    ask(true)
    defer { ask(false) }
    try await body()
}

/// The values of the elements in `view` whose label has `label` in it.
@MainActor func accessibilityValues(_ label: String, in view: NSView) -> [String] {
    // SwiftUI's elements answer these without saying that they are `NSAccessibilityProtocol`.
    func get(_ name: String, of element: NSObject) -> Any? {
        element.responds(to: NSSelectorFromString(name)) ? element.value(forKey: name) : nil
    }
    func look(_ element: NSObject) -> [String] {
        let isIt = (get("accessibilityLabel", of: element) as? String)?.contains(label) == true
        let children = get("accessibilityChildren", of: element) as? [NSObject] ?? []
        return (isIt ? [get("accessibilityValue", of: element) as? String ?? ""] : []) + children.flatMap(look)
    }
    return look(view)
}

/// What VoiceOver is told of what folds.
@MainActor @Suite(.serialized) struct FoldArrowTests {
    private func show(_ view: NSView) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        view.layoutSubtreeIfNeeded()
        return window
    }

    private func wait(_ label: String, in view: NSView, toBe value: String) async {
        await waitUntil { accessibilityValues(label, in: view) == [value] }
        #expect(accessibilityValues(label, in: view) == [value])
    }

    @Test func aWorkspaceTellsWhetherItsTabsShow() async {
        let model = WorkspacesPanelModel()
        let full = WorkspaceID(), empty = WorkspaceID()
        model.items = [
            .init(id: full, title: "Website", tabs: [.init(id: TabID(), title: "zsh", kind: .terminal, isSelected: true)]),
            .init(id: empty, title: "Bare"),
        ]
        let view = WorkspacesPanelView.hosted(model)
        let window = show(view)
        defer { window.close() }
        await withAccessibility {
            await wait("Website", in: view, toBe: "Expanded")
            await wait("Bare", in: view, toBe: "")
            model.items[0].isCollapsed = true
            await wait("Website", in: view, toBe: "Collapsed")
        }
    }

    @Test func aKindOfMacroTellsWhetherItIsOpen() async {
        let store = MacroStore(fileURL: nil)
        store.save(Macro(id: "a", name: "List", command: MacroCommand(text: "ls")))
        let model = MacrosPanelModel(store: store)
        let view = MacrosPanelView.hosted(model)
        let window = show(view)
        defer { window.close() }
        await withAccessibility {
            await wait("CLI Commands", in: view, toBe: "Expanded")
            model.fold(.command)
            await wait("CLI Commands", in: view, toBe: "Collapsed")
        }
    }

    @Test func aStateIsToldOfAButtonWithAnArrow() async {
        for (isOpen, value) in [(true, "Expanded"), (false, "Collapsed")] {
            let view = NSHostingView(rootView: Button {} label: {
                HStack {
                    FoldArrow(isOpen: isOpen)
                    Text("3 mentioned")
                }
            }.buttonStyle(.plain).foldState(isOpen: isOpen))
            let window = show(view)
            defer { window.close() }
            await withAccessibility { await wait("3 mentioned", in: view, toBe: value) }
        }
    }
}
