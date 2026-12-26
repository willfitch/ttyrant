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
- **Nine files are gone**, which `GrammarSyntax` never called: Shiki's
  themes, ANSI, notations and themed tokens (`ShikiAnsi`, `ShikiJSONValue`,
  `ShikiLineSplitting`, `ShikiMultiThemeTokens`, `ShikiNotation`, `ShikiTheme`,
  `ShikiThemeColorReplacements`, `ShikiThemeVariantStyles`, `ShikiTokens`),
  and with them the entry points of `TextMateTheme.swift` that took a Shiki
  theme. 9,651 lines of Swift became 6,595. The registry still wants a theme,
  so the TextMate one stays.

The changes to what is left are marked `TTYrant:` where they are:

- **A capture is read again 32 deep at most**, and not at all once the line's
  time limit is up (`handleCaptures` and `tokenize` in
  `TextMateTokenizer.swift`, `Grammar`). Upstream does it without end. Past
  either, the text keeps the scopes around it.
- **A rule that only lists others, in its own list, is an error**
  (`TextMateRuleError.includeLoop`), and so are such rules more than 64 in
  each other (`.listsTooDeep`): `IncludeOnlyRule.collectPatterns` keeps the
  way down to it in `RegExpSourceList.openLists`.
- **A rule that goes into more than 5,000 lists is an error**
  (`.listsTooWide`), counted in `RegExpSourceList.listsFollowed`. A rule in
  two lists is gone into twice, so rules that each list the next one twice
  cost 2 to the power of how many there are: with 22 the first line read
  took ten seconds, inside one compile, where a line's time is not looked
  at. Shiki's grammars go into 139 at most, for 500 patterns at most
  (`Grammar.mostListsFollowed`, `Grammar.widestList`).
- **Rules more than 400 in each other are an error** (`.rulesTooDeep`):
  `RuleFactory.getCompiledRuleID` counts how deep it is, leaves a rule past
  that empty, and says so in `isTooDeep`. `Grammar.deepestRulesInside` is how
  deep a grammar went.
- **`Grammar.prepareForTokenization` throws** for those four, each time it is
  called, having compiled every rule and gone down every list once. That
  costs the rules times 5,000 at the very most. So does
  `stateForTokenizingLine`, which calls it.
- **Where the tokenizer found its own state wrong it throws**
  (`TextMateStateError.broken`, nine places in `TextMateTokenizer.swift`), as
  do `Grammar.getRule` and `StateStackImpl.getRule` for a rule that is not
  there, and two places in `TextMateRules.swift` for a pattern list that is
  not there. Each ended the process before.

Add to this list with each change, so that it says what is ours.

## What `GrammarSyntax` still does about it

`GrammarSyntaxTests` has a case for each of these and of the changes above:

- **It loads a grammar on a thread with 8 MB.** The library decodes the JSON
  and compiles a rule inside a rule by calling itself: 250 rules written
  inside each other ended the process on a stack of 512 KB. Foundation
  refuses JSON over 512 deep, which is 255 such rules. Compiling gave out
  between 1,000 and 1,500 rules in a debug build on 8 MB, and between 4,000
  and 5,000 in a release build; the limit of 400 is well under that. The 260
  grammars of Shiki go 41 deep at most.
- **It tries every pattern when the grammar is loaded.** The library compiles
  one only when a line first needs it, and throws then.
- **It gives a line 200 ms, and does not read below more than 256 things
  open.** What a line costs grows with how much is open in it: 20,000 opening
  brackets in one line of C took twelve seconds, and 40 lines of 500 each
  fourteen.
- **It leaves a line plain when the library throws.**

## What to know before using more of it

- **A search does not throw.** Whatever goes wrong in Oniguruma comes back as
  nothing found (`shiki_onig_scanner_find_next`), as in `vscode-oniguruma`.
- **A pattern that backtracks without end costs about 0.1 s each time it is
  searched with**, and then finds nothing: Oniguruma gives up after ten
  million tries (`DEFAULT_RETRY_LIMIT_IN_MATCH`). `(a+)+b` on thirty letters
  is one. Nothing guards against a grammar with such a pattern but the 200 ms
  of a line, which is looked at between two searches: every line of the text
  would take its 0.1 s or more.
- **A `Grammar` points weakly to its `TextMateRegistry`:** once that is gone,
  includes of other grammars are silently missing.
- **Five places still end the process** (`preconditionFailure`): the three
  methods of `Rule` that a subclass has to have, `createCaptureRule` if the
  registry gave back another type of rule, and
  `StateStackImpl.withContentNameScopesList` on a root state. None is in a
  function that throws, and none was reached by any grammar tried.
- **Two grammars in one registry were never tried.** The check for lists in a
  loop runs when a grammar is first prepared: a grammar added later can close
  a loop through one that was already prepared.
