//! Regular expressions for query predicates, in two dialects.
//!
//! - `.vim`: what Neovim's `match?` sees. Neovim prepends `\v` to every
//!   pattern that does not choose a mode itself, so this is Vim's very-magic
//!   syntax: `=` is `?`, `<` and `>` are word boundaries, `%(` opens a group,
//!   `\c` makes the whole pattern ignore case. The text is one line to it,
//!   as a string is to Vim (`:help string-match`): `^` and `$` hold at its
//!   ends alone, and `.` takes a newline.
//! - `.rust`: what tree-sitter's own binding and Helix use, the `regex`
//!   crate's syntax: `(?i)`, `(?:`, `\A`, `\z`, `\b`.
//!
//! Both parse into one program for a Pike VM. Matching is a search (the
//! pattern may match anywhere), runs in time linear in the text, never
//! backtracks, reads the text in chunks of any size, and allocates nothing:
//! a `Matcher`'s thread lists are fixed arrays sized by `max_instructions`.
//!
//! What is not supported fails to compile with `error.InvalidPattern`:
//! lookaround (Vim's `@=`, `@!`), back-references, Vim's `\%`, `\_` and
//! file-name (`\f`) atoms and `~`, and classes nested or combined
//! (`[a&&b]`).
//!
//! Beyond ASCII a pattern knows what its caller's `Unicode` tells it. With
//! one, `\w`, `\d`, `\s` and word boundaries are the `regex` crate's,
//! `\p{...}` names a property, and ignoring case takes any letter for its
//! other cases. In Vim's syntax `\w`, `\d` and `\s` stay ASCII, as Vim has
//! them, and its `\s` is a space or a tab alone; `<` and `>` hold where a word
//! of any letters starts and ends, without the edge Vim also has where a word
//! goes from one script to another. Without one all of these are ASCII and
//! `\p{...}` is refused.
//!
//! Classes are settled when a pattern is compiled, folded and negated, so
//! matching a character is one bit or one binary search.

const std = @import("std");
const expect = @import("shakedown").expect;

pub const Dialect = enum { vim, rust };

pub const max_instructions = 4096;
/// How deep groups and repetitions nest, as the `regex` crate bounds them.
pub const max_nesting = 250;
/// How many ranges beyond ASCII a pattern's classes have together: 1 MB of
/// them. `\w` has about 800.
pub const max_class_ranges = 1 << 17;

/// What a pattern knows of characters beyond ASCII. `ts.unicode` is one, of the
/// whole Unicode Character Database. Ranges are inclusive, in any order, and
/// live as long as the program.
pub const Unicode = struct {
    /// `\w`, and what a word boundary is between.
    word: []const [2]u21,
    /// `\d`.
    digit: []const [2]u21,
    /// `\s`.
    space: []const [2]u21,
    /// What `\p{name}` or `\p{name=value}` stands for, or null for a property
    /// it does not know, which is refused.
    property: *const fn (name: []const u8, value: ?[]const u8) ?Property,
    /// Every character that is `cp` in another case, `cp` among them, or none.
    orbit: *const fn (cp: u21) []const u21,
    /// The first character from `cp` on that has another case.
    nextFolding: *const fn (cp: u21) ?u21,

    /// Some ranges, or with `complement` every character outside them.
    pub const Property = struct {
        ranges: []const [2]u21,
        complement: bool = false,
    };
};

pub const Error = error{ InvalidPattern, OutOfMemory };

const Assertion = enum {
    text_start,
    text_end,
    word_boundary,
    not_word_boundary,
    word_start,
    word_end,
};

const Inst = union(enum) {
    char: u21,
    any: void, // any code point
    any_but_newline: void,
    class: u16, // index into `classes`
    split: [2]u16,
    jump: u16,
    assert: Assertion,
    match: void,
};

/// The characters of a class, folded and negated already.
const Class = struct {
    /// A bit for each ASCII character.
    ascii: u128,
    /// Inclusive ranges above ASCII, ascending and apart.
    ranges: []const [2]u21,

    fn has(cls: *const Class, cp: u21) bool {
        if (cp < 128) return (cls.ascii >> @intCast(cp)) & 1 != 0;
        const i = std.sort.partitionPoint([2]u21, cls.ranges, cp, endsBefore);
        return i < cls.ranges.len and cls.ranges[i][0] <= cp;
    }

    fn endsBefore(cp: u21, r: [2]u21) bool {
        return r[1] < cp;
    }
};

pub const Program = struct {
    insts: []const Inst,
    classes: []const Class,
    /// The class of a word's characters, where it is not ASCII's.
    word: ?u16,

    pub fn deinit(p: *Program, gpa: std.mem.Allocator) void {
        for (p.classes) |cls| gpa.free(cls.ranges);
        gpa.free(p.classes);
        gpa.free(p.insts);
        p.* = undefined;
    }

    pub fn isMatch(p: *const Program, text: []const u8) bool {
        var m: Matcher = undefined;
        m.start(p);
        m.feed(text);
        return m.finish();
    }
};

// ---------------------------------------------------------------------------
// Parsing into a tree
// ---------------------------------------------------------------------------

const Node = union(enum) {
    empty,
    char: u21,
    any,
    any_but_newline,
    /// Index into the parser's `classes`.
    class: u32,
    assert: Assertion,
    concat: []const u32,
    alt: []const u32,
    repeat: struct { node: u32, min: u32, max: ?u32 },
};

/// A class as it is written.
const Members = struct {
    negated: bool = false,
    ranges: std.ArrayList([2]u21) = .empty,
    /// Named classes, each once.
    named: std.ArrayList(Named) = .empty,

    fn add(m: *Members, arena: std.mem.Allocator, named: Named) Error!void {
        for (m.named.items) |have| {
            if (have.ranges.ptr == named.ranges.ptr and have.complement == named.complement) return;
        }
        try m.named.append(arena, named);
    }
};

/// A class that has a name: `\w`, `[:alpha:]`, `\p{Greek}`.
const Named = struct {
    ranges: []const [2]u21,
    complement: bool = false,
    /// It has ASCII characters whether the case is ignored or not.
    ascii: bool = false,
};

