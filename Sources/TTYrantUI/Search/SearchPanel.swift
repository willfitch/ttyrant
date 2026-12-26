import AppKit
import SwiftUI
import TTYrantKit

/// The app's search: one field floating over the window, with what it finds
/// under it. It knows nothing of what it searches; see `SearchSource`.
@MainActor
final class SearchPanel: NSObject, NSWindowDelegate {
    static let width: CGFloat = 640
    static let fieldHeight: CGFloat = 52
    static let rowHeight: CGFloat = 46
    static let visibleRows = 9
    static let listPadding: CGFloat = 6

    private var panel: NSPanel?
    private var model: SearchModel?
    private weak var parent: NSWindow?
    /// Its top edge, which stays put as the list grows and shrinks.
    private var top: CGFloat = 0

    var isOpen: Bool { panel != nil }
    /// Called once a result has been opened.
    var onOpened: (SearchResult) -> Void = { _ in }

    /// Opens over `parent`, or in the middle of the screen without one.
    func show(_ model: SearchModel, over parent: NSWindow?) {
        close()
        let area = parent?.frame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 900, height: 600)
        let width = min(Self.width, max(area.width - 40, 280))
        let panel = KeyPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: Self.fieldHeight), styleMask: [.borderless],
            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.title = model.prompt
        panel.appearance = NSAppearance(named: ChromeColors.shared.isLight ? .aqua : .darkAqua)
        let content = NSHostingView(rootView: SearchView(model: model))
        content.sizingOptions = []
        panel.contentView = content
        panel.delegate = self
        self.panel = panel
        self.model = model
        self.parent = parent
        // Placed so that the panel is in the middle when its list is full.
        top = (area.midY + Self.height(rows: Self.visibleRows) / 2).rounded()
        if let parent { top = min(top, parent.frame.maxY - TabBarView.height - 8) }
        panel.setFrameOrigin(NSPoint(x: (area.midX - width / 2).rounded(), y: 0))
        model.onChange = { [weak self] in self?.fit() }
        model.onCancel = { [weak self] in self?.close() }
        model.onOpen = { [weak self] result in
            self?.close()
            result.open()
            self?.onOpened(result)
        }
        fit()
        parent?.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        guard let panel else { return }
        let hadKeyboard = panel.isKeyWindow
        self.panel = nil
        model?.cancel()
        model = nil
        panel.delegate = nil
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        if hadKeyboard { parent?.makeKey() }
    }

    // A click anywhere else puts it away.
    func windowDidResignKey(_ notification: Notification) { close() }

    /// How tall the panel is with this many rows; none leave a line to say so.
    static func height(rows: Int) -> CGFloat {
        fieldHeight + 1 + CGFloat(min(max(rows, 1), visibleRows)) * rowHeight + 2 * listPadding
    }

    private func fit() {
        guard let panel, let model else { return }
        var height = Self.height(rows: model.results.count)
        // Slower results are on their way: no shrinking just to grow again.
        if model.isSearching { height = max(height, panel.frame.height) }
        let frame = NSRect(x: panel.frame.minX, y: top - height, width: panel.frame.width, height: height)
        guard frame != panel.frame else { return }
        panel.setFrame(frame, display: true)
        panel.invalidateShadow()
    }
}

/// Takes the keyboard, which a window without a title bar does not by itself.
private final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

struct SearchView: View {
    @Bindable var model: SearchModel
    @FocusState private var isTyping: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                IconView(.search, size: 18).foregroundStyle(.secondary)
                TextField(model.prompt, text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 18))
                    .focused($isTyping)
                    .onSubmit { model.openHighlighted() }
                    .onKeyPress(.upArrow) {
                        model.move(-1)
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        model.move(1)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        model.onCancel()
                        return .handled
                    }
            }
            .padding(.horizontal, 16)
            .frame(height: SearchPanel.fieldHeight)
            Rectangle().fill(Color.part(.separator)).frame(height: 1)
            list
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.part(.tabBar))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.part(.separator)))
        .onAppear { isTyping = true }
    }

    @ViewBuilder private var list: some View {
        if model.results.isEmpty {
            Text(model.isSearching ? "Searching…" : "Nothing found")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .frame(height: SearchPanel.rowHeight + 2 * SearchPanel.listPadding)
        } else {
            ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.results) { row($0).id($0.id) }
                    }
                    .padding(SearchPanel.listPadding)
                }
                .onAppear { if let id = model.highlighted { scroller.scrollTo(id) } }
                .onChange(of: model.highlighted) { _, id in if let id { scroller.scrollTo(id) } }
            }
        }
    }

    private func row(_ result: SearchResult) -> some View {
        let isHighlighted = result.id == model.highlighted
        return HStack(spacing: 10) {
            IconView(result.icon, size: 16).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(result.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.part(.text))
                    .truncationMode(.middle)
                if !result.detail.isEmpty {
                    Text(result.detail).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 8)
            if let dot = result.dot { Circle().fill(Color(nsColor: dot)).frame(width: 7, height: 7) }
            Text(result.kind).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .frame(height: SearchPanel.rowHeight)
        .background(RoundedRectangle(cornerRadius: 7).fill(isHighlighted ? Color.part(.rowHover) : Color.clear))
        .contentShape(Rectangle())
        .onContinuousHover { if case .active = $0 { model.hover(result.id) } }
        .onTapGesture { model.open(result) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isHighlighted ? [.isButton, .isSelected] : .isButton)
    }
}
