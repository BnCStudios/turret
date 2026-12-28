//! Rate limits that take the time from their caller.
//!
//! Times are milliseconds from any fixed start, such as the Unix epoch. The
//! caller owns the state. `check` only looks, and `take` changes the state if
//! it allows the call. Neither is safe to call from two threads at once.

const std = @import("std");

pub const Verdict = enum {
    allow,
    /// Too much was used. `retry_after_ms` says how long to wait.
    limited,
    /// `now_ms` is before the last allowed call.
    clock_rewind,
    zero_cost,
    /// The cost is more than the limit can ever allow.
    over_capacity,
    /// A limit, period or rate is 0, or the state is impossible.
    bad_config,
};

pub const Decision = struct {
    verdict: Verdict,
    /// What can still be used at this time, after an allowed call.
    remaining: u64 = 0,
    /// The same call is allowed after exactly this wait, and no earlier, if
    /// nothing else is taken. Null if the call is allowed now, or if waiting
    /// cannot help.
    retry_after_ms: ?u64 = null,

    pub fn allowed(decision: Decision) bool {
        return decision.verdict == .allow;
    }
};

/// Allows `limit` per window. Windows start at multiples of `window_ms`, so
/// up to twice the limit can pass around the border of two windows.
pub const FixedWindow = struct {
    limit: u64,
    window_ms: u64,
    /// What was used in the window of `last_ms`.
    used: u64 = 0,
    /// The time of the last allowed call.
    last_ms: u64 = 0,

    pub fn check(window: FixedWindow, now_ms: u64, cost: u64) Decision {
        if (window.limit == 0 or window.window_ms == 0) return .{ .verdict = .bad_config };
        const rewind = now_ms < window.last_ms;
        const time = @max(now_ms, window.last_ms);
        const same = time / window.window_ms == window.last_ms / window.window_ms;
        const left = if (same) window.limit -| window.used else window.limit;
        const remaining = if (rewind) 0 else left;
        if (cost == 0) return .{ .verdict = .zero_cost, .remaining = remaining };
        if (cost > window.limit) return .{ .verdict = .over_capacity, .remaining = remaining };
        const wait = if (cost <= left) 0 else window.window_ms - time % window.window_ms;
        if (rewind or wait > 0) return .{
            .verdict = if (rewind) .clock_rewind else .limited,
            .remaining = remaining,
            .retry_after_ms = waitUntil(@as(u128, time) + wait, now_ms),
        };
        return .{ .verdict = .allow, .remaining = left - cost };
    }

    pub fn take(window: *FixedWindow, now_ms: u64, cost: u64) Decision {
        const decision = window.check(now_ms, cost);
        if (decision.allowed()) {
            window.used = window.limit - decision.remaining;
            window.last_ms = now_ms;
        }
        return decision;
    }
};

/// Holds up to `capacity` tokens and gains `refill_tokens` every `refill_ms`,
/// spread evenly over that time.
///
/// By default the bucket is empty at time 0. With a clock that is far from 0,
/// it is therefore full at the first call.
pub const TokenBucket = struct {
    capacity: u64,
    refill_tokens: u64,
    refill_ms: u64,
    /// Whole tokens at `last_refill_ms`.
    tokens: u64 = 0,
    /// The part of a token on top of `tokens`, in units of 1 / `refill_ms`.
    /// Without it, frequent calls would lose what had not made a whole token.
    fraction: u64 = 0,
    last_refill_ms: u64 = 0,

    const Level = struct { tokens: u64, fraction: u64 };

    /// What the bucket holds at `time`, which is not before the last refill.
    fn levelAt(bucket: TokenBucket, time: u64) Level {
        const gained = @as(u128, time - bucket.last_refill_ms) * bucket.refill_tokens + bucket.fraction;
        const tokens = gained / bucket.refill_ms + bucket.tokens;
        if (tokens >= bucket.capacity) return .{ .tokens = bucket.capacity, .fraction = 0 };
        return .{ .tokens = @intCast(tokens), .fraction = @intCast(gained % bucket.refill_ms) };
    }

    pub fn check(bucket: TokenBucket, now_ms: u64, cost: u64) Decision {
        if (bucket.capacity == 0 or bucket.refill_tokens == 0 or bucket.refill_ms == 0 or
            bucket.fraction >= bucket.refill_ms) return .{ .verdict = .bad_config };
        const rewind = now_ms < bucket.last_refill_ms;
        const time = @max(now_ms, bucket.last_refill_ms);
        const level = bucket.levelAt(time);
        const remaining = if (rewind) 0 else level.tokens;
        if (cost == 0) return .{ .verdict = .zero_cost, .remaining = remaining };
        if (cost > bucket.capacity) return .{ .verdict = .over_capacity, .remaining = remaining };
        var ready: u128 = time;
        if (cost > level.tokens) {
            const missing = @as(u128, cost - level.tokens) * bucket.refill_ms - level.fraction;
            ready += (missing - 1) / bucket.refill_tokens + 1;
        }
        if (ready > now_ms) return .{
            .verdict = if (rewind) .clock_rewind else .limited,
            .remaining = remaining,
            .retry_after_ms = waitUntil(ready, now_ms),
        };
        return .{ .verdict = .allow, .remaining = level.tokens - cost };
    }

    pub fn take(bucket: *TokenBucket, now_ms: u64, cost: u64) Decision {
        const decision = bucket.check(now_ms, cost);
        if (decision.allowed()) {
            bucket.fraction = bucket.levelAt(now_ms).fraction;
            bucket.tokens = decision.remaining;
            bucket.last_refill_ms = now_ms;
        }
        return decision;
    }
};

