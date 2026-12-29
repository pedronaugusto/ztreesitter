//! Tests that need grammars, run against the module a consumer gets. Each
//! grammar test skips when its grammar was not selected (`-Dgrammars`).

const std = @import("std");
const builtin = @import("builtin");
const expect = @import("shakedown").expect;
const ts = @import("ztreesitter");
const grammars = @import("grammars");
const catalogue = @import("ztreesitter.catalogue");
const samples = @import("samples.zig");
const shakedown = @import("shakedown");

const gpa = std.testing.allocator;
const io = std.testing.io;

fn grammar(name: []const u8) ?*const ts.Grammar {
    for (grammars.list) |g| if (std.mem.eql(u8, g.name, name)) return g;
    return null;
}

fn need(name: []const u8) !*const ts.Grammar {
    return grammar(name) orelse error.SkipZigTest;
}

fn parse(parser: *ts.Parser, g: *const ts.Grammar, text: []const u8) !ts.Tree {
    try parser.setLanguage(g.language());
    return parser.parse(io, .{ .slice = text }, null, .{});
}

fn sexp(node: ts.Node) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try node.format(&out.writer);
    return out.toOwnedSlice();
}

test "every selected grammar loads, parses its sample and compiles its queries" {
    var failures: usize = 0;
    for (grammars.list) |g| {
        var parser: ts.Parser = .init();
        defer parser.deinit();
        const lang = g.language();
        if (lang.abiVersion() < ts.min_language_version or lang.abiVersion() > ts.max_language_version) {
            std.debug.print("{s}: ABI {d} outside {d}..{d}\n", .{ g.name, lang.abiVersion(), ts.min_language_version, ts.max_language_version });
            failures += 1;
            continue;
        }
        try parser.setLanguage(lang);
        if (samples.find(g.name)) |text| {
            var tree = try parser.parse(io, .{ .slice = text }, null, .{});
            defer tree.deinit();
            if (tree.rootNode().hasError()) {
                const s = try sexp(tree.rootNode());
                defer gpa.free(s);
                std.debug.print("{s}: the sample parses with errors: {s}\n", .{ g.name, s });
                failures += 1;
            }
        } else {
            std.debug.print("{s}: no sample in tests/samples.zig\n", .{g.name});
            failures += 1;
        }
        inline for (@typeInfo(ts.Grammar.Queries).@"struct".field_names) |field_name| {
            if (@field(g.queries, field_name)) |text| {
                var diagnostic: ts.QueryDiagnostic = .{};
                if (ts.Query.initDiagnostic(gpa, lang, text.text, .{ .dialect = text.dialect }, &diagnostic)) |q| {
                    var query = q;
                    query.deinit();
                } else |err| {
                    std.debug.print("{s}: {s} query: {s} at byte {d} {s}\n", .{ g.name, field_name, @errorName(err), diagnostic.offset, diagnostic.predicate });
                    failures += 1;
                }
            }
        }
    }
    try expect.equal(@as(usize, 0), failures);
}

test "a symbol a grammar does not have has no name and no type" {
    const lang = (try need("json")).language();
    const number = lang.symbolForName("number", true).?;
    try expect.equal(.regular, lang.symbolType(number).?);
    try expect.equal(.anonymous, lang.symbolType(lang.symbolForName("[", false).?).?);
    // The error symbol is every grammar's, past the end of its table.
    const failed = lang.symbolForName("ERROR", true).?;
    try std.testing.expect(failed >= lang.symbolCount());
    try expect.equal(.regular, lang.symbolType(failed).?);
    const count: u16 = @intCast(lang.symbolCount());
    for ([_]u16{ count, count + 1, 0x7fff }) |none| {
        try std.testing.expect(lang.symbolName(none) == null);
        try std.testing.expect(lang.symbolType(none) == null);
    }
}

test "a name finds its symbol or field whole: no part of one, none with a NUL and more after it" {
    const g = try need("c");
    const lang = g.language();
    for ([_][]const u8{ "", "ERR", "ERRO", "ERROR\x00", "ERRORS", "number_literal\x00s", "number" }) |name|
        try expect.equal(@as(?u16, null), lang.symbolForName(name, true));
    try std.testing.expect(lang.symbolForName("ERROR", true) != null);
    try std.testing.expect(lang.symbolForName("number_literal", true) != null);
    try std.testing.expect(lang.fieldId("body") != null);
    for ([_][]const u8{ "", "bod", "body\x00", "body\x00s" }) |name|
        try expect.equal(@as(?u16, null), lang.fieldId(name));
    try std.testing.expectError(error.NodeType, ts.Query.init(gpa, lang, "(ERR) @e", .{ .dialect = .tree_sitter }));
}

/// How often `it` gives the symbol called `name`, going over all it has left.
fn countLookaheads(it: *ts.LookaheadIterator, name: []const u8) !usize {
    var n: usize = 0;
    while (it.next()) |symbol| {
        n += @intFromBool(std.mem.eql(u8, name, it.language().symbolName(symbol) orelse return error.TestUnexpectedResult));
    }
    // Past the last it stays there.
    try std.testing.expect(it.next() == null);
    return n;
}

test "lookaheads: what can follow an opening bracket, and an opening brace" {
    const g = try need("json");
    const lang = g.language();
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, "[{}]");
    defer tree.deinit();
    const array = tree.rootNode().child(0).?;
    const in_array = array.child(0).?.nextParseState();
    const in_object = array.child(1).?.child(0).?.nextParseState();
    var it = lang.lookaheads(in_array).?;
    defer it.deinit();
    for ([_]struct { []const u8, usize }{ .{ "number", 1 }, .{ "]", 1 }, .{ "{", 1 }, .{ "}", 0 }, .{ ":", 0 } }) |case| {
        try std.testing.expect(it.reset(in_array));
        try expect.equal(case[1], try countLookaheads(&it, case[0]));
    }
    for ([_]struct { []const u8, usize }{ .{ "}", 1 }, .{ "number", 0 }, .{ "]", 0 } }) |case| {
        try std.testing.expect(it.resetLanguage(lang, in_object));
        try expect.equal(case[1], try countLookaheads(&it, case[0]));
    }
    // A state past the last: none, and what the iterator has stays.
    const past: u16 = @intCast(lang.stateCount());
    try std.testing.expect(lang.lookaheads(past) == null);
    try std.testing.expect(it.reset(in_object));
    try std.testing.expect(!it.reset(past));
    try std.testing.expect(!it.resetLanguage(lang, past));
    try expect.equal(1, try countLookaheads(&it, "}"));
}

test "an error node without children has an error" {
    const g = try need("json");
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, "!");
    defer tree.deinit();
    const outer = tree.rootNode().child(0).?;
    try std.testing.expect(outer.isError() and outer.hasError());
    const leaf = outer.child(0).?;
    try std.testing.expect(leaf.isError());
    try expect.equal(@as(u32, 0), leaf.childCount());
    try std.testing.expect(leaf.hasError());
}

test "a cursor walks back over every sibling, past 256 of them, as it walked forward" {
    const g = try need("c");
    var parser: ts.Parser = .init();
    defer parser.deinit();
    const count = 600;
    const comments: [count][5]u8 = @splat("// a\n".*);
    var tree = try parse(&parser, g, std.mem.asBytes(&comments));
    defer tree.deinit();
    const root = tree.rootNode();
    try expect.equal(@as(u32, count), root.childCount());
    var cursor: ts.TreeCursor = .init(root);
    defer cursor.deinit();
    try std.testing.expect(cursor.gotoLastChild());
    var i: u32 = count;
    while (i > 0) {
        i -= 1;
        try std.testing.expect(cursor.node().eql(root.child(i).?));
        try expect.equal(i > 0, cursor.gotoPreviousSibling());
    }
}

/// Every node `it` gives, compared with `want`; past the last it stays at its end.
fn expectChildren(want: []const ts.Node, children: ts.Children) !void {
    var it = children;
    for (want) |node| try std.testing.expect(node.eql(it.next() orelse return error.TestUnexpectedResult));
    for (0..2) |_| try std.testing.expect(it.next() == null);
}

test "children: all, the named ones and those of a field, as the runtime counts them" {
    const g = try need("json");
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, "[1, [2], {\"a\": 3}]");
    defer tree.deinit();
    const array = tree.rootNode().child(0).?;
    try std.testing.expectEqualStrings("array", array.kind());
    // `[` `1` `,` `[2]` `,` `{...}` `]`
    try expect.equal(@as(u32, 7), array.childCount());
    var all: [7]ts.Node = undefined;
    for (&all, 0..) |*node, i| node.* = array.child(@intCast(i)).?;
    var cursor: ts.TreeCursor = .init(array);
    defer cursor.deinit();
    try expectChildren(&all, cursor.children(array));
    try expectChildren(&.{ all[1], all[3], all[5] }, cursor.namedChildren(array));
    // A leaf has none, and the cursor serves the next parent after it.
    try expectChildren(&.{}, cursor.children(all[0]));
    try expectChildren(&.{}, cursor.childrenByFieldName(array, "no such field"));
    const pair = all[5].namedChild(0).?;
    try expectChildren(&.{pair.childByFieldName("key").?}, cursor.childrenByFieldName(pair, "key"));
    try expectChildren(&.{pair.childByFieldName("value").?}, cursor.childrenByFieldId(pair, g.language().fieldId("value").?));
    // The cursor stands at the child given, and knows its field.
    var children = cursor.namedChildren(pair);
    _ = children.next().?;
    try std.testing.expectEqualStrings("key", cursor.fieldName().?);
}

test "children: every child of a field that repeats" {
    const g = try need("c");
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, "int a, *b, c;");
    defer tree.deinit();
    const declaration = tree.rootNode().child(0).?;
    var cursor: ts.TreeCursor = .init(declaration);
    defer cursor.deinit();
    var declarators = cursor.childrenByFieldName(declaration, "declarator");
    for ([_][]const u8{ "a", "*b", "c" }) |want|
        try std.testing.expectEqualStrings(want, declarators.next().?.text("int a, *b, c;"));
    try std.testing.expect(declarators.next() == null);
    try std.testing.expectEqualStrings("a", declaration.childByFieldName("declarator").?.text("int a, *b, c;"));
}

test "a node's id is its own in the tree, however the node is reached, and lasts a parse that reuses it" {
    const g = try need("json");
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, "[10, [20], 30]");
    defer tree.deinit();
    var ids: std.AutoHashMapUnmanaged(usize, void) = .empty;
    defer ids.deinit(gpa);
    const root = tree.rootNode();
    var cursor: ts.TreeCursor = .init(root);
    defer cursor.deinit();
    for (0..root.descendantCount()) |i| {
        cursor.reset(root);
        cursor.gotoDescendant(@intCast(i));
        const slot = try ids.getOrPut(gpa, cursor.node().id());
        try std.testing.expect(!slot.found_existing);
    }
    const array = root.child(0).?;
    try expect.equal(array.id(), root.descendantForByteRange(0, 14).?.id());
    // The last number changed: `[20]` is reused, and what is in it with it.
    const inner = array.namedChild(1).?.namedChild(0).?.id();
    tree.edit(.{ .start_byte = 11, .old_end_byte = 13, .new_end_byte = 13, .start_point = .{ .column = 11 }, .old_end_point = .{ .column = 13 }, .new_end_point = .{ .column = 13 } });
    var next = try parser.parseSlice("[10, [20], 31]", &tree);
    defer next.deinit();
    try expect.equal(inner, next.rootNode().child(0).?.namedChild(1).?.namedChild(0).?.id());
}

test "a cursor that walks back knows which descendant it is on" {
    const g = try need("json");
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, "[1,2]");
    defer tree.deinit();
    var cursor: ts.TreeCursor = .init(tree.rootNode());
    defer cursor.deinit();
    try std.testing.expect(cursor.gotoFirstChild() and cursor.gotoLastChild());
    for ([_]u32{ 6, 5, 4, 3, 2 }) |index| {
        try expect.equal(index, cursor.descendantIndex());
        try expect.equal(index > 2, cursor.gotoPreviousSibling());
    }
}

test "the first named child at a byte is found past anonymous ones that hold none" {
    const g = try need("c");
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, "for (;;);");
    defer tree.deinit();
    const loop = tree.rootNode().namedChild(0).?;
    const body = loop.childByFieldName("body").?;
    try std.testing.expect(loop.firstNamedChildForByte(0).?.eql(body));
}

test "every selected grammar is in the catalogue under its own name" {
    for (grammars.list) |g| {
        const entry = for (catalogue.grammars) |e| {
            if (std.mem.eql(u8, e.name, g.name)) break e;
        } else return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(entry.symbol, g.symbol);
        try std.testing.expectEqualStrings(entry.commit, g.commit);
    }
}

/// Apply an edit to `text` (owned by gpa) and return the new text and edit.
fn applyEdit(text: []const u8, start: usize, old_len: usize, insert: []const u8) !struct { []u8, ts.InputEdit } {
    const new = try std.mem.concat(gpa, u8, &.{ text[0..start], insert, text[start + old_len ..] });
    return .{ new, .{
        .start_byte = @intCast(start),
        .old_end_byte = @intCast(start + old_len),
        .new_end_byte = @intCast(start + insert.len),
        .start_point = pointAt(text, start),
        .old_end_point = pointAt(text, start + old_len),
        .new_end_point = pointAt(new, start + insert.len),
    } };
}

fn pointAt(text: []const u8, byte: usize) ts.Point {
    var p: ts.Point = .{};
    for (text[0..byte]) |ch| {
        if (ch == '\n') {
            p.row += 1;
            p.column = 0;
        } else p.column += 1;
    }
    return p;
}

test "incremental: edits re-parsed with the old tree equal fresh parses" {
    const g = try need("c");
    var parser: ts.Parser = .init();
    defer parser.deinit();
    try parser.setLanguage(g.language());

    var text = try gpa.dupe(u8, "int f(int a) {\n  return a + 1;\n}\n\nint g(void) { return f(2); }\n");
    defer gpa.free(text);
    var tree = try parser.parse(io, .{ .slice = text }, null, .{});
    defer tree.deinit();

    var prng: std.Random.DefaultPrng = .init(0x7ee5);
    const random = prng.random();
    const inserts = [_][]const u8{ "x", " * 2", "\n", "int h;\n", "}", "/* c */", "" };
    for (0..200) |_| {
        const start = random.uintAtMost(usize, text.len);
        const old_len = random.uintAtMost(usize, @min(4, text.len - start));
        const insert = inserts[random.uintLessThan(usize, inserts.len)];
        const new_text, const edit = try applyEdit(text, start, old_len, insert);
        gpa.free(text);
        text = new_text;

        tree.edit(edit);
        var next = try parser.parse(io, .{ .slice = text }, &tree, .{});
        var fresh = try parser.parse(io, .{ .slice = text }, null, .{});
        defer fresh.deinit();

        const a = try sexp(next.rootNode());
        defer gpa.free(a);
        const b = try sexp(fresh.rootNode());
        defer gpa.free(b);
        try std.testing.expectEqualStrings(b, a);

        var changed = ts.Tree.changedRanges(tree, next);
        defer changed.deinit();
        for (changed.items) |r| try std.testing.expect(r.start_byte <= r.end_byte);

        tree.deinit();
        tree = next;
    }
}

test "incremental: changed ranges cover a renamed identifier" {
    const g = try need("json");
    var parser: ts.Parser = .init();
    defer parser.deinit();
    const old_text = "{\"a\": 1, \"b\": [true]}";
    var old = try parse(&parser, g, old_text);
    defer old.deinit();
    const new_text, const edit = try applyEdit(old_text, 15, 4, "\"str\"");
    defer gpa.free(new_text);
    old.edit(edit);
    var new = try parser.parse(io, .{ .slice = new_text }, &old, .{});
    defer new.deinit();
    var changed = ts.Tree.changedRanges(old, new);
    defer changed.deinit();
    try std.testing.expect(changed.items.len >= 1);
    try std.testing.expect(changed.items[0].start_byte <= 15 and changed.items[changed.items.len - 1].end_byte >= 20);
}

test "incremental: changed ranges cover what nests deeper though the node around it keeps its extent" {
    const g = try need("c");
    var parser: ts.Parser = .init();
    defer parser.deinit();
    try parser.setLanguage(g.language());
    const text = "void f() { if (a) { x(); } else if (b) { y(); } else if (c) { z(); } else { w(); } }";
    const hidden = "} else if (c) {";
    const start: u32 = @intCast(std.mem.find(u8, text, hidden).?);
    const end: u32 = @intCast(start + hidden.len);
    const last: u32 = @intCast(std.mem.find(u8, text, "else { w(); }").? + "else { w(); }".len);
    try parser.setIncludedRanges(&.{ onOneLine(0, start), onOneLine(end, text.len) });
    var old = try parser.parse(io, .{ .slice = text }, null, .{});
    defer old.deinit();
    try parser.setIncludedRanges(&.{});
    var new = try parser.parse(io, .{ .slice = text }, &old, .{});
    defer new.deinit();
    var changed = ts.Tree.changedRanges(old, new);
    defer changed.deinit();
    try expect.equal(@as(usize, 1), changed.items.len);
    try expect.equal(start, changed.items[0].start_byte);
    try expect.equal(last, changed.items[0].end_byte);
}

