//! Query predicates: compiled once per query, evaluated per match.
//!
//! The runtime parses `(#name? ...)` and `(#name! ...)` into steps and leaves
//! their meaning to the binding. This file gives them the meaning of the
//! query's dialect:
//!
//! - `.neovim` follows `runtime/lua/vim/treesitter/query.lua`: a predicate
//!   over a capture with no nodes holds, `not-` negates the whole result,
//!   `any-of?`, `has-ancestor?` and `has-parent?` hold when any node does.
//! - `.tree_sitter` follows the Rust binding (`lib/binding_rust/lib.rs`):
//!   every node must satisfy the predicate (or any node, with `any-`), so a
//!   capture with no nodes satisfies everything but an `any-` predicate.
//!   `eq?` of two captures compares their nodes pair by pair: every pair,
//!   and as many nodes of each, or any pair, with `any-`.

const std = @import("std");
const c = @import("c.zig");
const seam = @import("seam.zig");
const types = @import("types.zig");
const node_mod = @import("node.zig");
const language = @import("language.zig");
const regex = @import("regex.zig");
const lua = @import("lua_pattern.zig");

const Dialect = language.Dialect;
const Node = node_mod.Node;

pub const Arg = union(enum) {
    capture: u32,
    string: []const u8,
};

/// `(#set! key value)` or `(#set! @capture key value)`; also `is?` and
/// `is-not?`, which tags queries use as assertions.
pub const Property = struct {
    key: []const u8,
    value: ?[]const u8 = null,
    /// A value that names a capture: `(#set! @label url @url)`.
    value_capture: ?u32 = null,
    capture: ?u32 = null,
};

/// A directive the query states and the consumer applies: `offset!`,
/// `trim!`, `gsub!`, `strip!`, `select-adjacent!`, or any other `!`.
pub const Directive = struct {
    name: []const u8,
    args: []const Arg,
};

/// A predicate left to the consumer to evaluate, its name with the `?`.
pub const Predicate = struct {
    name: []const u8,
    args: []const Arg,
};

pub const Filter = struct {
    capture: u32,
    negate: bool = false,
    any: bool = false,
    test_: Test,

    pub const Test = union(enum) {
        eq_string: []const u8,
        eq_capture: u32,
        any_of: []const []const u8,
        regex: regex.Program,
        lua: lua.Pattern,
        contains: []const []const u8,
        has_ancestor: []const []const u8,
        has_parent: []const []const u8,
        kind_eq: []const []const u8,
    };
};

pub const Pattern = struct {
    filters: []Filter = &.{},
    properties: []Property = &.{},
    is: []Property = &.{},
    is_not: []Property = &.{},
    directives: []Directive = &.{},
    /// The predicates the query's options pass through.
    passed: []Predicate = &.{},
};

pub const CompileError = error{ UnsupportedPredicate, InvalidPredicate, InvalidPattern, OutOfMemory };

pub const Failure = struct {
    pattern: u32 = 0,
    name: []const u8 = "",
};

