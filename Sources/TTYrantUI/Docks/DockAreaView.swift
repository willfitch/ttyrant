import AppKit
import TTYrantKit

/// One panel a dock can show, with this window's view of it.
@MainActor
struct DockPanel {
    let info: PanelInfo
    let view: NSView

    var id: String { info.id }
    var title: String { info.title }
    var icon: Icon { info.icon }
}

/// Everything between the tab bar and the status bar: a strip of panel
/// buttons on each side, the docks, and the center, which takes the rest.
/// The docks and the center are islands: rounded boxes apart from each other
/// on the window's frame, as in IntelliJ. The docks are in the theme's color,
/// the center in the terminal's.
///
/// A side dock shows up to two panels, its upper slot above its lower one.
/// The bottom dock lies under the center and shows one panel, with a tab for
/// each of its panels. The left strip holds the left dock's buttons, upper
/// slot then lower, and the bottom dock's at its foot; the right strip holds
/// the right dock's. A strip shows only while it has buttons, or while one is
/// dragged. Dragging a button onto a place in either strip moves its panel
/// there.
@MainActor
final class DockAreaView: NSView {
    static let stripWidth: CGFloat = 40
    /// The frame left showing between two islands and at the window's edges.
    static let gap: CGFloat = 5
    static let islandRadius: CGFloat = 10
    static let minimumDockWidth: CGFloat = 140
    static let minimumCenterWidth: CGFloat = 200
    static let minimumSlotHeight: CGFloat = 80
    static let minimumBottomHeight: CGFloat = 80
    static let minimumCenterHeight: CGFloat = 120
    static let buttonSize: CGFloat = 30
    static let buttonSpacing: CGFloat = 6
    /// Between two groups of buttons in a strip, with a line across.
    static let separatorHeight: CGFloat = 13

    /// What the docks' islands are filled with: the theme's background.
    var panelColor = NSColor.black {
        didSet { if panelColor != oldValue { paint() } }
    }

    /// What the center island is filled with: the terminal's background.
    var centerColor = NSColor.black {
        didSet { if centerColor != oldValue { paint() } }
    }

    /// True when the terminals' background lets through what is behind the
    /// window. The center island is then left empty for the panes to paint,
    /// and the frame is drawn around it and not under it. The docks' own
    /// islands stay solid.
    var isTranslucent = false {
        didSet { if isTranslucent != oldValue { paint() } }
    }

    /// Whether what shows through the center is blurred.
    var blursBehind = false {
        didSet { if blursBehind != oldValue { paint() } }
    }

    /// The panel that has the keyboard: its island is outlined, as the pane
    /// with the keyboard is.
    var panelWithKeyboard: String? {
        didSet { if panelWithKeyboard != oldValue { outline() } }
    }

    /// Where the selected tab's panes go.
    let center = NSView()
    /// The selected pane's agent's usage, drawn around the center.
    let usageRing = UsageRing()
    /// Called with a panel's id when its button or tab is clicked.
    var onToggle: ((String) -> Void)?
    /// Called with a panel dragged to a place, and its index there among the
    /// place's other panels.
    var onMove: ((String, DockPlace, Int) -> Void)?
    /// Called with an edge's new width, or height for the bottom, as the
    /// user drags it.
    var onResize: ((DockEdge, Double) -> Void)?
    /// Called with a side's new upper share as the user drags between its slots.
    var onResizeShare: ((DockEdge, Double) -> Void)?

    /// The frame around the islands, with a hole where the center is while
    /// that is see-through.
    private let frameLayer = CAShapeLayer()
    private let blur = NSVisualEffectView()

    private let panels: [String: DockPanel]
    private var docks: [DockEdge: Dock] = [:]
    private let leftStrip = NSView()
    private let rightStrip = NSView()
    private var buttons: [String: DockStripButton] = [:]
    /// The strips' lines between groups of buttons.
    private var separators: [DockPlace: NSView] = [:]

    private static let places = [
        DockPlace(.left), DockPlace(.left, .lower), DockPlace(.right), DockPlace(.right, .lower), DockPlace(.bottom),
    ]
    /// One island per place.
    private var islands: [DockPlace: NSView] = [:]
    /// The bottom island's tabs, over the panel it shows.
    private let bottomTabs = DockTabBar()
    private let bottomContent = NSView()

    private let leftDivider = DockDividerView(axis: .vertical)
    private let rightDivider = DockDividerView(axis: .vertical)
    private let bottomDivider = DockDividerView(axis: .horizontal)
    private let leftShareDivider = DockDividerView(axis: .horizontal)
    private let rightShareDivider = DockDividerView(axis: .horizontal)

