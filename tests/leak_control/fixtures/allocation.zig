//! Must be refused: it allocates, and never names the type `Allocator`.

const std = @import("std");

const join = std.mem.join;

pub fn check(gpa: anytype, parts: []const []const u8) bool {
    const joined = join(gpa, ".", parts) catch return false;
    defer gpa.free(joined);
    return joined.len < 64;
}
