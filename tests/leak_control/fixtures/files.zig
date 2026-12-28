//! Must be refused: it looks at a file.

const std = @import("std");

pub fn check(path: []const u8) bool {
    std.Io.Dir.cwd().access(undefined, path, .{}) catch return false;
    return true;
}
