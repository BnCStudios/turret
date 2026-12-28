//! Decides from its text whether a file in `src/guards/` can reach anything
//! outside itself.
//!
//! A freestanding build cannot decide that. Much of `std.Io` compiles without
//! an operating system, and code that nothing refers to is not analysed. So
//! this reads the tokens and accepts only what is on a list: the names that
//! may follow `std`, the files that may be imported, and the builtins.

const std = @import("std");
const testing = std.testing;
const Tokenizer = std.zig.Tokenizer;
const Tag = std.zig.Token.Tag;

/// Namespaces of `std` whose members are pure, except for the names in
/// `FORBIDDEN`.
const NAMESPACES = [_][]const u8{ "math", "mem", "ascii" };

/// Functions of `std.testing` that only compare, besides `expect...`.
const TESTING = [_][]const u8{"refAllDecls"};

/// Builtins that calculate, convert or name a type. The others reach memory
/// by address, other files, symbols, the panic handler, or declarations by a
/// computed name.
const BUILTINS = [_][]const u8{
    "@abs",                "@addWithOverflow", "@as",              "@backingInt",      "@bitCast",      "@bitSizeOf",
    "@boolFromInt",        "@branchHint",      "@byteSwap",        "@clz",             "@compileError", "@ctz",
    "@divExact",           "@divFloor",        "@divTrunc",        "@enumFromInt",     "@errorName",    "@fromBackingInt",
    "@intCast",            "@intFromBool",     "@intFromEnum",     "@max",             "@memcpy",       "@memmove",
    "@memset",             "@min",             "@mod",             "@mulWithOverflow", "@popCount",     "@rem",
    "@setEvalBranchQuota", "@shlExact",        "@shlWithOverflow", "@shrExact",        "@sizeOf",       "@splat",
    "@subWithOverflow",    "@tagName",         "@This",            "@truncate",        "@TypeOf",       "@typeName",
};

/// Names that are forbidden wherever they stand, since they can be reached
/// through an allowed namespace or through a type.
const FORBIDDEN = [_][]const u8{ "Allocator", "allocator", "usingnamespace" };

const KEYWORDS = [_]Tag{ .keyword_asm, .keyword_callconv, .keyword_export, .keyword_extern, .keyword_linksection, .keyword_threadlocal };

/// Containers nested deeper than this are refused.
const MAX_BRACES = 64;

pub const Problem = struct {
    /// Where the token that `found` names starts, in bytes.
    at: usize,
    found: []const u8,
    why: []const u8,

    pub fn line(p: Problem, source: []const u8) usize {
        var n: usize = 1;
        for (source[0..p.at]) |c| n += @intFromBool(c == '\n');
        return n;
    }
};

/// Returns the first thing in `source` that is not on the lists, or null.
/// `files` are the names of all files in the directory.
pub fn check(source: [:0]const u8, files: []const []const u8) ?Problem {
    var g: Gate = .{ .source = source, .files = files, .tokens = .init(source) };
    return g.run();
}

