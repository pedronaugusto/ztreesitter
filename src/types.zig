//! Value types shared by the API: positions, ranges, edits and text input.

const std = @import("std");
const c = @import("c.zig");
const seam = @import("seam.zig");

/// A row and a column, both zero-based. The column counts bytes.
pub const Point = extern struct {
    row: u32 = 0,
    column: u32 = 0,

    pub fn order(a: Point, b: Point) std.math.Order {
        if (a.row != b.row) return std.math.order(a.row, b.row);
        return std.math.order(a.column, b.column);
    }

    comptime {
        std.debug.assert(@sizeOf(Point) == @sizeOf(c.Point));
    }
};

/// Where text is read from: a byte, and its point.
pub const Position = struct {
    byte: u32 = 0,
    point: Point = .{},

    /// Move the position with an edit of the text, as `Tree.edit` moves a
    /// tree: past what was replaced, or at its end, it goes with the text after
    /// it, and inside it to the end of what replaced it. Before it, and at its
    /// start, it stays. An insertion replaces nothing, so a position where one
    /// is made is at the end of what it replaced: it goes past the insertion.
    pub fn edit(p: *Position, e: *const InputEdit) void {
        // Point and InputEdit have the runtime's layouts, asserted below.
        c.ts_point_edit(seam.as(*c.Point, &p.point), &p.byte, seam.as(*const c.InputEdit, e));
    }

    /// The position past `bytes`, the text that starts here in `encoding`
    /// and ends between code units, or in a custom encoding between characters.
    pub fn after(p: Position, bytes: []const u8, enc: Encoding) Position {
        var point = p.point;
        switch (enc) {
            .utf8 => if (std.mem.findScalarLast(u8, bytes, '\n')) |last| {
                point.row += @intCast(std.mem.countScalar(u8, bytes, '\n'));
                point.column = @intCast(bytes.len - last - 1);
            } else {
                point.column += @intCast(bytes.len);
            },
            .utf16le, .utf16be => {
                const newline: [2]u8 = if (enc == .utf16le) .{ '\n', 0 } else .{ 0, '\n' };
                var at: usize = 0;
                while (at + 2 <= bytes.len) : (at += 2) {
                    point.column += 2;
                    if (std.mem.eql(u8, bytes[at..][0..2], &newline)) point = .{ .row = point.row + 1 };
                }
                point.column += @intCast(bytes.len - at);
            },
            .custom => {
                var at: usize = 0;
                while (at < bytes.len) {
                    const ch = enc.next(bytes[at..]);
                    at += ch.len;
                    if (ch.code_point == '\n') point = .{ .row = point.row + 1 } else point.column += ch.len;
                }
            },
        }
        return .{ .byte = p.byte + @as(u32, @intCast(bytes.len)), .point = point };
    }
};

/// A span of text in both byte offsets and points. Same layout as `TSRange`.
pub const Range = extern struct {
    start_point: Point = .{},
    end_point: Point = .{},
    start_byte: u32 = 0,
    end_byte: u32 = 0,

    /// A range covering every byte, for callers that address by byte only.
    pub const everything: Range = .{
        .end_point = .{ .row = std.math.maxInt(u32), .column = std.math.maxInt(u32) },
        .end_byte = std.math.maxInt(u32),
    };

    /// Where the range starts.
    pub fn start(r: Range) Position {
        return .{ .byte = r.start_byte, .point = r.start_point };
    }

    /// Move the range with an edit of the text, as `Tree.edit` moves the
    /// ranges a tree was parsed over: each end past what was replaced goes with
    /// its text, and one inside it to where the edit starts. A range that ends
    /// where the replaced text did takes in what replaced it, and one that ends
    /// at the largest `u32` still does. So an insertion where a range starts is
    /// before it, and one where it ends is in it.
    pub fn edit(r: *Range, e: *const InputEdit) void {
        // Range and InputEdit have the runtime's layouts, asserted here and below.
        c.ts_range_edit(seam.as(*c.Range, r), seam.as(*const c.InputEdit, e));
    }

    comptime {
        std.debug.assert(@sizeOf(Range) == @sizeOf(c.Range));
        std.debug.assert(@offsetOf(Range, "start_byte") == @offsetOf(c.Range, "start_byte"));
    }
};

