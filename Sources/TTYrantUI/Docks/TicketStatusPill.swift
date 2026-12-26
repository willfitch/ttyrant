import AppKit
import SwiftUI
import TTYrantKit

extension AgentTicket.Progress {
    /// Gray for what waits, blue for what is worked on, green for what is over.
    @MainActor var nsColor: NSColor {
        switch self {
        case .toDo: .part(.secondaryText)
        case .inProgress: .part(.working)
        case .done: .part(.success)
        }
    }

    @MainActor var color: Color { Color(nsColor: nsColor) }

    /// The same three in a menu, which follows the system's appearance and not the app's theme.
    fileprivate var menuColor: NSColor {
        switch self {
        case .toDo: .secondaryLabelColor
        case .inProgress: .systemBlue
        case .done: .systemGreen
        }
    }

    /// Its sign for a menu.
    @MainActor func menuMark(size: CGFloat) -> NSImage { mark(size: size, color: menuColor) }

    /// Its sign: an open dashed circle, a half full one, or a checked one.
    @MainActor func mark(size: CGFloat, color: NSColor) -> NSImage {
        if self == .done { return Icon.checkmarkCircleFilled.image(size: size, color: color) }
        let isHalf = self == .inProgress
        return NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let line = max(1.2, size / 10)
            let circle = rect.insetBy(dx: size * 0.09 + line / 2, dy: size * 0.09 + line / 2)
            let ring = NSBezierPath(ovalIn: circle)
            ring.lineWidth = line
            color.setStroke()
            if isHalf {
                ring.stroke()
                let half = NSBezierPath()
                let center = NSPoint(x: circle.midX, y: circle.midY)
                half.move(to: center)
                half.appendArc(withCenter: center, radius: circle.width / 2 - line * 1.4, startAngle: 90, endAngle: 270)
                half.close()
                color.setFill()
                half.fill()
            } else {
                let dash = circle.width * .pi / 8
                ring.setLineDash([dash * 0.55, dash * 0.45], count: 2, phase: 0)
                ring.stroke()
            }
            return true
        }
    }
}

/// A ticket's status under the platform's own name, with the sign and color
/// of what it means.
struct TicketStatusPill: View {
    let name: String
    let progress: AgentTicket.Progress
    var markSize: CGFloat = 12

    var body: some View {
        let color = progress.color
        HStack(spacing: 4) {
            Image(nsImage: progress.mark(size: markSize, color: progress.nsColor))
            Text(name).foregroundStyle(Color.part(.text))
        }
        .lineLimit(1)
        .padding(.leading, 5)
        .padding(.trailing, 7)
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 5).fill(color.opacity(0.16)))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(color.opacity(0.55)))
        .contentShape(RoundedRectangle(cornerRadius: 5))
    }
}
