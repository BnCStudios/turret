//! Keeps a running total of spending at or below a cap.
//!
//! Amounts are whole numbers of any unit, such as cents or tokens.

const std = @import("std");

pub const Verdict = enum {
    allow,
    /// The amount, or one of the amounts of a batch, is 0.
    zero_amount,
    empty_batch,
    zero_cap,
    /// More than the cap was spent before.
    already_over,
    /// The amounts do not fit in what is left, however large their sum is.
    over_cap,
};

pub const Decision = struct {
    verdict: Verdict,
    /// What is left after an allowed spend, or what is still available after
    /// a denied one.
    remaining: u64,

    pub fn allowed(decision: Decision) bool {
        return decision.verdict == .allow;
    }
};

/// May `amount` be spent on top of `spent`? Reaching the cap exactly is fine.
pub fn check(amount: u64, spent: u64, cap: u64) Decision {
    return checkBatch(&.{amount}, spent, cap);
}

/// Allows all of the amounts together or none of them. An empty batch is
/// denied: it is more likely a mistake of the caller than a wish.
pub fn checkBatch(amounts: []const u64, spent: u64, cap: u64) Decision {
    if (cap == 0) return .{ .verdict = .zero_cap, .remaining = 0 };
    if (spent > cap) return .{ .verdict = .already_over, .remaining = 0 };
    const available = cap - spent;
    if (amounts.len == 0) return .{ .verdict = .empty_batch, .remaining = available };
    // Subtracting from what is left cannot overflow, unlike a sum.
    var left = available;
    for (amounts) |amount| {
        if (amount == 0) return .{ .verdict = .zero_amount, .remaining = available };
        if (amount > left) return .{ .verdict = .over_cap, .remaining = available };
        left -= amount;
    }
    return .{ .verdict = .allow, .remaining = left };
}

test "spend cap: verdicts" {
    const max = std.math.maxInt(u64);
    const cases = [_]struct { []const u64, u64, u64, Verdict, u64 }{
        .{ &.{40}, 60, 100, .allow, 0 },
        .{ &.{39}, 60, 100, .allow, 1 },
        .{ &.{41}, 60, 100, .over_cap, 40 },
        .{ &.{1}, 100, 100, .over_cap, 0 },
        .{ &.{1}, 101, 100, .already_over, 0 },
        .{ &.{0}, 60, 100, .zero_amount, 40 },
        .{ &.{1}, 0, 0, .zero_cap, 0 },
        .{ &.{0}, 0, 0, .zero_cap, 0 },
        .{ &.{max}, 0, max, .allow, 0 },
        .{ &.{max}, 1, max, .over_cap, max - 1 },
        .{ &.{max}, max, max, .over_cap, 0 },
        .{ &.{ 10, 20, 10 }, 60, 100, .allow, 0 },
        .{ &.{ 10, 20, 11 }, 60, 100, .over_cap, 40 },
        .{ &.{ 10, 0 }, 60, 100, .zero_amount, 40 },
        .{ &.{}, 60, 100, .empty_batch, 40 },
        // Sums that would wrap around to a small number.
        .{ &.{ max, 2 }, 0, 100, .over_cap, 100 },
        .{ &.{ 1, max }, 0, max, .over_cap, max },
        .{ &.{ 1 << 63, 1 << 63, 5 }, 0, max, .over_cap, max },
    };
    for (cases) |case| {
        const expected: Decision = .{ .verdict = case[3], .remaining = case[4] };
        try std.testing.expectEqual(expected, checkBatch(case[0], case[1], case[2]));
        if (case[0].len == 1) try std.testing.expectEqual(expected, check(case[0][0], case[1], case[2]));
    }
}

test "spend cap: agrees with wide arithmetic" {
    const max = std.math.maxInt(u64);
    const grid = [_]u64{ 0, 1, 2, 3, 5, max / 2, max / 2 + 1, max - 2, max - 1, max };
    for (grid) |cap| for (grid) |spent| for (grid) |a| for (grid) |b| for (grid) |c| {
        const amounts = [_]u64{ a, b, c };
        var total: u128 = spent;
        var valid = cap > 0;
        for (amounts, 1..) |amount, len| {
            total += amount;
            valid = valid and amount > 0;
            const decision = checkBatch(amounts[0..len], spent, cap);
            const allowed = valid and total <= cap;
            try std.testing.expectEqual(allowed, decision.allowed());
            const used = if (allowed) total else spent;
            try std.testing.expectEqual(if (used > cap) 0 else cap - used, decision.remaining);
        }
    };
}
