const std = @import("std");
const manifest = @import("build.zig.zon");
const catalogue = @import("grammars/catalogue.zig");
const schema = @import("grammars/schema.zig");

/// The grammars `zig build test` compiles when ztreesitter is the root build
/// and `-Dgrammars` is not given: one of each mechanism the catalogue has.
/// README's Testing says which is which.
pub const representative = [_][]const u8{
    "bash",       "c",    "c_sharp", "cpp",      "css",             "html",
    "javascript", "json", "lua",     "markdown", "markdown_inline", "python",
    "regex",      "rust", "scss",    "swift",    "tsx",             "typescript",
    "zig",
};

/// What a project that depends on ztreesitter builds: the runtime, the
/// `ztreesitter` module over it and `ztreesitter.catalogue`, with no build option.
/// Grammars are the application's, through `addGrammars`. The tests, checks,
/// example, benchmark and the sanitized suite are `dev`'s.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // A consumer's build takes no option: two dependents asking for two argument sets would
    // make two instances of ztreesitter, and Zig refuses one file in two modules. Its runtime
    // is never sanitized; the sanitized suite is dev's (`-Dsanitize_c`).
    const runtime = addRuntime(b, b, target, optimize, false);
    b.installArtifact(runtime);

    //=====================================================================
    // Modules. `ztreesitter` is the Zig API over the runtime and holds no
    // grammar. `ztreesitter.catalogue` is every catalogue grammar as data:
    // no C, no fetch.
    //=====================================================================

    _ = b.addModule("ztreesitter.catalogue", .{ .root_source_file = b.path("grammars/catalogue.zig"), .target = target, .optimize = optimize });

    const module = b.addModule("ztreesitter", .{
        .root_source_file = b.path("src/ztreesitter.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ztreesitter_options", .module = optionsModule(b, false, target, optimize) },
            .{ .name = "xenoglyph", .module = b.dependency("xenoglyph", .{ .target = target, .optimize = optimize }).module("xenoglyph") },
        },
    });
    module.linkLibrary(runtime);
}

/// The runtime from `p`'s sources, made in `b`: one translation unit, lib/src/lib.c, with the
/// macros upstream's own build defines. `sanitize`, dev's sanitized suite alone, compiles it
/// with Zig's C sanitizer, which emits calls into a runtime linked only into a sanitized
/// compilation. Grammars are never sanitized: their C is third-party and unpatched.
fn addRuntime(b: *std.Build, p: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, sanitize: bool) *std.Build.Step.Compile {
    const runtime = b.addLibrary(.{
        .name = "tree-sitter",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .sanitize_c = if (sanitize) .full else .off,
        }),
    });
    runtime.root_module.addIncludePath(p.path("libs/tree-sitter/lib/include"));
    runtime.root_module.addIncludePath(p.path("libs/tree-sitter/lib/src"));
    for (runtime_macros) |macro| runtime.root_module.addCMacro(macro[0], macro[1]);
    // Under the sanitizer, one check is left out: query.c copies an empty
    // string with `memcpy(dst, NULL, 0)` (UPSTREAM.md, known upstream
    // behaviour), which glibc's headers declare non-null.
    // Every strncmp the runtime calls is src/strncmp.c's, which reads no byte past
    // its bound: Zig 0.17's own reads one (that file says where and why).
    const runtime_flags: []const []const u8 = if (sanitize) &.{ "-std=c11", "-fno-sanitize=nonnull-attribute", "-Dstrncmp=ztreesitter_strncmp" } else &.{ "-std=c11", "-Dstrncmp=ztreesitter_strncmp" };
    runtime.root_module.addCSourceFile(.{ .file = p.path("libs/tree-sitter/lib/src/lib.c"), .flags = runtime_flags });
    runtime.root_module.addCSourceFile(.{ .file = p.path("src/strncmp.c"), .flags = &.{"-std=c11"} });
    runtime.installHeadersDirectory(p.path("libs/tree-sitter/lib/include"), ".", .{});
    return runtime;
}

