//! Fails to compile if one of the files that `build.zig` passes to it is
//! refused by the source gate.

const std = @import("std");
const options = @import("options");
const source_gate = @import("source_gate.zig");

comptime {
    @setEvalBranchQuota(100_000_000);
    for (options.files) |name| {
        const source = @embedFile(name);
        if (source_gate.check(source, options.files)) |problem| @compileError(std.fmt.comptimePrint("{s}:{d}: `{s}` {s}", .{
            name, problem.line(source), problem.found, problem.why,
        }));
    }
}

test {
    _ = source_gate;
}

test "every file of the directory is checked" {
    const io = std.testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, options.directory, .{ .iterate = true });
    defer dir.close(io);
    var found: usize = 0;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        for (options.files) |name| {
            if (std.mem.eql(u8, name, entry.name)) break;
        } else {
            std.debug.print("{s}/{s} is not in the list in build.zig\n", .{ options.directory, entry.name });
            return error.FileNotListed;
        }
        found += 1;
    }
    try std.testing.expectEqual(options.files.len, found);
}