/// One edit to a text a tree was parsed from: the bytes from `start_byte`
/// to `old_end_byte` were replaced by bytes ending at `new_end_byte`.
pub const InputEdit = extern struct {
    start_byte: u32,
    old_end_byte: u32,
    new_end_byte: u32,
    start_point: Point,
    old_end_point: Point,
    new_end_point: Point,

    comptime {
        std.debug.assert(@sizeOf(InputEdit) == @sizeOf(c.InputEdit));
    }
};

/// One character of a text, and how many bytes it takes there.
pub const Character = struct {
    code_point: u21,
    len: u3,

    /// The character in UTF-8, written to `out`; U+FFFD for a surrogate or past
    /// U+10FFFF, which `Encoding.next` never gives.
    pub fn utf8(ch: Character, out: *[4]u8) []const u8 {
        const len = std.unicode.utf8Encode(ch.code_point, out) catch |err| switch (err) {
            error.Utf8CannotEncodeSurrogateHalf, error.CodepointTooLarge => return "\u{fffd}",
        };
        return out[0..len];
    }
};

/// How a text's bytes are read. Every offset is in bytes, whichever it is.
pub const Encoding = union(enum) {
    utf8,
    utf16le,
    utf16be,
    /// Any other, from `Encoding.of`.
    custom: *const Custom,

    /// No character takes more bytes, in any encoding.
    pub const max_len = 4;

    /// An encoding of the caller's, as the package and the runtime each call it.
    pub const Custom = struct {
        /// The bytes of one code unit, which is what is skipped where they are no
        /// character, and what `offset!` counts.
        unit: u3,
        decode: *const fn (bytes: []const u8) ?Character,
        /// `decode`, for the runtime's C.
        runtime_decode: c.DecodeFunction,
    };

    /// An encoding of code units of `unit` bytes: 1, 2 or 4. `decode` reads the
    /// character that `bytes`, at least one, start with, or gives null where
    /// they do not start with one, or not with all of it. It has four bytes to look at wherever
    /// the text has, and is asked for any place in it more than once, so its
    /// answer depends on them alone.
    ///
    /// It is called from the runtime's C while a text is parsed. An answer that
    /// takes no bytes, more than it was given, or more than four, or that is a surrogate or
    /// past U+10FFFF, counts as null.
    ///
    /// A grammar knows characters by their code points, and a text's
    /// line ends are U+000A.
    pub fn of(comptime unit: u3, comptime decode: fn (bytes: []const u8) ?Character) Encoding {
        if (unit != 1 and unit != 2 and unit != 4) @compileError("Encoding.of: a code unit is 1, 2 or 4 bytes");
        const Border = struct {
            const encoding: Encoding = .{ .custom = &custom };
            const custom: Custom = .{ .unit = unit, .decode = decode, .runtime_decode = fromC };

            /// The character `string` starts with, or -1, and its bytes.
            ///
            /// After -1 near the end of a piece the lexer reads the text again
            /// from there and asks a second time, `code_point` still the -1
            /// it was given (ts_lexer__get_lookahead). After -1 for good it skips
            /// one byte, as in UTF-8. In wider units that would leave it inside
            /// one, so there what is no character is U+FFFD, a unit long.
            fn fromC(string: ?[*]const u8, length: u32, code_point: *i32) callconv(.c) u32 {
                const bytes = seam.slice(u8, string, length);
                const asked_again = code_point.* == -1;
                if (encoding.read(bytes)) |ch| {
                    code_point.* = ch.code_point;
                    return ch.len;
                }
                code_point.* = -1;
                if (unit == 1 or bytes.len == 0) return @min(length, 1);
                if (bytes.len < max_len and !asked_again) return unit;
                code_point.* = 0xfffd;
                return @min(length, unit);
            }
        };
        return Border.encoding;
    }

    /// The bytes of one code unit.
    pub fn unitLen(e: Encoding) u3 {
        return switch (e) {
            .utf8 => 1,
            .utf16le, .utf16be => 2,
            .custom => |custom| custom.unit,
        };
    }

    /// The character `bytes` start with, or null where they start with none, or
    /// not with all of it.
    pub fn read(e: Encoding, bytes: []const u8) ?Character {
        if (bytes.len == 0) return null;
        const ch: Character = switch (e) {
            .utf8 => utf8Character(bytes),
            .utf16le => utf16Character(bytes, .little),
            .utf16be => utf16Character(bytes, .big),
            .custom => |custom| custom.decode(bytes),
        } orelse return null;
        if (ch.len == 0 or ch.len > @min(bytes.len, max_len)) return null;
        return if (std.unicode.utf8ValidCodepoint(ch.code_point)) ch else null;
    }

    /// The character `bytes`, at least one, start with: U+FFFD, a code unit
    /// long, where they start with none.
    pub fn next(e: Encoding, bytes: []const u8) Character {
        return e.read(bytes) orelse .{ .code_point = 0xfffd, .len = @intCast(@min(e.unitLen(), bytes.len)) };
    }

    /// How many of `bytes` are characters that are whole whatever comes after
    /// them. Not none, of `max_len` bytes or more.
    pub fn whole(e: Encoding, bytes: []const u8) usize {
        var at: usize = 0;
        while (bytes.len - at >= max_len) at += e.next(bytes[at..]).len;
        return at;
    }

    pub fn toC(e: Encoding) c.InputEncoding {
        return switch (e) {
            .utf8 => .UTF8,
            .utf16le => .UTF16LE,
            .utf16be => .UTF16BE,
            .custom => .Custom,
        };
    }
};

