# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.3.0] - 2026-12-29

### Breaking

- Fields that hold a type's own state, for no one to write, changed. `Tags.locals` is retyped: its value has `reference` and `value` beside `query`, `scope`, `definition` and `inherits`. `QueryCursor.borrows` is new, with a default. `Language.library`, also reached as `ts.Language.library`, is retyped: the package's own library type, not `std.DynLib`. The `regex` crate and Vim patterns that `Query.patterns` and `Tags.patterns` hold compiled have no `ignore_case`, and classes of another shape.
- `Language.LoadError`, and with it `Language.load` and `ts.Language.LoadError`, has two errors more, `error.BadPathName` and `error.NotDynamicLibrary`: a `switch` over it names them.
- `c.ts_lookahead_iterator_current_symbol_name` returns null where the runtime does, before the first symbol and past the last: its result is optional.
- `Encoding` is a union, not an enum, for an encoding of the caller's: its members `Encoding.utf8`, `Encoding.utf16le` and `Encoding.utf16be` are written as before and have no value, and `Encoding.custom` is new. `ts.Encoding`, its tag and the type of `Input.Reader.encoding` change with it, and `Encoding.toC` gives `.Custom` for the new one. A `switch` over an `Encoding` has an arm for `.custom`, and two of them are compared with `std.meta.eql`: `==` compares one with a member's name.

### Added

- `TreeCursor.children`, `TreeCursor.namedChildren`, `TreeCursor.childrenByFieldId` and `TreeCursor.childrenByFieldName`: a node's children as an iterator (`Children`), in one walk over them.
- `Highlights`, `HighlightCursor` and what they take and give (`HighlightEvent`, `HighlightEvents`, `HighlightOptions`, `HighlightsOptions`, `HighlightResolver`): where a document's highlights start and end, over any number of layers in one pass, pulled by the caller and resumed after a deadline. `docs/design.md` says where they differ from the `tree-sitter-highlight` crate's.
- `Layer.alone`: one tree as the only layer of its text.
- `QueryCursor.initBeside`: a cursor that shares another's memory for predicates.
- `Captures.remove`, on what `QueryCursor.captures` returns: the captures a match has still to give are not given.
- `Position.edit` and `Range.edit`: move a position or a range a program keeps with an edit of the text.
- `Node.id`: a number that tells a node from every other of its tree.
- `Language.lookaheads` and `LookaheadIterator`: the symbols that can come next in a parse state.
- `ts.unicode`, a value of the new `Unicode`, and `unicode` in the options of `Query.init`, `Tags.init`, `Highlights.init` and `Layers.init`: with it `match?` and `strip!` patterns have the `regex` crate's Unicode classes, word boundaries, `\p{...}` and case folding, from xenoglyph's tables. A program that does not name it links none of them, and its patterns stay ASCII.
- `match?` patterns take negated classes inside brackets: `[\W_]`, `[[:^alpha:]]`.
- `Parser.setLogger` and `Logger`: the runtime's log of a parse, a line for each step of the parser and the lexer.
- `Parser.printDotGraphs`, `Parser.stopDotGraphs` and `Tree.printDotGraph`: a parse's steps, or a tree, as DOT graphs in a file open for writing. `writes_dot_graphs` is false on WebAssembly, where naming them is a compile error.
- `Language.load` on Windows: a grammar built as a DLL is opened by its path, or by name where the system looks for libraries. `Language.loadable` is true there.
- `Encoding.of`, `Encoding.Custom` and `Character`: text in any encoding, read by a function of the caller's that decodes one character. The parser, points, predicates, tags and injections all read the text with it. `Encoding.read`, `Encoding.next`, `Encoding.whole` and `Encoding.unitLen` read a character, and count, in any encoding.

### Changed

