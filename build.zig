const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    var threaded: std.Io.Threaded = .init(b.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const wasm = b.option(bool, "enable-wasm", "Enable Wasm support") orelse false;
    const shared = b.option(bool, "build-shared", "Build a shared library") orelse false;
    const amalgamated = b.option(bool, "amalgamated", "Build using an amalgamated source") orelse false;

    // Zig no longer bundles a libc for wasi, so build against the freestanding wasm headers.
    const wasi = target.result.os.tag == .wasi;
    const libc_include = b.path("crates/language/wasm/include");
    b.addNamedLazyPath("wasi-include", libc_include);

    var tree_sitter = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = if (wasi) b.path("lib/src/wasm-stdlib/malloc.zig") else null,
        .link_libc = !wasi,
        .pic = if (shared) true else null,
    });
    const lib: *std.Build.Step.Compile = b.addLibrary(.{
        .name = "tree-sitter",
        .linkage = if (shared) .dynamic else .static,
        .root_module = tree_sitter,
        .win32_module_definition = b.path(if (wasm) "lib/src/tree_sitter_wasm.def" else "lib/src/tree_sitter.def"),
    });

    if (amalgamated) {
        tree_sitter.addCSourceFile(.{
            .file = b.path("lib/src/lib.c"),
            .flags = &.{ "-std=c11", "-fvisibility=hidden" },
        });
    } else {
        const files = try findSourceFiles(b, io);
        defer b.allocator.free(files);
        tree_sitter.addCSourceFiles(.{
            .root = b.path("lib/src"),
            .files = files,
            .flags = &.{ "-std=c11", "-fvisibility=hidden" },
        });
    }

    tree_sitter.addIncludePath(b.path("lib/include"));
    tree_sitter.addIncludePath(b.path("lib/src"));
    tree_sitter.addIncludePath(b.path("lib/src/wasm"));

    tree_sitter.addCMacro("_POSIX_C_SOURCE", "200112L");
    tree_sitter.addCMacro("_DEFAULT_SOURCE", "");
    tree_sitter.addCMacro("_BSD_SOURCE", "");
    tree_sitter.addCMacro("_DARWIN_C_SOURCE", "");

    if (wasi) {
        tree_sitter.addSystemIncludePath(libc_include);
        // Only what libzigc and compiler_rt don't provide for wasi yet.
        tree_sitter.addCSourceFiles(.{
            .root = b.path("lib/src/wasm-stdlib"),
            .files = &.{
                "stdio.c",
                "libc/string/strncmp.c",
                "libc/string/strncpy.c",
                "libc/string/stpncpy.c",
                "libc/string/wcschr.c",
                "libc/ctype/iswalnum.c",
                "libc/ctype/iswalpha.c",
                "libc/ctype/iswdigit.c",
                "libc/ctype/iswspace.c",
            },
            .flags = &.{ "-std=c11", "-fvisibility=hidden" },
        });
    }

    if (wasm) {
        if (b.lazyDependency(wasmtimeDep(target.result), .{})) |wasmtime| {
            tree_sitter.addCMacro("TREE_SITTER_FEATURE_WASM", "");
            tree_sitter.addSystemIncludePath(wasmtime.path("include"));
            tree_sitter.addLibraryPath(wasmtime.path("lib"));
            if (shared) tree_sitter.linkSystemLibrary("wasmtime", .{});
        }
    }

    lib.installHeadersDirectory(b.path("lib/include"), ".", .{});

    b.installArtifact(lib);
}

/// Get the name of the wasmtime dependency for this target.
pub fn wasmtimeDep(target: std.Target) []const u8 {
    const arch = target.cpu.arch;
    const os = target.os.tag;
    const abi = target.abi;
    return @as(?[]const u8, switch (os) {
        .linux => switch (arch) {
            .x86_64 => switch (abi) {
                .gnu => "wasmtime_c_api_x86_64_linux",
                .musl => "wasmtime_c_api_x86_64_musl",
                .android => "wasmtime_c_api_x86_64_android",
                else => null,
            },
            .aarch64 => switch (abi) {
                .gnu => "wasmtime_c_api_aarch64_linux",
                .musl => "wasmtime_c_api_aarch64_musl",
                .android => "wasmtime_c_api_aarch64_android",
                else => null,
            },
            .x86 => switch (abi) {
                .gnu => "wasmtime_c_api_i686_linux",
                else => null,
            },
            .arm => switch (abi) {
                .gnueabi => "wasmtime_c_api_armv7_linux",
                else => null,
            },
            .s390x => switch (abi) {
                .gnu => "wasmtime_c_api_s390x_linux",
                else => null,
            },
            .riscv64 => switch (abi) {
                .gnu => "wasmtime_c_api_riscv64gc_linux",
                else => null,
            },
            else => null,
        },
        .windows => switch (arch) {
            .x86_64 => switch (abi) {
                .gnu => "wasmtime_c_api_x86_64_mingw",
                .msvc => "wasmtime_c_api_x86_64_windows",
                else => null,
            },
            .aarch64 => switch (abi) {
                .msvc => "wasmtime_c_api_aarch64_windows",
                else => null,
            },
            .x86 => switch (abi) {
                .msvc => "wasmtime_c_api_i686_windows",
                else => null,
            },
            else => null,
        },
        .macos => switch (arch) {
            .x86_64 => "wasmtime_c_api_x86_64_macos",
            .aarch64 => "wasmtime_c_api_aarch64_macos",
            else => null,
        },
        else => null,
    }) orelse std.debug.panic(
        "Unsupported target for wasmtime: {s}-{s}-{s}",
        .{ @tagName(arch), @tagName(os), @tagName(abi) },
    );
}

fn findSourceFiles(b: *std.Build, io: std.Io) ![]const []const u8 {
    var sources: std.ArrayList([]const u8) = .empty;

    var dir = try b.root.root_dir.handle.openDir(io, "lib/src", .{ .iterate = true });
    var iter = dir.iterate();
    defer dir.close(io);

    while (try iter.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const file = entry.name;
        const ext = std.fs.path.extension(file);
        if (std.mem.eql(u8, ext, ".c") and !std.mem.eql(u8, file, "lib.c")) {
            try sources.append(b.allocator, b.dupe(file));
        }
    }

    return sources.toOwnedSlice(b.allocator);
}
