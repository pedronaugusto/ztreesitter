//! What the package asks of the operating system (a seam in `glint.json`): to
//! open a shared library, and for a descriptor of its own for the runtime to
//! write a graph to. Internal: no file re-exports it.

const std = @import("std");
const expect = @import("shakedown").expect;
const builtin = @import("builtin");
const windows = std.os.windows;

const is_windows = builtin.target.os.tag == .windows;

/// The target opens shared libraries: `std.DynLib` does, or on Windows this
/// file.
pub const has_libraries = switch (builtin.target.os.tag) {
    .linux, .freebsd, .netbsd, .openbsd, .dragonfly, .illumos, .windows => true,
    else => builtin.target.os.tag.isDarwin(),
};

/// An open shared library.
pub const Library = struct {
    inner: if (is_windows) windows.HMODULE else std.DynLib,

    pub const Error = std.DynLib.Error || error{ BadPathName, NameTooLong, NotDynamicLibrary };

    /// Open the library at `path`, which runs what it starts with. A name
    /// without a directory is searched for where the system looks for libraries;
    /// any other is a file's path.
    pub fn open(path: []const u8) Error!Library {
        // The system's own call would read a path up to its first NUL.
        if (std.mem.findScalar(u8, path, 0) != null) return error.BadPathName;
        return .{ .inner = if (is_windows) try openWindows(path) else try std.DynLib.open(path) };
    }

    pub fn close(lib: *Library) void {
        // Nothing to do about a failure: the caller has let it go.
        if (is_windows) _ = FreeLibrary(lib.inner) else lib.inner.close();
        lib.* = undefined;
    }

    /// What the library exports as `name`, or null. The caller says what it is.
    pub fn lookup(lib: *Library, comptime T: type, name: [:0]const u8) ?T {
        if (is_windows) {
            const address = GetProcAddress(lib.inner, name.ptr) orelse return null;
            return @ptrCast(@alignCast(address)); // the caller's word for what `name` is, as `std.DynLib.lookup` takes it
        } else {
            return lib.inner.lookup(T, name);
        }
    }
};

/// Look for the libraries it needs beside it first, not beside the program.
/// Defined for a full path alone.
const load_with_altered_search_path = 0x8;

extern "kernel32" fn LoadLibraryExW(name: windows.LPCWSTR, file: ?windows.HANDLE, flags: windows.DWORD) callconv(.winapi) ?windows.HMODULE;
extern "kernel32" fn GetFullPathNameW(name: windows.LPCWSTR, buffer_len: windows.DWORD, buffer: windows.LPWSTR, file_part: ?*?windows.LPWSTR) callconv(.winapi) windows.DWORD;
extern "kernel32" fn GetProcAddress(library: windows.HMODULE, name: windows.LPCSTR) callconv(.winapi) ?windows.FARPROC;
extern "kernel32" fn FreeLibrary(library: windows.HMODULE) callconv(.winapi) windows.BOOL;

/// A path, NUL-ended, as long as Windows takes one.
const WidePath = [windows.PATH_MAX_WIDE:0]u16;

fn openWindows(path: []const u8) error{ BadPathName, NameTooLong, FileNotFound, NotDynamicLibrary }!windows.HMODULE {
    if (!std.unicode.wtf8ValidateSlice(path)) return error.BadPathName;
    const len = std.unicode.calcWtf16LeLen(path) catch return error.BadPathName;
    if (len > windows.PATH_MAX_WIDE) return error.NameTooLong;
    var named: WidePath = undefined;
    const written = std.unicode.wtf8ToWtf16Le(&named, path) catch return error.BadPathName;
    named[written] = 0;
    // A relative path would be looked for in the directories of the search, not from here.
    var full: WidePath = undefined;
    const is_file = std.mem.findAny(u8, path, "/\\:") != null;
    if (is_file) {
        const full_len = GetFullPathNameW(&named, full.len + 1, &full, null);
        if (full_len == 0) return error.BadPathName;
        // Too long, it is the length there should have been room for.
        if (full_len > full.len) return error.NameTooLong;
    }
    const flags: windows.DWORD = if (is_file) load_with_altered_search_path else 0;
    return LoadLibraryExW(if (is_file) &full else &named, null, flags) orelse return switch (windows.GetLastError()) {
        .BAD_EXE_FORMAT => error.NotDynamicLibrary,
        else => error.FileNotFound,
    };
}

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

    pub const Error = error{ NoDescriptor, NotOpenForWriting };

    /// Another descriptor of what `file` is open on, which can be written to:
    /// C's streams refuse to write to one that is read only, and the runtime
    /// writes to the stream without a look at whether it got one. Windows'
    /// make a stream of any, and writing to it fails.
    pub fn of(file: std.Io.File) Error!Descriptor {
        if (!is_windows) {
            const flags = std.c.fcntl(file.handle, std.c.F.GETFL);
            if (flags < 0) return error.NoDescriptor;
            // As numbers: one of the four values of these two bits has no name.
            const mode = @as(c_uint, @bitCast(flags)) & 3;
            if (mode == @backingInt(std.posix.ACCMODE.RDONLY)) return error.NotOpenForWriting;
        }
        const raw = _ts_dup(file.handle);
        return if (raw < 0) error.NoDescriptor else .{ .raw = raw };
    }

    pub fn close(d: Descriptor) void {
        // Nothing to do about a failure: the descriptor is gone all the same.
        _ = if (is_windows) _close(d.raw) else std.c.close(d.raw);
    }
};

test "a library that is not there, or not a path, is refused" {
    if (!has_libraries) return error.SkipZigTest;
    try expect.failure(error.FileNotFound, Library.open("./ztreesitter-no-such-library"));
    try expect.failure(error.BadPathName, Library.open("ztreesitter\x00.so"));
    if (!is_windows and !builtin.target.os.tag.isDarwin()) return;
    const long: [40_000]u8 = @splat('a');
    try expect.failure(error.NameTooLong, Library.open(&long));
    if (is_windows) try expect.failure(error.BadPathName, Library.open("ztreesitter\xff.dll"));
}

test "a library of the system's opens by its name, and gives what it exports" {
    if (!is_windows and builtin.target.os.tag != .macos) return error.SkipZigTest;
    const name = if (is_windows) "kernel32.dll" else "/usr/lib/libSystem.B.dylib";
    const symbol = if (is_windows) "GetCurrentProcessId" else "getpid";
    const Call = *const fn () callconv(if (is_windows) .winapi else .c) u32;
    var lib: Library = try .open(name);
    defer lib.close();
    const call = lib.lookup(Call, symbol) orelse return error.TestUnexpectedResult;
    try std.testing.expect(call() != 0);
    try std.testing.expect(lib.lookup(Call, "ztreesitter_no_such_symbol") == null);
}
