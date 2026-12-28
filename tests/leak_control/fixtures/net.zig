//! Must be refused: it needs the network.

const std = @import("std");

pub fn check(address: []const u8) bool {
    _ = std.Io.net.IpAddress.parse(address, 443) catch return false;
    return true;
}
