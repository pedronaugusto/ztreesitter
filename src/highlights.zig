//! Highlight events: where the highlights of a document's layers start and
//! end, in the order of the text.
//!
//! The names, the local scopes and the choice between the patterns of one
//! query are the `tree-sitter-highlight` crate's (`crates/highlight` in the
//! tree-sitter repository); injections are `Layers`'. docs/design.md says
//! where the two differ.
//!
//! Each layer has a run: a cursor over its highlights query, which gives the
//! highlights that start at one place at a time. A heap has the runs by where
//! that place is. The highlights open at a place are one stack, and what is at
//! the places ahead decides where the next event is.

const std = @import("std");
const expect = @import("shakedown").expect;
const types = @import("types.zig");
const regex = @import("regex.zig");
const language_mod = @import("language.zig");
const query_mod = @import("query.zig");
const locals_mod = @import("locals.zig");
const layers_mod = @import("layers.zig");

const Grammar = language_mod.Grammar;
const Layer = layers_mod.Layer;
const Locals = locals_mod.Locals;
const Query = query_mod.Query;
const Range = types.Range;

/// What a `Highlights` reads beside the highlights query.
pub const InitOptions = struct {
    /// The grammar's locals query: a reference is highlighted as the
    /// definition it is to, and `(#is-not? local)` drops local names.
    locals: ?language_mod.QueryText = null,
    /// What `match?` patterns know beyond ASCII: `ts.unicode`, or ASCII alone.
    unicode: ?*const regex.Unicode = null,
};

/// What a pattern of a highlights query asks beside its captures.
pub const Pattern = struct {
    /// `(#set! priority N)`, in Neovim's dialect.
    priority: ?i32 = null,
    /// `(#set! @capture priority N)`, for a capture or more of its.
    by_capture: bool = false,
    /// `(#is-not? local)`.
    non_local: bool = false,
};

/// The priority of a highlight whose pattern sets none, as Neovim's
/// highlighter has it.
pub const default_priority = 100;

/// A compiled highlights query, the locals query beside it, and which of the
/// caller's names each capture is highlighted as. Immutable once shared: one
/// serves any number of threads, each with its own `HighlightCursor`.
pub const Highlights = struct {
    query: Query,
    locals: ?Locals,
    /// By capture index: the place of its name in the caller's list, or null
    /// for a capture that highlights nothing.
    names: []?u32,
    patterns: []Pattern,

    /// Compile a grammar's highlights query. `names` are the highlights the
    /// caller knows (`keyword`, `function.builtin`): see `setNames`.
    pub fn init(gpa: std.mem.Allocator, lang: language_mod.Language, text: language_mod.QueryText, names: []const []const u8, options: InitOptions) Query.Error!Highlights {
        var query = try Query.init(gpa, lang, text.text, .{ .dialect = text.dialect, .unicode = options.unicode });
        errdefer query.deinit();
        const chosen = try gpa.alloc(?u32, query.captureCount());
        errdefer gpa.free(chosen);
        const patterns = try gpa.alloc(Pattern, query.patternCount());
        errdefer gpa.free(patterns);
        for (patterns, 0..) |*p, i| p.* = patternOf(&query, @intCast(i));
        const locals: ?Locals = if (options.locals) |l| try Locals.init(gpa, lang, l, options.unicode) else null;
        var h: Highlights = .{ .query = query, .locals = locals, .names = chosen, .patterns = patterns };
        h.setNames(names);
        return h;
    }

    pub fn deinit(h: *Highlights) void {
        const gpa = h.query.gpa;
        if (h.locals) |*l| l.deinit();
        gpa.free(h.names);
        gpa.free(h.patterns);
        h.query.deinit();
        h.* = undefined;
    }

    /// Choose anew which of `names` each capture is highlighted as, for
    /// another theme. A name is a capture's when the capture's has every one of
    /// its dotted parts: `function` and `function.builtin` are both
    /// `function.method.builtin`'s, and the one of most parts is taken, the
    /// first of those that tie. An event has the name's place in `names`, which
    /// is not kept. Changes the highlights: do it before sharing them.
    pub fn setNames(h: *Highlights, names: []const []const u8) void {
        for (h.names, 0..) |*chosen, i| chosen.* = nameOf(h.query.captureName(@intCast(i)), names);
    }

    /// The pattern's priority, or without one its capture's, as Neovim's
    /// highlighter has them: of several, the last that is set.
    fn priorityOf(h: *const Highlights, pattern: u16, capture: u32) i32 {
        const p = h.patterns[pattern];
        if (p.priority) |whole| return whole;
        var own: i32 = default_priority;
        if (p.by_capture) for (h.query.properties(pattern)) |set| {
            if (set.capture == capture and std.mem.eql(u8, set.key, "priority")) own = priorityIn(set);
        };
        return own;
    }
};

