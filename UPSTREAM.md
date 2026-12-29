# Upstream

## The runtime

`libs/tree-sitter` is a copy of the tree-sitter runtime with six changes,
`libs/tree-sitter.patch` (below).

| | |
|---|---|
| Source | <https://github.com/tree-sitter/tree-sitter> |
| Version | 0.27.3 |
| Tag | `v0.27.3` |
| Commit | `a1e07467b9bcfffe154936c496450ef0f7c0e80a` |
| Licence | MIT (`libs/tree-sitter/LICENSE`) |

Taken: `lib/src`, `lib/include` and `LICENSE`, at their upstream paths. Left
out: the CLI, the bindings, the WebAssembly runtime's prebuilt pieces, the
tests and every build system; `build.zig` compiles `lib/src/lib.c`, the one
translation unit upstream's own builds use, with the same macros.
`zig build check-vendor` checks the tag still names the commit, downloads
that commit, applies `libs/tree-sitter.patch` to it with `git apply` and
compares the three paths with no exclusions.

Not compiled: WebAssembly grammar support (`TREE_SITTER_FEATURE_WASM`), which
needs wasmtime. The five entry points that exist only with it are excluded by
name in `src/abi_check.zig`.

Patched: `libs/tree-sitter.patch`, against `v0.27.3`
(`a1e07467b9bcfffe154936c496450ef0f7c0e80a`), six changes:

- `lib/src/query.c`, `ts_query__parse_pattern`, line 2886 at `v0.27.3`:
  for a field before a predicate, `(pair key: (#set! x))` on json, the
  field is set on `steps[steps.size]` (an assertion failure in a debug
  build, a write past the array in a release build). The patch returns
  `TSQueryErrorSyntax` at the field name. Unchanged upstream at `master`
  `c027b123d086f67fcdc2f4cbfb311bf113710eb8`, as the five below are. Test: "a
  field before a predicate is a syntax error at the field" in
  `tests/tests.zig`.
- `lib/src/query.c`, `ts_query__parse_pattern`, line 2911 at `v0.27.3`:
  for a capture or a quantifier after a group or an alternation of predicates
  alone, `((#set! x)) @a`, the capture is added to `steps[steps.size]` and the
  quantifier repeats it, as above. The patch returns `TSQueryErrorSyntax` at
  the suffix. Test: "a suffix after a group of predicates alone is a syntax
  error at the suffix" in `tests/tests.zig`.
- `lib/src/query.c`, `ts_query__parse_pattern`, line 2443 at `v0.27.3`: a
  predicate directly in an alternation, `[(number) (#set! x)]`, is taken as a
  branch without a step: it matches at every node, or its alternative is the
  step itself and the query is followed for ever. A predicate holds for its
  whole pattern wherever it stands, so the patch makes no branch of it. Test:
  "a predicate in an alternation holds for the pattern and is no branch" in
  `tests/tests.zig`.
- `lib/src/query.c`, `ts_query__parse_pattern`, line 2982, and `ts_query_new`,
  line 3137 at `v0.27.3`: for `+` after what can be left out, `((number)?)+` or
  `[_*]+`, the step that leaves it out leads to the repeat, which leads back to
  that step, and `ts_query_new`, or below a node the query cursor, goes round
  for ever. The patch leads it past the repeat, as upstream does for `*`, and
  every walk along the alternatives stops at one that leads backward. Test:
  "+ after what can be left out matches as * does" in `tests/tests.zig`.
- `lib/src/query.c`, `ts_query_cursor__advance`, line 4059, and
  `ts_query_cursor_next_capture`, line 4867 at `v0.27.3`: when the progress
  callback asks a query cursor to stop, upstream halts it as the end of the
  tree does, discarding the matches in progress, so nothing can go on from
  there. The patch returns with every state kept, and the next call goes on
  from the same node, as a parser goes on after its callback stops it. Test:
  "a query past its deadline pauses, then goes on to every match" in
  `tests/tests.zig`.
