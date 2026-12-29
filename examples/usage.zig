const std = @import("std");
const ts = @import("ztreesitter");
const grammars = @import("grammars"); // made by addGrammars in build.zig

pub fn main(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    if (@hasDecl(grammars, "zig")) {
        try highlight(init.gpa, init.io, out);
        try mark(init.gpa, init.io, out);
    } else {
        try out.writeAll("usage: built without the zig grammar\n");
    }
    try out.flush();
}

// --- README:usage ---

/// Each highlighted piece of a Zig source, a line each: its capture and its text.
fn highlight(gpa: std.mem.Allocator, io: std.Io, out: *std.Io.Writer) !void {
    const zig = &grammars.zig;
    const source = "pub fn add(a: u32, b: u32) u32 {\n    return a + b;\n}\n";

    var parser: ts.Parser = .init();
    defer parser.deinit();
    try parser.setLanguage(zig.language());

    // The text stays the caller's. `parse` is a cancellation point on `io`
    // and can stop at a deadline and resume.
    var tree = try parser.parse(io, .{ .slice = source }, null, .{});
    defer tree.deinit();

    // Queries come with the grammar, each in the dialect it was written in.
    const highlights = zig.queries.highlights.?;
    var query: ts.Query = try .init(gpa, zig.language(), highlights.text, .{ .dialect = highlights.dialect });
    defer query.deinit();

    // A cursor is reusable, and evaluates predicates without allocating.
    var cursor: ts.QueryCursor = try .init(gpa);
    defer cursor.deinit();
    var captures = cursor.captures(io, &query, tree.rootNode(), .{ .slice = source }, .{});
    while (try captures.next()) |event| {
        const name = query.captureName(event.capture().index);
        try out.print("{s:<24} {s}\n", .{ name, event.node().text(source) });
    }
}
// --- README:usage ---

// --- README:highlights ---

/// The highlights a program has compiled, found by grammar: here one's.
const Theme = struct {
    resolver: ts.HighlightResolver = .{ .highlights = find },
    zig: ts.Highlights,

    fn find(resolver: *const ts.HighlightResolver, grammar: *const ts.Grammar) ?*const ts.Highlights {
        const theme: *const Theme = @fieldParentPtr("resolver", resolver);
        return if (grammar == &grammars.zig) &theme.zig else null;
    }
};

/// A Zig source with each highlight in brackets: `[keyword const] n = [number 1];`.
fn mark(gpa: std.mem.Allocator, io: std.Io, out: *std.Io.Writer) !void {
    const zig = &grammars.zig;
    const source = "const n = 1; // one\n";
    // The highlights this program has a look for. A capture takes the closest.
    const names = [_][]const u8{ "comment", "keyword", "number" };
    var theme: Theme = .{ .zig = try .init(gpa, zig.language(), zig.queries.highlights.?, &names, .{}) };
    defer theme.zig.deinit();

    var parser: ts.Parser = .init();
    defer parser.deinit();
    try parser.setLanguage(zig.language());
    var tree = try parser.parseSlice(source, null);
    defer tree.deinit();

    var cursor: ts.HighlightCursor = try .init(gpa);
    defer cursor.deinit();
    // A document with injected languages passes `all()` of its `ts.Layers`.
    const layers = [_]ts.Layer{.alone(zig, tree)};
    var events = try cursor.events(io, &layers, .{ .slice = source }, &theme.resolver, .{});
    while (try events.next()) |event| switch (event) {
        .start => |name| try out.print("[{s} ", .{names[name]}),
        .end => try out.writeByte(']'),
        .source => |s| try out.writeAll(source[s.start..s.end]),
    };
}
// --- README:highlights ---
