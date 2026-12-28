//! Must be refused: a second name for `std` would get around the list.

const std = @import("std");
const other = std;

pub fn check(io: anytype, path: []const u8) bool {
    other.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}