- `lib/src/query.c`, `ts_query_new`, line 3102 at `v0.27.3`: a pattern whose
  root is a wildcard with a child that is none, `(_ (number)) @a`, begins at
  the child, and takes the root's capture from the child's parent. That
  capture comes after others that start later, where
  `ts_query_cursor_next_capture` gives captures in the order of the text. The
  patch begins a pattern at its wildcard when the wildcard is captured; the
  matches are the same. Test: "captures come in the order of the text, a
  wildcard root's too" in `tests/tests.zig`.

Not patched, but replaced at the build: every `strncmp` in `lib/src/lib.c` is
`src/strncmp.c`'s (`-Dstrncmp=ztreesitter_strncmp`). Zig 0.17's own `strncmp`,
which every musl target links, reads byte n of both strings (byte 0 at n = 0);
the runtime compares strings a length bounds and no NUL ends (`language.c`,
`ts_language_symbol_for_name` and `ts_language_field_id_for_name`; `query.c`,
`symbol_table_id_for_name`), so that byte can lie past the caller's memory. The
replacement goes when the pinned Zig's `strncmp` stops at n.

Known upstream behaviour, recorded rather than patched: `lib/src/query.c`
(`symbol_table_insert_name`, line 960) copies a query's empty string literal
with `memcpy(dst, NULL, 0)`. That is undefined behaviour in C before C2y and
harmless in practice; glibc's headers declare `memcpy`'s arguments non-null,
so the undefined-behaviour sanitizer stops on it on Linux. With
`-Dsanitize_c` the runtime is compiled with every check but that one
(`-fno-sanitize=nonnull-attribute`). Found by CI on 2026-10-03 compiling
nvim-treesitter's `(#set! conceal "")`.

To re-vendor: replace the three paths from the new tag, apply
`libs/tree-sitter.patch` (dropping any change the new tag already makes, and
regenerating it with `git diff` against the tag), update this table,
the constants at the top of `tools/upstream.zig`, `runtime_version` in
`src/ztreesitter.zig` and in `tools/catalogue.zig`, then run
the suite. The ABI guard fails the build if the header changed under
`src/c.zig`.

## The grammar catalogue

The catalogue is nvim-treesitter's parser list, pinned by commit, with each
grammar at the revision nvim-treesitter's queries are written against.
`zig build catalogue` (`tools/catalogue.zig`) regenerates it:

```sh
zig build catalogue -- --nvim-treesitter <commit> --helix <commit> --tree-sitter <tree-sitter 0.27.3 CLI>
```

| | |
|---|---|
| nvim-treesitter | `910fdf6f49e9dee7e7257c7d11a76b040fdfb9de` (2026-09-30) |
| Helix (tags queries) | `ba40e547426b0f9896c8bdc699a4ab11f2b37dbc` |

It writes `build.zig.zon`'s generated block, `grammars/catalogue.zig` and
`docs/grammars.md`, and publishes one mirror per grammar repository as an
orphan commit in this repository. Push them with `git push origin
'refs/mirror/*'`. A mirror holds the files a grammar's build and queries read,
at upstream's paths, unmodified, plus any `parser.c` the tool generated; its
`PROVENANCE` file says which, and by which generator.

A mirror's ref names everything that determined its bytes:
`refs/mirror/<owner>/<repo>/<commit>` for upstream's files alone, and
`<commit>-tree-sitter-<version>` when the tool generated a parser in it. A
published ref never moves: a new CLI writes generated mirrors under new refs,
and the tool refuses a generated mirror under a ref that does not name its
generator.

Four grammars commit no `parser.c` (latex, perl, pod, swift). The tool
generates theirs with the tree-sitter CLI at the runtime's version, using its
built-in JavaScript engine (`--js-runtime native`), so no Node.js is involved.
The mirrors in use were generated by 0.27.1 (`runtime_version` in
`grammars/catalogue.zig`): 0.27.3 makes the same `parser.c` of each, byte for
byte, and changes in the `array.h` beside it only the sorted search and
insertion, which none of their scanners calls.
