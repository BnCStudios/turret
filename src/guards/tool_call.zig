//! Checks the name of a tool, and URLs and paths in its arguments.
//!
//! These checks read text only. They do not resolve host names, follow
//! redirects or symbolic links, or touch a file.

const std = @import("std");

pub const Verdict = enum {
    allow,
    /// Empty text, or no text where a name must be.
    empty,
    /// A byte that is never accepted here, such as a control byte.
    bad_byte,

    /// The name of the tool is not well formed.
    bad_name,
    /// A pattern in one of the lists is not well formed.
    bad_pattern,
    denied,
    not_allowed,

    /// Not `https://`.
    bad_scheme,
    userinfo,
    bad_host,
    ip_literal,
    bad_port,
    host_not_allowed,

    bad_root,
    outside_root,
    /// `..`, or a name that Windows would shorten to another one.
    traversal,
    /// `//` or a leading `~`.
    bad_component,
    device_name,

    pub fn allowed(verdict: Verdict) bool {
        return verdict == .allow;
    }
};

/// Each pattern is the exact name of a tool, or `ns.*` for every tool below
/// `ns`, at any depth. Case matters.
pub const ToolLists = struct {
    allow: []const []const u8 = &.{},
    deny: []const []const u8 = &.{},
};

/// Allows a name that `allow` lists and `deny` does not. A pattern that is
/// not well formed, such as `*` or `git*`, denies every call, because a typo
/// in the deny list must not open anything.
///
/// Names consist of ASCII letters, digits, `_`, `-` and `/`, in parts that
/// are separated by single dots.
pub fn checkTool(name: []const u8, lists: ToolLists) Verdict {
    if (name.len == 0) return .empty;
    if (!isToolName(name)) return .bad_name;
    for ([_][]const []const u8{ lists.deny, lists.allow }) |patterns| {
        for (patterns) |pattern| {
            if (!isToolName(std.mem.cutSuffix(u8, pattern, ".*") orelse pattern)) return .bad_pattern;
        }
    }
    if (matchesAny(name, lists.deny)) return .denied;
    return if (matchesAny(name, lists.allow)) .allow else .not_allowed;
}

fn isToolName(name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, name, '.');
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        for (part) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '/') return false;
        }
    }
    return true;
}

fn matchesAny(name: []const u8, patterns: []const []const u8) bool {
    for (patterns) |pattern| {
        // Without the `*`, the prefix still ends in the dot.
        const matches = if (std.mem.cutSuffix(u8, pattern, "*")) |prefix|
            std.mem.startsWith(u8, name, prefix)
        else
            std.mem.eql(u8, name, pattern);
        if (matches) return true;
    }
    return false;
}

/// Allows an `https` URL whose host is in `allowed_hosts`, on port 443.
///
/// Hosts are compared as a whole, without regard to ASCII case. There are no
/// wildcards, and an entry that is not a plain host name matches nothing. IP
/// addresses are denied even if they are listed. The name may still resolve to
/// a private address, which only the code that connects can check.
///
/// Parsers disagree about where the host ends if `@` follows `?` or `#`, so
/// `@` is denied everywhere before the first `/` of the path.
pub fn checkUrl(url: []const u8, allowed_hosts: []const []const u8) Verdict {
    if (url.len == 0) return .empty;
    for (url) |c| if (!std.ascii.isGraphical(c) or c == '\\') return .bad_byte;
    const scheme = "https://";
    if (!std.ascii.startsWithIgnoreCase(url, scheme)) return .bad_scheme;
    const rest = url[scheme.len..];
    const before_path = rest[0 .. std.mem.findScalar(u8, rest, '/') orelse rest.len];
    if (std.mem.findScalar(u8, before_path, '@') != null) return .userinfo;
    const authority = before_path[0 .. std.mem.findAny(u8, before_path, "?#") orelse before_path.len];
    if (std.mem.startsWith(u8, authority, "[")) return .ip_literal;

    const colon = std.mem.findScalar(u8, authority, ':') orelse authority.len;
    const host = authority[0..colon];
    if (!isHostName(host)) return .bad_host;
    if (endsInNumber(host)) return .ip_literal;
    if (colon < authority.len and !std.mem.eql(u8, authority[colon..], ":443")) return .bad_port;
    for (allowed_hosts) |allowed| {
        if (std.ascii.eqlIgnoreCase(host, allowed)) return .allow;
    }
    return .host_not_allowed;
}

