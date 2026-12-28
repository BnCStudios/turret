//! Runs scripts against a registry.
//!
//! The virtual machine stops at every capability call. The engine checks the
//! arguments, runs the tool and hands back the result. When a tool has to
//! wait, the engine returns a snapshot instead, and `open` continues from it,
//! in this process or in another one. The engine itself does no I/O.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const blobs_module = @import("blobs.zig");
const Blob = blobs_module.Blob;
const Blobs = blobs_module.Blobs;
const bytecode = @import("bytecode.zig");
const compiler = @import("compiler.zig");
const data_module = @import("data.zig");
const Data = data_module.Data;
const Diagnostic = @import("diagnostic.zig").Diagnostic;
const registry_module = @import("registry.zig");
const Registry = registry_module.Registry;
const Secrets = registry_module.Secrets;
const snapshot = @import("snapshot.zig");
const types = @import("types.zig");
const vm_module = @import("vm.zig");
const Vm = vm_module.Vm;

pub const Limits = vm_module.Limits;

/// What a run came to.
pub const Report = struct {
    outcome: Outcome,
    /// Lines logged since the script started or was resumed.
    logs: []const []const u8 = &.{},
    gas_used: u64 = 0,
    /// The blobs whose names are values in the result, each of them once.
    attachments: []const Blob = &.{},

    pub const Outcome = union(enum) {
        /// The result as JSON.
        done: []const u8,
        suspended: Suspended,
        /// What went wrong and where, for the author of the script.
        failed: []const u8,
    };
};

pub const Suspended = struct {
    /// Everything needed to continue. Whoever can write it controls the
    /// script, so protect it, or set `Engine.key`.
    snapshot: []const u8,
    /// Names the event that brings the result.
    wait_key: []const u8,
    /// The tool that waits. Its return type is the type of the answer.
    capability: types.Signature,
};

/// The answer to the tool a script waits for.
pub const Answer = union(enum) {
    value: Data,
    /// The work failed. The script sees an error it can catch.
    failed: []const u8,
    /// Like `failed`, with a code other than `ToolFailed`.
    raised: registry_module.Reply.Failure,
};

/// A rule of the host that every tool call has to pass before the tool runs.
pub const Guard = struct {
    context: *anyopaque,
    /// Decides one call. What it allocates from `arena` lives as long as the
    /// call. An error is a denial, so that a broken guard lets nothing
    /// through; only `OutOfMemory` ends the run instead.
    check: *const fn (context: *anyopaque, arena: Allocator, attempt: Attempt) anyerror!Verdict,

    /// The call that a script wants to make.
    pub const Attempt = struct {
        /// The full name, such as `git.log`.
        tool: []const u8,
        /// The record that the tool will get. Each value has the form that the
        /// signature declares: an `int` is always `.int`, also if the script
        /// wrote `500.0`, and a `float` is always `.float`. An `any` keeps the
        /// form that the script gave it.
        ///
        /// An optional field is `.null` if the script passed null. A field that
        /// the script left out is missing, also if the tool has a default for
        /// it. Secrets are handles.
        args: Data,
    };

    pub const Verdict = union(enum) {
        allow,
        /// The script sees this as an error it can catch.
        deny: registry_module.Reply.Failure,
    };
};

