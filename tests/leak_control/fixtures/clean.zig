//! Must pass both checks. It mentions std.Io.Dir only in a comment.

const std = @import("std");

pub const Verdict = enum(u8) { allow, deny };

pub fn check(name: []const u8) Verdict {
    var letters: usize = 0;
    for (name) |c| letters += @intFromBool(std.ascii.isAlphabetic(c));
    std.debug.assert(letters <= name.len);
    return if (letters == name.len) .allow else .deny;
}

test check {
    try std.testing.expectEqual(Verdict.deny, check("std.net"));
}
