// Adapted from lalinsky/dusty (MIT, Copyright (c) 2025 Lukas Lalinsky and
// contributors), #282 and #289 (b717a00, a03072a).
// See LICENSE.dusty and THIRD_PARTY_NOTICES.

//! What an HTTP/1.1 request is for: its request-target and its `Host`
//! (RFC 9112 section 3.2).

const std = @import("std");
const Method = @import("http.zig").Method;

/// The form of a request-target (RFC 9112 3.2.1 to 3.2.4).
pub const Target = union(enum) {
    /// A path and query, which is what the router takes.
    origin,
    /// A whole URL, which a server must accept: the authority stands in for
    /// `Host`, and `path` is the rest, which may be empty or only a query.
    absolute: struct { authority: []const u8, path: []const u8 },
    /// `host:port`, for CONNECT alone.
    authority,
    /// `*`, for OPTIONS alone.
    asterisk,

    /// Null when the target is in no form its method may use, which is a
    /// 400. llhttp has already refused a target that starts with anything
    /// but '/', '*' or a scheme.
    pub fn of(method: Method, url: []const u8) ?Target {
        // No form has a fragment.
        if (std.mem.indexOfScalar(u8, url, '#') != null) return null;
        if (method == .connect) {
            const port = portOf(url) orelse return null;
            return if (port.len > 0) .authority else null;
        }
        if (std.mem.startsWith(u8, url, "/")) return .origin;
        if (std.mem.startsWith(u8, url, "*")) return if (url.len == 1 and method == .options) .asterisk else null;

        const scheme_end = std.mem.indexOf(u8, url, "://") orelse return null;
        const rest = url[scheme_end + 3 ..];
        const end = std.mem.indexOfAny(u8, rest, "/?") orelse rest.len;
        if (!isHost(rest[0..end])) return null;
        return .{ .absolute = .{ .authority = rest[0..end], .path = rest[end..] } };
    }
};

/// Whether `value` is `uri-host [ ":" port ]`: a name, an IPv4 address or a
/// bracketed IPv6 address, with no user info and no path. Two things RFC
/// 3986's grammar allows are refused: an empty host, which no http URL has
/// (RFC 9110 4.2.1), and a comma, which is how a proxy joins two `Host`
/// lines into one.
pub fn isHost(value: []const u8) bool {
    return portOf(value) != null;
}

/// The port of a valid host ("" when it names none), null for an invalid one.
fn portOf(value: []const u8) ?[]const u8 {
    const host_end = if (std.mem.startsWith(u8, value, "[")) end: {
        const close = std.mem.indexOfScalar(u8, value, ']') orelse return null;
        _ = std.Io.net.Ip6Address.parse(value[1..close], 0) catch return null;
        break :end close + 1;
    } else std.mem.indexOfScalar(u8, value, ':') orelse value.len;
    if (host_end == 0) return null;
    if (value[0] != '[') for (value[0..host_end], 0..) |ch, i| {
        if (name_bytes.isSet(ch)) continue;
        if (ch != '%' or i + 2 >= host_end or !std.ascii.isHex(value[i + 1]) or !std.ascii.isHex(value[i + 2])) return null;
    };
    if (host_end == value.len) return "";
    if (value[host_end] != ':') return null;
    const port = value[host_end + 1 ..];
    for (port) |ch| if (!std.ascii.isDigit(ch)) return null;
    return port;
}

/// RFC 3986's unreserved and sub-delims, less the comma.
const name_bytes = set: {
    var set: std.StaticBitSet(256) = .empty;
    for (0..128) |ch| if (std.ascii.isAlphanumeric(ch)) set.set(ch);
    for ("-._~!$&'()*+;=") |ch| set.set(ch);
    break :set set;
};

test "isHost: a name or an address, with an optional port" {
    for ([_][]const u8{ "example.com.", "EXAMPLE.com:0", "localhost:", "[::1]", "[::1]:8080", "xn--bcher-kva.example%2D1", "127.0.0.1", "my_service:80" }) |host| {
        errdefer std.debug.print("host: {s}\n", .{host});
        try std.testing.expect(isHost(host));
    }
    for ([_][]const u8{
        "",        "local host", "localhost/", "user@localhost", "a, b", "a,b",       "b\xc3\xbccher.example", ":80",
        "[]",      "[abc]",      "[::1",       "[::1]x",         "%",    "a%4",       "a%4:1",                 "a:80x",
        "a:80:80", "a?b",        "a#b",        "a\\b",           "::1",  "a%zz.test", "[fe80::1%25eth0]",
    }) |host| {
        errdefer std.debug.print("host: {s}\n", .{host});
        try std.testing.expect(!isHost(host));
    }
}

test "Target.of: each form, and the methods that may use it" {
    const Row = struct { Method, []const u8, ?Target };
    for ([_]Row{
        .{ .get, "/", .origin },
        .{ .get, "/a?b=http://x/", .origin },
        .{ .options, "/", .origin },
        .{ .options, "*", .asterisk },
        .{ .get, "*", null },
        .{ .options, "*x", null },
        .{ .get, "/#f", null },
        .{ .get, "/?q=1#f", null },
        .{ .get, "http://a.test:8443/b?c", .{ .absolute = .{ .authority = "a.test:8443", .path = "/b?c" } } },
        .{ .get, "http://a.test?c", .{ .absolute = .{ .authority = "a.test", .path = "?c" } } },
        .{ .get, "http://a.test", .{ .absolute = .{ .authority = "a.test", .path = "" } } },
        .{ .get, "http://u@a.test/", null },
        .{ .get, "http:///b", null },
        .{ .connect, "a.test:443", .authority },
        .{ .connect, "[::1]:443", .authority },
        .{ .connect, "a.test", null },
        .{ .connect, "a.test:", null },
        .{ .connect, "[::1]", null },
        .{ .connect, "/", null },
        .{ .connect, "http://a.test:443/", null },
    }) |row| {
        const method, const url, const want = row;
        errdefer std.debug.print("{t} {s}\n", .{ method, url });
        try std.testing.expectEqualDeep(want, Target.of(method, url));
    }
}