/// What the sources read of the build: the version and whether the runtime
/// is sanitized. The version is under the package's name: Zig names the file
/// after its bytes, and another package's with the same bytes would be the same
/// file in two modules, which Zig refuses.
fn optionsModule(b: *std.Build, sanitize_c: bool, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Module {
    const options = b.addOptions();
    options.addOption([]const u8, "ztreesitter_version", manifest.version);
    options.addOption(bool, "sanitize_c", sanitize_c);
    return b.createModule(.{ .root_source_file = options.getOutput(), .target = target, .optimize = optimize });
}

/// ztreesitter's development: its tests, checks, example and benchmark under
/// preflight's gate, against the package as a consumer gets it, with its
/// grammars named through `addGrammars` as an application names them. Run
/// through bay.
pub fn dev(b: *std.Build, tools: type) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sanitize_c = b.option(bool, "sanitize_c", "Compile the runtime's C with the undefined-behaviour sanitizer") orelse false;
    const spec = b.option([]const u8, "grammars", "Grammars the tests compile: none, all, or a comma list (default: the representative set)");
    const test_filter = b.option([]const u8, "test-filter", "Run tests whose names contain this text");
    const filters: []const []const u8 = if (test_filter) |f| &.{f} else &.{};

    const package = b.dependency("ztreesitter", .{ .target = target, .optimize = optimize });
    // The host's, but x86_64 Linux where the lint reads the types: the tools are then
    // linted on every machine as on a hosted one.
    const host = tools.preflight.toolTarget(b);
    // The tools' aegis and hold, asked for with the same arguments, so hold's
    // aegis is this one module.
    const host_tools: std.lang.Optimize = .debug;
    const host_aegis = b.dependency("aegis", .{ .target = host, .optimize = host_tools }).module("aegis");
    const host_hold = b.dependency("hold", .{ .target = host, .optimize = host_tools }).module("hold");
    const p = package.builder;
    const xenoglyph = p.dependency("xenoglyph", .{ .target = target, .optimize = optimize }).module("xenoglyph");
    // The sanitized suite's runtime and module are dev's own, from the package's sources; a
    // consumer's are never sanitized.
    const runtime = if (sanitize_c) addRuntime(b, p, target, optimize, true) else package.artifact("tree-sitter");
    const module = if (sanitize_c) sanitized: {
        const own = b.createModule(.{
            .root_source_file = p.path("src/ztreesitter.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "ztreesitter_options", .module = optionsModule(b, true, target, optimize) },
                .{ .name = "xenoglyph", .module = xenoglyph },
            },
        });
        own.linkLibrary(runtime);
        break :sanitized own;
    } else package.module("ztreesitter");

    var names: std.ArrayList([]const u8) = .empty;
    if (spec) |list| {
        var it = std.mem.tokenizeScalar(u8, list, ',');
        while (it.next()) |name| names.append(b.allocator, name) catch @panic("OOM");
    } else {
        names.appendSlice(b.allocator, &representative) catch @panic("OOM");
    }
    // Null on the configure pass that fetches the named grammars.
    const built = buildGrammars(b, p, module, names.items, .{});
    const grammars_module = if (built) |g| g.module else emptyGrammars(b, module, target, optimize);

    // Every test asserts through shakedown.expect.
    const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = optimize }).module("shakedown");

    //=====================================================================
    // Tests. `unit` holds the tests beside the code; `tests` the ones that
    // need grammars, run against the module a consumer gets.
    //=====================================================================

    const unit = b.addTest(.{
        .name = "ztreesitter-unit",
        .filters = filters,
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/ztreesitter.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "ztreesitter_options", .module = optionsModule(b, sanitize_c, target, optimize) },
                .{ .name = "xenoglyph", .module = xenoglyph },
                .{ .name = "shakedown", .module = shakedown },
            },
        }),
    });
    unit.root_module.linkLibrary(runtime);
    // The pattern languages' fuzz targets, shakedown properties, beside the
    // code they reach.
    const fuzz = b.addTest(.{
        .name = "ztreesitter-fuzz",
        .filters = filters,
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/fuzz_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "shakedown", .module = shakedown },
                .{ .name = "xenoglyph", .module = xenoglyph },
            },
        }),
    });
    // The ABI guard reads the header through translate-c; wired on the test
    // module only, so the shipped module never translates C.
    const api_h = b.addTranslateC(.{ .root_source_file = p.path("libs/tree-sitter/lib/include/tree_sitter/api.h"), .target = target, .optimize = optimize });
    api_h.addIncludePath(p.path("libs/tree-sitter/lib/include"));
    unit.root_module.addImport("api_h", api_h.createModule());

    const tests = b.addTest(.{
        .name = "ztreesitter-tests",
        .filters = filters,
        .root_module = b.createModule(.{
            .root_source_file = p.path("tests/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "ztreesitter", .module = module },
                .{ .name = "ztreesitter.catalogue", .module = b.createModule(.{ .root_source_file = p.path("grammars/catalogue.zig"), .target = target, .optimize = optimize }) },
                .{ .name = "grammars", .module = grammars_module },
                .{ .name = "shakedown", .module = shakedown },
            },
        }),
    });

    const test_step = b.step("test", "Run the tests and the example");
    test_step.dependOn(&b.addRunArtifact(unit).step);
    test_step.dependOn(&b.addRunArtifact(fuzz).step);
    const run_tests = b.addRunArtifact(tests);
    run_tests.setCwd(p.path("."));
    test_step.dependOn(&run_tests.step);
    const check = b.step("check", "Compile the tests and the example without running them");
    check.dependOn(&unit.step);
    check.dependOn(&fuzz.step);
    check.dependOn(&tests.step);

    const example = b.addExecutable(.{
        .name = "usage",
        .root_module = b.createModule(.{
            .root_source_file = p.path("examples/usage.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "ztreesitter", .module = module },
                .{ .name = "grammars", .module = grammars_module },
            },
        }),
    });
    check.dependOn(&example.step);
    const examples = b.step("examples", "Build and run the usage example");
    examples.dependOn(&b.addRunArtifact(example).step);
    test_step.dependOn(examples);

    // Every selected grammar compiled and linked for the host (the tests and
    // the example link them all), and no global symbol defined by two of them: such
    // grammars could not share a program. The nightly runs it with
    // -Dgrammars=all.
    const symbols = b.addRunArtifact(b.addExecutable(.{
        .name = "symbols",
        .root_module = b.createModule(.{
            .root_source_file = p.path("tools/symbols.zig"),
            .target = host,
            .imports = &.{.{ .name = "aegis", .module = host_aegis }},
        }),
    }));
    symbols.addArg(if (target.result.os.tag.isDarwin()) "_" else "");
    if (built) |g| for (g.libraries) |lib| {
        symbols.addArg(lib.symbol);
        symbols.addArtifactArg2(lib.compile, .{});
    };
    const check_grammars = b.step("check-grammars", "Compile and link every selected grammar and refuse a global symbol two of them define");
    check_grammars.dependOn(&tests.step);
    check_grammars.dependOn(&example.step);
    check_grammars.dependOn(&symbols.step);

    //=====================================================================
    // Upstream, over the network: the vendored runtime and the selected
    // grammars' mirrors compared with what they copy, and the catalogue
    // regenerated (tools/catalogue.zig; UPSTREAM.md has the procedure).
    //=====================================================================

    const upstream_cache: std.Build.LazyPath = .{ .relative = .{ .base = .local_cache, .sub_path = "ztreesitter-upstream" } };
    const upstream = b.addExecutable(.{
        .name = "upstream",
        .root_module = b.createModule(.{
            .root_source_file = p.path("tools/upstream.zig"),
            .target = host,
            .optimize = host_tools,
            .imports = &.{
                .{ .name = "aegis", .module = host_aegis },
                .{ .name = "hold", .module = host_hold },
                .{ .name = "catalogue", .module = b.createModule(.{ .root_source_file = p.path("grammars/catalogue.zig") }) },
            },
        }),
    });
    const vendor = b.addRunArtifact(upstream);
    vendor.has_side_effects = true;
    vendor.addArg("vendor");
    vendor.addDirectoryArg2(p.path("."), .{});
    vendor.addDirectoryArg2(upstream_cache, .{});
    vendor.addFileArg(.zig_exe);
    b.step("check-vendor", "Compare libs/tree-sitter with the pinned upstream commit plus libs/tree-sitter.patch (network)").dependOn(&vendor.step);

    const mirror = b.addRunArtifact(upstream);
    mirror.has_side_effects = true;
    mirror.addArg("mirror");
    mirror.addDirectoryArg2(upstream_cache, .{});
    mirror.addFileArg(.zig_exe);
    for (selectGrammars(b, names.items)) |g| {
        const dep = (p.dependencyLazy(b.fmt("grammar_{s}", .{g.name}), .{}) catch null) orelse continue;
        mirror.addArgs(&.{ g.name, g.url, g.commit });
        mirror.addDirectoryArg2(dep.path("."), .{});
    }
    b.step("verify-mirror", "Compare each selected grammar's mirror with its upstream commit (network; -Dgrammars=all for every one)").dependOn(&mirror.step);

    const seed = b.addRunArtifact(upstream);
    seed.has_side_effects = true;
    seed.addArg("seed");
    seed.addDirectoryArg2(p.path("."), .{});
    seed.addDirectoryArg2(upstream_cache, .{});
    seed.addFileArg(.zig_exe);
    seed.addPassthruArgs();
    b.step("seed-mirrors", "Put grammar mirrors into zig's package cache from this clone's refs: -Dgrammars=none -- GRAMMAR... (all for every one)").dependOn(&seed.step);

    const generator = b.addExecutable(.{
        .name = "catalogue",
        .root_module = b.createModule(.{
            .root_source_file = p.path("tools/catalogue.zig"),
            .target = host,
            .optimize = host_tools,
            .imports = &.{
                .{ .name = "aegis", .module = host_aegis },
                .{ .name = "hold", .module = host_hold },
            },
        }),
    });
    const regenerate = b.addRunArtifact(generator);
    regenerate.has_side_effects = true;
    regenerate.addDirectoryArg2(p.path("."), .{});
    regenerate.addDirectoryArg2(upstream_cache, .{});
    regenerate.addFileArg(.zig_exe);
    regenerate.addPassthruArgs();
    b.step("catalogue", "Regenerate the grammar catalogue: -- --nvim-treesitter COMMIT --helix COMMIT [--tree-sitter PATH] [--only a,b]").dependOn(&regenerate.step);

    // The catalogue tool's own tests, with the others and for the same target: the
    // tool runs on the host, but every target's compile checks hold its code to that
    // target's std, Windows's included.
    const catalogue_tests = b.addTest(.{
        .name = "catalogue-tests",
        .filters = filters,
        .root_module = b.createModule(.{
            .root_source_file = p.path("tools/catalogue.zig"),
            .target = target,
            .optimize = optimize,
            // aegis in the tests' own target and mode: the hardened run's quarantine is shakedown
            // declared with them, and its aegis is then this one module, never a second copy.
            .imports = &.{
                .{ .name = "aegis", .module = b.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis") },
                .{ .name = "shakedown", .module = b.dependency("shakedown", .{ .target = target, .optimize = optimize }).module("shakedown") },
                .{ .name = "hold", .module = b.dependency("hold", .{ .target = target, .optimize = optimize }).module("hold") },
            },
        }),
    });
    test_step.dependOn(&b.addRunArtifact(catalogue_tests).step);
    check.dependOn(&catalogue_tests.step);

    // The package as a consumer that names no grammar builds it, with fetching off: aegis, its one
    // eager dependency, given; no lazy grammar asked for.
    tools.preflight.addConsumerCheck(b, p, .{ .package = "ztreesitter", .program = p.path("ci/consumer.zig") });
    tools.preflight.addCi(b, p, .{
        .tests = test_step,
        .bench = .{
            .programs = &.{.{ .name = "throughput", .source = "bench/throughput.zig" }},
            .imports = tools.preflight.Bench.importsFrom(benchImports),
            .target = target,
            .optimize = optimize,
        },
    });
}

