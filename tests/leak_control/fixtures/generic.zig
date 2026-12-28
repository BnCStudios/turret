//! Must be refused: the same as `anytype`, with the type as a parameter.

pub fn check(comptime Gpa: type, gpa: Gpa, len: usize) bool {
    const copy = gpa.alloc(u8, len) catch return false;
    defer gpa.free(copy);
    return copy.len < 64;
}
