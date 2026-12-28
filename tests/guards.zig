//! A host that puts the guards of the library in front of its tools, and
//! scripts that try them out.

const std = @import("std");
const turret = @import("turret");
const testing = std.testing;
const guards = turret.guards;
const Call = turret.registry.Call;
const Data = turret.data.Data;
const Engine = turret.engine.Engine;
const Guard = turret.engine.Guard;

/// Every tool counts its calls, so that a test can tell whether it ran.
const Http = struct {
    pub const docs = .{ .get = "Fetch a page" };
    pub fn get(call: *Call, _: struct { url: []const u8 }) i64 {
        return count(call);
    }
};
const Files = struct {
    pub const docs = .{ .read = "Read a file", .remove = "Remove a file" };
    pub fn read(call: *Call, _: struct { path: []const u8 }) i64 {
        return count(call);
    }
    pub fn remove(call: *Call, _: struct { path: []const u8 }) i64 {
        return count(call);
    }
};
const Shop = struct {
    pub const docs = .{ .buy = "Spend money", .donate = "Give money, by default what is left over", .price = "Look up a price" };
    pub fn buy(call: *Call, _: struct { cents: i64 = 500 }) i64 {
        return count(call);
    }
    pub fn donate(call: *Call, _: struct { cents: ?i64 = null }) i64 {
        return count(call);
    }
    pub fn price(call: *Call) i64 {
        return count(call);
    }
};
const Store = struct {
    pub const docs = .{ .load = "Parse and store JSON text" };
    pub fn load(call: *Call, _: struct { json: []const u8 }) i64 {
        return count(call);
    }
};

fn count(call: *Call) i64 {
    const calls = call.context(i64);
    calls.* += 1;
    return calls.*;
}

/// What this host permits. It owns the state that the guards work on.
const Policy = struct {
    now_ms: u64 = 1_000_000,
    calls: guards.rate_window.FixedWindow = .{ .limit = 100, .window_ms = 1000 },
    spent: u64 = 0,

    fn guard(p: *Policy) Guard {
        return .{ .context = p, .check = check };
    }

    fn check(context: *anyopaque, _: std.mem.Allocator, attempt: Guard.Attempt) anyerror!Guard.Verdict {
        const p: *Policy = @ptrCast(@alignCast(context));
        const tool = guards.tool_call.checkTool(attempt.tool, .{
            .allow = &.{ "http.*", "files.*", "shop.*", "store.load" },
            .deny = &.{"files.remove"},
        });
        if (!tool.allowed()) return deny("ToolDenied", @tagName(tool));
        if (attempt.args.get("url")) |url| {
            const verdict = guards.tool_call.checkUrl(url.string, &.{"api.example.com"});
            if (!verdict.allowed()) return deny("UrlDenied", @tagName(verdict));
        }
        if (attempt.args.get("path")) |path| {
            const verdict = guards.tool_call.checkPath(path.string, "/srv/data");
            if (!verdict.allowed()) return deny("PathDenied", @tagName(verdict));
        }
        if (attempt.args.get("json")) |json| {
            const verdict = guards.json_depth.check(json.string, 3);
            if (!verdict.allowed()) return deny("JsonDenied", @tagName(verdict));
        }
        var spent = p.spent;
        if (std.mem.eql(u8, attempt.tool, "shop.buy") or std.mem.eql(u8, attempt.tool, "shop.donate")) {
            // The default of the tool is not in the record, and an optional
            // field can be null.
            const cents = attempt.args.get("cents") orelse .null;
            if (cents == .null) return deny("SpendDenied", "say how much");
            const amount = std.math.cast(u64, cents.int) orelse return deny("SpendDenied", "negative");
            const decision = guards.spend_cap.check(amount, p.spent, 1000);
            if (!decision.allowed()) return deny("SpendDenied", @tagName(decision.verdict));
            spent += amount;
        }
        // Last, so that a denied call uses up nothing.
        const rate = p.calls.take(p.now_ms, 1);
        if (!rate.allowed()) return deny("RateDenied", @tagName(rate.verdict));
        p.spent = spent;
        return .allow;
    }

    fn deny(code: []const u8, message: []const u8) Guard.Verdict {
        return .{ .deny = .{ .code = code, .message = message } };
    }
};

const Host = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    policy: Policy = .{},
    calls: i64 = 0,
    guard: [1]Guard = undefined,

    fn engine(h: *Host) Engine {
        h.guard = .{h.policy.guard()};
        return .{
            .gpa = testing.allocator,
            .registry = .init(.{ .http = Http, .files = Files, .shop = Shop, .store = Store }),
            .context = .of(&h.calls),
            .guards = &h.guard,
        };
    }

    /// Runs one call and expects that the tool ran.
    fn allows(h: *Host, call: []const u8) !void {
        const before = h.calls;
        const report = try h.engine().exec(h.arena.allocator(), call, .{});
        errdefer std.debug.print("denied: {s}\n", .{call});
        try testing.expect(report.outcome == .done);
        try testing.expectEqual(before + 1, h.calls);
    }

    /// Runs one call and expects that a guard stopped it.
    fn denies(h: *Host, call: []const u8, expected: []const u8) !void {
        const before = h.calls;
        const a = h.arena.allocator();
        const script = try std.fmt.allocPrint(a, "try {{ {s} }} catch e {{ return e.code + \" \" + e.message }}\n\"allowed\"", .{call});
        const report = try h.engine().exec(a, script, .{});
        const quoted = try std.fmt.allocPrint(a, "\"{s}\"", .{expected});
        try testing.expectEqualStrings(quoted, report.outcome.done);
        try testing.expectEqual(before, h.calls);
    }
};

