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
    /// tree: past what was replaced it goes with the text it is in, and inside
    /// it to the end of what replaced it. Before it, and at its start, it stays.
    pub fn edit(p: *Position, e: *const InputEdit) void {
        // Point and InputEdit have the runtime's layouts, asserted below.
        c.ts_point_edit(seam.as(*c.Point, &p.point), &p.byte, seam.as(*const c.InputEdit, e));
    }

    /// The position past `bytes`, the text that starts here in `encoding`
    /// and ends between code units.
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
    /// at the largest `u32` still does.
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

/// How a text's bytes are read. Every offset is in bytes, whichever it is.
pub const Encoding = enum {
    utf8,
    utf16le,
    utf16be,

    pub fn toC(e: Encoding) c.InputEncoding {
        return switch (e) {
            .utf8 => .UTF8,
            .utf16le => .UTF16LE,
            .utf16be => .UTF16BE,
        };
    }
};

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
        /// one as invalid. A UTF-16 pair cut in two it asks for once more,
        /// from the pair's start.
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
    var everything: Range = .everything;
    everything.edit(&e);
    try std.testing.expectEqual(Range.everything, everything);
}
