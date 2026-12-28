//! Compiles every public declaration of the guards for a target that has no
//! operating system.

const std = @import("std");
const guards = @import("guards");

comptime {
    @setEvalBranchQuota(100_000);
    analyse(guards);
}

/// `std.testing.refAllDecls` does nothing outside of tests, and does not look
/// into types.
fn analyse(comptime T: type) void {
    for (std.meta.declarations(T)) |name| {
        _ = &@field(T, name);
        if (@TypeOf(@field(T, name)) == type) switch (@typeInfo(@field(T, name))) {
            .@"struct", .@"enum", .@"union", .@"opaque" => analyse(@field(T, name)),
            else => {},
        };
    }
}