    /// The button being dragged, a copy of it under the pointer, and the
    /// line that marks where it would go.
    private var dragged: String?
    private var ghost: DockStripButton?
    private let dropLine = NSView()
    /// The groups of buttons in the strips as last laid out, top to bottom,
    /// in this view's coordinates: where a dragged button can go.
    private var groups: [StripGroup] = []

    private struct StripGroup {
        let place: DockPlace
        let isRight: Bool
        /// The group's extent: its buttons, or the room kept for one while empty.
        let top: CGFloat
        let bottom: CGFloat
        /// The buttons not being dragged, top to bottom.
        let panels: [(id: String, midY: CGFloat, top: CGFloat, bottom: CGFloat)]
    }

    init(frame: NSRect, panels: [DockPanel]) {
        self.panels = Dictionary(uniqueKeysWithValues: panels.map { ($0.id, $0) })
        super.init(frame: frame)
        wantsLayer = true
        // The frame around the islands is the selected tab's color: the tab,
        // the strip under the bar and the window's borders are one piece.
        frameLayer.fillRule = .evenOdd
        frameLayer.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(frameLayer)
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = Self.islandRadius
        blur.layer?.cornerCurve = .continuous
        blur.layer?.masksToBounds = true
        blur.isHidden = true
        addSubview(blur)
        for place in Self.places { islands[place] = NSView() }
        for island in [center] + Array(islands.values) {
            island.wantsLayer = true
            island.layer?.cornerRadius = Self.islandRadius
            island.layer?.cornerCurve = .continuous
            island.layer?.masksToBounds = true
        }
        center.layer?.addSublayer(usageRing.layer)
        addSubview(center)
        addSubview(leftStrip)
        addSubview(rightStrip)
        for place in Self.places {
            guard let island = islands[place] else { continue }
            island.isHidden = true
            addSubview(island)
        }
        if let bottom = islands[DockPlace(.bottom)] {
            bottom.addSubview(bottomTabs)
            bottom.addSubview(bottomContent)
        }
        bottomTabs.onSelect = { [weak self] id in
            guard let self, docks[.bottom]?[.upper].shown != id else { return }
            onToggle?(id)
        }
        bottomTabs.onHide = { [weak self] in
            guard let self, let shown = docks[.bottom]?[.upper].shown else { return }
            onToggle?(shown)
        }
        for divider in [leftDivider, rightDivider, bottomDivider, leftShareDivider, rightShareDivider] {
            divider.isHidden = true
            addSubview(divider)
        }
        leftDivider.onDrag = { [weak self] x in
            guard let self else { return }
            onResize?(.left, Double(clampedLeft(x - leftOuterEdge)))
        }
        rightDivider.onDrag = { [weak self] x in
            guard let self else { return }
            // `x` is where the gap's left edge should be; the dock is what
            // lies right of the gap, up to the strip or the window's edge.
            onResize?(.right, Double(clampedRight(rightOuterEdge - x - Self.gap)))
        }
        bottomDivider.onDrag = { [weak self] y in
            guard let self else { return }
            onResize?(.bottom, Double(clampedBottom(y)))
        }
        leftShareDivider.onDrag = { [weak self] y in self?.dragShare(.left, y: y) }
        rightShareDivider.onDrag = { [weak self] y in self?.dragShare(.right, y: y) }

        for panel in panels {
            let button = DockStripButton(icon: panel.icon, title: panel.title)
            button.onClick = { [weak self] in self?.onToggle?(panel.id) }
            button.onDrag = { [weak self] point in self?.drag(panel.id, to: point) }
            button.onDrop = { [weak self] point in self?.drop(panel.id, at: point) }
            button.frame = NSRect(x: 0, y: 0, width: Self.buttonSize, height: Self.buttonSize)
            buttons[panel.id] = button
        }
        for place in [DockPlace(.left, .lower), DockPlace(.right, .lower), DockPlace(.bottom)] {
            let line = NSView()
            line.wantsLayer = true
            line.isHidden = true
            separators[place] = line
            (place.edge == .right ? rightStrip : leftStrip).addSubview(line)
        }
        dropLine.wantsLayer = true
        dropLine.layer?.backgroundColor = NSColor.part(.accent).cgColor
        dropLine.layer?.cornerRadius = 1
        paintChrome()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Repaints the frame in the window's colors, which follow the theme.
    func paintChrome() {
        frameLayer.fillColor = ChromeColors.shared.border.cgColor
        buttons.values.forEach { $0.refresh() }
        separators.values.forEach { $0.layer?.backgroundColor = NSColor.part(.separator, on: .border).cgColor }
        dropLine.layer?.backgroundColor = NSColor.part(.accent).cgColor
        outline()
        bottomTabs.refresh()
    }

    private func outline() {
        for (place, island) in islands {
            let hasKeyboard = panelWithKeyboard != nil && docks[place.edge]?[place.slot].shown == panelWithKeyboard
            island.layer?.borderWidth = hasKeyboard ? 1.5 : 0
            island.layer?.borderColor = NSColor.part(.keyboardOutline).cgColor
        }
    }

    private func paint() {
        for island in islands.values { island.layer?.backgroundColor = panelColor.cgColor }
        center.layer?.backgroundColor = isTranslucent ? NSColor.clear.cgColor : centerColor.cgColor
        blur.isHidden = !(isTranslucent && blursBehind)
        paintFrame()
    }

    private func paintFrame() {
        let path = CGMutablePath()
        path.addRect(bounds)
        if isTranslucent, center.frame.width > 1, center.frame.height > 1 {
            // A hair inside the island's edge, so that nothing shows
            // between the two at the corners.
            let hole = center.frame.insetBy(dx: 0.5, dy: 0.5)
            let radius = min(Self.islandRadius, hole.width / 2, hole.height / 2)
            path.addRoundedRect(in: hole, cornerWidth: radius, cornerHeight: radius)
        }
        frameLayer.frame = bounds
        frameLayer.path = path
        blur.frame = center.frame
    }

    /// Puts a count on a panel's button in the strip, in `color`; zero
    /// takes it off.
    func setBadge(_ count: Int, color: NSColor = NSColor.part(.unread), panel: String) {
        buttons[panel]?.badge = count
        buttons[panel]?.badgeColor = color
    }

    /// Draws the docks as the model has them.
    func show(_ docks: [DockEdge: Dock]) {
        self.docks = docks
        var shown: [DockPlace: String] = [:]
        for place in Self.places {
            if let id = docks[place.edge]?[place.slot].shown { shown[place] = id }
        }
        let onShow = Set(shown.values)
        let present = Set(docks.values.flatMap { dock in DockSlot.allCases.flatMap { dock[$0].panels } })
        for (id, button) in buttons {
            button.isOn = onShow.contains(id)
            if !present.contains(id) { button.removeFromSuperview() }
        }
        for (id, panel) in panels where !onShow.contains(id) { panel.view.removeFromSuperview() }
        for place in Self.places {
            guard let island = islands[place] else { continue }
            let holder = place.edge == .bottom ? bottomContent : island
            if let id = shown[place], let view = panels[id]?.view, view.superview !== holder {
                view.removeFromSuperview()
                view.frame = holder.bounds
                view.autoresizingMask = [.width, .height]
                holder.addSubview(view)
            }
            island.isHidden = shown[place] == nil
        }
        let bottom = docks[.bottom] ?? Dock()
        bottomTabs.show(
            bottom.panels.compactMap { id in panels[id].map { (id: id, title: $0.title) } },
            selected: bottom[.upper].shown)
        outline()
        arrange()
    }

    // MARK: Sizes

    private func dock(_ edge: DockEdge) -> Dock { docks[edge] ?? Dock() }

    private func isOpen(_ edge: DockEdge) -> Bool {
        [DockSlot.upper, .lower].contains { islands[DockPlace(edge, $0)]?.isHidden == false }
    }

    private var showsLeftStrip: Bool {
        dragged != nil
            || !(dock(.left).panels.isEmpty && dock(.left)[.lower].panels.isEmpty && dock(.bottom).panels.isEmpty)
    }

    /// Where the left dock's island starts: at the strip, or a gap from the window's edge.
    private var leftOuterEdge: CGFloat { showsLeftStrip ? Self.stripWidth : Self.gap }

    private var showsRightStrip: Bool {
        dragged != nil || !(dock(.right).panels.isEmpty && dock(.right)[.lower].panels.isEmpty)
    }

    /// Where the right dock's island ends: at the strip, or a gap from the window's edge.
    private var rightOuterEdge: CGFloat { bounds.width - (showsRightStrip ? Self.stripWidth : Self.gap) }

    /// The left dock's width on screen: what the model asks for, as far as
    /// the window has room for it.
    var dockWidth: CGFloat { isOpen(.left) ? clampedLeft(CGFloat(dock(.left).length)) : 0 }

    private var rightWidth: CGFloat { isOpen(.right) ? clampedRight(CGFloat(dock(.right).length)) : 0 }

    private func clampedLeft(_ width: CGFloat) -> CGFloat {
        let room = rightOuterEdge - leftOuterEdge - Self.minimumCenterWidth - Self.gap
        return max(Self.minimumDockWidth, min(width, room)).rounded()
    }

    private func clampedRight(_ width: CGFloat) -> CGFloat {
        let left = isOpen(.left) ? dockWidth + Self.gap : 0
        let room = rightOuterEdge - leftOuterEdge - left - Self.minimumCenterWidth - Self.gap
        return max(Self.minimumDockWidth, min(width, room)).rounded()
    }

    /// The islands' height: the tab bar's strip is frame too, so they leave
    /// only what makes the frame above them as thick as at their sides.
    private var islandHeight: CGFloat { bounds.height - max(0, Self.gap - TabBarView.stripHeight) }

    private func clampedBottom(_ height: CGFloat) -> CGFloat {
        let room = islandHeight - Self.minimumCenterHeight - Self.gap
        return max(Self.minimumBottomHeight, min(height, room)).rounded()
    }

    private func dragShare(_ edge: DockEdge, y: CGFloat) {
        let room = islandHeight - Self.gap
        guard room > 2 * Self.minimumSlotHeight else { return }
        // `y` is where the gap's bottom edge goes: the lower slot's height.
        let upper = max(Self.minimumSlotHeight, min(room - y, room - Self.minimumSlotHeight))
        onResizeShare?(edge, Double(upper / room))
    }

    override func layout() {
        super.layout()
        arrange()
    }

    // MARK: Layout

    /// Puts the strips, the docks and the center where the model has them.
    /// Done at once when a dock changes, not left to the next layout pass:
    /// the panes must follow a dragged edge as it moves.
    private func arrange() {
        let height = islandHeight
        leftStrip.isHidden = !showsLeftStrip
        leftStrip.frame = NSRect(x: 0, y: 0, width: Self.stripWidth, height: height)
        rightStrip.isHidden = !showsRightStrip
        rightStrip.frame = NSRect(x: bounds.width - Self.stripWidth, y: 0, width: Self.stripWidth, height: height)
        groups = []
        arrangeStrip(leftStrip, isRight: false, edge: .left, foot: dock(.bottom).panels)
        arrangeStrip(rightStrip, isRight: true, edge: .right, foot: nil)

        var x = leftOuterEdge
        leftDivider.isHidden = !isOpen(.left)
        leftShareDivider.isHidden = true
        if isOpen(.left) {
            let width = dockWidth
            arrangeSide(.left, x: x, width: width, height: height, divider: leftShareDivider)
            x += width
            // The frame between two islands is what the pointer drags.
            leftDivider.frame = NSRect(
                x: x - DockDividerView.overlap, y: 0, width: Self.gap + 2 * DockDividerView.overlap, height: height)
            x += Self.gap
        }
        var right = rightOuterEdge
        rightDivider.isHidden = !isOpen(.right)
        rightShareDivider.isHidden = true
        if isOpen(.right) {
            let width = rightWidth
            right -= width
            arrangeSide(.right, x: right, width: width, height: height, divider: rightShareDivider)
            right -= Self.gap
            rightDivider.frame = NSRect(
                x: right - DockDividerView.overlap, y: 0, width: Self.gap + 2 * DockDividerView.overlap, height: height)
        }

        let width = max(0, right - x)
        var bottom: CGFloat = 0
        let bottomIsland = islands[DockPlace(.bottom)]
        bottomDivider.isHidden = bottomIsland?.isHidden ?? true
        if let bottomIsland, !bottomIsland.isHidden {
            let tall = clampedBottom(CGFloat(dock(.bottom).length))
            bottomIsland.frame = NSRect(x: x, y: 0, width: width, height: tall)
            bottomTabs.frame = NSRect(x: 0, y: tall - DockTabBar.height, width: width, height: DockTabBar.height)
            bottomContent.frame = NSRect(x: 0, y: 0, width: width, height: max(0, tall - DockTabBar.height))
            bottom = tall + Self.gap
            bottomDivider.frame = NSRect(
                x: x, y: tall - DockDividerView.overlap, width: width, height: Self.gap + 2 * DockDividerView.overlap)
        }
        center.frame = NSRect(x: x, y: bottom, width: width, height: max(0, height - bottom))
        usageRing.fit(center.bounds, radius: Self.islandRadius)
        paintFrame()
    }

    /// Lays out a side dock's one or two islands in its column.
    private func arrangeSide(_ edge: DockEdge, x: CGFloat, width: CGFloat, height: CGFloat, divider: DockDividerView) {
        guard let upper = islands[DockPlace(edge)], let lower = islands[DockPlace(edge, .lower)] else { return }
        guard !upper.isHidden, !lower.isHidden else {
            upper.frame = NSRect(x: x, y: 0, width: width, height: height)
            lower.frame = upper.frame
            return
        }
        divider.isHidden = false
        let room = height - Self.gap
        let share = CGFloat(dock(edge).upperShare ?? 0.5)
        let tall = max(Self.minimumSlotHeight, min((room * share).rounded(), room - Self.minimumSlotHeight))
        upper.frame = NSRect(x: x, y: height - tall, width: width, height: tall)
        lower.frame = NSRect(x: x, y: 0, width: width, height: room - tall)
        divider.frame = NSRect(
            x: x, y: room - tall - DockDividerView.overlap, width: width, height: Self.gap + 2 * DockDividerView.overlap)
    }

    /// Places a strip's buttons: the upper slot's from the top, then the
    /// lower slot's under a line, and `foot`, the bottom dock's, at the
    /// strip's foot under a line of its own. While a button is dragged an
    /// empty group keeps room for one, so that there is somewhere to drop it.
    private func arrangeStrip(_ strip: NSView, isRight: Bool, edge: DockEdge, foot: [String]?) {
        let dragging = dragged != nil
        let side = dock(edge)
        func place(_ ids: [String], at slot: DockPlace, from top: CGFloat) -> CGFloat {
            var y = top
            var laid: [(id: String, midY: CGFloat, top: CGFloat, bottom: CGFloat)] = []
            for id in ids {
                guard let button = buttons[id] else { continue }
                if button.superview !== strip { strip.addSubview(button) }
                y -= Self.buttonSize
                button.setFrameOrigin(NSPoint(x: ((Self.stripWidth - Self.buttonSize) / 2).rounded(), y: y))
                button.isDimmed = id == dragged
                if id != dragged {
                    let frame = convert(button.frame, from: strip)
                    laid.append((id: id, midY: frame.midY, top: frame.maxY, bottom: frame.minY))
                }
                y -= Self.buttonSpacing
            }
            if ids.isEmpty && dragging {
                y -= Self.buttonSize + Self.buttonSpacing
            }
            let extent = convert(NSRect(x: 0, y: y, width: 1, height: max(0, top - y)), from: strip)
            groups.append(
                StripGroup(place: slot, isRight: isRight, top: extent.maxY, bottom: extent.minY, panels: laid))
            return y
        }
        var y = place(side.panels, at: DockPlace(edge), from: strip.bounds.height - 4)
        let lower = side[.lower].panels
        let lowerLine = separators[DockPlace(edge, .lower)]
        let showsLowerLine = dragging || (!lower.isEmpty && !side.panels.isEmpty)
        lowerLine?.isHidden = !showsLowerLine
        if showsLowerLine {
            let room = Self.separatorHeight - Self.buttonSpacing
            lowerLine?.frame = NSRect(x: 10, y: (y - room / 2).rounded(), width: Self.stripWidth - 20, height: 1)
            y -= room
        }
        _ = place(lower, at: DockPlace(edge, .lower), from: y)

        guard let foot else { return }
        let footLine = separators[DockPlace(.bottom)]
        let rows = CGFloat(max(foot.count, dragging ? 1 : 0))
        let footTop = 4 + rows * (Self.buttonSize + Self.buttonSpacing)
        footLine?.isHidden = !(dragging || !foot.isEmpty)
        footLine?.frame = NSRect(x: 10, y: footTop + 3, width: Self.stripWidth - 20, height: 1)
        _ = place(foot, at: DockPlace(.bottom), from: footTop)
    }

    // MARK: Dragging a button

    /// How far from a strip a button still drops onto it.
    static let stripReach: CGFloat = 80
    /// How tall the band along the window's foot is where a button drops
    /// into the bottom dock, or the bottom dock itself while it is taller.
    static let bottomReach: CGFloat = 80

    /// Where a dragged button would go, and the mark that says so.
    private struct DropTarget {
        let place: DockPlace
        let index: Int
        let mark: NSRect
    }

    private func drag(_ id: String, to windowPoint: NSPoint) {
        let point = convert(windowPoint, from: nil)
        if dragged == nil {
            dragged = id
            let copy = DockStripButton(icon: panels[id]?.icon, title: panels[id]?.title ?? "")
            copy.isOn = true
            copy.alphaValue = 0.85
            copy.frame = NSRect(x: 0, y: 0, width: Self.buttonSize, height: Self.buttonSize)
            ghost = copy
            addSubview(dropLine)
            addSubview(copy)
            arrange()
        }
        ghost?.setFrameOrigin(NSPoint(x: point.x - Self.buttonSize / 2, y: point.y - Self.buttonSize / 2))
        if let target = target(at: point, dragging: id) {
            dropLine.isHidden = false
            dropLine.frame = target.mark
        } else {
            dropLine.isHidden = true
        }
    }

    private func drop(_ id: String, at windowPoint: NSPoint) {
        let target = target(at: convert(windowPoint, from: nil), dragging: id)
        dragged = nil
        ghost?.removeFromSuperview()
        ghost = nil
        dropLine.removeFromSuperview()
        buttons[id]?.isDimmed = false
        arrange()
        if let target { onMove?(id, target.place, target.index) }
    }

    /// Where a drop at `point` goes: onto a strip when over one, into the
    /// bottom dock when along the window's foot between the strips, onto a
    /// strip again when near one. A button let go of elsewhere goes back.
    private func target(at point: NSPoint, dragging id: String) -> DropTarget? {
        let rightStripX = bounds.width - Self.stripWidth
        if point.x <= Self.stripWidth { return stripTarget(at: point, isRight: false) }
        if showsRightStrip, point.x >= rightStripX { return stripTarget(at: point, isRight: true) }
        if let bottom = bottomTarget(at: point, dragging: id) { return bottom }
        if point.x <= Self.stripWidth + Self.stripReach { return stripTarget(at: point, isRight: false) }
        if showsRightStrip, point.x >= rightStripX - Self.stripReach { return stripTarget(at: point, isRight: true) }
        return nil
    }

    private func stripTarget(at point: NSPoint, isRight: Bool) -> DropTarget? {
        func distance(_ group: StripGroup) -> CGFloat {
            point.y > group.top ? point.y - group.top : point.y < group.bottom ? group.bottom - point.y : 0
        }
        guard let group = groups.filter({ $0.isRight == isRight }).min(by: { distance($0) < distance($1) })
        else { return nil }
        let index = group.panels.filter { $0.midY > point.y }.count
        let y: CGFloat
        if group.panels.isEmpty {
            y = (group.top + group.bottom) / 2
        } else if index < group.panels.count {
            y = group.panels[index].top + Self.buttonSpacing / 2
        } else {
            y = group.panels[group.panels.count - 1].bottom - Self.buttonSpacing / 2
        }
        let x = isRight ? bounds.width - Self.stripWidth : 0
        return DropTarget(
            place: group.place, index: index, mark: NSRect(x: x + 7, y: y - 1, width: Self.stripWidth - 14, height: 2))
    }

    /// Into the bottom dock: between its tabs where they are on show, at
    /// the end of its panels otherwise.
    private func bottomTarget(at point: NSPoint, dragging id: String) -> DropTarget? {
        let left = Self.stripWidth
        let right = showsRightStrip ? bounds.width - Self.stripWidth : bounds.width
        let island = islands[DockPlace(.bottom)]
        let reach = max(Self.bottomReach, island?.isHidden == false ? island?.frame.maxY ?? 0 : 0)
        guard point.x > left, point.x < right, point.y <= reach else { return nil }
        let others = dock(.bottom).panels.filter { $0 != id }
        if let island, !island.isHidden {
            let tabs = bottomTabs.tabFrames.filter { $0.id != id }.map { ($0.id, convert($0.frame, from: bottomTabs)) }
            let index = tabs.filter { $0.1.midX < point.x }.count
            let x =
                tabs.isEmpty
                ? island.frame.minX + 6 : index < tabs.count ? tabs[index].1.minX - 1 : tabs[tabs.count - 1].1.maxX + 1
            let tabRow = convert(bottomTabs.bounds, from: bottomTabs)
            return DropTarget(
                place: DockPlace(.bottom), index: index,
                mark: NSRect(x: x - 1, y: tabRow.minY + 4, width: 2, height: tabRow.height - 8))
        }
        // The dock is closed: a line along the foot of the center.
        return DropTarget(
            place: DockPlace(.bottom), index: others.count,
            mark: NSRect(x: center.frame.minX + Self.islandRadius, y: 1, width: max(0, center.frame.width - 2 * Self.islandRadius), height: 3))
    }
}

/// A panel's button in a strip: lit while its panel is on show. A click
/// toggles the panel; a drag carries the button to another place.
@MainActor
private final class DockStripButton: NSView {
    var onClick: (() -> Void)?
    /// Called with the pointer, in window coordinates, as the button is dragged.
    var onDrag: ((NSPoint) -> Void)?
    /// Called with the pointer, in window coordinates, where a drag ends.
    var onDrop: ((NSPoint) -> Void)?
    var isOn = false {
        didSet { if isOn != oldValue { refresh() } }
    }
    /// Faded while a copy of it is dragged about.
    var isDimmed = false {
        didSet { alphaValue = isDimmed ? 0.35 : 1 }
    }
    private var isHovered = false {
        didSet { if isHovered != oldValue { refresh() } }
    }
    /// A count shown at the button's top right corner; none at zero.
    var badge = 0 {
        didSet {
            guard badge != oldValue else { return }
            badgeLabel.stringValue = badge > 9 ? "9+" : "\(badge)"
            badgeLabel.isHidden = badge == 0
            describe()
            needsLayout = true
        }
    }
    /// The color behind the count.
    var badgeColor = NSColor.part(.unread) {
        didSet {
            badgeLabel.layer?.backgroundColor = badgeColor.cgColor
            badgeLabel.textColor = badgeColor.textOver
        }
    }
    private let icon = NSImageView()
    private let badgeLabel = NSTextField(labelWithString: "")
    /// Where a press landed, until the pointer moves far enough to drag.
    private var pressedAt: NSPoint?
    private var isDragging = false