const Parser = struct {
    arena: std.mem.Allocator,
    unicode: ?*const Unicode,
    src: []const u8,
    pos: usize = 0,
    dialect: Dialect,
    nodes: std.ArrayList(Node) = .empty,
    /// How many nodes deep each of `nodes` is, itself included: what the
    /// compiler's recursion goes down.
    heights: std.ArrayList(u16) = .empty,
    classes: std.ArrayList(Members) = .empty,
    ignore_case: bool = false,
    /// The groups open at `pos`.
    open: u16 = 0,

    fn add(p: *Parser, n: Node) Error!u32 {
        var below: u16 = 0;
        switch (n) {
            .repeat => |r| below = p.heights.items[r.node],
            .concat, .alt => |items| for (items) |i| {
                below = @max(below, p.heights.items[i]);
            },
            else => {},
        }
        if (below == max_nesting) return error.InvalidPattern;
        try p.nodes.append(p.arena, n);
        try p.heights.append(p.arena, below + 1);
        return @intCast(p.nodes.items.len - 1);
    }

    fn peek(p: *Parser) ?u8 {
        return if (p.pos < p.src.len) p.src[p.pos] else null;
    }

    fn eat(p: *Parser, ch: u8) bool {
        if (p.peek() == ch) {
            p.pos += 1;
            return true;
        }
        return false;
    }

    fn codepoint(p: *Parser) Error!u21 {
        const len = std.unicode.utf8ByteSequenceLength(p.src[p.pos]) catch return error.InvalidPattern;
        if (p.pos + len > p.src.len) return error.InvalidPattern;
        const cp = decodeUtf8(p.src[p.pos..][0..len]) catch return error.InvalidPattern;
        p.pos += len;
        return cp;
    }

    fn alternation(p: *Parser) Error!u32 {
        var branches: std.ArrayList(u32) = .empty;
        try branches.append(p.arena, try p.concatenation());
        while (p.eat('|')) try branches.append(p.arena, try p.concatenation());
        if (branches.items.len == 1) return branches.items[0];
        return p.add(.{ .alt = branches.items });
    }

    /// What a group holds, its opening read, and its `)`.
    fn group(p: *Parser) Error!u32 {
        if (p.open == max_nesting) return error.InvalidPattern;
        p.open += 1;
        defer p.open -= 1;
        const inner = try p.alternation();
        if (!p.eat(')')) return error.InvalidPattern;
        return inner;
    }

    fn concatenation(p: *Parser) Error!u32 {
        var items: std.ArrayList(u32) = .empty;
        while (p.peek()) |ch| {
            if (ch == '|' or ch == ')') break;
            const unit = (try p.atom()) orelse continue;
            try items.append(p.arena, try p.quantified(unit));
        }
        if (items.items.len == 0) return p.add(.empty);
        if (items.items.len == 1) return items.items[0];
        return p.add(.{ .concat = items.items });
    }

    fn quantified(p: *Parser, unit: u32) Error!u32 {
        var node = unit;
        while (p.peek()) |ch| {
            const q: ?[2]?u32 = switch (ch) {
                '*' => .{ 0, null },
                '+' => .{ 1, null },
                '?' => .{ 0, 1 },
                '=' => if (p.dialect == .vim) .{ 0, 1 } else null,
                '{' => try p.braces(),
                else => null,
            };
            const bounds = q orelse break;
            if (ch != '{') p.pos += 1;
            // A lazy suffix changes which match is found, not whether one is,
            // so it is accepted and ignored. A `+` is a repetition of its own:
            // the regex crate has no possessive ones.
            if (p.dialect == .rust) _ = p.eat('?');
            node = try p.add(.{ .repeat = .{ .node = node, .min = bounds[0].?, .max = bounds[1] } });
        }
        return node;
    }

    /// `{n}`, `{n,}`, `{,m}`, `{n,m}`; Vim also `{-...}` and `{}`.
    fn braces(p: *Parser) Error!?[2]?u32 {
        const start = p.pos;
        p.pos += 1;
        if (p.dialect == .vim) _ = p.eat('-');
        const lo = p.number();
        var hi: ?u32 = lo;
        if (p.eat(',')) hi = p.number();
        if (p.dialect == .vim) _ = p.eat('\\');
        if (!p.eat('}')) {
            if (p.dialect == .rust) {
                // The regex crate takes a `{` that opens no repetition literally.
                p.pos = start;
                return null;
            }
            return error.InvalidPattern;
        }
        const min = lo orelse 0;
        if (hi) |h| if (h < min) return error.InvalidPattern;
        if (lo == null and hi == null) return .{ 0, null };
        return .{ min, hi };
    }

    fn number(p: *Parser) ?u32 {
        var value: ?u32 = null;
        while (p.peek()) |ch| {
            if (ch < '0' or ch > '9') break;
            value = (value orelse 0) *| 10 +| (ch - '0');
            p.pos += 1;
        }
        return value;
    }

    fn atom(p: *Parser) Error!?u32 {
        const ch = p.peek().?;
        switch (ch) {
            '(' => {
                p.pos += 1;
                if (p.dialect == .rust and p.eat('?')) {
                    // Flags: `(?flags)` and `(?flags:...)`. Honoured: `i` for
                    // the whole pattern, in a `(?i)` that opens it, and the
                    // flags that leave the defaults as they are (`u` on; `m`,
                    // `s`, `x`, `U` and `R` off). Any other would change what
                    // matches, and is refused.
                    const opens_pattern = p.pos == 2;
                    var negate = false;
                    var ignore_case: ?bool = null;
                    while (p.peek()) |f| {
                        switch (f) {
                            'i' => ignore_case = !negate,
                            'u' => if (negate) return error.InvalidPattern,
                            'm', 's', 'x', 'U', 'R' => if (!negate) return error.InvalidPattern,
                            '-' => {
                                if (negate) return error.InvalidPattern;
                                negate = true;
                            },
                            ':', ')' => break,
                            else => return error.InvalidPattern,
                        }
                        p.pos += 1;
                    }
                    const scoped = p.eat(':');
                    if (!scoped and !p.eat(')')) return error.InvalidPattern;
                    if (ignore_case) |on| {
                        if (on != p.ignore_case and (scoped or !opens_pattern)) return error.InvalidPattern;
                        p.ignore_case = on;
                    }
                    if (!scoped) return null;
                }
                return try p.group();
            },
            '[' => return try p.bracket(),
            '.' => {
                p.pos += 1;
                return try p.add(if (p.dialect == .vim) .any else .any_but_newline);
            },
            '^' => {
                p.pos += 1;
                return try p.add(.{ .assert = .text_start });
            },
            '$' => {
                p.pos += 1;
                return try p.add(.{ .assert = .text_end });
            },
            '\\' => return try p.escape(),
            '*', '+', '?' => return error.InvalidPattern,
            else => {},
        }
        if (p.dialect == .vim) switch (ch) {
            '<' => {
                p.pos += 1;
                return try p.add(.{ .assert = .word_start });
            },
            '>' => {
                p.pos += 1;
                return try p.add(.{ .assert = .word_end });
            },
            '%' => {
                p.pos += 1;
                if (!p.eat('(')) return error.InvalidPattern;
                return try p.group();
            },
            '=', '{', '@', '~', '&' => return error.InvalidPattern,
            else => {},
        };
        return try p.add(.{ .char = try p.codepoint() });
    }

    fn escape(p: *Parser) Error!?u32 {
        p.pos += 1;
        const ch = p.peek() orelse return error.InvalidPattern;
        p.pos += 1;
        if (p.dialect == .vim) switch (ch) {
            'c' => {
                p.ignore_case = true;
                return null;
            },
            'C' => {
                p.ignore_case = false;
                return null;
            },
            // Very magic, the mode a pattern is in already.
            'v' => return null,
            'e' => return try p.add(.{ .char = 0x1b }),
            'a', 'A', 'l', 'L', 'u', 'U', 'x', 'X', 'h', 'H', 'o', 'O' => return try p.class(p.named(ch)),
            // `\_s` and its like take a newline too; `\f` is a file name's
            // character, by an option.
            '%', 'z', '_', 'f' => return error.InvalidPattern,
            else => {},
        } else switch (ch) {
            'A' => return try p.add(.{ .assert = .text_start }),
            'z' => return try p.add(.{ .assert = .text_end }),
            'b' => {
                // `\b{start}` and its like.
                if (p.peek() == '{' and p.pos + 1 < p.src.len and std.ascii.isAlphabetic(p.src[p.pos + 1])) return error.InvalidPattern;
                return try p.add(.{ .assert = .word_boundary });
            },
            'B' => return try p.add(.{ .assert = .not_word_boundary }),
            '<' => return try p.add(.{ .assert = .word_start }),
            '>' => return try p.add(.{ .assert = .word_end }),
            'p', 'P' => return try p.class(try p.property(ch == 'P')),
            'x', 'u' => return error.InvalidPattern,
            else => {},
        }
        switch (ch) {
            'w', 'W', 'd', 'D', 's', 'S' => return try p.class(p.named(ch)),
            'n' => return try p.add(.{ .char = '\n' }),
            't' => return try p.add(.{ .char = '\t' }),
            'r' => return try p.add(.{ .char = '\r' }),
            'f' => return try p.add(.{ .char = 0x0c }),
            'v' => return try p.add(.{ .char = 0x0b }),
            '0'...'9' => return error.InvalidPattern,
            else => {
                if (std.ascii.isAlphabetic(ch)) return error.InvalidPattern;
                p.pos -= 1;
                return try p.add(.{ .char = try p.codepoint() });
            },
        }
    }

    /// `\w` and its like, by letter; a capital is every other character.
    fn named(p: *const Parser, ch: u8) Named {
        const lower = std.ascii.toLower(ch);
        const complement = ch != lower;
        if (p.dialect == .rust) if (p.unicode) |u| return .{
            .complement = complement,
            .ranges = switch (lower) {
                'w' => u.word,
                'd' => u.digit,
                's' => u.space,
                else => unreachable, // unreachable: the regex crate's syntax has these three
            },
        };
        return .{
            .complement = complement,
            .ascii = true,
            .ranges = switch (lower) {
                'w' => &.{ .{ '0', '9' }, .{ 'A', 'Z' }, .{ '_', '_' }, .{ 'a', 'z' } },
                'd' => &.{.{ '0', '9' }},
                's' => switch (p.dialect) {
                    .vim => &.{ .{ '\t', '\t' }, .{ ' ', ' ' } },
                    .rust => &.{ .{ '\t', '\r' }, .{ ' ', ' ' } },
                },
                'a' => &.{ .{ 'A', 'Z' }, .{ 'a', 'z' } },
                'l' => &.{.{ 'a', 'z' }},
                'u' => &.{.{ 'A', 'Z' }},
                'x' => &.{ .{ '0', '9' }, .{ 'A', 'F' }, .{ 'a', 'f' } },
                'h' => &.{ .{ 'A', 'Z' }, .{ '_', '_' }, .{ 'a', 'z' } },
                'o' => &.{.{ '0', '7' }},
                else => unreachable, // unreachable: the callers' switches name these letters
            },
        };
    }

    /// What follows `\p` or `\P`: a letter, or in braces a name, with a value
    /// after `=`, `:` or `!=`.
    fn property(p: *Parser, negated: bool) Error!Named {
        const u = p.unicode orelse return error.InvalidPattern;
        var name: []const u8 = undefined;
        var value: ?[]const u8 = null;
        var complement = negated;
        if (p.eat('{')) {
            const end = std.mem.findScalarPos(u8, p.src, p.pos, '}') orelse return error.InvalidPattern;
            name = p.src[p.pos..end];
            p.pos = end + 1;
            if (std.mem.findAny(u8, name, "=:!")) |i| {
                const unequal = name[i] == '!';
                if (unequal and !std.mem.startsWith(u8, name[i..], "!=")) return error.InvalidPattern;
                value = name[i + @as(usize, if (unequal) 2 else 1) ..];
                name = name[0..i];
                if (unequal) complement = !complement;
            }
        } else {
            const letter = p.peek() orelse return error.InvalidPattern;
            if (!std.ascii.isAlphabetic(letter)) return error.InvalidPattern;
            name = p.src[p.pos..][0..1];
            p.pos += 1;
        }
        const found = u.property(name, value) orelse return error.InvalidPattern;
        return .{ .ranges = found.ranges, .complement = complement != found.complement };
    }

    /// A named class on its own.
    fn class(p: *Parser, alone: Named) Error!u32 {
        var members: Members = .{};
        try members.add(p.arena, alone);
        return p.addClass(members);
    }

    fn addClass(p: *Parser, members: Members) Error!u32 {
        try p.classes.append(p.arena, members);
        return p.add(.{ .class = @intCast(p.classes.items.len - 1) });
    }

    fn bracket(p: *Parser) Error!u32 {
        p.pos += 1;
        var members: Members = .{ .negated = p.eat('^') };
        var first = true;
        // Every `-` a class of the regex crate's opens with is a member.
        if (p.dialect == .rust) while (p.eat('-')) {
            try members.ranges.append(p.arena, .{ '-', '-' });
            first = false;
        };
        while (true) {
            const ch = p.peek() orelse return error.InvalidPattern;
            if (ch == ']' and !first) {
                p.pos += 1;
                break;
            }
            first = false;
            const next: ?u8 = if (p.pos + 1 < p.src.len) p.src[p.pos + 1] else null;
            if (ch == '[' and next == ':') {
                try members.add(p.arena, try p.posixClass());
                continue;
            }
            switch (p.dialect) {
                // A nested class, and the operators between classes.
                .rust => if (ch == '[' or ((ch == '&' or ch == '-' or ch == '~') and next == ch)) return error.InvalidPattern,
                // An equivalence class, and a collation element.
                .vim => if (ch == '[' and (next == '=' or next == '.')) return error.InvalidPattern,
            }
            const lo = try p.bracketChar(&members) orelse continue;
            var hi = lo;
            // In the regex crate's, a `-` before another opens an operator.
            const ranged = p.peek() == '-' and p.pos + 1 < p.src.len and p.src[p.pos + 1] != ']' and
                !(p.dialect == .rust and p.src[p.pos + 1] == '-');
            if (ranged) {
                p.pos += 1;
                hi = try p.bracketChar(&members) orelse return error.InvalidPattern;
                if (hi < lo) return error.InvalidPattern;
            }
            try members.ranges.append(p.arena, .{ lo, hi });
        }
        return p.addClass(members);
    }

    /// One character of a bracket expression; a named class (`\d`) is added to
    /// `members` directly and yields null.
    fn bracketChar(p: *Parser, members: *Members) Error!?u21 {
        if (p.peek() != '\\') return try p.codepoint();
        p.pos += 1;
        const ch = p.peek() orelse return error.InvalidPattern;
        if (p.dialect == .vim) switch (ch) {
            'n', 't', 'r', ']', '^', '-', '\\' => {},
            'e' => {
                p.pos += 1;
                return 0x1b;
            },
            'b' => {
                p.pos += 1;
                return 0x08;
            },
            // A code point by its number.
            'd', 'o', 'x', 'u', 'U' => return error.InvalidPattern,
            // Before any other character the backslash is a member itself,
            // `\w` and its like among them.
            else => return '\\',
        };
        p.pos += 1;
        switch (ch) {
            'n' => return '\n',
            't' => return '\t',
            'r' => return '\r',
            'w', 'd', 's', 'W', 'D', 'S' => {
                try members.add(p.arena, p.named(ch));
                return null;
            },
            'p', 'P' => {
                try members.add(p.arena, try p.property(ch == 'P'));
                return null;
            },
            else => {
                if (std.ascii.isAlphanumeric(ch)) return error.InvalidPattern;
                p.pos -= 1;
                return try p.codepoint();
            },
        }
    }

    /// `[:name:]`, ASCII in both dialects; `[:^name:]` in the regex crate's.
    fn posixClass(p: *Parser) Error!Named {
        const end = std.mem.findPos(u8, p.src, p.pos + 2, ":]") orelse return error.InvalidPattern;
        var name = p.src[p.pos + 2 .. end];
        p.pos = end + 2;
        const complement = p.dialect == .rust and std.mem.startsWith(u8, name, "^");
        if (complement) name = name[1..];
        const table = [_]struct { []const u8, []const [2]u21 }{
            .{ "alpha", &.{ .{ 'A', 'Z' }, .{ 'a', 'z' } } },
            .{ "digit", &.{.{ '0', '9' }} },
            .{ "alnum", &.{ .{ '0', '9' }, .{ 'A', 'Z' }, .{ 'a', 'z' } } },
            .{ "upper", &.{.{ 'A', 'Z' }} },
            .{ "lower", &.{.{ 'a', 'z' }} },
            .{ "space", &.{ .{ '\t', '\r' }, .{ ' ', ' ' } } },
            .{ "blank", &.{ .{ '\t', '\t' }, .{ ' ', ' ' } } },
            .{ "xdigit", &.{ .{ '0', '9' }, .{ 'A', 'F' }, .{ 'a', 'f' } } },
            .{ "punct", &.{ .{ '!', '/' }, .{ ':', '@' }, .{ '[', '`' }, .{ '{', '~' } } },
            .{ "word", &.{ .{ '0', '9' }, .{ 'A', 'Z' }, .{ '_', '_' }, .{ 'a', 'z' } } },
        };
        // The regex crate's alone.
        if (p.dialect == .vim and std.mem.eql(u8, name, "word")) return error.InvalidPattern;
        for (table) |entry| {
            if (std.mem.eql(u8, entry[0], name)) return .{ .ranges = entry[1], .complement = complement };
        }
        return error.InvalidPattern;
    }
};

