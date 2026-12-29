//! Local names: the scopes a locals query finds in a tree, and what each
//! defines.
//!
//! The captures are tree-sitter's (`local.scope`, `local.definition`,
//! `local.definition-value`, `local.reference`) and nvim-treesitter's
//! (`local.definition.<kind>`). Tags ask whether a name is local, highlights
//! which definition it refers to.

const std = @import("std");
const expect = @import("shakedown").expect;
const types = @import("types.zig");
const regex = @import("regex.zig");
const language_mod = @import("language.zig");
const query_mod = @import("query.zig");

const Query = query_mod.Query;
const Range = types.Range;

/// A compiled locals query, and what its captures and patterns mean.
pub const Locals = struct {
    query: Query,
    scope: ?u32,
    reference: ?u32,
    /// The value a definition of the same match is given: until it ends, the
    /// name refers to what it did before.
    value: ?u32,
    /// By capture index: a definition capture.
    definition: []bool,
    /// By pattern: its scopes show their parents' definitions.
    inherits: []bool,

    pub fn init(gpa: std.mem.Allocator, lang: language_mod.Language, text: language_mod.QueryText, unicode: ?*const regex.Unicode) Query.Error!Locals {
        var query = try Query.init(gpa, lang, text.text, .{ .dialect = text.dialect, .unicode = unicode });
        errdefer query.deinit();
        const definition = try gpa.alloc(bool, query.captureCount());
        errdefer gpa.free(definition);
        for (definition, 0..) |*d, i| {
            const name = query.captureName(@intCast(i));
            d.* = std.mem.eql(u8, name, "local.definition") or std.mem.startsWith(u8, name, "local.definition.");
        }
        const inherits = try gpa.alloc(bool, query.patternCount());
        for (inherits, 0..) |*h, i| {
            const p = query.property(@intCast(i), "local.scope-inherits", null);
            h.* = if (p) |set| !std.mem.eql(u8, set.value orelse "", "false") else true;
        }
        return .{
            .query = query,
            .scope = query.captureIndex("local.scope"),
            .reference = query.captureIndex("local.reference"),
            .value = query.captureIndex("local.definition-value"),
            .definition = definition,
            .inherits = inherits,
        };
    }

    pub fn deinit(l: *Locals) void {
        const gpa = l.query.gpa;
        gpa.free(l.definition);
        gpa.free(l.inherits);
        l.query.deinit();
        l.* = undefined;
    }
};

