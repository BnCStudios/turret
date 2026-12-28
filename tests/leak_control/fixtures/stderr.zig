//! Must be refused: outside of a test, a failed expectation prints to stderr.

const std = @import("std");

pub fn check(amount: u64, cap: u64) bool {
    std.testing.expectEqual(cap, amount) catch return false;
    return true;
}
