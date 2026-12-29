//! tree-sitter for Zig: the vendored runtime, a Zig API over it, query
//! predicates in tree-sitter's and Neovim's dialects, tags, a document's
//! injected layers, and the highlights over them.
//!
//! Grammars are not part of this module. An application compiles the ones it
//! wants with `addGrammars` in its `build.zig` and passes the resulting
//! `Grammar` values to whatever needs them.

const std = @import("std");
const options = @import("ztreesitter_options");

pub const c = @import("c.zig");
const types = @import("types.zig");
const memory = @import("memory.zig");
const language = @import("language.zig");
const parser = @import("parser.zig");
const tree = @import("tree.zig");
const node = @import("node.zig");
const cursor = @import("cursor.zig");
const query = @import("query.zig");
const tags = @import("tags.zig");
const layers = @import("layers.zig");
const highlights = @import("highlights.zig");
const regex = @import("regex.zig");

pub const Point = types.Point;
pub const Position = types.Position;
pub const Range = types.Range;
pub const InputEdit = types.InputEdit;
pub const Input = types.Input;
pub const Encoding = types.Encoding;
pub const Character = types.Character;

pub const setAllocator = memory.setAllocator;
pub const resetAllocator = memory.resetAllocator;

pub const Language = language.Language;
pub const LookaheadIterator = language.LookaheadIterator;
pub const Grammar = language.Grammar;
pub const Dialect = language.Dialect;
pub const QueryText = language.QueryText;
pub const Parser = parser.Parser;
pub const ParseOptions = parser.ParseOptions;
pub const Logger = parser.Logger;
pub const Tree = tree.Tree;
pub const writes_dot_graphs = tree.writes_dot_graphs;
pub const ChangedRanges = tree.ChangedRanges;
pub const Node = node.Node;
pub const TreeCursor = cursor.TreeCursor;
pub const Children = cursor.Children;
pub const Query = query.Query;
pub const QueryDiagnostic = query.Diagnostic;
pub const QueryCursor = query.Cursor;
pub const Capture = query.Capture;
pub const Match = query.Match;
pub const Property = query.Property;
pub const Directive = query.Directive;
pub const Predicate = query.Predicate;
pub const CaptureEvent = query.CaptureEvent;
pub const Captures = query.Captures;
pub const IterateError = query.IterateError;
pub const Tags = tags.Tags;
pub const Tag = tags.Tag;
pub const TagsOptions = tags.InitOptions;
pub const Layers = layers.Layers;
pub const Layer = layers.Layer;
pub const LayersOptions = layers.Options;
pub const LayersUpdateOptions = layers.UpdateOptions;
pub const LayersSnapshot = layers.Snapshot;
/// What `match?` patterns know of characters beyond ASCII, for the `unicode` in
/// the options of `Query.init` and its like.
pub const Unicode = regex.Unicode;
/// The Unicode Character Database, as the `regex` crate reads it. Its tables
/// are linked only into a program that names it.
pub const unicode = @import("unicode.zig").database;
pub const InjectionResolver = layers.Resolver;
pub const Highlights = highlights.Highlights;
pub const HighlightsOptions = highlights.InitOptions;
pub const HighlightResolver = highlights.Resolver;
pub const HighlightCursor = highlights.Cursor;
pub const HighlightEvent = highlights.Event;
pub const HighlightEvents = highlights.Events;
pub const HighlightOptions = highlights.Options;

/// This package's version, from `build.zig.zon`.
pub const version = options.ztreesitter_version;
/// The vendored runtime's version.
pub const runtime_version = "0.27.3";
/// The ABI versions of `parser.c` this runtime reads.
pub const min_language_version = c.min_compatible_language_version;
pub const max_language_version = c.language_version;

test {
    _ = @import("abi_check.zig");
    _ = @import("seam.zig");
    _ = @import("os.zig");
    _ = @import("regex.zig");
    _ = @import("unicode.zig");
    _ = @import("lua_pattern.zig");
    _ = @import("predicates.zig");
    _ = @import("tags.zig");
    _ = @import("locals.zig");
    _ = @import("highlights.zig");
    _ = @import("types.zig");
    std.testing.refAllDecls(@This());
}