/// The scopes of one tree, each with the names defined in it: `begin`, `add`
/// for every match of the locals query, `finish`, and then the questions. All
/// of it is in the arena it is given.
pub const Scopes = struct {
    /// By where they start, one around another before it: `nest`'s order.
    list: std.ArrayList(Scope) = .empty,
    /// After `finish`, by where each is first seen.
    definitions: std.ArrayList(Definition) = .empty,
    /// The nodes captured as definitions, each its place in `definitions`,
    /// and as references: by their bytes, and only with `Uses.after`.
    defined: std.AutoHashMapUnmanaged([2]u32, u32) = .empty,
    referenced: std.AutoHashMapUnmanaged([2]u32, void) = .empty,
    /// How many scopes the lookups went through: what they cost.
    looked: u64 = 0,

    pub const Scope = struct {
        range: Range,
        inherits: bool,
        /// How many scopes were found before it.
        found: u32,
        /// The innermost scope around it, in `list`; the whole text's is its own.
        parent: u32 = 0,
        names: std.StringHashMapUnmanaged(Name) = .empty,
    };

    /// One name in one scope.
    pub const Name = struct {
        /// The first byte of its first definition.
        first: u32,
        /// Its definitions in `definitions`' order, linked by `Definition.next`:
        /// the next one to be seen, and the last.
        next: ?u32,
        last: u32,
        /// The latest one seen by where `use` last asked.
        current: ?u32 = null,
    };

    pub const Definition = struct {
        range: Range,
        text: []const u8,
        /// How many scopes were found before it.
        found: u32,
        /// The byte from which the name refers to it.
        from: u32,
        /// The same name's next definition in the same scope.
        next: ?u32 = null,
        /// The highlight its references take: the caller's to set.
        highlight: ?u32 = null,
    };

    /// What a node is to its scopes: with the definition's place in
    /// `definitions`.
    pub const Use = union(enum) { none, definition: u32, reference: u32 };

    /// Longer names are never local.
    pub const max_name = 1024;

    /// The whole text is a scope that inherits nothing, as in tags.rs.
    const whole: Scope = .{ .range = .everything, .inherits = false, .found = 0 };

    pub fn begin(arena: std.mem.Allocator) error{OutOfMemory}!Scopes {
        var s: Scopes = .{};
        try s.list.append(arena, whole);
        return s;
    }

    /// Enter what `match` captures. With `after`, references that end past
    /// that byte are kept for `use`, which is what answers for them.
    pub fn add(s: *Scopes, arena: std.mem.Allocator, l: *const Locals, match: query_mod.Match, input: types.Input, after: ?u32) error{OutOfMemory}!void {
        var value_end: u32 = 0;
        for (match.captures) |cap| {
            if (l.value == cap.index) value_end = @max(value_end, cap.node.endByte());
        }
        for (match.captures) |cap| {
            const r = cap.node.range();
            const found: u32 = @intCast(s.list.items.len);
            if (l.scope == cap.index) {
                try s.list.append(arena, .{ .range = r, .inherits = l.inherits[match.pattern], .found = found });
            } else if (l.definition[cap.index]) {
                if (r.end_byte - r.start_byte > max_name) continue;
                const text = try arena.alloc(u8, r.end_byte - r.start_byte);
                try s.definitions.append(arena, .{
                    .range = r,
                    .text = input.copy(r.start(), r.end_byte, text),
                    .found = found,
                    .from = @max(r.end_byte, value_end),
                });
            } else if (l.reference == cap.index) {
                const from = after orelse continue;
                if (r.end_byte > from) try s.referenced.put(arena, .{ r.start_byte, r.end_byte }, {});
            }
        }
    }

    /// Every match is in: order the scopes and enter the definitions in them.
    /// With `uses`, `use` answers.
    pub fn finish(s: *Scopes, arena: std.mem.Allocator, uses: bool) error{OutOfMemory}!void {
        s.nest();
        std.mem.sort(Definition, s.definitions.items, {}, struct {
            fn less(_: void, a: Definition, b: Definition) bool {
                if (a.from != b.from) return a.from < b.from;
                return a.range.start_byte < b.range.start_byte;
            }
        }.less);
        for (s.definitions.items, 0..) |d, i| {
            try s.define(arena, @intCast(i));
            if (uses) try s.defined.put(arena, .{ d.range.start_byte, d.range.end_byte }, @intCast(i));
        }
    }

    /// Order the scopes and give each its parent. They are nodes of one
    /// tree and the whole text, so of two that meet, one holds the other.
    fn nest(s: *Scopes) void {
        const items = s.list.items;
        std.mem.sort(Scope, items, {}, struct {
            fn less(_: void, a: Scope, b: Scope) bool {
                if (a.range.start_byte != b.range.start_byte) return a.range.start_byte < b.range.start_byte;
                if (a.range.end_byte != b.range.end_byte) return a.range.end_byte > b.range.end_byte;
                return a.found < b.found;
            }
        }.less);
        for (items[1..], 0..) |*scope, before| {
            var above: u32 = @intCast(before);
            while (items[above].range.end_byte < scope.range.end_byte) above = items[above].parent;
            scope.parent = above;
        }
    }

    /// Enter definition `index` in the innermost scope around it that was
    /// found before it: tags.rs knows no other yet.
    fn define(s: *Scopes, arena: std.mem.Allocator, index: u32) error{OutOfMemory}!void {
        const d = s.definitions.items[index];
        var at = s.innermost(d.range);
        while (s.list.items[at].found >= d.found) at = s.list.items[at].parent;
        const slot = try s.list.items[at].names.getOrPut(arena, d.text);
        const name = slot.value_ptr;
        if (!slot.found_existing) {
            name.* = .{ .first = d.range.start_byte, .next = index, .last = index };
            return;
        }
        name.first = @min(name.first, d.range.start_byte);
        s.definitions.items[name.last].next = index;
        name.last = index;
    }

    /// The innermost scope around `r`: the last to start by it, or one
    /// around that.
    fn innermost(s: *Scopes, r: Range) u32 {
        const items = s.list.items;
        // The whole text starts by any range, and ends after it.
        var at: u32 = @intCast(std.sort.partitionPoint(Scope, items, r.start_byte, startsBy) - 1);
        while (items[at].range.end_byte < r.end_byte) : (at = items[at].parent) s.looked += 1;
        return at;
    }

    fn startsBy(byte: u32, scope: Scope) bool {
        return scope.range.start_byte <= byte;
    }

    /// What `text` is in each scope around `r` that `r` can see, the
    /// innermost first.
    const Seen = struct {
        scopes: *Scopes,
        text: []const u8,
        at: ?u32,

        fn next(it: *Seen) ?*Name {
            while (it.at) |at| {
                it.scopes.looked += 1;
                const scope = &it.scopes.list.items[at];
                // The outermost, the whole text, inherits nothing.
                it.at = if (scope.inherits) scope.parent else null;
                if (scope.names.getPtr(it.text)) |name| return name;
            }
            return null;
        }
    };

    fn seen(s: *Scopes, input: types.Input, r: Range, buffer: *[max_name]u8) ?Seen {
        if (s.list.items.len == 0 or r.end_byte - r.start_byte > max_name) return null;
        return .{ .scopes = s, .text = input.copy(r.start(), r.end_byte, buffer), .at = s.innermost(r) };
    }

    /// `name` is defined at or before it in a scope around it that it can
    /// see. tags.rs runs locals patterns first, so a definition at the
    /// name itself counts.
    pub fn isLocal(s: *Scopes, input: types.Input, name: Range) bool {
        var buffer: [max_name]u8 = undefined;
        var it = s.seen(input, name, &buffer) orelse return false;
        while (it.next()) |found| if (found.first <= name.start_byte) return true;
        return false;
    }

    /// Whether the node at `r` is a definition, or a reference to one: the
    /// latest of its name it can see, in the innermost scope that has one.
    /// Asked in the order of the text, each `r` starting where the one before
    /// did or later.
    pub fn use(s: *Scopes, input: types.Input, r: Range) Use {
        const key: [2]u32 = .{ r.start_byte, r.end_byte };
        if (s.defined.get(key)) |index| return .{ .definition = index };
        if (!s.referenced.contains(key)) return .none;
        var buffer: [max_name]u8 = undefined;
        var it = s.seen(input, r, &buffer) orelse return .none;
        while (it.next()) |name| if (s.latest(name, r.start_byte)) |index| return .{ .reference = index };
        return .none;
    }

    /// The last definition of `name` to start of those seen from `byte`. Each
    /// is gone over once, however many times the name is looked up.
    fn latest(s: *Scopes, name: *Name, byte: u32) ?u32 {
        const items = s.definitions.items;
        while (name.next) |index| {
            if (items[index].from > byte) break;
            const later = if (name.current) |current| items[current].range.start_byte <= items[index].range.start_byte else true;
            if (later) name.current = index;
            name.next = items[index].next;
        }
        return name.current;
    }
};

