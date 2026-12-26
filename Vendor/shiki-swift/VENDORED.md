# shiki-swift, our fork

This began as `Sources/ShikiCore` and `Sources/COniguruma` of
https://github.com/fayazara/shiki-swift at tag `0.1.2` (commit
`05563c884a83611bfb838a1c90550a1e8e576600`), under its MIT license (`LICENSE`).
It reads a text with a TextMate grammar.

## Whose it is

Since 2026-12-26 the Swift here is ours to change, and no longer follows
shiki-swift: it is not updated from there. Its upstream is young and has one
author, and what was found wrong with it (below) is better put right in it
than guarded against from outside.

- **`ShikiCore` is changed where that makes it right.** What it should do is
  what `vscode-textmate` does, which it is a port of: compare with that, not
  with shiki-swift. A fix from shiki-swift is read and brought over by hand,
  if it is wanted.
- **`COniguruma` is not changed, ever.** It stays the Oniguruma that VS Code
  uses, byte for byte, so that a pattern finds here what it finds there.
- **The license texts stay**, with their copyright lines: the MIT license asks
  that of every copy, changed or not.

Only the `GrammarSyntax` target may import `ShikiCore`, so that it can be replaced.

## What it holds

- `ShikiCore` is a port to Swift of `vscode-textmate` 10.0.2 and of parts of
  Shiki 4.4.3, both under the MIT license (`LICENSES/vscode-textmate.txt`,
  `LICENSES/Shiki.txt`).
- `COniguruma` is Oniguruma 6.9.8 (`08d36110c5670c815ad6d6f969e578049d209080`),
  under a 2-clause BSD license (`Sources/COniguruma/LICENSE.txt`), with
  `ShikiOnig.c` and `ShikiOnig.h` of shiki-swift, which follow
  `vscode-oniguruma` 1.7.0 (MIT, `LICENSES/vscode-oniguruma.txt`). Upstream's
  last release was after 6.9.8; this is the one VS Code uses.

## What differs from shiki-swift 0.1.2

- `Package.swift` is our own: those two targets, for macOS. Upstream's other
  libraries (`Shiki` with its grammars and themes, `ShikiUI`, `ShikiDiffs`), its
  tests, scripts and demo app are not here.
- One change to the sources, marked `TTYrant:` where it is, in
  `TextMateTokenizer.swift` (`handleCaptures`, `tokenize`) and
  `TextMateGrammar.swift`: what a capture found is read again with the
  capture's patterns at most 32 deep, and not at all once the line's time
  limit is up. Upstream does it without end. Past either, the text keeps the
  scopes around it. `Tests/GrammarSyntaxTests` has the grammars this is for.

Add to this list with each change, so that it says what is ours.

## What to know before using more of it

Found while it was put in, on 2026-12-26; `GrammarSyntax` guards against each,
and `GrammarSyntaxTests` has a case for each:

- A grammar in which a rule that only lists others is in its own list, by
  whatever way, overflows the stack and ends the process each time it reads
  (`IncludeOnlyRule.collectPatterns`). A grammar that includes itself by its
  own scope name at the top is one of those.
- Without a loop too: it compiles a rule inside a rule by calling itself
  (`RuleFactory.getCompiledRuleID`), so a long chain of rules uses up the
  stack. On 8 MB it gave out between 1,000 and 1,500 rules in a debug build and
  between 4,000 and 5,000 in a release build. The 260 grammars of Shiki go 41
  deep at most.
- A capture with patterns that find the same text again
  (`{"match":"(x)","captures":{"1":{"patterns":[{"include":"$self"}]}}}`) read
  itself until the stack was used up, as it does in `vscode-textmate`. Real
  grammars have such captures and end, because each finds less text, so they
  cannot be refused: this is the one place the sources are changed. Two such
  captures in one pattern double the work at each depth, and the time limit of
  a line was not looked at in there.
- What a line costs grows with how much is open in it: 20,000 opening
  brackets in one line of C took twelve seconds, and 40 lines of 500 each
  fourteen. `GrammarSyntax` gives a line 200 ms and does not read below more
  than 256 things open.
- It decodes a grammar's JSON by calling itself too, before any rule is
  compiled: 250 rules written inside each other ended the process on a stack
  of 512 KB. `GrammarSyntax` does all of it on a thread with 8 MB, after the
  depth is checked with Foundation, which reads JSON 512 deep and so takes 255
  such rules.
- A bad pattern throws only when a line first needs it, not when the grammar
  is added.
- A `Grammar` points weakly to its `TextMateRegistry`: once that is gone,
  includes of other grammars are silently missing.
- It stops the process (`preconditionFailure`) where it finds its own state
  wrong, and does not throw there.