/// Null if the clock cannot reach `ready`.
fn waitUntil(ready: u128, now_ms: u64) ?u64 {
    return if (ready > std.math.maxInt(u64)) null else @intCast(ready - now_ms);
}

const max = std.math.maxInt(u64);

fn decided(verdict: Verdict, remaining: u64, retry_after_ms: ?u64) Decision {
    return .{ .verdict = verdict, .remaining = remaining, .retry_after_ms = retry_after_ms };
}

const Limiter = union(enum) { window: FixedWindow, bucket: TokenBucket };

/// A denied call must stay denied until one ms before the promised time.
fn retryIsExact(limiter: Limiter, now_ms: u64, cost: u64) bool {
    switch (limiter) {
        inline else => |l| {
            const ready = now_ms + l.check(now_ms, cost).retry_after_ms.?;
            return !l.check(ready - 1, cost).allowed() and l.check(ready, cost).allowed();
        },
    }
}

test "fixed window: limits, borders and rewinds" {
    var window: FixedWindow = .{ .limit = 3, .window_ms = 100 };
    try std.testing.expectEqual(decided(.allow, 1, null), window.take(1050, 2));
    try std.testing.expectEqual(decided(.limited, 1, 40), window.take(1060, 2));
    try std.testing.expectEqual(decided(.allow, 0, null), window.take(1099, 1));
    try std.testing.expectEqual(decided(.limited, 0, 1), window.take(1099, 1));
    try std.testing.expect(retryIsExact(.{ .window = window }, 1099, 3));
    try std.testing.expectEqual(decided(.zero_cost, 0, null), window.take(1099, 0));
    try std.testing.expectEqual(decided(.over_capacity, 0, null), window.take(1099, 4));
    // Waiting out a rewind also has to wait for the next window.
    try std.testing.expectEqual(decided(.clock_rewind, 0, 50), window.take(1050, 1));
    try std.testing.expectEqual(decided(.clock_rewind, 0, 1100), window.take(0, 1));
    try std.testing.expect(retryIsExact(.{ .window = window }, 0, 1));
    // `check` and denied calls left the state alone.
    const before = window;
    try std.testing.expectEqual(decided(.allow, 2, null), window.check(1100, 1));
    try std.testing.expectEqual(before, window);
    try std.testing.expectEqual(decided(.allow, 0, null), window.take(1100, 3));
    try std.testing.expectEqual(decided(.clock_rewind, 0, 101), window.take(1099, 3));
}

test "fixed window: extreme values" {
    try std.testing.expectEqual(decided(.bad_config, 0, null), (FixedWindow{ .limit = 0, .window_ms = 1 }).check(5, 1));
    try std.testing.expectEqual(decided(.bad_config, 0, null), (FixedWindow{ .limit = 1, .window_ms = 0 }).check(5, 1));
    var window: FixedWindow = .{ .limit = max, .window_ms = max - 1 };
    try std.testing.expectEqual(decided(.allow, 0, null), window.take(max, max));
    // The next window starts after the last time there is.
    try std.testing.expectEqual(decided(.limited, 0, null), window.take(max, 1));
    // A limit that was lowered below what is used.
    const lowered: FixedWindow = .{ .limit = 2, .window_ms = 10, .used = 9 };
    try std.testing.expectEqual(decided(.limited, 0, 10), lowered.check(0, 1));
}

