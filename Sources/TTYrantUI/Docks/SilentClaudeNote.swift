import SwiftUI

/// Says that Claude runs in panes the agent list knows nothing about, and why.
struct SilentClaudeNote: View {
    static let reason = "It may be waiting for an answer before it starts. If not, its hooks may be turned off, by its settings or your organization's."

    /// How many such panes there are.
    let count: Int
    /// Shows the tab of one; nil when there is none but in the tab on show.
    var goToTab: (() -> Void)?
    var dismiss: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(count == 1
                    ? "Claude is running in a pane but not reporting to TTYrant."
                    : "Claude is running in \(count) panes but not reporting to TTYrant.")
                    .foregroundStyle(Color.part(.text))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                PanelHeaderButton(icon: .dismiss, help: "Dismiss", action: dismiss)
            }
            Text(Self.reason)
                .foregroundStyle(Color.part(.secondaryText))
                .fixedSize(horizontal: false, vertical: true)
            if let goToTab {
                Button("Go to Tab", action: goToTab)
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.part(.accent))
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.part(.card)))
    }
}
