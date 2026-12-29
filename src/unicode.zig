//! What `match?` patterns know beyond ASCII: the Unicode Character Database,
//! from xenoglyph's tables. Nothing here is linked into a program that does
//! not name `ts.unicode`.

const std = @import("std");
const expect = @import("shakedown").expect;
const xenoglyph = @import("xenoglyph");
const regex = @import("regex.zig");

const properties = xenoglyph.properties;

/// Every class and every letter's other cases as the `regex` crate has them,
/// for the `unicode` of a query's, tags', highlights' or layers' options.
pub const database: *const regex.Unicode = &.{
    // UTS #18's word characters.
    .word = properties.coreRanges(.alphabetic) ++
        properties.generalCategoryGroupRanges(.mark) ++
        properties.generalCategoryRanges(.decimal_number) ++
        properties.generalCategoryRanges(.connector_punctuation) ++
        properties.binaryRanges(.join_control),
    .digit = properties.generalCategoryRanges(.decimal_number),
    .space = properties.whiteSpaceRanges(),
    .property = property,
    .orbit = xenoglyph.case.simpleFoldOrbit,
    .nextFolding = xenoglyph.case.nextFolding,
};

/// `\p{...}` as the `regex` crate reads it. A name on its own is a property
/// that is so or not, then a general category, then a script. Names compare
/// without regard to case, spaces, hyphens, underscores and an `is` before them.
/// The one property of the crate's that is not here is `Age`.
fn property(name: []const u8, value: ?[]const u8) ?regex.Unicode.Property {
    const v = value orelse {
        if (properties.binaryNamed(name, .loose)) |b| return .{ .ranges = properties.binaryRanges(b) };
        if (category(name)) |found| return found;
        return .{ .ranges = properties.scriptRanges(properties.scriptNamed(name, .loose) orelse return null) };
    };
    return switch (properties.propertyNamed(name, .loose) orelse return null) {
        .general_category => category(v),
        .script => .{ .ranges = properties.scriptRanges(properties.scriptNamed(v, .loose) orelse return null) },
        .script_extensions => .{ .ranges = properties.scriptExtensionRanges(properties.scriptNamed(v, .loose) orelse return null) },
        .grapheme_cluster_break => .{ .ranges = properties.graphemeBreakRanges(properties.graphemeBreakNamed(v, .loose) orelse return null) },
        .word_break => .{ .ranges = properties.wordBreakRanges(properties.wordBreakNamed(v, .loose) orelse return null) },
        .sentence_break => .{ .ranges = properties.sentenceBreakRanges(properties.sentenceBreakNamed(v, .loose) orelse return null) },
        .binary => null,
    };
}

/// A general category, a group of them, or one of the three sets the crate
/// counts among them.
fn category(name: []const u8) ?regex.Unicode.Property {
    if (same(name, "any")) return .{ .ranges = &.{.{ 0, properties.max_code_point }} };
    if (same(name, "ascii")) return .{ .ranges = &.{.{ 0, 0x7f }} };
    if (same(name, "assigned")) return .{ .ranges = properties.generalCategoryRanges(.unassigned), .complement = true };
    return .{ .ranges = switch (properties.generalCategoryNamed(name, .loose) orelse return null) {
        .category => |one| properties.generalCategoryRanges(one),
        .group => |group| properties.generalCategoryGroupRanges(group),
    } };
}