// ---------------------------------------------------------------------------
// Compiling the tree into a program
// ---------------------------------------------------------------------------

/// Every ASCII character's bit.
const all_ascii: u128 = std.math.maxInt(u128);
const max_code_point: u21 = 0x10ffff;

/// Sort `set` and join what touches.
fn merge(set: *std.ArrayList([2]u21)) void {
    if (set.items.len == 0) return;
    std.mem.sort([2]u21, set.items, {}, struct {
        fn before(_: void, a: [2]u21, b: [2]u21) bool {
            return a[0] < b[0];
        }
    }.before);
    var last: usize = 0;
    for (set.items[1..]) |r| {
        const into = &set.items[last];
        if (r[0] <= into[1] + 1) {
            into[1] = @max(into[1], r[1]);
        } else {
            last += 1;
            set.items[last] = r;
        }
    }
    set.shrinkRetainingCapacity(last + 1);
}

/// Every character outside `set` in its place.
fn complementOf(gpa: std.mem.Allocator, set: *std.ArrayList([2]u21)) Error!void {
    merge(set);
    try set.ensureUnusedCapacity(gpa, 1);
    var from: u21 = 0;
    var kept: usize = 0;
    for (set.items) |r| {
        if (r[0] > from) {
            set.items[kept] = .{ from, r[0] - 1 };
            kept += 1;
        }
        from = r[1] + 1;
    }
    set.shrinkRetainingCapacity(kept);
    if (from <= max_code_point) set.appendAssumeCapacity(.{ from, max_code_point });
}

