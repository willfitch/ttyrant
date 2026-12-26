import SwiftUI

/// The left of a view tab's bar, as in the other editors: Save, then what is
/// edited and where. A new view has no name yet, and the pickers of where it
/// goes follow.
struct ViewToolbarHead: View {
    var name: String?
    var place = ""
    var canSave = false
    var save: () -> Void = {}

    var body: some View {
        HStack(spacing: 4) {
            SaveButton(help: name == nil ? "Name the view, then save it (⌘S)" : "Show what changed, then save it (⌘S)", action: save)
                .disabled(!canSave)
            Divider().frame(height: 18).padding(.horizontal, 4)
            if let name {
                Text(name).fontWeight(.semibold).lineLimit(1).truncationMode(.tail)
                Text(place).opacity(0.55).lineLimit(1).truncationMode(.middle)
            }
        }
    }
}

struct ViewToolbarReload: View {
    var isNew = true
    var canReload = false
    var reload: () -> Void = {}

    var body: some View {
        IconButton(place: .toolbar, icon: .refresh, help: isNew ? "Start over" : "Read the view again, without your changes", action: reload)
            .disabled(!canReload)
    }
}