/// Compile one pattern's steps. Strings are borrowed from the query, whose
/// string table lives as long as it does.
pub fn compilePattern(
    gpa: std.mem.Allocator,
    query: *const c.Query,
    pattern_index: u32,
    dialect: Dialect,
    passthrough: []const []const u8,
    unicode: ?*const regex.Unicode,
    failure: *Failure,
) CompileError!Pattern {
    var count: u32 = 0;
    const steps_ptr = c.ts_query_predicates_for_pattern(query, pattern_index, &count);
    const steps = seam.slice(c.QueryPredicateStep, steps_ptr, count);

    var filters: std.ArrayList(Filter) = .empty;
    var properties: std.ArrayList(Property) = .empty;
    var is: std.ArrayList(Property) = .empty;
    var is_not: std.ArrayList(Property) = .empty;
    var directives: std.ArrayList(Directive) = .empty;
    var passed: std.ArrayList(Predicate) = .empty;
    errdefer {
        for (filters.items) |*f| deinitFilter(gpa, f);
        filters.deinit(gpa);
        properties.deinit(gpa);
        is.deinit(gpa);
        is_not.deinit(gpa);
        for (directives.items) |d| gpa.free(d.args);
        directives.deinit(gpa);
        for (passed.items) |p| gpa.free(p.args);
        passed.deinit(gpa);
    }

    var args: std.ArrayList(Arg) = .empty;
    defer args.deinit(gpa);
    var start: usize = 0;
    for (steps, 0..) |step, i| {
        if (step.type != .Done) continue;
        const pred = steps[start..i];
        start = i + 1;
        if (pred.len == 0 or pred[0].type != .String) return error.InvalidPredicate;
        const name = string(query, pred[0].value_id);
        failure.* = .{ .pattern = pattern_index, .name = name };
        args.clearRetainingCapacity();
        for (pred[1..]) |a| try args.append(gpa, switch (a.type) {
            .Capture => .{ .capture = a.value_id },
            .String => .{ .string = string(query, a.value_id) },
            .Done => unreachable,
        });

        if (std.mem.endsWith(u8, name, "!")) {
            if (std.mem.eql(u8, name, "set!")) {
                try properties.append(gpa, try property(args.items));
            } else {
                try directives.ensureUnusedCapacity(gpa, 1);
                directives.appendAssumeCapacity(.{ .name = name, .args = try gpa.dupe(Arg, args.items) });
            }
            continue;
        }
        const passes = for (passthrough) |pass| {
            if (std.mem.eql(u8, pass, name)) break true;
        } else false;
        if (passes) {
            try passed.ensureUnusedCapacity(gpa, 1);
            passed.appendAssumeCapacity(.{ .name = name, .args = try gpa.dupe(Arg, args.items) });
            continue;
        }
        if (std.mem.eql(u8, name, "is?")) {
            try is.append(gpa, try property(args.items));
            continue;
        }
        if (std.mem.eql(u8, name, "is-not?")) {
            try is_not.append(gpa, try property(args.items));
            continue;
        }
        try filters.ensureUnusedCapacity(gpa, 1);
        if (try filter(gpa, name, args.items, dialect, unicode)) |f| {
            filters.appendAssumeCapacity(f);
            continue;
        }
        return error.UnsupportedPredicate;
    }
    if (start != steps.len) return error.InvalidPredicate;

    // Each list's items are the list's until the pattern owns them.
    var owned: Pattern = .{};
    errdefer deinitPattern(gpa, &owned);
    owned.filters = try filters.toOwnedSlice(gpa);
    owned.properties = try properties.toOwnedSlice(gpa);
    owned.is = try is.toOwnedSlice(gpa);
    owned.is_not = try is_not.toOwnedSlice(gpa);
    owned.directives = try directives.toOwnedSlice(gpa);
    owned.passed = try passed.toOwnedSlice(gpa);
    return owned;
}

pub fn deinitPattern(gpa: std.mem.Allocator, p: *Pattern) void {
    for (p.filters) |*f| deinitFilter(gpa, f);
    gpa.free(p.filters);
    gpa.free(p.properties);
    gpa.free(p.is);
    gpa.free(p.is_not);
    for (p.directives) |d| gpa.free(d.args);
    gpa.free(p.directives);
    for (p.passed) |pass| gpa.free(pass.args);
    gpa.free(p.passed);
    p.* = undefined;
}

fn deinitFilter(gpa: std.mem.Allocator, f: *Filter) void {
    switch (f.test_) {
        .regex => |*r| r.deinit(gpa),
        .any_of, .contains, .has_ancestor, .has_parent, .kind_eq => |list| gpa.free(list),
        else => {},
    }
}

fn string(query: *const c.Query, id: u32) []const u8 {
    var len: u32 = 0;
    const p = c.ts_query_string_value_for_id(query, id, &len);
    return seam.slice(u8, p, len);
}

fn property(args: []const Arg) CompileError!Property {
    var p: Property = .{ .key = "" };
    var rest = args;
    if (rest.len > 0 and rest[0] == .capture) {
        p.capture = rest[0].capture;
        rest = rest[1..];
    }
    if (rest.len == 0 or rest[0] != .string) return error.InvalidPredicate;
    p.key = rest[0].string;
    if (rest.len > 1) switch (rest[1]) {
        .string => |v| p.value = v,
        .capture => |k| p.value_capture = k,
    };
    if (rest.len > 2) return error.InvalidPredicate;
    return p;
}

fn strings(gpa: std.mem.Allocator, args: []const Arg) CompileError![]const []const u8 {
    const out = try gpa.alloc([]const u8, args.len);
    errdefer gpa.free(out);
    for (args, out) |a, *o| {
        if (a != .string) return error.InvalidPredicate;
        o.* = a.string;
    }
    return out;
}