fn onOneLine(start: u32, end: u32) ts.Range {
    return .{
        .start_byte = start,
        .end_byte = end,
        .start_point = .{ .row = 0, .column = start },
        .end_point = .{ .row = 0, .column = end },
    };
}

test "a reader input parses the same tree as a slice" {
    const g = try need("python");
    const text = samples.find("python").?;
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var a = try parse(&parser, g, text);
    defer a.deinit();

    const Pieces = struct {
        reader: ts.Input.Reader = .{ .read = read },
        text: []const u8,
        fn read(reader: *const ts.Input.Reader, byte: u32, _: ts.Point) []const u8 {
            const self: *const @This() = @fieldParentPtr("reader", reader);
            if (byte >= self.text.len) return "";
            return self.text[byte..@min(self.text.len, byte + 5)];
        }
    };
    const pieces: Pieces = .{ .text = text };
    var b = try parser.parse(io, .{ .reader = &pieces.reader }, null, .{});
    defer b.deinit();
    const sa = try sexp(a.rootNode());
    defer gpa.free(sa);
    const sb = try sexp(b.rootNode());
    defer gpa.free(sb);
    try std.testing.expectEqualStrings(sa, sb);
}

test "an old tree of another language is parsed without: the text parses afresh" {
    const json = try need("json");
    const js = try need("javascript");
    const text = "[1, 2]";
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var old = try parse(&parser, json, text);
    defer old.deinit();
    try parser.setLanguage(js.language());
    var fresh = try parser.parse(io, .{ .slice = text }, null, .{});
    defer fresh.deinit();
    const want = try sexp(fresh.rootNode());
    defer gpa.free(want);

    var read = try parser.parse(io, .{ .slice = text }, &old, .{});
    defer read.deinit();
    const a = try sexp(read.rootNode());
    defer gpa.free(a);
    try std.testing.expectEqualStrings(want, a);
    var sliced = try parser.parseSlice(text, &old);
    defer sliced.deinit();
    const b = try sexp(sliced.rootNode());
    defer gpa.free(b);
    try std.testing.expectEqualStrings(want, b);
}

test "a parse past its deadline pauses, then resumes to the same tree" {
    const g = try need("c");
    var parser: ts.Parser = .init();
    defer parser.deinit();
    try parser.setLanguage(g.language());
    // Big enough that the runtime checks its progress callback.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..2000) |i| try text.print(gpa, "int f{d}(int a) {{ return a * {d}; }}\n", .{ i, i });

    const past = std.Io.Clock.Timestamp.now(io, .awake);
    try expect.failure(error.Paused, parser.parse(io, .{ .slice = text.items }, null, .{ .deadline = past }));
    var resumed = try parser.parse(io, .{ .slice = text.items }, null, .{});
    defer resumed.deinit();
    parser.reset();
    var fresh = try parser.parse(io, .{ .slice = text.items }, null, .{});
    defer fresh.deinit();
    try std.testing.expect(!resumed.rootNode().hasError());
    try expect.equal(fresh.rootNode().endByte(), resumed.rootNode().endByte());
    try expect.equal(fresh.rootNode().descendantCount(), resumed.rootNode().descendantCount());
}

/// What a query over a long object finds, in order: each match's pattern and
/// each capture's start.
const Found = struct {
    list: std.ArrayList(u32) = .empty,
    pauses: usize = 0,

    /// Every match, then every capture. With `past`, each iteration starts
    /// past its deadline, and with `extend` loses it at its first pause.
    fn collect(f: *Found, cursor: *ts.QueryCursor, query: *const ts.Query, root: ts.Node, text: []const u8, past: ?std.Io.Clock.Timestamp, extend: bool) !void {
        const calls = 4 * text.len;
        var matches = cursor.matches(io, query, root, .{ .slice = text }, .{ .deadline = past });
        for (0..calls) |_| {
            const next = matches.next() catch |err| {
                try f.paused(cursor, err, extend);
                continue;
            };
            const m = next orelse break;
            try f.list.append(gpa, m.pattern);
            for (m.captures) |cap| try f.list.append(gpa, cap.node.startByte());
        } else return error.TestUnexpectedResult;
        try std.testing.expect((try matches.next()) == null);

        var captures = cursor.captures(io, query, root, .{ .slice = text }, .{ .deadline = past });
        for (0..calls) |_| {
            const next = captures.next() catch |err| {
                try f.paused(cursor, err, extend);
                continue;
            };
            const e = next orelse break;
            try f.list.append(gpa, e.match.pattern);
            try f.list.append(gpa, e.node().startByte());
        } else return error.TestUnexpectedResult;
    }

    fn paused(f: *Found, cursor: *ts.QueryCursor, err: ts.IterateError, extend: bool) !void {
        try expect.equal(error.Paused, err);
        f.pauses += 1;
        if (extend) cursor.setDeadline(null);
    }
};

test "a query past its deadline pauses, then goes on to every match" {
    const g = try need("json");
    // Big enough that the runtime checks its progress callback many times.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.append(gpa, '{');
    for (0..2000) |i| try text.print(gpa, "\"k{d}\": [{d}], ", .{ i, i });
    try text.appendSlice(gpa, "\"end\": null}");
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, text.items);
    defer tree.deinit();
    // The second pattern is in progress from the first pair to the last.
    var query = try ts.Query.init(gpa, g.language(),
        \\(pair key: (_) @key value: (array (number) @n))
        \\(object . (pair) @first (pair value: (null) @end))
    , .{ .dialect = .tree_sitter });
    defer query.deinit();
    var cursor = try ts.QueryCursor.init(gpa);
    defer cursor.deinit();

    var whole: Found = .{};
    defer whole.list.deinit(gpa);
    try whole.collect(&cursor, &query, tree.rootNode(), text.items, null, false);
    try expect.equal(0, whole.pauses);
    const past = std.Io.Clock.Timestamp.now(io, .awake);
    var sliced: Found = .{};
    defer sliced.list.deinit(gpa);
    try sliced.collect(&cursor, &query, tree.rootNode(), text.items, past, false);
    try std.testing.expect(sliced.pauses > 2);
    try expect.equalSlices(u32, whole.list.items, sliced.list.items);
    var extended: Found = .{};
    defer extended.list.deinit(gpa);
    try extended.collect(&cursor, &query, tree.rootNode(), text.items, past, true);
    // Once for the matches and once for the captures.
    try expect.equal(2, extended.pauses);
    try expect.equalSlices(u32, whole.list.items, extended.list.items);
}

test "a match removed from a capture iteration gives no more captures, and the others all theirs" {
    const g = try need("json");
    const text = "{\"a\": 1, \"b\": 2, \"c\": 3}";
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, text);
    defer tree.deinit();
    var query = try ts.Query.init(gpa, g.language(), "(pair key: (string) @key value: (number) @value)", .{ .dialect = .tree_sitter });
    defer query.deinit();
    var cursor = try ts.QueryCursor.init(gpa);
    defer cursor.deinit();
    var captures = cursor.captures(io, &query, tree.rootNode(), .{ .slice = text }, .{});
    for ([_][]const u8{ "\"a\"", "\"b\"", "2", "\"c\"", "3" }) |want| {
        const event = (try captures.next()).?;
        const got = event.node().text(text);
        try std.testing.expectEqualStrings(want, got);
        // The first at its key, the last when it has nothing left to give.
        if (std.mem.eql(u8, got, "\"a\"") or std.mem.eql(u8, got, "3")) captures.remove(event.match);
    }
    try std.testing.expect(try captures.next() == null);
}

/// The lines of a parser's log.
const Log = struct {
    logger: ts.Logger = .{ .log = add },
    /// An error has no way out of the runtime: kept for the test to see.
    failed: ?anyerror = null,
    lines: [2]std.ArrayList(u8) = @splat(.empty),

    fn add(logger: *ts.Logger, kind: ts.Logger.Kind, message: []const u8) void {
        const self: *Log = @fieldParentPtr("logger", logger);
        const lines = &self.lines[@backingInt(kind)];
        lines.print(gpa, "{s}\n", .{message}) catch |err| {
            self.failed = err;
        };
    }

    fn deinit(self: *Log) void {
        for (&self.lines) |*lines| lines.deinit(gpa);
    }
};

test "a parser tells its logger what it does, and no logger it no longer has" {
    const g = try need("json");
    var log: Log = .{};
    defer log.deinit();
    const parse_lines = &log.lines[@backingInt(ts.Logger.Kind.parse)];
    const lex_lines = &log.lines[@backingInt(ts.Logger.Kind.lex)];
    {
        var parser: ts.Parser = .init();
        defer parser.deinit();
        parser.setLogger(&log.logger);
        var tree = try parse(&parser, g, "[7]");
        defer tree.deinit();
        try std.testing.expect(log.failed == null);
        try std.testing.expect(std.mem.startsWith(u8, parse_lines.items, "new_parse\n"));
        try std.testing.expect(std.mem.endsWith(u8, parse_lines.items, "\ndone\n"));
        try std.testing.expect(std.mem.find(u8, parse_lines.items, "\nlexed_lookahead sym:number, size:1\n") != null);
        try std.testing.expect(std.mem.find(u8, lex_lines.items, "consume character:'7'\n") != null);

        // Another in its place, then none.
        var second: Log = .{};
        defer second.deinit();
        const before = parse_lines.items.len;
        parser.setLogger(&second.logger);
        var again = try parse(&parser, g, "[7]");
        defer again.deinit();
        try std.testing.expectEqualStrings(parse_lines.items, second.lines[@backingInt(ts.Logger.Kind.parse)].items);
        parser.setLogger(null);
        var quiet = try parse(&parser, g, "[8]");
        defer quiet.deinit();
        try expect.equal(before, parse_lines.items.len);
        try expect.equal(before, second.lines[@backingInt(ts.Logger.Kind.parse)].items.len);
        // The parser goes with the first set again, and says nothing of it.
        parser.setLogger(&log.logger);
    }
    try std.testing.expect(std.mem.endsWith(u8, parse_lines.items, "\ndone\n"));
}

test "a parse and a tree are written as DOT graphs to the end of the caller's file" {
    if (!ts.writes_dot_graphs) return error.SkipZigTest;
    const g = try need("json");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const file = try tmp.dir.createFile(io, "graphs.dot", .{});
        defer file.close(io);
        try file.writeStreamingAll(io, "first\n");
        var parser: ts.Parser = .init();
        try parser.printDotGraphs(file);
        var tree = try parse(&parser, g, "[7]");
        defer tree.deinit();
        parser.stopDotGraphs();
        // Nothing of this one.
        var quiet = try parse(&parser, g, "[\"quiet\"]");
        defer quiet.deinit();
        try tree.printDotGraph(file);
        // Set once more: the parser's end closes it.
        try parser.printDotGraphs(file);
        parser.deinit();
        // The file is still the caller's.
        try file.writeStreamingAll(io, "last\n");
    }
    const written = try tmp.dir.readFileAlloc(io, "graphs.dot", gpa, .limited(1 << 20));
    defer gpa.free(written);
    // Windows writes a line's end as two characters.
    try std.testing.expect(std.mem.startsWith(u8, written, "first"));
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, written, "\r\n"), "last"));
    try expect.equal(1, std.mem.count(u8, written, "label=\"new_parse\""));
    try expect.equal(1, std.mem.count(u8, written, "label=\"done\""));
    // The finished tree, by the parser and by itself.
    try expect.equal(2, std.mem.count(u8, written, "digraph tree {"));
    try expect.equal(0, std.mem.count(u8, written, "quiet"));
}

test "a file that is not open gives no graphs" {
    // A Windows handle that is none is the process's own.
    if (!ts.writes_dot_graphs or builtin.target.os.tag == .windows) return error.SkipZigTest;
    const g = try need("json");
    const closed: std.Io.File = .{ .handle = -1, .flags = .{ .nonblocking = false } };
    var parser: ts.Parser = .init();
    defer parser.deinit();
    try expect.failure(error.NoDescriptor, parser.printDotGraphs(closed));
    var tree = try parse(&parser, g, "[7]");
    defer tree.deinit();
    try expect.failure(error.NoDescriptor, tree.printDotGraph(closed));
}

test "a file open for reading alone is refused for graphs, and the parser goes on without" {
    // Windows' streams take it, and lose what is written.
    if (!ts.writes_dot_graphs or builtin.target.os.tag == .windows) return error.SkipZigTest;
    const g = try need("json");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "graphs.dot", .data = "first\n" });
    const file = try tmp.dir.openFile(io, "graphs.dot", .{});
    defer file.close(io);
    var parser: ts.Parser = .init();
    defer parser.deinit();
    try expect.failure(error.NotOpenForWriting, parser.printDotGraphs(file));
    var tree = try parse(&parser, g, "[7]");
    defer tree.deinit();
    try expect.failure(error.NotOpenForWriting, tree.printDotGraph(file));
}