const Gate = struct {
    source: [:0]const u8,
    files: []const []const u8,
    tokens: Tokenizer,
    has_std: bool = false,

    const Token = std.zig.Token;

    fn run(g: *Gate) ?Problem {
        // The last tokens: enough for `const std = @import(`.
        var before: [4]Token = @splat(.{ .tag = .semicolon, .loc = .{ .start = 0, .end = 0 } });
        // For each open brace, whether it belongs to a container.
        var braces: [MAX_BRACES]bool = undefined;
        var depth: usize = 0;
        // For each open parenthesis, whether a container keyword precedes it.
        var parens: [MAX_BRACES]bool = undefined;
        var paren_depth: usize = 0;
        // Whether the last `)` closed such a parenthesis.
        var after_backing = false;

        while (true) {
            const token = g.next();
            switch (token.tag) {
                .eof => return null,
                .invalid => return g.problem(token, "is not valid Zig"),
                .l_paren => {
                    if (paren_depth == MAX_BRACES) return g.problem(token, "is nested too deeply");
                    parens[paren_depth] = isContainer(before[3].tag);
                    paren_depth += 1;
                },
                .r_paren => {
                    if (paren_depth == 0) return g.problem(token, "closes nothing");
                    paren_depth -= 1;
                    after_backing = parens[paren_depth];
                },
                .l_brace => {
                    if (depth == MAX_BRACES) return g.problem(token, "is nested too deeply");
                    braces[depth] = isContainer(before[3].tag) or (before[3].tag == .r_paren and after_backing);
                    depth += 1;
                },
                .r_brace => {
                    if (depth == 0) return g.problem(token, "closes nothing");
                    depth -= 1;
                },
                .keyword_var => if (depth == 0 or braces[depth - 1]) return g.problem(token, "declares global state"),
                .builtin => if (g.builtin(token, &before)) |p| return p,
                .identifier => if (g.identifier(token, &before)) |p| return p,
                else => for (KEYWORDS) |keyword| {
                    if (token.tag == keyword) return g.problem(token, "is not allowed here");
                },
            }
            before = .{ before[1], before[2], before[3], token };
        }
    }

    fn builtin(g: *Gate, token: Token, before: *const [4]Token) ?Problem {
        const name = g.text(token);
        if (!std.mem.eql(u8, name, "@import")) {
            return if (contains(&BUILTINS, name)) null else g.problem(token, "is not on the list of builtins");
        }
        const open = g.next();
        const path = g.next();
        const close = g.next();
        if (open.tag != .l_paren or path.tag != .string_literal or close.tag != .r_paren) {
            return g.problem(token, "must name a file directly");
        }
        // Compared as written, so an escape cannot disguise a name.
        const quoted = g.text(path);
        const wanted = quoted[1 .. quoted.len - 1];
        if (std.mem.eql(u8, wanted, "std")) {
            const direct = before[0].tag != .keyword_pub and before[1].tag == .keyword_const and
                before[2].tag == .identifier and std.mem.eql(u8, g.text(before[2]), "std") and before[3].tag == .equal;
            if (!direct or g.next().tag != .semicolon) return g.problem(path, "may only be imported as `const std = @import(\"std\");`");
            return null;
        }
        return if (contains(g.files, wanted)) null else g.problem(path, "is not a listed file of this directory");
    }

    fn identifier(g: *Gate, token: Token, before: *const [4]Token) ?Problem {
        const name = g.text(token);
        if (name[0] == '@') return g.problem(token, "is a quoted name");
        if (contains(&FORBIDDEN, name)) return g.problem(token, "is not allowed here");
        if (!std.mem.eql(u8, name, "std")) return null;
        const only = "is not on the list of what may be used from `std`";

        // The declaration, which `builtin` checks as a whole.
        var ahead = g.tokens;
        const following = ahead.next();
        if (following.tag == .equal and before[3].tag == .keyword_const) {
            const import = ahead.next();
            if (import.tag == .builtin and std.mem.eql(u8, g.text(import), "@import")) {
                if (g.has_std) return g.problem(token, "is declared twice");
                g.has_std = true;
                return null;
            }
        }
        if (following.tag != .period) return g.problem(token, "must be followed by a name from the list");

        _ = g.next();
        const namespace = g.next();
        const first = g.text(namespace);
        if (namespace.tag != .identifier) return g.problem(namespace, only);
        // `const mem = std.mem;` would be harmless, but a full path at every
        // use is what makes this check, and a review, simple.
        if (g.next().tag != .period) return g.problem(namespace, only);
        const member = g.next();
        const second = g.text(member);
        const path: Token = .{ .tag = .identifier, .loc = .{ .start = namespace.loc.start, .end = member.loc.end } };
        if (member.tag != .identifier or second[0] == '@') return g.problem(path, only);
        if (contains(&NAMESPACES, first)) {
            return if (contains(&FORBIDDEN, second)) g.problem(path, only) else null;
        }
        const allowed = if (std.mem.eql(u8, first, "debug"))
            std.mem.eql(u8, second, "assert")
        else if (std.mem.eql(u8, first, "testing"))
            std.mem.startsWith(u8, second, "expect") or contains(&TESTING, second)
        else
            false;
        return if (allowed) null else g.problem(path, only);
    }

    /// The next token that is not a doc comment.
    fn next(g: *Gate) Token {
        while (true) {
            const token = g.tokens.next();
            if (token.tag != .doc_comment and token.tag != .container_doc_comment) return token;
        }
    }

    fn text(g: *const Gate, token: Token) []const u8 {
        return g.source[token.loc.start..token.loc.end];
    }

    fn problem(g: *const Gate, token: Token, why: []const u8) Problem {
        return .{ .at = token.loc.start, .found = g.text(token), .why = why };
    }
};

