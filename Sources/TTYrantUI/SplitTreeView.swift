import AppKit
import QuartzCore
import TTYrantKit

/// Draws one tab's tree of panes as nested split views. The tree comes from
/// the layout model; a dragged divider is reported back as a new ratio.
@MainActor
final class SplitTreeView: NSView, NSSplitViewDelegate {
    /// Called when the user drags a divider. The path names the split: each
    /// step is 0 for its first child and 1 for its second.
    var onRatioChange: ((_ path: [Int], _ ratio: Double) -> Void)?

    private var rendered: SplitNode?
    private var paths: [ObjectIdentifier: [Int]] = [:]
    /// The split views on screen, outer ones first, with their paths.
    private var splits: [(view: NSSplitView, path: [Int])] = []
    private var applying = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Shows `node`, asking `view` for each pane's view. Does nothing when
    /// that tree is already on screen.
    func render(_ node: SplitNode, view: (PaneID) -> NSView?) {
        guard node != rendered else { return }
        rendered = node
        applying = true
        defer { applying = false }

        // No implicit animation, and laid out before the screen is next drawn.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        for old in subviews {
            dismantle(old)
            old.removeFromSuperview()
        }
        paths = [:]
        splits = []
        let root = build(node, path: [], view: view)

        // A view that has been inside a split view comes back with this
        // turned off, and would then be laid out with no size at all.
        root.translatesAutoresizingMaskIntoConstraints = true
        root.frame = bounds
        root.autoresizingMask = [.width, .height]
        addSubview(root)
        applyRatios()
    }

    /// A tree drawn before the window gave it a size has its dividers at
    /// zero, and split views holding terminals keep them there as they
    /// grow. So every change of size puts the dividers back at the layout's
    /// ratios, and what the split views do on their own is not reported.
    override func setFrameSize(_ newSize: NSSize) {
        guard newSize != frame.size else { return super.setFrameSize(newSize) }
        let wasApplying = applying
        applying = true
        defer { applying = wasApplying }
        super.setFrameSize(newSize)
        applyRatios()
    }

    /// A split view out of a window does not keep the divider it is given,
    /// and the window controller draws a tab before putting it on screen.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { applyRatios() }
    }

    /// Puts each divider at its ratio in the rendered tree.
    private func applyRatios() {
        guard let rendered else { return }
        let wasApplying = applying
        applying = true
        defer { applying = wasApplying }
        layoutSubtreeIfNeeded()
        // Outer splits first, so each inner one knows its size.
        for (split, path) in splits {
            guard let ratio = Self.ratio(in: rendered, at: path) else { continue }
            split.layoutSubtreeIfNeeded()
            split.setPosition((Self.length(of: split) * ratio).rounded(), ofDividerAt: 0)
        }
        layoutSubtreeIfNeeded()
    }

    /// The ratio of the split at `path`, or nil when no split is there.
    private static func ratio(in node: SplitNode, at path: [Int]) -> Double? {
        guard case .split(_, let ratio, let first, let second) = node else { return nil }
        guard let step = path.first else { return ratio }
        return Self.ratio(in: step == 0 ? first : second, at: Array(path.dropFirst()))
    }

    private func build(_ node: SplitNode, path: [Int], view: (PaneID) -> NSView?) -> NSView {
        switch node {
        case .pane(let id):
            let paneView = view(id) ?? NSView()
            paneView.removeFromSuperview()
            return paneView
        case .split(let axis, _, let first, let second):
            let split = PaneSplitView(frame: bounds)
            // NSSplitView calls side-by-side panes "vertical", after the divider.
            split.isVertical = axis == .horizontal
            split.dividerStyle = .thin
            split.delegate = self
            paths[ObjectIdentifier(split)] = path
            splits.append((split, path))
            split.addArrangedSubview(build(first, path: path + [0], view: view))
            split.addArrangedSubview(build(second, path: path + [1], view: view))
            return split
        }
    }

    /// Empties the split views of a tree that is being replaced, so a pane
    /// that is gone from the layout is not left inside one.
    private func dismantle(_ view: NSView) {
        guard let split = view as? NSSplitView else { return }
        for child in split.arrangedSubviews {
            dismantle(child)
            child.removeFromSuperview()
        }
    }

    /// The length the two children share.
    private static func length(of split: NSSplitView) -> CGFloat {
        (split.isVertical ? split.bounds.width : split.bounds.height) - split.dividerThickness
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard !applying, let split = notification.object as? NSSplitView,
            let path = paths[ObjectIdentifier(split)], let first = split.arrangedSubviews.first
        else { return }
        let total = Self.length(of: split)
        guard total > 0 else { return }
        let ratio = Double((split.isVertical ? first.frame.width : first.frame.height) / total)
        guard let updated = rendered?.settingRatio(ratio, at: path), updated != rendered else { return }
        rendered = updated
        onRatioChange?(path, ratio)
    }
}

extension SplitTreeView {
    /// Draws the dividers again, in the colors the theme has now.
    func paintChrome() {
        func paint(_ view: NSView) {
            if view is PaneSplitView { view.needsDisplay = true }
            view.subviews.forEach(paint)
        }
        paint(self)
    }
}

/// A split view whose divider can be seen against a terminal's background.
private final class PaneSplitView: NSSplitView {
    override var dividerColor: NSColor { NSColor.part(.faintText, on: .center) }
}
