import AppKit
import Observation
import SwiftUI
import TTYrantKit

/// A row of the Git panel's file list: a file, and which of its changes.
struct GitRow: Hashable {
    var path: String
    var staged: Bool
}

/// What the Git panel shows. The window controller fills it from the git
/// monitor of the active pane's directory.
@MainActor
@Observable
final class GitPanelModel {
    var status: GitStatus?
    /// How many of the window's panes are in each working tree, by its path.
    var paneCounts: [String: Int] = [:]
    /// The working trees being looked at or removed, by path.
    var busyWorktrees: Set<String> = []
    var font = NSFont.systemFont(ofSize: 13)

    /// The file whose change the Diff panel shows, and which of its changes.
    var shown: (path: String, staged: Bool)?
    /// What git said when it refused to stage, unstage or commit.
    var problem: String?
    /// The commit message being written. One per window: it stays when the
    /// panel turns to another repository.
    var message = ""
    /// Whether the commit box says when the message's lines run long.
    var showsMessageGuide = false
    var isCommitting = false
    /// The commit box replaces the last commit instead of adding one.
    var isAmending = false
    var isPushing = false
    var isPulling = false
    var isRebasing = false
    var isFetching = false

    /// The rows picked out, to stage or unstage together. Rows that have
    /// since gone from the list may linger in it and count for nothing.
    var selection: Set<GitRow> = []
    /// Where a Shift-click's range starts: the row clicked last without Shift.
    @ObservationIgnored private var anchor: GitRow?
    /// The row the keyboard is on: the one clicked or moved to last.
    private(set) var cursor: GitRow?

    /// The file rows in the order the panel lists them.
    var rows: [GitRow] {
        guard let status else { return [] }
        return status.conflicts.map { GitRow(path: $0.path, staged: false) }
            + status.stagedFiles.map { GitRow(path: $0.path, staged: true) }
            + status.changedFiles.map { GitRow(path: $0.path, staged: false) }
            + status.untrackedFiles.map { GitRow(path: $0.path, staged: false) }
    }

    /// A click on a row. Plain, it picks that row alone and returns true:
    /// its diff is to be shown. With Command it adds the row or takes it
    /// out; with Shift it picks every row from the last one clicked to it.
    func click(_ row: GitRow, command: Bool, shift: Bool) -> Bool {
        let rows = rows
        if shift, let anchor, let from = rows.firstIndex(of: anchor), let to = rows.firstIndex(of: row) {
            selection = Set(rows[min(from, to)...max(from, to)])
            cursor = row
            return false
        }
        cursor = row
        anchor = row
        if command {
            // Rows that are gone would only be counted by mistake.
            selection.formIntersection(rows)
            if selection.remove(row) == nil { selection.insert(row) }
            return false
        }
        selection = [row]
        return true
    }

    /// An arrow key: the next row up or down becomes the one picked, and is
    /// returned so its diff is shown. With Shift the picked range grows or
    /// shrinks from where it started instead, and nil is returned.
    func move(by offset: Int, extending: Bool) -> GitRow? {
        let rows = rows
        guard !rows.isEmpty else { return nil }
        let index: Int
        if let cursor, let at = rows.firstIndex(of: cursor) {
            index = min(max(at + offset, 0), rows.count - 1)
        } else {
            index = offset > 0 ? 0 : rows.count - 1
        }
        let row = rows[index]
        if extending, let anchor, let from = rows.firstIndex(of: anchor) {
            selection = Set(rows[min(from, index)...max(from, index)])
            cursor = row
            return nil
        }
        _ = click(row, command: false, shift: false)
        return row
    }

    /// The files the keyboard acts on: those picked on the cursor's side.
    var filesAtCursor: (files: [GitFile], staged: Bool)? {
        guard let cursor, rows.contains(cursor) else { return nil }
        return (files(actedOnFrom: cursor), cursor.staged)
    }

    enum Key {
        case up, down, space, delete, escape
    }

    /// A key pressed while the file list has the keyboard. Up and Down pick
    /// the next row and show its diff (with Shift, grow the pick instead);
    /// Space stages or unstages what is picked; Command-Delete discards it;
    /// Escape gives the keyboard back to the terminal. Returns false for a
    /// key it does nothing with.
    func press(_ key: Key, shift: Bool = false, command: Bool = false) -> Bool {
        switch key {
        case .up, .down:
            if let row = move(by: key == .up ? -1 : 1, extending: shift),
                let file = status?.files.first(where: { $0.path == row.path })
            {
                onShowDiff(file, row.staged)
            }
            return true
        case .space:
            guard let (files, staged) = filesAtCursor else { return false }
            selection = []
            staged ? onUnstage(files) : onStage(files)
            return true
        case .delete:
            guard command, let (files, staged) = filesAtCursor, !staged else { return false }
            onDiscard(files)
            return true
        case .escape:
            onReturnKeyboard()
            return true
        }
    }