pub const Engine = struct {
    gpa: Allocator,
    registry: Registry,
    secrets: *const Secrets = &Secrets.none,
    /// State of the host, for `Call.context`.
    context: ?registry_module.Context = null,
    /// Keeps the binary results of tools, for `Call.attach`.
    blobs: ?*Blobs = null,
    /// Asked in order before each tool call. The first denial wins, and then
    /// neither the tool nor a later guard runs. The guards before it have run,
    /// so put those that count or charge last.
    guards: []const Guard = &.{},
    /// No script gets more than this, whatever it asks for.
    max_limits: Limits = .{ .gas = 100_000_000, .memory = 16 << 20 },
    /// Longest result, in bytes of JSON, and longest log.
    max_result: usize = 256 * 1024,
    /// Authenticates snapshots. Without it, they are only checked for damage.
    key: ?*const [32]u8 = null,

    pub const Opened = union(enum) {
        session: Session,
        /// Why the script cannot run. Nothing has happened yet, so a snapshot
        /// can be tried again.
        rejected: []const u8,
    };

    /// Compiles and runs a script. The report is allocated from `arena`.
    pub fn exec(e: *const Engine, arena: Allocator, source: []const u8, limits: Limits) error{OutOfMemory}!Report {
        const module = switch (try compiler.compile(arena, source, e.registry.signatures)) {
            .module => |module| module,
            .failed => |diagnostic| return .{ .outcome = .{ .failed = try render(arena, source, diagnostic) } },
        };
        const allowed: Limits = .{
            .gas = @min(limits.gas, e.max_limits.gas),
            .memory = @min(limits.memory, e.max_limits.memory),
            .frames = @min(limits.frames, e.max_limits.frames),
            .stack = @min(limits.stack, e.max_limits.stack),
        };
        const main = module.functions[0];
        // Must not look as if the host had no memory.
        if (1 + @as(usize, main.locals) + main.max_depth > allowed.stack) return .{ .outcome = .{
            .failed = "LimitExceeded: the script has too many variables\nhint: keep the values in a list or a record",
        } };
        var session: Session = .{ .engine = e, .source = source, .vm = try .init(e.gpa, &module, allowed) };
        defer session.deinit();
        return session.run(arena);
    }

    /// Checks a snapshot and the answer for it, without running anything.
    ///
    /// Running a snapshot twice repeats its side effects. A host that wants
    /// each to run once must discard it between `open` and `Session.run`.
    ///
    /// Without an answer, the session needs one from `Session.provide` before
    /// it can run. This lets a host check a snapshot before it does the work
    /// that the script waits for.
    pub fn open(e: *const Engine, arena: Allocator, bytes: []const u8, wait_key: []const u8, answer: ?Answer) error{OutOfMemory}!Opened {
        var why: Writer.Allocating = .init(arena);
        const session = e.openChecked(arena, bytes, wait_key, answer, &why.writer) catch |err| return .{ .rejected = switch (err) {
            error.OutOfMemory, error.WriteFailed, error.TypeMismatch, error.NumberNotFinite, error.NestingTooDeep => |refused| try refusal(refused, &why),
            error.WrongWaitKey => "this script waits for something else; pass the wait key that came with the snapshot",
            error.ProgramMismatch => "the tools of this host changed since the script was suspended; run the script again",
            error.UnsupportedVersion => "the snapshot is from another version of this engine; run the script again",
            error.LimitsExceeded => "the snapshot needs more resources than this host allows",
            error.Truncated, error.BadMagic, error.ChecksumMismatch, error.InvalidSnapshot => "the snapshot is damaged or was not made by this host",
        } };
        return .{ .session = session };
    }

    const AnswerError = types.CheckError || Secrets.CleanError;
    const OpenError = snapshot.Error || AnswerError;

    fn refusal(err: AnswerError, why: *Writer.Allocating) error{OutOfMemory}![]const u8 {
        return switch (err) {
            error.OutOfMemory, error.WriteFailed => error.OutOfMemory,
            error.TypeMismatch => why.written(),
            error.NumberNotFinite, error.NestingTooDeep => "the value is nested too deeply, or has a number that is not finite",
        };
    }

    fn openChecked(e: *const Engine, arena: Allocator, bytes: []const u8, wait_key: []const u8, answer: ?Answer, why: *Writer) OpenError!Session {
        const opened = try snapshot.open(bytes, e.key);
        const module = try arena.create(bytecode.Module);
        module.* = switch (try compiler.compile(arena, opened.source, e.registry.signatures)) {
            .module => |compiled| compiled,
            .failed => return error.ProgramMismatch,
        };
        var vm = try snapshot.thaw(e.gpa, opened, module, e.registry.signatures, wait_key, e.max_limits);
        errdefer vm.deinit();
        const pending = vm.pending orelse return error.InvalidSnapshot;
        const signature = e.registry.signatures[module.capabilities[pending].index];
        const accepted = if (answer) |given| try e.accept(arena, signature, given, why) else null;
        const logged = (try vm.logs(arena)).len;
        return .{ .engine = e, .source = opened.source, .vm = vm, .answer = accepted, .waits_for = signature, .logged = logged };
    }

    fn accept(e: *const Engine, arena: Allocator, signature: types.Signature, answer: Answer, why: *Writer) AnswerError!Answer {
        const clean: Answer = switch (answer) {
            .value => |value| .{ .value = try e.secrets.clean(arena, value) },
            .failed => |message| .{ .failed = try e.secrets.cleanText(arena, message) },
            .raised => |failure| .{ .raised = .{
                .code = try e.secrets.cleanText(arena, failure.code),
                .message = try e.secrets.cleanText(arena, failure.message),
            } },
        };
        if (clean == .value) types.check(signature.returns, clean.value, "value", why) catch |err| {
            try why.print("; the script waits for the result of {f}", .{signature});
            return err;
        };
        return clean;
    }

    /// Asks the guards. Returns why the tool must not run, or null if it may.
    fn denial(e: *const Engine, arena: Allocator, attempt: Guard.Attempt) error{OutOfMemory}!?registry_module.Reply.Failure {
        for (e.guards) |guard| {
            const verdict = guard.check(guard.context, arena, attempt) catch |err| switch (err) {
                error.OutOfMemory => |oom| return oom,
                else => Guard.Verdict{ .deny = .{
                    .code = "GuardFailed",
                    .message = try std.fmt.allocPrint(arena, "`{s}` was not called, because a guard failed: {s}", .{ attempt.tool, @errorName(err) }),
                } },
            };
            switch (verdict) {
                .allow => {},
                .deny => |failure| return .{
                    .code = try e.secrets.cleanText(arena, failure.code),
                    .message = try e.secrets.cleanText(arena, failure.message),
                },
            }
        }
        return null;
    }

    /// `open` and `run` in one step.
    pub fn @"resume"(e: *const Engine, arena: Allocator, bytes: []const u8, wait_key: []const u8, answer: Answer) error{OutOfMemory}!Report {
        var opened = try e.open(arena, bytes, wait_key, answer);
        switch (opened) {
            .rejected => |reason| return .{ .outcome = .{ .failed = reason } },
            .session => |*session| {
                defer session.deinit();
                return session.run(arena);
            },
        }
    }
};