/// Add to `set` the other cases of what it has: by `unicode`, or of ASCII
/// letters alone.
fn close(gpa: std.mem.Allocator, set: *std.ArrayList([2]u21), unicode: ?*const Unicode) Error!void {
    merge(set);
    for (0..set.items.len) |i| {
        const r = set.items[i];
        if (unicode) |u| {
            var next = u.nextFolding(r[0]);
            while (next) |cp| {
                if (cp > r[1]) break;
                for (u.orbit(cp)) |other| {
                    if (other < r[0] or other > r[1]) try set.append(gpa, .{ other, other });
                }
                next = if (cp == max_code_point) null else u.nextFolding(cp + 1);
            }
        } else for ([_][2]u21{ .{ 'A', 'Z' }, .{ 'a', 'z' } }) |letters| {
            const lo = @max(r[0], letters[0]);
            const hi = @min(r[1], letters[1]);
            // Upper case and lower are one bit apart.
            if (lo <= hi) try set.append(gpa, .{ lo ^ 0x20, hi ^ 0x20 });
        }
    }
    merge(set);
}

const Compiler = struct {
    gpa: std.mem.Allocator,
    nodes: []const Node,
    members: []const Members,
    unicode: ?*const Unicode,
    ignore_case: bool,
    insts: std.ArrayList(Inst) = .empty,
    classes: std.ArrayList(Class) = .empty,
    /// How many ranges `classes` have.
    ranges: usize = 0,
    /// By node, the class it is, once it has been one.
    made: []?u16,
    /// Classes that are a named one alone, for the next of the same name.
    known: std.AutoHashMapUnmanaged(Key, u16) = .empty,
    /// The class being settled, and a part of it.
    set: std.ArrayList([2]u21) = .empty,
    part: std.ArrayList([2]u21) = .empty,

    const Key = struct { ranges: [*]const [2]u21, complement: bool, ascii: bool };

    fn deinit(c: *Compiler) void {
        for (c.classes.items) |cls| c.gpa.free(cls.ranges);
        c.classes.deinit(c.gpa);
        c.insts.deinit(c.gpa);
        c.known.deinit(c.gpa);
        c.set.deinit(c.gpa);
        c.part.deinit(c.gpa);
    }

    /// A character: itself, or the class of its cases where they are one to
    /// the pattern.
    fn char(c: *Compiler, index: u32, cp: u21) Error!Inst {
        if (!c.ignore_case) return .{ .char = cp };
        if (c.made[index]) |k| return .{ .class = k };
        c.set.clearRetainingCapacity();
        try c.set.append(c.gpa, .{ cp, cp });
        try close(c.gpa, &c.set, c.unicode);
        if (c.set.items.len == 1 and c.set.items[0][0] == c.set.items[0][1]) return .{ .char = cp };
        const k = try c.addClass();
        c.made[index] = k;
        return .{ .class = k };
    }

    fn class(c: *Compiler, index: u32, members: *const Members) Error!Inst {
        if (c.made[index]) |k| return .{ .class = k };
        const named = members.named.items;
        const k = if (members.ranges.items.len == 0 and named.len == 1) blk: {
            const one = named[0];
            const key: Key = .{ .ranges = one.ranges.ptr, .complement = one.complement != members.negated, .ascii = one.ascii };
            if (c.known.get(key)) |have| break :blk have;
            const new = try c.settle(members);
            try c.known.put(c.gpa, key, new);
            break :blk new;
        } else try c.settle(members);
        c.made[index] = k;
        return .{ .class = k };
    }

    /// The class `members` are, case and negation worked in. What a name
    /// leaves out is what its folded ranges do.
    fn settle(c: *Compiler, members: *const Members) Error!u16 {
        c.set.clearRetainingCapacity();
        try c.set.appendSlice(c.gpa, members.ranges.items);
        var ascii = members.ranges.items.len == 0;
        for (members.named.items) |named| {
            ascii = ascii and named.ascii;
            if (!named.complement) {
                try c.set.appendSlice(c.gpa, named.ranges);
                continue;
            }
            c.part.clearRetainingCapacity();
            try c.part.appendSlice(c.gpa, named.ranges);
            if (c.ignore_case) try close(c.gpa, &c.part, if (named.ascii) null else c.unicode);
            try complementOf(c.gpa, &c.part);
            try c.set.appendSlice(c.gpa, c.part.items);
        }
        if (c.ignore_case) try close(c.gpa, &c.set, if (ascii) null else c.unicode) else merge(&c.set);
        if (members.negated) try complementOf(c.gpa, &c.set);
        return c.addClass();
    }

    /// The class of what `set` has, merged.
    fn addClass(c: *Compiler) Error!u16 {
        var bits: u128 = 0;
        var above: usize = 0;
        for (c.set.items) |r| {
            if (r[1] < 128) above += 1;
            if (r[0] >= 128) break;
            const lo: u7 = @intCast(r[0]);
            const hi: u7 = @intCast(@min(r[1], 127));
            bits |= (all_ascii << lo) & (all_ascii >> (127 - hi));
        }
        const rest = c.set.items[above..];
        if (rest.len > max_class_ranges - c.ranges) return error.InvalidPattern;
        const owned = try c.gpa.dupe([2]u21, rest);
        errdefer c.gpa.free(owned);
        if (owned.len != 0) owned[0][0] = @max(owned[0][0], 128);
        // One instruction at least for each: `max_instructions` bounds them.
        const index: u16 = @intCast(c.classes.items.len);
        try c.classes.append(c.gpa, .{ .ascii = bits, .ranges = owned });
        c.ranges += owned.len;
        return index;
    }

    /// The class of a word's characters, for a program that asks where words
    /// begin or end and is not held to ASCII.
    fn word(c: *Compiler) Error!?u16 {
        const u = c.unicode orelse return null;
        for (c.insts.items) |inst| {
            if (inst == .assert) switch (inst.assert) {
                .word_boundary, .not_word_boundary, .word_start, .word_end => {
                    c.set.clearRetainingCapacity();
                    try c.set.appendSlice(c.gpa, u.word);
                    merge(&c.set);
                    return try c.addClass();
                },
                .text_start, .text_end => {},
            };
        }
        return null;
    }

    fn emit(c: *Compiler, inst: Inst) Error!u16 {
        if (c.insts.items.len >= max_instructions) return error.InvalidPattern;
        try c.insts.append(c.gpa, inst);
        return @intCast(c.insts.items.len - 1);
    }

    fn here(c: *Compiler) u16 {
        return @intCast(c.insts.items.len);
    }

    fn compile(c: *Compiler, index: u32) Error!void {
        switch (c.nodes[index]) {
            .empty => {},
            .char => |ch| _ = try c.emit(try c.char(index, ch)),
            .any => _ = try c.emit(.any),
            .any_but_newline => _ = try c.emit(.any_but_newline),
            .class => |k| _ = try c.emit(try c.class(index, &c.members[k])),
            .assert => |a| _ = try c.emit(.{ .assert = a }),
            .concat => |items| for (items) |item| try c.compile(item),
            .alt => |branches| {
                // split L1, next; L1: branch; jump end; next: split ...
                var jumps: std.ArrayList(u16) = .empty;
                defer jumps.deinit(c.gpa);
                for (branches, 0..) |branch, i| {
                    if (i + 1 < branches.len) {
                        const split = try c.emit(.{ .split = .{ 0, 0 } });
                        c.insts.items[split].split[0] = c.here();
                        try c.compile(branch);
                        try jumps.append(c.gpa, try c.emit(.{ .jump = 0 }));
                        c.insts.items[split].split[1] = c.here();
                    } else {
                        try c.compile(branch);
                    }
                }
                for (jumps.items) |j| c.insts.items[j].jump = c.here();
            },
            .repeat => |r| {
                var i: u32 = 0;
                while (i < r.min) : (i += 1) {
                    const before = c.here();
                    try c.compile(r.node);
                    // What takes no instruction matches the empty text alone,
                    // however often it is repeated.
                    if (c.here() == before) return;
                }
                if (r.max) |max| {
                    // Each optional copy: split body, end.
                    var splits: std.ArrayList(u16) = .empty;
                    defer splits.deinit(c.gpa);
                    while (i < max) : (i += 1) {
                        const split = try c.emit(.{ .split = .{ 0, 0 } });
                        c.insts.items[split].split[0] = c.here();
                        try c.compile(r.node);
                        try splits.append(c.gpa, split);
                    }
                    for (splits.items) |s| c.insts.items[s].split[1] = c.here();
                } else {
                    // loop: split body, end; body; jump loop
                    const loop = try c.emit(.{ .split = .{ 0, 0 } });
                    c.insts.items[loop].split[0] = c.here();
                    try c.compile(r.node);
                    _ = try c.emit(.{ .jump = loop });
                    c.insts.items[loop].split[1] = c.here();
                }
            },
        }
    }
};