/// `name` is `want`, which is in lower case, as names compare.
fn same(name: []const u8, want: []const u8) bool {
    var left = want;
    const bare = if (std.ascii.startsWithIgnoreCase(name, "is")) name[2..] else name;
    for (bare) |ch| switch (ch) {
        ' ', '-', '_' => {},
        else => {
            if (left.len == 0 or std.ascii.toLower(ch) != left[0]) return false;
            left = left[1..];
        },
    };
    return left.len == 0;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const Case = struct { []const u8, []const u8, bool };

fn expectMatches(dialect: regex.Dialect, cases: []const Case) !void {
    const gpa = std.testing.allocator;
    const m = try gpa.create(regex.Matcher);
    defer gpa.destroy(m);
    for (cases) |case| {
        const pattern, const text, const want = case;
        errdefer std.log.err("{t} /{s}/ on \"{s}\": expected {}", .{ dialect, pattern, text, want });
        var p = try regex.compile(gpa, pattern, dialect, database);
        defer p.deinit(gpa);
        try expect.equal(want, p.isMatch(text));
        m.start(&p);
        for (0..text.len) |i| m.feed(text[i..][0..1]);
        try expect.equal(want, m.finish());
    }
}

test "ignoring case takes every letter for its other cases, in both dialects" {
    try expectMatches(.rust, &.{
        .{ "(?i)^é$", "É", true },
        .{ "^é$", "É", false },
        .{ "(?i)^straße$", "STRAẞE", true },
        // One letter for one: `ß` is not `ss`.
        .{ "(?i)^ß$", "ss", false },
        .{ "(?i)^[α-ω]+$", "ΣΥΣΤΗΜΑ", true },
        .{ "(?i)^σ$", "ς", true },
        .{ "(?i)^ς$", "Σ", true },
        // KELVIN SIGN and LATIN SMALL LETTER LONG S.
        .{ "(?i)^k$", "\u{212a}", true },
        .{ "(?i)^[^k]$", "\u{212a}", false },
        .{ "(?i)^[r-t]$", "\u{17f}", true },
        .{ "(?i)^\u{17f}$", "S", true },
        .{ "(?i)^\\p{Lu}+$", "aÉé", true },
        .{ "(?i)^\\P{Lu}$", "é", false },
        .{ "^\\p{Lu}$", "é", false },
        .{ "(?i)^λ1$", "Λ1", true },
        .{ "(?i)^漢$", "漢", true },
    });
    try expectMatches(.vim, &.{
        .{ "\\c^é$", "É", true },
        .{ "^é$", "É", false },
        .{ "\\c^[α-ω]+$", "ΣΥΣΤΗΜΑ", true },
        .{ "\\c^k$", "\u{212a}", true },
        // A class that is ASCII's stays so.
        .{ "\\c^\\w$", "\u{212a}", false },
        .{ "\\c^\\l$", "K", true },
        .{ "\\c^\\L$", "\u{212a}", true },
    });
}

test "`\\w`, `\\d`, `\\s` and word edges are Unicode's in the crate's syntax, and ASCII's in Vim's but for the edges" {
    try expectMatches(.rust, &.{
        // A letter of each kind, a mark, a joiner, an undertie, a digit.
        .{ "^\\w+$", "aé漢λ\u{301}\u{200d}\u{203f}\u{663}ª", true },
        .{ "^\\w$", "\u{2019}", false },
        .{ "^\\w$", "²", false },
        .{ "^\\W$", "é", false },
        .{ "^[\\W]$", "é", false },
        .{ "^[^\\W]$", "é", true },
        .{ "^[\\w.]+$", "é.b", true },
        .{ "^\\d$", "\u{663}", true },
        .{ "^\\d$", "²", false },
        .{ "^\\D$", "\u{663}", false },
        .{ "^\\s+$", "\u{a0}\u{2003}\u{3000}\u{85}\n", true },
        .{ "^\\s$", "\u{200b}", false },
        .{ "\\bcole\\b", "école", false },
        .{ "\\bcole\\b", "« cole »", true },
        .{ "\\Bcole", "école", true },
        .{ "\\<école\\>", "l'école.", true },
        // Between brackets and colons, ASCII's.
        .{ "^[[:alpha:]]$", "é", false },
        .{ "^[[:^alpha:]]$", "é", true },
    });
    try expectMatches(.vim, &.{
        .{ "^\\w$", "é", false },
        .{ "^\\d$", "\u{663}", false },
        .{ "^\\s$", "\u{a0}", false },
        .{ "<cole>", "école", false },
        .{ "<école>", "l'école.", true },
    });
}

test "`\\p{...}` names a property as the regex crate reads it" {
    try expectMatches(.rust, &.{
        .{ "^\\pL\\PL$", "é1", true },
        .{ "^\\p{L}[\\p{Nd}_]\\P{L}$", "a_-", true },
        .{ "^\\p{Uppercase_Letter}$", "É", true },
        .{ "^\\p{uppercase letter}$", "É", true },
        .{ "^\\p{gc=Lu}$", "É", true },
        .{ "^\\p{General_Category:Lu}$", "é", false },
        .{ "^\\p{gc!=Lu}$", "é", true },
        .{ "^\\P{gc!=Lu}$", "é", false },
        .{ "^\\p{Alphabetic}$", "漢", true },
        .{ "^\\p{XID_Start}\\p{XID_Continue}*$", "é1", true },
        .{ "^\\p{Greek}+$", "λόγος", true },
        .{ "^\\p{Greek}$", "a", false },
        .{ "^\\p{sc=Grek}$", "λ", true },
        .{ "^\\p{IsGreek}$", "λ", true },
        // `sc` alone is the currency symbols, `lc` the letters with case, `cf` the formats.
        .{ "^\\p{sc}$", "€", true },
        .{ "^\\p{lc}$", "漢", false },
        .{ "^\\p{cf}$", "\u{200d}", true },
        // DEVANAGARI DANDA is common to many scripts, Devanagari one of them.
        .{ "^\\p{Devanagari}$", "\u{964}", false },
        .{ "^\\p{scx=Deva}$", "\u{964}", true },
        .{ "^\\p{Any}\\p{ASCII}\\p{Assigned}$", "\u{378}aé", true },
        .{ "^\\p{ASCII}$", "é", false },
        .{ "^\\p{IsAny}\\p{is ascii}\\P{Is_Assigned}$", "éa\u{378}", true },
        .{ "^\\p{gc=IsASCII}$", "é", false },
        .{ "^\\p{Assigned}$", "\u{378}", false },
        .{ "^\\P{Assigned}$", "\u{378}", true },
        .{ "^[^\\P{Greek}λ]$", "ω", true },
        .{ "^[^\\P{Greek}λ]$", "λ", false },
        .{ "^\\p{Emoji_Presentation}$", "😀", true },
    });
    const gpa = std.testing.allocator;
    for ([_][]const u8{
        "\\p",          "\\p{",          "\\p{}",      "\\p{Greek",           "\\p1",
        "\\p{Klingon}", "\\p{gc=Greek}", "\\p{sc=Lu}", "\\p{Alphabetic=Yes}", "\\p{=Lu}",
        "\\p{gc=}",     "\\p{gc!Lu}",    "[a-\\p{L}]", "\\p{L",               "\\p{General_Category}",
        "\\p{\xff}",    "\\p{Script}",   "[\\p]",      "\\p{Age=6.0}",
    }) |pattern| {
        expect.failure(error.InvalidPattern, regex.compile(gpa, pattern, .rust, database)) catch |err| {
            std.log.err("/{s}/ is not refused", .{pattern});
            return err;
        };
    }
    // Vim has no such class.
    try expect.failure(error.InvalidPattern, regex.compile(gpa, "\\p{L}", .vim, database));
}

test "a class is linear in what it names: named again it is not read again, and too much is refused" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..1000) |_| try text.appendSlice(gpa, "\\w\\W");
    var p = try regex.compile(gpa, text.items, .rust, database);
    defer p.deinit(gpa);
    try expect.equal(2, p.classes.len);
    // Classes that differ each hold their ranges, up to the limit.
    text.clearRetainingCapacity();
    for (0..1000) |i| {
        try text.appendSlice(gpa, "[\\w");
        var utf8: [4]u8 = undefined;
        // Private use: no word's, so each class is another.
        const n = std.unicode.utf8Encode(@intCast(0xe000 + 2 * i), &utf8) catch return error.TestUnexpectedResult;
        try text.appendSlice(gpa, utf8[0..n]);
        try text.append(gpa, ']');
    }
    try expect.failure(error.InvalidPattern, regex.compile(gpa, text.items, .rust, database));
}