test "match? knows Unicode where the options give it, in either dialect" {
    const g = try need("json");
    const text = "[\"École\", \"école\", \"Ecole\"]";
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, text);
    defer tree.deinit();
    var cursor = try ts.QueryCursor.init(gpa);
    defer cursor.deinit();
    for ([_]ts.QueryText{
        .{ .dialect = .tree_sitter, .text =
        \\((string_content) @s (#match? @s "(?i)^é\\w+$"))
        },
        .{ .dialect = .neovim, .text =
        \\((string_content) @s (#match? @s "\\c^école$"))
        },
    }) |source| {
        for ([_]?*const ts.Unicode{ null, ts.unicode }, [_]usize{ 1, 2 }) |unicode, want| {
            var query = try ts.Query.init(gpa, g.language(), source.text, .{ .dialect = source.dialect, .unicode = unicode });
            defer query.deinit();
            var matches = cursor.matches(io, &query, tree.rootNode(), .{ .slice = text }, .{});
            var n: usize = 0;
            while (try matches.next()) |_| n += 1;
            try expect.equal(want, n);
        }
    }
}

test "strip! knows Unicode where the options of tags give it" {
    const g = try need("json");
    const text = "{\"ÉCOLE note\": 1}";
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, text);
    defer tree.deinit();
    var cursor = try ts.QueryCursor.init(gpa);
    defer cursor.deinit();
    for ([_]?*const ts.Unicode{ null, ts.unicode }, [_][]const u8{ "\"ÉCOLE note\"", "note\"" }) |unicode, want| {
        var tags = try ts.Tags.init(gpa, g.language(), .{ .dialect = .tree_sitter, .text =
            \\((pair key: (string) @doc value: (number) @name) @definition.pair (#strip! @doc "(?i)^\\Wécole\\s"))
        }, .{ .unicode = unicode });
        defer tags.deinit();
        var out: std.ArrayList(ts.Tag) = .empty;
        defer out.deinit(gpa);
        var docs: std.ArrayList(ts.Range) = .empty;
        defer docs.deinit(gpa);
        try tags.collect(gpa, io, &cursor, tree.rootNode(), .{ .slice = text }, &out, &docs);
        try expect.equal(1, out.items.len);
        var doc: std.Io.Writer.Allocating = .init(gpa);
        defer doc.deinit();
        try tags.docText(gpa, out.items[0], docs.items, .{ .slice = text }, &doc.writer);
        try std.testing.expectEqualStrings(want, doc.written());
    }
}

test "a canceled parse stops with error.Canceled" {
    const g = try need("c");
    var parser: ts.Parser = .init();
    defer parser.deinit();
    try parser.setLanguage(g.language());
    // Long enough that the cancel lands well before the parse could end.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..50_000) |i| try text.print(gpa, "int f{d}(int a) {{ return a * {d}; }}\n", .{ i, i });

    const Task = struct {
        fn run(p: *ts.Parser, t: []const u8) ts.Parser.ParseError!ts.Tree {
            return p.parse(io, .{ .slice = t }, null, .{});
        }
    };
    var future = io.concurrent(Task.run, .{ &parser, text.items }) catch return error.SkipZigTest;
    if (future.cancel(io)) |finished| {
        var tree = finished;
        tree.deinit();
        return error.TestUnexpectedResult;
    } else |err| try expect.equal(error.Canceled, err);

    // The parser is usable again once reset.
    parser.reset();
    var tree = try parser.parse(io, .{ .slice = "int x;" }, null, .{});
    defer tree.deinit();
    try std.testing.expect(!tree.rootNode().hasError());
}

test "injections: HTML's script and style parsed over included ranges" {
    const html = try need("html");
    const js = try need("javascript");
    const css = try need("css");
    const text = samples.find("html").?;
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var host = try parse(&parser, html, text);
    defer host.deinit();

    var query = try ts.Query.init(gpa, html.language(), html.queries.injections.?.text, .{ .dialect = html.queries.injections.?.dialect });
    defer query.deinit();
    var cursor = try ts.QueryCursor.init(gpa);
    defer cursor.deinit();
    const content = query.captureIndex("injection.content").?;

    var found_js = false;
    var found_css = false;
    var matches = cursor.matches(io, &query, host.rootNode(), .{ .slice = text }, .{});
    while (try matches.next()) |m| {
        const lang_name = (query.property(m.pattern, "injection.language", null) orelse continue).value orelse continue;
        var nodes = m.nodes(content);
        const node = nodes.next() orelse continue;
        const target = if (std.mem.eql(u8, lang_name, "javascript")) js else if (std.mem.eql(u8, lang_name, "css")) css else continue;
        try parser.setLanguage(target.language());
        try parser.setIncludedRanges(&.{node.range()});
        var injected = try parser.parse(io, .{ .slice = text }, null, .{});
        defer injected.deinit();
        const root = injected.rootNode();
        try std.testing.expect(!root.hasError());
        // Positions are absolute: the injected tree starts where the
        // content node does.
        try expect.equal(node.startByte(), root.startByte());
        if (target == js) found_js = true else found_css = true;
        try parser.setIncludedRanges(&.{});
    }
    try std.testing.expect(found_js and found_css);
}

test "injections: Markdown fences name their language, nested twice" {
    const md = try need("markdown");
    const inline_md = try need("markdown_inline");
    _ = inline_md;
    const zig = try need("zig");
    const text = "# T\n\n```zig\nconst s = \"x\";\n```\n\n```markdown\n```zig\nconst y = 2;\n```\n```\n";
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, md, text);
    defer tree.deinit();

    var query = try ts.Query.init(gpa, md.language(), md.queries.injections.?.text, .{ .dialect = md.queries.injections.?.dialect });
    defer query.deinit();
    var cursor = try ts.QueryCursor.init(gpa);
    defer cursor.deinit();
    const lang_capture = query.captureIndex("injection.language").?;
    const content = query.captureIndex("injection.content").?;

    var zig_blocks: usize = 0;
    var matches = cursor.matches(io, &query, tree.rootNode(), .{ .slice = text }, .{});
    while (try matches.next()) |m| {
        var langs = m.nodes(lang_capture);
        const lang_node = langs.next() orelse continue;
        var contents = m.nodes(content);
        const body = contents.next() orelse continue;
        const name = lang_node.text(text);
        if (std.mem.eql(u8, name, "zig")) {
            try parser.setLanguage(zig.language());
            try parser.setIncludedRanges(&.{body.range()});
            var inner = try parser.parse(io, .{ .slice = text }, null, .{});
            defer inner.deinit();
            try std.testing.expect(!inner.rootNode().hasError());
            try parser.setIncludedRanges(&.{});
            zig_blocks += 1;
        } else if (std.mem.eql(u8, name, "markdown")) {
            // The nested document: parse it as Markdown and find its fence.
            try parser.setLanguage(md.language());
            try parser.setIncludedRanges(&.{body.range()});
            var inner = try parser.parse(io, .{ .slice = text }, null, .{});
            defer inner.deinit();
            try parser.setIncludedRanges(&.{});
            var nested_cursor = try ts.QueryCursor.init(gpa);
            defer nested_cursor.deinit();
            var inner_matches = nested_cursor.matches(io, &query, inner.rootNode(), .{ .slice = text }, .{});
            while (try inner_matches.next()) |im| {
                var l = im.nodes(lang_capture);
                const ln = l.next() orelse continue;
                if (std.mem.eql(u8, ln.text(text), "zig")) zig_blocks += 1;
            }
        }
    }
    try expect.equal(@as(usize, 2), zig_blocks);
}

test "predicates filter matches: Neovim's dialect on the zig highlights" {
    const g = try need("zig");
    const text = "const Foo = struct {};\nconst bar = 1;\nconst BAZ = 2;\n";
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, text);
    defer tree.deinit();
    var query = try ts.Query.init(gpa, g.language(),
        \\((identifier) @type (#lua-match? @type "^%u%l"))
        \\((identifier) @constant (#match? @constant "^[A-Z][A-Z_0-9]+$"))
        \\((identifier) @kw (#any-of? @kw "bar" "qux"))
        \\((identifier) @not (#not-eq? @not "Foo"))
    , .{ .dialect = .neovim });
    defer query.deinit();
    var cursor = try ts.QueryCursor.init(gpa);
    defer cursor.deinit();
    var counts: [4]usize = @splat(0);
    var captures = cursor.captures(io, &query, tree.rootNode(), .{ .slice = text }, .{});
    while (try captures.next()) |e| {
        // The grammar has zero-width identifiers in places; count words.
        if (e.node().text(text).len != 0) counts[e.capture().index] += 1;
    }
    try expect.equal([_]usize{ 1, 1, 1, 2 }, counts);
}

test "captures come in the order of the text, a wildcard root's too" {
    const g = try need("json");
    const text = "[[[]], [], 1]";
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, text);
    defer tree.deinit();
    var query: ts.Query = try .init(gpa, g.language(), "(array) @list (_ (number)) @around", .{ .dialect = .tree_sitter });
    defer query.deinit();
    var cursor: ts.QueryCursor = try .init(gpa);
    defer cursor.deinit();
    var got: std.Io.Writer.Allocating = .init(gpa);
    defer got.deinit();
    var captures = cursor.captures(io, &query, tree.rootNode(), .{ .slice = text }, .{});
    while (try captures.next()) |e| {
        try got.writer.print("{s} {d}-{d}\n", .{ query.captureName(e.capture().index), e.node().startByte(), e.node().endByte() });
    }
    try std.testing.expectEqualStrings("list 0-13\naround 0-13\nlist 1-5\nlist 2-4\nlist 7-9\n", got.written());
}

/// A reader over `text` in seven-byte chunks, in `encoding`.
const Chunks = struct {
    reader: ts.Input.Reader,
    text: []const u8,

    fn init(text: []const u8, encoding: ts.Encoding) Chunks {
        return .{ .reader = .{ .read = read, .encoding = encoding }, .text = text };
    }

    fn read(reader: *const ts.Input.Reader, byte: u32, _: ts.Point) []const u8 {
        const self: *const Chunks = @fieldParentPtr("reader", reader);
        if (byte >= self.text.len) return "";
        return self.text[byte..@min(self.text.len, byte + 7)];
    }
};

/// How many matches `source` finds in `text`, read through `Chunks`.
fn countMatches(g: *const ts.Grammar, text: []const u8, encoding: ts.Encoding, source: []const u8) !usize {
    var parser: ts.Parser = .init();
    defer parser.deinit();
    try parser.setLanguage(g.language());
    const chunks: Chunks = .init(text, encoding);
    var tree = try parser.parse(io, .{ .reader = &chunks.reader }, null, .{});
    defer tree.deinit();
    var query = try ts.Query.init(gpa, g.language(), source, .{ .dialect = .tree_sitter });
    defer query.deinit();
    var cursor = try ts.QueryCursor.init(gpa);
    defer cursor.deinit();
    var count: usize = 0;
    var matches = cursor.matches(io, &query, tree.rootNode(), .{ .reader = &chunks.reader }, .{});
    while (try matches.next()) |_| count += 1;
    return count;
}

test "eq? compares whole texts from a reader, past the predicate scratch" {
    const g = try need("json");
    // Two strings longer than the 16 KiB scratch, equal but for their last byte.
    const long = 40 * 1024;
    const body = try gpa.alloc(u8, long);
    defer gpa.free(body);
    @memset(body, 'a');
    const same = try gpa.print("{{\"{s}\": \"{s}\"}}", .{ body, body });
    defer gpa.free(same);
    const differ = try gpa.dupe(u8, same);
    defer gpa.free(differ);
    differ[differ.len - 3] = 'b';

    const captures = "((pair key: (string) @k value: (string) @v) (#eq? @k @v))";
    try expect.equal(1, try countMatches(g, same, .utf8, captures));
    try expect.equal(0, try countMatches(g, differ, .utf8, captures));

    const literal = try gpa.print("((pair value: (string) @v) (#eq? @v \"\\\"{s}\\\"\"))", .{body});
    defer gpa.free(literal);
    try expect.equal(1, try countMatches(g, same, .utf8, literal));
    try expect.equal(0, try countMatches(g, differ, .utf8, literal));
}

/// A reader over `text` that finds it by point alone, as an editor that
/// stores lines does.
const Lines = struct {
    reader: ts.Input.Reader = .{ .read = read },
    text: []const u8,

    fn read(reader: *const ts.Input.Reader, _: u32, point: ts.Point) []const u8 {
        const self: *const Lines = @fieldParentPtr("reader", reader);
        var lines = std.mem.splitScalar(u8, self.text, '\n');
        for (0..point.row) |_| _ = lines.next() orelse return "";
        const start = lines.index orelse return "";
        _ = lines.next();
        // The line with its newline.
        const line = self.text[start .. lines.index orelse self.text.len];
        return line[@min(point.column, line.len)..];
    }
};

test "a reader may find text by point alone: predicates, tags and layers give it each byte's" {
    const g = try need("json");
    const text = "[\"first\",\n  \"second\",\n  [\"json\",\n   \"second\"],\n {\"json\": 12}]";
    const lines: Lines = .{ .text = text };
    const input: ts.Input = .{ .reader = &lines.reader };
    var parser: ts.Parser = .init();
    defer parser.deinit();
    try parser.setLanguage(g.language());
    var tree = try parser.parse(io, input, null, .{});
    defer tree.deinit();
    var cursor = try ts.QueryCursor.init(gpa);
    defer cursor.deinit();
    const cases = [_]struct { usize, []const u8 }{
        .{ 2, "((string) @s (#eq? @s \"\\\"second\\\"\"))" },
        .{ 2, "((string) @s (#match? @s \"^.second\"))" },
        .{ 2, "((string) @s (#lua-match? @s \"^.second\"))" },
        // From the first line of the node to its last.
        .{ 1, "((array (array) @a) (#match? @a \"^.*json[^:]*second..$\"))" },
        .{ 1, "((document (array . (string) (string) @a (array (string) @b))) (#eq? @a @b))" },
    };
    for (cases) |case| {
        var query = try ts.Query.init(gpa, g.language(), case[1], .{ .dialect = .neovim });
        defer query.deinit();
        var count: usize = 0;
        var matches = cursor.matches(io, &query, tree.rootNode(), input, .{});
        while (try matches.next()) |_| count += 1;
        try expect.equal(case[0], count);
    }

    var tags = try ts.Tags.init(gpa, g.language(), .{ .dialect = .tree_sitter, .text = "((pair key: (string) @doc value: (number) @name) @definition.pair)" }, .{});
    defer tags.deinit();
    var out: std.ArrayList(ts.Tag) = .empty;
    defer out.deinit(gpa);
    var docs: std.ArrayList(ts.Range) = .empty;
    defer docs.deinit(gpa);
    try tags.collect(gpa, io, &cursor, tree.rootNode(), input, &out, &docs);
    var buffer: [16]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try tags.docText(gpa, out.items[0], docs.items, input, &w);
    try std.testing.expectEqualStrings("\"json\"", w.buffered());

    var host = g.*;
    host.queries = .{ .injections = .{ .dialect = .neovim, .text =
        \\(pair key: (string (string_content) @injection.language) value: (number) @injection.content)
    } };
    const names: Names = .{};
    var layers: ts.Layers = try .init(gpa, &host, &names.resolver, .{});
    defer layers.deinit();
    _ = try layers.update(io, input, .everything, .{});
    try expect.equal(2, layers.all().len);
    try std.testing.expectEqualStrings("12", text[layers.all()[1].ranges[0].start_byte..layers.all()[1].ranges[0].end_byte]);
}

test "eq? and any-of? compare UTF-16 text with UTF-8 literals, astral code points too" {
    const g = try need("json");
    const utf8 = "{\"k\": \"h\u{e9}llo \u{1f600}\"}";
    var units: [64]u16 = undefined;
    const n = try std.unicode.utf8ToUtf16Le(&units, utf8);
    // utf8ToUtf16Le stores each unit little-endian: these bytes are UTF-16LE.
    const text = std.mem.sliceAsBytes(units[0..n]);
    try expect.equal(1, try countMatches(g, text, .utf16le, "((string) @s (#eq? @s \"\\\"h\u{e9}llo \u{1f600}\\\"\"))"));
    try expect.equal(0, try countMatches(g, text, .utf16le, "((string) @s (#eq? @s \"\\\"h\u{e9}llo \u{1f601}\\\"\"))"));
    try expect.equal(1, try countMatches(g, text, .utf16le, "((string) @s (#any-of? @s \"x\" \"\\\"k\\\"\"))"));
}

test "a cursor's range that is empty or inverted matches nothing, whatever range it had" {
    const g = try need("json");
    const text = "[1, 2, 3]";
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, text);
    defer tree.deinit();
    var query = try ts.Query.init(gpa, g.language(), "(number) @n", .{ .dialect = .tree_sitter });
    defer query.deinit();
    const max = std.math.maxInt(u32);
    const cases = [_]struct { u32, u32, usize }{
        .{ 0, 5, 2 }, .{ 9, 7, 0 }, .{ 0, 5, 2 }, .{ 0, 0, 0 }, .{ 0, max, 3 }, .{ 4, 0, 0 }, .{ 4, 9, 2 },
    };
    const Setter = enum { bytes, points, containing_bytes, containing_points };
    for ([_]Setter{ .bytes, .points, .containing_bytes, .containing_points }) |setter| {
        var cursor = try ts.QueryCursor.init(gpa);
        defer cursor.deinit();
        for (cases) |case| {
            const start, const end, const expected = case;
            // One line: a column is a byte.
            const from: ts.Point = .{ .column = start };
            const to: ts.Point = if (end == max) .{ .row = max, .column = max } else .{ .column = end };
            switch (setter) {
                .bytes => cursor.setByteRange(start, end),
                .points => cursor.setPointRange(from, to),
                .containing_bytes => cursor.setContainingByteRange(start, end),
                .containing_points => cursor.setContainingPointRange(from, to),
            }
            var count: usize = 0;
            var matches = cursor.matches(io, &query, tree.rootNode(), .{ .slice = text }, .{});
            while (try matches.next()) |_| count += 1;
            try expect.equal(expected, count);
        }
    }
}

test "tree-sitter's eq? compares two captures' nodes pair by pair" {
    const g = try need("json");
    const pairs = "((object . (pair key: (_) @k value: (_) @v) . (pair key: (_) @k value: (_) @v)) ";
    const equal = "{\"a\": \"a\", \"b\": \"b\"}";
    const half = "{\"a\": \"a\", \"b\": \"c\"}";
    const none = "{\"a\": \"b\", \"b\": \"a\"}";
    const cases = [_]struct { usize, []const u8, []const u8 }{
        .{ 1, equal, pairs ++ "(#eq? @k @v))" },
        .{ 0, half, pairs ++ "(#eq? @k @v))" },
        .{ 1, half, pairs ++ "(#any-eq? @k @v))" },
        .{ 0, none, pairs ++ "(#any-eq? @k @v))" },
        .{ 0, half, pairs ++ "(#not-eq? @k @v))" },
        .{ 1, none, pairs ++ "(#not-eq? @k @v))" },
        // A capture with no node to pair fails both.
        .{ 0, "[1]", "((array . (number) @a (string)? @b) (#not-eq? @a @b))" },
        .{ 0, "[1]", "((array . (number) @a (string)? @b) (#eq? @a @b))" },
        .{ 1, "[1, \"1\"]", "((array . (number) @a . (string) @b) (#not-eq? @a @b))" },
    };
    for (cases) |case| try expect.equal(case[0], try countMatches(g, case[1], .utf8, case[2]));
}

test "match? reads a UTF-16 text whole, past the predicate scratch" {
    const g = try need("json");
    // Longer in UTF-16, and in UTF-8, than the 16 KiB scratch.
    const body: [20_000]u8 = @splat('a');
    const utf8 = try gpa.print("[\"{s}z\"]", .{&body});
    defer gpa.free(utf8);
    const units = try gpa.alloc(u16, utf8.len);
    defer gpa.free(units);
    const n = try std.unicode.utf8ToUtf16Le(units, utf8);
    // utf8ToUtf16Le stores each unit little-endian: these bytes are UTF-16LE.
    const utf16 = std.mem.sliceAsBytes(units[0..n]);
    for ([_]struct { usize, []const u8 }{
        .{ 1, "((string) @s (#match? @s \"^[^z]*z\\\"$\"))" },
        .{ 0, "((string) @s (#match? @s \"a$\"))" },
    }) |case| {
        try expect.equal(case[0], try countMatches(g, utf8, .utf8, case[1]));
        try expect.equal(case[0], try countMatches(g, utf16, .utf16le, case[1]));
    }
}

test "a field before a predicate is a syntax error at the field (libs/tree-sitter.patch)" {
    const g = try need("json");
    // Found by the query-source fuzz target: upstream wrote the field one
    // past its steps (UPSTREAM.md).
    const source = "(pair key: (#set! x))";
    var diagnostic: ts.QueryDiagnostic = .{};
    try expect.failure(error.Syntax, ts.Query.initDiagnostic(gpa, g.language(), source, .{ .dialect = .tree_sitter }, &diagnostic));
    try expect.equal(std.mem.find(u8, source, "key").?, diagnostic.offset);
}

test "a suffix after a group of predicates alone is a syntax error at the suffix (libs/tree-sitter.patch)" {
    const g = try need("json");
    // Such a group adds no step: upstream captured and repeated the one past its steps (UPSTREAM.md).
    for ([_][]const u8{ "((#set! x))", "[(#set! x)]", "([(#set! x)])", "[((#set! x))]", "(string) ((#set! x) (#set! y))" }) |group| {
        for ([_][]const u8{ "@a", "+", "*", "?" }) |suffix| {
            for ([_][]const u8{ "", " " }) |space| {
                const source = try std.mem.concat(gpa, u8, &.{ group, space, suffix });
                defer gpa.free(source);
                var diagnostic: ts.QueryDiagnostic = .{};
                try expect.failure(error.Syntax, ts.Query.initDiagnostic(gpa, g.language(), source, .{ .dialect = .tree_sitter }, &diagnostic));
                try expect.equal(group.len + space.len, diagnostic.offset);
            }
        }
    }
    // A node beside the predicate is what the suffix takes.
    try expect.equal(2, try countMatches(g, "[\"a\", \"b\"]", .utf8, "((string) (#set! x)) @a"));
}

test "+ after what can be left out matches as * does (libs/tree-sitter.patch)" {
    const g = try need("json");
    // Upstream followed such a repeat back to its start for ever, compiling the query or, below a
    // node, matching it (UPSTREAM.md).
    const text = "{\"a\": [1, [2, \"b\"], \"c\"], \"d\": null}";
    for ([_]struct { usize, []const u8 }{
        .{ 39, "((number)?)" },
        .{ 39, "((number)*)" },
        .{ 48, "[_*]" },
        .{ 41, "((number)? (string)?)" },
        .{ 2, "(array ((number)?)#)" },
        .{ 2, "(array ((number)* (string)?)# @a)" },
    }) |case| {
        for ([_]u8{ '+', '*' }) |repeat| {
            // The repeat stands where `#` does, or at the end.
            const source = if (std.mem.findScalar(u8, case[1], '#')) |at|
                try gpa.print("{s}{c}{s}", .{ case[1][0..at], repeat, case[1][at + 1 ..] })
            else
                try gpa.print("{s}{c}", .{ case[1], repeat });
            defer gpa.free(source);
            try expect.equal(case[0], try countMatches(g, text, .utf8, source));
        }
    }
}

test "a predicate in an alternation holds for the pattern and is no branch (libs/tree-sitter.patch)" {
    const g = try need("json");
    // Upstream gave it a branch without a step, which matched at every node or led to itself.
    const text = "[1, 2, \"a\", null]";
    for ([_]struct { usize, []const u8 }{
        .{ 2, "[(number) (#set! x)]" },
        .{ 2, "[(#set! x) (number)]" },
        .{ 3, "[(number) (#set! x) (string)]" },
        .{ 3, "[(#set! x) (#set! y) (number) (string)] @a" },
        .{ 1, "([(number) @n (#eq? @n \"1\")])" },
    }) |case| try expect.equal(case[0], try countMatches(g, text, .utf8, case[1]));
}

test "a passed-through predicate is read with Query.predicates, one the dialect knows too" {
    const g = try need("json");
    const source = "((string) @s (#my-check? @s \"x\") (#match? @s \"\\\\p{L}\")) ((number) @n (#eq? @n \"1\"))";
    var query = try ts.Query.init(gpa, g.language(), source, .{ .dialect = .tree_sitter, .passthrough = &.{ "my-check?", "match?" } });
    defer query.deinit();
    const passed = query.predicates(0);
    try expect.equal(2, passed.len);
    try std.testing.expectEqualStrings("my-check?", passed[0].name);
    try expect.equal(2, passed[0].args.len);
    try expect.equal(query.captureIndex("s").?, passed[0].args[0].capture);
    try std.testing.expectEqualStrings("x", passed[0].args[1].string);
    try std.testing.expectEqualStrings("match?", passed[1].name);
    try std.testing.expectEqualStrings("\\p{L}", passed[1].args[1].string);
    // One that is not listed is evaluated.
    try expect.equal(0, query.predicates(1).len);
}

fn compileQueryOnce(allocator: std.mem.Allocator, lang: ts.Language, source: []const u8) !void {
    var query = try ts.Query.init(allocator, lang, source, .{ .dialect = .tree_sitter, .passthrough = &.{"my-check?"} });
    query.deinit();
}

test "compiling a query frees everything it took when memory runs out" {
    const g = try need("json");
    const source =
        \\((string) @s (#set! kind text) (#is? a) (#is-not? b) (#offset! @s 0 1 0 -1) (#my-check? @s "x")
        \\  (#eq? @s "a") (#any-of? @s "a" "b") (#match? @s "^[a-z]\\d"))
        \\((number) @n (#match? @n "[0-9]"))
    ;
    try std.testing.checkAllAllocationFailures(gpa, compileQueryOnce, .{ g.language(), source });
}

test "a predicate error names its predicate from the caller's source" {
    const g = try need("json");
    const cases = [_]struct { ts.Query.Error, []const u8, []const u8 }{
        .{ error.UnsupportedPredicate, "nope?", "(null) @n ((string) @s (#nope? @s))" },
        .{ error.InvalidPredicate, "eq?", "(null) @n ((string) @s (#eq? @s))" },
        .{ error.InvalidPattern, "match?", "(null) @n ((string) @s (#match? @s \"(\"))" },
    };
    for (cases) |case| {
        const source = case[2];
        var diagnostic: ts.QueryDiagnostic = .{};
        try expect.failure(case[0], ts.Query.initDiagnostic(gpa, g.language(), source, .{ .dialect = .tree_sitter }, &diagnostic));
        try std.testing.expectEqualStrings(case[1], diagnostic.predicate);
        try expect.equal(1, diagnostic.pattern);
        // The name lies in the source: nothing of the query outlives the error.
        try expect.equal(std.mem.find(u8, source, case[1]).?, @intFromPtr(diagnostic.predicate.ptr) - @intFromPtr(source.ptr));
    }
}

test "tags: references in Rust" {
    const g = try need("rust");
    const text = g.queries.tags orelse return error.SkipZigTest;
    const source = "fn area(w: i32, h: i32) -> i32 { w * h }\nfn main() { let _ = area(2, 3); }\n";
    var tags = try ts.Tags.init(gpa, g.language(), text, .{ .locals = g.queries.locals });
    defer tags.deinit();
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, source);
    defer tree.deinit();
    var cursor = try ts.QueryCursor.init(gpa);
    defer cursor.deinit();
    var out: std.ArrayList(ts.Tag) = .empty;
    defer out.deinit(gpa);
    var docs: std.ArrayList(ts.Range) = .empty;
    defer docs.deinit(gpa);
    try tags.collect(gpa, io, &cursor, tree.rootNode(), .{ .slice = source }, &out, &docs);
    var calls: usize = 0;
    for (out.items) |t| {
        if (t.role != .reference) continue;
        try std.testing.expectEqualStrings("call", t.kind);
        try std.testing.expectEqualStrings("area", source[t.name.start_byte..t.name.end_byte]);
        calls += 1;
    }
    try expect.equal(1, calls);
}

/// The tags of `source` under `tags`, with their docs.
fn collectTags(g: *const ts.Grammar, tags: *const ts.Tags, source: []const u8, out: *std.ArrayList(ts.Tag), docs: *std.ArrayList(ts.Range)) !void {
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, source);
    defer tree.deinit();
    var cursor = try ts.QueryCursor.init(gpa);
    defer cursor.deinit();
    try tags.collect(gpa, io, &cursor, tree.rootNode(), .{ .slice = source }, out, docs);
}

test "tags: JavaScript docs selected by select-adjacent! and cleaned by strip!" {
    const g = try need("javascript");
    const text = g.queries.tags orelse return error.SkipZigTest;
    var tags = try ts.Tags.init(gpa, g.language(), text, .{});
    defer tags.deinit();
    const source = "// unrelated\n\n/** Adds. */\n// Twice.\nfunction add() {}\n";
    var out: std.ArrayList(ts.Tag) = .empty;
    defer out.deinit(gpa);
    var docs: std.ArrayList(ts.Range) = .empty;
    defer docs.deinit(gpa);
    try collectTags(g, &tags, source, &out, &docs);
    const add = for (out.items) |t| {
        if (t.role == .definition and std.mem.eql(u8, source[t.name.start_byte..t.name.end_byte], "add")) break t;
    } else return error.TestUnexpectedResult;
    // The comment above the blank line is not adjacent.
    try expect.equal(2, add.docs.len);
    var buffer: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try tags.docText(gpa, add, docs.items, .{ .slice = source }, &w);
    // tags.rs's strip! for JavaScript leaves a block comment's closing `*/`.
    try std.testing.expectEqualStrings("Adds. */\nTwice.", w.buffered());
}

test "tags: a pattern's last strip! counts, and one that does not compile refuses the query" {
    const g = try need("json");
    const refused =
        \\((pair key: (string) @doc value: (number) @name) @definition.pair
        \\  (#strip! @doc "^//") (#strip! @doc "\\p{L}"))
    ;
    try expect.failure(error.InvalidPattern, ts.Tags.init(gpa, g.language(), .{ .dialect = .tree_sitter, .text = refused }, .{}));

    const both =
        \\((pair key: (string) @doc value: (number) @name) @definition.pair
        \\  (#strip! @doc "a") (#strip! @doc "b"))
    ;
    var tags = try ts.Tags.init(gpa, g.language(), .{ .dialect = .tree_sitter, .text = both }, .{});
    defer tags.deinit();
    const source = "{\"abc\": 1}";
    var out: std.ArrayList(ts.Tag) = .empty;
    defer out.deinit(gpa);
    var docs: std.ArrayList(ts.Range) = .empty;
    defer docs.deinit(gpa);
    try collectTags(g, &tags, source, &out, &docs);
    try expect.equal(1, out.items.len);
    var buffer: [16]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try tags.docText(gpa, out.items[0], docs.items, .{ .slice = source }, &w);
    try std.testing.expectEqualStrings("\"ac\"", w.buffered());
}

test "tags: (#is-not? local) drops names a locals query defines in scope, as far as scopes inherit" {
    const g = try need("python");
    const tags_query: ts.QueryText = .{ .dialect = .tree_sitter, .text =
        \\((call function: (identifier) @name) @reference.call
        \\  (#is-not? local))
    };
    const source =
        \\def f(g):
        \\    g()
        \\    h()
        \\    def inner():
        \\        g()
        \\g()
        \\
    ;
    // Called names left: with inheriting scopes, `inner` sees `f`'s `g`;
    // without, it does not.
    const cases = [_]struct { []const u8, []const []const u8 }{
        .{
            \\(function_definition) @local.scope
            \\(parameters (identifier) @local.definition)
            ,
            &.{ "h", "g" },
        },
        .{
            \\((function_definition) @local.scope
            \\  (#set! local.scope-inherits false))
            \\(parameters (identifier) @local.definition)
            ,
            &.{ "h", "g", "g" },
        },
    };
    for (cases) |case| {
        var tags = try ts.Tags.init(gpa, g.language(), tags_query, .{ .locals = .{ .dialect = .tree_sitter, .text = case[0] } });
        defer tags.deinit();
        var out: std.ArrayList(ts.Tag) = .empty;
        defer out.deinit(gpa);
        var docs: std.ArrayList(ts.Range) = .empty;
        defer docs.deinit(gpa);
        try collectTags(g, &tags, source, &out, &docs);
        try expect.equal(case[1].len, out.items.len);
        for (out.items, case[1]) |t, name| try std.testing.expectEqualStrings(name, source[t.name.start_byte..t.name.end_byte]);
    }
}

test "tags: definitions in C, Swift and C#" {
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "c", "int area(int w, int h) { return w * h; }\nstruct point { int x; };\n", "area" },
        .{ "swift", "class Shape { func area() -> Double { return 0 } }\n", "Shape" },
        .{ "c_sharp", "namespace N { class Shape { int Area() { return 0; } } }\n", "Shape" },
    };
    var any = false;
    for (cases) |case| {
        const g = grammar(case[0]) orelse continue;
        const text = g.queries.tags orelse continue;
        any = true;
        var tags = try ts.Tags.init(gpa, g.language(), text, .{ .locals = g.queries.locals });
        defer tags.deinit();
        var parser: ts.Parser = .init();
        defer parser.deinit();
        var tree = try parse(&parser, g, case[1]);
        defer tree.deinit();
        var cursor = try ts.QueryCursor.init(gpa);
        defer cursor.deinit();
        var out: std.ArrayList(ts.Tag) = .empty;
        defer out.deinit(gpa);
        var docs: std.ArrayList(ts.Range) = .empty;
        defer docs.deinit(gpa);
        try tags.collect(gpa, io, &cursor, tree.rootNode(), .{ .slice = case[1] }, &out, &docs);
        var found = false;
        for (out.items) |t| {
            const name = case[1][t.name.start_byte..t.name.end_byte];
            if (t.role == .definition and std.mem.eql(u8, name, case[2])) found = true;
        }
        if (!found) {
            std.debug.print("{s}: no definition of {s} among {d} tags\n", .{ case[0], case[2], out.items.len });
            return error.TestUnexpectedResult;
        }
    }
    if (!any) return error.SkipZigTest;
}

test "the allocator seam balances: a parse, an edit and a query" {
    const g = try need("json");
    ts.setAllocator(gpa);
    defer ts.resetAllocator();
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, "[1, 2, {\"a\": 3}]");
    defer tree.deinit();
    var query = try ts.Query.init(gpa, g.language(), "(number) @n", .{ .dialect = .tree_sitter });
    defer query.deinit();
    var cursor = try ts.QueryCursor.init(gpa);
    defer cursor.deinit();
    var matches = cursor.matches(io, &query, tree.rootNode(), .{ .slice = "[1, 2, {\"a\": 3}]" }, .{});
    var n: usize = 0;
    while (try matches.next()) |_| n += 1;
    try expect.equal(@as(usize, 3), n);
    const s = try sexp(tree.rootNode());
    gpa.free(s);
}

// ---------------------------------------------------------------------------
// Fuzz targets, as shakedown properties, on the json grammar
// ---------------------------------------------------------------------------

/// `n` at most `max` bytes, each from `alphabet`.
fn drawn(case: *shakedown.Case, alphabet: []const u8, max: usize) ![]u8 {
    const s = case.source;
    const out = try case.gpa.alloc(u8, shakedown.gen.intRange(s, usize, 0, max));
    for (out) |*b| b.* = alphabet[shakedown.gen.intRange(s, usize, 0, alphabet.len - 1)];
    return out;
}

/// A reader over `text` in pieces whose lengths the case draws. Pieces end
/// on code-unit boundaries, as `Input.Reader` requires; `text` holds no
/// surrogate pairs or multi-byte UTF-8 to split.
const Drawn = struct {
    reader: ts.Input.Reader,
    text: []const u8,
    /// Where each piece ends, ascending, the last at `text.len`.
    ends: []const usize,

    fn init(case: *shakedown.Case, text: []const u8, encoding: ts.Encoding) !Drawn {
        const unit: usize = if (encoding == .utf8) 1 else 2;
        var ends: std.ArrayList(usize) = .empty;
        var at: usize = 0;
        while (at < text.len) {
            at += unit * shakedown.gen.intRange(case.source, usize, 1, @min((text.len - at) / unit, 8));
            try ends.append(case.gpa, at);
        }
        return .{ .reader = .{ .read = read, .encoding = encoding }, .text = text, .ends = ends.items };
    }

    fn read(reader: *const ts.Input.Reader, byte: u32, _: ts.Point) []const u8 {
        const self: *const Drawn = @fieldParentPtr("reader", reader);
        // The first piece ending after `byte`.
        const i = std.sort.upperBound(usize, self.ends, @as(usize, byte), order);
        if (i == self.ends.len) return "";
        return self.text[byte..self.ends[i]];
    }

    fn order(byte: usize, end: usize) std.math.Order {
        return std.math.order(byte, end);
    }
};

/// Any bytes parse without fault, and read in any pieces they parse to the
/// same tree.
fn parsesAnyBytes(g: *const ts.Grammar, case: *shakedown.Case) !void {
    const text = try drawn(case, "{}[]\":,0123456789.eE+-truefalsn \n\\\x00\xff", 200);
    case.note("\"{s}\"", .{text});
    var parser: ts.Parser = .init();
    defer parser.deinit();
    try parser.setLanguage(g.language());
    var whole = try parser.parseSlice(text, null);
    defer whole.deinit();
    try std.testing.expect(whole.rootNode().endByte() <= text.len);
    const pieces: Drawn = try .init(case, text, .utf8);
    var read = try parser.parse(io, .{ .reader = &pieces.reader }, null, .{});
    defer read.deinit();
    const a = try sexp(whole.rootNode());
    defer gpa.free(a);
    const b = try sexp(read.rootNode());
    defer gpa.free(b);
    try std.testing.expectEqualStrings(a, b);
}

test "fuzz: parseSlice takes any bytes, and a reader in any pieces parses the same tree" {
    const g = try need("json");
    try shakedown.check(gpa, g, parsesAnyBytes, .{ .cases = 1000, .seed = 0x750 });
}

/// Any query source compiles or is refused, in either dialect, and one that compiles is matched to
/// its end.
fn compilesOrRefuses(g: *const ts.Grammar, case: *shakedown.Case) !void {
    const pieces = [_][]const u8{
        "(",       ")",                 "[",       "]",        "@a",          "@b",         " ",
        "(pair",   "(string",           "(object", "(number",  "key:",        "value:",     "_",
        "#eq?",    "#not-eq?",          "#match?", "#any-of?", "#lua-match?", "#contains?", "#set!",
        "#strip!", "#select-adjacent!", "#is?",    "\"x\"",    "\"^%a+\"",    "\"(?i)a\"",  "\"[\"",
        "*",       "+",                 "?",       "!",        ".",           "\"",         "#any-eq?",
    };
    var text: std.ArrayList(u8) = .empty;
    for (0..shakedown.gen.intRange(case.source, usize, 0, 24)) |_| {
        try text.appendSlice(case.gpa, pieces[shakedown.gen.intRange(case.source, usize, 0, pieces.len - 1)]);
    }
    const dialect: ts.Dialect = if (shakedown.gen.boolean(case.source)) .neovim else .tree_sitter;
    case.note("{t}: {s}", .{ dialect, text.items });
    var query = ts.Query.init(gpa, g.language(), text.items, .{ .dialect = dialect }) catch return;
    defer query.deinit();
    var parser: ts.Parser = .init();
    defer parser.deinit();
    try parser.setLanguage(g.language());
    const chunks: Chunks = .init("{\"a\": [1, [\"x\"]]}", .utf8);
    var tree = try parser.parse(io, .{ .reader = &chunks.reader }, null, .{});
    defer tree.deinit();
    var cursor = try ts.QueryCursor.init(gpa);
    defer cursor.deinit();
    // Repeats inside repeats have more ways to match than a test has time for.
    cursor.setMatchLimit(32);
    var matches = cursor.matches(io, &query, tree.rootNode(), .{ .reader = &chunks.reader }, .{});
    while (try matches.next()) |_| {}
}

test "fuzz: a query source compiles and matches to its end, or is refused" {
    const g = try need("json");
    try shakedown.check(gpa, g, compilesOrRefuses, .{ .cases = 100_000, .seed = 0x9e7 });
}

/// `eq?` between a pair's key and value holds exactly for the pairs whose
/// texts are equal, read whole from a slice, from a reader in any pieces,
/// and from UTF-16.
fn eqMatchesText(g: *const ts.Grammar, case: *shakedown.Case) !void {
    const s = case.source;
    var text: std.ArrayList(u8) = .empty;
    var equal: usize = 0;
    try text.append(case.gpa, '{');
    const pairs = shakedown.gen.intRange(s, usize, 0, 6);
    for (0..pairs) |i| {
        // Strings around the 16 KiB predicate scratch, alike for a long run.
        const len = if (shakedown.gen.boolean(s)) shakedown.gen.intRange(s, usize, 0, 8) else shakedown.gen.intRange(s, usize, 16 * 1024 - 8, 16 * 1024 + 8);
        const key = try case.gpa.alloc(u8, len);
        @memset(key, 'k');
        const value = try case.gpa.dupe(u8, key);
        if (len != 0 and shakedown.gen.boolean(s)) value[shakedown.gen.intRange(s, usize, 0, len - 1)] = 'v';
        if (std.mem.eql(u8, key, value)) equal += 1;
        if (i != 0) try text.append(case.gpa, ',');
        try text.print(case.gpa, "\"{s}\":\"{s}\"", .{ key, value });
    }
    try text.append(case.gpa, '}');
    case.note("{d} pairs, {d} equal", .{ pairs, equal });

    const source = "((pair key: (string) @k value: (string) @v) (#eq? @k @v))";
    var units = try case.gpa.alloc(u16, text.items.len);
    const n = try std.unicode.utf8ToUtf16Le(units, text.items);
    // utf8ToUtf16Le stores each unit little-endian: these bytes are UTF-16LE.
    const utf16 = std.mem.sliceAsBytes(units[0..n]);
    for ([_]struct { []const u8, ts.Encoding, bool }{
        .{ text.items, .utf8, false },
        .{ text.items, .utf8, true },
        .{ utf16, .utf16le, true },
    }) |form| {
        var parser: ts.Parser = .init();
        defer parser.deinit();
        try parser.setLanguage(g.language());
        const pieces: Drawn = try .init(case, form[0], form[1]);
        const input: ts.Input = if (form[2]) .{ .reader = &pieces.reader } else .{ .slice = form[0] };
        var tree = try parser.parse(io, input, null, .{});
        defer tree.deinit();
        var query = try ts.Query.init(gpa, g.language(), source, .{ .dialect = .tree_sitter });
        defer query.deinit();
        var cursor = try ts.QueryCursor.init(gpa);
        defer cursor.deinit();
        var count: usize = 0;
        var matches = cursor.matches(io, &query, tree.rootNode(), input, .{});
        while (try matches.next()) |_| count += 1;
        try expect.equal(equal, count);
    }
}

test "fuzz: eq? holds exactly for equal texts, from a slice, a reader in pieces and UTF-16" {
    const g = try need("json");
    try shakedown.check(gpa, g, eqMatchesText, .{ .cases = 200, .seed = 0xe9 });
}

// ---------------------------------------------------------------------------
// Layers
// ---------------------------------------------------------------------------

/// Injections resolved to the selected grammars by name, some renamed.
const Names = struct {
    resolver: ts.InjectionResolver = .{ .resolve = resolve },
    renames: []const [2][]const u8 = &.{},

    fn resolve(r: *const ts.InjectionResolver, name: []const u8) ?*const ts.Grammar {
        const self: *const Names = @fieldParentPtr("resolver", r);
        for (self.renames) |pair| if (std.mem.eql(u8, pair[0], name)) return grammar(pair[1]);
        return grammar(name);
    }
};

/// The text of each layer of `name`, its ranges joined, in layer order.
fn layerTexts(layers: *const ts.Layers, text: []const u8, name: []const u8, buffer: [][]const u8) [][]const u8 {
    var n: usize = 0;
    for (layers.all()) |l| {
        if (!std.mem.eql(u8, l.grammar.name, name)) continue;
        buffer[n] = text[l.ranges[0].start_byte..l.ranges[l.ranges.len - 1].end_byte];
        n += 1;
    }
    return buffer[0..n];
}

fn countLayers(layers: *const ts.Layers, name: []const u8) usize {
    var n: usize = 0;
    for (layers.all()) |l| n += @intFromBool(std.mem.eql(u8, l.grammar.name, name));
    return n;
}

fn layerOf(layers: *const ts.Layers, name: []const u8) ?ts.Layer {
    for (layers.all()) |l| if (std.mem.eql(u8, l.grammar.name, name)) return l;
    return null;
}

test "layers: HTML scripts by type (gsub!) and as modules, styles in elements and attributes" {
    const html = try need("html");
    _ = try need("javascript");
    _ = try need("css");
    const names: Names = .{};
    const text = "<html><script type=\"text/javascript\">let a = 1;</script><script type=\"module\">b();</script><style>p { color: red; }</style><p style=\"color: blue\">x</p></html>";
    var layers: ts.Layers = try .init(gpa, html, &names.resolver, .{});
    defer layers.deinit();
    const changed = try layers.update(io, .{ .slice = text }, .everything, .{});
    try expect.equalSlices(ts.Range, &.{.everything}, changed);
    var buffer: [8][]const u8 = undefined;
    const scripts = layerTexts(&layers, text, "javascript", &buffer);
    try expect.equal(2, scripts.len);
    try std.testing.expectEqualStrings("let a = 1;", scripts[0]);
    try std.testing.expectEqualStrings("b();", scripts[1]);
    const styles = layerTexts(&layers, text, "css", &buffer);
    try expect.equal(2, styles.len);
    try std.testing.expectEqualStrings("p { color: red; }", styles[0]);
    try std.testing.expectEqualStrings("color: blue", styles[1]);
    for (layers.all()[1..]) |l| {
        try expect.equal(@as(?u32, layers.all()[0].id), l.parent);
        // Positions are absolute: the tree starts where its range does.
        try expect.equal(l.ranges[0].start_byte, l.tree.rootNode().startByte());
    }
}

test "layers: Markdown front matter by rows (offset!), inline text, fences nested twice, combined HTML blocks" {
    const md = try need("markdown");
    _ = try need("markdown_inline");
    _ = try need("zig");
    _ = try need("html");
    _ = try need("json");
    // No YAML grammar in the test set: its layer is parsed as JSON.
    const names: Names = .{ .renames = &.{.{ "yaml", "json" }} };
    const text = "---\ntitle: x\n---\n\n# T *e*\n\n```zig\nconst s = 1;\n```\n\n````markdown\n```zig\nconst y = 2;\n```\n````\n\n<div>\nhi\n</div>\n\npara\n\n<div>\nyo\n</div>\n";
    var layers: ts.Layers = try .init(gpa, md, &names.resolver, .{});
    defer layers.deinit();
    _ = try layers.update(io, .{ .slice = text }, .everything, .{});
    var buffer: [8][]const u8 = undefined;
    // `(#offset! @injection.content 1 0 -1 0)`: the lines between the fences.
    try std.testing.expectEqualStrings("title: x\n", layerTexts(&layers, text, "json", &buffer)[0]);
    const inline_texts = layerTexts(&layers, text, "markdown_inline", &buffer);
    try expect.equal(2, inline_texts.len);
    try std.testing.expectEqualStrings("T *e*", inline_texts[0]);
    try std.testing.expectEqualStrings("para", inline_texts[1]);
    const zig_texts = layerTexts(&layers, text, "zig", &buffer);
    try expect.equal(2, zig_texts.len);
    try std.testing.expectEqualStrings("const s = 1;\n", zig_texts[0]);
    try std.testing.expectEqualStrings("const y = 2;\n", zig_texts[1]);
    var depths: [2]u8 = undefined;
    var n: usize = 0;
    for (layers.all()) |l| if (std.mem.eql(u8, l.grammar.name, "zig")) {
        try std.testing.expect(!l.tree.rootNode().hasError());
        depths[n] = l.depth;
        n += 1;
    };
    try expect.equal([2]u8{ 1, 2 }, depths);
    // `injection.combined`: both blocks, one tree.
    const html_layer = layerOf(&layers, "html").?;
    try expect.equal(2, html_layer.ranges.len);
    try expect.equal(1, countLayers(&layers, "html"));
    try std.testing.expect(!html_layer.tree.rootNode().hasError());
}

/// `text[0..at] ++ insert ++ text[at + remove..]`, and the edit saying so
/// (one line: columns are bytes).
fn splice(buffer: []u8, text: []const u8, at: u32, remove: u32, insert: []const u8) struct { []const u8, ts.InputEdit } {
    @memcpy(buffer[0..at], text[0..at]);
    @memcpy(buffer[at..][0..insert.len], insert);
    const rest = text[at + remove ..];
    @memcpy(buffer[at + insert.len ..][0..rest.len], rest);
    const new_end: u32 = at + @as(u32, @intCast(insert.len));
    return .{ buffer[0 .. at + insert.len + rest.len], .{
        .start_byte = at,
        .old_end_byte = at + remove,
        .new_end_byte = new_end,
        .start_point = .{ .column = at },
        .old_end_point = .{ .column = at + remove },
        .new_end_point = .{ .column = new_end },
    } };
}

test "layers: an edit parses again only the layers it touches, and an injection that goes is removed" {
    const html = try need("html");
    _ = try need("javascript");
    _ = try need("css");
    const names: Names = .{};
    const text = "<script>let a = 1;</script><style>p { color: red; }</style>";
    var layers: ts.Layers = try .init(gpa, html, &names.resolver, .{});
    defer layers.deinit();
    _ = try layers.update(io, .{ .slice = text }, .everything, .{});
    const css_tree = layerOf(&layers, "css").?.tree.raw;

    var buffer: [128]u8 = undefined;
    const at: u32 = @intCast(std.mem.find(u8, text, "1;").?);
    const edited, const e = splice(&buffer, text, at, 1, "22");
    try layers.edit(e);
    const changed = try layers.update(io, .{ .slice = edited }, .everything, .{});
    var texts: [4][]const u8 = undefined;
    try std.testing.expectEqualStrings("let a = 22;", layerTexts(&layers, edited, "javascript", &texts)[0]);
    var covered = false;
    for (changed) |r| covered = covered or (r.start_byte <= at and at + 2 <= r.end_byte);
    try std.testing.expect(covered);
    // The style's layer was left alone.
    try expect.equal(css_tree, layerOf(&layers, "css").?.tree.raw);

    // The script goes, and its layer with it.
    var buffer2: [128]u8 = undefined;
    const end: u32 = @intCast(std.mem.find(u8, edited, "<style>").?);
    const removed, const e2 = splice(&buffer2, edited, 0, end, "");
    try layers.edit(e2);
    _ = try layers.update(io, .{ .slice = removed }, .everything, .{});
    try expect.equal(0, countLayers(&layers, "javascript"));
    try std.testing.expectEqualStrings("p { color: red; }", layerTexts(&layers, removed, "css", &texts)[0]);
}

test "layers: edits one after another before an update leave what a fresh parse gives" {
    const html = try need("html");
    _ = try need("javascript");
    const names: Names = .{};
    const text = "<p>x</p><script>let a = 1;</script>";
    var layers: ts.Layers = try .init(gpa, html, &names.resolver, .{});
    defer layers.deinit();
    _ = try layers.update(io, .{ .slice = text }, .everything, .{});

    // The first edit moves the script by more than it is long; the second
    // is in it, where it now is, and makes the number a string.
    var buffers: [2][256]u8 = undefined;
    const filler: [100]u8 = @splat('y');
    const moved, const first = splice(&buffers[0], text, 3, 0, &filler);
    try layers.edit(first);
    const script = layerOf(&layers, "javascript").?;
    try std.testing.expectEqualStrings("let a = 1;", moved[script.ranges[0].start_byte..script.ranges[0].end_byte]);
    const at: u32 = @intCast(std.mem.find(u8, moved, "1;").?);
    const edited, const second = splice(&buffers[1], moved, at, 1, "\"b\"");
    try layers.edit(second);
    _ = try layers.update(io, .{ .slice = edited }, .everything, .{});

    var afresh: ts.Layers = try .init(gpa, html, &names.resolver, .{});
    defer afresh.deinit();
    _ = try afresh.update(io, .{ .slice = edited }, .everything, .{});
    const want = try sexp(layerOf(&afresh, "javascript").?.tree.rootNode());
    defer gpa.free(want);
    const got = try sexp(layerOf(&layers, "javascript").?.tree.rootNode());
    defer gpa.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "layers: a changed range is where the edits after it moved it" {
    const json = try need("json");
    const names: Names = .{};
    const text = "[\"early\", \"filler\", \"filler\", \"filler\", \"late\"]";
    const host = jsonInjecting(json, "((number) @injection.content (#set! injection.language \"json\"))");
    var layers: ts.Layers = try .init(gpa, &host, &names.resolver, .{});
    defer layers.deinit();
    _ = try layers.update(io, .{ .slice = text }, .everything, .{});

    // Text of the same length and kind: the trees do not differ there, so
    // the edit alone says it changed.
    var buffers: [2][128]u8 = undefined;
    const late: u32 = @intCast(std.mem.find(u8, text, "late").?);
    const renamed, const first = splice(&buffers[0], text, late, 4, "last");
    try layers.edit(first);
    const inserted = "very ";
    const edited, const second = splice(&buffers[1], renamed, 2, 0, inserted);
    try layers.edit(second);
    const changed = try layers.update(io, .{ .slice = edited }, .everything, .{});
    const now = late + @as(u32, inserted.len);
    try std.testing.expectEqualStrings("last", edited[now..][0..4]);
    const covered = for (changed) |r| {
        if (r.start_byte <= now and now + 4 <= r.end_byte) break true;
    } else false;
    try std.testing.expect(covered);
}

test "layers: injections resolve over the wanted range, combined ones over the whole document" {
    const md = try need("markdown");
    _ = try need("markdown_inline");
    _ = try need("zig");
    _ = try need("html");
    const names: Names = .{};
    var text_buffer: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&text_buffer);
    try w.writeAll("<div>\nx\n</div>\n\n```zig\nconst a = 1;\n```\n\n");
    for (0..40) |_| try w.writeAll("filler paragraph\n\n");
    try w.writeAll("```zig\nconst b = 2;\n```\n\n<div>\ny\n</div>\n");
    const text = w.buffered();
    var layers: ts.Layers = try .init(gpa, md, &names.resolver, .{});
    defer layers.deinit();
    _ = try layers.update(io, .{ .slice = text }, .{ .end_byte = 45, .end_point = .{ .row = 7 } }, .{});
    try expect.equal(1, countLayers(&layers, "zig"));
    // The first filler paragraph starts at byte 41.
    try expect.equal(1, countLayers(&layers, "markdown_inline"));
    try expect.equal(2, layerOf(&layers, "html").?.ranges.len);
    _ = try layers.update(io, .{ .slice = text }, .everything, .{});
    try expect.equal(2, countLayers(&layers, "zig"));
    try expect.equal(40, countLayers(&layers, "markdown_inline"));
}

/// JSON with `injections`, in Neovim's dialect, for its own.
fn jsonInjecting(g: *const ts.Grammar, injections: []const u8) ts.Grammar {
    var host = g.*;
    host.queries = .{ .injections = .{ .dialect = .neovim, .text = injections } };
    return host;
}

test "layers: each gsub! on a language's name reads what the one before it left" {
    const json = try need("json");
    const host = jsonInjecting(json,
        \\((pair key: (string (string_content) @injection.language) value: (number) @injection.content)
        \\  (#gsub! @injection.language "^%." "")
        \\  (#gsub! @injection.language "^(%w+)%-.*$" "%1")
        \\  (#gsub! @injection.language "^(.*)$" "%1%1"))
    );
    const names: Names = .{ .renames = &.{.{ "jsjs", "json" }} };
    const text = "{\".js-x\": 12}";
    var layers: ts.Layers = try .init(gpa, &host, &names.resolver, .{});
    defer layers.deinit();
    _ = try layers.update(io, .{ .slice = text }, .everything, .{});
    try expect.equal(2, layers.all().len);
    const r = layers.all()[1].ranges[0];
    try std.testing.expectEqualStrings("12", text[r.start_byte..r.end_byte]);
}

test "layers: a malformed offset! leaves the node's own range" {
    const json = try need("json");
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "0 x 0 0", "123" },
        .{ "0 1 0 @injection.content", "123" },
        .{ "0 1 0 0", "23" },
        .{ "0 1", "23" },
    };
    for (cases) |case| {
        const query = try gpa.print("((number) @injection.content (#set! injection.language \"json\") (#offset! @injection.content {s}))", .{case[0]});
        defer gpa.free(query);
        const host = jsonInjecting(json, query);
        const names: Names = .{};
        const text = "[123]";
        var layers: ts.Layers = try .init(gpa, &host, &names.resolver, .{});
        defer layers.deinit();
        _ = try layers.update(io, .{ .slice = text }, .everything, .{});
        try expect.equal(2, layers.all().len);
        const r = layers.all()[1].ranges[0];
        try std.testing.expectEqualStrings(case[1], text[r.start_byte..r.end_byte]);
    }
}

test "layers: an offset! counts its columns in code units, two bytes each in UTF-16" {
    const json = try need("json");
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "0 1 0 0", "2\x003\x00" },
        .{ "0 1 0 -1", "2\x00" },
        .{ "0 -1 0 1", "[\x001\x002\x003\x00]\x00" },
        // One past what any column holds leaves the node's own range.
        .{ "0 9223372036854775807 0 0", "1\x002\x003\x00" },
    };
    for (cases) |case| {
        const query = try gpa.print("((number) @injection.content (#set! injection.language \"json\") (#offset! @injection.content {s}))", .{case[0]});
        defer gpa.free(query);
        const host = jsonInjecting(json, query);
        const names: Names = .{};
        const text = "[\x001\x002\x003\x00]\x00";
        const chunks: Chunks = .init(text, .utf16le);
        var layers: ts.Layers = try .init(gpa, &host, &names.resolver, .{});
        defer layers.deinit();
        _ = try layers.update(io, .{ .reader = &chunks.reader }, .everything, .{});
        try expect.equal(2, layers.all().len);
        const r = layers.all()[1].ranges[0];
        try expect.equal(r.start_byte, r.start_point.column);
        try std.testing.expectEqualStrings(case[1], text[r.start_byte..r.end_byte]);
    }
}

/// A reader over a UTF-16 `text` in pieces of at most `most` bytes, four or more. They end
/// between characters, as `Input.Reader` requires, or with `cuts` wherever they are full.
const Unbroken = struct {
    reader: ts.Input.Reader,
    text: []const u8,
    most: usize,
    cuts: bool = false,

    fn read(reader: *const ts.Input.Reader, byte: u32, _: ts.Point) []const u8 {
        const self: *const Unbroken = @fieldParentPtr("reader", reader);
        const rest = self.text[@min(byte, self.text.len)..];
        if (rest.len <= self.most) return rest;
        const piece = rest[0..self.most];
        if (self.cuts) return piece;
        const last = std.mem.readInt(u16, piece[piece.len - 2 ..][0..2], if (reader.encoding == .utf16le) .little else .big);
        return if (std.unicode.utf16IsHighSurrogate(last)) piece[0 .. piece.len - 2] else piece;
    }
};

/// `a` and `b` hold the same nodes at the same places.
fn sameNodes(a: ts.Node, b: ts.Node) !void {
    try std.testing.expectEqualStrings(a.kind(), b.kind());
    try expect.equal(a.range(), b.range());
    try expect.equal(a.childCount(), b.childCount());
    for (0..a.childCount()) |i| try sameNodes(a.child(@intCast(i)).?, b.child(@intCast(i)).?);
}

test "a UTF-16 text parses to the same tree at an even and at an odd address, in any pieces" {
    const g = try need("json");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Pairs at every place a piece can end, and characters of one unit between them.
    const text = "{\"\u{1f600}\u{1f601}a\u{1f602}\": [\"h\u{e9}\u{20ac}\u{10ffff}\", 12, null],\n \"b\": \"\u{10000}\u{10000}\u{10000}\"}";
    const units = try std.unicode.utf8ToUtf16LeAlloc(a, text);
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var plain = try parse(&parser, g, text);
    defer plain.deinit();
    const shape = try sexp(plain.rootNode());
    defer gpa.free(shape);

    for ([_]ts.Encoding{ .utf16le, .utf16be }) |encoding| {
        // One more unit than the text has: room to start a byte later.
        const held = std.mem.sliceAsBytes(try a.alloc(u16, units.len + 1));
        var first: ?ts.Tree = null;
        defer if (first) |*tree| tree.deinit();
        for ([_]usize{ 0, 1 }) |odd| {
            const wide = held[odd..][0 .. 2 * units.len];
            // utf8ToUtf16LeAlloc stores each unit little-endian.
            for (units, 0..) |unit, i| std.mem.writeInt(u16, wide[2 * i ..][0..2], std.mem.littleToNative(u16, unit), if (encoding == .utf16le) .little else .big);
            // Pieces that cut a pair in two, or a unit, give the same.
            for ([_]struct { usize, bool }{ .{ wide.len, false }, .{ 4, false }, .{ 6, false }, .{ 10, false }, .{ 4, true }, .{ 5, true }, .{ 6, true }, .{ 7, true } }) |form| {
                const most, const cuts = form;
                const pieces: Unbroken = .{ .reader = .{ .read = Unbroken.read, .encoding = encoding }, .text = wide, .most = most, .cuts = cuts };
                var tree = try parser.parse(io, .{ .reader = &pieces.reader }, null, .{});
                errdefer tree.deinit();
                const root = tree.rootNode();
                const got = try sexp(root);
                defer gpa.free(got);
                try std.testing.expectEqualStrings(shape, got);
                try expect.equal(@as(u32, @intCast(wide.len)), root.endByte());
                if (first) |*same| {
                    try sameNodes(same.rootNode(), root);
                    tree.deinit();
                } else first = tree;
            }
        }
    }
}

test "a UTF-16 text that ends in half a pair is parsed to its end, the half one character" {
    const g = try need("json");
    var parser: ts.Parser = .init();
    defer parser.deinit();
    try parser.setLanguage(g.language());
    // A number, then the first half of U+1F600 and no more; and that half inside a string.
    const cases = [_]struct { units: []const u16, start: u32, end: u32, kind: []const u8 }{
        .{ .units = &.{ '1', ' ', 0xd83d }, .start = 4, .end = 6, .kind = "ERROR" },
        .{ .units = &.{ '"', 'a', 0xd83d, 'b', '"' }, .start = 2, .end = 8, .kind = "string_content" },
    };
    for ([_]ts.Encoding{ .utf16le, .utf16be }) |encoding| for (cases) |case| for (0..2) |odd| {
        var held: [12]u8 align(2) = @splat(0);
        const wide = held[odd..][0 .. 2 * case.units.len];
        for (case.units, 0..) |unit, i| std.mem.writeInt(u16, wide[2 * i ..][0..2], unit, if (encoding == .utf16le) .little else .big);
        for ([_]usize{ wide.len, 6, 4 }) |most| {
            const pieces: Unbroken = .{ .reader = .{ .read = Unbroken.read, .encoding = encoding }, .text = wide, .most = most, .cuts = true };
            var tree = try parser.parse(io, .{ .reader = &pieces.reader }, null, .{});
            defer tree.deinit();
            const root = tree.rootNode();
            try expect.equal(@as(u32, @intCast(wide.len)), root.endByte());
            const node = root.descendantForByteRange(case.start, case.end).?;
            try std.testing.expectEqualStrings(case.kind, node.kind());
            try expect.equal(case.start, node.startByte());
            try expect.equal(case.end, node.endByte());
        }
    };
}

/// UTF-32, little-endian: an encoding of the test's.
const utf32: ts.Encoding = .of(4, struct {
    fn decode(bytes: []const u8) ?ts.Character {
        if (bytes.len < 4) return null;
        return .{ .code_point = std.math.cast(u21, std.mem.readInt(u32, bytes[0..4], .little)) orelse return null, .len = 4 };
    }
}.decode);

fn toUtf32(text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var points = (try std.unicode.Utf8View.init(text)).iterator();
    while (points.nextCodepoint()) |cp| {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, cp, .little);
        try out.appendSlice(gpa, &bytes);
    }
    return out.toOwnedSlice(gpa);
}

test "a custom encoding parses to the same tree, and predicates read it as they read UTF-8" {
    const g = try need("json");
    const long: [20_000]u8 = @splat('a');
    const text = "{\"\u{e9}\u{1f600}\": [\"h\u{e9}llo\", 12],\n \"k\": \"k\", \"" ++ long ++ "z\": \"" ++ long ++ "z\"}";
    const wide = try toUtf32(text);
    defer gpa.free(wide);
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var plain = try parse(&parser, g, text);
    defer plain.deinit();
    const shape = try sexp(plain.rootNode());
    defer gpa.free(shape);
    // Whole, between characters, and wherever a piece is full.
    for ([_]usize{ wide.len, 8, 7 }) |most| {
        const pieces: Unbroken = .{ .reader = .{ .read = Unbroken.read, .encoding = utf32 }, .text = wide, .most = most, .cuts = true };
        var tree = try parser.parse(io, .{ .reader = &pieces.reader }, null, .{});
        defer tree.deinit();
        const got = try sexp(tree.rootNode());
        defer gpa.free(got);
        try std.testing.expectEqualStrings(shape, got);
        try expect.equal(@as(u32, @intCast(wide.len)), tree.rootNode().endByte());
        // `"k"`, on the second line after a space.
        const at = 4 * @as(u32, @intCast(try std.unicode.utf8CountCodepoints(text[0..std.mem.find(u8, text, "\"k\"").?])));
        const node = tree.rootNode().descendantForByteRange(at, at + 12).?;
        try std.testing.expectEqualStrings("string", node.kind());
        try expect.equal(ts.Point{ .row = 1, .column = 4 }, node.startPoint());
    }
    for ([_]struct { usize, []const u8 }{
        .{ 1, "((string_content) @s (#eq? @s \"h\u{e9}llo\"))" },
        .{ 0, "((string_content) @s (#eq? @s \"h\u{e9}llo!\"))" },
        .{ 0, "((string_content) @s (#eq? @s \"h\u{e9}ll\"))" },
        .{ 2, "((string_content) @s (#any-of? @s \"x\" \"k\"))" },
        .{ 1, "((string_content) @s (#match? @s \"^.\u{1f600}$\"))" },
        // Past the predicate scratch, and a pair's two texts.
        .{ 2, "((string) @s (#match? @s \"az.$\"))" },
        .{ 2, "((pair key: (string) @k value: (string) @v) (#eq? @k @v))" },
    }) |case| {
        try expect.equal(case[0], try countMatches(g, text, .utf8, case[1]));
        try expect.equal(case[0], try countMatches(g, wide, utf32, case[1]));
    }
}

test "a character whose second byte is a backslash escapes nothing in its own encoding" {
    const g = try need("json");
    // Shift JIS, as much of it as the text has.
    const shift_jis: ts.Encoding = .of(1, struct {
        fn decode(bytes: []const u8) ?ts.Character {
            if (bytes[0] < 0x80) return .{ .code_point = bytes[0], .len = 1 };
            return if (std.mem.startsWith(u8, bytes, "\x95\\")) .{ .code_point = 0x8868, .len = 2 } else null;
        }
    }.decode);
    const query = "((string_content) @s (#eq? @s \"\u{8868}\") (#match? @s \"^\u{8868}$\"))";
    try expect.equal(1, try countMatches(g, "[\"\x95\\\", \"\x95\"]", shift_jis, query));
    // Bytes that are no character are U+FFFD, one each.
    try expect.equal(1, try countMatches(g, "[\"\x95\\\", \"\x96a\"]", shift_jis, "((string_content) @s (#match? @s \"^\u{fffd}a$\"))"));
}

test "layers: a custom encoding's names, offsets and lines" {
    const json = try need("json");
    const names: Names = .{};
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "((pair key: (string (string_content) @injection.language) value: (number) @injection.content))", "{\"json\": 12}", "12" },
        .{ "((number) @injection.content (#set! injection.language \"json\") (#offset! @injection.content 0 1 0 -1))", "[1234]", "23" },
        // From the line after the array's first to a column of it, found by its line's end.
        .{ "((array) @injection.content (#set! injection.language \"json\") (#set! injection.include-children) (#offset! @injection.content 1 0 -2 1))", "[\n1,\n2\n]", "1," },
    }) |case| {
        const query, const text, const want = case;
        const host = jsonInjecting(json, query);
        const wide = try toUtf32(text);
        defer gpa.free(wide);
        const pieces: Unbroken = .{ .reader = .{ .read = Unbroken.read, .encoding = utf32 }, .text = wide, .most = 8, .cuts = true };
        var layers: ts.Layers = try .init(gpa, &host, &names.resolver, .{});
        defer layers.deinit();
        _ = try layers.update(io, .{ .reader = &pieces.reader }, .everything, .{});
        try expect.equal(2, layers.all().len);
        const r = layers.all()[1].ranges[0];
        const wide_want = try toUtf32(want);
        defer gpa.free(wide_want);
        try expect.equalSlices(u8, wide_want, wide[r.start_byte..r.end_byte]);
    }
}

test "a UTF-16 text's included range may start at any byte" {
    const g = try need("json");
    var parser: ts.Parser = .init();
    defer parser.deinit();
    try parser.setLanguage(g.language());
    // From the odd byte on the units are a digit's again: "1", then "2".
    const text: [8]u8 align(2) = "1\x00\x002\x00\x00\x00\x00".*;
    try parser.setIncludedRanges(&.{
        .{ .start_byte = 0, .end_byte = 2, .end_point = .{ .column = 2 } },
        .{ .start_byte = 3, .end_byte = 5, .start_point = .{ .column = 3 }, .end_point = .{ .column = 5 } },
    });
    const pieces: Unbroken = .{ .reader = .{ .read = Unbroken.read, .encoding = .utf16le }, .text = &text, .most = text.len };
    var tree = try parser.parse(io, .{ .reader = &pieces.reader }, null, .{});
    defer tree.deinit();
    const number = tree.rootNode().namedChild(0).?;
    try std.testing.expectEqualStrings("number", number.kind());
    try expect.equal(0, number.startByte());
    try expect.equal(5, number.endByte());
}

test "layers: a content node's ranges are the gaps between its named children" {
    const json = try need("json");
    const host = jsonInjecting(json, "((document (array) @injection.content) (#set! injection.language \"json\"))");
    const names: Names = .{};
    const text = "[1, null, [2, 3], \"a\", {}]";
    var layers: ts.Layers = try .init(gpa, &host, &names.resolver, .{});
    defer layers.deinit();
    _ = try layers.update(io, .{ .slice = text }, .everything, .{});
    try expect.equal(2, layers.all().len);
    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    for (layers.all()[1].ranges) |r| try w.print("{s}|", .{text[r.start_byte..r.end_byte]});
    try std.testing.expectEqualStrings("[|, |, |, |, |]|", w.buffered());
}

test "layers: an update canceled in a gsub! says so, and the next one finishes the layers" {
    const json = try need("json");
    const host = jsonInjecting(json,
        \\((pair key: (string (string_content) @injection.language) value: (number) @injection.content)
        \\  (#gsub! @injection.language "^(.-)(.-)(.-)x" ""))
    );
    const Canceling = struct {
        /// Checks made, and the one that finds the task canceled.
        var checks: usize = 0;
        var at: usize = 0;

        fn check(_: ?*anyopaque) std.Io.Cancelable!void {
            checks += 1;
            if (checks == at) return error.Canceled;
        }
    };
    var vtable = io.vtable.*;
    vtable.checkCancel = Canceling.check;
    const canceling: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    // Each three-way split of the name is tried: many thousands of steps.
    const name: [60]u8 = @splat('a');
    const names: Names = .{ .renames = &.{.{ &name, "json" }} };
    const text = "{\"" ++ name ++ "\": 12}";
    Canceling.checks = 0;
    Canceling.at = 0;
    {
        var layers: ts.Layers = try .init(gpa, &host, &names.resolver, .{});
        defer layers.deinit();
        _ = try layers.update(canceling, .{ .slice = text }, .everything, .{});
        try expect.equal(2, layers.all().len);
    }
    const total = Canceling.checks;
    try std.testing.expect(total > 0);
    for (1..total + 1) |at| {
        Canceling.checks = 0;
        Canceling.at = at;
        var layers: ts.Layers = try .init(gpa, &host, &names.resolver, .{});
        defer layers.deinit();
        try expect.failure(error.Canceled, layers.update(canceling, .{ .slice = text }, .everything, .{}));
        _ = try layers.update(canceling, .{ .slice = text }, .everything, .{});
        try expect.equal(2, layers.all().len);
    }
}

/// Every injection to one grammar, whatever its name.
const One = struct {
    resolver: ts.InjectionResolver = .{ .resolve = resolve },
    grammar: *const ts.Grammar,

    fn resolve(r: *const ts.InjectionResolver, _: []const u8) ?*const ts.Grammar {
        const self: *const One = @fieldParentPtr("resolver", r);
        return self.grammar;
    }
};

test "layers: an update's own work grows with the layers, not with their square" {
    const json = try need("json");
    // A layer per string, each with an injection query of its own.
    const host = jsonInjecting(json, "((string_content) @injection.content (#set! injection.language \"json\"))");
    const one: One = .{ .grammar = &host };
    // Looked at by the first update, by one after an edit that wants a few
    // layers, and by one that removes half of them.
    var looked: [2][3]u64 = undefined;
    for ([_]usize{ 1000, 2000 }, &looked) |n, *counts| {
        const item = "\"1\", ";
        const text = try gpa.alloc(u8, n * item.len + 3);
        defer gpa.free(text);
        text[0] = '[';
        for (0..n) |i| @memcpy(text[1 + i * item.len ..][0..item.len], item);
        @memcpy(text[1 + n * item.len ..], "2]");
        var layers: ts.Layers = try .init(gpa, &host, &one.resolver, .{});
        defer layers.deinit();
        _ = try layers.update(io, .{ .slice = text }, .everything, .{});
        try expect.equal(n + 1, layers.all().len);
        counts[0] = layers.looked;

        const buffer = try gpa.alloc(u8, text.len + 1);
        defer gpa.free(buffer);
        const longer, const typed = splice(buffer, text, 3, 0, "7");
        try layers.edit(typed);
        _ = try layers.update(io, .{ .slice = longer }, .{ .end_byte = 60, .end_point = .{ .column = 60 } }, .{});
        try expect.equal(n + 1, layers.all().len);
        try std.testing.expectEqualStrings("17", longer[layers.all()[1].ranges[0].start_byte..layers.all()[1].ranges[0].end_byte]);
        const last = layers.all()[n].ranges[0];
        try std.testing.expectEqualStrings("1", longer[last.start_byte..last.end_byte]);
        counts[1] = layers.looked - counts[0];

        const rest = try gpa.alloc(u8, longer.len);
        defer gpa.free(rest);
        const shorter, const cut = splice(rest, longer, 1, @intCast(1 + n / 2 * item.len), "");
        try layers.edit(cut);
        _ = try layers.update(io, .{ .slice = shorter }, .everything, .{});
        try expect.equal(n / 2 + 1, layers.all().len);
        counts[2] = layers.looked - counts[0] - counts[1];
    }
    for (looked[0], looked[1]) |half, whole| {
        try std.testing.expect(half > 0);
        try std.testing.expect(whole < 3 * half);
    }
}

test "layers: a child found again is the first that overlaps, however its siblings nest" {
    const json = try need("json");
    // Arrays and their numbers, all of one language: nested layers.
    const host = jsonInjecting(json,
        \\((array) @injection.content (#set! injection.language "json") (#set! injection.include-children))
        \\((number) @injection.content (#set! injection.language "json"))
    );
    const one: One = .{ .grammar = json };
    const text = "[[1, 2, 3], [4, [5, 6]], 7]";
    var layers: ts.Layers = try .init(gpa, &host, &one.resolver, .{});
    defer layers.deinit();
    _ = try layers.update(io, .{ .slice = text }, .everything, .{});
    try expect.equal(1 + 4 + 7, layers.all().len);
    var ids: [12]u32 = undefined;
    for (layers.all(), &ids) |l, *id| id.* = l.id;

    // Every layer after the edit is one from before it.
    var buffer: [32]u8 = undefined;
    const at: u32 = @intCast(std.mem.findScalar(u8, text, '6').?);
    const edited, const e = splice(&buffer, text, at, 1, "66");
    try layers.edit(e);
    _ = try layers.update(io, .{ .slice = edited }, .everything, .{});
    try expect.equal(ids.len, layers.all().len);
    for (layers.all(), ids) |l, id| {
        try expect.equal(id, l.id);
        try std.testing.expect(!l.tree.rootNode().hasError());
    }

    // The nested arrays go, the rest stays.
    var buffer2: [32]u8 = undefined;
    const from: u32 = @intCast(std.mem.find(u8, edited, "[4").?);
    const to: u32 = @intCast(std.mem.find(u8, edited, "7]").?);
    const removed, const e2 = splice(&buffer2, edited, from, to - from, "");
    try layers.edit(e2);
    _ = try layers.update(io, .{ .slice = removed }, .everything, .{});
    try std.testing.expectEqualStrings("[[1, 2, 3], 7]", removed);
    try expect.equal(1 + 2 + 4, layers.all().len);
}

test "layers: a child where its parent no longer lies goes, though only its place is wanted" {
    const json = try need("json");
    // Strings combine into one layer, whose numbers are each a layer.
    const host = jsonInjecting(json, "((string_content) @injection.content (#set! injection.language \"json\") (#set! injection.combined))");
    const middle = jsonInjecting(json, "((number) @injection.content (#set! injection.language \"json\"))");
    const one: One = .{ .grammar = &middle };
    const text = "[\"[1]\", \"[2]\"]";
    var layers: ts.Layers = try .init(gpa, &host, &one.resolver, .{ .max_depth = 2 });
    defer layers.deinit();
    _ = try layers.update(io, .{ .slice = text }, .everything, .{});
    try expect.equal(1 + 1 + 2, layers.all().len);

    // The first string becomes an array of the root's own.
    var buffer: [16]u8 = undefined;
    const opened, const first = splice(&buffer, text, 1, 1, "");
    try layers.edit(first);
    var buffer2: [16]u8 = undefined;
    const edited, const second = splice(&buffer2, opened, 4, 1, "");
    try layers.edit(second);
    try std.testing.expectEqualStrings("[[1], \"[2]\"]", edited);
    _ = try layers.update(io, .{ .slice = edited }, .{
        .start_byte = 2,
        .start_point = .{ .column = 2 },
        .end_byte = 3,
        .end_point = .{ .column = 3 },
    }, .{});
    try expect.equal(1 + 1 + 1, layers.all().len);
    const left = layers.all()[2].ranges[0];
    try std.testing.expectEqualStrings("2", edited[left.start_byte..left.end_byte]);
}

test "layers: a snapshot keeps its trees after the layers change" {
    const html = try need("html");
    _ = try need("javascript");
    const names: Names = .{};
    const text = "<script>let a = 1;</script>";
    var layers: ts.Layers = try .init(gpa, html, &names.resolver, .{});
    defer layers.deinit();
    _ = try layers.update(io, .{ .slice = text }, .everything, .{});
    var snapshot = try layers.snapshot(gpa);
    defer snapshot.deinit();
    var buffer: [64]u8 = undefined;
    const removed, const e = splice(&buffer, text, 0, @intCast(text.len), "<p></p>");
    try layers.edit(e);
    _ = try layers.update(io, .{ .slice = removed }, .everything, .{});
    try expect.equal(1, layers.all().len);
    try expect.equal(2, snapshot.layers.len);
    try std.testing.expectEqualStrings("program", snapshot.layers[1].tree.rootNode().kind());
}

test "layers: UTF-16 text names its injections the same" {
    const html = try need("html");
    _ = try need("javascript");
    _ = try need("css");
    const names: Names = .{};
    const utf8 = "<script type=\"text/javascript\">let a = 1;</script><style>p { color: red; }</style>";
    var units: [128]u16 = undefined;
    const n = try std.unicode.utf8ToUtf16Le(&units, utf8);
    // utf8ToUtf16Le stores each unit little-endian: these bytes are UTF-16LE.
    const text = std.mem.sliceAsBytes(units[0..n]);
    const Whole = struct {
        reader: ts.Input.Reader = .{ .read = read, .encoding = .utf16le },
        text: []const u8,
        fn read(reader: *const ts.Input.Reader, byte: u32, _: ts.Point) []const u8 {
            const self: *const @This() = @fieldParentPtr("reader", reader);
            return if (byte < self.text.len) self.text[byte..] else "";
        }
    };
    const whole: Whole = .{ .text = text };
    var layers: ts.Layers = try .init(gpa, html, &names.resolver, .{});
    defer layers.deinit();
    _ = try layers.update(io, .{ .reader = &whole.reader }, .everything, .{});
    const script = layerOf(&layers, "javascript").?;
    // Ranges are in bytes of the UTF-16 text.
    const start: u32 = @intCast(2 * std.mem.find(u8, utf8, "let").?);
    try expect.equal(start, script.ranges[0].start_byte);
    try std.testing.expect(!script.tree.rootNode().hasError());
    try expect.equal(1, countLayers(&layers, "css"));
}

test "layers: an update past its deadline pauses, and the next one finishes the layers" {
    const html = try need("html");
    _ = try need("javascript");
    const names: Names = .{};
    // Big enough that the runtime checks its progress callback.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.appendSlice(gpa, "<script>\n");
    for (0..2000) |i| try text.print(gpa, "function f{d}(a) {{ return a * {d}; }}\n", .{ i, i });
    try text.appendSlice(gpa, "</script>\n");
    var layers: ts.Layers = try .init(gpa, html, &names.resolver, .{});
    defer layers.deinit();
    const past = std.Io.Clock.Timestamp.now(io, .awake);
    try expect.failure(error.Paused, layers.update(io, .{ .slice = text.items }, .everything, .{ .deadline = past }));
    _ = try layers.update(io, .{ .slice = text.items }, .everything, .{});
    const script = layerOf(&layers, "javascript").?;
    try std.testing.expect(!script.tree.rootNode().hasError());
    try expect.equal(1, countLayers(&layers, "javascript"));
}

test "tags: ztreesitter's own Swift and C# queries tag definitions, calls, members, types and imports" {
    const sources = [_]struct { []const u8, []const u8, []const []const u8, []const []const u8 }{
        .{
            "c_sharp",
            \\using System.Text;
            \\namespace App.Core {
            \\  /// A shape.
            \\  [Serializable]
            \\  public class Circle : Shape, IComparable<Circle> {
            \\    private Point center;
            \\    public double Radius { get; set; }
            \\    public Circle(Point c) { center = c; }
            \\    /// The area.
            \\    public double Area() { return Math.PI * Radius * Radius; }
            \\    public List<Shape> Split(Dictionary<string, Point> m) { var b = new StringBuilder(); b.Append("x"); return Helpers.Make<Shape>(); }
            \\  }
            \\  public struct Point { public int X; }
            \\  public record Pair(int A, int B);
            \\  public interface IShape { double Area(); }
            \\  public enum Kind { Round, Square }
            \\  public delegate void Handler(Event e);
            \\}
            ,
            &.{
                "reference.module System.Text",  "definition.module App.Core",
                "reference.type Serializable",   "definition.class Circle: A shape.",
                "reference.type Shape",          "reference.type IComparable",
                "reference.type Circle",         "reference.type Point",
                "definition.field center",       "definition.property Radius",
                "definition.constructor Circle", "definition.method Area: The area.",
                "reference.member Math",         "reference.member PI",
                "definition.method Split",       "reference.type List",
                "reference.type Dictionary",     "reference.type StringBuilder",
                "reference.call Append",         "reference.call Make",
                "definition.struct Point",       "definition.field X",
                "definition.record Pair",        "definition.interface IShape",
                "definition.enum Kind",          "definition.constant Round",
                "definition.delegate Handler",   "reference.type Event",
            },
            &.{"definition.field b"},
        },
        .{
            "swift",
            \\import Foundation
            \\/// A shape.
            \\class Circle: Shape, Comparable {
            \\  var radius: Double = 1
            \\  init(radius: Double) { self.radius = radius }
            \\  /// The area.
            \\  func area() -> Double { let r = radius; return Double.pi * r * r }
            \\  func split(into m: [String: Point]) -> [Shape] { return Helpers.make(Shape.self) }
            \\}
            \\struct Point: Hashable { let x: Int }
            \\enum Kind { case round, square }
            \\protocol Drawable { func draw(on canvas: Canvas) }
            \\extension Circle: Drawable { func draw(on canvas: Canvas) { canvas.stroke(Path()) } }
            \\typealias Shapes = [Shape]
            \\let origin = Point(x: 0)
            \\func helper() {}
            ,
            &.{
                "reference.module Foundation", "definition.class Circle: A shape.",
                "reference.type Shape",        "reference.type Comparable",
                "definition.property radius",  "reference.type Double",
                "definition.constructor init", "definition.method area: The area.",
                "reference.member pi",         "definition.method split",
                "reference.type String",       "reference.type Point",
                "reference.member Helpers",    "reference.call make",
                "definition.struct Point",     "reference.type Hashable",
                "definition.property x",       "definition.enum Kind",
                "definition.constant round",   "definition.interface Drawable",
                "definition.method draw",      "reference.type Canvas",
                "reference.type Drawable",     "reference.call stroke",
                "reference.call Path",         "definition.typealias Shapes",
                "definition.property origin",  "reference.call Point",
                "definition.function helper",
            },
            // A `let` in a function body is local; an extension names its type.
            &.{ "definition.property r", "definition.class Circle", "definition.function area" },
        },
    };
    var any = false;
    for (sources) |src| {
        const g = grammar(src[0]) orelse continue;
        any = true;
        var tags = try ts.Tags.init(gpa, g.language(), g.queries.tags.?, .{});
        defer tags.deinit();
        var out: std.ArrayList(ts.Tag) = .empty;
        defer out.deinit(gpa);
        var docs: std.ArrayList(ts.Range) = .empty;
        defer docs.deinit(gpa);
        try collectTags(g, &tags, src[1], &out, &docs);
        // "role.kind name" or "role.kind name: doc".
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var it = seen.keyIterator();
            while (it.next()) |k| gpa.free(k.*);
            seen.deinit(gpa);
        }
        for (out.items) |t| {
            var buf: [256]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            try tags.docText(gpa, t, docs.items, .{ .slice = src[1] }, &w);
            const name = src[1][t.name.start_byte..t.name.end_byte];
            const key = if (w.buffered().len == 0)
                try gpa.print("{t}.{s} {s}", .{ t.role, t.kind, name })
            else
                try gpa.print("{t}.{s} {s}: {s}", .{ t.role, t.kind, name, w.buffered() });
            const slot = try seen.getOrPut(gpa, key);
            if (slot.found_existing) gpa.free(key);
        }
        for (src[2]) |want| if (!seen.contains(want)) {
            std.debug.print("{s}: no tag \"{s}\"\n", .{ src[0], want });
            return error.TestUnexpectedResult;
        };
        for (src[3]) |unwanted| if (seen.contains(unwanted)) {
            std.debug.print("{s}: unwanted tag \"{s}\"\n", .{ src[0], unwanted });
            return error.TestUnexpectedResult;
        };
    }
    if (!any) return error.SkipZigTest;
}

/// Highlights found by grammar, and a text written out with its events in it:
/// `«name ` where a highlight starts and `»` where the last one ends.
const Marker = struct {
    resolver: ts.HighlightResolver = .{ .highlights = find },
    themes: []const Theme,
    names: []const []const u8,

    const Theme = struct { grammar: *const ts.Grammar, highlights: *const ts.Highlights };

    fn find(r: *const ts.HighlightResolver, g: *const ts.Grammar) ?*const ts.Highlights {
        const self: *const Marker = @fieldParentPtr("resolver", r);
        for (self.themes) |theme| if (theme.grammar == g) return theme.highlights;
        return null;
    }

    /// The text from `options.start`, marked. The events must cover it once, in
    /// order, and close all they open. A pause goes on, `pauses` counting it.
    fn write(self: *const Marker, cursor: *ts.HighlightCursor, layers: []const ts.Layer, input: ts.Input, text: []const u8, options: ts.HighlightOptions, pauses: *usize) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var events = try cursor.events(io, layers, input, &self.resolver, options);
        var at: u32 = @min(options.start, options.end, text.len);
        var open: usize = 0;
        while (true) {
            const event = (events.next() catch |err| switch (err) {
                error.Paused => {
                    pauses.* += 1;
                    continue;
                },
                error.Canceled, error.OutOfMemory => |e| return e,
            }) orelse break;
            switch (event) {
                .source => |s| {
                    try expect.equal(at, s.start);
                    try std.testing.expect(s.end > s.start);
                    try out.appendSlice(gpa, text[s.start..s.end]);
                    at = s.end;
                },
                .start => |name| {
                    open += 1;
                    try out.print(gpa, "«{s} ", .{self.names[name]});
                },
                .end => {
                    try std.testing.expect(open > 0);
                    open -= 1;
                    try out.appendSlice(gpa, "»");
                },
            }
        }
        try expect.equal(0, open);
        try expect.equal(@min(options.end, text.len), at);
        try std.testing.expect(try events.next() == null);
        return out.toOwnedSlice(gpa);
    }

    fn expectMarked(self: *const Marker, want: []const u8, layers: []const ts.Layer, text: []const u8, options: ts.HighlightOptions) !void {
        var cursor: ts.HighlightCursor = try .init(gpa);
        defer cursor.deinit();
        var pauses: usize = 0;
        const got = try self.write(&cursor, layers, .{ .slice = text }, text, options, &pauses);
        defer gpa.free(got);
        try std.testing.expectEqualStrings(want, got);
        try expect.equal(0, pauses);
    }
};

/// `text`, one tree of `name`'s grammar, marked by `query`.
fn expectHighlights(name: []const u8, query: ts.QueryText, locals: ?ts.QueryText, names: []const []const u8, text: []const u8, options: ts.HighlightOptions, want: []const u8) !void {
    const g = try need(name);
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, text);
    defer tree.deinit();
    var highlights: ts.Highlights = try .init(gpa, g.language(), query, names, .{ .locals = locals });
    defer highlights.deinit();
    const marker: Marker = .{ .themes = &.{.{ .grammar = g, .highlights = &highlights }}, .names = names };
    const layers = [_]ts.Layer{.alone(g, tree)};
    try marker.expectMarked(want, &layers, text, options);
}

test "highlights: the last pattern of a node with a known name, inside those around it" {
    const query: ts.QueryText = .{ .dialect = .tree_sitter, .text =
        \\(string) @string
        \\(pair key: (string) @property @spell)
        \\(number) @number
        \\(array) @list
        \\(true) @constant.builtin
    };
    const text = "{\"a\": [1, true]} ";
    try expectHighlights("json", query, null, &.{ "string", "property", "number", "constant" }, text, .{}, "{«property \"a\"»: [«number 1», «constant true»]} ");
    try expectHighlights("json", query, null, &.{ "string", "list", "number" }, text, .{}, "{«string \"a\"»: «list [«number 1», true]»} ");
    try expectHighlights("json", query, null, &.{}, text, .{}, text);
    try expectHighlights("json", query, null, &.{"string"}, "", .{}, "");
}

test "highlights: nodes that start together nest by their ends, whatever the patterns' order" {
    const query: ts.QueryText = .{ .dialect = .tree_sitter, .text =
        \\(identifier) @name
        \\(binary_expression) @sum
    };
    try expectHighlights("c", query, null, &.{ "name", "sum" }, "int x = a + b + c;", .{}, "int «name x» = «sum «sum «name a» + «name b»» + «name c»»;");
}

test "highlights: a priority goes before the pattern's place and before nesting, in Neovim's dialect alone" {
    const text =
        \\((array) @list (#set! priority 110))
        \\((number) @first (#set! priority 101))
        \\(number) @second
    ;
    const names = [_][]const u8{ "list", "first", "second" };
    try expectHighlights("json", .{ .dialect = .neovim, .text = text }, null, &names, "[1]", .{}, "«list [»«first «list 1»»«list ]»");
    try expectHighlights("json", .{ .dialect = .tree_sitter, .text = text }, null, &names, "[1]", .{}, "«list [«second 1»]»");
    // A capture's own, the last that is set; a pattern's goes before it.
    for ([_][2][]const u8{
        .{ "((number) @first @second (#set! @first priority 90) (#set! @first priority 110))", "[«first 1»]" },
        .{ "((number) @first @second (#set! @first priority 110) (#set! @first priority 90))", "[«second 1»]" },
        .{ "((number) @first @second (#set! @first priority 110) (#set! priority 100))", "[«second 1»]" },
    }) |case| try expectHighlights("json", .{ .dialect = .neovim, .text = case[0] }, null, &names, "[1]", .{}, case[1]);
}

test "highlights: a reference looks like its definition, and (#is-not? local) leaves local names" {
    const query: ts.QueryText = .{ .dialect = .tree_sitter, .text =
        \\((identifier) @variable (#is-not? local))
        \\(formal_parameters (identifier) @variable.parameter)
    };
    const locals: ts.QueryText = .{ .dialect = .tree_sitter, .text =
        \\(function_declaration) @local.scope
        \\(formal_parameters (identifier) @local.definition)
        \\(identifier) @local.reference
    };
    const names = [_][]const u8{ "variable", "variable.parameter" };
    const text = "function f(a) { b; a; } a;";
    try expectHighlights("javascript", query, locals, &names, text, .{}, "function «variable f»(«variable.parameter a») { «variable b»; «variable.parameter a»; } «variable a»;");
    // A part of the text looks as it does in the whole, its definition before it.
    try expectHighlights("javascript", query, locals, &names, text, .{ .start = 14, .end = 23 }, "{ «variable b»; «variable.parameter a»; }");
    // The name nearest to a parameter's, where there is none for it, and none at all.
    try expectHighlights("javascript", query, locals, names[0..1], "function g(a) { a; }", .{}, "function «variable g»(«variable a») { «variable a»; }");
    try expectHighlights("javascript", .{ .dialect = .tree_sitter, .text = "((identifier) @variable (#is-not? local))" }, locals, &names, text, .{}, "function «variable f»(a) { «variable b»; a; } «variable a»;");
}

test "highlights: a part of the text cuts what is open at its ends" {
    const query: ts.QueryText = .{ .dialect = .tree_sitter, .text = "(array) @list (string) @string (number) @number" };
    const names = [_][]const u8{ "list", "string", "number" };
    const text = "[[\"abc\", 1], 2]";
    const cases = [_]struct { u32, u32, []const u8 }{
        .{ 0, 99, "«list [«list [«string \"abc\"», «number 1»]», «number 2»]»" },
        .{ 4, 6, "«list «list «string bc»»»" },
        .{ 7, 10, "«list «list , «number 1»»»" },
        .{ 11, 12, "«list ,»" },
        .{ 9, 9, "" },
        .{ 15, 99, "" },
        .{ 12, 4, "" },
    };
    for (cases) |case| {
        const start, const end, const want = case;
        try expectHighlights("json", query, null, &names, text, .{ .start = start, .end = end }, want);
    }
}

test "highlights: a layer's show inside its own ranges, above those of the layer around it" {
    const outer = try need("json");
    const inner = outer.*;
    const text = "[1, \"mid\", 2]";
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var whole = try parse(&parser, outer, text);
    defer whole.deinit();
    // `[1,` and ` 2]`: an array over the gap between them.
    const ranges = [_]ts.Range{
        .{ .start_byte = 0, .end_byte = 3, .end_point = .{ .column = 3 } },
        .{ .start_byte = 10, .start_point = .{ .column = 10 }, .end_byte = 13, .end_point = .{ .column = 13 } },
    };
    try parser.setIncludedRanges(&ranges);
    var parts = try parser.parseSlice(text, null);
    defer parts.deinit();
    try std.testing.expect(!parts.rootNode().hasError());

    const names = [_][]const u8{ "string", "list", "all" };
    var strings: ts.Highlights = try .init(gpa, outer.language(), .{ .dialect = .tree_sitter, .text = "(string) @string (array) @all" }, &names, .{});
    defer strings.deinit();
    var lists: ts.Highlights = try .init(gpa, outer.language(), .{ .dialect = .tree_sitter, .text = "(array) @list" }, &names, .{});
    defer lists.deinit();
    const marker: Marker = .{ .themes = &.{
        .{ .grammar = outer, .highlights = &strings },
        .{ .grammar = &inner, .highlights = &lists },
    }, .names = &names };
    const layers = [_]ts.Layer{
        .alone(outer, whole),
        .{ .id = 1, .parent = 0, .grammar = &inner, .tree = parts, .ranges = &ranges, .depth = 1 },
    };
    try marker.expectMarked("«all «list [1,» «string \"mid\"»,«list  2]»»", &layers, text, .{});
    try marker.expectMarked("«all «string id\"»,«list  »»", &layers, text, .{ .start = 6, .end = 11 });
    // Another name for each capture, and the layer without highlights left out.
    strings.setNames(&.{ "none", "string" });
    const renamed: Marker = .{ .themes = &.{.{ .grammar = outer, .highlights = &strings }}, .names = &.{ "none", "text" } };
    try renamed.expectMarked("[1, «text \"mid\"», 2]", &layers, text, .{});
}

test "highlights: an HTML document's script and style, each in its own language" {
    const html = try need("html");
    const js = try need("javascript");
    const css = try need("css");
    const text = "<p>a</p><script>let x = 1;</script><style>p { color: red; }</style>";
    const names: Names = .{};
    var layers: ts.Layers = try .init(gpa, html, &names.resolver, .{});
    defer layers.deinit();
    _ = try layers.update(io, .{ .slice = text }, .everything, .{});
    const known = [_][]const u8{ "tag", "raw", "keyword", "number", "property" };
    var of_html: ts.Highlights = try .init(gpa, html.language(), .{ .dialect = .tree_sitter, .text = "(tag_name) @tag (raw_text) @raw" }, &known, .{});
    defer of_html.deinit();
    var of_js: ts.Highlights = try .init(gpa, js.language(), .{ .dialect = .tree_sitter, .text = "\"let\" @keyword (number) @number" }, &known, .{});
    defer of_js.deinit();
    var of_css: ts.Highlights = try .init(gpa, css.language(), .{ .dialect = .tree_sitter, .text = "(property_name) @property (tag_name) @tag" }, &known, .{});
    defer of_css.deinit();
    const marker: Marker = .{ .themes = &.{
        .{ .grammar = html, .highlights = &of_html },
        .{ .grammar = js, .highlights = &of_js },
        .{ .grammar = css, .highlights = &of_css },
    }, .names = &known };
    const want = "<«tag p»>a</«tag p»>" ++
        "<«tag script»>«raw «keyword let» x = «number 1»;»</«tag script»>" ++
        "<«tag style»>«raw «tag p» { «property color»: red; }»</«tag style»>";
    try marker.expectMarked(want, layers.all(), text, .{});
    // The same from a snapshot, on another cursor.
    var snapshot = try layers.snapshot(gpa);
    defer snapshot.deinit();
    try marker.expectMarked(want, snapshot.layers, text, .{});
}

test "highlights: paused at every deadline they go on to the same events, from a reader too" {
    const g = try need("json");
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.append(gpa, '[');
    for (0..3000) |i| try text.print(gpa, "{{\"k{d}\": [{d}, \"v\"]}}, ", .{ i, i });
    try text.appendSlice(gpa, "null]\n");
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, text.items);
    defer tree.deinit();
    const names = [_][]const u8{ "string", "property", "number", "list" };
    var highlights: ts.Highlights = try .init(gpa, g.language(), .{ .dialect = .tree_sitter, .text = "(string) @string (pair key: (string) @property) (number) @number (array) @list" }, &names, .{});
    defer highlights.deinit();
    const marker: Marker = .{ .themes = &.{.{ .grammar = g, .highlights = &highlights }}, .names = &names };
    const layers = [_]ts.Layer{.alone(g, tree)};
    var cursor: ts.HighlightCursor = try .init(gpa);
    defer cursor.deinit();
    var pauses: usize = 0;
    const whole = try marker.write(&cursor, &layers, .{ .slice = text.items }, text.items, .{}, &pauses);
    defer gpa.free(whole);
    try expect.equal(0, pauses);

    const Pieces = struct {
        reader: ts.Input.Reader = .{ .read = read },
        text: []const u8,

        fn read(r: *const ts.Input.Reader, byte: u32, _: ts.Point) []const u8 {
            const self: *const @This() = @fieldParentPtr("reader", r);
            return self.text[@min(byte, self.text.len)..@min(self.text.len, byte +| 7)];
        }
    };
    const pieces: Pieces = .{ .text = text.items };
    const sliced = try marker.write(&cursor, &layers, .{ .reader = &pieces.reader }, text.items, .{ .deadline = std.Io.Clock.Timestamp.now(io, .awake) }, &pauses);
    defer gpa.free(sliced);
    try std.testing.expect(pauses > 2);
    try std.testing.expectEqualStrings(whole, sliced);
}

test "highlights: layers one after another take turns at one cursor each, however many" {
    const g = try need("json");
    const n = 500;
    // `[1][1]...`, a layer for each pair of brackets.
    const text: [n][3]u8 = @splat("[1]".*);
    const source = std.mem.asBytes(&text);
    var parser: ts.Parser = .init();
    defer parser.deinit();
    try parser.setLanguage(g.language());
    var trees: std.ArrayList(ts.Tree) = .empty;
    defer {
        for (trees.items) |*tree| tree.deinit();
        trees.deinit(gpa);
    }
    var layers: [n]ts.Layer = undefined;
    var ranges: [n][1]ts.Range = undefined;
    for (&layers, &ranges, 0..) |*layer, *range, i| {
        const start: u32 = @intCast(3 * i);
        range.* = .{.{ .start_byte = start, .start_point = .{ .column = start }, .end_byte = start + 3, .end_point = .{ .column = start + 3 } }};
        try parser.setIncludedRanges(range);
        try trees.ensureUnusedCapacity(gpa, 1);
        const tree = try parser.parseSlice(source, null);
        trees.appendAssumeCapacity(tree);
        layer.* = .{ .id = @intCast(i), .parent = null, .grammar = g, .tree = tree, .ranges = range, .depth = 0 };
    }
    const names = [_][]const u8{ "number", "list" };
    var highlights: ts.Highlights = try .init(gpa, g.language(), .{ .dialect = .tree_sitter, .text = "(number) @number (array) @list" }, &names, .{});
    defer highlights.deinit();
    const marker: Marker = .{ .themes = &.{.{ .grammar = g, .highlights = &highlights }}, .names = &names };
    var cursor: ts.HighlightCursor = try .init(gpa);
    defer cursor.deinit();
    var pauses: usize = 0;
    const got = try marker.write(&cursor, &layers, .{ .slice = source }, source, .{}, &pauses);
    defer gpa.free(got);
    const one = "«list [«number 1»]»";
    try expect.equal(n * one.len, got.len);
    for (0..n) |i| try std.testing.expectEqualStrings(one, got[i * one.len ..][0..one.len]);
    // A layer begins where the one before it ends: two are under way at most.
    try std.testing.expect(cursor.runs.items.len <= 2);
}

fn highlightOnce(allocator: std.mem.Allocator, g: *const ts.Grammar, layers: []const ts.Layer, text: []const u8) !void {
    var highlights: ts.Highlights = try .init(allocator, g.language(), .{ .dialect = .tree_sitter, .text = "(string) @string (number) @number (array) @list" }, &.{ "string", "number", "list" }, .{
        .locals = .{ .dialect = .tree_sitter, .text = "(array) @local.scope (pair key: (string) @local.definition) (string) @local.reference" },
    });
    defer highlights.deinit();
    const marker: Marker = .{ .themes = &.{.{ .grammar = g, .highlights = &highlights }}, .names = &.{} };
    var cursor: ts.HighlightCursor = try .init(allocator);
    defer cursor.deinit();
    var events = try cursor.events(io, layers, .{ .slice = text }, &marker.resolver, .{});
    while (events.next() catch |err| {
        // It stays where it failed.
        try std.testing.expectError(err, events.next());
        return err;
    }) |_| {}
}

test "highlights: running out of memory frees everything, and ends the events" {
    const g = try need("json");
    const text = "[{\"a\": [1, \"a\"]}, \"a\"]";
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, text);
    defer tree.deinit();
    const layers = [_]ts.Layer{.alone(g, tree)};
    try std.testing.checkAllAllocationFailures(gpa, highlightOnce, .{ g, @as([]const ts.Layer, &layers), @as([]const u8, text) });
}

/// Whatever is highlighted, the events cover the text once and nest, and the
/// events of a part are the whole's for that part.
fn highlightsNest(g: *const ts.Grammar, case: *shakedown.Case) !void {
    const s = case.source;
    const alphabet = "[]{}\",:1 \nat";
    const text = try case.gpa.alloc(u8, shakedown.gen.intRange(s, usize, 0, 80));
    for (text) |*b| b.* = alphabet[shakedown.gen.intRange(s, usize, 0, alphabet.len - 1)];
    const from = shakedown.gen.intRange(s, u32, 0, @intCast(text.len));
    const to = shakedown.gen.intRange(s, u32, from, @intCast(text.len));
    case.note("{d}..{d} of \"{s}\"", .{ from, to, text });
    var parser: ts.Parser = .init();
    defer parser.deinit();
    var tree = try parse(&parser, g, text);
    defer tree.deinit();
    const names = [_][]const u8{ "a", "b", "c", "d", "e" };
    var highlights: ts.Highlights = try .init(gpa, g.language(), .{ .dialect = .neovim, .text =
        \\(string) @a
        \\((array) @b (#set! priority 101))
        \\(_ (number) @c) @d
        \\(ERROR) @e
        \\((object) @e (#set! priority 99))
    }, &names, .{});
    defer highlights.deinit();
    const marker: Marker = .{ .themes = &.{.{ .grammar = g, .highlights = &highlights }}, .names = &names };
    const layers = [_]ts.Layer{.alone(g, tree)};
    var cursor: ts.HighlightCursor = try .init(gpa);
    defer cursor.deinit();

    // The highlights open at each byte, from the whole and from the part.
    var open: [2][80]u64 = @splat(@splat(0));
    for (&open, [_]ts.HighlightOptions{ .{}, .{ .start = from, .end = to } }) |*at, options| {
        var events = try cursor.events(io, &layers, .{ .slice = text }, &marker.resolver, options);
        // The names open, the last in the lowest digit.
        var stack: std.ArrayList(u32) = .empty;
        defer stack.deinit(gpa);
        var place = options.start;
        while (try events.next()) |event| switch (event) {
            .start => |name| try stack.append(gpa, name),
            .end => _ = stack.pop() orelse return error.TestUnexpectedResult,
            .source => |piece| {
                try expect.equal(place, piece.start);
                var all: u64 = 0;
                for (stack.items) |name| all = all *% 31 +% (name + 1);
                @memset(at[piece.start..piece.end], all);
                place = piece.end;
            },
        };
        try expect.equal(0, stack.items.len);
        try expect.equal(@min(options.end, text.len), place);
    }
    try expect.equalSlices(u64, open[0][from..to], open[1][from..to]);
}

test "fuzz: highlight events nest, and a part's are the whole's" {
    const g = try need("json");
    try shakedown.check(gpa, g, highlightsNest, .{ .cases = 400, .seed = 0x41e });
}