fn patternOf(query: *const Query, index: u32) Pattern {
    var p: Pattern = .{};
    for (query.assertions(index, false)) |a| {
        if (std.mem.eql(u8, a.key, "local")) p.non_local = true;
    }
    if (query.dialect == .neovim) for (query.properties(index)) |set| {
        if (!std.mem.eql(u8, set.key, "priority")) continue;
        if (set.capture == null) p.priority = priorityIn(set) else p.by_capture = true;
    };
    return p;
}

/// A `priority`'s number; one that is none sets nothing, as in Neovim.
fn priorityIn(set: query_mod.Property) i32 {
    return std.fmt.parseInt(i32, set.value orelse return default_priority, 10) catch |err| switch (err) {
        error.Overflow, error.InvalidCharacter => default_priority,
    };
}

/// The place in `names` of the one that fits `capture` best.
fn nameOf(capture: []const u8, names: []const []const u8) ?u32 {
    var best: ?u32 = null;
    var most: usize = 0;
    for (names, 0..) |name, i| {
        const parts = partsIn(name, capture);
        if (parts > most) {
            best = @as(u32, @intCast(i));
            most = parts;
        }
    }
    return best;
}

/// How many dotted parts `name` has, or 0 when `capture` lacks one of them.
fn partsIn(name: []const u8, capture: []const u8) usize {
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, name, '.');
    while (parts.next()) |part| : (count += 1) {
        var held = std.mem.splitScalar(u8, capture, '.');
        const found = while (held.next()) |h| {
            if (std.mem.eql(u8, h, part)) break true;
        } else false;
        if (!found) return 0;
    }
    return count;
}

/// Finds a layer's highlights by its grammar. Embedded in the caller's state,
/// which `highlights` finds from the pointer it is given with
/// `@fieldParentPtr`.
pub const Resolver = struct {
    /// The highlights of `grammar`, or null to leave its layers without any.
    /// They must last as long as the iteration.
    highlights: *const fn (resolver: *const Resolver, grammar: *const Grammar) ?*const Highlights,
};

/// What happens next in the text. The `source` events cover it once, in order,
/// and a highlight holds whatever comes between its `start` and its `end`.
pub const Event = union(enum) {
    /// The bytes from `start` to `end`, highlighted by all that is open.
    source: Source,
    /// A highlight opens: its place in the names given to its `Highlights`.
    start: u32,
    /// The highlight opened last closes.
    end,

    pub const Source = struct { start: u32, end: u32 };
};

/// Which part of the text to give events for, and how long that may take.
pub const Options = struct {
    /// Give the events of the bytes from here to `end`: the highlights open at
    /// `start` begin there, and those open at `end` end there. The text's end,
    /// where that comes first: a reader's is where the first layer's tree ends.
    /// A match is found when its pattern's one root meets the bytes; one of a
    /// pattern of siblings, when its first does.
    start: u32 = 0,
    end: u32 = std.math.maxInt(u32),
    /// Stop with `error.Paused` once this time has passed. Calling `next`
    /// again goes on from there, and stops again a bounded amount of work later
    /// unless `HighlightCursor.setDeadline` moves the deadline.
    deadline: ?std.Io.Clock.Timestamp = null,
    /// `QueryCursor.setMatchLimit` for every layer's cursor; null for none.
    match_limit: ?u32 = null,
};

/// `Canceled` and `Paused` stop where the events are, and a later call goes on
/// from there. After `OutOfMemory` the iteration gives nothing more but that.
pub const NextError = error{ Canceled, Paused, OutOfMemory };