/// Compile `pattern`, or refuse it. `unicode` is what it knows beyond ASCII,
/// and is asked while it compiles alone.
pub fn compile(gpa: std.mem.Allocator, pattern: []const u8, dialect: Dialect, unicode: ?*const Unicode) Error!Program {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parser: Parser = .{ .arena = arena, .src = pattern, .dialect = dialect, .unicode = unicode };
    const root = try parser.alternation();
    if (parser.pos != pattern.len) return error.InvalidPattern;

    const made = try arena.alloc(?u16, parser.nodes.items.len);
    @memset(made, null);
    var compiler: Compiler = .{
        .gpa = gpa,
        .nodes = parser.nodes.items,
        .members = parser.classes.items,
        .unicode = unicode,
        .ignore_case = parser.ignore_case,
        .made = made,
    };
    defer compiler.deinit();
    try compiler.compile(root);
    _ = try compiler.emit(.match);
    const word = try compiler.word();

    const insts = try compiler.insts.toOwnedSlice(gpa);
    errdefer gpa.free(insts);
    // Last: until it succeeds the classes, and their ranges, are the compiler's.
    return .{ .insts = insts, .classes = try compiler.classes.toOwnedSlice(gpa), .word = word };
}

// ---------------------------------------------------------------------------
// The Pike VM
// ---------------------------------------------------------------------------

const Set = struct {
    dense: [max_instructions]u16,
    sparse: [max_instructions]u16,
    len: u16,

    fn clear(s: *Set) void {
        s.len = 0;
    }

    fn contains(s: *const Set, pc: u16) bool {
        const i = s.sparse[pc];
        return i < s.len and s.dense[i] == pc;
    }

    fn insert(s: *Set, pc: u16) void {
        s.sparse[pc] = s.len;
        s.dense[s.len] = pc;
        s.len += 1;
    }
};

const eof: u21 = std.math.maxInt(u21);

/// One UTF-8 sequence of one to four bytes, its length read from its first.
fn decodeUtf8(bytes: []const u8) error{InvalidUtf8}!u21 {
    return switch (bytes.len) {
        1 => bytes[0],
        2 => std.unicode.utf8Decode2(bytes[0..2].*) catch error.InvalidUtf8,
        3 => std.unicode.utf8Decode3(bytes[0..3].*) catch error.InvalidUtf8,
        4 => std.unicode.utf8Decode4(bytes[0..4].*) catch error.InvalidUtf8,
        else => error.InvalidUtf8,
    };
}

fn isWord(program: *const Program, cp: u21) bool {
    if (cp == eof) return false;
    if (program.word) |k| return program.classes[k].has(cp);
    return cp < 128 and (std.ascii.isAlphanumeric(@intCast(cp)) or cp == '_');
}

fn holds(program: *const Program, a: Assertion, prev: u21, cur: u21) bool {
    return switch (a) {
        .text_start => prev == eof,
        .text_end => cur == eof,
        .word_boundary => isWord(program, prev) != isWord(program, cur),
        .not_word_boundary => isWord(program, prev) == isWord(program, cur),
        .word_start => !isWord(program, prev) and isWord(program, cur),
        .word_end => isWord(program, prev) and !isWord(program, cur),
    };
}

/// `inst` consumes `cp`.
fn acceptsIn(program: *const Program, inst: Inst, cp: u21) bool {
    if (cp == eof) return false;
    return switch (inst) {
        .char => |ch| ch == cp,
        .any => true,
        .any_but_newline => cp != '\n',
        .class => |k| program.classes[k].has(cp),
        else => false,
    };
}

/// One search, fed in chunks. About 40 KB; keep one per cursor and reuse it.
pub const Matcher = struct {
    program: *const Program,
    lists: [2]Set,
    current: u1,
    stack: [max_instructions]u16,
    matched: bool,
    /// The code point before the one waiting to be stepped, and that one.
    prev: u21,
    pending: ?u21,
    carry: [4]u8,
    carry_len: u3,

    pub fn start(m: *Matcher, program: *const Program) void {
        m.program = program;
        m.lists[0].clear();
        m.lists[1].clear();
        m.current = 0;
        m.matched = false;
        m.prev = eof;
        m.pending = null;
        m.carry_len = 0;
    }

    /// Add `pc` and everything reachable from it without consuming input.
    fn add(m: *Matcher, list: *Set, pc0: u16, prev: u21, cur: u21) void {
        var top: usize = 0;
        m.stack[top] = pc0;
        top += 1;
        while (top > 0) {
            top -= 1;
            const pc = m.stack[top];
            if (list.contains(pc)) continue;
            list.insert(pc);
            switch (m.program.insts[pc]) {
                .jump => |to| {
                    m.stack[top] = to;
                    top += 1;
                },
                .split => |to| {
                    m.stack[top] = to[1];
                    m.stack[top + 1] = to[0];
                    top += 2;
                },
                .assert => |a| if (holds(m.program, a, prev, cur)) {
                    m.stack[top] = pc + 1;
                    top += 1;
                },
                .match => m.matched = true,
                else => {},
            }
        }
    }

    fn accepts(m: *const Matcher, inst: Inst, cp: u21) bool {
        return acceptsIn(m.program, inst, cp);
    }

    /// Advance over `cp` (the code point at the current position), knowing
    /// the one after it, `next`.
    fn step(m: *Matcher, cp: u21, next: u21) void {
        const clist = &m.lists[m.current];
        // A new thread may start here: the search is unanchored.
        m.add(clist, 0, m.prev, cp);
        if (m.matched) return;
        const nlist = &m.lists[m.current +% 1];
        nlist.clear();
        var i: u16 = 0;
        while (i < clist.len) : (i += 1) {
            const pc = clist.dense[i];
            if (m.accepts(m.program.insts[pc], cp)) m.add(nlist, pc + 1, cp, next);
            if (m.matched) return;
        }
        clist.clear();
        m.current +%= 1;
        m.prev = cp;
    }

    /// Feed one code point. For text that is not UTF-8, in place of `feed`.
    pub fn push(m: *Matcher, cp: u21) void {
        if (m.pending) |p| m.step(p, cp);
        m.pending = cp;
    }

    /// Feed the next chunk of text. Chunks may split a code point.
    pub fn feed(m: *Matcher, chunk: []const u8) void {
        for (chunk) |b| {
            if (m.matched) return;
            if (m.carry_len == 0 and b < 0x80) {
                m.push(b);
                continue;
            }
            m.carry[m.carry_len] = b;
            m.carry_len += 1;
            m.settle(false);
        }
    }

    /// Push the code points the carried bytes hold, as `codePointAt` reads
    /// them, leaving a sequence that more text may complete.
    fn settle(m: *Matcher, at_end: bool) void {
        while (m.carry_len > 0) {
            const held = m.carry[0..m.carry_len];
            const want = std.unicode.utf8ByteSequenceLength(held[0]) catch 1;
            if (held.len < want and !at_end) return;
            const at = codePointAt(held, 0);
            m.push(at.cp);
            @memmove(held[0 .. held.len - at.len], held[at.len..]);
            m.carry_len -= @intCast(at.len);
        }
    }

    /// End of text: true when the pattern matched somewhere.
    pub fn finish(m: *Matcher) bool {
        m.settle(true);
        if (m.matched) return true;
        if (m.pending) |p| m.step(p, eof);
        if (m.matched) return true;
        // Threads waiting at the end, and one starting there.
        m.add(&m.lists[m.current], 0, m.prev, eof);
        return m.matched;
    }
};