/// The filter a predicate name means in `dialect`, or null for a name it does
/// not know.
fn filter(gpa: std.mem.Allocator, full: []const u8, args: []const Arg, dialect: Dialect, unicode: ?*const regex.Unicode) CompileError!?Filter {
    var name = full;
    var f: Filter = .{ .capture = 0, .test_ = undefined };
    if (std.mem.startsWith(u8, name, "not-")) {
        f.negate = true;
        name = name[4..];
    }
    if (std.mem.startsWith(u8, name, "any-")) {
        f.any = true;
        name = name[4..];
    }
    // Neovim also spells the negation `any-not-`; tree-sitter does too.
    if (!f.negate and std.mem.startsWith(u8, name, "not-")) {
        f.negate = true;
        name = name[4..];
    }
    if (args.len == 0 or args[0] != .capture) {
        return if (isKnown(name, dialect)) error.InvalidPredicate else null;
    }
    f.capture = args[0].capture;
    const rest = args[1..];

    if (std.mem.eql(u8, name, "eq?")) {
        if (rest.len != 1) return error.InvalidPredicate;
        f.test_ = switch (rest[0]) {
            .string => |s| .{ .eq_string = s },
            .capture => |k| .{ .eq_capture = k },
        };
    } else if (std.mem.eql(u8, name, "of?")) {
        // `any-of?`: "any" here is part of the name, not the quantifier.
        if (!f.any) return null;
        f.any = false;
        f.test_ = .{ .any_of = try strings(gpa, rest) };
    } else if (std.mem.eql(u8, name, "match?") or (dialect == .neovim and std.mem.eql(u8, name, "vim-match?"))) {
        if (rest.len != 1 or rest[0] != .string) return error.InvalidPredicate;
        f.test_ = .{ .regex = try regex.compile(gpa, rest[0].string, if (dialect == .neovim) .vim else .rust, unicode) };
    } else if (dialect == .neovim and std.mem.eql(u8, name, "lua-match?")) {
        if (rest.len != 1 or rest[0] != .string) return error.InvalidPredicate;
        f.test_ = .{ .lua = lua.Pattern.init(rest[0].string) catch return error.InvalidPattern };
    } else if (dialect == .neovim and std.mem.eql(u8, name, "contains?")) {
        f.test_ = .{ .contains = try strings(gpa, rest) };
    } else if (dialect == .neovim and std.mem.eql(u8, name, "has-ancestor?")) {
        f.test_ = .{ .has_ancestor = try strings(gpa, rest) };
    } else if (dialect == .neovim and std.mem.eql(u8, name, "has-parent?")) {
        f.test_ = .{ .has_parent = try strings(gpa, rest) };
    } else if (dialect == .neovim and std.mem.eql(u8, name, "kind-eq?")) {
        f.test_ = .{ .kind_eq = try strings(gpa, rest) };
    } else return null;
    return f;
}