/// The benchmark's imports: the module and the representative grammars.
fn benchImports(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) []const std.Build.Module.Import {
    const package = b.dependency("ztreesitter", .{ .target = target, .optimize = optimize });
    const module = package.module("ztreesitter");
    const grammars = addGrammars(b, package, &representative, .{}) orelse emptyGrammars(b, module, target, optimize);

    return b.allocator.dupe(std.Build.Module.Import, &.{
        .{ .name = "ztreesitter", .module = module },
        .{ .name = "grammars", .module = grammars },
        .{ .name = "samples", .module = b.createModule(.{ .root_source_file = package.builder.path("tests/samples.zig"), .target = target, .optimize = optimize }) },
    }) catch @panic("OOM");
}

const runtime_macros = [_][2][]const u8{
    .{ "_POSIX_C_SOURCE", "200112L" },
    .{ "_DEFAULT_SOURCE", "" },
    .{ "_BSD_SOURCE", "" },
    .{ "_DARWIN_C_SOURCE", "" },
};

/// The flags tree-sitter's own loader compiles a grammar with.
const grammar_flags = [_][]const u8{"-std=c11"};

pub const GrammarOptions = struct {
    /// Default to the target and optimize mode of ztreesitter's module.
    target: ?std.Build.ResolvedTarget = null,
    optimize: ?std.lang.Optimize = null,
    /// `.dynamic` builds one shared library per grammar and installs it; the
    /// module then carries each grammar's queries and symbol name but links
    /// no language, and the program loads each with `Language.load`.
    linkage: std.lang.LinkMode = .static,
};

