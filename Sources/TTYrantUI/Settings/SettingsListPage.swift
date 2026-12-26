import SwiftUI

/// A page of Settings with a list and the chosen one's details beside it, as
/// Plugins and Appearance have.
struct SettingsListPage<Sidebar: View, Footer: View, Details: View>: View {
    let section: SettingsSection
    var listWidth: CGFloat = 240
    @ViewBuilder let list: Sidebar
    /// Under the list, for what adds to it.
    @ViewBuilder let footer: Footer
    @ViewBuilder let details: Details

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsListTitle(section: section)
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    list
                    Divider()
                    footer.padding(10)
                }
                .frame(width: listWidth)
                Divider()
                details
            }
            // macOS makes the scroll views reach up under the title bar, where
            // their rows would be drawn over the title.
            .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// The page's name, in line with the traffic lights. Only text goes up here:
/// with a toolbar, macOS lays the fade of the scroll views below over it,
/// which takes the clicks.
struct SettingsListTitle: View {
    let section: SettingsSection

    var body: some View {
        Text(section.title)
            .font(.system(size: 15, weight: .semibold))
            .padding(.leading, 20)
            .frame(height: SettingsView.titleBarHeight)
    }
}

/// The list on such a page: a picture, a name and a note for each, chosen
/// with a click or the arrows.
struct SettingsList<Item: Identifiable, Picture: View, Note: View>: View where Item.ID == String {
    let items: [Item]
    @Binding var chosen: String
    let name: (Item) -> String
    /// Runs on Command-Delete.
    var delete: (() -> Void)?
    @ViewBuilder let picture: (Item) -> Picture
    /// Given whether the row is the chosen one.
    @ViewBuilder let note: (Item, Bool) -> Note

    @FocusState private var hasFocus: Bool

    var body: some View {
        ScrollViewReader { scroller in
            ScrollView {
                // Only the rows in sight are made: there can be a hundred themes.
                LazyVStack(spacing: 2) {
                    ForEach(items) { row($0) }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
            .focusable()
            .focused($hasFocus)
            .focusEffectDisabled()
            .onKeyPress(.upArrow) { step(-1) }
            .onKeyPress(.downArrow) { step(1) }
            .onKeyPress(keys: [.delete]) { press in
                guard press.modifiers.contains(.command), let delete else { return .ignored }
                delete()
                return .handled
            }
            .onChange(of: chosen) { scroller.scrollTo(chosen) }
            .onAppear { scroller.scrollTo(chosen) }
        }
    }

    private func row(_ item: Item) -> some View {
        let isChosen = item.id == chosen
        return Button {
            chosen = item.id
            hasFocus = true
        } label: {
            HStack(spacing: 8) {
                picture(item)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name(item)).lineLimit(1)
                    note(item, isChosen)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .frame(height: 42)
            .foregroundStyle(isChosen ? Color.white : Color.primary)
            .background(isChosen ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(name(item))
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .id(item.id)
    }

    private func step(_ offset: Int) -> KeyPress.Result {
        guard let index = items.firstIndex(where: { $0.id == chosen }) else { return .ignored }
        chosen = items[min(max(index + offset, 0), items.count - 1)].id
        return .handled
    }
}

/// A small gray note under a name in the list.
struct SettingsListNote: View {
    let text: String
    let isChosen: Bool

    var body: some View {
        Text(text)
            .font(.caption)
            .lineLimit(1)
            .foregroundStyle(isChosen ? .white.opacity(0.8) : .secondary)
    }
}
