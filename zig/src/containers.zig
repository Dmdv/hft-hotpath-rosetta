//! Fixed-capacity containers: no heap, and no `memset` when they are created.

const std = @import("std");

/// Zig has no destructors: these containers copy elements out and drop them without a call. A
/// type with a `deinit` would leak, so it is rejected at compile time.
pub fn isPlainData(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| !@hasDecl(T, "deinit") and allPlainData(info.field_types),
        .@"union" => |info| !@hasDecl(T, "deinit") and allPlainData(info.field_types),
        .array => |info| isPlainData(info.child),
        .optional => |info| isPlainData(info.child),
        else => true,
    };
}

fn allPlainData(comptime types: []const type) bool {
    for (types) |T| if (!isPlainData(T)) return false;
    return true;
}

fn requirePlainData(comptime T: type) void {
    if (!isPlainData(T)) @compileError(@typeName(T) ++ " has a deinit, which the container would never call");
}

/// Vector with inline storage, the shape of C++26 `std::inplace_vector`.
pub fn InplaceVec(comptime T: type, comptime capacity: usize) type {
    comptime requirePlainData(T);
    return struct {
        const Self = @This();

        len: usize,
        buf: [capacity]T,

        /// Writes the length only; the slots stay undefined.
        pub inline fn init(v: *Self) void {
            v.len = 0;
        }

        pub inline fn push(v: *Self, value: T) error{Full}!void {
            if (v.len == capacity) return error.Full;
            v.pushAssumeCapacity(value);
        }

        pub inline fn pushAssumeCapacity(v: *Self, value: T) void {
            v.buf[v.len] = value;
            v.len += 1;
        }

        pub fn pop(v: *Self) ?T {
            if (v.len == 0) return null;
            v.len -= 1;
            return v.buf[v.len];
        }

        pub fn clear(v: *Self) void {
            v.len = 0;
        }

        pub inline fn slice(v: *const Self) []const T {
            return v.buf[0..v.len];
        }
    };
}

/// Pool of up to 64 objects with stable slots, the idea behind C++26 `std::hive`.
/// Insert and erase are O(1) and never move another element.
pub fn FixedHive(comptime T: type, comptime capacity: u7) type {
    comptime requirePlainData(T);
    comptime std.debug.assert(capacity >= 1 and capacity <= 64);
    return struct {
        const Self = @This();
        const all_free = @as(u64, std.math.maxInt(u64)) >> @intCast(64 - capacity);

        free: u64 = all_free,
        slots: [capacity]T = undefined,

        pub fn len(h: *const Self) usize {
            return capacity - @popCount(h.free);
        }

        /// Takes the lowest free slot and returns its handle.
        pub fn insert(h: *Self, value: T) error{Full}!usize {
            if (h.free == 0) return error.Full;
            const slot = @ctz(h.free);
            h.free &= h.free - 1;
            h.slots[slot] = value;
            return slot;
        }

        fn isLive(h: *const Self, slot: usize) bool {
            return slot < capacity and h.free >> @intCast(slot) & 1 == 0;
        }

        pub fn get(h: *const Self, slot: usize) ?*const T {
            return if (h.isLive(slot)) &h.slots[slot] else null;
        }

        pub fn erase(h: *Self, slot: usize) ?T {
            if (!h.isLive(slot)) return null;
            h.free |= @as(u64, 1) << @intCast(slot);
            return h.slots[slot];
        }
    };
}