fn utf8Character(bytes: []const u8) ?Character {
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return null;
    if (len > bytes.len) return null;
    return .{ .len = len, .code_point = switch (len) {
        1 => bytes[0],
        2 => std.unicode.utf8Decode2(bytes[0..2].*) catch return null,
        3 => std.unicode.utf8Decode3(bytes[0..3].*) catch return null,
        4 => std.unicode.utf8Decode4(bytes[0..4].*) catch return null,
        else => return null,
    } };
}

/// Half a surrogate pair is no character.
fn utf16Character(bytes: []const u8, endian: std.lang.Endian) ?Character {
    if (bytes.len < 2) return null;
    const first = std.mem.readInt(u16, bytes[0..2], endian);
    if (!std.unicode.utf16IsHighSurrogate(first)) return .{ .code_point = first, .len = 2 };
    if (bytes.len < 4) return null;
    const second = std.mem.readInt(u16, bytes[2..4], endian);
    if (!std.unicode.utf16IsLowSurrogate(second)) return null;
    return .{ .code_point = 0x10000 + ((@as(u21, first) - 0xd800) << 10) + (second - 0xdc00), .len = 4 };
}

/// The text a tree is parsed from, and that predicates and tags read node
/// text from. The caller owns it; nothing here copies a document.
pub const Input = union(enum) {
    /// The whole text, contiguous.
    slice: []const u8,
    /// Text in chunks: a rope, a gap buffer, a file read on demand.
    reader: *const Reader,

    /// Embedded in the caller's own state, which `read` finds from the
    /// pointer it is given with `@fieldParentPtr`.
    pub const Reader = struct {
        /// The bytes starting at `byte`, as many as are contiguous there; an
        /// empty slice at or past the end. `point` is the position of `byte`
        /// and may be ignored. The slice must stay valid until the next call,
        /// and may start at any address, in UTF-16 too.
        /// A slice must not end inside a character: the lexer reads each
        /// character whole from the slice it starts in, and reads a split
        /// one as invalid. A UTF-16 pair cut in two, or a custom encoding's
        /// character, it asks for once more, from its start.
        read: *const fn (reader: *const Reader, byte: u32, point: Point) []const u8,
        encoding: Encoding = .utf8,
    };

    pub fn encoding(input: Input) Encoding {
        return switch (input) {
            .slice => .utf8,
            .reader => |r| r.encoding,
        };
    }

    /// Copy the bytes from `start` to the byte `end` into `buffer`,
    /// returning those that fit.
    pub fn copy(input: Input, start: Position, end: u32, buffer: []u8) []u8 {
        switch (input) {
            .slice => |s| {
                const lo = @min(start.byte, s.len);
                const hi = @min(end, s.len);
                const n = @min(hi - lo, buffer.len);
                @memcpy(buffer[0..n], s[lo..][0..n]);
                return buffer[0..n];
            },
            .reader => |r| {
                var filled: usize = 0;
                var at = start;
                while (at.byte < end and filled < buffer.len) {
                    const chunk = r.read(r, at.byte, at.point);
                    if (chunk.len == 0) break;
                    const n = @min(chunk.len, end - at.byte, buffer.len - filled);
                    @memcpy(buffer[filled..][0..n], chunk[0..n]);
                    filled += n;
                    at = at.after(chunk[0..n], r.encoding);
                }
                return buffer[0..filled];
            },
        }
    }

    /// Visit the bytes from `start` to the byte `end` chunk by chunk, without
    /// copying. `visit` returns false to stop.
    pub fn chunks(input: Input, start: Position, end: u32, context: anytype, comptime visit: fn (@TypeOf(context), []const u8) bool) void {
        switch (input) {
            .slice => |s| {
                const lo = @min(start.byte, s.len);
                const hi = @min(end, s.len);
                _ = visit(context, s[lo..hi]);
            },
            .reader => |r| {
                var at = start;
                while (at.byte < end) {
                    const chunk = r.read(r, at.byte, at.point);
                    if (chunk.len == 0) return;
                    const n = @min(chunk.len, end - at.byte);
                    if (!visit(context, chunk[0..n])) return;
                    at = at.after(chunk[0..n], r.encoding);
                }
            },
        }
    }
};

