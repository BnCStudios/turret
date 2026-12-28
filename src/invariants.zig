//! What is true of a machine whenever it is at rest, that is, between two
//! calls of its public functions.
//!
//! The verifier proves the shape of each frame before a program runs, and
//! `snapshot.thaw` checks bytes from outside. This looks at a machine that
//! exists and says whether both, and the collector, kept their word.

const std = @import("std");
const bytecode = @import("bytecode.zig");
const value = @import("value.zig");
const Heap = value.Heap;
const Kind = value.Kind;
const Value = value.Value;
const Vm = @import("vm.zig").Vm;

/// The first invariant that does not hold, or null. `vm` comes from `Vm.init`
/// or `snapshot.thaw`. Reads the whole heap, and overwrites its spare area,
/// which has no content between collections.
pub fn violation(vm: *const Vm) ?[]const u8 {
    if (vm.gas > vm.limits.gas) return "there is more gas than the limit";
    if (vm.depth > vm.frames.len) return "there are more frames than the limit";
    if (vm.sp > vm.stack.len) return "the stack is longer than the limit";
    if (heapViolation(vm)) |what| return what;
    if (vm.depth == 0) {
        // The script has ended, and what is on its stack no longer counts.
        return if (vm.pending == null) null else "a script that ended waits for a result";
    }
    for (vm.stack[0..vm.sp]) |v| if (valueViolation(vm, v)) |what| return what;
    return framesViolation(vm);
}

/// The objects lie side by side from word 1 to `top`, and refer only to the
/// start of an object of the right kind.
fn heapViolation(vm: *const Vm) ?[]const u8 {
    const heap = &vm.heap;
    if (heap.top == 0 or heap.top > heap.logical or heap.logical > heap.words.len) return "the size of the heap is out of range";

    // Marks the start of each object with its kind. Zero marks the rest.
    const marks = heap.spare[0..heap.top];
    @memset(marks, 0);
    var at: u32 = 1;
    while (at < heap.top) {
        const kind = std.enums.fromInt(Kind, @as(u8, @truncate(heap.words[at]))) orelse return "an object has no kind";
        if (kind == .moved) return "an object was moved and not replaced";
        const size = objectSize(kind, heap.header(at).len);
        if (size > heap.top - at) return "an object reaches past the end of the heap";
        marks[at] = mark(kind);
        at += @intCast(size);
    }

    if (vm.log.tag != .list or !startsObject(heap, vm.log.bits, .list)) return "the log is not a list";
    at = 1;
    while (at < heap.top) : (at += heap.sizeOf(at)) {
        const h = heap.header(at);
        switch (h.kind) {
            .string => {},
            .list, .record => {
                const items = heap.words[at + 1];
                if (items != 0 and !startsObject(heap, items, .items)) return "a list or record has no items object";
                const width: u64 = if (h.kind == .list) 1 else 2;
                const object: Value = .{ .tag = if (h.kind == .list) .list else .record, .bits = at };
                if (width * h.len > heap.room(object)) return "a list or record has more items than room";
                if (items != 0) if (wordsViolation(vm, @intCast(items + 1), heap.room(object))) |what| return what;
                if (h.kind == .record) for (0..h.len) |i| {
                    if (heap.item(object, @intCast(2 * i)).tag != .string) return "a key is not a string";
                };
            },
            // Checked through the list or record it belongs to. Without one it
            // is garbage, and `sort` leaves words there that are no values.
            .items => {},
            .cell => if (wordsViolation(vm, at + 1, 1)) |what| return what,
            .closure => {
                const function = heap.words[at + 1];
                if (function >= vm.module.functions.len) return "a closure has no function";
                if (vm.module.functions[@intCast(function)].captures.len != h.len) return "a closure has the wrong number of captures";
                for (heap.words[at + 2 ..][0..h.len]) |cell| if (!startsObject(heap, cell, .cell)) return "a capture is not a cell";
            },
            .moved => unreachable,
        }
    }
    for (0..heap.count(vm.log)) |i| {
        if (heap.item(vm.log, @intCast(i)).tag != .string) return "a line of the log is not a string";
    }
    return null;
}

/// Checks `count` values of two words each.
fn wordsViolation(vm: *const Vm, first: u32, count: u32) ?[]const u8 {
    for (0..count) |i| {
        const place = first + 2 * @as(u32, @intCast(i));
        if (std.enums.fromInt(value.Tag, @as(u8, @truncate(vm.heap.words[place]))) == null) return "a value has no type";
        if (valueViolation(vm, vm.heap.read(place))) |what| return what;
    }
    return null;
}

/// Like `Heap.sizeOf`, but for a length that may be wrong.
fn objectSize(kind: Kind, len: u32) u64 {
    return switch (kind) {
        .string => Heap.stringWords(len),
        .list, .record => 2,
        .items => 1 + 2 * @as(u64, len),
        .closure => Heap.closureWords(len),
        .cell => Heap.CELL_WORDS,
        .moved => unreachable,
    };
}

fn mark(kind: Kind) u64 {
    return 1 + @as(u64, @backingInt(kind));
}

fn startsObject(heap: *const Heap, ref: u64, kind: Kind) bool {
    return ref < heap.top and heap.spare[@intCast(ref)] == mark(kind);
}

