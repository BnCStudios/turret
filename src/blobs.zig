//! Keeps the binary results of tools, such as pictures.
//!
//! A script holds only the name of a blob, which is text and costs almost
//! nothing. The bytes go to the caller of the script if its result contains
//! the name.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Data = @import("data.zig").Data;

pub const Name = [PREFIX.len + 32]u8;
const PREFIX = "blob:";

pub const Blob = struct {
    /// Depends only on the contents, so a script gets the same name whenever
    /// it runs. It is also a URI.
    name: Name,
    /// For example `image/png`.
    media_type: []const u8,
    bytes: []const u8,
};

/// When it is full, the oldest blob makes room. The name of a blob that is
/// gone is ordinary text.
pub const Blobs = struct {
    gpa: Allocator,
    entries: std.ArrayList(Blob) = .empty,
    size: usize = 0,
    /// For all blobs together.
    max_bytes: usize = 16 << 20,
    max_count: usize = 256,

    pub fn deinit(b: *Blobs) void {
        for (b.entries.items) |blob| b.free(blob);
        b.entries.deinit(b.gpa);
        b.* = undefined;
    }

    /// Stores a copy. The same contents again count as new.
    pub fn put(b: *Blobs, media_type: []const u8, bytes: []const u8) error{ BlobTooLarge, OutOfMemory }!Name {
        if (bytes.len > b.max_bytes or b.max_count == 0) return error.BlobTooLarge;
        const name = nameOf(media_type, bytes);
        const copy: Blob = copy: {
            const own_type = try b.gpa.dupe(u8, media_type);
            errdefer b.gpa.free(own_type);
            break :copy .{ .name = name, .media_type = own_type, .bytes = try b.gpa.dupe(u8, bytes) };
        };
        errdefer b.free(copy);
        try b.entries.ensureUnusedCapacity(b.gpa, 1);
        if (b.indexOf(name)) |index| b.drop(index);
        while (b.entries.items.len >= b.max_count or b.size + bytes.len > b.max_bytes) b.drop(0);
        b.entries.appendAssumeCapacity(copy);
        b.size += bytes.len;
        return name;
    }

    /// Valid until the next `put`.
    pub fn get(b: *const Blobs, name: []const u8) ?Blob {
        if (name.len != @sizeOf(Name) or !std.mem.startsWith(u8, name, PREFIX)) return null;
        return b.entries.items[b.indexOf(name[0..@sizeOf(Name)].*) orelse return null];
    }

    /// Adds a copy of every blob that a string in `data` names, unless `out`
    /// has it already. `data` must not be nested deeper than `MAX_DEPTH`.
    pub fn collect(b: *const Blobs, arena: Allocator, data: Data, out: *std.ArrayList(Blob)) error{OutOfMemory}!void {
        switch (data) {
            .string => |text| {
                const blob = b.get(text) orelse return;
                for (out.items) |known| if (std.mem.eql(u8, &known.name, &blob.name)) return;
                try out.append(arena, .{
                    .name = blob.name,
                    .media_type = try arena.dupe(u8, blob.media_type),
                    .bytes = try arena.dupe(u8, blob.bytes),
                });
            },
            .list => |items| for (items) |item| try b.collect(arena, item, out),
            .record => |fields| for (fields) |field| try b.collect(arena, field.value, out),
            else => {},
        }
    }

    fn indexOf(b: *const Blobs, name: Name) ?usize {
        for (b.entries.items, 0..) |blob, i| if (std.mem.eql(u8, &blob.name, &name)) return i;
        return null;
    }

    fn drop(b: *Blobs, index: usize) void {
        const blob = b.entries.orderedRemove(index);
        b.size -= blob.bytes.len;
        b.free(blob);
    }

    fn free(b: *Blobs, blob: Blob) void {
        b.gpa.free(blob.media_type);
        b.gpa.free(blob.bytes);
    }

    fn nameOf(media_type: []const u8, bytes: []const u8) Name {
        var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, media_type.len, .little);
        hash.update(&length);
        hash.update(media_type);
        hash.update(bytes);
        var digest: [32]u8 = undefined;
        hash.final(&digest);
        return (PREFIX ++ std.fmt.bytesToHex(digest[0..16], .lower)).*;
    }
};

const testing = std.testing;

fn expectBytes(expected: []const u8, blob: ?Blob) !void {
    try testing.expectEqualStrings(expected, if (blob) |found| found.bytes else "nothing");
}

test "blobs make room for newer ones" {
    var blobs: Blobs = .{ .gpa = testing.allocator, .max_bytes = 10, .max_count = 3 };
    defer blobs.deinit();
    const a = try blobs.put("t", "aaaa");
    const b = try blobs.put("t", "bbbb");
    try testing.expectEqual(a, try blobs.put("t", "aaaa"));
    try testing.expectEqual(8, blobs.size);
    // `b` is the oldest now.
    const c = try blobs.put("t", "cccc");
    try testing.expectEqual(null, blobs.get(&b));
    try expectBytes("aaaa", blobs.get(&a));
    try testing.expectError(error.BlobTooLarge, blobs.put("t", "12345678901"));
    try expectBytes("cccc", blobs.get(&c));

    _ = try blobs.put("t", "d");
    _ = try blobs.put("t", "e");
    try testing.expectEqual(3, blobs.entries.items.len);
    try testing.expectEqual(null, blobs.get(&a));
    try testing.expectEqual(null, blobs.get("blob:"));
}

test "the type is part of the name" {
    var blobs: Blobs = .{ .gpa = testing.allocator };
    defer blobs.deinit();
    const names = [_]Name{ try blobs.put("a", "bc"), try blobs.put("ab", "c"), try blobs.put("a", "b") };
    for (names, 0..) |name, i| for (names[i + 1 ..]) |other| try testing.expect(!std.mem.eql(u8, &name, &other));
}

fn putTwice(gpa: Allocator) !void {
    var blobs: Blobs = .{ .gpa = gpa, .max_count = 1 };
    defer blobs.deinit();
    _ = try blobs.put("t", "one");
    _ = try blobs.put("t", "two");
}

test "blobs without memory" {
    try testing.checkAllAllocationFailures(testing.allocator, putTwice, .{});
}