/// A script that is ready to run.
pub const Session = struct {
    engine: *const Engine,
    source: []const u8,
    vm: Vm,
    answer: ?Answer = null,
    /// The tool whose answer a session from `Engine.open` needs.
    waits_for: ?types.Signature = null,
    /// Lines that were reported before the script was suspended.
    logged: usize = 0,

    pub fn deinit(s: *Session) void {
        s.vm.deinit();
    }

    /// Sets the answer for the tool the script waits for. Returns why it
    /// cannot be that, or null if it can. The answer must stay valid until the
    /// script has run.
    pub fn provide(s: *Session, arena: Allocator, answer: Answer) error{OutOfMemory}!?[]const u8 {
        const signature = s.waits_for orelse return "the script waits for nothing";
        var why: Writer.Allocating = .init(arena);
        s.answer = s.engine.accept(arena, signature, answer, &why.writer) catch |err| return try Engine.refusal(err, &why);
        return null;
    }

    /// Call this once.
    pub fn run(s: *Session, arena: Allocator) error{OutOfMemory}!Report {
        const gas = s.vm.gas;
        var attachments: std.ArrayList(Blob) = .empty;
        const outcome = s.drive(arena, &attachments) catch |err| switch (err) {
            error.HostOutOfMemory => return error.OutOfMemory,
            else => Report.Outcome{ .failed = try render(arena, s.source, .{
                .code = s.vm.failure.code,
                .message = s.vm.failure.message,
                .start = s.vm.failure.position,
                .end = nameEnd(s.source, s.vm.failure.position),
            }) },
        };
        return .{
            .outcome = outcome,
            .logs = try fitting(arena, (try s.vm.logs(arena))[s.logged..], s.engine.max_result),
            .gas_used = gas - s.vm.gas,
            .attachments = attachments.items,
        };
    }

    /// `OutOfMemory` means the memory of the script, not of the host.
    const DriveError = vm_module.Error || error{HostOutOfMemory};

    fn drive(s: *Session, arena: Allocator, attachments: *std.ArrayList(Blob)) DriveError!Report.Outcome {
        if (s.answer) |answer| switch (answer) {
            .value => |value| try s.vm.reply(value),
            .failed => |message| try s.vm.replyError("ToolFailed", message),
            .raised => |failure| try s.vm.replyError(failure.code, failure.message),
        };
        // Lives for one step: arguments, what the tool allocates, its result.
        var step: std.heap.ArenaAllocator = .init(s.engine.gpa);
        defer step.deinit();
        while (true) {
            _ = step.reset(.{ .retain_with_limit = 64 * 1024 });
            const call = switch (try s.vm.run(step.allocator())) {
                .done => |result| return s.finish(arena, result, attachments) catch error.HostOutOfMemory,
                .call => |call| call,
            };
            const reply = s.invoke(step.allocator(), call) catch return error.HostOutOfMemory;
            switch (reply) {
                .value => |value| try s.vm.reply(value),
                .failed => |failure| try s.vm.replyError(failure.code, failure.message),
                .waiting => |key| return s.@"suspend"(arena, call.capability, key) catch error.HostOutOfMemory,
            }
        }
    }

    fn invoke(s: *Session, arena: Allocator, call: vm_module.Call) error{OutOfMemory}!registry_module.Reply {
        const e = s.engine;
        const signature = e.registry.signatures[call.capability];
        var problem: Writer.Allocating = .init(arena);
        types.check(.{ .record = signature.params }, call.args, "args", &problem.writer) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            error.TypeMismatch => {
                problem.writer.print("; the signature is {f}", .{signature}) catch return error.OutOfMemory;
                return .{ .failed = .{ .code = "TypeError", .message = problem.written() } };
            },
        };
        // The guards must see what the tool will see.
        const args = try types.normalize(.{ .record = signature.params }, arena, call.args);
        if (try e.denial(arena, .{ .tool = signature.name, .args = args })) |failure| return .{ .failed = failure };
        var context: registry_module.Call = .{ .arena = arena, .secrets = e.secrets, .host = e.context, .blobs = e.blobs };
        return e.registry.invoke(call.capability, &context, args);
    }

    fn @"suspend"(s: *Session, arena: Allocator, capability: u32, key: []const u8) error{OutOfMemory}!Report.Outcome {
        const e = s.engine;
        const wait_key = try arena.dupe(u8, key);
        return .{ .suspended = .{
            .snapshot = try snapshot.freeze(arena, &s.vm, e.registry.signatures, wait_key, e.key),
            .wait_key = wait_key,
            .capability = e.registry.signatures[capability],
        } };
    }

    fn finish(s: *Session, arena: Allocator, result: Data, attachments: *std.ArrayList(Blob)) error{OutOfMemory}!Report.Outcome {
        const max = s.engine.max_result;
        const buffer = try s.engine.gpa.alloc(u8, max);
        defer s.engine.gpa.free(buffer);
        var writer: Writer = .fixed(buffer);
        data_module.writeJson(result, &writer) catch |err| return .{ .failed = switch (err) {
            error.WriteFailed => try std.fmt.allocPrint(arena, "ResultTooLarge: the result is over {d} bytes of JSON\n" ++
                "hint: return only what you need, such as a count, a slice, or a few fields of each item", .{max}),
            error.SecretEscape => "SecretEscape: a secret handle cannot be returned",
            error.NestingTooDeep => "NestingTooDeep: the result is nested too deeply",
        } };
        if (s.engine.blobs) |blobs| try blobs.collect(arena, result, attachments);
        return .{ .done = try arena.dupe(u8, writer.buffered()) };
    }
};

