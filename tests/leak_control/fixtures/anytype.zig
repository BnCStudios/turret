//! Must be refused: the caller can hand it an allocator.

pub fn check(gpa: anytype, len: usize) bool {
    const copy = gpa.alloc(u8, len) catch return false;
    defer gpa.free(copy);
    return copy.len < 64;
}