/// Compile the named grammars and return a module listing them, or null on
/// the first configure pass while their lazy dependencies are fetched.
///
/// `names` are catalogue names, or `"all"` for every grammar that is not
/// excluded (each excluded one is printed with its reason) and not under the
/// GPL, LGPL or AGPL: those are built only when named, since linking one puts
/// the program under its terms. Each grammar's
/// `requires` are added. Call it once, from the application's build:
/// grammars are the application's choice, and every library in it shares
/// one ztreesitter.
pub fn addGrammars(b: *std.Build, ztreesitter: *std.Build.Dependency, names: []const []const u8, options: GrammarOptions) ?*std.Build.Module {
    const built = buildGrammars(b, ztreesitter.builder, ztreesitter.module("ztreesitter"), names, options) orelse return null;
    return built.module;
}

fn find(name: []const u8) ?*const schema.Grammar {
    for (catalogue.grammars) |*g| if (std.mem.eql(u8, g.name, name)) return g;
    return null;
}

fn isQueryOnly(name: []const u8) bool {
    for (catalogue.query_only) |q| if (std.mem.eql(u8, q, name)) return true;
    return false;
}

/// GPL, LGPL and AGPL grammars, which `all` leaves out: linked into a
/// program, they put the program under their terms.
fn copyleft(spdx: []const u8) bool {
    for ([_][]const u8{ "GPL-", "LGPL-", "AGPL-" }) |family| {
        if (std.mem.startsWith(u8, spdx, family)) return true;
    }
    return false;
}

