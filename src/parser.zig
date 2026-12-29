//! A parser: text in, tree out.

const std = @import("std");
const c = @import("c.zig");
const seam = @import("seam.zig");
const os = @import("os.zig");
const types = @import("types.zig");
const tree = @import("tree.zig");
const language_mod = @import("language.zig");

/// How long a parse may take.
pub const ParseOptions = struct {
    /// Stop with `error.Paused` once this time has passed. Calling `parse`
    /// again with the same input and old tree resumes where it stopped.
    deadline: ?std.Io.Clock.Timestamp = null,
};

/// What a parser tells of its work while it parses: each token it reads, each
/// step it takes. For who writes a grammar, or asks why a text parses as it
/// does. A caller embeds it beside what it needs, and finds that with
/// `@fieldParentPtr`.
pub const Logger = struct {
    /// Called from the runtime's C in the middle of a parse, so it can neither
    /// fail nor use the parser. `message` is one line without its end, read
    /// before the function returns.
    log: *const fn (logger: *Logger, kind: Kind, message: []const u8) void,

    pub const Kind = enum {
        /// The parser: a token shifted, a rule reduced, an error recovered from.
        parse,
        /// The lexer: a character consumed or skipped.
        lex,
    };

    /// TREE_SITTER_SERIALIZATION_BUFFER_SIZE: the buffer the runtime writes a
    /// message in, which a symbol's name long enough fills without its NUL.
    const buffer_size = 1024;

    fn receive(payload: ?*anyopaque, kind: c.LogType, buffer: [*:0]const u8) callconv(.c) void {
        const logger: *Logger = @ptrCast(@alignCast(payload.?)); // the runtime hands back the payload it was given: the Logger `setLogger` installed
        const held = seam.slice(u8, buffer, buffer_size);
        logger.log(logger, switch (kind) {
            .Parse => .parse,
            .Lex => .lex,
        }, held[0 .. std.mem.findScalar(u8, held, 0) orelse held.len]);
    }
};