fn compileOnce(gpa: std.mem.Allocator, pattern: []const u8) !void {
    var p = try regex.compile(gpa, pattern, .rust, database);
    p.deinit(gpa);
}

test "compiling with Unicode frees everything it took when memory runs out" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, compileOnce, .{"(?i)\\bé[^\\p{Greek}\\W]+\\d{2}\\P{Lu}[k-m]"});
}

test "every character is matched as the tables have it" {
    const gpa = std.testing.allocator;
    var p = try regex.compile(gpa, "^(?:\\p{Lu}|\\d)$", .rust, database);
    defer p.deinit(gpa);
    // Every range's ends, and the characters beside them.
    for ([_]properties.GeneralCategory{ .uppercase_letter, .decimal_number, .surrogate }) |gc| {
        for (properties.generalCategoryRanges(gc)) |r| for ([_]u21{ r[0] -| 1, r[0], r[1], @min(r[1] + 1, properties.max_code_point) }) |cp| {
            // Text has no surrogates.
            if (cp >= 0xd800 and cp <= 0xdfff) continue;
            var utf8: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &utf8) catch return error.TestUnexpectedResult;
            const has = properties.generalCategory(cp);
            try expect.equal(has == .uppercase_letter or has == .decimal_number, p.isMatch(utf8[0..n]));
        };
    }
}
