# ztreesitter's design

ztreesitter is the tree-sitter runtime for Zig programs: the C library built from source, a Zig API over
it, and what the runtime leaves to its binding, which is the meaning of a query's predicates, tags, and a
document's injected languages. It also carries a catalogue of grammars, each compiled only when a program
names it.

It holds no document, starts no thread and draws nothing: where a text's highlights start and end is an
answer, a colour is not. The text is the caller's, and so are the languages: the module contains no
grammar, and takes each as a value.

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
- **What asks the operating system is in one file.** `src/os.zig` opens a grammar's shared library and
  duplicates a descriptor for the runtime to write a graph to. Zig's `std.DynLib` opens libraries on every
  system but Windows, where the file calls the loader itself; a `Language` loaded on either is the same.
- **The runtime's log and its graphs are the caller's to ask for.** A `Logger` is a function and whatever
  the caller embeds it in, called from C in the middle of a parse, so it returns nothing: an error has
  nowhere to go. The runtime keeps a pointer and no more, and `Parser.deinit` takes the logger off before
  anything else, so nothing is logged to a caller that has let its parser go. The runtime closes neither a
  graph's file nor its buffer when a parser is deleted; `deinit` does, and gives the runtime a descriptor of
  its own, so the caller's file stays the caller's.

## Trees and nodes

A node is 32 bytes by value: a pointer into its tree, the tree, and where it starts. The runtime counts
nothing for it. These are its rules, and the binding adds none:

- A call that finds nothing returns the runtime's null node, which is `null` here. Every other node is of a
  tree.
- A node is good while its `Tree` handle is, that one and not a copy: `Tree.copy` makes another handle over
  the same nodes, and a node points at the handle it was taken from.
- `Tree.edit` moves the tree and not the nodes already held, which `Node.edit` moves one by one, as
  `Position.edit` and `Range.edit` move what else a program keeps.
- `Node.id` is a node's address in its tree: unique there, and kept where a later parse reuses the node
  together with its parent, whose memory holds the address. It is not a name for longer than the trees that
  hold the node live.
- A tree handle, a parser and a cursor are one thread's at a time. A `Language` and a `Query` are any
  number's.

Nothing in a node can say that its tree is gone: its 32 bytes are all in use and are the layout queries
return. A table of live trees could, at a lock for every call on a node. The runtime's memory tells the same
for nothing: with `setAllocator` over Zig's debug allocator a deleted tree's memory is overwritten, and a node
of it fails where it is used.

**Children are walked with a cursor.** `Node.child(i)` looks from the first child each time, so a loop over
it is quadratic. `TreeCursor.children(parent)` and its named and by-field forms move the caller's cursor
along the children once. The cursor is the caller's because it owns memory: one serves any number of
parents, as a `QueryCursor` serves any number of queries, and while it iterates it also knows each child's
field.

## Text

`Input` is a slice of UTF-8 or a `Reader` that returns what is contiguous at a byte, in the reader's
encoding. Every read names the byte and its point, so a reader may find its text by either; reads that follow
one another carry the point along (`Position.after`). Offsets and columns are bytes in every encoding, as the
runtime has them. The columns of a query's `offset!`, in code units, are turned into bytes where it is applied.

UTF-8 and UTF-16 are the package's own. Any other encoding is a function that reads one character
(`Encoding.of`), named at compile time because the runtime calls it without a context. That one function is
what the parser, the points, the predicates and the injections all read such a text with, so a pattern
matches the same characters in every encoding. What it returns is checked before anything trusts it, since a
length of zero would stop the lexer from moving and one past the slice would read beyond it.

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
  says or is refused. A pattern nests at most 250 deep and compiles to at most 4096 instructions.
- **Unicode is asked for.** Case and character classes are resolved when a pattern is compiled: a class is
  a map of the ASCII characters and sorted ranges above them, already closed under case folding and already
  negated, so matching a character is one bit or one binary search and stays linear, whatever the class was
  written as. The tables come from xenoglyph through `ts.unicode`, a value the options take. A program that
  never names it links none of them, and its `\w`, `\d`, `\s`, `\b` and `(?i)` are ASCII and its `\p{...}`
  refused; one that does has the `regex` crate's, all but `\p{Age=...}`. In Vim's syntax `\w`, `\d` and `\s` are ASCII by definition
  and stay so: ignoring case and the edges of words (`<`, `>`) take in the rest.