/// The working memory of highlighting: a cursor for each layer under way, kept
/// for the next. One thread at a time; reuse it for any number of texts.
pub const Cursor = struct {
    gpa: std.mem.Allocator,
    /// The memory predicates are evaluated in, which the runs' cursors share.
    first: query_mod.Cursor,
    /// Every run made, and those no layer has.
    runs: std.ArrayList(*Run) = .empty,
    idle: std.ArrayList(*Run) = .empty,

    // One iteration's own.

    /// Layers not begun, by where they start, the first of them last.
    waiting: std.ArrayList(Waiting) = .empty,
    /// Runs whose next highlights are to be looked up.
    unready: std.ArrayList(*Run) = .empty,
    /// Runs whose next highlights are known, by where they start.
    ready: std.PriorityQueue(Ready, void, Ready.order) = .empty,
    /// The open highlights, the outermost first.
    open: std.ArrayList(Span) = .empty,
    /// How many of `open` the caller has been told of, and how many `end`s to
    /// tell it first.
    told: usize = 0,
    closing: usize = 0,
    /// The source given so far ends here.
    position: u32 = 0,
    start: u32 = 0,
    end: u32 = 0,
    /// How many highlights were found: each one's place among them.
    found: u64 = 0,
    ticks: u32 = 0,
    deadline: ?std.Io.Clock.Timestamp = null,
    match_limit: u32 = std.math.maxInt(u32),
    state: enum { going, over, failed } = .over,

    const Waiting = struct { start: u32, layer: u32 };

    const Ready = struct {
        at: u32,
        run: *Run,

        fn order(_: void, a: Ready, b: Ready) std.math.Order {
            return std.math.order(a.at, b.at);
        }
    };

    /// An open highlight.
    const Span = struct {
        end: u32,
        /// The least `end` of those up to this one in `open`: the last one's is
        /// where the next of them ends.
        reach: u32 = 0,
        highlight: u32,
        priority: i32,
        /// The layer's place among the layers: a parent's is before its
        /// children's.
        rank: u32,
        found: u64,

        /// `a` is outside `b`.
        fn outside(_: void, a: Span, b: Span) bool {
            if (a.priority != b.priority) return a.priority < b.priority;
            if (a.rank != b.rank) return a.rank < b.rank;
            return a.found < b.found;
        }

        fn below(b: Span, a: Span) bool {
            return outside({}, a, b);
        }

        fn lasts(at: u32, s: Span) bool {
            return s.reach > at;
        }
    };

    pub fn init(gpa: std.mem.Allocator) error{OutOfMemory}!Cursor {
        return .{ .gpa = gpa, .first = try .init(gpa) };
    }

    pub fn deinit(cur: *Cursor) void {
        for (cur.runs.items) |run| {
            run.deinit(cur.gpa);
            cur.gpa.destroy(run);
        }
        cur.runs.deinit(cur.gpa);
        cur.idle.deinit(cur.gpa);
        cur.waiting.deinit(cur.gpa);
        cur.unready.deinit(cur.gpa);
        cur.ready.deinit(cur.gpa);
        cur.open.deinit(cur.gpa);
        cur.first.deinit();
        cur.* = undefined;
    }

    /// The highlight events of a document: `Layers.all`, a snapshot's `layers`,
    /// or one tree as a layer of its own. `input` is the text the trees were
    /// parsed from. The layers, the text and the resolver must stay as they
    /// are until the iteration is done with. A second call ends the first's.
    pub fn events(cur: *Cursor, io: std.Io, layers: []const Layer, input: types.Input, resolver: *const Resolver, options: Options) error{OutOfMemory}!Events {
        cur.idle.clearRetainingCapacity();
        cur.idle.appendSliceAssumeCapacity(cur.runs.items);
        cur.unready.clearRetainingCapacity();
        cur.ready.clearRetainingCapacity();
        cur.open.clearRetainingCapacity();
        cur.waiting.clearRetainingCapacity();
        cur.told = 0;
        cur.closing = 0;
        cur.found = 0;
        cur.ticks = 0;
        cur.deadline = options.deadline;
        cur.match_limit = options.match_limit orelse std.math.maxInt(u32);
        const text_end: u32 = switch (input) {
            .slice => |s| @intCast(@min(s.len, std.math.maxInt(u32))),
            .reader => if (layers.len == 0) 0 else layers[0].tree.rootNode().endByte(),
        };
        cur.end = @min(options.end, text_end);
        cur.start = @min(options.start, cur.end);
        cur.position = cur.start;
        cur.state = .failed; // until every layer waits
        try cur.waiting.ensureTotalCapacity(cur.gpa, layers.len);
        for (layers, 0..) |*layer, i| {
            const from = firstPast(layer.ranges, cur.start);
            if (layer.ranges.len != 0 and from == layer.ranges.len) continue;
            const start = if (layer.ranges.len == 0) 0 else layer.ranges[from].start_byte;
            if (start >= cur.end) continue;
            cur.waiting.appendAssumeCapacity(.{ .start = @max(start, cur.start), .layer = @intCast(i) });
        }
        std.mem.sort(Waiting, cur.waiting.items, {}, struct {
            fn later(_: void, a: Waiting, b: Waiting) bool {
                return a.start > b.start;
            }
        }.later);
        cur.state = .going;
        return .{ .cursor = cur, .io = io, .layers = layers, .input = input, .resolver = resolver };
    }

    /// The deadline of the iteration under way, from its next call: how a
    /// paused one is given its next time slice, or with null all the time it
    /// needs. A new iteration takes its own from its options.
    pub fn setDeadline(cur: *Cursor, deadline: ?std.Io.Clock.Timestamp) void {
        cur.deadline = deadline;
    }

    /// A run no layer has.
    fn takeRun(cur: *Cursor) error{OutOfMemory}!*Run {
        if (cur.idle.pop()) |run| return run;
        const count = cur.runs.items.len + 1;
        try cur.runs.ensureTotalCapacity(cur.gpa, count);
        try cur.idle.ensureTotalCapacity(cur.gpa, count);
        try cur.unready.ensureTotalCapacity(cur.gpa, count);
        const run = try cur.gpa.create(Run);
        run.* = .{ .cursor = .initBeside(&cur.first), .arena = .init(cur.gpa) };
        cur.runs.appendAssumeCapacity(run);
        return run;
    }
};

