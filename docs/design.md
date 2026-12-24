# ztreesitter's design

ztreesitter is the tree-sitter runtime for Zig programs: the C library built from source, a Zig API over
it, and what the runtime leaves to its binding, which is the meaning of a query's predicates, tags, and a
document's injected languages. It also carries a catalogue of grammars, each compiled only when a program
names it.

It holds no document, starts no thread and draws nothing. The text is the caller's, and so are the
languages: the module contains no grammar, and takes each as a value.

## The runtime

`libs/tree-sitter` is upstream's `lib/`, compiled as the one translation unit upstream's own builds use,
with the two changes of `libs/tree-sitter.patch`. [UPSTREAM.md](../UPSTREAM.md) says what they are, why the
build gives the runtime a `strncmp` of its own, and how to take a new version.

- **The C surface is checked against the header.** `src/c.zig` is written by hand and `src/abi_check.zig`
  compares it with `api.h` by reflection in both directions, so a runtime whose API changed fails to
  compile. The package's own `Range`, `Point`, `InputEdit` and `Capture` have the runtime's layouts,
  asserted where they are declared, and every pointer cast between the two is in `src/seam.zig`.
- **The allocator seam covers the runtime only.** `setAllocator` puts a Zig allocator behind
  `ts_set_allocator`, process-wide, before any parser exists. The runtime never checks an allocation, so a
  failure through the seam panics. Grammar scanners allocate with libc: some mix the runtime's functions
  with libc's, so they are not pointed at the seam.
- **Grammar C is never sanitized.** It is third-party and unpatched, and Zig's Debug default would trap on
  its undefined behaviour in every consumer's Debug build. ztreesitter's own suite runs once more with the
  runtime sanitized (`-Dsanitize_c`, a development option: a consumer's build takes no option, and its
  runtime is never sanitized).

## Text

`Input` is a slice of UTF-8 or a `Reader` that returns what is contiguous at a byte, in UTF-8 or UTF-16.
Every read names the byte and its point, so a reader may find its text by either; reads that follow one
another carry the point along (`Position.after`). Offsets and columns are bytes in both encodings, as the
runtime has them. The columns of a query's `offset!`, in code units, are turned into bytes where it is applied.

## Queries

A `Query` is compiled once with its predicates and is immutable, so any number of threads share it. A
`QueryCursor` is one thread's and holds the working memory.

- **Predicates have two dialects.** The runtime leaves predicates to the binding. nvim-treesitter's queries
  are written for Neovim, where `match?` is a Vim regular expression in very-magic mode and `lua-match?` a
  Lua pattern; grammar repositories and Helix write `match?` in the Rust `regex` crate's syntax. The two
  also differ over a capture with several nodes or none. Each embedded query carries its dialect, and
  `Query.init` takes one.
- **Unknown predicates are refused.** `Query.init` fails with `UnsupportedPredicate`, naming the predicate
  and pattern in a `QueryDiagnostic`, unless the caller lists it as pass-through, which leaves it
  unevaluated for the caller to read with `Query.predicates`. `set!`, `is?`, `is-not?` and the directives
  (`offset!`, `gsub!`, `strip!`, ...) are kept for the consumer.
- **Both regular expression syntaxes are one matcher.** `src/regex.zig` parses each dialect to one program
  for a Pike VM: linear in the text, never backtracking, fed in chunks. A pattern means what its syntax
  says or is refused; the exceptions, the ASCII classes and ASCII case, are in the README's Scope. A
  pattern nests at most 250 deep and compiles to at most 4096 instructions.
- **Lua patterns follow Lua 5.1's matcher**, which backtracks. A search is a cancellation point and stops
  with `error.TooManySteps` past a step budget; that match is dropped undecided and the iteration can go on.
- **Evaluating predicates allocates nothing.** The cursor has the memory for it, about 72 KB, from `init`.
  The runtime's own lists of matches in progress grow as it matches, through the runtime's allocator,
  without a limit until `QueryCursor.setMatchLimit` sets one.

`Parser.parse` and the cursor's iterators are cancellation points on the `std.Io` they are given and stop at
a deadline with `error.Paused`. Called again, both go on from where they stopped, with nothing lost.

## Tags

`Tags` follows tree-sitter's `tags` crate, so a grammar repository's `tags.scm` gives what GitHub's code
navigation shows. The locals query is a pass of its own before the tags, since the two may be in different
dialects. Its scopes are ordered by where they start and each knows the one around it: a name finds its
innermost scope by search and goes outwards from there, so a file's tags cost what the file does, however
many functions it has.

## Layers

`Layers` is a document's trees: the root, and one for each injection, in a list with parents before their
children. It has Neovim's semantics, as nvim-treesitter's injection queries expect them.

- **`edit` moves everything it holds.** Each edit moves every tree, every layer's ranges and the changed
  ranges not yet returned, and marks the layers it touches. The next edit is then in the text the one before
  left, which is how an editor sends several.
- **`update` parses what is marked and wanted.** It goes through the list once, parses again the marked
  layers that meet the wanted range, from their old trees, and resolves the injections of each where that
  has not been done since it changed. A layer outside the wanted range keeps its edited tree until an
  `update` wants it. Combined injections are resolved over the whole document, since a part of the matches
  would parse another tree.
- **A child is found again by where it lies.** An injection of the same language that overlaps a child's
  ranges is that child, so its id lasts and its old tree is reused. A child no injection finds is removed
  with those below it.
- **The ranges returned** are where a tree's structure differs, where a layer came or went, and what was
  edited: the runtime does not report a token whose text alone changed.

An update that pauses or is canceled leaves the layers whole, and the next one goes on from them. Its own
work, beside parsing and querying, grows with the layers and not with their square; `Layers.looked` counts
it, and the tests hold it to that.

## Grammars

The catalogue is nvim-treesitter's list at one commit, with each grammar at the revision its queries were
written against. A grammar is a lazy dependency on a mirror in this repository, so a program fetches and
compiles those it names. The mirrors, the queries' sources and the catalogue tool are in the README and
UPSTREAM.md.

A statically linked grammar defines only names in its own namespace: the catalogue records every other
global a grammar's C defines, and the build renames it. `zig build check-grammars -Dgrammars=all` compiles
and links them all, but for the GPL and LGPL ones, and refuses a name defined twice.