fn render(arena: Allocator, source: []const u8, diagnostic: Diagnostic) error{OutOfMemory}![]const u8 {
    var out: Writer.Allocating = .init(arena);
    diagnostic.render(source, &out.writer) catch return error.OutOfMemory;
    return out.written();
}

/// The first lines of a log, up to `max` bytes, and a note about the others.
fn fitting(arena: Allocator, lines: []const []const u8, max: usize) error{OutOfMemory}![]const []const u8 {
    var size: usize = 0;
    for (lines, 0..) |line, i| {
        size += line.len + 1;
        if (size <= max) continue;
        const out = try arena.dupe([]const u8, lines[0 .. i + 1]);
        out[i] = try std.fmt.allocPrint(arena, "... and {d} more lines; the log is over {d} bytes", .{ lines.len - i, max });
        return out;
    }
    return lines;
}

/// The virtual machine knows where a name starts. This finds its end.
fn nameEnd(source: []const u8, start: u32) u32 {
    var end = start;
    while (end < source.len and (std.ascii.isAlphanumeric(source[end]) or source[end] == '_')) end += 1;
    return end;
}

const testing = std.testing;

const Jobs = struct {
    pub const docs = .{
        .add = "Add two numbers",
        .wait = "Wait for a job",
        .refuse = "Always fail",
        .key = "Get a secret handle",
        .draw = "Draw a picture",
    };
    pub fn add(_: *registry_module.Call, args: struct { a: i64, b: i64 = 1 }) !i64 {
        return std.math.add(i64, args.a, args.b);
    }
    pub fn wait(_: *registry_module.Call, args: struct { id: []const u8 }) registry_module.Outcome(struct { ok: bool }) {
        return .{ .@"suspend" = args.id };
    }
    pub fn refuse(call: *registry_module.Call) !void {
        return call.fail("not today", .{});
    }
    pub fn key(_: *registry_module.Call) data_module.SecretHandle {
        return .fromName("key");
    }
    pub fn draw(call: *registry_module.Call, args: struct { bytes: []const u8 }) !struct { image: []const u8 } {
        return .{ .image = try call.attach("image/png", args.bytes) };
    }
};