/// Match spans over a whole slice, leftmost-first as the `regex` crate's
/// `find`: the match starting earliest, and of those the one the pattern's
/// order prefers. About 104 KB: allocate one and reuse it.
pub const Finder = struct {
    lists: [2]Threads,
    stack: [max_instructions]u16,

    pub const Span = struct { start: usize, end: usize };

    /// Threads by priority, each with where its match started.
    const Threads = struct {
        set: Set,
        starts: [max_instructions]usize,

        fn clear(t: *Threads) void {
            t.set.clear();
        }
    };

    /// The first match starting at or after `from`.
    pub fn find(f: *Finder, program: *const Program, text: []const u8, from: usize) ?Span {
        f.lists[0].clear();
        f.lists[1].clear();
        var current: u1 = 0;
        var found: ?Span = null;
        var prev = codePointBefore(text, from);
        var at = from;
        // One round per code point, the end of the text included.
        for (0..text.len - from + 1) |_| {
            const here = codePointAt(text, at);
            const clist = &f.lists[current];
            // Until a match is found, one may start here, after every
            // thread already running.
            if (found == null) f.add(program, clist, 0, at, prev, here.cp);
            const nlist = &f.lists[current +% 1];
            nlist.clear();
            const next = codePointAt(text, at + here.len).cp;
            var i: u16 = 0;
            while (i < clist.set.len) : (i += 1) {
                const pc = clist.set.dense[i];
                const inst = program.insts[pc];
                if (inst == .match) {
                    // Threads after it have lower priority.
                    found = .{ .start = clist.starts[pc], .end = at };
                    break;
                }
                if (acceptsIn(program, inst, here.cp)) f.add(program, nlist, pc + 1, clist.starts[pc], here.cp, next);
            }
            if (here.cp == eof or (found != null and nlist.set.len == 0)) break;
            current +%= 1;
            prev = here.cp;
            at += here.len;
        }
        return found;
    }

    /// Add `pc` and everything reachable from it without consuming input,
    /// as a thread that started at `start`.
    fn add(f: *Finder, program: *const Program, list: *Threads, pc0: u16, start: usize, prev: u21, cur: u21) void {
        var top: usize = 0;
        f.stack[top] = pc0;
        top += 1;
        while (top > 0) {
            top -= 1;
            const pc = f.stack[top];
            if (list.set.contains(pc)) continue;
            list.set.insert(pc);
            list.starts[pc] = start;
            switch (program.insts[pc]) {
                .jump => |to| {
                    f.stack[top] = to;
                    top += 1;
                },
                .split => |to| {
                    f.stack[top] = to[1];
                    f.stack[top + 1] = to[0];
                    top += 2;
                },
                .assert => |a| if (holds(program, a, prev, cur)) {
                    f.stack[top] = pc + 1;
                    top += 1;
                },
                else => {},
            }
        }
    }

    /// `text` with every match replaced by `with`, as the `regex` crate's
    /// `replace_all`: an empty match right after another is skipped.
    pub fn replaceAll(f: *Finder, program: *const Program, text: []const u8, with: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var at: usize = 0;
        var last_end: ?usize = null;
        // Each round moves `at` forward, or ends.
        for (0..text.len + 1) |_| {
            const m = f.find(program, text, at) orelse break;
            if (m.start == m.end and last_end == m.start) {
                if (m.start == text.len) break;
                const n = codePointAt(text, m.start).len;
                try w.writeAll(text[at .. m.start + n]);
                at = m.start + n;
                continue;
            }
            try w.writeAll(text[at..m.start]);
            try w.writeAll(with);
            last_end = m.end;
            at = m.end;
            if (m.start == m.end) {
                if (m.end == text.len) break;
                const n = codePointAt(text, m.end).len;
                try w.writeAll(text[m.end..][0..n]);
                at = m.end + n;
            }
        }
        try w.writeAll(text[at..]);
    }
};

/// The code point at `i` and its length in bytes; `eof` at the end. A byte
/// that starts no UTF-8 sequence is a code point of its own, as `Matcher`
/// reads it.
fn codePointAt(text: []const u8, i: usize) struct { cp: u21, len: usize } {
    if (i >= text.len) return .{ .cp = eof, .len = 0 };
    const b = text[i];
    if (b < 0x80) return .{ .cp = b, .len = 1 };
    const want = std.unicode.utf8ByteSequenceLength(b) catch return .{ .cp = b, .len = 1 };
    if (text.len - i < want) return .{ .cp = b, .len = 1 };
    const cp = decodeUtf8(text[i..][0..want]) catch return .{ .cp = b, .len = 1 };
    return .{ .cp = cp, .len = want };
}