test "token bucket: verdicts" {
    // One token every 2.5 ms.
    var bucket: TokenBucket = .{ .capacity = 5, .refill_tokens = 2, .refill_ms = 5, .tokens = 5, .last_refill_ms = 100 };
    try std.testing.expectEqual(decided(.allow, 1, null), bucket.take(100, 4));
    try std.testing.expectEqual(decided(.limited, 1, 3), bucket.take(100, 2));
    try std.testing.expect(retryIsExact(.{ .bucket = bucket }, 100, 2));
    try std.testing.expect(retryIsExact(.{ .bucket = bucket }, 101, 5));
    try std.testing.expectEqual(decided(.zero_cost, 1, null), bucket.take(100, 0));
    try std.testing.expectEqual(decided(.over_capacity, 1, null), bucket.take(100, 6));
    try std.testing.expectEqual(decided(.clock_rewind, 0, 1), bucket.take(99, 1));
    try std.testing.expectEqual(decided(.clock_rewind, 0, 103), bucket.take(0, 2));
    try std.testing.expect(retryIsExact(.{ .bucket = bucket }, 0, 2));
    const before = bucket;
    try std.testing.expectEqual(decided(.allow, 4, null), bucket.check(max, 1));
    try std.testing.expectEqual(before, bucket);

    try std.testing.expectEqual(decided(.bad_config, 0, null), (TokenBucket{ .capacity = 0, .refill_tokens = 1, .refill_ms = 1 }).check(9, 1));
    try std.testing.expectEqual(decided(.bad_config, 0, null), (TokenBucket{ .capacity = 1, .refill_tokens = 0, .refill_ms = 1 }).check(9, 1));
    try std.testing.expectEqual(decided(.bad_config, 0, null), (TokenBucket{ .capacity = 1, .refill_tokens = 1, .refill_ms = 0 }).check(9, 1));
    try std.testing.expectEqual(decided(.bad_config, 0, null), (TokenBucket{ .capacity = 1, .refill_tokens = 1, .refill_ms = 2, .fraction = 2 }).check(9, 1));
}

test "token bucket: extreme values" {
    var fast: TokenBucket = .{ .capacity = max, .refill_tokens = max, .refill_ms = 1, .tokens = max };
    try std.testing.expectEqual(decided(.allow, 0, null), fast.take(max, max));
    try std.testing.expectEqual(decided(.limited, 0, null), fast.take(max, 1));
    const slow: TokenBucket = .{ .capacity = max, .refill_tokens = 1, .refill_ms = max };
    try std.testing.expectEqual(decided(.limited, 0, max), slow.check(0, 1));
    try std.testing.expectEqual(decided(.limited, 0, null), slow.check(0, 2));
    try std.testing.expectEqual(decided(.limited, 0, null), slow.check(1, max));
    try std.testing.expectEqual(decided(.allow, 0, null), slow.check(max, 1));
    // More tokens than a lowered capacity.
    const lowered: TokenBucket = .{ .capacity = 2, .refill_tokens = 1, .refill_ms = 1, .tokens = 9 };
    try std.testing.expectEqual(decided(.over_capacity, 2, null), lowered.check(0, 3));
}

test "token bucket: many small steps refill as much as one large step" {
    // Every other token is taken with a third of the next one in the bucket.
    const start: TokenBucket = .{ .capacity = 2000, .refill_tokens = 2, .refill_ms = 3 };
    try std.testing.expectEqual(decided(.allow, 0, null), start.check(3000, 2000));
    var bucket = start;
    var taken: u64 = 0;
    for (0..3001) |now| taken += @intFromBool(bucket.take(now, 1).allowed());
    try std.testing.expectEqual(2000, taken);
}

test "token bucket: agrees with a model that moves one ms at a time" {
    for (1..4) |capacity| for (1..4) |refill_tokens| for (1..6) |refill_ms| for (0..256) |calls| {
        var bucket: TokenBucket = .{ .capacity = capacity, .refill_tokens = refill_tokens, .refill_ms = refill_ms };
        // The model counts in units of 1 / refill_ms tokens.
        var level: u64 = 0;
        for (0..8) |now| {
            if (now > 0) level = @min(level + refill_tokens, capacity * refill_ms);
            const cost = 1 + now % capacity;
            const decision = if (calls >> @intCast(now) & 1 == 1) bucket.take(now, cost) else bucket.check(now, cost);
            if (level < cost * refill_ms) {
                var wait: u64 = 0;
                while (level + wait * refill_tokens < cost * refill_ms) wait += 1;
                try std.testing.expectEqual(decided(.limited, level / refill_ms, wait), decision);
                continue;
            }
            const after = level - cost * refill_ms;
            try std.testing.expectEqual(decided(.allow, after / refill_ms, null), decision);
            if (calls >> @intCast(now) & 1 == 1) level = after;
        }
    };
}