const Fixture = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    engine: Engine = .{ .gpa = testing.allocator, .registry = .init(.{ .jobs = Jobs }) },

    fn expect(f: *Fixture, source: []const u8, expected: []const u8) !void {
        const report = try f.engine.exec(f.arena.allocator(), source, .{});
        try testing.expectEqualStrings(expected, textOf(report));
    }

    fn expectPart(f: *Fixture, source: []const u8, part: []const u8) !void {
        const report = try f.engine.exec(f.arena.allocator(), source, .{});
        try testing.expect(std.mem.find(u8, textOf(report), part) != null);
    }

    fn textOf(report: Report) []const u8 {
        return switch (report.outcome) {
            .done => |json| json,
            .failed => |text| text,
            .suspended => |suspended| suspended.wait_key,
        };
    }
};

test "a script and its errors" {
    var f: Fixture = .{};
    defer f.arena.deinit();
    try f.expect("let x = jobs.add({ a: 2 })\nreturn { x, list: [1, \"a\"] }", "{\"x\":3,\"list\":[1,\"a\"]}");
    try f.expect("let n = \"1\"\njobs.add({ a: n })",
        \\TypeError at 2:6: `args.a` must be int, got string; the signature is jobs.add({ a: int, b?: int = 1 }) -> int
        \\  2 | jobs.add({ a: n })
        \\    |      ^^^
    );
    try f.expect("try { jobs.refuse() } catch e { return e }", "{\"code\":\"ToolFailed\",\"message\":\"`jobs.refuse`: not today\",\"line\":1}");
    try f.expect("try { jobs.add({ a: 9223372036854775807 }) } catch e { return e.code }", "\"Overflow\"");
}

test "limits" {
    var f: Fixture = .{};
    defer f.arena.deinit();
    f.engine.max_limits = .{ .gas = 5000 };
    f.engine.max_result = 100;
    const a = f.arena.allocator();
    const endless = try f.engine.exec(a, "while true { }", .{ .gas = 1 << 60 });
    try testing.expect(std.mem.startsWith(u8, endless.outcome.failed, "OutOfGas at 1:"));
    try testing.expectEqual(5000, endless.gas_used);
    const large = try f.engine.exec(a, "repeat(\"x\", 99)", .{});
    try testing.expect(std.mem.startsWith(u8, large.outcome.failed, "ResultTooLarge: "));
}

test "suspend and resume" {
    var f: Fixture = .{};
    defer f.arena.deinit();
    const a = f.arena.allocator();
    const first = try f.engine.exec(a, "log(\"one\")\nlet r = null\ntry { r = jobs.wait({ id: \"j1\" }) } catch e { r = e.message }\nlog(\"two\")\nr", .{});
    const suspended = first.outcome.suspended;
    try testing.expectEqualStrings("j1", suspended.wait_key);
    try testing.expectEqualStrings("jobs.wait", suspended.capability.name);
    try testing.expectEqual(1, first.logs.len);

    const good: Answer = .{ .value = try data_module.parseJson(a, "{\"ok\":true}") };
    const wrong = try f.engine.open(a, suspended.snapshot, "j2", good);
    try testing.expect(std.mem.find(u8, wrong.rejected, "wait key") != null);
    const mistyped = try f.engine.open(a, suspended.snapshot, "j1", .{ .value = .{ .int = 1 } });
    try testing.expectEqualStrings("`value` must be { ok: bool }, got number; the script waits for the result of jobs.wait({ id: string }) -> { ok: bool }", mistyped.rejected);
    const damaged = try f.engine.open(a, suspended.snapshot[1..], "j1", good);
    try testing.expect(damaged == .rejected);

    const done = try f.engine.@"resume"(a, suspended.snapshot, "j1", good);
    try testing.expectEqualStrings("{\"ok\":true}", done.outcome.done);
    try testing.expectEqual(1, done.logs.len);
    try testing.expectEqualStrings("two", done.logs[0]);
    const failed = try f.engine.@"resume"(a, suspended.snapshot, "j1", .{ .failed = "the runner died" });
    try testing.expectEqualStrings("\"the runner died\"", failed.outcome.done);

    f.engine.key = &@as([32]u8, @splat(7));
    const unsigned = try f.engine.open(a, suspended.snapshot, "j1", good);
    try testing.expect(unsigned == .rejected);
}