- `Language.load` refuses a path with a NUL in it with `error.BadPathName`, where the system read it up to there.
- `eq?`, `any-of?`, `lua-match?` and `contains?` read a UTF-16 surrogate without its other half as U+FFFD, as `match?` and `Tags.docText` do: `lua-match?` and `contains?` read a node's text past it.
- `QueryCursor.captures` gives the capture of a wildcard at a pattern's root, `(_ (number)) @a`, at its place in the text, before every capture that starts after it.
- Pins aegis 0.7.0 and xenoglyph 0.8.0.

## [0.2.2] - 2026-12-27

### Changed

- The vendored runtime is tree-sitter 0.27.3 (`runtime_version`). A text with characters its grammar does not know can parse to another tree with errors: each such character skipped costs what any skipped token does.
- Every name a module exports has a doc comment.

### Fixed

- `Node.hasError` is true for an error node without children, as for the character `!` in JSON, where it was false.
- `TreeCursor.gotoPreviousSibling` walks back over every sibling, where it stopped at the 256th child of a node, the 512th and so on.
- `TreeCursor.descendantIndex` is right after `TreeCursor.gotoPreviousSibling`.
- `Node.firstNamedChildForByte` finds a named child that comes after an anonymous one with children of its own, where it could return null.
- `Language.symbolForName` finds a symbol by its whole name alone: a beginning of `ERROR`, the empty name too, was taken for the error symbol. A query with `(ERR)` compiled as `(ERROR)` by that mistake and is refused with `error.NodeType` now: write `(ERROR)`.
- `Language.symbolForName` and `Language.fieldId` return null for a name with a NUL in it, where they read past the end of a shorter name.
- `Tree.changedRanges` leaves out no change inside a node that keeps its kind, start and size.
- A text parsed again after an edit has the tree a fresh parse gives in more cases: at a keyword or a reserved word, at a missing token, around comments and heredocs, at the end of the text, and with an external scanner.

## [0.2.1] - 2026-12-26

### Fixed

- A query with a capture, `+`, `*` or `?` after a group or an alternation that holds predicates alone, as `((#set! x)) @a`, is refused with `error.Syntax` at that suffix.
- `+` after what can be left out, as `((number)?)+` or `[_*]+`, matches as `*` does, and compiling and matching such a query end.
- A predicate directly in an alternation, as `[(number) (#set! x)]`, holds for the pattern and is no branch of its own, which matched at every node.

## [0.2.0] - 2026-12-25

### Breaking

- `Language.symbolType` returns null for a symbol the grammar does not have, as `Language.symbolName` does, where it read past the grammar's table.
- A `QueryCursor` range that ends at 0 or before it starts matches nothing, in all four setters, where an end of 0 was no end and an inverted range left the one before it: from 0 to the largest `u32` lifts a range.
- `Input.copy` and `Input.chunks` take a `Position`, a byte with its point, where they took a byte: `Range.start` gives a range's, and `Position.after` the one past text read.
- `Layers.edited` is gone: `Layers.edit` moves the layers' ranges itself, and `Layers.update` has none to read back.
- `version` is the string it was, read from a build option of another name.

### Added

- `Query.predicates` gives the predicates the query options' `passthrough` names, each with its arguments (`Predicate`).
- `QueryCursor.setDeadline` moves the deadline of the iteration under way.

### Changed

- Pins aegis 0.6.0.

### Fixed

