//! Must be refused: it looks at a file.

const std = @import("std");

pub fn check(io: anytype, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}