    init(icon image: Icon?, title: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        icon.image = image?.image(size: 20, description: title)
        addSubview(icon)
        badgeLabel.font = .systemFont(ofSize: 9, weight: .bold)
        badgeLabel.textColor = badgeColor.textOver
        badgeLabel.alignment = .center
        badgeLabel.wantsLayer = true
        badgeLabel.layer?.backgroundColor = badgeColor.cgColor
        badgeLabel.layer?.cornerRadius = 7
        badgeLabel.isHidden = true
        addSubview(badgeLabel)
        toolTip = title
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    /// Tells VoiceOver whether its panel is on show, and the count.
    private func describe() {
        let count = badge == 0 ? nil : badge == 1 ? "1 needs you" : "\(badge) need you"
        setAccessibilityValue([isOn ? "Shown" : "Hidden", count].compactMap { $0 }.joined(separator: ", "))
    }

    func refresh() {
        describe()
        // Lit in the accent color while its panel is open, as IntelliJ does.
        let hover = NSColor.part(.text, on: .border).withAlphaComponent(0.09)
        layer?.backgroundColor = (isOn ? NSColor.part(.accent, on: .border) : isHovered ? hover : .clear).cgColor
        icon.contentTintColor = isOn ? .over(.accent, on: .border) : .part(.text, on: .border)
    }

    override func layout() {
        super.layout()
        icon.frame = bounds
        let width = max(14, badgeLabel.intrinsicContentSize.width + 6)
        // Inside the button: what reaches past its bounds is not drawn.
        badgeLabel.frame = NSRect(x: bounds.maxX - width, y: bounds.maxY - 14, width: width, height: 14)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackHover()
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }

    override func mouseDown(with event: NSEvent) {
        pressedAt = event.locationInWindow
        isDragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pressedAt else { return }
        let point = event.locationInWindow
        if !isDragging, hypot(point.x - pressedAt.x, point.y - pressedAt.y) < 4 { return }
        isDragging = true
        onDrag?(point)
    }

    override func mouseUp(with event: NSEvent) {
        let dragged = isDragging
        pressedAt = nil
        isDragging = false
        if dragged {
            onDrop?(event.locationInWindow)
        } else if bounds.contains(convert(event.locationInWindow, from: nil)) {
            onClick?()
        }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }
}

/// The bottom dock's tabs, one per panel, and a button that hides the dock.
@MainActor
private final class DockTabBar: NSView {
    static let height: CGFloat = 28

