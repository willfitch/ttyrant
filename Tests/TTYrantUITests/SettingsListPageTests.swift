import AppKit
import SwiftUI
import Testing
@testable import TTYrantUI

@MainActor
@Suite struct SettingsListPageTests {
    private struct Row: Identifiable { let id: String }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
    }

    /// macOS makes a scroll view at the title bar reach up under it, where
    /// its rows would be drawn over the page's title.
    @Test func whatScrollsStaysUnderThePagesTitle() async throws {
        _ = NSApplication.shared
        let rows = (0..<40).map { Row(id: "\($0)") }
        let page = SettingsListPage(section: .appearance) {
            SettingsList(items: rows, chosen: .constant("39"), name: \.id) { _ in EmptyView() } note: { _, _ in }
        } footer: {
            Text("Footer")
        } details: {
            ScrollView { Color.red.frame(height: 3000) }
        }
        // As the Settings window is made.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 420), styleMask: [.titled, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.toolbar = NSToolbar(identifier: "test")
        window.toolbarStyle = .unified
        window.titlebarAppearsTransparent = true
        let host = NSHostingController(rootView: page.ignoresSafeArea(.container, edges: .top))
        window.contentViewController = host
        window.setContentSize(NSSize(width: 600, height: 420))
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))
        host.view.layoutSubtreeIfNeeded()

        let found = scrollViews(in: host.view)
        #expect(found.count == 2)
        for view in found {
            let seen = view.convert(view.visibleRect, to: host.view)
            #expect(seen.height > 200 && seen.minY >= SettingsView.titleBarHeight)
        }
    }
}