    /// The files a row's stage or unstage button acts on: the row's own, or
    /// when the row is one of several picked on its side, all of those.
    func files(actedOnFrom row: GitRow) -> [GitFile] {
        guard let status else { return [] }
        let picked = Set(rows).intersection(selection).filter { $0.staged == row.staged }
        let paths = picked.contains(row) && picked.count > 1 ? Set(picked.map(\.path)) : [row.path]
        return status.files.filter { paths.contains($0.path) }
    }

    /// Called with a file, and whether its staged change is meant, when its row is clicked.
    @ObservationIgnored var onShowDiff: (GitFile, Bool) -> Void = { _, _ in }
    @ObservationIgnored var onStage: ([GitFile]) -> Void = { _ in }
    @ObservationIgnored var onUnstage: ([GitFile]) -> Void = { _ in }
    /// Called to throw away files' changes in the working tree, once confirmed.
    @ObservationIgnored var onDiscard: ([GitFile]) -> Void = { _ in }
    /// Called when a row is clicked, to give the file list the keyboard.
    @ObservationIgnored var onTakeKeyboard: () -> Void = {}
    /// Called on Escape in the file list or the commit box, to give the
    /// keyboard back to the active pane.
    @ObservationIgnored var onReturnKeyboard: () -> Void = {}
    /// Called when amending is turned on or off.
    @ObservationIgnored var onAmend: (Bool) -> Void = { _ in }
    @ObservationIgnored var onRefresh: () -> Void = {}
    @ObservationIgnored var onPush: () -> Void = {}
    @ObservationIgnored var onPull: () -> Void = {}
    @ObservationIgnored var onRebase: () -> Void = {}
    /// Called to commit what is staged, with the message as written; it amends
    /// the last commit when `isAmending` is on.
    @ObservationIgnored var onCommit: (String) -> Void = { _ in }
    /// Called with a working tree's path when its row is clicked.
    @ObservationIgnored var onOpenWorktree: (String) -> Void = { _ in }
    /// Called with a working tree to remove, once its work is merged.
    @ObservationIgnored var onRemoveWorktree: (GitWorktree) -> Void = { _ in }
    /// Called by the header's button that puts the panel away.
    @ObservationIgnored var onHide: () -> Void = {}
}

/// The repository the active pane is in: its branch and what has changed.
struct GitPanelView: View {
    let model: GitPanelModel

    /// The panel as an AppKit view, sized by the dock and not by its contents.
    @MainActor
    static func hosted(_ model: GitPanelModel) -> GitPanelHostingView {
        let view = GitPanelHostingView(model: model)
        view.sizingOptions = []
        model.onTakeKeyboard = { [weak view] in
            guard let view, view.window?.firstResponder !== view else { return }
            view.window?.makeFirstResponder(view)
        }
        return view
    }

    private var font: Font { Font(model.font as CTFont) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Git")
                    .font(font.weight(.semibold))
                    .foregroundStyle(Color.part(.text))
                Spacer()
                if model.isFetching {
                    ProgressView().controlSize(.mini).frame(width: 24, height: 24).help("Fetching…")
                } else {
                    PanelHeaderButton(icon: .refresh, help: "Fetch and Refresh", action: model.onRefresh)
                }
                PanelHeaderButton(icon: .subtract, help: "Hide", action: model.onHide)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: 40)