test "Input copies from a slice and from a reader alike" {
    const text = "hello, world";
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("world", (Input{ .slice = text }).copy(.{ .byte = 7 }, 12, &buf));

    const Pieces = struct {
        fn read(_: *const Input.Reader, byte: u32, _: Point) []const u8 {
            // Three-byte chunks.
            if (byte >= text.len) return "";
            return text[byte..@min(text.len, (byte / 3 + 1) * 3)];
        }
    };
    const pieces: Input.Reader = .{ .read = Pieces.read };
    const reader: Input = .{ .reader = &pieces };
    try std.testing.expectEqualStrings("lo, wor", reader.copy(.{ .byte = 3 }, 10, &buf));
    try std.testing.expectEqualStrings("lo,", reader.copy(.{ .byte = 3 }, 10, buf[0..3]));
}

test "a reader is given each byte's point, across lines and in UTF-16" {
    const text = "ab\n\ncd\u{10a}e\nf";
    var units: [16]u16 = undefined;
    const n = try std.unicode.utf8ToUtf16Le(&units, text);
    // utf8ToUtf16Le stores each unit little-endian: these bytes are UTF-16LE.
    const wide = std.mem.sliceAsBytes(units[0..n]);
    const Lines = struct {
        reader: Input.Reader,
        text: []const u8,
        /// The first position read that is not where `byte` is.
        wrong: *?Position,

        /// Two code units at a time.
        fn read(reader: *const Input.Reader, byte: u32, point: Point) []const u8 {
            const self: *const @This() = @fieldParentPtr("reader", reader);
            const unit: usize = if (reader.encoding == .utf8) 1 else 2;
            var want: Point = .{};
            var at: usize = 0;
            while (at < byte) : (at += unit) {
                want.column += @intCast(unit);
                // U+010A's low byte is a newline's, but it is none.
                if (self.text[at] == '\n' and (unit == 1 or self.text[at + 1] == 0)) want = .{ .row = want.row + 1 };
            }
            if (want.order(point) != .eq and self.wrong.* == null) self.wrong.* = .{ .byte = byte, .point = point };
            return self.text[@min(byte, self.text.len)..@min(self.text.len, byte + 2 * unit)];
        }
    };
    for ([_]struct { []const u8, Encoding, Position }{
        .{ text, .utf8, .{ .byte = 1, .point = .{ .column = 1 } } },
        .{ wide, .utf16le, .{ .byte = 2, .point = .{ .column = 2 } } },
    }) |form| {
        var wrong: ?Position = null;
        const lines: Lines = .{ .reader = .{ .read = Lines.read, .encoding = form[1] }, .text = form[0], .wrong = &wrong };
        const input: Input = .{ .reader = &lines.reader };
        const end: u32 = @intCast(form[0].len);
        var buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings(form[0][form[2].byte..], input.copy(form[2], end, &buf));
        var seen: usize = 0;
        input.chunks(form[2], end, &seen, struct {
            fn visit(count: *usize, chunk: []const u8) bool {
                count.* += chunk.len;
                return true;
            }
        }.visit);
        try std.testing.expect(seen == end - form[2].byte);
        try std.testing.expect(wrong == null);
    }
}