- A program that uses ztreesitter beside another package whose generated options hold the same version and flags builds: Zig refused the one file both made.
- Several `Layers.edit` calls before an `update` each count where the ones before left the text: the layer an edit is in is parsed again, and the ranges `update` returns are in the text it was given. `Layers.all` gives ranges moved with each edit.
- `Layers.update` costs time in proportion to the layers, not to their square: each layer finds its own children, those outside the wanted range are not queried unless their language combines injections, and layers that go are removed in one pass.
- `Tags.collect` finds the scopes around a name under `(#is-not? local)` by search, and its definitions by name, where each name went through every scope of the file.
- An injection over a node less its named children costs time in proportion to the children, not to their square.
- In Neovim's dialect `match?` takes a node's text as one line, as Vim takes a string: `^` and `$` hold at the text's ends alone, not at each line's, and `.` takes a newline.
- `offset!` counts its columns in code units, so an injection in UTF-16 text starts and ends where the same one in UTF-8 does, and one too large for any column leaves the node's own range.
- An injection whose `offset!` is malformed is parsed over its node's own range.
- Several `gsub!` directives on one `@injection.language` each read what the one before left, and `Layers.update` canceled in one returns `error.Canceled`.
- In tree-sitter's dialect `eq?` and `not-eq?` of two captures compare their nodes pair by pair and need as many of each, as the Rust binding does, and their `any-` forms need one pair.
- `match?` reads a UTF-16 node whole, however long, a surrogate without its other half as U+FFFD, where it read what fit 16 KB and stopped at such a surrogate.
- `Input.Reader.read` is given the point of `byte` for every read, a predicate's, a tag's and an injection's too, so a reader may find text by it alone.
- A `match?` or `strip!` pattern compiles or is refused in bounded time and stack: an empty group repeated any number of times is the empty text, and groups and repetitions nest at most 250 deep, as in the `regex` crate.
- `match?` reads the characters that follow a byte that is not UTF-8, as `strip!` does.
- `match?` and `strip!` patterns mean what their syntax says or are refused with `error.InvalidPattern`. Vim's: `\s` is a space or a tab, `\v` is taken anywhere, a backslash in a collection escapes only what Vim says it does, and `\_`, `\f`, `[[=a=]]`, `[[.a.]]` and `[[:word:]]` are refused. The regex crate's: a `+` after a repetition repeats it, `\<` and `\>` are word boundaries, a class opens with literal dashes, and nested classes, `&&`, `--` and `~~` in a class, `\b{start}` and its like, and `[\e]` are refused.
- `Query.init` frees everything it took when it returns `error.OutOfMemory`.
- A name in the query options' `passthrough` is neither evaluated nor refused, one the dialect knows (`match?`) too.
- A query iteration stopped by `error.Paused` or `error.Canceled` goes on from where it stopped, matches in progress kept, and then ends: the runtime no longer discards them when its progress callback stops it (`libs/tree-sitter.patch`).
- `Parser.parse` and `Parser.parseSlice` parse afresh when the old tree is of another language than the parser's.
- `Tags.init` refuses a pattern whose second `strip!` does not compile with `error.InvalidPattern`, and frees the first one's program once.
- `QueryDiagnostic.predicate` is a slice of the source given to `Query.initDiagnostic`, valid as long as that source.
- A UTF-16 text may start at any address: the lexer read its characters as 16-bit words, which at an odd one is undefined behaviour.
- A UTF-16 surrogate pair cut in two by the end of an `Input.Reader` slice is one character, where the parser read its halves as two.

## [0.1.1] - 2026-12-20

### Changed

- Development on preflight 0.23.1, the workflow generated for it; `site` in ci/preflight.json says what the package
  is in a release's `site.json`.
- Pins aegis 0.5.1.

## [0.1.0] - 2026-12-20

### Added