            if let status = model.status {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        GitHeadRow(
                            status: status, isPushing: model.isPushing, isPulling: model.isPulling,
                            isRebasing: model.isRebasing, push: model.onPush, pull: model.onPull,
                            rebase: model.onRebase)
                        if status.worktrees.count > 1 {
                            heading("Worktrees", status.worktrees.count)
                            ForEach(status.worktrees, id: \.path) { worktree in
                                GitWorktreeRow(
                                    worktree: worktree, isCurrent: worktree.path == status.root,
                                    paneCount: model.paneCounts[worktree.path] ?? 0,
                                    isMain: worktree.path == status.worktrees.first?.path,
                                    isBusy: model.busyWorktrees.contains(worktree.path),
                                    open: { model.onOpenWorktree(worktree.path) },
                                    remove: { model.onRemoveWorktree(worktree) })
                            }
                        }
                        if status.files.isEmpty {
                            Text("Nothing to commit")
                                .foregroundStyle(Color.part(.faintText))
                                .padding(.horizontal, 8)
                                .padding(.top, 6)
                        }
                        if let problem = model.problem {
                            Text(problem)
                                .foregroundStyle(GitChange.deleted.color)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                                .padding(.horizontal, 8)
                                .padding(.top, 6)
                        }
                        section("Conflicts", status.conflicts, staged: false, root: status.root)
                        section("Staged", status.stagedFiles, staged: true, root: status.root)
                        section("Changes", status.changedFiles, staged: false, root: status.root)
                        section("Untracked", status.untrackedFiles, staged: false, root: status.root)
                    }
                    .font(font)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                }
                if !status.stagedFiles.isEmpty || !model.message.isEmpty || model.isAmending {
                    GitCommitBox(model: model, staged: status.stagedFiles.count, font: font)
                }
            } else {
                Text("Not a git repository")
                    .font(font)
                    .foregroundStyle(Color.part(.faintText))
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func section(_ title: String, _ files: [GitFile], staged: Bool, root: String) -> some View {
        if !files.isEmpty {
            heading(title, files.count) {
                PanelHeaderButton(
                    icon: staged ? .subtract : .add, help: staged ? "Unstage All" : "Stage All",
                    action: { staged ? model.onUnstage(files) : model.onStage(files) })
            }
            ForEach(files, id: \.path) { file in
                let row = GitRow(path: file.path, staged: staged)
                GitFileRow(
                    file: file, staged: staged, root: root,
                    isShown: model.shown.map { $0.path == file.path && $0.staged == staged } ?? false,
                    isSelected: model.selection.contains(row),
                    count: model.files(actedOnFrom: row).count,
                    show: {
                        model.onTakeKeyboard()
                        let flags = NSEvent.modifierFlags
                        if model.click(row, command: flags.contains(.command), shift: flags.contains(.shift)) {
                            model.onShowDiff(file, staged)
                        }
                    },
                    toggle: {
                        let files = model.files(actedOnFrom: row)
                        model.selection = []
                        staged ? model.onUnstage(files) : model.onStage(files)
                    },
                    discard: staged || file.isConflicted ? nil : { model.onDiscard(model.files(actedOnFrom: row)) })
            }
        }
    }
}

extension GitPanelView {
    private func heading(_ title: String, _ count: Int) -> some View {
        heading(title, count) { EmptyView() }
    }

    private func heading(_ title: String, _ count: Int, @ViewBuilder button: () -> some View) -> some View {
        HStack(spacing: 6) {
            Text(title)
            Text("\(count)").monospacedDigit()
            Spacer()
            button()
        }
        .font(font.weight(.semibold))
        .foregroundStyle(Color.part(.faintText))
        .padding(.leading, 8)
        .padding(.top, 8)
        .frame(height: 30, alignment: .bottomLeading)
        .accessibilityAddTraits(.isHeader)
    }
}

/// One working tree of the repository. A click goes to a pane that is in
/// it, or opens a tab there.
private struct GitWorktreeRow: View {
    let worktree: GitWorktree
    /// Whether the active pane is in this one.
    let isCurrent: Bool
    let paneCount: Int
    /// The main working tree is never removed.
    let isMain: Bool
    let isBusy: Bool
    let open: () -> Void
    let remove: () -> Void
    @State private var isHovered = false

    private var folder: String { (worktree.path as NSString).lastPathComponent }

    var body: some View {
        HStack(spacing: 6) {
            Text(worktree.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
            Text(isBusy ? "checking…" : worktree.isPrunable ? "missing" : folder)
                .lineLimit(1)
                .truncationMode(.head)
                .foregroundStyle(Color.part(.faintText))
            Spacer(minLength: 4)
            if paneCount > 0 {
                Text("\(paneCount)")
                    .monospacedDigit()
                    .fixedSize()
                    .foregroundStyle(Color.part(.faintText))
                    .help(paneCount == 1 ? "1 pane here" : "\(paneCount) panes here")
            }
        }
        .foregroundStyle(Color.part(worktree.isPrunable ? .faintText : .text))
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(
                    isCurrent
                        ? Color.part(.selectedRow)
                        : (isHovered ? Color.part(.rowHover) : Color.clear))
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture(perform: open)
        .help(worktree.path)
        .contextMenu {
            Button(paneCount > 0 ? "Show" : "Open in New Tab", action: open)
                .disabled(worktree.isPrunable)
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: worktree.path)])
            }
            .disabled(worktree.isPrunable)
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(worktree.path, forType: .string)
            }
            if !isMain {
                Divider()
                Button("Remove Worktree…", action: remove)
                    .disabled(isBusy)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
    }
}