    var onSelect: ((String) -> Void)?
    var onHide: (() -> Void)?

    private var tabs: [DockTab] = []
    private let hide = NSButton()

    override init(frame: NSRect) {
        super.init(frame: frame)
        hide.image = Icon.subtract.image(description: "Hide")
        hide.isBordered = false
        hide.toolTip = "Hide"
        hide.target = self
        hide.action = #selector(hidePressed)
        addSubview(hide)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func hidePressed() { onHide?() }

    func show(_ panels: [(id: String, title: String)], selected: String?) {
        if tabs.map(\.id) != panels.map(\.id) {
            tabs.forEach { $0.removeFromSuperview() }
            tabs = panels.map { panel in
                let tab = DockTab(id: panel.id, title: panel.title)
                tab.onClick = { [weak self] in self?.onSelect?(panel.id) }
                addSubview(tab)
                return tab
            }
        }
        for tab in tabs { tab.isSelected = tab.id == selected }
        needsLayout = true
    }

    /// The tabs' frames, in this view, left to right.
    var tabFrames: [(id: String, frame: NSRect)] { tabs.map { ($0.id, $0.frame) } }

    func refresh() {
        hide.contentTintColor = NSColor.part(.text)
        tabs.forEach { $0.refresh() }
    }

    override func layout() {
        super.layout()
        var x: CGFloat = 6
        for tab in tabs {
            let width = tab.fittingWidth
            tab.frame = NSRect(x: x, y: 3, width: width, height: bounds.height - 6)
            x += width + 2
        }
        hide.frame = NSRect(x: bounds.width - 28, y: 2, width: 24, height: bounds.height - 4)
    }
}

/// One tab of the bottom dock.
@MainActor
private final class DockTab: NSView {
    let id: String
    var onClick: (() -> Void)?
    var isSelected = false {
        didSet { if isSelected != oldValue { refresh() } }
    }
    private var isHovered = false {
        didSet { if isHovered != oldValue { refresh() } }
    }
    private let label: NSTextField

