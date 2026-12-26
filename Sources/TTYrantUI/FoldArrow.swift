import SwiftUI
import TTYrantKit

/// The arrow beside what folds: to the right while folded, down while open.
/// It is only a picture: what a click folds also takes `foldState`.
struct FoldArrow: View {
    let isOpen: Bool
    /// Whether it is brighter, as the text beside it is under the pointer.
    var isLit = false
    /// What it is drawn on.
    var surface = ThemeSurface.panel

    var body: some View {
        IconView(isOpen ? .chevronDown : .chevronRight, size: 12)
            .foregroundStyle(Color.part(isLit ? .text : .faintText, on: surface))
    }
}

extension View {
    /// Tells VoiceOver whether what this folds is open. Nil when there is nothing to fold.
    func foldState(isOpen: Bool?) -> some View {
        accessibilityValue(isOpen.map { $0 ? "Expanded" : "Collapsed" } ?? "")
    }
}
