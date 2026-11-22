//! What a project that depends on ztreesitter and nothing else writes. Built by
//! `zig build check-consumer` with no packages to fetch, so ztreesitter's
//! build.zig must work without its CI dependencies and with none of its lazy
//! grammars fetched: a program that names no grammar gets the runtime alone.
const ts = @import("ztreesitter");

pub fn main() void {
    var parser: ts.Parser = .init();
    defer parser.deinit();
}
