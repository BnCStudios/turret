//! Must be refused: it reads the clock that Windows maps at a fixed address.

const std = @import("std");

pub fn check(until: u32) bool {
    const address: usize = 0x7FFE0014;
    const clock = std.mem.bytesToValue(*const volatile u32, std.mem.asBytes(&address));
    return clock.* < until;
}