/// Where a commit's message is written, under the files: the first line is
/// its subject. Return starts a new line; Command-Return commits.
private struct GitCommitBox: View {
    let model: GitPanelModel
    let staged: Int
    let font: Font

    private var canAmend: Bool { model.status?.canAmendLastCommit ?? false }

    private var canCommit: Bool {
        (model.isAmending ? canAmend : staged > 0) && !model.isCommitting
            && !model.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var title: String {
        if model.isCommitting { return model.isAmending ? "Amending…" : "Committing…" }
        if model.isAmending { return "Amend Last Commit" }
        return staged == 1 ? "Commit 1 File" : "Commit \(staged) Files"
    }

    /// A warning when the message breaks git's habit, else the summary's
    /// length against its limit.
    private var guide: some View {
        let problem = CommitMessageGuide.problem(in: model.message)
        let subject = model.message.prefix { $0 != "\n" }.count
        return Text(problem ?? "Summary \(subject)/\(Appearance.commitSubjectLength)")
            .font(font)
            .monospacedDigit()
            .foregroundStyle(problem == nil ? Color.part(.faintText) : Color.part(.warning))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func commit() {
        guard canCommit else { return }
        model.onCommit(model.message)
    }

    var body: some View {
        VStack(spacing: 6) {
            TextEditor(text: Binding(get: { model.message }, set: { model.message = $0 }))
                .font(font)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 3)
                .padding(.vertical, 5)
                .frame(height: 72)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.part(.card)))
                .overlay(alignment: .topLeading) {
                    if model.message.isEmpty {
                        Text("Commit message")
                            .font(font)
                            .foregroundStyle(Color.part(.faintText))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .allowsHitTesting(false)
                    }
                }
                .disabled(model.isCommitting)
                .onKeyPress(keys: [.return]) { press in
                    guard press.modifiers.contains(.command) else { return .ignored }
                    commit()
                    return .handled
                }
                // Back to the terminal; the message stays for later.
                .onKeyPress(.escape) {
                    model.onReturnKeyboard()
                    return .handled
                }
                // Shift-Tab goes back up to the file list. AppKit may report it as
                // Tab with Shift held or as the back-tab character.
                .onKeyPress(keys: [.tab, KeyEquivalent("\u{19}")]) { press in
                    guard press.modifiers.contains(.shift) || press.key == KeyEquivalent("\u{19}") else { return .ignored }
                    model.onTakeKeyboard()
                    return .handled
                }
            if model.showsMessageGuide, !model.message.isEmpty {
                guide
            }
            Toggle("Amend last commit", isOn: Binding(get: { model.isAmending }, set: { model.onAmend($0) }))
                .toggleStyle(.checkbox)
                .font(font)
                .foregroundStyle(Color.part(canAmend ? .text : .faintText))
                .frame(maxWidth: .infinity, alignment: .leading)
                .disabled(model.isCommitting || (!canAmend && !model.isAmending))
                .help(canAmend ? "Replace the last commit: new message, plus what is staged" : "The last commit is pushed already, or there is none")
            Button(action: commit) {
                Text(title)
                    .font(font.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: 26)
                    .foregroundStyle(Color.part(canCommit ? .text : .faintText))
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(canCommit ? Color.part(.accent).opacity(0.6) : Color.part(.card)))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canCommit)
            .help(model.isAmending ? "Amend the last commit (Command-Return)" : "Commit what is staged (Command-Return)")
        }
        .padding(8)
    }
}

