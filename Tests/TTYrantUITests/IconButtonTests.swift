import AppKit
import SwiftUI
import Testing
import TTYrantKit
@testable import TTYrantUI

@MainActor @Suite struct IconButtonTests {
    private func size(_ view: some View) -> NSSize { NSHostingView(rootView: view).fittingSize }

    /// The headers and the toolbars were laid out around these.
    @Test func eachPlaceKeepsItsSize() {
        #expect(size(IconButton(icon: .add, help: "New") {}) == NSSize(width: 24, height: 24))
        #expect(size(IconButton(place: .toolbar, icon: .add, help: "New") {}) == NSSize(width: 28, height: 26))
        #expect(ToolbarButton(icon: .export, help: "Export").intrinsicContentSize == NSSize(width: 24, height: 24))
    }

    /// The button that removes a pull request is taller than its line of text.
    @Test func theRemoveButtonLeavesARowsHeightAlone() {
        func height(_ remove: (() -> Void)?) -> CGFloat {
            let pull = PullRequest(number: 7, title: "Add a cache", url: "https://github.com/o/r/pull/7", state: .open)
            let mark = PullRequestMark(url: pull.url, checks: PullRequestChecks(), trouble: .init())
            return size(PullRequestRow(pull: pull, mark: mark, remove: remove).frame(width: 300)).height
        }
        #expect(height({}) == height(nil))
    }
}
