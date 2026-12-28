//! Limits how deeply JSON text is nested, before a recursive parser sees it.

const std = @import("std");

/// The deepest nesting that `check` can follow. It needs one bit per level.
pub const MAX_DEPTH = 512;

pub const Decision = enum {
    allow,
    too_deep,
    /// `max_depth` is above `MAX_DEPTH`.
    unsupported_limit,
    /// No value at all.
    empty,
    unterminated_string,
    bad_escape,
    /// A control byte inside a string.
    control_byte,
    /// A byte outside strings that JSON has no use for there.
    unexpected_byte,
    /// A closing bracket that does not fit the open one, or closes nothing.
    mismatched,
    /// The text ends inside an array or object.
    unclosed,
    /// Something follows the first complete value, as in `[]]`.
    trailing,

    pub fn allowed(decision: Decision) bool {
        return decision == .allow;
    }
};

/// Allows text with one value whose arrays and objects nest at most
/// `max_depth` levels. `[]` has depth 1, and a bare number or string depth 0.
///
/// This is not a full JSON validator. It checks brackets, strings and escapes,
/// but not the grammar between them: `[1 2,,]`, `{"a"}` and `[nul]` pass, and
/// so do lone surrogates and invalid UTF-8 inside strings.
pub fn check(text: []const u8, max_depth: usize) Decision {
    if (max_depth > MAX_DEPTH) return .unsupported_limit;
    // One bit per open level, set for an object.
    var objects: [MAX_DEPTH / 64]u64 = @splat(0);
    var depth: usize = 0;
    // How far the value at the top level has come.
    var top: enum { before, literal, after } = .before;
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        i += 1;
        switch (c) {
            ' ', '\t', '\r', '\n' => {
                if (top == .literal) top = .after;
                continue;
            },
            else => if (top == .after) return .trailing,
        }
        const literal = std.ascii.isAlphanumeric(c) or c == '-' or c == '+' or c == '.';
        if (top == .literal and !literal) return .trailing;
        switch (c) {
            '"' => switch (skipString(text, i)) {
                .end => |end| {
                    i = end;
                    if (depth == 0) top = .after;
                },
                .bad => |decision| return decision,
            },
            '[', '{' => {
                if (depth == max_depth) return .too_deep;
                const bit = @as(u64, 1) << @intCast(depth % 64);
                if (c == '{') objects[depth / 64] |= bit else objects[depth / 64] &= ~bit;
                depth += 1;
            },
            ']', '}' => {
                if (depth == 0) return .mismatched;
                depth -= 1;
                const is_object = objects[depth / 64] >> @intCast(depth % 64) & 1 == 1;
                if (is_object != (c == '}')) return .mismatched;
                if (depth == 0) top = .after;
            },
            ',', ':' => if (depth == 0) return .unexpected_byte,
            else => {
                if (!literal) return .unexpected_byte;
                if (depth == 0) top = .literal;
            },
        }
    }
    if (depth != 0) return .unclosed;
    return if (top == .before) .empty else .allow;
}

/// Finds the end of the string whose content starts at `start`.
fn skipString(text: []const u8, start: usize) union(enum) { end: usize, bad: Decision } {
    var i = start;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '"' => return .{ .end = i + 1 },
        0...0x1f => return .{ .bad = .control_byte },
        '\\' => {
            i += 1;
            if (i == text.len) break;
            switch (text[i]) {
                '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => {},
                'u' => {
                    if (text.len - i <= 4) return .{ .bad = .bad_escape };
                    for (text[i + 1 ..][0..4]) |digit| {
                        if (!std.ascii.isHex(digit)) return .{ .bad = .bad_escape };
                    }
                    i += 4;
                },
                else => return .{ .bad = .bad_escape },
            }
        },
        else => {},
    };
    return .{ .bad = .unterminated_string };
}