/// The code point ending at `i`; `eof` at the start.
fn codePointBefore(text: []const u8, i: usize) u21 {
    if (i == 0) return eof;
    var start = i - 1;
    // Back over at most three continuation bytes.
    for (0..3) |_| {
        if (start == 0 or text[start] & 0xc0 != 0x80) break;
        start -= 1;
    }
    const at = codePointAt(text, start);
    return if (start + at.len == i) at.cp else text[i - 1];
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn expectMatch(dialect: Dialect, pattern: []const u8, text: []const u8, want: bool) !void {
    const gpa = std.testing.allocator;
    var p = try compile(gpa, pattern, dialect, null);
    defer p.deinit(gpa);
    if (p.isMatch(text) != want) {
        std.log.err("{s} /{s}/ on \"{s}\": expected {}", .{ @tagName(dialect), pattern, text, want });
        return error.TestUnexpectedResult;
    }
    // The same answer fed one byte at a time.
    const m = try gpa.create(Matcher);
    defer gpa.destroy(m);
    m.start(&p);
    for (0..text.len) |i| m.feed(text[i..][0..1]);
    try expect.equal(want, m.finish());
}

test "rust dialect: what tags and grammar queries use" {
    try expectMatch(.rust, "^[A-Z]", "Foo", true);
    try expectMatch(.rust, "^[A-Z]", "foo", false);
    try expectMatch(.rust, "(?i)^(cl:)?defclass$", "CL:DEFCLASS", true);
    try expectMatch(.rust, "(?:^|\\.)[A-Z][^.]*$", "a.b.Cdef", true);
    try expectMatch(.rust, "(?:^|\\.)[A-Z][^.]*$", "a.Cd.ef", false);
    try expectMatch(.rust, "^#region\\b", "#region foo", true);
    try expectMatch(.rust, "^#region\\b", "#regional", false);
    try expectMatch(.rust, "^(\\+|-|\\*|/|=|>|<|>=|<=)$", ">=", true);
    try expectMatch(.rust, "^(\\+|-|\\*|/|=|>|<|>=|<=)$", "=>", false);
    try expectMatch(.rust, "^[%/][a-zA-Z][a-zA-Z0-9.]*$", "%foo.1", true);
    try expectMatch(.rust, "\\A[^\\n\\r]*\\{[\\t ]*(\\n|\\r)", "fn x {\n}", true);
    try expectMatch(.rust, "^-.", "-x", true);
    try expectMatch(.rust, "^-.", "-", false);
    try expectMatch(.rust, "a{2,3}$", "baa", true);
    try expectMatch(.rust, "^a{2,3}$", "aaaa", false);
    try expectMatch(.rust, "^((ENV|ARGV)|[_ab]|\\W|\\d+|\\^.*)$", "123", true);
    try expectMatch(.rust, "^((ENV|ARGV)|[_ab]|\\W|\\d+|\\^.*)$", "^x", true);
    try expectMatch(.rust, "^((ENV|ARGV)|[_ab]|\\W|\\d+|\\^.*)$", "xy", false);
    try expectMatch(.rust, "^(lambda|λ)$", "λ", true);
    // Flags that keep the defaults are honoured by doing nothing.
    try expectMatch(.rust, "(?u)^a.$", "aλ", true);
    try expectMatch(.rust, "(?-msxUR:a.)$", "ab", true);
    try expectMatch(.rust, "(?-msxUR:a.)$", "a\n", false);
    try expectMatch(.rust, "(?-i)^a$", "A", false);
    // Without `m` and `s`, one text and a `.` that stops at a newline.
    try expectMatch(.rust, "a.b", "a\nb", false);
    try expectMatch(.rust, "^foo", "bar\nfoo", false);
    try expectMatch(.rust, "bar$", "bar\nfoo", false);
    try expectMatch(.rust, "(?i-s)^a$", "A", true);
    // Without `Unicode`, ignoring case is of ASCII letters.
    try expectMatch(.rust, "(?i)^éa$", "éA", true);
    try expectMatch(.rust, "(?i)^é$", "É", false);
}

test "vim dialect: what nvim-treesitter's match? patterns mean" {
    // `=` is `?` in very magic mode, `\=` a literal `=`.
    try expectMatch(.vim, "^(!?\\=|-[a-zA-Z]+)$", "!=", true);
    try expectMatch(.vim, "^(!?\\=|-[a-zA-Z]+)$", "=", true);
    try expectMatch(.vim, "^(!?\\=|-[a-zA-Z]+)$", "-eq", true);
    try expectMatch(.vim, "^(!?\\=|-[a-zA-Z]+)$", "!", false);
    // `<` is a word start: "<=" outside a bracket is "word start, optional".
    try expectMatch(.vim, "^([+*-+=<>]|<=|>=|/=)$", "+", true);
    try expectMatch(.vim, "^([+*-+=<>]|<=|>=|/=)$", "/", true);
    try expectMatch(.vim, "^(:|v-bind|v-|\\@)", "@click", true);
    try expectMatch(.vim, "^(:|v-bind|v-|\\@)", "v-if", true);
    try expectMatch(.vim, "^(:|v-bind|v-|\\@)", "class", false);
    // `\c` anywhere makes the whole pattern ignore case.
    try expectMatch(.vim, "\\c^(continue|break)$", "CONTINUE", true);
    try expectMatch(.vim, "\\c^list$", "List", true);
    try expectMatch(.vim, "^list$", "List", false);
    try expectMatch(.vim, "^\\w+_(min|max|sdd|adev|median|sum(sq)?|(lo|up)_quartile)(_x|_y)?$", "foo_sumsq_y", true);
    try expectMatch(.vim, "^[A-Z][A-Z0-9_]+$|^[a-z]{2,3}[A-Z].+$", "abcDef", true);
    try expectMatch(.vim, "^[A-Z][A-Z0-9_]+$|^[a-z]{2,3}[A-Z].+$", "abcdef", false);
    try expectMatch(.vim, "^[-+]?[0-9]+(.[0-9]+)?$", "-12.5", true);
    try expectMatch(.vim, "/\\*!([a-zA-Z]+:)?re2c", "/*!re2c", true);
    try expectMatch(.vim, "^assert[A-Za-z_0-9]*|error|info$", "an error here", true);
    try expectMatch(.vim, "%(ab)+$", "xabab", true);
    try expectMatch(.vim, "<foo>", "a foo b", true);
    try expectMatch(.vim, "<foo>", "afoob", false);
    // `\v` changes nothing, wherever it stands.
    try expectMatch(.vim, "\\v^(foo|bar)$", "foo", true);
    try expectMatch(.vim, "\\c\\v^(foo|bar)$", "FOO", true);
    try expectMatch(.vim, "\\@a", "@a", true);
    // `\s` is a space or a tab, not a newline.
    try expectMatch(.vim, "^\\s$", "\t", true);
    try expectMatch(.vim, "^\\s$", "\n", false);
    try expectMatch(.vim, "^\\S$", "\n", true);
    // The text is one line, a newline in it a character like another.
    try expectMatch(.vim, "a.b", "a\nb", true);
    try expectMatch(.vim, "SELECT.+FROM", "SELECT a\nFROM t", true);
    try expectMatch(.vim, "^foo", "bar\nfoo", false);
    try expectMatch(.vim, "bar$", "bar\nfoo", false);
    try expectMatch(.vim, "^bar.*foo$", "bar\nfoo", true);
    // In a collection a backslash escapes `]`, `^`, `-`, itself and a few
    // letters, and is a member before anything else.
    try expectMatch(.vim, "^[\\]\\-]+$", "]-", true);
    try expectMatch(.vim, "^[\\]\\-]+$", "\\", false);
    try expectMatch(.vim, "^[\\w]+$", "\\w", true);
    try expectMatch(.vim, "^[\\w]+$", "a", false);
    try expectMatch(.vim, "^[+--]$", ",", true);
}

test "rust dialect: a class opens with literal dashes, and `\\<` and `\\>` are word boundaries" {
    try expectMatch(.rust, "^[--a]+$", "-a", true);
    try expectMatch(.rust, "^[--a]+$", "0", false);
    try expectMatch(.rust, "^[^-]$", "-", false);
    try expectMatch(.rust, "^[a-]+$", "a-", true);
    try expectMatch(.rust, "^[!-\\[]+$", "[A", true);
    try expectMatch(.rust, "^[a&~]+$", "a&~", true);
    try expectMatch(.rust, "^[[:alpha:]_]+$", "a_b", true);
    try expectMatch(.rust, "\\<foo\\>", "a foo b", true);
    try expectMatch(.rust, "\\<foo\\>", "<foo>", true);
    try expectMatch(.rust, "\\<foo\\>", "afoo", false);
    try expectMatch(.rust, "^\\s$", "\n", true);
}

test "a negated class in a bracket is every other character, and case is ignored before it is negated" {
    for ([_]Dialect{ .rust, .vim }) |dialect| {
        const ignore = if (dialect == .rust) "(?i)" else "\\c";
        for ([_]struct { []const u8, []const u8, bool }{
            .{ "^[a-c]$", "B", true },
            .{ "^[A-C]$", "b", true },
            .{ "^[X-c]$", "Y", true },
            .{ "^[X-c]$", "y", true },
            .{ "^[X-c]$", "d", false },
            .{ "^[^a-c]$", "B", false },
            .{ "^[^a-c]$", "D", true },
            .{ "^[^a-c]$", "é", true },
            .{ "^\\W$", "K", false },
            .{ "^\\W$", "é", true },
            .{ "^[k]$", "\u{212a}", false },
        }) |case| {
            var pattern: [32]u8 = undefined;
            var w: std.Io.Writer = .fixed(&pattern);
            try w.print("{s}{s}", .{ ignore, case[0] });
            try expectMatch(dialect, w.buffered(), case[1], case[2]);
        }
    }
    try expectMatch(.rust, "^[\\W_]+$", "+_é", true);
    try expectMatch(.rust, "^[\\W_]+$", "a", false);
    try expectMatch(.rust, "^[^\\W_]+$", "aZ9", true);
    try expectMatch(.rust, "^[^\\W_]+$", "_", false);
    try expectMatch(.rust, "^[\\D7]+$", "7a", true);
    try expectMatch(.rust, "^[\\d\\D]$", "\u{10ffff}", true);
    try expectMatch(.rust, "^[^\\d\\D]$", "\u{10ffff}", false);
    try expectMatch(.rust, "^[[:^digit:]]$", "a", true);
    try expectMatch(.rust, "^[[:^digit:]]$", "5", false);
    try expectMatch(.rust, "^[^[:^digit:]]$", "5", true);
}

test "classes join, end to end, and stop at the last character" {
    const gpa = std.testing.allocator;
    var p = try compile(gpa, "[b-dc-f\u{7f}-\u{82}\u{90}\u{83}h]", .rust, null);
    defer p.deinit(gpa);
    try expect.equal(1, p.classes.len);
    const cls = &p.classes[0];
    try expect.equalSlices([2]u21, &.{ .{ 0x80, 0x83 }, .{ 0x90, 0x90 } }, cls.ranges);
    for (0..0x100) |cp| {
        const want = switch (cp) {
            'b'...'f', 'h', 0x7f...0x83, 0x90 => true,
            else => false,
        };
        try expect.equal(want, cls.has(@intCast(cp)));
    }
    // A repeated character is one class, and one name is one however often it is written.
    var repeated = try compile(gpa, "(?i)a{9}\\w\\w[\\w]", .rust, null);
    defer repeated.deinit(gpa);
    try expect.equal(2, repeated.classes.len);
}

test "rust dialect: a `+` after a repetition repeats it" {
    try expectMatch(.rust, "^a?+$", "aaa", true);
    try expectMatch(.rust, "^a{2}+$", "aaaa", true);
    try expectMatch(.rust, "^a{2}+$", "aaa", false);
    try expectMatch(.rust, "^a*+$", "aaa", true);
    try expectMatch(.rust, "^a{2}?+$", "aaaa", true);
}

test "a byte that is not UTF-8 is a code point of its own, and what follows it is read" {
    try expectMatch(.rust, "cole", "\xE9cole", true);
    try expectMatch(.rust, "^.cole$", "\xE9cole", true);
    try expectMatch(.rust, "\"$", "\"caf\xE9\"", true);
    try expectMatch(.rust, "^\\W.$", "\xF0\x9F", true);
    try expectMatch(.rust, "λ$", "\xCEλ", true);
    try expectMatch(.rust, "^a$", "a\xE9", false);
}

test "patterns outside the supported set are refused" {
    const gpa = std.testing.allocator;
    for ([_]struct { Dialect, []const u8 }{
        .{ .vim, "foo@!bar" },
        .{ .vim, "\\%[abc]" },
        .{ .rust, "(?=x)" },
        .{ .rust, "\\p{L}" },
        .{ .rust, "[\\pL]" },
        .{ .rust, "(a" },
        .{ .rust, "[a" },
        .{ .vim, "\\mfoo" },
        .{ .vim, "\\Mfoo" },
        .{ .vim, "\\Vfoo" },
        .{ .vim, "a\\_sb" },
        .{ .vim, "\\_[a-z]" },
        .{ .vim, "\\f" },
        .{ .vim, "[[=a=]]" },
        .{ .vim, "[[.a.]]" },
        .{ .vim, "[[:word:]]" },
        .{ .vim, "[\\d123]" },
        .{ .vim, "[\\u20ac]" },
        .{ .rust, "[a-z&&[^aeiou]]" },
        .{ .rust, "[a-z&&aeiou]" },
        .{ .rust, "[a-z--aeiou]" },
        .{ .rust, "[a--b]" },
        .{ .rust, "[a~~b]" },
        .{ .rust, "[a[bc]]" },
        .{ .rust, "[\\e]" },
        .{ .rust, "\\b{start}foo" },
        // F05: flags the matcher does not honour change what a pattern means,
        // so they are refused rather than ignored.
        .{ .rust, "(?m)^b$" },
        .{ .rust, "(?s)a.b" },
        .{ .rust, "(?x)a b" },
        .{ .rust, "(?U)a+" },
        .{ .rust, "(?R)^a$" },
        .{ .rust, "(?-u)\\w" },
        .{ .rust, "(?i-u)a" },
        .{ .rust, "(?--i)a" },
        // `i` holds for the whole pattern only: from its start, unscoped.
        .{ .rust, "a(?i)b" },
        .{ .rust, "(?i:a)b" },
        .{ .rust, "(?i)a(?-i)b" },
    }) |case| {
        try expect.failure(error.InvalidPattern, compile(gpa, case[1], case[0], null));
    }
}

test "repeating an empty group compiles at once, to what matches the empty text" {
    const cases = [_]struct { Dialect, []const u8 }{
        .{ .rust, "^a(){4000000000}b$" },
        .{ .rust, "^a(){4000000000}{4000000000}b$" },
        .{ .rust, "^a(){4000000000,}b$" },
        .{ .rust, "^a(c{0}){3,4000000000}b$" },
        .{ .vim, "^a%(){4000000000}{4000000000}b$" },
    };
    for (cases) |case| {
        try expectMatch(case[0], case[1], "ab", true);
        try expectMatch(case[0], case[1], "acb", false);
    }
    try expectMatch(.rust, "^a(){0,3}b$", "ab", true);
}

test "nesting past the limit is refused, in groups and in repetitions" {
    const gpa = std.testing.allocator;
    const deep = 100_000;
    const opens = try gpa.alloc(u8, deep);
    defer gpa.free(opens);
    @memset(opens, '(');
    try expect.failure(error.InvalidPattern, compile(gpa, opens, .rust, null));
    try expect.failure(error.InvalidPattern, compile(gpa, opens, .vim, null));
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.append(gpa, 'a');
    for (0..deep) |_| try text.appendSlice(gpa, "{1}");
    try expect.failure(error.InvalidPattern, compile(gpa, text.items, .rust, null));

    text.clearRetainingCapacity();
    try text.appendNTimes(gpa, '(', max_nesting);
    try text.append(gpa, 'a');
    try text.appendNTimes(gpa, ')', max_nesting);
    try expectMatch(.rust, text.items, "ba", true);
    // One after another they do not nest.
    text.clearRetainingCapacity();
    for (0..2 * max_nesting) |_| try text.appendSlice(gpa, "(a{1})");
    var p = try compile(gpa, text.items, .rust, null);
    p.deinit(gpa);
}

fn compileOnce(gpa: std.mem.Allocator, pattern: []const u8, dialect: Dialect) !void {
    var p = try compile(gpa, pattern, dialect, null);
    p.deinit(gpa);
}

test "compiling frees everything it took when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, compileOnce, .{ "(?i)^([a-z]|\\d+|x){2,3}\\s[^0-9é][\\W5]$", Dialect.rust });
}

