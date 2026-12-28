//! Must be refused: it reads the state of the process.

const std = @import("std");

pub fn check() bool {
    return std.process.getBaseAddress() != 0;
}
