# SwiftTerm, vendored

This is `Sources/SwiftTerm` from https://github.com/migueldeicaza/SwiftTerm at
tag `v1.99.6` (commit `2ac12e98beadedc67cd56e622285a38f369075b8`), under its MIT
license (`LICENSE`). It is copied here because TTYrant needs changes that
upstream has no public API for.

## What differs from upstream

- `Package.swift` is our own: the library target only, for macOS, with no
  dependencies. Upstream's build tool plugin is gone; the two files it
  generates are checked in under `Sources/SwiftTerm/Generated`.
- A block cursor can be drawn as an outline while the terminal has focus:
  `TerminalView.caretDrawsHollowBlock`. Upstream draws the outline only for a
  terminal without focus.
- The cursor style a program gets back on a cursor reset can be changed after
  the terminal is created: `TerminalView.setDefaultCursorStyle(_:)`, backed by
  `Terminal.defaultCursorStyle`. Upstream fixes it at creation.
- Bold text can be drawn in the regular font: `TerminalView.usesBoldFont`.
  Upstream has no such switch on the Mac.
- The view says whether the program has kitty keyboard reporting on:
  `TerminalView.kittyKeyboardActive`. Upstream keeps the terminal's flags
  internal to the view.
- A delegate that handles some links itself can give the rest to the
  default handling: `TerminalView.requestOpenLinkWithCheckedURL(_:delegate:)`
  is public. Upstream keeps it internal.
- The view can step between shell prompts by their OSC 133 marks:
  `TerminalView.ttyrantScrollToPrompt(forward:)`, in
  `Mac/TTYrantPrompts.swift`. Upstream marks the prompt rows but has no way
  to scroll to them.
- The buffer's text can be read from any thread without touching the
  selection, a match in it selected later, and the scrollback resized with
  the view kept right: `TerminalView.ttyrantRowReader()`,
  `ttyrantReveal(line:row:offset:length:)`, `ttyrantSetScrollback(_:)` and
  `ttyrantScrollbackCount`, in
  `Mac/TTYrantSearch.swift`, with small openings in
  `Apple/TerminalRenderOwner.swift` and `SearchEngine.swift`. Upstream's
  `SearchEngine.findAll` is internal and holds the lock for the whole buffer.
- A subclass can see each key: `TerminalView.keyDown(with:)` is open. Upstream
  only has it public.
- The built-in find bar can be used by views that are not terminals:
  `TerminalView.ttyrantFindBar(options:)`, in `Mac/MacFindBarView.swift`.
  Upstream keeps the bar internal.
- Making the scrollback smaller leaves the saved cursor's row alone and counts
  the dropped lines as trimmed (`Buffer.changeHistorySize`). Upstream moves
  the saved cursor up, so leaving a full-screen program put it on the wrong row.
- Clearing the scrollback frees its lines (`CircularBufferLineList.trimStart`).
  Upstream keeps them in memory until new output takes their places.
- The scrollback can be without a limit (`TerminalOptions.unlimitedScrollback`,
  `CircularBufferLineList.isUnlimited`): the list doubles its slots when it is
  full, and clearing it gives them back. Upstream needs a number, and takes
  none to mean no scrollback. The scans for unused styles and links, which read
  the whole history, are spaced out by its length.
- Find skips plain ASCII lines that can't have the term without making their
  text (`TTYrantQuickFind.swift`). Upstream takes 5 seconds for a million lines.
- The main screen's text can be read with its colors, bit by bit while the
  terminal works: `TerminalView.ttyrantHistoryReader()` and
  `ttyrantTranscript(maxLines:beforePrompt:)`, in `Mac/TTYrantHistory.swift`.
  `Buffer.ttyrantEpoch` says when the rows read before have changed.
- A sideways swipe reaches a program that asked for the mouse, as wheel left and
  right, with each gesture held to one axis (`Mac/TTYrantWheelAxis.swift`).
  Upstream ignores sideways travel on the Mac.
- A context menu can read the line under the pointer and select a part of it:
  `TerminalView.ttyrantLine(at:)`, `ttyrantSelect(_:of:)`,
  `ttyrantPromptWithOutput(at:)`, `ttyrantOutput(ofPrompt:)` and
  `ttyrantReportsClicks`, in `Mac/TTYrantContextMenu.swift`, with
  `SelectionService.logicalLineCells` no longer private. Upstream has no
  context menu on the Mac.

Every changed line in the sources is marked with a `TTYrant:` comment, so
`grep -rn "TTYrant:" Sources` lists the whole patch.

## Updating

Copy the new `Sources/SwiftTerm` over this one, regenerate the two files in
`Generated` (build upstream once and take them from its plugin output), and
apply the marked changes again.
