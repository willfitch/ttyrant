import SwiftUI
import TTYrantKit

/// What the Agents panel shows of each agent, and when it marks one due a /clear.
struct AgentsPane: View {
    let store: AppearanceStore
    let openFile: (URL) -> Void

    private var appearance: Appearance { store.appearance }

    private var marksClear: Binding<Bool> {
        Binding(
            get: { appearance.agentClearPercent > 0 },
            set: { on in store.edit { $0.agentClearPercent = on ? Appearance.defaultAgentClearPercent : 0 } })
    }

    var body: some View {
        SettingsPage(section: .agents) {
            AppearanceProblems(problems: store.problems)
            activity
            context
            pullRequests
            AppearanceFileButtons(store: store, openFile: openFile, defaults: \.withDefaultAgents)
        }
    }

    private var activity: some View {
        Section("Activity and Review") {
            LabeledContent("Lines of activity") {
                Stepper(value: store.setting(\.agentActivityLines), in: Appearance.agentActivityLinesRange) {
                    Text("\(appearance.agentActivityLines)").monospacedDigit()
                }
            }
            Toggle("Show how many turns are left to review", isOn: store.setting(\.agentShowsReviewCount))
            Toggle("Submit review comments when sending them to Claude", isOn: store.setting(\.agentSubmitsReview))
        }
    }

    private var pullRequests: some View {
        Section {
            Toggle("Notify Claude when a pull request updates (Experimental)", isOn: store.setting(\.agentTellsPullRequestNews))
        } header: {
            Text("Pull Requests")
        } footer: {
            Text("An idle session is woken once each time a pull request it opened is merged, closed, fails its checks or is taken out of the merge queue. Each time uses tokens. It needs Claude Code 2.1.335 or later, and a sign-in to GitHub on the Accounts page or with the GitHub CLI. It works for sessions started after this version of TTYrant was installed, from the end of their next turn.")
        }
    }

    /// The compactions that mark an agent, in words.
    private var compactions: String {
        switch appearance.agentClearCompactions {
        case 0: "Off"
        case 1: "Once"
        case let count: "\(count) times"
        }
    }

    private var context: some View {
        Section {
            Toggle("Mark an agent that is due a /clear", isOn: marksClear)
            if appearance.agentClearPercent > 0 {
                Picker("Go by", selection: store.setting(\.agentClearByTokens)) {
                    Text("Share of the window").tag(false)
                    Text("Tokens held").tag(true)
                }
                if appearance.agentClearByTokens {
                    LabeledContent("When its context holds") {
                        Stepper(value: store.setting(\.agentClearTokens), in: Appearance.agentClearTokensRange, step: 10_000) {
                            Text("\(appearance.agentClearTokens / 1000)k tokens").monospacedDigit()
                        }
                    }
                } else {
                    LabeledContent("When its context is") {
                        Stepper(value: store.setting(\.agentClearPercent), in: Appearance.agentClearPercentRange, step: 5) {
                            Text("\(Int(appearance.agentClearPercent))% full").monospacedDigit()
                        }
                    }
                }
                LabeledContent("Or when it was compacted") {
                    Stepper(value: store.setting(\.agentClearCompactions), in: Appearance.agentClearCompactionsRange) {
                        Text(compactions).monospacedDigit()
                    }
                }
                Toggle("Show each agent's usage as a bar", isOn: store.setting(\.agentUsageBar))
                Toggle("Draw the selected agent's usage around the terminals", isOn: store.setting(\.agentUsageBorder))
                if appearance.agentUsageBorder {
                    LabeledContent("Line width") {
                        Stepper(value: store.setting(\.agentUsageBorderWidth), in: Appearance.agentUsageBorderWidthRange, step: 0.25) {
                            // Always two decimals, in a set width: the buttons stay put.
                            Text(String(format: "%.2f pt", appearance.agentUsageBorderWidth))
                                .monospacedDigit()
                                .frame(width: 56, alignment: .trailing)
                        }
                    }
                }
            }
        } header: {
            Text("Context")
        } footer: {
            Text("A session near the end of its context works worse and costs more. Compacting makes room, but keeps only a summary, so detail is lost each time. The mark is a hint; nothing is cleared for you. A count of tokens means the same on every window size.")
        }
    }
}