/// The named grammars and their `requires`, in catalogue order.
fn selectGrammars(b: *std.Build, names: []const []const u8) []const *const schema.Grammar {
    const gpa = b.allocator;
    var wanted: std.array_hash_map.String(void) = .empty;
    var pending: std.ArrayList([]const u8) = .empty;
    for (names) |name| {
        if (std.mem.eql(u8, name, "none")) continue;
        if (std.mem.eql(u8, name, "all")) {
            for (catalogue.grammars) |g| switch (g.status) {
                .excluded => std.log.warn("ztreesitter: {s} is excluded: {s}", .{ g.name, g.reason }),
                else => if (!copyleft(g.licence)) pending.append(gpa, g.name) catch @panic("OOM"),
            };
            continue;
        }
        const g = find(name) orelse std.debug.panic("ztreesitter: no grammar named '{s}' in the catalogue", .{name});
        if (g.status == .excluded) std.debug.panic("ztreesitter: grammar '{s}' is excluded: {s}", .{ name, g.reason });
        pending.append(gpa, name) catch @panic("OOM");
    }
    while (pending.pop()) |name| {
        if (wanted.contains(name)) continue;
        wanted.put(gpa, name, {}) catch @panic("OOM");
        for (find(name).?.requires) |r| {
            if (!isQueryOnly(r) and !wanted.contains(r)) pending.append(gpa, r) catch @panic("OOM");
        }
    }
    var selected: std.ArrayList(*const schema.Grammar) = .empty;
    for (catalogue.grammars) |*g| {
        if (wanted.contains(g.name)) selected.append(gpa, g) catch @panic("OOM");
    }
    return selected.items;
}