/// Needs the marks of `heapViolation`.
fn valueViolation(vm: *const Vm, v: Value) ?[]const u8 {
    const constants = vm.module.constants;
    const functions = vm.module.functions;
    const valid = switch (v.tag) {
        .unassigned, .null, .int, .secret => true,
        .bool => v.bits <= 1,
        .float => std.math.isFinite(v.float()),
        .function => v.bits < functions.len and functions[@intCast(v.bits)].captures.len == 0,
        .string => valid: {
            if (v.isReference()) break :valid startsObject(&vm.heap, v.bits, .string);
            const index: u32 = @truncate(v.bits);
            if (v.bits & Value.CONSTANT != 0) break :valid index < constants.len and constants[index] == .string;
            break :valid index < value.statics.len;
        },
        .list => startsObject(&vm.heap, v.bits, .list),
        .record => startsObject(&vm.heap, v.bits, .record),
        .closure => startsObject(&vm.heap, v.bits, .closure),
        .cell => startsObject(&vm.heap, v.bits, .cell),
    };
    if (!valid) return "a value does not match its type";
    // A script that reached the log could put anything in it.
    if (v.tag == .list and v.bits == vm.log.bits) return "a script can reach the log";
    return null;
}

/// The frames cover the stack without a gap, and each has as many operands as
/// the verifier worked out for the instruction it is at.
fn framesViolation(vm: *const Vm) ?[]const u8 {
    var base: u64 = 1;
    for (vm.frames[0..vm.depth], 0..) |frame, i| {
        if (frame.function >= vm.module.functions.len) return "a frame has no function";
        if (frame.base != base) return "a frame does not start where the one before ends";
        const function = &vm.module.functions[frame.function];
        if (frame.ip >= function.code.len) return "a frame is outside of its code";
        const operands = function.depths[frame.ip];
        if (operands == bytecode.Function.UNREACHABLE) return "a frame is at an instruction that cannot be reached";
        if (base + function.locals + function.max_depth > vm.stack.len) return "a frame may outgrow the stack";
        const end = base + function.locals + operands;

        const last = i + 1 == vm.depth;
        if (if (last) end != vm.sp else end > vm.sp) return "a frame has the wrong number of operands";
        const before: ?bytecode.Instruction = if (frame.ip == 0) null else function.code[frame.ip - 1];
        if (!last) {
            const calls = if (before) |b| b.op == .call or b.op == .call_flex else false;
            if (!calls) return "a frame below the top is not at a call";
        } else if (vm.pending) |pending| {
            const waits = if (before) |b| b.op == .call_capability and b.a == pending else false;
            if (!waits) return "the script waits for a capability that it did not call";
        }

        const callee = vm.stack[@intCast(base - 1)];
        const index = switch (callee.tag) {
            .function => callee.bits,
            .closure => vm.heap.words[callee.ref() + 1],
            else => return "there is no function below a frame",
        };
        if (index != frame.function or (i == 0 and index != 0)) return "a frame runs another function than the one below it";
        base = end;
    }
    return null;
}

test violation {
    const compiler = @import("compiler.zig");
    const testing = std.testing;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\log("start")
        \\let n = 1
        \\let xs = [str(12), { k: 2.5 }]
        \\fn f(x) { n += x; return job.wait({ id: xs }) }
        \\return [f(1), n]
    ;
    var module = (try compiler.compile(a, source, &.{
        .{ .name = "job.wait", .params = &.{.{ .name = "id", .type = .any }}, .returns = .any },
    })).module;

    const Damage = enum { none, gas, logical, moved, size, log, key, room, reference, float, sp, ip, base, pending, ended };
    const cases = [_]struct { Damage, ?[]const u8 }{
        .{ .none, null },
        .{ .gas, "there is more gas than the limit" },
        .{ .logical, "the size of the heap is out of range" },
        .{ .moved, "an object was moved and not replaced" },
        .{ .size, "an object reaches past the end of the heap" },
        .{ .log, "a script can reach the log" },
        .{ .key, "a key is not a string" },
        .{ .room, "a list or record has more items than room" },
        .{ .reference, "a value does not match its type" },
        .{ .float, "a value does not match its type" },
        .{ .sp, "a frame has the wrong number of operands" },
        .{ .ip, "the script waits for a capability that it did not call" },
        .{ .base, "a frame does not start where the one before ends" },
        .{ .pending, "the script waits for a capability that it did not call" },
        .{ .ended, "a script that ended waits for a result" },
    };
    for (cases) |case| {
        const damage, const expected = case;
        errdefer std.debug.print("damage: {t}\n", .{damage});
        var vm: Vm = try .init(testing.allocator, &module, .{ .memory = 8 << 10, .stack = 256, .frames = 8 });
        defer vm.deinit();
        _ = (try vm.run(a)).call;
        try testing.expectEqual(2, vm.depth);
        const heap = &vm.heap;
        var record: Value = .{ .tag = .record };
        var at: u32 = 1;
        while (at < heap.top) : (at += heap.sizeOf(at)) {
            if (heap.header(at).kind == .record and heap.count(.{ .tag = .record, .bits = at }) == 1) record.bits = at;
        }
        try testing.expect(record.bits != 0);
        switch (damage) {
            .none => {},
            .gas => vm.gas = vm.limits.gas + 1,
            .logical => heap.logical = heap.top - 1,
            .moved => heap.words[1] = @backingInt(Kind.moved),
            .size => heap.top -= 1,
            .log => heap.setItem(record, 1, vm.log),
            .key => heap.setItem(record, 0, .null),
            .room => heap.setCount(record, 100),
            .reference => heap.setItem(record, 1, .{ .tag = .list, .bits = record.bits }),
            .float => heap.setItem(record, 1, .{ .tag = .float, .bits = @bitCast(std.math.inf(f64)) }),
            .sp => vm.sp -= 1,
            .ip => vm.frames[1].ip -= 1,
            .base => vm.frames[1].base += 1,
            .pending => vm.pending = 1,
            .ended => vm.depth = 0,
        }
        const found = violation(&vm);
        if (expected) |text| try testing.expectEqualStrings(text, found orelse "nothing") else try testing.expectEqual(null, found);
    }
}