- State the stability policy in the README: 0.x, tracking Zig 0.17.x; a breaking change only in a minor release, with its CHANGELOG entry; a patch release never breaks.
- Vendor the tree-sitter 0.27.1 runtime and build it with `zig build`.
- Fix tree-sitter's query parser: a field before a predicate is a syntax error, where upstream wrote one step past the query's steps (`libs/tree-sitter.patch`, UPSTREAM.md).
- Give the runtime a `strncmp` that reads no byte past its bound (`src/strncmp.c`, through `-Dstrncmp=ztreesitter_strncmp`): Zig 0.17's own, which every musl target links, reads byte n (byte 0 at n = 0), and the runtime compares strings a length bounds and no NUL ends, so a query on riscv64 faulted in `ts_language_symbol_for_name` (scheduled run 44079310151). It goes when the pinned Zig's `strncmp` stops at n.
- Pin aegis 0.5.0, with development on preflight 0.21.0 and shakedown 0.8.0: one aegis, where the hardened jobs held two (`file exists in modules 'aegis' and 'aegis0'`). The catalogue tool's tests take aegis in their own target and mode, the one the hardened run's quarantine (shakedown, declared with them) reaches, where the host tools' Debug aegis made a second copy in that run (release run 44104720824). Zig 0.17's deprecated names give way to theirs (`bay fix`), and `src/abi_check.zig`, which reads the header as translate-c writes it, is a seam of its own in `glint.json`. The sanitized job runs in the `ci` tier, where it ran in the retired `merge` tier.
- Hold glint 0.8's rules with no suppression: the runtime's C declarations and the allocator are seams in `glint.json`, the package's files read the runtime's arrays and layout-equal types through one internal seam file (`src/seam.zig`), and errors are returned or handled by name.
- Take no build option in a consumer's build: two dependents asking for two argument sets would make two instances of ztreesitter, which Zig refuses for one file in two modules. A consumer's runtime is never sanitized; the suite runs once more with it sanitized under `-Dsanitize_c`, a development option.
- Bind every function and type of `api.h` the build compiles, checked against the header by reflection in both directions.
- Add the Zig API: `Parser`, `Tree`, `Node`, `TreeCursor`, `Query`, `QueryCursor`, `Language`, with chunked text input, included ranges, changed ranges, cancellation and a deadline that pauses and resumes a parse.
- Load a grammar built as a shared library with `Language.load` where Zig's `std.DynLib` opens libraries (`Language.loadable`: Linux, Apple's systems, the BSDs, illumos); on Windows and elsewhere naming `load` is a compile error, and the rest of the API compiles.
- Evaluate query predicates in tree-sitter's dialect and Neovim's, with a Pike VM for both regular expression syntaxes and a Lua pattern matcher; allocate nothing while matching.
- Collect definitions and references from tags queries as tree-sitter's `tags` crate does: docs narrowed by `select-adjacent!` and cleaned by `strip!` (`Tags.docText`), names a locals query defines in scope dropped under `(#is-not? local)`, honouring `local.scope-inherits`.
- Write tags queries for Swift and C# (`queries/`, MIT), taking precedence over upstream's: type and member definitions, and references from calls, member access, inheritance, generic arguments, parameter and field types, attributes and imports.
- Add `Layers`: a document's trees, the root and one per injection, resolved with Neovim's injection semantics over a wanted range, re-parsed after edits only where touched.
- Catalogue nvim-treesitter's 320 grammars with `zig build catalogue` (`tools/catalogue.zig`), mirrored in this repository, each a lazy dependency compiled only when named through `addGrammars`, with its queries and licence.
- Link grammars beside each other and the program: globals a grammar's C defines outside its namespace are recorded by the catalogue tool and renamed by the build (`renamed`), and `check-grammars` refuses any left.
- Name a mirror's generator in its ref: a grammar whose parser this repository generates is mirrored under `<commit>-tree-sitter-<version>`, and the tool refuses one whose ref does not name its generator.
- Unpack every archive the tools read with hold: GitHub's archives of the runtime and of a grammar (`zig build check-vendor`, `verify-mirror`, `catalogue`) and `git archive` of a mirror, refusing a name or a link that leads out of its directory, a device or a FIFO, and keeping executable bits, which `zig fetch` hashes. `zig build seed-mirrors -Dgrammars=none -- GRAMMAR...` puts mirrors into Zig's package cache from the clone's refs, fetching a mirror commit the clone lacks from origin, so the build finds mirrors whose refs are not pushed yet.
- Put a Zig allocator behind the runtime with `setAllocator`.
- Hold ztreesitter's development to the family's policy (`"policy": "family"` in `ci/preflight.json`), beside the hardened profile `ci/workflow.json` declares, and check the package as a consumer that names no grammar builds it (`zig build check-consumer`, `ci/consumer.zig`): fetching off, aegis given, no lazy grammar asked for.

### Changed

- Requires Zig 0.17.1 (`minimum_zig_version`), the family's Zig.