/// A definition for the tests below, found after `found` scopes.
fn testDefinition(text: []const u8, start: u32, from: u32, found: u32) Scopes.Definition {
    return .{ .range = .{ .start_byte = start, .end_byte = start + @as(u32, @intCast(text.len)) }, .text = text, .found = found, .from = from };
}

/// How many scopes looking up a name in each of `n` functions goes through,
/// each with a block in it.
fn lookedOver(n: u32) !u64 {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try arena.alloc(u8, 10 * n);
    @memset(text, 'x');
    var scopes: Scopes = try .begin(arena);
    for (0..n) |k| {
        const at: u32 = @intCast(10 * k);
        try scopes.list.append(arena, .{ .range = .{ .start_byte = at, .end_byte = at + 10 }, .inherits = true, .found = @intCast(2 * k + 1) });
        try scopes.list.append(arena, .{ .range = .{ .start_byte = at + 2, .end_byte = at + 8 }, .inherits = true, .found = @intCast(2 * k + 2) });
    }
    // The last function defines the name, in itself.
    const last = 10 * (n - 1);
    try scopes.definitions.append(arena, testDefinition("x", last, last + 1, 2 * n + 1));
    try scopes.finish(arena, false);
    for (0..n) |k| {
        const at: u32 = @intCast(10 * k + 4);
        try expect.equal(k == n - 1, scopes.isLocal(.{ .slice = text }, .{ .start_byte = at, .end_byte = at + 1 }));
    }
    return scopes.looked;
}