const Built = struct {
    module: *std.Build.Module,
    /// One per grammar when linked statically; none when dynamic.
    libraries: []const Library,

    const Library = struct { symbol: []const u8, compile: *std.Build.Step.Compile };
};

fn buildGrammars(b: *std.Build, owner: *std.Build, ts: *std.Build.Module, names: []const []const u8, options: GrammarOptions) ?Built {
    const target = options.target orelse ts.resolved_target.?;
    const optimize = options.optimize orelse ts.optimize.?;
    const gpa = b.allocator;
    const selected = selectGrammars(b, names);

    // Ask for every lazy dependency before using any, so that one configure
    // pass fetches all of them.
    var missing = false;
    const deps = gpa.alloc(?*std.Build.Dependency, selected.len) catch @panic("OOM");
    var wants_helix = false;
    for (selected, deps) |g, *dep| {
        dep.* = owner.dependencyLazy(b.fmt("grammar_{s}", .{g.name}), .{}) catch null;
        if (dep.* == null) missing = true;
        for (g.queries.tags) |q| {
            if (q.source == .helix) wants_helix = true;
        }
    }
    const nvim = if (selected.len != 0) owner.dependencyLazy("nvim_treesitter", .{}) catch null else null;
    if (selected.len != 0 and nvim == null) missing = true;
    const helix = if (wants_helix) owner.dependencyLazy("helix", .{}) catch null else null;
    if (wants_helix and helix == null) missing = true;
    if (missing) return null;

    const files = b.addWriteFiles();
    var source: std.ArrayList(u8) = .empty;
    var libraries: std.ArrayList(Built.Library) = .empty;
    appendFmt(b, &source, "//! Generated by ztreesitter's addGrammars.\nconst ts = @import(\"ztreesitter\");\n\n", .{});

    for (selected, deps) |g, dep_opt| {
        const dep = dep_opt.?;
        const src_dir = if (g.location.len == 0) "src" else b.fmt("{s}/src", .{g.location});
        const lib = b.addLibrary(.{
            .name = b.fmt("tree-sitter-{s}", .{g.name}),
            .linkage = options.linkage,
            .root_module = b.createModule(.{
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .sanitize_c = .off,
            }),
        });
        lib.root_module.addIncludePath(dep.path(src_dir));
        // Names the grammar's C defines outside its namespace, renamed into
        // it: another grammar, or the program, may define them too.
        var flags: std.ArrayList([]const u8) = .empty;
        flags.appendSlice(gpa, &grammar_flags) catch @panic("OOM");
        for (g.renamed) |name| flags.append(gpa, b.fmt("-D{s}={s}__{s}", .{ name, g.symbol, name })) catch @panic("OOM");
        lib.root_module.addCSourceFile(.{ .file = dep.path(b.fmt("{s}/parser.c", .{src_dir})), .flags = flags.items });
        if (g.scanner) lib.root_module.addCSourceFile(.{ .file = dep.path(b.fmt("{s}/scanner.c", .{src_dir})), .flags = flags.items });
        switch (options.linkage) {
            .static => libraries.append(gpa, .{ .symbol = g.symbol, .compile = lib }) catch @panic("OOM"),
            .dynamic => b.installArtifact(lib),
        }

        appendFmt(b, &source, "pub const @\"{s}\": ts.Grammar = .{{\n    .name = \"{s}\",\n    .symbol = \"{s}\",\n", .{ g.name, g.name, g.symbol });
        if (options.linkage == .static) {
            appendFmt(b, &source, "    .language_fn = @extern(*const fn () callconv(.c) *const ts.c.Language, .{{ .name = \"{s}\" }}),\n", .{g.symbol});
        }
        appendFmt(b, &source, "    .licence = \"{s}\",\n    .url = \"{s}\",\n    .commit = \"{s}\",\n    .queries = .{{\n", .{ g.licence, g.url, g.commit });
        inline for (@typeInfo(schema.Queries).@"struct".field_names) |field_name| {
            const list = @field(g.queries, field_name);

            if (list.len != 0) {
                const dialect = if (list[0].source == .nvim) "neovim" else "tree_sitter";
                appendFmt(b, &source, "        .{s} = .{{ .dialect = .{s}, .text = ", .{ field_name, dialect });
                for (list, 0..) |q, i| {
                    const path: std.Build.LazyPath = switch (q.source) {
                        .nvim => nvim.?.path(q.path),
                        .helix => helix.?.path(q.path),
                        .grammar => dep.path(q.path),
                        .ztreesitter => owner.path(q.path),
                    };
                    const name = b.fmt("queries/{s}/{s}.{d}.scm", .{ g.name, field_name, i });
                    _ = files.addCopyFile(path, name);
                    appendFmt(b, &source, "{s}@embedFile(\"{s}\")", .{ if (i == 0) "" else " ++ \"\\n\" ++ ", name });
                }
                appendFmt(b, &source, " }},\n", .{});
            }
        }
        appendFmt(b, &source, "    }},\n}};\n\n", .{});
    }

    appendFmt(b, &source, "pub const list = [_]*const ts.Grammar{{", .{});
    for (selected) |g| appendFmt(b, &source, " &@\"{s}\",", .{g.name});
    appendFmt(b, &source, " }};\n", .{});

    const grammars = b.createModule(.{
        .root_source_file = files.add("grammars.zig", source.items),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "ztreesitter", .module = ts }},
    });
    for (libraries.items) |lib| grammars.linkLibrary(lib.compile);
    return .{ .module = grammars, .libraries = libraries.items };
}

fn appendFmt(b: *std.Build, list: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) void {
    list.appendSlice(b.allocator, b.fmt(fmt, args)) catch @panic("OOM");
}

/// What the tests import when no grammar is selected.
fn emptyGrammars(b: *std.Build, ts: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Module {
    const files = b.addWriteFiles();
    return b.createModule(.{
        .root_source_file = files.add("grammars.zig", "const ts = @import(\"ztreesitter\");\npub const list = [_]*const ts.Grammar{};\n"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "ztreesitter", .module = ts }},
    });
}