fn isKnown(name: []const u8, dialect: Dialect) bool {
    const common = [_][]const u8{ "eq?", "of?", "match?" };
    const neovim = [_][]const u8{ "vim-match?", "lua-match?", "contains?", "has-ancestor?", "has-parent?", "kind-eq?" };
    for (common) |n| if (std.mem.eql(u8, n, name)) return true;
    if (dialect == .neovim) for (neovim) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

// ---------------------------------------------------------------------------
// Evaluation
// ---------------------------------------------------------------------------

pub const scratch_size = 16 * 1024;

/// Per-cursor working memory: evaluating predicates allocates nothing.
pub const Scratch = struct {
    matcher: regex.Matcher,
    text: [scratch_size]u8,
    other: [scratch_size]u8,
};

/// A node a query's pattern captured, and which of the query's capture names it
/// was captured under.
pub const Capture = extern struct {
    node: Node,
    index: u32,

    comptime {
        std.debug.assert(@sizeOf(Capture) == @sizeOf(c.QueryCapture));
    }
};

/// As much of a node's text, in UTF-8, as is borrowed from a slice input or
/// fits `buffer`. U+FFFD stands for what is no character.
fn nodeText(input: types.Input, n: Node, buffer: []u8, spare: []u8) []const u8 {
    const start = startOf(n);
    const end = n.endByte();
    if (input == .slice) return n.text(input.slice);
    const encoding = input.encoding();
    if (encoding == .utf8) return input.copy(start, end, buffer);
    const raw = input.copy(start, end, spare);
    const whole = if (raw.len == end - start.byte) raw.len else encoding.whole(raw);
    var out: usize = 0;
    var at: usize = 0;
    while (at < whole) {
        const ch = encoding.next(raw[at..]);
        at += ch.len;
        var utf8: [4]u8 = undefined;
        const bytes = ch.utf8(&utf8);
        if (bytes.len > buffer.len - out) break;
        @memcpy(buffer[out..][0..bytes.len], bytes);
        out += bytes.len;
    }
    return buffer[0..out];
}

fn startOf(n: Node) types.Position {
    return .{ .byte = n.startByte(), .point = n.startPoint() };
}

fn kindIn(n: Node, kinds: []const []const u8) bool {
    const k = n.kind();
    for (kinds) |want| if (std.mem.eql(u8, want, k)) return true;
    return false;
}

fn hasAncestor(n: Node, kinds: []const []const u8) bool {
    // Down from the root, as Neovim's __has_ancestor does: one descent.
    const tree: *const c.Tree = n.raw.tree orelse return false;
    var at: Node = .{ .raw = c.ts_tree_root_node(tree) };
    while (!at.eql(n)) {
        if (kindIn(at, kinds)) return true;
        at = at.childWithDescendant(n) orelse return false;
    }
    return false;
}

fn substring(haystack: []const u8, needles: []const []const u8, any: bool) bool {
    for (needles) |needle| {
        const found = std.mem.find(u8, haystack, needle) != null;
        if (any and found) return true;
        if (!any and !found) return false;
    }
    return !any;
}

/// Whether two nodes' texts are equal, compared whole, however long. In
/// any encoding the texts are equal exactly when their bytes are. A reader's
/// text goes in blocks of the scratch's size: a block of one node copied,
/// the same span of the other compared with it as it is read.
fn sameText(input: types.Input, a: Node, b: Node, scratch: *Scratch) bool {
    var a_at = startOf(a);
    var b_at = startOf(b);
    const a_end = a.endByte();
    const len = a_end - a_at.byte;
    if (b.endByte() - b_at.byte != len) return false;
    if (input == .slice) {
        const s = input.slice;
        if (a_at.byte + len > s.len or b_at.byte + len > s.len) return false;
        return std.mem.eql(u8, s[a_at.byte..][0..len], s[b_at.byte..][0..len]);
    }
    const e = input.encoding();
    while (a_at.byte < a_end) {
        const block = input.copy(a_at, a_end, &scratch.text);
        // A reader that ends inside the node has no text to compare.
        if (block.len != @min(a_end - a_at.byte, scratch_size)) return false;
        if (!sameBytes(input, b_at, block)) return false;
        // A custom encoding's next block starts with what this one cut.
        const whole = if (e != .custom or a_at.byte + block.len == a_end) block.len else e.whole(block);
        a_at = a_at.after(block[0..whole], e);
        b_at = b_at.after(block[0..whole], e);
    }
    return true;
}

/// Whether the input holds `expected` from `start`.
fn sameBytes(input: types.Input, start: types.Position, expected: []const u8) bool {
    const Compare = struct {
        expected: []const u8,
        equal: bool = true,

        fn visit(cmp: *@This(), chunk: []const u8) bool {
            if (chunk.len > cmp.expected.len or !std.mem.eql(u8, chunk, cmp.expected[0..chunk.len])) {
                cmp.equal = false;
                return false;
            }
            cmp.expected = cmp.expected[chunk.len..];
            return true;
        }
    };
    var cmp: Compare = .{ .expected = expected };
    input.chunks(start, start.byte + @as(u32, @intCast(expected.len)), &cmp, Compare.visit);
    return cmp.equal and cmp.expected.len == 0;
}

/// Whether a node's text is `literal` (UTF-8), compared whole, however long:
/// UTF-8 text byte for byte as it is read, any other a character at a time.
fn isLiteral(input: types.Input, n: Node, literal: []const u8) bool {
    const start = startOf(n);
    const end = n.endByte();
    const encoding = input.encoding();
    if (encoding == .utf8) return end - start.byte == literal.len and sameBytes(input, start, literal);
    const Expected = struct {
        points: std.unicode.Utf8Iterator,

        fn push(e: *@This(), cp: u21) bool {
            return e.points.nextCodepoint() == cp;
        }
    };
    var expected: Expected = .{ .points = (std.unicode.Utf8View.init(literal) catch return false).iterator() };
    var characters: Characters(*Expected, Expected.push) = .{ .encoding = encoding, .sink = &expected };
    input.chunks(start, end, &characters, @TypeOf(characters).feed);
    return characters.finish() and expected.points.nextCodepoint() == null;
}

/// A text's characters given to `push` one by one, the text fed as it is read,
/// in pieces that end anywhere. What is no character is U+FFFD, as
/// `Tags.docText` reads it. `push` returns false to have no more.
fn Characters(comptime Sink: type, comptime push: fn (Sink, u21) bool) type {
    return struct {
        encoding: types.Encoding,
        sink: Sink,
        /// What earlier pieces ended with: fewer bytes than any character may take.
        held: [types.Encoding.max_len]u8 = undefined,
        held_len: u3 = 0,
        stopped: bool = false,

        const Self = @This();

        fn feed(s: *Self, piece: []const u8) bool {
            var rest = piece;
            while (rest.len != 0 and !s.stopped) {
                if (s.held_len == 0 and rest.len >= s.held.len) {
                    const ch = s.encoding.next(rest);
                    rest = rest[ch.len..];
                    s.stopped = !push(s.sink, ch.code_point);
                    continue;
                }
                s.held[s.held_len] = rest[0];
                s.held_len += 1;
                rest = rest[1..];
                if (s.held_len < s.held.len) continue;
                s.take();
                // What is held now is this piece's own again: read on from there.
                const read = piece.len - rest.len;
                if (s.held_len <= read) {
                    rest = piece[read - s.held_len ..];
                    s.held_len = 0;
                }
            }
            return !s.stopped;
        }

        /// The character the held bytes start with.
        fn take(s: *Self) void {
            const ch = s.encoding.next(s.held[0..s.held_len]);
            const left = s.held[ch.len..s.held_len];
            @memmove(s.held[0..left.len], left);
            s.held_len = @intCast(left.len);
            s.stopped = !push(s.sink, ch.code_point);
        }

        /// The end of the text: false when `push` stopped before it.
        fn finish(s: *Self) bool {
            while (s.held_len != 0 and !s.stopped) s.take();
            return !s.stopped;
        }
    };
}

fn matchCharacter(m: *regex.Matcher, cp: u21) bool {
    m.push(cp);
    return !m.matched;
}

const MatcherFeed = Characters(*regex.Matcher, matchCharacter);

fn matchBytes(m: *regex.Matcher, chunk: []const u8) bool {
    m.feed(chunk);
    return !m.matched;
}

test "UTF-16 text reaches a matcher whole, in any pieces, a lone surrogate as U+FFFD" {
    const gpa = std.testing.allocator;
    const m = try gpa.create(regex.Matcher);
    defer gpa.destroy(m);
    @memset(std.mem.asBytes(&m.lists), 0);
    const cases = [_]struct { []const u8, []const u16 }{
        .{ "^a\u{1f600}b$", &.{ 'a', 0xd83d, 0xde00, 'b' } },
        .{ "^a\u{fffd}b$", &.{ 'a', 0xd83d, 'b' } },
        .{ "^a\u{fffd}b$", &.{ 'a', 0xde00, 'b' } },
        .{ "^\u{fffd}\u{1f600}$", &.{ 0xd83d, 0xd83d, 0xde00 } },
        .{ "^a\u{fffd}$", &.{ 'a', 0xd83d } },
    };
    for (cases) |case| for ([_]types.Encoding{ .utf16le, .utf16be }) |encoding| for (1..10) |piece| {
        var program = try regex.compile(gpa, case[0], .rust, null);
        defer program.deinit(gpa);
        var bytes: [8]u8 = undefined;
        for (case[1], 0..) |u, i| std.mem.writeInt(u16, bytes[2 * i ..][0..2], u, if (encoding == .utf16le) .little else .big);
        m.start(&program);
        var f: MatcherFeed = .{ .encoding = encoding, .sink = m };
        var pieces = std.mem.window(u8, bytes[0 .. 2 * case[1].len], piece, piece);
        while (pieces.next()) |p| _ = f.feed(p);
        _ = f.finish();
        try std.testing.expect(m.finish());
    };
}

/// Why evaluating a match's predicates stops without an answer: a Lua
/// pattern's search was canceled or ran past its step budget.
pub const EvalError = lua.FindError;

/// Does one node satisfy the base test (before negation)?
fn holds(io: std.Io, f: *const Filter, n: Node, match: []const Capture, input: types.Input, scratch: *Scratch) EvalError!bool {
    switch (f.test_) {
        .has_parent => |kinds| return if (n.parent()) |p| kindIn(p, kinds) else false,
        .has_ancestor => |kinds| return hasAncestor(n, kinds),
        .kind_eq => |kinds| return kindIn(n, kinds),
        .regex => |*program| {
            const m = &scratch.matcher;
            m.start(program);
            const encoding = input.encoding();
            if (encoding == .utf8) {
                input.chunks(startOf(n), n.endByte(), m, matchBytes);
                return m.finish();
            }
            var characters: MatcherFeed = .{ .encoding = encoding, .sink = m };
            input.chunks(startOf(n), n.endByte(), &characters, MatcherFeed.feed);
            _ = characters.finish();
            return m.finish();
        },
        else => {},
    }
    const text = nodeText(input, n, &scratch.text, &scratch.other);
    switch (f.test_) {
        .eq_string => |s| return isLiteral(input, n, s),
        .eq_capture => |k| {
            for (match) |cap| if (cap.index == k) return sameText(input, n, cap.node, scratch);
            return false;
        },
        .any_of => |list| {
            for (list) |s| if (isLiteral(input, n, s)) return true;
            return false;
        },
        .lua => |pattern| return lua.find(io, text, pattern),
        .contains => |list| return substring(text, list, f.any),
        else => unreachable,
    }
}

/// Does the match satisfy every filter of its pattern? A cancellation point
/// on `io`, in Lua patterns' searches.
pub fn satisfies(io: std.Io, filters: []const Filter, match: []const Capture, input: types.Input, dialect: Dialect, scratch: *Scratch) EvalError!bool {
    for (filters) |*f| if (!try satisfiesOne(io, f, match, input, dialect, scratch)) return false;
    return true;
}

/// `eq?` of two captures in `.tree_sitter`: the first node of one with the
/// first of the other, and so on.
fn pairwise(f: *const Filter, match: []const Capture, input: types.Input, scratch: *Scratch) bool {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        const a = nextOf(match, &i, f.capture);
        const b = nextOf(match, &j, f.test_.eq_capture);
        if (a == null or b == null) return !f.any and a == null and b == null;
        const r = sameText(input, a.?, b.?, scratch) != f.negate;
        if (f.any and r) return true;
        if (!f.any and !r) return false;
    }
}