- **Lua patterns follow Lua 5.1's matcher**, which backtracks. A search is a cancellation point and stops
  with `error.TooManySteps` past a step budget; that match is dropped undecided and the iteration can go on.
- **A match can be taken out of a capture iteration.** Captures of one match arrive one by one between those
  of others, and `Captures.remove` ends the rest of a match the caller has no more use for. `Matches` has no
  such call: a match it returns has already left the cursor.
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
many functions it has. Highlights use the same scopes (`src/locals.zig`).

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

## Highlights

`Highlights` is a grammar's highlights query, its locals query, and which of the caller's names each capture
stands for: compiled once, shared by any number of threads. A `HighlightCursor` runs the highlights of a
document's layers and gives events in the order of the text: a piece of source, a highlight that starts, the
last one that ends. Every start has its end, inside whatever was open around it.

**It parses nothing.** It reads the trees `Layers` holds, or one tree alone, so an editor highlights what it
has just updated, and injections are resolved in one place for every use.

**One pass.** Each layer runs its own query from where its first range begins, and a heap gives the layer
whose next highlight comes first. What is open is one stack ordered by priority, then layer, then nesting;
where a highlight begins or ends below the top, those above it end and start again. A place costs the events
it gives and the logarithm of the layers under way, not a look at every layer. Beside the runtime's cursors
the memory is what is open, and the names and references of the layers that have a locals query.

**The caller pulls.** `next` stops at a cancellation or a deadline and goes on when called again. A range
limits the events to a window, whose highlights are those the whole text would show there. With a locals
query, the layer is still read from its start, since a definition above the window colours its uses in it.

The names, the scopes and the choice between patterns are those of the `tree-sitter-highlight` crate
(0.27.3), which the queries in grammar repositories are written for. It differs where that crate depends on
one parse per call, or where what it does is an accident of the order it finds things in:

- *Injections* are `Layers`', with Neovim's rules: only the named children of a content node are left out,
  where the crate leaves out all. `injection.combined`, `injection.include-children`, `injection.self`
  and `injection.parent` mean the same in both.
- *A deeper layer is above the one it is in, and shows only inside its own ranges.* The crate orders two
  layers by which highlight began first, and lets a node that spans a gap colour the gap. Its events may
  then end a parent's highlight before a child's inside it.
- *Of the patterns that capture one node, the last whose capture has a name of the caller's is used.* The
  crate takes the last whatever it is, so a `@spell` after a `@comment` takes the comment's colour away.
  It also drops the other captures of the match it passes over; here each capture stands for itself.
- *Nodes that start together nest by their ends*, not by the order of their patterns.
- *`(#set! priority N)`* counts in queries of Neovim's dialect, 100 where there is none, above both the
  pattern's place and the layer's depth, as Neovim's highlighter has it. `(#set! @capture priority N)` is
  one capture's, where its pattern sets none.
- *A pattern with `(#is-not? local)`* never colours a local name. The crate does not ask it of the first
  pattern that captures a node, nor where the definition has no highlight of its own. A reference to a
  definition that has one takes it, in both, even where that pattern alone captures the reference.
- *A scope ends at its last byte.* In the crate a name that follows it at once is still inside.

A locals query is a pass of its own before the layer's highlights. As in the crate, a reference takes the
highlight of the latest definition of its name before it that its scope can see, and a definition with a
`local.definition-value` is seen only past that value.

## Grammars

The catalogue is nvim-treesitter's list at one commit, with each grammar at the revision its queries were
written against. A grammar is a lazy dependency on a mirror in this repository, so a program fetches and
compiles those it names. The mirrors, the queries' sources and the catalogue tool are in the README and
UPSTREAM.md.

A statically linked grammar defines only names in its own namespace: the catalogue records every other
global a grammar's C defines, and the build renames it. `zig build check-grammars -Dgrammars=all` compiles
and links them all, but for the GPL and LGPL ones, and refuses a name defined twice.