test "a position and a range move with an edit" {
    // `b\nc` of `ab\ncdef` replaced by `XY`.
    const e: InputEdit = .{
        .start_byte = 1,
        .old_end_byte = 4,
        .new_end_byte = 3,
        .start_point = .{ .column = 1 },
        .old_end_point = .{ .row = 1, .column = 1 },
        .new_end_point = .{ .column = 3 },
    };
    const start: Position = .{ .byte = 1, .point = .{ .column = 1 } };
    const inside: Position = .{ .byte = 2, .point = .{ .column = 2 } };
    const end: Position = .{ .byte = 4, .point = .{ .row = 1, .column = 1 } };
    const past: Position = .{ .byte = 6, .point = .{ .row = 1, .column = 3 } };
    const new_end: Position = .{ .byte = 3, .point = .{ .column = 3 } };
    const new_past: Position = .{ .byte = 5, .point = .{ .column = 5 } };
    for ([_][2]Position{ .{ .{}, .{} }, .{ start, start }, .{ inside, new_end }, .{ end, new_end }, .{ past, new_past } }) |case| {
        var p = case[0];
        p.edit(&e);
        try std.testing.expectEqual(case[1], p);
    }
    for ([_][4]Position{
        .{ .{}, start, .{}, start },
        .{ .{}, inside, .{}, start },
        .{ start, end, start, new_end },
        .{ inside, past, start, new_past },
        .{ end, past, new_end, new_past },
    }) |case| {
        var r: Range = .{ .start_byte = case[0].byte, .start_point = case[0].point, .end_byte = case[1].byte, .end_point = case[1].point };
        r.edit(&e);
        const want: Range = .{ .start_byte = case[2].byte, .start_point = case[2].point, .end_byte = case[3].byte, .end_point = case[3].point };
        try std.testing.expectEqual(want, r);
    }
    // Two characters inserted before the `b`: a position there is past them, a
    // range that starts there is after them, and one that ends there has them.
    const insertion: InputEdit = .{
        .start_byte = 1,
        .old_end_byte = 1,
        .new_end_byte = 3,
        .start_point = .{ .column = 1 },
        .old_end_point = .{ .column = 1 },
        .new_end_point = .{ .column = 3 },
    };
    var there = start;
    there.edit(&insertion);
    try std.testing.expectEqual(new_end, there);
    var after: Range = .{ .start_byte = 1, .start_point = .{ .column = 1 }, .end_byte = 2, .end_point = .{ .column = 2 } };
    after.edit(&insertion);
    try std.testing.expectEqual(Range{ .start_byte = 3, .start_point = .{ .column = 3 }, .end_byte = 4, .end_point = .{ .column = 4 } }, after);
    var before: Range = .{ .end_byte = 1, .end_point = .{ .column = 1 } };
    before.edit(&insertion);
    try std.testing.expectEqual(Range{ .end_byte = 3, .end_point = .{ .column = 3 } }, before);
    var everything: Range = .everything;
    everything.edit(&e);
    try std.testing.expectEqual(Range.everything, everything);
}

/// What an encoding of the caller's looks like: UTF-32, little-endian.
fn utf32Character(bytes: []const u8) ?Character {
    if (bytes.len < 4) return null;
    return .{ .code_point = std.math.cast(u21, std.mem.readInt(u32, bytes[0..4], .little)) orelse return null, .len = 4 };
}

/// GBK's shape without its table: a byte below 0x80, or one above and the next.
fn doubleByteCharacter(bytes: []const u8) ?Character {
    if (bytes[0] < 0x80) return .{ .code_point = bytes[0], .len = 1 };
    if (bytes.len < 2 or bytes[1] < 0x40) return null;
    return .{ .code_point = 0x4e00 + (@as(u21, bytes[0] - 0x80) << 8) + bytes[1], .len = 2 };
}