    init(id: String, title: String) {
        self.id = id
        label = NSTextField(labelWithString: title)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        label.font = .systemFont(ofSize: 12)
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(title)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private var labelWidth: CGFloat { ceil(label.intrinsicContentSize.width) + 2 }
    var fittingWidth: CGFloat { labelWidth + 20 }

    func refresh() {
        let fill =
            isSelected
            ? NSColor.part(.selectedRow) : isHovered ? NSColor.part(.rowHover) : .clear
        layer?.backgroundColor = fill.cgColor
        label.textColor = NSColor.part(.text)
        setAccessibilityValue(isSelected)
    }

    override func layout() {
        super.layout()
        let size = label.intrinsicContentSize
        label.frame = NSRect(
            x: 10, y: ((bounds.height - size.height) / 2).rounded(), width: labelWidth, height: size.height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackHover()
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }
}

/// A gap between two islands, which the pointer drags to resize them. It
/// reaches a little way over both, so it is not a five point target, and
/// shows a line while the pointer is on it. A vertical one moves sideways,
/// a horizontal one up and down.
@MainActor
private final class DockDividerView: NSView {
    enum Axis { case vertical, horizontal }

    /// How far the view reaches over the island on each side of the gap.
    static let overlap: CGFloat = 4

    let axis: Axis
    /// Called during a drag with where in the superview the gap's near edge
    /// (left, or bottom) should move to.
    var onDrag: ((CGFloat) -> Void)?

    /// Where in the view the press landed, so the edge does not jump to the pointer.
    private var grab: CGFloat?
    private var isHovered = false {
        didSet { if isHovered != oldValue { needsDisplay = true } }
    }

    init(axis: Axis) {
        self.axis = axis
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private var cursor: NSCursor { axis == .vertical ? .resizeLeftRight : .resizeUpDown }

    private func along(_ point: NSPoint) -> CGFloat { axis == .vertical ? point.x : point.y }

    override func draw(_ dirtyRect: NSRect) {
        guard isHovered || grab != nil else { return }
        NSColor.part(.accent).setFill()
        let inset = DockAreaView.islandRadius
        let line =
            axis == .vertical
            ? NSRect(x: bounds.midX - 1, y: inset, width: 2, height: bounds.height - 2 * inset)
            : NSRect(x: inset, y: bounds.midY - 1, width: bounds.width - 2 * inset, height: 2)
        NSBezierPath(roundedRect: line, xRadius: 1, yRadius: 1).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackHover([.cursorUpdate, .activeInActiveApp])
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: cursor)
    }

    override func cursorUpdate(with event: NSEvent) { cursor.set() }
    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        grab = along(convert(event.locationInWindow, from: nil)) - Self.overlap
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let superview, let grab else { return }
        cursor.set()
        onDrag?(along(superview.convert(event.locationInWindow, from: nil)) - grab)
    }

    override func mouseUp(with event: NSEvent) {
        grab = nil
        needsDisplay = true
    }
}