fn isContainer(tag: Tag) bool {
    return switch (tag) {
        .keyword_struct, .keyword_union, .keyword_enum, .keyword_opaque => true,
        else => false,
    };
}

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, name)) return true;
    return false;
}

const STD = "const std = @import(\"std\");\n";
const FILES = [_][]const u8{ "guards.zig", "a.zig" };

fn expectRefused(source: [:0]const u8, found: []const u8) !void {
    const problem = check(source, &FILES) orelse {
        std.debug.print("accepted: {s}\n", .{source});
        return error.TestUnexpectedResult;
    };
    try testing.expectEqualStrings(found, problem.found);
}

test "what a guard may use" {
    const accepted = [_][:0]const u8{
        "",
        STD ++ "const a = @import(\"a.zig\");\npub const b = @import(\"guards.zig\");",
        STD ++ "fn f(x: u64) u64 {\n    var y = std.math.maxInt(u64);\n    y -= @min(x, y);\n    std.debug.assert(y > 0);\n    return y;\n}",
        STD ++ "fn f(s: []const u8) bool {\r\n    return std.mem.eql(u8, s, \"std.fs\") or std.ascii.isDigit(s[0]);\r\n}\r\n",
        STD ++ "test {\n    std.testing.refAllDecls(@This());\n    try std.testing.expectEqual(1, 1);\n    try std.testing.expect(true);\n}",
        "// std.fs, @cImport and Allocator in a comment\n/// std.net in another\nconst x = 1;",
        "const E = enum(u8) { a };\nfn f(e: E) u8 {\n    switch (e) {\n        .a => {\n            var n: u8 = 1;\n            n += 1;\n            return n;\n        },\n    }\n}",
        "const S = struct {\n    fn f() enum { a } {\n        var x: u8 = 0;\n        x += 1;\n        return .a;\n    }\n};",
    };
    for (accepted) |source| {
        const problem = check(source, &FILES) orelse continue;
        std.debug.print("refused `{s}`, which {s}: {s}\n", .{ problem.found, problem.why, source });
        return error.TestUnexpectedResult;
    }
}