test "tool names" {
    var h: Host = .{};
    defer h.arena.deinit();
    try h.allows("shop.price()");
    try h.denies("files.remove({ path: \"/srv/data/a\" })", "ToolDenied denied");
}

test "URLs" {
    var h: Host = .{};
    defer h.arena.deinit();
    try h.allows("http.get({ url: \"https://api.example.com/v1?q=1\" })");
    try h.denies("http.get({ url: \"https://api.example.com.evil.net/\" })", "UrlDenied host_not_allowed");
    try h.denies("http.get({ url: \"https://api.example.com@evil.net/\" })", "UrlDenied userinfo");
    try h.denies("http.get({ url: \"http://api.example.com/\" })", "UrlDenied bad_scheme");
}

test "paths" {
    var h: Host = .{};
    defer h.arena.deinit();
    try h.allows("files.read({ path: \"/srv/data/notes/a.txt\" })");
    try h.denies("files.read({ path: \"/srv/data/../../etc/passwd\" })", "PathDenied traversal");
    try h.denies("files.read({ path: \"/srv/database/a\" })", "PathDenied outside_root");
}

test "nesting of JSON text" {
    var h: Host = .{};
    defer h.arena.deinit();
    try h.allows("store.load({ json: \"[[[1]]]\" })");
    try h.denies("store.load({ json: \"[[[[1]]]]\" })", "JsonDenied too_deep");
}

test "a spend cap over several calls" {
    var h: Host = .{};
    defer h.arena.deinit();
    try h.allows("shop.buy({ cents: 600 })");
    try h.denies("shop.buy({ cents: 401 })", "SpendDenied over_cap");
    try h.denies("shop.buy({ cents: -1 })", "SpendDenied negative");
    try h.denies("shop.buy()", "SpendDenied say how much");
    try h.allows("shop.buy({ cents: 400 })");
    try testing.expectEqual(1000, h.policy.spent);
}

test "an amount in every form that a script can write" {
    var h: Host = .{};
    defer h.arena.deinit();
    try h.allows("shop.buy({ cents: 500.0 })");
    try testing.expectEqual(500, h.policy.spent);
    try h.denies("shop.buy({ cents: 501.0 })", "SpendDenied over_cap");
    try h.denies("shop.buy({ cents: 2.5 * 200.4 })", "SpendDenied over_cap");
    try h.denies("shop.donate({ cents: -1.0 })", "SpendDenied negative");
    try h.allows("shop.buy({ cents: 2.5 * 200 })");
    try testing.expectEqual(1000, h.policy.spent);
    try h.denies("shop.donate({ cents: 0.5 * 2 })", "SpendDenied over_cap");
    try h.denies("shop.donate({ cents: null })", "SpendDenied say how much");
    try h.denies("shop.donate({})", "SpendDenied say how much");
    try h.denies("shop.donate()", "SpendDenied say how much");
    try testing.expectEqual(1000, h.policy.spent);
}

test "a rate limit with the time of the host" {
    var h: Host = .{};
    defer h.arena.deinit();
    h.policy.calls.limit = 2;
    try h.allows("shop.price()");
    try h.allows("shop.buy({ cents: 10 })");
    try h.denies("shop.buy({ cents: 10 })", "RateDenied limited");
    try testing.expectEqual(10, h.policy.spent);
    h.policy.now_ms += 1000;
    try h.allows("shop.price()");
}

test "the same policy over MCP" {
    var h: Host = .{};
    defer h.arena.deinit();
    const a = h.arena.allocator();
    var server: turret.mcp.Server = .{ .engine = h.engine(), .store = .{ .gpa = testing.allocator }, .name = "guarded", .version = "1" };
    defer server.store.deinit();

    const cases = [_]struct { []const u8, []const u8, bool }{
        .{ "shop.price()", "1", true },
        .{ "files.remove({ path: \"a\" })", "ToolDenied", false },
        .{ "http.get({ url: \"https://api.example.com/\" })", "2", true },
        .{ "http.get({ url: \"https://127.0.0.1/\" })", "UrlDenied", false },
        .{ "files.read({ path: \"a.txt\" })", "3", true },
        .{ "files.read({ path: \"../a.txt\" })", "PathDenied", false },
        .{ "store.load({ json: \"{}\" })", "4", true },
        .{ "store.load({ json: \"[\" })", "JsonDenied", false },
        .{ "shop.buy({ cents: 1000 })", "5", true },
        .{ "shop.buy({ cents: 1 })", "SpendDenied", false },
    };
    for (cases) |case| {
        const script, const start, const allowed = case;
        try expectAnswer(a, &server, script, start, allowed);
    }
    h.policy.calls.limit = 5;
    try expectAnswer(a, &server, "shop.price()", "RateDenied", false);
    h.policy.now_ms += 1000;
    try expectAnswer(a, &server, "shop.price()", "6", true);
    try testing.expectEqual(6, h.calls);
}

fn expectAnswer(a: std.mem.Allocator, server: *turret.mcp.Server, script: []const u8, start: []const u8, allowed: bool) !void {
    var line: std.Io.Writer.Allocating = .init(a);
    try line.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"exec\",\"arguments\":{\"script\":");
    try turret.data.writeString(script, &line.writer);
    try line.writer.writeAll("}}}");
    const answer = try turret.data.parseJson(a, (try server.handle(a, line.written())).?);
    const result = answer.get("result").?;
    errdefer std.debug.print("wrong answer to {s}\n", .{script});
    try testing.expectEqual(!allowed, (result.get("isError") orelse Data{ .bool = false }).bool);
    try testing.expectStringStartsWith(result.get("content").?.list[0].get("text").?.string, start);
}