/// The first of `ranges`, ascending, that ends past `byte`.
fn firstPast(ranges: []const Range, byte: u32) usize {
    return std.sort.partitionPoint(Range, ranges, byte, struct {
        fn endsBy(at: u32, r: Range) bool {
            return r.end_byte <= at;
        }
    }.endsBy);
}

/// An iteration over highlight events, from `HighlightCursor.events`.
pub const Events = struct {
    cursor: *Cursor,
    io: std.Io,
    layers: []const Layer,
    input: types.Input,
    resolver: *const Resolver,

    /// The next event, or null past the last. A cancellation point.
    pub fn next(it: *Events) NextError!?Event {
        const cur = it.cursor;
        while (true) {
            switch (cur.state) {
                .failed => return error.OutOfMemory,
                .going, .over => {},
            }
            if (cur.closing != 0) {
                cur.closing -= 1;
                return .end;
            }
            if (cur.told < cur.open.items.len) {
                defer cur.told += 1;
                return .{ .start = cur.open.items[cur.told].highlight };
            }
            if (cur.state == .over) return null;
            try it.poll();
            const at = it.lookAhead() catch |err| {
                if (err == error.OutOfMemory) cur.state = .failed;
                return err;
            };
            if (at > cur.position) {
                defer cur.position = at;
                return .{ .source = .{ .start = cur.position, .end = at } };
            }
            if (at == cur.end) {
                cur.closing = cur.told;
                cur.told = 0;
                cur.open.clearRetainingCapacity();
                cur.state = .over;
                continue;
            }
            it.pass(at) catch |err| {
                cur.state = .failed;
                return err;
            };
        }
    }

    /// Between the queries' own looks at the clock, which come only with work
    /// of theirs.
    fn poll(it: *Events) error{ Canceled, Paused }!void {
        const cur = it.cursor;
        cur.ticks +%= 1;
        if (cur.ticks % 64 != 0) return;
        try it.io.checkCancel();
        const d = cur.deadline orelse return;
        if (std.Io.Clock.Timestamp.now(it.io, d.clock).compare(.gte, d)) return error.Paused;
    }

    /// Where the next highlight starts or ends, or the end of the events. Every
    /// layer that has started by then is under way, and what starts there is
    /// known. All that can stop is here, and stopped, it goes on.
    fn lookAhead(it: *Events) NextError!u32 {
        const cur = it.cursor;
        while (true) {
            while (cur.unready.items.len != 0) {
                const run = cur.unready.getLast();
                try run.fill(it);
                if (run.next()) |at| {
                    try cur.ready.push(cur.gpa, .{ .at = at, .run = run });
                } else {
                    cur.idle.appendAssumeCapacity(run);
                }
                _ = cur.unready.pop();
            }
            var at = cur.end;
            if (cur.ready.peek()) |first| at = @min(at, first.at);
            if (cur.open.items.len != 0) at = @min(at, cur.open.getLast().reach);
            if (cur.waiting.items.len == 0 or cur.waiting.getLast().start > at) return @max(at, cur.position);
            const layer = cur.waiting.getLast().layer;
            _ = cur.waiting.pop();
            try it.begin(layer);
        }
    }

    /// Where a highlight over `range` starts, for the events still to come.
    fn shownFrom(it: *const Events, range: Range) u32 {
        return @max(range.start_byte, it.cursor.start, it.cursor.position);
    }

    /// Put a layer under way, if it has highlights.
    fn begin(it: *Events, index: u32) error{OutOfMemory}!void {
        const cur = it.cursor;
        const layer = &it.layers[index];
        const h = it.resolver.highlights(it.resolver, layer.grammar) orelse return;
        const run = try cur.takeRun();
        try run.start(it, h, layer, index);
        cur.unready.appendAssumeCapacity(run);
    }

    /// Go past `at`: close what ends there and open what starts there. What is
    /// above the lowest of either closes and opens again.
    fn pass(it: *Events, at: u32) error{OutOfMemory}!void {
        const cur = it.cursor;
        const open = &cur.open;
        var low = std.sort.partitionPoint(Cursor.Span, open.items, at, Cursor.Span.lasts);
        var left = low;
        for (open.items[low..]) |s| if (s.end > at) {
            open.items[left] = s;
            left += 1;
        };
        open.shrinkRetainingCapacity(left);
        while (cur.ready.peek()) |first| {
            if (first.at > at) break;
            _ = cur.ready.pop();
            cur.unready.appendAssumeCapacity(first.run);
            try first.run.show(cur, at);
        }
        if (open.items.len > left) {
            var lowest = open.items[left];
            for (open.items[left..]) |s| {
                if (Cursor.Span.outside({}, s, lowest)) lowest = s;
            }
            low = @min(low, std.sort.partitionPoint(Cursor.Span, open.items[0..left], lowest, Cursor.Span.below));
            std.mem.sort(Cursor.Span, open.items[low..], {}, Cursor.Span.outside);
        }
        var reach: u32 = if (low == 0) std.math.maxInt(u32) else open.items[low - 1].reach;
        for (open.items[low..]) |*s| {
            reach = @min(reach, s.end);
            s.reach = reach;
        }
        cur.closing = cur.told - low;
        cur.told = low;
    }
};