/// A parser. One thread at a time; reusable across texts and languages.
pub const Parser = struct {
    raw: *c.Parser,

    pub fn init() Parser {
        return .{ .raw = c.ts_parser_new() orelse unreachable }; // the runtime aborts rather than return NULL
    }

    pub fn deinit(p: *Parser) void {
        p.setLogger(null);
        // The runtime leaves a graph's file open.
        if (os.has_descriptors) p.stopDotGraphs();
        c.ts_parser_delete(p.raw);
        p.* = undefined;
    }

    pub const LanguageError = error{IncompatibleVersion};

    /// Set the language. Fails when the grammar's ABI version is outside
    /// what this runtime reads (`min_language_version` to
    /// `max_language_version`).
    pub fn setLanguage(p: *Parser, lang: language_mod.Language) LanguageError!void {
        if (!c.ts_parser_set_language(p.raw, lang.ptr)) return error.IncompatibleVersion;
    }

    pub fn language(p: *const Parser) ?language_mod.Language {
        return if (c.ts_parser_language(p.raw)) |l| .{ .ptr = l } else null;
    }

    /// Tell `logger` what every parse from now on does, or with null no one. The
    /// parser borrows it until another takes its place or the parser is
    /// released. Parsing is much slower while it has one.
    pub fn setLogger(p: *Parser, logger: ?*Logger) void {
        c.ts_parser_set_logger(p.raw, .{
            .payload = logger,
            .log = if (logger != null) Logger.receive else null,
        });
    }

    /// Write a graph in Graphviz's DOT to the end of `file` for each step of
    /// every parse from now on: a parser's stack, and the trees it makes. They
    /// are all there once `stopDotGraphs` or `deinit` returns. The file stays
    /// the caller's, to close whenever; on POSIX systems it is in append mode
    /// from then on, wherever else it is open under the same descriptor. What
    /// cannot be written is lost without a word: the runtime does not look.
    /// A file open for reading alone is refused, but for Windows, where
    /// nothing is written to it.
    ///
    /// WebAssembly has no descriptors to share, and naming it there is a compile
    /// error (`writes_dot_graphs`).
    pub const printDotGraphs = if (os.has_descriptors) printDotGraphsImpl else @compileError("Parser.printDotGraphs: this target has no file descriptors to give the runtime");

    fn printDotGraphsImpl(p: *Parser, file: std.Io.File) os.Descriptor.Error!void {
        const own: os.Descriptor = try .of(file);
        // The runtime's to close from here on, and it closes the last one it had.
        c.ts_parser_print_dot_graphs(p.raw, own.raw);
    }

    /// Write no more graphs, and finish the file they went to.
    pub fn stopDotGraphs(p: *Parser) void {
        c.ts_parser_print_dot_graphs(p.raw, -1);
    }

    pub const RangesError = error{OverlappingRanges};

    /// Parse only these ranges of the text, in order and not overlapping;
    /// empty means the whole text. Nodes keep absolute positions.
    pub fn setIncludedRanges(p: *Parser, ranges: []const types.Range) RangesError!void {
        const ptr: ?[*]const c.Range = if (ranges.len == 0) null else seam.as([*]const c.Range, ranges.ptr); // Range has c.Range's layout, asserted in types.zig
        if (!c.ts_parser_set_included_ranges(p.raw, ptr, @intCast(ranges.len))) return error.OverlappingRanges;
    }

    /// The included ranges. Borrowed from the parser until the next change.
    pub fn includedRanges(p: *const Parser) []const types.Range {
        var n: u32 = 0;
        const ptr = c.ts_parser_included_ranges(p.raw, &n);
        return seam.slice(types.Range, seam.as([*]const types.Range, ptr), n); // Range has c.Range's layout, asserted in types.zig
    }

    /// Forget a paused or cancelled parse, so the next call starts afresh.
    pub fn reset(p: *Parser) void {
        c.ts_parser_reset(p.raw);
    }

    pub const ParseError = error{
        /// The Io was cancelled. The parser can resume the same parse.
        Canceled,
        /// `options.deadline` passed. The parser can resume the same parse.
        Paused,
        /// No language set.
        NoLanguage,
    };

    /// Parse `input`. With `old`, the edited tree of a previous version of
    /// the text, unchanged parts are reused; a tree of another language has
    /// none to reuse, and the text is parsed afresh. A cancellation point on
    /// `io`.
    pub fn parse(p: *Parser, io: std.Io, input: types.Input, old: ?*const tree.Tree, options: ParseOptions) ParseError!tree.Tree {
        if (c.ts_parser_language(p.raw) == null) return error.NoLanguage;
        var progress: Progress = .{ .io = io, .deadline = options.deadline };
        var source: Source = .{ .input = input };
        const raw_input: c.Input = .{
            .payload = &source,
            .read = Source.read,
            .encoding = switch (input.encoding()) {
                .utf8 => .UTF8,
                .utf16le, .utf16be, .custom => .Custom,
            },
            .decode = switch (input.encoding()) {
                .utf8 => null,
                .utf16le => Utf16(.little).decode,
                .utf16be => Utf16(.big).decode,
                .custom => |custom| custom.runtime_decode,
            },
        };
        const result = c.ts_parser_parse_with_options(p.raw, p.reusable(old), raw_input, .{
            .payload = &progress,
            .progress_callback = Progress.check,
        });
        if (result) |t| return .{ .raw = t };
        return progress.stopped orelse unreachable; // unreachable: with a language, and an old tree of the same one, the runtime only halts when asked to
    }

    /// Parse a contiguous UTF-8 text without cancellation or deadline. `old`
    /// is as in `parse`.
    pub fn parseSlice(p: *Parser, text: []const u8, old: ?*const tree.Tree) error{NoLanguage}!tree.Tree {
        if (c.ts_parser_language(p.raw) == null) return error.NoLanguage;
        const t = c.ts_parser_parse_string(p.raw, p.reusable(old), text.ptr, @intCast(text.len)) orelse unreachable; // unreachable: with a language, and an old tree of the same one, the runtime only halts when asked to
        return .{ .raw = t };
    }

    /// `old`, when it is of the parser's language: the runtime parses nothing
    /// with an old tree of another.
    fn reusable(p: *const Parser, old: ?*const tree.Tree) ?*const c.Tree {
        const o = old orelse return null;
        return if (c.ts_tree_language(o.raw) == c.ts_parser_language(p.raw)) o.raw else null;
    }
};

const Progress = struct {
    io: std.Io,
    deadline: ?std.Io.Clock.Timestamp,
    stopped: ?Parser.ParseError = null,

    fn check(state: *c.ParseState) callconv(.c) bool {
        const self: *Progress = @ptrCast(@alignCast(state.payload.?)); // the runtime hands back the payload it was given: the Progress `parse` installed
        self.io.checkCancel() catch {
            self.stopped = error.Canceled;
            return true;
        };
        if (self.deadline) |d| {
            if (std.Io.Clock.Timestamp.now(self.io, d.clock).compare(.gte, d)) {
                self.stopped = error.Paused;
                return true;
            }
        }
        return false;
    }
};

