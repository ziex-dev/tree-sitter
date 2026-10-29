// Allocator for wasm32-wasi, where Zig no longer bundles a libc
// (https://codeberg.org/ziglang/zig/issues/30977). String and wctype functions
// come from libzigc, stdio from stdio.c.

const std = @import("std");

const allocator = std.heap.wasm_allocator;
const alignment: std.mem.Alignment = .@"16";
const header_len = alignment.toByteUnits();

comptime {
    for (.{ "malloc", "calloc", "realloc", "free", "abort" }) |name| {
        @export(&@field(@This(), name), .{ .name = name, .linkage = .weak, .visibility = .hidden });
    }
}

// The allocation size is stored just before the returned pointer.
fn allocation(ptr: *anyopaque) []align(header_len) u8 {
    const base: [*]align(header_len) u8 = @alignCast(@as([*]u8, @ptrCast(ptr)) - header_len);
    return base[0..@as(*usize, @ptrCast(base)).*];
}

fn finish(mem: []align(header_len) u8) *anyopaque {
    @as(*usize, @ptrCast(mem.ptr)).* = mem.len;
    return mem.ptr + header_len;
}

fn malloc(size: usize) callconv(.c) ?*anyopaque {
    const len = std.math.add(usize, size, header_len) catch return null;
    return finish(allocator.alignedAlloc(u8, alignment, len) catch return null);
}

fn calloc(count: usize, size: usize) callconv(.c) ?*anyopaque {
    const n = std.math.mul(usize, count, size) catch return null;
    const ptr = malloc(n) orelse return null;
    @memset(@as([*]u8, @ptrCast(ptr))[0..n], 0);
    return ptr;
}

fn realloc(ptr: ?*anyopaque, size: usize) callconv(.c) ?*anyopaque {
    const old = allocation(ptr orelse return malloc(size));
    const len = std.math.add(usize, size, header_len) catch return null;
    return finish(allocator.realloc(old, len) catch return null);
}

fn free(ptr: ?*anyopaque) callconv(.c) void {
    allocator.free(allocation(ptr orelse return));
}

fn abort() callconv(.c) noreturn {
    @trap();
}