test "find gives leftmost-first spans, and replaceAll replaces as the regex crate" {
    const gpa = std.testing.allocator;
    const f = try gpa.create(Finder);
    defer gpa.destroy(f);
    const cases = [_]struct { []const u8, []const u8, ?Finder.Span }{
        .{ "b+", "abbbc", .{ .start = 1, .end = 4 } },
        // Leftmost-first: the first alternative that matches, not the longest.
        .{ "a|ab", "ab", .{ .start = 0, .end = 1 } },
        .{ "ab|a", "ab", .{ .start = 0, .end = 2 } },
        .{ "^//\\s*", "//  doc", .{ .start = 0, .end = 4 } },
        .{ "x", "abc", null },
        .{ "c$", "abc", .{ .start = 2, .end = 3 } },
        .{ "é+", "a éé", .{ .start = 2, .end = 6 } },
    };
    for (cases) |c| {
        var p = try compile(gpa, c[0], .rust, null);
        defer p.deinit(gpa);
        try expect.equal(c[2], f.find(&p, c[1], 0));
    }
    const replaced = [_]struct { []const u8, []const u8, []const u8, []const u8 }{
        .{ "x*", "ab", "-", "-a-b-" },
        .{ "o", "hello world", "0", "hell0 w0rld" },
        // tags queries' strip! patterns.
        .{ "^[\\s\\*/]+|^[\\s\\*/]$", "/** Adds. */", "", "Adds. */" },
        .{ "^#\\s*", "# A comment", "", "A comment" },
        .{ "^\\(\\*+\\s*|\\s*\\*+\\)$", "(** OCaml doc *)", "", "OCaml doc" },
    };
    for (replaced) |c| {
        var p = try compile(gpa, c[0], .rust, null);
        defer p.deinit(gpa);
        var buffer: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        try f.replaceAll(&p, c[1], c[2], &w);
        try std.testing.expectEqualStrings(c[3], w.buffered());
    }
}