const Source = struct {
    input: types.Input,

    fn read(payload: ?*anyopaque, byte: u32, position: c.Point, bytes_read: *u32) callconv(.c) ?[*]const u8 {
        const self: *Source = @ptrCast(@alignCast(payload.?)); // the runtime hands back the payload it was given: the Source `parse` installed
        const chunk: []const u8 = switch (self.input) {
            .slice => |s| if (byte < s.len) s[byte..] else "",
            .reader => |r| r.read(r, byte, .{ .row = position.row, .column = position.column }),
        };
        bytes_read.* = @intCast(@min(chunk.len, std.math.maxInt(u32)));
        return chunk.ptr;
    }
};

/// UTF-16 decoded for the runtime, byte by byte: a text may start at any address, and the
/// runtime's own decoders read a `uint16_t` where each character does. The same answers otherwise.
fn Utf16(comptime endian: std.lang.Endian) type {
    return struct {
        /// The character `string` starts with, or -1 where it holds no whole unit, and how many
        /// bytes it takes. A surrogate without its other half is itself.
        ///
        /// A pair's first half that ends `string` may have its other in the next piece of the text.
        /// It is -1 at first: the lexer then reads the text again from there and asks a second
        /// time, `code_point` still the -1 it was given (ts_lexer__get_lookahead). Alone then too,
        /// it is the text's end, or a reader that never gives the pair whole.
        fn decode(string: ?[*]const u8, length: u32, code_point: *i32) callconv(.c) u32 {
            const bytes = seam.slice(u8, string, length);
            if (bytes.len < 2) {
                code_point.* = -1;
                return length;
            }
            const asked_again = code_point.* == -1;
            const first = std.mem.readInt(u16, bytes[0..2], endian);
            code_point.* = first;
            if (!std.unicode.utf16IsHighSurrogate(first)) return 2;
            if (bytes.len < 4) {
                if (!asked_again) code_point.* = -1;
                return 2;
            }
            const second = std.mem.readInt(u16, bytes[2..4], endian);
            if (!std.unicode.utf16IsLowSurrogate(second)) return 2;
            code_point.* = 0x10000 + ((@as(i32, first) - 0xd800) << 10) + (@as(i32, second) - 0xdc00);
            return 4;
        }
    };
}

test "UTF-16 is decoded alike at an even and at an odd address, in both byte orders" {
    const cases = [_]struct { units: []const u16, length: u32, code_point: i32, taken: u32, again: bool = false }{
        .{ .units = &.{'a'}, .length = 2, .code_point = 'a', .taken = 2 },
        .{ .units = &.{ 0x20ac, 'b' }, .length = 4, .code_point = 0x20ac, .taken = 2 },
        .{ .units = &.{ 0xd83d, 0xde00 }, .length = 4, .code_point = 0x1f600, .taken = 4 },
        .{ .units = &.{ 0xd800, 0xdc00 }, .length = 4, .code_point = 0x10000, .taken = 4 },
        .{ .units = &.{ 0xdbff, 0xdfff }, .length = 4, .code_point = 0x10ffff, .taken = 4 },
        // Half a pair at the end, or a byte short of the other half: asked for again, then itself.
        .{ .units = &.{0xd83d}, .length = 2, .code_point = 0xd83d, .taken = 2, .again = true },
        .{ .units = &.{ 0xd83d, 0xde00 }, .length = 3, .code_point = 0xd83d, .taken = 2, .again = true },
        // Half a pair before another character, which is no pair however often it is read.
        .{ .units = &.{ 0xd83d, 'a' }, .length = 4, .code_point = 0xd83d, .taken = 2 },
        .{ .units = &.{ 0xde00, 0xd83d }, .length = 4, .code_point = 0xde00, .taken = 2 },
        // No whole unit.
        .{ .units = &.{'a'}, .length = 1, .code_point = -1, .taken = 1 },
        .{ .units = &.{}, .length = 0, .code_point = -1, .taken = 0 },
    };
    inline for (.{ std.lang.Endian.little, std.lang.Endian.big }) |endian| {
        for (cases) |case| for (0..2) |odd| {
            var held: [5]u8 align(2) = @splat(0);
            for (case.units, 0..) |unit, i| std.mem.writeInt(u16, held[odd + 2 * i ..][0..2], unit, endian);
            var code_point: i32 = 0;
            if (case.again) {
                _ = Utf16(endian).decode(held[odd..].ptr, case.length, &code_point);
                try std.testing.expectEqual(-1, code_point);
            }
            try std.testing.expectEqual(case.taken, Utf16(endian).decode(held[odd..].ptr, case.length, &code_point));
            try std.testing.expectEqual(case.code_point, code_point);
        };
        var code_point: i32 = 0;
        try std.testing.expectEqual(0, Utf16(endian).decode(null, 0, &code_point));
        try std.testing.expectEqual(-1, code_point);
    }
}