test "an answer that comes after the snapshot was checked" {
    var f: Fixture = .{};
    defer f.arena.deinit();
    const a = f.arena.allocator();
    const suspended = (try f.engine.exec(a, "try { jobs.wait({ id: \"j1\" }) } catch e { return [e.code, e.message] }\n\"on\"", .{})).outcome.suspended;
    try testing.expect(try f.engine.open(a, suspended.snapshot, "j2", null) == .rejected);

    const cases = .{
        .{ Answer{ .value = try data_module.parseJson(a, "{\"ok\":true}") }, "\"on\"" },
        .{ Answer{ .raised = .{ .code = "Timeout", .message = "too slow" } }, "[\"Timeout\",\"too slow\"]" },
    };
    inline for (cases) |case| {
        var opened = try f.engine.open(a, suspended.snapshot, "j1", null);
        defer opened.session.deinit();
        const why = try opened.session.provide(a, .{ .value = .null }) orelse "accepted";
        try testing.expect(std.mem.startsWith(u8, why, "`value` must be { ok: bool }"));
        try testing.expectEqual(null, try opened.session.provide(a, case[0]));
        try testing.expectEqualStrings(case[1], Fixture.textOf(try opened.session.run(a)));
    }

    var unanswered = try f.engine.open(a, suspended.snapshot, "j1", null);
    defer unanswered.session.deinit();
    const report = try unanswered.session.run(a);
    try testing.expect(std.mem.startsWith(u8, Fixture.textOf(report), "InvalidState"));
}

test "binary results reach the caller only if the script returns them" {
    var f: Fixture = .{};
    defer f.arena.deinit();
    const a = f.arena.allocator();
    try f.expectPart("jobs.draw({ bytes: \"a\" })", "does not keep binary results");

    var secrets: Secrets = .init(testing.allocator);
    defer secrets.deinit();
    _ = try secrets.put("key", "hunter2hunter2");
    var blobs: Blobs = .{ .gpa = testing.allocator, .max_bytes = 20 };
    defer blobs.deinit();
    f.engine.blobs = &blobs;
    f.engine.secrets = &secrets;
    const report = try f.engine.exec(a, "jobs.draw({ bytes: \"unused\" })\nlet b = jobs.draw({ bytes: \"b\" })\n[b, { again: b.image }]", .{});
    try testing.expectEqual(1, report.attachments.len);
    try testing.expectEqualStrings("b", report.attachments[0].bytes);
    try testing.expectEqualStrings("image/png", report.attachments[0].media_type);
    try testing.expect(std.mem.find(u8, report.outcome.done, &report.attachments[0].name) != null);

    try f.expectPart("jobs.draw({ bytes: repeat(\"x\", 21) })", "has 21 bytes, and the limit is 20");
    try f.expectPart("jobs.draw({ bytes: \"hunter2\" + \"hunter2\" })", "contains a secret");

    // The picture is still there after a wait.
    const waiting = (try f.engine.exec(a, "let p = jobs.draw({ bytes: \"later\" })\njobs.wait({ id: \"j\" })\np.image", .{})).outcome.suspended;
    const resumed = try f.engine.@"resume"(a, waiting.snapshot, "j", .{ .value = try data_module.parseJson(a, "{\"ok\":true}") });
    try testing.expectEqual(1, resumed.attachments.len);
    try testing.expectEqualStrings("later", resumed.attachments[0].bytes);
}

test "a handle cannot be returned" {
    var f: Fixture = .{};
    defer f.arena.deinit();
    const report = try f.engine.exec(f.arena.allocator(), "jobs.key()", .{});
    try testing.expect(report.outcome == .failed);
}