test "looking names up goes through the scopes around them, not every scope" {
    try std.testing.expect(try lookedOver(200) < 3 * try lookedOver(100));
}

test "a name is local where a scope around it defines it before the name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const input: types.Input = .{ .slice = "a b a b a b a b a b " };
    // Found out of order, and one node a scope twice.
    var scopes: Scopes = try .begin(arena);
    for ([_]struct { u32, u32, bool }{ .{ 8, 12, false }, .{ 4, 16, true }, .{ 4, 16, true }, .{ 17, 19, true } }, 1..) |scope, found| {
        try scopes.list.append(arena, .{ .range = .{ .start_byte = scope[0], .end_byte = scope[1] }, .inherits = scope[2], .found = @intCast(found) });
    }
    // `a` in the scopes of 4 to 16, `b` in the whole text.
    try scopes.definitions.append(arena, testDefinition("a", 4, 5, 5));
    try scopes.definitions.append(arena, testDefinition("b", 2, 3, 5));
    try scopes.finish(arena, false);
    // Of the names at 0, 2, 4 and so on; the scope of 8 to 12 inherits nothing.
    const local = [_]bool{ false, true, true, true, false, false, true, true, false, true };
    for (local, 0..) |want, k| {
        const at: u32 = @intCast(2 * k);
        try expect.equal(want, scopes.isLocal(input, .{ .start_byte = at, .end_byte = at + 1 }));
    }
}

test "a reference is to the latest definition before it, past the value that definition is given" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // `x` at every even byte: defined at 0, at 4 with a value that ends at 9,
    // and at 14 in a scope of 12 to 18.
    const input: types.Input = .{ .slice = "x x x x x x x x x x " };
    var scopes: Scopes = try .begin(arena);
    try scopes.list.append(arena, .{ .range = .{ .start_byte = 12, .end_byte = 18 }, .inherits = true, .found = 1 });
    try scopes.definitions.append(arena, testDefinition("x", 14, 15, 2));
    try scopes.definitions.append(arena, testDefinition("x", 4, 9, 2));
    try scopes.definitions.append(arena, testDefinition("x", 0, 1, 2));
    for (0..10) |k| try scopes.referenced.put(arena, .{ @intCast(2 * k), @intCast(2 * k + 1) }, {});
    try scopes.finish(arena, true);
    // Where the definition each names starts; its own, at a definition.
    const starts = [_]struct { std.meta.Tag(Scopes.Use), u32 }{
        .{ .definition, 0 }, .{ .reference, 0 }, .{ .definition, 4 },  .{ .reference, 0 },  .{ .reference, 0 },
        .{ .reference, 4 },  .{ .reference, 4 }, .{ .definition, 14 }, .{ .reference, 14 }, .{ .reference, 4 },
    };
    for (starts, 0..) |want, k| {
        const at: u32 = @intCast(2 * k);
        const use = scopes.use(input, .{ .start_byte = at, .end_byte = at + 1 });
        try expect.equal(want[0], std.meta.activeTag(use));
        switch (use) {
            .none => unreachable, // unreachable: no tag above is `none`
            .definition, .reference => |index| try expect.equal(want[1], scopes.definitions.items[index].range.start_byte),
        }
    }
    // What the locals query does not capture is neither.
    try expect.equal(.none, std.meta.activeTag(scopes.use(input, .{ .start_byte = 18, .end_byte = 20 })));
}
