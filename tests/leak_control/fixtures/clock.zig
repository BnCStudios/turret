//! Must be refused, and does not compile without an operating system either:
//! it reads the wall clock.

const std = @import("std");

pub fn check(until_ns: i96) bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    return std.Io.Clock.real.now(io).nanoseconds < until_ns;
}
