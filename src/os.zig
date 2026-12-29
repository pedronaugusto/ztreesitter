//! What the package asks of the operating system (a seam in `glint.json`): a
//! descriptor of its own for the runtime to write a graph to. Internal: no file
//! re-exports it.

const std = @import("std");
const builtin = @import("builtin");

/// The target can write a graph: `dup` and C's streams, which WebAssembly's
/// runtime is compiled without.
pub const has_descriptors = !builtin.target.cpu.arch.isWasm();

/// tree.c's own `dup`, which it exports: of a descriptor, or on Windows of a
/// handle, giving one of the C library the runtime is linked with. -1 where the
/// system has none to give.
extern fn _ts_dup(handle: std.Io.File.Handle) c_int;
extern "c" fn _close(descriptor: c_int) c_int;

/// A C descriptor.
pub const Descriptor = struct {
    raw: c_int,

    /// Another descriptor of what `file` is open on.
    pub fn of(file: std.Io.File) error{NoDescriptor}!Descriptor {
        const raw = _ts_dup(file.handle);
        return if (raw < 0) error.NoDescriptor else .{ .raw = raw };
    }

    pub fn close(d: Descriptor) void {
        // Nothing to do about a failure: the descriptor is gone all the same.
        _ = if (builtin.target.os.tag == .windows) _close(d.raw) else std.c.close(d.raw);
    }
};