/// The next node of `capture` in `match` from `at`, moved past it.
fn nextOf(match: []const Capture, at: *usize, capture: u32) ?Node {
    while (at.* < match.len) {
        const cap = match[at.*];
        at.* += 1;
        if (cap.index == capture) return cap.node;
    }
    return null;
}

fn satisfiesOne(io: std.Io, f: *const Filter, match: []const Capture, input: types.Input, dialect: Dialect, scratch: *Scratch) EvalError!bool {
    // `any-of?`, `has-ancestor?` and `has-parent?` hold when any node does,
    // in Neovim; `contains?` folds `any` into its strings.
    const any = f.any or (dialect == .neovim and switch (f.test_) {
        .any_of, .has_ancestor, .has_parent => true,
        else => false,
    });
    const per_string = f.test_ == .contains;
    var seen = false;
    switch (dialect) {
        .neovim => {
            var result: bool = if (any and !per_string) false else true;
            for (match) |cap| {
                if (cap.index != f.capture) continue;
                seen = true;
                const r = try holds(io, f, cap.node, match, input, scratch);
                if (per_string) {
                    if (f.any and r) {
                        result = true;
                        break;
                    }
                    if (!f.any and !r) {
                        result = false;
                        break;
                    }
                    continue;
                }
                if (any and r) {
                    result = true;
                    break;
                }
                if (!any and !r) {
                    result = false;
                    break;
                }
            }
            if (!seen) result = true;
            return result != f.negate;
        },
        .tree_sitter => {
            if (f.test_ == .eq_capture) return pairwise(f, match, input, scratch);
            // nodes.all(test == positive), or nodes.any(...) with `any-`.
            for (match) |cap| {
                if (cap.index != f.capture) continue;
                const r = (try holds(io, f, cap.node, match, input, scratch)) != f.negate;
                if (any and r) return true;
                if (!any and !r) return false;
            }
            return !any;
        },
    }
}