/// One layer under way.
const Run = struct {
    cursor: query_mod.Cursor,
    /// `scopes`' memory.
    arena: std.heap.ArenaAllocator,
    scopes: locals_mod.Scopes = .{},
    source: Source = .done,
    rank: u32 = 0,
    ranges: []const Range = &.{},
    /// The stretch of the layer's ranges it is in, or comes to next, and the
    /// range after it.
    stretch: Stretch = .{ .start = 0, .end = 0 },
    following: usize = 0,
    /// The capture after `group`.
    peeked: ?Found = null,
    /// Captures that start together.
    group: std.ArrayList(Found) = .empty,
    /// The highlights that start next, at `starts`.
    spans: std.ArrayList(Held) = .empty,
    starts: u32 = 0,
    /// Highlights that go on past the stretch, open again at `resumes`.
    held: std.ArrayList(Held) = .empty,
    resumes: u32 = 0,

    const Source = union(enum) {
        locals: struct { highlights: *const Highlights, layer: *const Layer, matches: query_mod.Matches },
        highlights: struct { highlights: *const Highlights, captures: query_mod.Captures },
        done,
    };

    const Stretch = struct { start: u32, end: u32 };

    const Found = struct {
        node: usize,
        range: Range,
        capture: u32,
        pattern: u16,
        /// Where its node was first captured, among those of a group.
        place: u32 = 0,

        fn byNode(_: void, a: Found, b: Found) bool {
            if (a.range.end_byte != b.range.end_byte) return a.range.end_byte > b.range.end_byte;
            return a.node < b.node;
        }

        fn byPlace(_: void, a: Found, b: Found) bool {
            if (a.range.end_byte != b.range.end_byte) return a.range.end_byte > b.range.end_byte;
            return a.place < b.place;
        }

        /// Order captures that start together: the longest node's first, those
        /// of one length by their first captures, and a node's together, as
        /// they were.
        fn order(group: []Found) void {
            for (group, 0..) |*f, i| f.place = @intCast(i);
            std.mem.sort(Found, group, {}, byNode);
            var first: usize = 0;
            for (group, 0..) |*f, i| {
                if (f.node != group[first].node) first = i;
                f.place = group[first].place;
            }
            std.mem.sort(Found, group, {}, byPlace);
        }
    };

    /// A node's highlight, to its end.
    const Held = struct { end: u32, highlight: u32, priority: i32, found: u64 };

    /// What an arena keeps between two layers.
    const arena_kept = 64 * 1024;

    fn deinit(run: *Run, gpa: std.mem.Allocator) void {
        run.cursor.deinit();
        run.arena.deinit();
        run.group.deinit(gpa);
        run.spans.deinit(gpa);
        run.held.deinit(gpa);
    }

    fn start(run: *Run, it: *Events, h: *const Highlights, layer: *const Layer, rank: u32) error{OutOfMemory}!void {
        const cur = it.cursor;
        run.scopes = .{};
        _ = run.arena.reset(.{ .retain_with_limit = arena_kept });
        run.group.clearRetainingCapacity();
        run.spans.clearRetainingCapacity();
        run.held.clearRetainingCapacity();
        run.peeked = null;
        run.rank = rank;
        run.ranges = layer.ranges;
        if (layer.ranges.len == 0) {
            run.stretch = .{ .start = 0, .end = std.math.maxInt(u32) };
            run.following = 0;
        } else {
            run.enter(firstPast(layer.ranges, cur.start));
        }
        run.cursor.setMatchLimit(cur.match_limit);
        const locals = if (h.locals) |*l| l else return run.search(it, h, layer);
        run.scopes = try .begin(run.arena.allocator());
        // What is defined past the end is seen from nowhere before it.
        run.cursor.setByteRange(0, cur.end);
        const matches = run.cursor.matches(it.io, &locals.query, layer.tree.rootNode(), it.input, .{ .deadline = cur.deadline });
        run.source = .{ .locals = .{ .highlights = h, .layer = layer, .matches = matches } };
    }

    /// Start on the highlights query, the locals known.
    fn search(run: *Run, it: *Events, h: *const Highlights, layer: *const Layer) void {
        const cur = it.cursor;
        // A definition before the events' start may colour what is after it.
        run.cursor.setByteRange(if (h.locals == null) cur.start else 0, cur.end);
        const captures = run.cursor.captures(it.io, &h.query, layer.tree.rootNode(), it.input, .{ .deadline = cur.deadline });
        run.source = .{ .highlights = .{ .highlights = h, .captures = captures } };
    }

    /// Go to range `index` and those that touch it.
    fn enter(run: *Run, index: usize) void {
        var last = index;
        while (last + 1 < run.ranges.len and run.ranges[last + 1].start_byte <= run.ranges[last].end_byte) last += 1;
        run.stretch = .{ .start = run.ranges[index].start_byte, .end = run.ranges[last].end_byte };
        run.following = last + 1;
    }

    /// Where the stretch after this one starts.
    fn later(run: *const Run) ?u32 {
        return if (run.following < run.ranges.len) run.ranges[run.following].start_byte else null;
    }

    /// Where its next highlights open, or null when it has no more.
    fn next(run: *const Run) ?u32 {
        const starts: ?u32 = if (run.spans.items.len != 0) run.starts else null;
        const resumes: ?u32 = if (run.held.items.len != 0) run.resumes else null;
        return @min(starts orelse return resumes, resumes orelse return starts);
    }

    /// Look up the highlights that start next, all of them, unless they are
    /// known. Where it stops, it goes on when called again.
    fn fill(run: *Run, it: *Events) NextError!void {
        run.cursor.setDeadline(it.cursor.deadline);
        while (true) switch (run.source) {
            .locals => |*from| {
                const found = from.matches.next() catch |err| switch (err) {
                    // That match's predicate ran past its step budget: left out.
                    error.TooManySteps => continue,
                    error.Canceled, error.Paused => |e| return e,
                };
                const arena = run.arena.allocator();
                if (found) |m| {
                    try run.scopes.add(arena, &from.highlights.locals.?, m, it.input, it.cursor.start);
                    continue;
                }
                try run.scopes.finish(arena, true);
                const h = from.highlights;
                const layer = from.layer;
                run.search(it, h, layer);
            },
            .highlights => |*from| {
                const found = try run.peek(&from.captures);
                if (run.group.items.len != 0) {
                    if (found) |f| if (f.range.start_byte == run.group.items[0].range.start_byte) {
                        try run.group.append(it.cursor.gpa, f);
                        run.peeked = null;
                        continue;
                    };
                    try run.settle(it, from.highlights);
                    continue;
                }
                const f = found orelse {
                    run.source = .done;
                    return;
                };
                if (run.spans.items.len != 0 and it.shownFrom(f.range) > run.starts) return;
                try run.group.append(it.cursor.gpa, f);
                run.peeked = null;
            },
            .done => return,
        };
    }

    /// The query's next capture, left to be taken.
    fn peek(run: *Run, captures: *query_mod.Captures) error{ Canceled, Paused }!?Found {
        while (run.peeked == null) {
            const found = captures.next() catch |err| switch (err) {
                error.TooManySteps => continue,
                error.Canceled, error.Paused => |e| return e,
            };
            const event = found orelse return null;
            const node = event.node();
            run.peeked = .{ .node = node.id(), .range = node.range(), .capture = event.capture().index, .pattern = event.match.pattern };
        }
        return run.peeked;
    }

    /// Turn `group` into highlights, the longest node's first.
    fn settle(run: *Run, it: *Events, h: *const Highlights) error{OutOfMemory}!void {
        const group = run.group.items;
        Found.order(group);
        var i: usize = 0;
        while (i < group.len) {
            var n = i + 1;
            while (n < group.len and group[n].range.end_byte == group[i].range.end_byte) n += 1;
            try run.choose(it, h, group[i..n]);
            i = n;
        }
        run.group.clearRetainingCapacity();
    }

    /// The highlight of each node of `group`, whose nodes all have one range,
    /// in the order of their first patterns.
    fn choose(run: *Run, it: *Events, h: *const Highlights, group: []const Found) error{OutOfMemory}!void {
        const cur = it.cursor;
        const range = group[0].range;
        const use: locals_mod.Scopes.Use = if (h.locals != null) run.scopes.use(it.input, range) else .none;
        var i: usize = 0;
        while (i < group.len) {
            const node = group[i].node;
            var best: ?Held = null;
            while (i < group.len and group[i].node == node) : (i += 1) {
                const f = group[i];
                if (use != .none and h.patterns[f.pattern].non_local) continue;
                const highlight = h.names[f.capture] orelse continue;
                const priority = h.priorityOf(f.pattern, f.capture);
                if (best) |b| if (b.priority > priority) continue;
                best = .{ .end = range.end_byte, .highlight = highlight, .priority = priority, .found = 0 };
            }
            switch (use) {
                .none => {},
                .definition => |index| if (best) |b| {
                    run.scopes.definitions.items[index].highlight = b.highlight;
                },
                .reference => |index| if (run.scopes.definitions.items[index].highlight) |highlight| {
                    const priority = if (best) |b| b.priority else default_priority;
                    best = .{ .end = range.end_byte, .highlight = highlight, .priority = priority, .found = 0 };
                },
            }
            var chosen = best orelse continue;
            const from = it.shownFrom(range);
            if (range.end_byte <= from) continue;
            chosen.found = cur.found;
            cur.found += 1;
            run.starts = from;
            try run.spans.append(cur.gpa, chosen);
        }
    }

    /// Open what starts at `at`, or opens again there.
    fn show(run: *Run, cur: *Cursor, at: u32) error{OutOfMemory}!void {
        while (run.stretch.end <= at and run.following < run.ranges.len) run.enter(run.following);
        if (run.held.items.len != 0 and run.resumes <= at) {
            var left: usize = 0;
            for (run.held.items) |s| if (try run.open(cur, s, at)) {
                run.held.items[left] = s;
                left += 1;
            };
            run.held.shrinkRetainingCapacity(left);
        }
        if (run.spans.items.len != 0 and run.starts <= at) {
            for (run.spans.items) |s| if (try run.open(cur, s, at)) try run.held.append(cur.gpa, s);
            run.spans.clearRetainingCapacity();
        }
        if (run.held.items.len == 0) return;
        run.resumes = if (at < run.stretch.start) run.stretch.start else run.later() orelse cur.end;
    }

    /// Open `s` as far as the stretch goes. True when it goes on past it, in
    /// the next.
    fn open(run: *const Run, cur: *Cursor, s: Held, at: u32) error{OutOfMemory}!bool {
        if (at < run.stretch.start) return s.end > run.stretch.start;
        const end = @min(s.end, run.stretch.end, cur.end);
        if (end > at) try cur.open.append(cur.gpa, .{
            .end = end,
            .highlight = s.highlight,
            .priority = s.priority,
            .rank = run.rank,
            .found = s.found,
        });
        return s.end > (run.later() orelse return false);
    }
};