/// A guard that denies one tool and counts what it is asked.
const Gatekeeper = struct {
    denied: []const u8 = "",
    failure: registry_module.Reply.Failure = .{ .code = "Denied", .message = "not allowed here" },
    err: ?anyerror = null,
    asked: usize = 0,

    fn guard(g: *Gatekeeper) Guard {
        return .{ .context = g, .check = check };
    }

    fn check(context: *anyopaque, _: Allocator, attempt: Guard.Attempt) anyerror!Guard.Verdict {
        const g: *Gatekeeper = @ptrCast(@alignCast(context));
        g.asked += 1;
        if (!std.mem.eql(u8, attempt.tool, g.denied)) return .allow;
        if (g.err) |err| return err;
        return .{ .deny = g.failure };
    }
};

/// A tool with an effect that a test can count.
const Counter = struct {
    pub const docs = .{ .hit = "Count a call", .wait = "Count a call, then wait", .key = "Get a secret handle", .use = "Take a handle" };
    pub fn hit(call: *registry_module.Call, _: struct { n: i64 = 0 }) i64 {
        const count = call.context(i64);
        count.* += 1;
        return count.*;
    }
    pub fn wait(call: *registry_module.Call) registry_module.Outcome(i64) {
        call.context(i64).* += 1;
        return .{ .@"suspend" = "w" };
    }
    pub fn key(_: *registry_module.Call) data_module.SecretHandle {
        return .fromName("key");
    }
    pub fn use(call: *registry_module.Call, args: struct { key: data_module.SecretHandle }) !usize {
        return (try call.secret(args.key)).len;
    }
};

fn countingFixture(count: *i64) Fixture {
    return .{ .engine = .{ .gpa = testing.allocator, .registry = .init(.{ .tools = Counter }), .context = .of(count) } };
}

test "a guard allows or denies a call before the tool runs" {
    var count: i64 = 0;
    var f = countingFixture(&count);
    defer f.arena.deinit();
    try testing.expectEqual(0, f.engine.guards.len);
    try f.expect("tools.hit({ n: 1 })", "1");

    var gate: Gatekeeper = .{};
    f.engine.guards = &.{gate.guard()};
    try f.expect("tools.hit({ n: 1 })", "2");
    try testing.expectEqual(1, gate.asked);

    count = 0;
    gate.denied = "tools.hit";
    try f.expect("tools.hit({ n: 1 })",
        \\Denied at 1:7: not allowed here
        \\  1 | tools.hit({ n: 1 })
        \\    |       ^^^
    );
    try f.expect("try { tools.hit() } catch e { return e }", "{\"code\":\"Denied\",\"message\":\"not allowed here\",\"line\":1}");
    try testing.expectEqual(0, count);

    // Arguments of the wrong type never reach a guard.
    gate.asked = 0;
    try f.expectPart("let n = \"1\"\ntools.hit({ n })", "TypeError");
    try testing.expectEqual(0, gate.asked);
}

test "a guard gets every argument in its declared form" {
    const Tools = struct {
        pub const docs = .{ .take = "Take numbers" };
        pub fn take(_: *registry_module.Call, args: struct { n: ?i64 = null, list: []const i64 = &.{}, ratio: f64 = 0, extra: Data = .null }) ?i64 {
            return args.n;
        }
    };
    const Recorder = struct {
        fn check(context: *anyopaque, _: Allocator, attempt: Guard.Attempt) anyerror!Guard.Verdict {
            const seen: *Writer.Allocating = @ptrCast(@alignCast(context));
            for (attempt.args.record) |field| {
                const value = if (field.value == .list) field.value.list[0] else field.value;
                try seen.writer.print("{s}:{t} ", .{ field.name, value });
            }
            return .allow;
        }
    };
    var f: Fixture = .{ .engine = .{ .gpa = testing.allocator, .registry = .init(.{ .tools = Tools }) } };
    defer f.arena.deinit();
    var seen: Writer.Allocating = .init(f.arena.allocator());
    f.engine.guards = &.{.{ .context = &seen, .check = Recorder.check }};
    const cases = .{
        .{ "tools.take({ n: 500 })", "500", "n:int " },
        .{ "tools.take({ n: 500.0 })", "500", "n:int " },
        .{ "tools.take({ n: 2.5 * 200 })", "500", "n:int " },
        .{ "tools.take({ n: null })", "null", "n:null " },
        .{ "tools.take({})", "null", "" },
        .{ "tools.take({ list: [2.5 * 2], ratio: 3 })", "null", "list:int ratio:float " },
        .{ "tools.take({ extra: 2.5 * 200 })", "null", "extra:float " },
    };
    inline for (cases) |case| {
        seen.clearRetainingCapacity();
        try f.expect(case[0], case[1]);
        try testing.expectEqualStrings(case[2], seen.written());
    }
}