/// A button in a panel's header.
struct PanelHeaderButton: View {
    let icon: Icon
    let help: String
    /// How far the icon is turned.
    var angle = Angle.zero
    /// Whether what it switches is on: drawn in the accent color then.
    var isOn = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            IconView(icon)
                .rotationEffect(angle)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isOn ? Color.part(.accent) : Color.part(.text))
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// Where HEAD is, how far it is from its upstream, and the button that
/// pushes it there, or publishes it when it has none.
private struct GitHeadRow: View {
    let status: GitStatus
    let isPushing: Bool
    let isPulling: Bool
    let isRebasing: Bool
    let push: () -> Void
    let pull: () -> Void
    let rebase: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            IconView(.branch)
                .help("Branch")
                .foregroundStyle(Color.part(.secondaryText))
            Text(status.headName)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(Color.part(.text))
            Spacer(minLength: 4)
            if isPushing {
                ProgressView().controlSize(.mini).help("Pushing…")
            } else if status.branch != nil {
                pushButton
            }
            if isPulling {
                ProgressView().controlSize(.mini).help("Pulling…")
            } else if status.branch != nil, status.upstream != nil, !status.upstreamIsRebasedAway {
                // A rebased branch has nothing to pull: what the upstream
                // has, it already holds.
                pullButton
            }
            if isRebasing {
                ProgressView().controlSize(.mini).help("Rebasing…")
            } else if let base = status.base, status.behindBase > 0 {
                rebaseButton(base)
            }
            if status.stashes > 0 { count(.archive, status.stashes, status.stashes == 1 ? "stash" : "stashes") }
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
        .help(status.root)
    }

    /// Always there on a branch, so the row does not shift as the count comes
    /// and goes; dim and inert with nothing to push.
    @ViewBuilder private var pushButton: some View {
        if let upstream = status.upstream, status.upstreamIsRebasedAway {
            Button(action: push) {
                HStack(spacing: 3) {
                    IconView(.arrowUp, size: 14)
                    Text("Force Push")
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.part(.warning))
            .help("Push the rebased branch over \(upstream), if nobody else has pushed to it")
        } else if let upstream = status.upstream {
            let ahead = status.ahead
            Button(action: push) {
                HStack(spacing: 2) {
                    IconView(.arrowUp, size: 14)
                    if ahead > 0 { Text("\(ahead)").monospacedDigit() }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.part(ahead > 0 ? .text : .faintText))
            .disabled(ahead == 0)
            .help(ahead > 0 ? "Push \(ahead) to \(upstream)" : "Nothing to push to \(upstream)")
            .accessibilityLabel(ahead > 0 ? "Push \(ahead) to \(upstream)" : "Nothing to push")
        } else {
            Button(action: push) {
                HStack(spacing: 3) {
                    IconView(.arrowUp, size: 14)
                    Text("Publish")
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.part(.text))
            .help("Push this branch and track it")
        }
    }

    /// Shown only while the main branch has commits this one does not.
    private func rebaseButton(_ base: String) -> some View {
        let behind = status.behindBase
        let name = base.split(separator: "/").dropFirst().joined(separator: "/")
        return Button(action: rebase) {
            HStack(spacing: 2) {
                IconView(.branch, size: 14)
                Text("\(name) \(behind)").monospacedDigit()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.part(.text))
        .help("Rebase onto \(base), \(behind) \(behind == 1 ? "commit" : "commits") ahead of this branch")
        .accessibilityLabel("Rebase onto \(base)")
    }

    /// There whenever the branch has an upstream, and live even at 0: the
    /// count is only as fresh as the last fetch, and a pull fetches first.
    @ViewBuilder private var pullButton: some View {
        let upstream = status.upstream ?? "upstream"
        let behind = status.behind
        Button(action: pull) {
            HStack(spacing: 2) {
                IconView(.arrowDown, size: 14)
                if behind > 0 { Text("\(behind)").monospacedDigit() }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.part(behind > 0 ? .text : .faintText))
        .help(behind > 0 ? "Pull \(behind) from \(upstream)" : "Fetch and pull from \(upstream)")
        .accessibilityLabel(behind > 0 ? "Pull \(behind) from \(upstream)" : "Fetch and pull")
    }

    private func count(_ icon: Icon, _ number: Int, _ meaning: String) -> some View {
        HStack(spacing: 2) {
            IconView(icon, size: 14)
            Text("\(number)").monospacedDigit()
        }
        .foregroundStyle(Color.part(.secondaryText))
        .help("\(number) \(meaning)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(number) \(meaning)")
    }
}

private struct GitFileRow: View {
    let file: GitFile
    /// Whether the row stands for the file's change in the index.
    let staged: Bool
    let root: String
    var isShown = false
    /// Picked out, alone or with others, for the button to act on.
    var isSelected = false
    /// How many files the button acts on: more than one on a row picked
    /// with others.
    var count = 1
    var show: () -> Void = {}
    /// Stages the file's change, or unstages it.
    var toggle: () -> Void = {}
    /// Throws away the change in the working tree; nil where there is none to throw away.
    var discard: (() -> Void)?
    @State private var isHovered = false

    private var change: GitChange {
        if file.isConflicted { return .conflicted }
        return (staged ? file.staged : file.unstaged) ?? .modified
    }

    private var action: String {
        let verb = staged ? "Unstage" : "Stage"
        return count > 1 ? "\(verb) \(count) Files" : verb
    }

    private var lines: GitLines? { staged ? file.stagedLines : file.unstagedLines }
    private var name: String { (file.path as NSString).lastPathComponent }
    private var folder: String { (file.path as NSString).deletingLastPathComponent }
    private var url: URL { URL(fileURLWithPath: root).appendingPathComponent(file.path) }

    var body: some View {
        HStack(spacing: 6) {
            Text(String(change.rawValue))
                .fontWeight(.semibold)
                .foregroundStyle(change.color)
                .frame(width: 12)
                .accessibilityLabel(change.meaning)
            Text(name)
                .lineLimit(1)
                .truncationMode(.middle)
                .strikethrough(change == .deleted)
                .layoutPriority(1)
            if !folder.isEmpty {
                Text(folder)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .foregroundStyle(Color.part(.faintText))
            }
            Spacer(minLength: 4)
            if let added = lines?.added, added > 0 {
                Text("+\(added)").monospacedDigit().fixedSize().foregroundStyle(GitChange.added.color)
            }
            if let deleted = lines?.deleted, deleted > 0 {
                Text("−\(deleted)").monospacedDigit().fixedSize().foregroundStyle(GitChange.deleted.color)
            }
            // Always there, so that it can be found; brighter under the pointer.
            Button(action: toggle) {
                IconView(staged ? .subtract : .add, size: 14)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.part(isHovered ? .text : .faintText))
            .help(action)
        }
        .foregroundStyle(Color.part(.text))
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(
                    isShown || isSelected
                        ? Color.part(.selectedRow).opacity(isShown ? 1 : 0.6)
                        : (isHovered ? Color.part(.rowHover) : Color.clear))
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture(perform: show)
        .help(file.originalPath.map { "\($0) → \(file.path)" } ?? file.path)
        .contextMenu {
            Button(action, action: toggle)
            if let discard {
                let what = count > 1 ? "\(count) Files" : file.isUntracked ? "File" : "Changes"
                Button(file.isUntracked && count == 1 ? "Move to Trash…" : "Discard \(what)…", action: discard)
            }
            Divider()
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                .disabled(change == .deleted)
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.path, forType: .string)
            }
        }
    }
}

extension GitChange {
    /// Soft colors that sit on the terminal's dark background.
    @MainActor var color: Color {
        switch self {
        case .added: Color.part(.added)
        case .deleted: Color.part(.deleted)
        case .modified, .typeChanged: Color.part(.modified)
        case .renamed, .copied: Color.part(.renamed)
        case .conflicted: Color.part(.warning)
        case .untracked: Color.part(.secondaryText)
        }
    }

    fileprivate var meaning: String {
        switch self {
        case .added: "Added"
        case .deleted: "Deleted"
        case .modified: "Modified"
        case .typeChanged: "Type changed"
        case .renamed: "Renamed"
        case .copied: "Copied"
        case .conflicted: "Conflicted"
        case .untracked: "Untracked"
        }
    }
}

/// The Git panel's view in AppKit. Once a row is clicked it holds the keyboard
/// for the file list, until something else is clicked: asked for by AppKit
/// once, not kept by SwiftUI, which would take it back from the terminal on
/// every refresh. A text field in the panel takes its own keys first.
final class GitPanelHostingView: NSHostingView<GitPanelView> {
    private let model: GitPanelModel

    init(model: GitPanelModel) {
        self.model = model
        super.init(rootView: GitPanelView(model: model))
    }

    @available(*, unavailable)
    required init(rootView: GitPanelView) { fatalError("init(rootView:) is not used") }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var acceptsFirstResponder: Bool { true }

    /// Command-Delete is also Delete Line's shortcut, which the menu would take
    /// first; while the list has the keyboard it discards instead.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if window?.firstResponder === self, flags == .command, [51, 117].contains(event.keyCode),
            model.press(.delete, command: true)
        {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key: GitPanelModel.Key? =
            switch event.keyCode {
            case 126: .up
            case 125: .down
            case 49: .space
            case 51, 117: .delete
            case 53: .escape
            default: nil
            }
        if let key, model.press(key, shift: flags.contains(.shift), command: flags.contains(.command)) { return }
        super.keyDown(with: event)
    }
}