fn isHostName(host: []const u8) bool {
    if (host.len > 253) return false;
    var labels = std.mem.splitScalar(u8, host, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        if (label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    }
    return true;
}

/// Browsers and C libraries read a host as an IPv4 address if its last label
/// is a number: `127.1`, `2130706433`, `0177.0.0.1` or `0x7f000001`.
fn endsInNumber(host: []const u8) bool {
    const start = if (std.mem.findScalarLast(u8, host, '.')) |dot| dot + 1 else 0;
    const label = host[start..];
    if (std.ascii.startsWithIgnoreCase(label, "0x")) {
        for (label[2..]) |c| if (!std.ascii.isHex(c)) return false;
        return true;
    }
    for (label) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// Allows a path that is `root` or lies below it, judged by its text alone.
/// SYMBOLIC LINKS ARE NOT RESOLVED: a link below the root can lead anywhere,
/// so the code that opens the file has to refuse or resolve links itself.
///
/// - `root` is absolute and uses `/`. One slash at its end makes no
///   difference. The root `/` allows every well-formed path.
/// - A relative path counts as below the root. The caller has to join it to
///   the root, not to the working directory.
/// - An absolute path has to begin with the text of the root, case included,
///   followed by `/` or nothing.
/// - Rules for Windows apply everywhere: no `\`, no `:`, no names of devices,
///   and no name that ends in a dot or space, except `.` itself.
/// - `%`, `//` and bytes outside printable ASCII are denied, because a later
///   step could turn them into something else.
pub fn checkPath(path: []const u8, root: []const u8) Verdict {
    if (root.len == 0 or root[0] != '/' or !checkComponents(root).allowed()) return .bad_root;
    if (path.len == 0) return .empty;
    const verdict = checkComponents(path);
    if (!verdict.allowed() or path[0] != '/') return verdict;
    const base = std.mem.cutSuffix(u8, root, "/") orelse root;
    const below = std.mem.cutPrefix(u8, path, base) orelse return .outside_root;
    return if (below.len == 0 or below[0] == '/') .allow else .outside_root;
}

fn checkComponents(path: []const u8) Verdict {
    for (path) |c| if (!std.ascii.isPrint(c) or c == '\\' or c == ':' or c == '%') return .bad_byte;
    if (path[0] == '~') return .bad_component;
    const relative = std.mem.cutPrefix(u8, path, "/") orelse path;
    if (relative.len == 0) return .allow;
    var components = std.mem.splitScalar(u8, std.mem.cutSuffix(u8, relative, "/") orelse relative, '/');
    while (components.next()) |component| {
        if (component.len == 0) return .bad_component;
        if (std.mem.eql(u8, component, ".")) continue;
        const last = component[component.len - 1];
        if (last == '.' or last == ' ') return .traversal;
        if (isDeviceName(component)) return .device_name;
    }
    return .allow;
}

/// Windows opens a device for these names in any directory, whatever the
/// extension is.
fn isDeviceName(component: []const u8) bool {
    const end = std.mem.findScalar(u8, component, '.') orelse component.len;
    const stem = std.mem.trimEnd(u8, component[0..end], " ");
    for ([_][]const u8{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$", "CLOCK$" }) |name| {
        if (std.ascii.eqlIgnoreCase(stem, name)) return true;
    }
    return stem.len == 4 and std.ascii.isDigit(stem[3]) and
        (std.ascii.eqlIgnoreCase(stem[0..3], "COM") or std.ascii.eqlIgnoreCase(stem[0..3], "LPT"));
}

test "tool names: exact names, namespaces and precedence" {
    const lists: ToolLists = .{
        .allow = &.{ "git.*", "notes.add", "mail.send", "fs.read.*" },
        .deny = &.{ "git.push", "git.admin.*", "mail.*" },
    };
    const cases = [_]struct { []const u8, Verdict }{
        .{ "git.log", .allow },
        .{ "git.remote.list", .allow },
        .{ "notes.add", .allow },
        .{ "fs.read.text", .allow },
        // Deny wins, whichever of the two is more specific.
        .{ "git.push", .denied },
        .{ "git.admin.gc", .denied },
        .{ "mail.send", .denied },
        // A wildcard covers what is below the namespace and nothing else.
        .{ "git", .not_allowed },
        .{ "gitx.log", .not_allowed },
        .{ "xgit.log", .not_allowed },
        .{ "git-log", .not_allowed },
        .{ "fs.read", .not_allowed },
        .{ "fs.write", .not_allowed },
        .{ "git.admin", .allow },
        // Exact means exact.
        .{ "Git.log", .not_allowed },
        .{ "notes.Add", .not_allowed },
        .{ "notes.ad", .not_allowed },
        .{ "notes.add2", .not_allowed },
        .{ "notes.add.x", .not_allowed },
        // Names that could pass as something else.
        .{ "", .empty },
        .{ "git.*", .bad_name },
        .{ "git.", .bad_name },
        .{ ".git.log", .bad_name },
        .{ "git..push", .bad_name },
        .{ "git.push ", .bad_name },
        .{ "git.push\x00", .bad_name },
        .{ "git.log\n", .bad_name },
        .{ "git.p\xd1\x83sh", .bad_name },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], checkTool(case[0], lists));
}

test "tool names: empty lists and bad patterns" {
    try std.testing.expectEqual(.not_allowed, checkTool("git.log", .{}));
    try std.testing.expectEqual(.not_allowed, checkTool("git.log", .{ .deny = &.{"git.push"} }));
    for ([_][]const u8{ "", "*", ".*", "git*", "git.**", "*.log", "git.*.log", "git.* ", "git..*" }) |pattern| {
        try std.testing.expectEqual(.bad_pattern, checkTool("git.log", .{ .allow = &.{ "git.log", pattern } }));
        try std.testing.expectEqual(.bad_pattern, checkTool("git.log", .{ .allow = &.{"git.log"}, .deny = &.{pattern} }));
    }
}

test "urls: verdicts" {
    const hosts = [_][]const u8{ "good.com", "API.Good.com", "xn--bcher-kva.example", "127.0.0.1", "[::1]", "2130706433", "*.wild.com", "" };
    const cases = [_]struct { []const u8, Verdict }{
        .{ "https://good.com", .allow },
        .{ "HTTPS://GOOD.com:443/a/b?c=%20#d", .allow },
        .{ "https://api.good.com/@user", .allow },
        .{ "https://good.com?next=https://evil.com", .allow },
        .{ "https://xn--bcher-kva.example/", .allow },
        // Schemes.
        .{ "", .empty },
        .{ "http://good.com", .bad_scheme },
        .{ "https:/good.com", .bad_scheme },
        .{ "https:good.com", .bad_scheme },
        .{ "//good.com", .bad_scheme },
        .{ "good.com", .bad_scheme },
        .{ "javascript:alert(1)//https://good.com", .bad_scheme },
        .{ "file:///etc/passwd", .bad_scheme },
        .{ "data:text/html,https://good.com", .bad_scheme },
        .{ " https://good.com", .bad_byte },
        .{ "\thttps://good.com", .bad_byte },
        .{ "ht\ntps://good.com", .bad_byte },
        // Another host that looks like a good one.
        .{ "https://evil.com", .host_not_allowed },
        .{ "https://evilgood.com", .host_not_allowed },
        .{ "https://www.good.com", .host_not_allowed },
        .{ "https://good.com.evil.com", .host_not_allowed },
        .{ "https://good.co", .host_not_allowed },
        .{ "https://a.wild.com", .host_not_allowed },
        .{ "https://evil.com?.good.com", .host_not_allowed },
        .{ "https://evil.com#.good.com", .host_not_allowed },
        .{ "https://evil.com/good.com", .host_not_allowed },
        .{ "https://good.com@evil.com", .userinfo },
        .{ "https://good.com:443@evil.com", .userinfo },
        .{ "https://evil.com@good.com", .userinfo },
        .{ "https://@good.com", .userinfo },
        .{ "https://evil.com#@good.com", .userinfo },
        .{ "https://good.com?@evil.com/", .userinfo },
        .{ "https://good.com\\@evil.com", .bad_byte },
        .{ "https://good.com\\.evil.com", .bad_byte },
        .{ "https:\\\\good.com", .bad_byte },
        // Hosts that are not plain names.
        .{ "https://", .bad_host },
        .{ "https:///good.com", .bad_host },
        .{ "https://:443", .bad_host },
        .{ "https://?good.com", .bad_host },
        .{ "https://good.com.", .bad_host },
        .{ "https://.good.com", .bad_host },
        .{ "https://good..com", .bad_host },
        .{ "https://-good.com", .bad_host },
        .{ "https://*.wild.com", .bad_host },
        .{ "https://good%2ecom", .bad_host },
        .{ "https://good.com%2f.evil.com", .bad_host },
        .{ "https://good.com%00", .bad_host },
        .{ "https://" ++ @as([64]u8, @splat('a')) ++ ".com", .bad_host },
        .{ "https://g\xd0\xbe\xd0\xbed.com", .bad_byte },
        .{ "https://good\xe3\x80\x82com", .bad_byte },
        // Ports.
        .{ "https://good.com:80", .bad_port },
        .{ "https://good.com:", .bad_port },
        .{ "https://good.com:0443", .bad_port },
        .{ "https://good.com:4430", .bad_port },
        .{ "https://good.com:443:443", .bad_port },
        .{ "https://good.com:65979", .bad_port },
        // Addresses, some of which are listed.
        .{ "https://127.0.0.1", .ip_literal },
        .{ "https://127.1", .ip_literal },
        .{ "https://2130706433", .ip_literal },
        .{ "https://0x7f000001/", .ip_literal },
        .{ "https://0X7F.0.0.0x1", .ip_literal },
        .{ "https://0177.0.0.01", .ip_literal },
        .{ "https://1.0x", .ip_literal },
        .{ "https://[::1]", .ip_literal },
        .{ "https://[::ffff:127.0.0.1]:443", .ip_literal },
        .{ "https://[v1.good.com]", .ip_literal },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], checkUrl(case[0], &hosts));
    try std.testing.expectEqual(.host_not_allowed, checkUrl("https://good.com", &.{}));
}

test "urls: only a delimiter can follow the host" {
    var url = "https://good.com_".*;
    for (0..256) |byte| {
        url[url.len - 1] = @intCast(byte);
        const expected = byte == '/' or byte == '?' or byte == '#';
        try std.testing.expectEqual(expected, checkUrl(&url, &.{"good.com"}).allowed());
    }
}

test "paths: verdicts" {
    const cases = [_]struct { []const u8, Verdict }{
        .{ "notes.txt", .allow },
        .{ "a/b/.hidden/c..d", .allow },
        .{ "a b/dir/", .allow },
        .{ ".", .allow },
        .{ "./a/./b", .allow },
        .{ "a/~b", .allow },
        .{ "/srv/agent", .allow },
        .{ "/srv/agent/", .allow },
        .{ "/srv/agent/a", .allow },
        // Other places.
        .{ "/", .outside_root },
        .{ "/srv", .outside_root },
        .{ "/srv/agent-evil", .outside_root },
        .{ "/srv/agent-evil/a", .outside_root },
        .{ "/srv/agen", .outside_root },
        .{ "/SRV/agent/a", .outside_root },
        .{ "/etc/srv/agent", .outside_root },
        // Ways to go up.
        .{ "..", .traversal },
        .{ "../a", .traversal },
        .{ "a/../../b", .traversal },
        .{ "a/..", .traversal },
        .{ "/srv/agent/../secret", .traversal },
        .{ ".. ", .traversal },
        .{ "a/.. /b", .traversal },
        .{ "...", .traversal },
        .{ ". .", .traversal },
        .{ ". /a", .traversal },
        .{ " ", .traversal },
        .{ "a./b", .traversal },
        .{ "secret.txt.", .traversal },
        .{ "..\\a", .bad_byte },
        .{ "a\\..\\b", .bad_byte },
        .{ "%2e%2e/a", .bad_byte },
        .{ "..%2fa", .bad_byte },
        .{ "\xc0\xae\xc0\xae/a", .bad_byte },
        .{ "\xef\xbc\x8e\xef\xbc\x8e/a", .bad_byte },
        // Other kinds of absolute paths.
        .{ "C:/a", .bad_byte },
        .{ "C:a", .bad_byte },
        .{ "a.txt:stream", .bad_byte },
        .{ "a::$DATA", .bad_byte },
        .{ "\\\\?\\C:\\a", .bad_byte },
        .{ "file:///srv/agent/a", .bad_byte },
        .{ "//server/share", .bad_component },
        .{ "//srv/agent", .bad_component },
        .{ "/srv/agent//a", .bad_component },
        .{ "a//", .bad_component },
        .{ "~", .bad_component },
        .{ "~root/a", .bad_component },
        // Devices of Windows.
        .{ "nul", .device_name },
        .{ "a/CON", .device_name },
        .{ "nul.txt", .device_name },
        .{ "Nul .tar.gz", .device_name },
        .{ "/srv/agent/com1/a", .device_name },
        .{ "LPT9.log", .device_name },
        .{ "conin$", .device_name },
        .{ "COM\xc2\xb9", .bad_byte },
        .{ "console", .allow },
        .{ "com10", .allow },
        .{ "null.txt", .allow },
        // Empty text and control bytes.
        .{ "", .empty },
        .{ "a\x00.txt", .bad_byte },
        .{ "a\nb", .bad_byte },
        .{ "a\x7f", .bad_byte },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case[1], checkPath(case[0], "/srv/agent"));
        try std.testing.expectEqual(case[1], checkPath(case[0], "/srv/agent/"));
    }
}

test "paths: roots" {
    for ([_][]const u8{
        "",    "srv",   ".",         "~",       "..",         "/srv/..", "/srv/../etc", "//srv", "/srv//",
        "C:/", "C:\\a", "/srv/a%20", "/srv/a ", "/srv\x00/a", "/nul",    "//",
    }) |root| {
        try std.testing.expectEqual(.bad_root, checkPath("a", root));
        try std.testing.expectEqual(.bad_root, checkPath("/srv/a", root));
    }
    for ([_][]const u8{ "/", "/etc/passwd", "a" }) |path| try std.testing.expectEqual(.allow, checkPath(path, "/"));
    for ([_][]const u8{ "/../a", "//a", "..", "/a/nul" }) |path| {
        try std.testing.expect(!checkPath(path, "/").allowed());
    }
}

test "paths: every byte in the middle of a name" {
    var path = "a_b".*;
    for (0..256) |byte| {
        path[1] = @intCast(byte);
        const expected = byte >= ' ' and byte < 0x7f and byte != '\\' and byte != ':' and byte != '%';
        try std.testing.expectEqual(expected, checkPath(&path, "/srv").allowed());
    }
}
