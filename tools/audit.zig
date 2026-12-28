//! The program behind `zig build audit-map` and `zig build audit-boundaries`.
//! It works on the current directory.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = std.Io.Writer;

const ROOT = "src/root.zig";
const REQUIRED = [_][]const u8{ "LICENSE", "SECURITY.md", ".gitattributes" };
/// State of a private tool, which does not belong in a public repository.
const FORBIDDEN = ".ouroboros";
/// Not part of the source.
const SKIPPED = [_][]const u8{ ".git", ".zig-cache", "zig-out", "zig-pkg" };
const MAX_FILE: Io.Limit = .limited(1 << 20);

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    var buffer: [4096]u8 = undefined;
    var file = Io.File.stdout().writerStreaming(io, &buffer);
    const out = &file.interface;

    var dir = try Io.Dir.cwd().openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    const command = if (args.len > 1) args[1] else "";
    const good = if (std.mem.eql(u8, command, "boundaries"))
        try boundaries(arena, io, dir, out)
    else if (std.mem.eql(u8, command, "map") and args.len > 2) good: {
        const entrypoints = try std.fmt.parseInt(usize, args[2], 10);
        break :good try map(arena, io, dir, args[3..][0..entrypoints], args[3 + entrypoints ..], out);
    } else {
        try out.writeAll("usage: audit boundaries | audit map COUNT ENTRYPOINT... STEP...\n");
        try out.flush();
        return 2;
    };
    try out.flush();
    return if (good) 0 else 1;
}

/// Reports every problem, not only the first one.
fn boundaries(arena: Allocator, io: Io, dir: Io.Dir, out: *Writer) !bool {
    var good = true;
    for (REQUIRED) |name| {
        const text = dir.readFileAlloc(io, name, arena, MAX_FILE) catch |err| switch (err) {
            error.FileNotFound => {
                try out.print("audit-boundaries: {s} is missing\n", .{name});
                good = false;
                continue;
            },
            else => |e| return e,
        };
        if (std.mem.trim(u8, text, " \r\n\t").len != 0) continue;
        try out.print("audit-boundaries: {s} is empty\n", .{name});
        good = false;
    }

    var walker = try dir.walkSelectively(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.basename, FORBIDDEN)) {
            try out.print("audit-boundaries: {s} must not be here\n", .{entry.path});
            good = false;
            continue;
        }
        if (entry.kind != .directory) continue;
        for (SKIPPED) |name| {
            if (std.mem.eql(u8, name, entry.basename)) break;
        } else try walker.enter(io, entry);
    }
    if (good) try out.print("audit-boundaries: ok, {d} required files and no {s}\n", .{ REQUIRED.len, FORBIDDEN });
    return good;
}

const Import = struct { name: []const u8, path: []const u8 };

/// The files that `source`, the content of `path`, imports. The name is that
/// of the public constant that holds the import, or empty.
fn imports(arena: Allocator, path: []const u8, source: []const u8) ![]const Import {
    const call = "@import(\"";
    var found: std.ArrayList(Import) = .empty;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "//")) continue;
        var rest = line;
        next: while (std.mem.find(u8, rest, call)) |at| {
            rest = rest[at + call.len ..];
            const target = rest[0 .. std.mem.findScalar(u8, rest, '"') orelse break];
            // Modules such as `std` have no file name.
            if (!std.mem.endsWith(u8, target, ".zig")) continue;
            const file = try std.fs.path.resolvePosix(arena, &.{ std.fs.path.dirnamePosix(path) orelse ".", target });
            for (found.items) |old| if (std.mem.eql(u8, old.path, file)) continue :next;
            const public = "pub const ";
            const name = if (std.mem.startsWith(u8, line, public)) name: {
                const end = std.mem.findScalar(u8, line[public.len..], ' ') orelse break :name "";
                break :name line[public.len..][0..end];
            } else "";
            try found.append(arena, .{ .name = name, .path = file });
        }
    }
    return found.items;
}

fn map(arena: Allocator, io: Io, dir: Io.Dir, entrypoints: []const []const u8, steps: []const []const u8, out: *Writer) !bool {
    // The graph comes from the source, so it cannot be out of date.
    const public = try imports(arena, ROOT, try dir.readFileAlloc(io, ROOT, arena, MAX_FILE));
    try out.print("Public modules of {s}, and the files they import (tests included)\n", .{ROOT});
    var files: std.ArrayList(Import) = .empty;
    try files.appendSlice(arena, public);
    var i: usize = 0;
    while (i < files.items.len) : (i += 1) {
        if (i == public.len) try out.writeAll("\nInternal files\n");
        const file = files.items[i];
        if (i < public.len) try out.print("  turret.{s} ({s})", .{ file.name, file.path }) else try out.print("  {s}", .{file.path});
        const inner = try imports(arena, file.path, try dir.readFileAlloc(io, file.path, arena, MAX_FILE));
        for (inner, 0..) |import, n| {
            try out.print("{s}{s}", .{ if (n == 0) " -> " else ", ", import.path });
            for (files.items) |known| {
                if (std.mem.eql(u8, known.path, import.path)) break;
            } else try files.append(arena, .{ .name = "", .path = import.path });
        }
        try out.writeByte('\n');
    }

    try out.writeAll("\nBuild steps\n");
    for (steps) |step| try out.print("  zig build {s}\n", .{step});

    try out.writeAll("\nEntrypoints\n");
    var good = true;
    for (entrypoints) |entrypoint| {
        try out.print("  {s}\n", .{entrypoint});
        const path = entrypoint[0 .. std.mem.findScalar(u8, entrypoint, ':') orelse entrypoint.len];
        dir.access(io, path, .{}) catch |err| {
            try out.print("audit-map: {s}: {t}\n", .{ path, err });
            good = false;
        };
    }
    return good;
}

test boundaries {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for (REQUIRED) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "text\n" });
    var out: Writer.Allocating = .init(a);
    try std.testing.expect(try boundaries(a, io, tmp.dir, &out.writer));

    try tmp.dir.deleteFile(io, "LICENSE");
    try tmp.dir.writeFile(io, .{ .sub_path = "SECURITY.md", .data = "\n" });
    try tmp.dir.createDirPath(io, "docs/.ouroboros");
    try tmp.dir.createDirPath(io, "zig-out/.ouroboros");
    out.clearRetainingCapacity();
    try std.testing.expect(!try boundaries(a, io, tmp.dir, &out.writer));
    const path = "docs" ++ std.fs.path.sep_str ++ ".ouroboros";
    try std.testing.expectEqualStrings("audit-boundaries: LICENSE is missing\n" ++
        "audit-boundaries: SECURITY.md is empty\n" ++
        "audit-boundaries: " ++ path ++ " must not be here\n", out.written());
}

test imports {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const found = try imports(arena.allocator(), "src/guards/guards.zig",
        \\// const old = @import("old.zig");
        \\const std = @import("std");
        \\pub const cap = @import("cap.zig");
        \\const Type = @import("../types.zig").Type;
        \\const again = @import("cap.zig").again;
    );
    try std.testing.expectEqual(2, found.len);
    try std.testing.expectEqualStrings("cap", found[0].name);
    try std.testing.expectEqualStrings("src/guards/cap.zig", found[0].path);
    try std.testing.expectEqualStrings("", found[1].name);
    try std.testing.expectEqualStrings("src/types.zig", found[1].path);
}
