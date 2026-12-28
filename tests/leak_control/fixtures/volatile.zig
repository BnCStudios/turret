//! Must be refused: it reads memory that something else changes.

pub fn check(clock: *const volatile u32, until: u32) bool {
    return clock.* < until;
}