test "json depth: verdicts" {
    const cases = [_]struct { []const u8, usize, Decision }{
        .{ "{\"a\": [1, -2.5e+3, {\"b\": null}]}", 3, .allow },
        .{ "{\"a\": [1, -2.5e+3, {\"b\": null}]}", 2, .too_deep },
        .{ " \t\r\n[] \n", 1, .allow },
        .{ "[[],[],{}]", 2, .allow },
        .{ "42", 0, .allow },
        .{ "\"[[[[\"", 0, .allow },
        .{ "[]", 0, .too_deep },
        // Brackets and quotes inside strings.
        .{ "[\"\\\"[[[[\", \"\\\\\"]", 1, .allow },
        .{ "[\"\\\\\", [[]]]", 2, .too_deep },
        .{ "[\"\\u005b\\/\\b\\f\\n\\r\\t\"]", 1, .allow },
        .{ "[\"\\\"]", 1, .unterminated_string },
        .{ "\"", 1, .unterminated_string },
        .{ "\"\\", 1, .unterminated_string },
        .{ "\"\\x41\"", 1, .bad_escape },
        .{ "\"\\u12\"", 1, .bad_escape },
        .{ "\"\\u123\"]", 1, .bad_escape },
        .{ "\"\\u", 1, .bad_escape },
        .{ "\"\\u12g4\"", 1, .bad_escape },
        .{ "\"a\nb\"", 1, .control_byte },
        .{ "\"a\x00b\"", 1, .control_byte },
        // Brackets that do not pair up.
        .{ "[}", 4, .mismatched },
        .{ "[{]}", 4, .mismatched },
        .{ "]", 4, .mismatched },
        .{ "[[]", 4, .unclosed },
        .{ "{", 4, .unclosed },
        // Exactly one value.
        .{ "", 4, .empty },
        .{ " \n", 4, .empty },
        .{ "[]]", 4, .trailing },
        .{ "[] []", 4, .trailing },
        .{ "[],[]", 4, .trailing },
        .{ "1 2", 4, .trailing },
        .{ "1[", 4, .trailing },
        .{ "\"a\"\"b\"", 4, .trailing },
        .{ ",", 4, .unexpected_byte },
        // Syntax of laxer parsers, which would count other brackets.
        .{ "['[']", 4, .unexpected_byte },
        .{ "[/*]*/]", 4, .unexpected_byte },
        .{ "\xef\xbb\xbf[]", 4, .unexpected_byte },
        .{ "[\x00]", 4, .unexpected_byte },
    };
    for (cases) |case| try std.testing.expectEqual(case[2], check(case[0], case[1]));
}

test "json depth: every level up to the hard limit" {
    var text: [2 * MAX_DEPTH + 2]u8 = undefined;
    for (1..MAX_DEPTH + 2) |depth| {
        // Arrays and objects alternate in an uneven pattern.
        for (0..depth) |level| {
            const object = level % 3 == 0;
            text[level] = if (object) '{' else '[';
            text[2 * depth - 1 - level] = if (object) '}' else ']';
        }
        const nested = text[0 .. 2 * depth];
        try std.testing.expectEqual(.too_deep, check(nested, depth - 1));
        if (depth > MAX_DEPTH) break;
        try std.testing.expectEqual(.allow, check(nested, depth));
        // Swap the kind of one closing bracket.
        text[depth] ^= '}' ^ ']';
        try std.testing.expectEqual(.mismatched, check(nested, depth));
    }
    try std.testing.expectEqual(.unsupported_limit, check("[]", MAX_DEPTH + 1));
    try std.testing.expectEqual(.unsupported_limit, check("[]", std.math.maxInt(usize)));
}

/// Another way to find the depth: remove strings, then replace all innermost
/// pairs by a value at once, and count the rounds. Null if the text is bad.
fn modelDepth(text: []const u8, buffer: *[8]u8) ?usize {
    var len: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        buffer[len] = text[i];
        if (text[i] == '"') {
            i += 1;
            while (true) : (i += 1) {
                if (i >= text.len) return null;
                if (text[i] == '"') break;
                if (text[i] != '\\') continue;
                i += 1;
                if (i >= text.len or (text[i] != '"' and text[i] != '\\')) return null;
            }
            buffer[len] = 'v';
        } else if (text[i] == '\\') return null;
        len += 1;
    }
    var rounds: usize = 0;
    while (true) : (rounds += 1) {
        var from: usize = 0;
        var to: usize = 0;
        while (from < len) : (to += 1) {
            const close = std.mem.findAnyPos(u8, buffer[0..len], from + 1, "[]{}") orelse len;
            const pair = close < len and ((buffer[from] == '[' and buffer[close] == ']') or
                (buffer[from] == '{' and buffer[close] == '}'));
            buffer[to] = if (pair) 'v' else buffer[from];
            from = if (pair) close + 1 else from + 1;
        }
        if (to == len) break;
        len = to;
    }
    const value = std.mem.trim(u8, buffer[0..len], " ");
    if (value.len == 0) return null;
    if (!std.mem.eql(u8, value, "v") and std.mem.findNone(u8, value, "1") != null) return null;
    return rounds;
}

test "json depth: agrees with a model on every short text" {
    const alphabet = "[]{}\"\\1 ";
    var text: [6]u8 = undefined;
    var buffer: [8]u8 = undefined;
    var count: usize = 1;
    for (0..text.len + 1) |len| {
        for (0..count) |number| {
            var rest = number;
            for (text[0..len]) |*c| {
                c.* = alphabet[rest % alphabet.len];
                rest /= alphabet.len;
            }
            const depth = modelDepth(text[0..len], &buffer);
            for (0..4) |max_depth| {
                const expected = depth != null and depth.? <= max_depth;
                try std.testing.expectEqual(expected, check(text[0..len], max_depth).allowed());
            }
        }
        count *= alphabet.len;
    }
}
