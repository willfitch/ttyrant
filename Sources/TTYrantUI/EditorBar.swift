import SwiftUI

/// Over an editor, or what an edit changes: what is shown there.
struct EditorBar: View {
    let icon: Icon
    let title: String
    var note: String?
    /// The text is not what the database has: saving writes it.
    var isUnsaved = false
    /// Lines, each said when there are any.
    var added = 0
    var deleted = 0

    var body: some View {
        HStack(spacing: 6) {
            IconView(icon, size: 14).opacity(0.55)
            Text(title).fontWeight(.semibold)
            if let note { Text(note).opacity(0.55).truncationMode(.middle) }
            if isUnsaved { Text("Not saved").foregroundStyle(Color.part(.warning, on: .center)) }
            if added > 0 { Text("+\(added)").foregroundStyle(Color.part(.added, on: .center)) }
            if deleted > 0 { Text("−\(deleted)").foregroundStyle(Color.part(.deleted, on: .center)) }
            Spacer(minLength: 0)
        }
        .monospacedDigit()
        .lineLimit(1)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}