test "every encoding gives the characters its bytes hold, and U+FFFD for the rest" {
    const utf32: Encoding = .of(4, utf32Character);
    const double: Encoding = .of(1, doubleByteCharacter);
    const cases = [_]struct { Encoding, []const u8, []const Character }{
        .{ .utf8, "a\u{e9}\u{20ac}\u{1f600}", &.{ .{ .code_point = 'a', .len = 1 }, .{ .code_point = 0xe9, .len = 2 }, .{ .code_point = 0x20ac, .len = 3 }, .{ .code_point = 0x1f600, .len = 4 } } },
        .{ .utf8, "\xe9a\xe2\x82", &.{ .{ .code_point = 0xfffd, .len = 1 }, .{ .code_point = 'a', .len = 1 }, .{ .code_point = 0xfffd, .len = 1 }, .{ .code_point = 0xfffd, .len = 1 } } },
        .{ .utf16le, "a\x00\x3d\xd8\x00\xde\x3d\xd8b\x00\x00\xde", &.{ .{ .code_point = 'a', .len = 2 }, .{ .code_point = 0x1f600, .len = 4 }, .{ .code_point = 0xfffd, .len = 2 }, .{ .code_point = 'b', .len = 2 }, .{ .code_point = 0xfffd, .len = 2 } } },
        .{ .utf16be, "\x00a\xd8\x3d\xde\x00\xd8", &.{ .{ .code_point = 'a', .len = 2 }, .{ .code_point = 0x1f600, .len = 4 }, .{ .code_point = 0xfffd, .len = 1 } } },
        .{ utf32, "a\x00\x00\x00\x00\xf6\x01\x00\x00\xd8\x00\x00\xff\xff\xff\xff\n\x00", &.{ .{ .code_point = 'a', .len = 4 }, .{ .code_point = 0x1f600, .len = 4 }, .{ .code_point = 0xfffd, .len = 4 }, .{ .code_point = 0xfffd, .len = 4 }, .{ .code_point = 0xfffd, .len = 2 } } },
        .{ double, "a\x81\x41\x81\n\x82", &.{ .{ .code_point = 'a', .len = 1 }, .{ .code_point = 0x4f41, .len = 2 }, .{ .code_point = 0xfffd, .len = 1 }, .{ .code_point = '\n', .len = 1 }, .{ .code_point = 0xfffd, .len = 1 } } },
    };
    for (cases) |case| {
        const e, const bytes, const want = case;
        var at: usize = 0;
        for (want) |ch| {
            try std.testing.expectEqual(ch, e.next(bytes[at..]));
            at += ch.len;
        }
        try std.testing.expectEqual(bytes.len, at);
        const whole = e.whole(bytes);
        try std.testing.expect(whole <= bytes.len and bytes.len - whole < Encoding.max_len);
    }
    // A line's end, and the column in bytes after it.
    const start: Position = .{ .byte = 3, .point = .{ .row = 1, .column = 3 } };
    try std.testing.expectEqual(Position{ .byte = 9, .point = .{ .row = 2, .column = 1 } }, start.after("a\x81\x41\x81\n\x82", double));
    // U+0A0A and U+000A: one line's end.
    try std.testing.expectEqual(Position{ .byte = 11, .point = .{ .row = 2 } }, start.after("\x0a\x0a\x00\x00\x0a\x00\x00\x00", utf32));
}

test "a custom encoding's wrong answers are no characters" {
    const Wrong = struct {
        fn decode(bytes: []const u8) ?Character {
            return switch (bytes[0]) {
                0 => .{ .code_point = 'a', .len = 0 },
                1 => .{ .code_point = 'a', .len = 5 },
                2 => .{ .code_point = 'a', .len = 4 },
                3 => .{ .code_point = 0xd800, .len = 1 },
                4 => .{ .code_point = 0x110000, .len = 1 },
                5 => null,
                else => .{ .code_point = bytes[0], .len = 1 },
            };
        }
    };
    const wrong: Encoding = .of(1, Wrong.decode);
    const wide: Encoding = .of(2, Wrong.decode);
    for (0..6) |first| {
        // Two bytes, so that four are more than there are.
        const bytes = [2]u8{ @intCast(first), 'b' };
        try std.testing.expectEqual(null, wrong.read(&bytes));
        try std.testing.expectEqual(Character{ .code_point = 0xfffd, .len = 1 }, wrong.next(&bytes));
        // The runtime skips a byte after -1, and takes a unit of two whole when it asks again.
        var code_point: i32 = 0;
        _ = wrong.custom.runtime_decode.?(&bytes, 2, &code_point);
        try std.testing.expectEqual(-1, code_point);
        code_point = 0;
        _ = wide.custom.runtime_decode.?(&bytes, 2, &code_point);
        try std.testing.expectEqual(-1, code_point);
        try std.testing.expectEqual(2, wide.custom.runtime_decode.?(&bytes, 2, &code_point));
        try std.testing.expectEqual(0xfffd, code_point);
    }
    var code_point: i32 = 0;
    try std.testing.expectEqual(1, wrong.custom.runtime_decode.?("z", 1, &code_point));
    try std.testing.expectEqual('z', code_point);
}
