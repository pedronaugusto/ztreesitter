//! A tree cursor: the cheapest way to walk a tree.

const std = @import("std");
const c = @import("c.zig");
const types = @import("types.zig");
const node_mod = @import("node.zig");

/// A cursor over a tree, starting at a node. Borrows the tree; `deinit`.
pub const TreeCursor = struct {
    raw: c.TreeCursor,

    pub fn init(start: node_mod.Node) TreeCursor {
        return .{ .raw = c.ts_tree_cursor_new(start.raw) };
    }

    pub fn deinit(cur: *TreeCursor) void {
        c.ts_tree_cursor_delete(&cur.raw);
        cur.* = undefined;
    }

    pub fn copy(cur: *const TreeCursor) TreeCursor {
        return .{ .raw = c.ts_tree_cursor_copy(&cur.raw) };
    }

    pub fn reset(cur: *TreeCursor, start: node_mod.Node) void {
        c.ts_tree_cursor_reset(&cur.raw, start.raw);
    }

    pub fn resetTo(cur: *TreeCursor, other: *const TreeCursor) void {
        c.ts_tree_cursor_reset_to(&cur.raw, &other.raw);
    }

    pub fn node(cur: *const TreeCursor) node_mod.Node {
        return .{ .raw = c.ts_tree_cursor_current_node(&cur.raw) };
    }

    pub fn fieldName(cur: *const TreeCursor) ?[]const u8 {
        return if (c.ts_tree_cursor_current_field_name(&cur.raw)) |f| std.mem.span(f) else null;
    }

    pub fn fieldId(cur: *const TreeCursor) ?u16 {
        const id = c.ts_tree_cursor_current_field_id(&cur.raw);
        return if (id == 0) null else id;
    }

    pub fn gotoParent(cur: *TreeCursor) bool {
        return c.ts_tree_cursor_goto_parent(&cur.raw);
    }

    pub fn gotoNextSibling(cur: *TreeCursor) bool {
        return c.ts_tree_cursor_goto_next_sibling(&cur.raw);
    }

    pub fn gotoPreviousSibling(cur: *TreeCursor) bool {
        return c.ts_tree_cursor_goto_previous_sibling(&cur.raw);
    }

    pub fn gotoFirstChild(cur: *TreeCursor) bool {
        return c.ts_tree_cursor_goto_first_child(&cur.raw);
    }

    pub fn gotoLastChild(cur: *TreeCursor) bool {
        return c.ts_tree_cursor_goto_last_child(&cur.raw);
    }

    /// Move to the first child that extends past `byte`; its index, or null.
    pub fn gotoFirstChildForByte(cur: *TreeCursor, byte: u32) ?u32 {
        const i = c.ts_tree_cursor_goto_first_child_for_byte(&cur.raw, byte);
        return if (i < 0) null else @intCast(i);
    }

    pub fn gotoFirstChildForPoint(cur: *TreeCursor, point: types.Point) ?u32 {
        const i = c.ts_tree_cursor_goto_first_child_for_point(&cur.raw, .{ .row = point.row, .column = point.column });
        return if (i < 0) null else @intCast(i);
    }

    pub fn gotoDescendant(cur: *TreeCursor, index: u32) void {
        c.ts_tree_cursor_goto_descendant(&cur.raw, index);
    }

    pub fn descendantIndex(cur: *const TreeCursor) u32 {
        return c.ts_tree_cursor_current_descendant_index(&cur.raw);
    }

    pub fn depth(cur: *const TreeCursor) u32 {
        return c.ts_tree_cursor_current_depth(&cur.raw);
    }

    /// The children of `parent` in the order of the text. The iterator moves
    /// this cursor: one cursor serves any number of parents, one after another,
    /// and a walk that goes into a child while it iterates needs another.
    pub fn children(cur: *TreeCursor, parent: node_mod.Node) Children {
        return .init(cur, parent, .all);
    }

    /// `children`, the named ones alone.
    pub fn namedChildren(cur: *TreeCursor, parent: node_mod.Node) Children {
        return .init(cur, parent, .named);
    }

    /// `children`, those that are `parent`'s `field` alone: every one of a
    /// field that repeats, where `Node.childByFieldId` gives the first.
    pub fn childrenByFieldId(cur: *TreeCursor, parent: node_mod.Node, field: u16) Children {
        return .init(cur, parent, .{ .field = field });
    }

    /// `childrenByFieldId` by the field's name: none, for a name that is no
    /// field of the grammar.
    pub fn childrenByFieldName(cur: *TreeCursor, parent: node_mod.Node, field: []const u8) Children {
        return .init(cur, parent, if (parent.language().fieldId(field)) |id| .{ .field = id } else .none);
    }
};

/// The children of a node, from `TreeCursor.children` and its like: the walk
/// goes over them once, however many there are. Between two calls of `next` the
/// cursor stands at the child last given, so `cursor.fieldName()` is its field.
pub const Children = struct {
    cursor: *TreeCursor,
    which: Which,
    at: enum { parent, child, end } = .parent,

    /// The children an iteration gives.
    pub const Which = union(enum) {
        all,
        named,
        /// Those the cursor reports this field for.
        field: u16,
        none,
    };

    fn init(cursor: *TreeCursor, parent: node_mod.Node, which: Which) Children {
        cursor.reset(parent);
        return .{ .cursor = cursor, .which = which };
    }

    /// The next child, or null past the last and at every call after.
    pub fn next(it: *Children) ?node_mod.Node {
        if (it.which == .none) return null;
        while (switch (it.at) {
            .parent => it.cursor.gotoFirstChild(),
            .child => it.cursor.gotoNextSibling(),
            .end => false,
        }) {
            it.at = .child;
            const found = it.cursor.node();
            switch (it.which) {
                .all => return found,
                .named => if (found.isNamed()) return found,
                .field => |field| if (it.cursor.fieldId() == field) return found,
                .none => return null,
            }
        }
        it.at = .end;
        return null;
    }
};