test "a guard that fails denies the call" {
    var count: i64 = 0;
    var f = countingFixture(&count);
    defer f.arena.deinit();
    var gate: Gatekeeper = .{ .denied = "tools.hit", .err = error.ListUnavailable };
    f.engine.guards = &.{gate.guard()};
    try f.expect("try { tools.hit() } catch e { return [e.code, e.message] }", "[\"GuardFailed\",\"`tools.hit` was not called, because a guard failed: ListUnavailable\"]");
    try testing.expectEqual(0, count);
    gate.err = error.OutOfMemory;
    try testing.expectError(error.OutOfMemory, f.engine.exec(f.arena.allocator(), "try { tools.hit() } catch e { return 1 }", .{}));
    try testing.expectEqual(0, count);
}

test "the first denial wins" {
    var count: i64 = 0;
    var f = countingFixture(&count);
    defer f.arena.deinit();
    var first: Gatekeeper = .{};
    var second: Gatekeeper = .{ .denied = "tools.hit", .failure = .{ .code = "Second", .message = "" } };
    var third: Gatekeeper = .{ .denied = "tools.hit", .failure = .{ .code = "Third", .message = "" } };
    f.engine.guards = &.{ first.guard(), second.guard(), third.guard() };
    try f.expect("try { tools.hit() } catch e { return e.code }", "\"Second\"");
    try testing.expectEqualSlices(usize, &.{ 1, 1, 0 }, &.{ first.asked, second.asked, third.asked });
    try testing.expectEqual(0, count);
}

test "a guard sees handles, and a secret in its denial is cut" {
    var count: i64 = 0;
    var f = countingFixture(&count);
    defer f.arena.deinit();
    var secrets: Secrets = .init(testing.allocator);
    defer secrets.deinit();
    _ = try secrets.put("key", "hunter2hunter2");
    f.engine.secrets = &secrets;

    const HandlesOnly = struct {
        fn check(_: *anyopaque, _: Allocator, attempt: Guard.Attempt) anyerror!Guard.Verdict {
            const given = attempt.args.get("key") orelse return .allow;
            return if (given == .secret) .allow else error.NotAHandle;
        }
    };
    var gate: Gatekeeper = .{};
    f.engine.guards = &.{ gate.guard(), .{ .context = &gate, .check = HandlesOnly.check } };
    try f.expect("tools.use({ key: tools.key() })", "14");

    gate.denied = "tools.hit";
    gate.failure = .{ .code = "No-hunter2hunter2", .message = "the key is hunter2hunter2\xff" };
    try f.expect("try { tools.hit() } catch e { return [e.code, e.message] }", "[\"No-[redacted]\",\"the key is [redacted]\u{fffd}\"]");
}

test "a resumed script is guarded, except for the call that already ran" {
    var count: i64 = 0;
    var f = countingFixture(&count);
    defer f.arena.deinit();
    const a = f.arena.allocator();
    var gate: Gatekeeper = .{};
    f.engine.guards = &.{gate.guard()};
    const waiting = (try f.engine.exec(a, "let r = tools.wait()\ntry { tools.hit() } catch e { return [r, e.code] }", .{})).outcome.suspended;
    try testing.expectEqual(1, gate.asked);

    // Denying the tool that waits changes nothing, because it has run.
    var waits: Gatekeeper = .{ .denied = "tools.wait" };
    gate.denied = "tools.hit";
    f.engine.guards = &.{ waits.guard(), gate.guard() };
    const done = try f.engine.@"resume"(a, waiting.snapshot, "w", .{ .value = .{ .int = 7 } });
    try testing.expectEqualStrings("[7,\"Denied\"]", Fixture.textOf(done));
    try testing.expectEqual(1, waits.asked);
    try testing.expectEqual(2, gate.asked);
    try testing.expectEqual(1, count);
}