test "what a guard may not use" {
    // Other parts of std.
    try expectRefused(STD ++ "const x = std.fs.cwd();", "fs.cwd");
    try expectRefused(STD ++ "const x = std.Io.Dir.cwd();", "Io.Dir");
    try expectRefused(STD ++ "const x = std.posix.clock_gettime(.REALTIME);", "posix.clock_gettime");
    try expectRefused(STD ++ "const x = std.time.ns_per_ms;", "time.ns_per_ms");
    try expectRefused(STD ++ "const x = std.heap.page_allocator;", "heap.page_allocator");
    try expectRefused(STD ++ "const x = std.debug.print;", "debug.print");
    try expectRefused(STD ++ "const x = std.debug;", "debug");
    try expectRefused(STD ++ "const x = std.testing.io;", "testing.io");
    try expectRefused(STD ++ "const x = std.testing.tmpDir(.{});", "testing.tmpDir");
    try expectRefused(STD ++ "const x = std.testing.allocator;", "testing.allocator");
    try expectRefused(STD ++ "const x = std.mem.Allocator;", "mem.Allocator");

    // Other names for the same.
    try expectRefused(STD ++ "const s = std;", "std");
    try expectRefused(STD ++ "const s = .{std};", "std");
    try expectRefused(STD ++ "const s = (std).fs;", "std");
    try expectRefused(STD ++ "const t = std.testing;", "testing");
    try expectRefused(STD ++ "const m = std.mem;", "mem");
    try expectRefused(STD ++ "const x = @field(std, \"fs\");", "@field");
    try expectRefused(STD ++ "const x = @typeInfo(@TypeOf(std.mem.join));", "@typeInfo");
    try expectRefused(STD ++ "const x = std.@\"fs\".cwd();", "@\"fs\".cwd");
    try expectRefused(STD ++ "const x = std.mem.@\"Allocator\";", "mem.@\"Allocator\"");
    try expectRefused("const @\"std\" = @import(\"std\");", "@\"std\"");
    try expectRefused(STD ++ "const x = std\n    // fs\n    .fs.cwd();", "fs.cwd");
    try expectRefused(STD ++ "const a = @import(\"a.zig\");\nconst x = a.std.fs.cwd();", "fs.cwd");
    try expectRefused("const s = @import(\"std\");", "\"std\"");
    try expectRefused("pub const std = @import(\"std\");", "\"std\"");
    try expectRefused("const std = @import(\"std\").fs;", "\"std\"");
    try expectRefused("const x = @import(\"std\").fs.cwd();", "\"std\"");
    try expectRefused(STD ++ "const S = struct {\n    const std = @import(\"std\");\n};", "std");

    // Other files.
    try expectRefused("const x = @import(\"builtin\");", "\"builtin\"");
    try expectRefused("const x = @import(\"root\");", "\"root\"");
    try expectRefused("const x = @import(\"../engine.zig\");", "\"../engine.zig\"");
    try expectRefused("const x = @import(\"./a.zig\");", "\"./a.zig\"");
    try expectRefused("const x = @import(\"b.zig\");", "\"b.zig\"");
    try expectRefused("const x = @import(\"s\\x74d\");", "\"s\\x74d\"");
    try expectRefused("const x = @import(\"a\" ++ \".zig\");", "@import");
    try expectRefused("const x = @embedFile(\"a.zig\");", "@embedFile");

    // Ways around std.
    try expectRefused("const c = @cImport(@cInclude(\"time.h\"));", "@cImport");
    try expectRefused("extern fn time(t: ?*i64) i64;", "extern");
    try expectRefused("const f = @extern(*const fn () i64, .{ .name = \"time\" });", "@extern");
    try expectRefused("export fn f() void {}", "export");
    try expectRefused("fn f() callconv(.c) void {}", "callconv");
    try expectRefused("fn f() void {\n    asm volatile (\"syscall\");\n}", "asm");
    try expectRefused("fn f(a: usize) *u8 {\n    return @ptrFromInt(a);\n}", "@ptrFromInt");
    try expectRefused("fn f() void {\n    @panic(\"\");\n}", "@panic");
    try expectRefused("usingnamespace @import(\"a.zig\");", "usingnamespace");
    try expectRefused("fn f(allocator: u8) void {}", "allocator");

    // State that outlives a call.
    try expectRefused("var n: u8 = 0;", "var");
    try expectRefused("threadlocal var n: u8 = 0;", "threadlocal");
    try expectRefused("fn f() u8 {\n    const S = struct {\n        var n: u8 = 0;\n    };\n    return S.n;\n}", "var");
    try expectRefused("const U = union(enum) {\n    a,\n    var n: u8 = 0;\n};", "var");
    try expectRefused("const P = packed struct(u8) {\n    a: u8,\n    var n: u8 = 0;\n};", "var");

    // Not Zig.
    try expectRefused("const x = `;", "`;");
    try testing.expectEqual(3, check("\n\nvar n: u8 = 0;", &FILES).?.line("\n\nvar n: u8 = 0;"));
}