test "a capture is highlighted as the name with most of its parts, the first of those that tie" {
    const names = [_][]const u8{ "function", "function.builtin", "builtin.function", "variable", "function.builtin.static", "" };
    try expect.equal(@as(?u32, 0), nameOf("function", &names));
    try expect.equal(@as(?u32, 0), nameOf("function.method", &names));
    try expect.equal(@as(?u32, 1), nameOf("function.builtin", &names));
    try expect.equal(@as(?u32, 1), nameOf("function.method.builtin", &names));
    try expect.equal(@as(?u32, null), nameOf("functions", &names));
    try expect.equal(@as(?u32, null), nameOf("comment", &names));
    try expect.equal(@as(?u32, null), nameOf("comment", &.{}));
}

test "captures that start together are ordered by length, then by their nodes' firsts, a node's together" {
    const Found = Run.Found;
    // Its node, where that ends, and its pattern: the captures' own order.
    const given = [_][3]u16{ .{ 7, 4, 0 }, .{ 9, 8, 1 }, .{ 3, 8, 2 }, .{ 9, 8, 3 }, .{ 7, 4, 4 }, .{ 3, 8, 5 }, .{ 9, 8, 6 }, .{ 5, 9, 7 } };
    var group: [given.len]Found = undefined;
    for (&group, given) |*f, g| f.* = .{ .node = g[0], .range = .{ .end_byte = g[1] }, .capture = 0, .pattern = g[2] };
    Found.order(&group);
    for (group, [_]u16{ 7, 1, 3, 6, 2, 5, 0, 4 }) |f, pattern| try expect.equal(pattern, f.pattern);
}

test "a priority that is no number sets none" {
    try expect.equal(110, priorityIn(.{ .key = "priority", .value = "110" }));
    try expect.equal(-1, priorityIn(.{ .key = "priority", .value = "-1" }));
    try expect.equal(default_priority, priorityIn(.{ .key = "priority", .value = "high" }));
    try expect.equal(default_priority, priorityIn(.{ .key = "priority", .value = "99999999999" }));
    try expect.equal(default_priority, priorityIn(.{ .key = "priority" }));
}
