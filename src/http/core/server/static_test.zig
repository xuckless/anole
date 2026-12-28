// Adapted from lalinsky/dusty (MIT, Copyright (c) 2025 Lukas Lalinsky and
// contributors), base d3cb485, via Anole's fork xuckless/dusty 86d152f.
// See LICENSE.dusty and THIRD_PARTY_NOTICES.

const std = @import("std");
const dusty = @import("../root.zig");
const test_socket = @import("test_socket.zig");
const Static = @import("static.zig").Static;
const loopback: []const dusty.Listener = &.{.{ .address = .{ .ip = .{ .ip4 = .loopback(0) } } }};

/// Serves `dir` at `prefix`, sends `request` on one connection and returns
/// everything the server sent back before closing it (each read with
/// `wait.deadline()`: a server that never closes fails the test).
fn exchange(dir: std.Io.Dir, prefix: []const u8, opts: dusty.StaticOptions, request: []const u8, out: []u8) ![]const u8 {
    var server = dusty.Server(void).init(std.testing.allocator, std.testing.io, .{ .listeners = loopback }, {});
    defer server.deinit();
    server.router.static(prefix, dir, opts);
    return send(&server, request, out);
}

/// Serves `data` at `/style.css` and sends `request`, as `exchange` does.
fn exchangeEmbedded(opts: dusty.EmbeddedOptions, request: []const u8, out: []u8) ![]const u8 {
    var server = dusty.Server(void).init(std.testing.allocator, std.testing.io, .{ .listeners = loopback }, {});
    defer server.deinit();
    server.router.embedded("/style.css", "body { color: red }", opts);
    return send(&server, request, out);
}

fn send(server: *dusty.Server(void), request: []const u8, out: []u8) ![]const u8 {
    const io = std.testing.io;

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{server});
    defer server_future.cancel(io) catch {};

    try server.waitReady(io);
    const stream = try server.address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    try writer.interface.writeAll(request);
    try writer.interface.flush();

    var read_buf: [1024]u8 = undefined;
    var reader: test_socket.DeadlineReader = .init(stream, io, &read_buf);
    var sink: std.Io.Writer = .fixed(out);
    _ = reader.interface.streamRemaining(&sink) catch |err| switch (err) {
        // A timeout fails the test; a reset after the response leaves
        // what came for the caller's checks.
        error.ReadFailed => if (reader.err.? == error.ReadTimedOut) return error.ReadTimedOut,
        // `out` is full: the caller's checks see what fit.
        error.WriteFailed => {},
    };
    return sink.buffered();
}

fn testDir() !std.testing.TmpDir {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    errdefer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "style.css", .data = "body { color: red }" });
    try tmp.dir.createDir(io, "docs", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/index.html", .data = "<h1>docs</h1>" });
    return tmp;
}

fn header(response: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, response, "\r\n");
    while (lines.next()) |line| {
        if (line.len == 0) return null;
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " ");
    }
    return null;
}

fn body(response: []const u8) []const u8 {
    const end = std.mem.find(u8, response, "\r\n\r\n") orelse return "";
    return response[end + 4 ..];
}

test "static: serves a file with its type and length" {
    var tmp = try testDir();
    defer tmp.cleanup();

    var out: [4096]u8 = undefined;
    const got = try exchange(tmp.dir, "/assets", .{}, "GET /assets/style.css HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 200"));
    try std.testing.expectEqualStrings("text/css; charset=UTF-8", header(got, "Content-Type").?);
    try std.testing.expectEqualStrings("19", header(got, "Content-Length").?);
    try std.testing.expect(header(got, "ETag") != null);
    try std.testing.expectEqualStrings("body { color: red }", body(got));
}

test "static: HEAD reports the length and sends no body" {
    var tmp = try testDir();
    defer tmp.cleanup();

    var out: [4096]u8 = undefined;
    const got = try exchange(tmp.dir, "/assets", .{}, "HEAD /assets/style.css HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 200"));
    try std.testing.expectEqualStrings("19", header(got, "Content-Length").?);
    try std.testing.expectEqualStrings("", body(got));
}

test "static: a matching If-None-Match is a 304" {
    var tmp = try testDir();
    defer tmp.cleanup();

    var out: [4096]u8 = undefined;
    const first = try exchange(tmp.dir, "/", .{}, "GET /style.css HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out);
    var etag_buf: [64]u8 = undefined;
    const etag = etag_buf[0..header(first, "ETag").?.len];
    @memcpy(etag, header(first, "ETag").?);

    var request_buf: [256]u8 = undefined;
    const request = try std.fmt.bufPrint(&request_buf, "GET /style.css HTTP/1.1\r\nHost: x\r\nIf-None-Match: W/{s}\r\nConnection: close\r\n\r\n", .{etag});
    const got = try exchange(tmp.dir, "/", .{}, request, &out);
    try std.testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 304"));
    try std.testing.expectEqualStrings(etag, header(got, "ETag").?);
    try std.testing.expectEqualStrings("", body(got));
}

test "static: a directory redirects to its slash, then serves its index" {
    var tmp = try testDir();
    defer tmp.cleanup();

    var out: [4096]u8 = undefined;
    const redirect = try exchange(tmp.dir, "/", .{}, "GET /docs?x=1 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, redirect, "HTTP/1.1 301"));
    try std.testing.expectEqualStrings("/docs/?x=1", header(redirect, "Location").?);

    // Not `//docs/`, which a browser would take for a host.
    const doubled = try exchange(tmp.dir, "/", .{}, "GET //docs HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expectEqualStrings("/docs/", header(doubled, "Location").?);

    const index = try exchange(tmp.dir, "/", .{}, "GET /docs/ HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, index, "HTTP/1.1 200"));
    try std.testing.expectEqualStrings("text/html; charset=UTF-8", header(index, "Content-Type").?);
    try std.testing.expectEqualStrings("<h1>docs</h1>", body(index));
}

test "static: the index redirect for an empty path keeps to this host" {
    const h = struct {
        var dir: std.Io.Dir = undefined;
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            // An HTTP/2 request with a scheme of its own may name no path.
            req.url = "?x=1";
            const files: Static = .{ .dir = dir, .options = .{} };
            if (!try files.serve(req, res)) return error.NotFound;
        }
    };
    var tmp = try testDir();
    defer tmp.cleanup();
    h.dir = tmp.dir;
    var server = dusty.Server(void).init(std.testing.allocator, std.testing.io, .{ .listeners = loopback }, {});
    defer server.deinit();
    server.router.get("/", h.handle);
    var out: [4096]u8 = undefined;
    const got = try send(&server, "GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 301"));
    try std.testing.expectEqualStrings("/?x=1", header(got, "Location").?);
}

test "static: missing files and escapes from the directory are 404s" {
    var tmp = try testDir();
    defer tmp.cleanup();

    var out: [4096]u8 = undefined;
    for ([_][]const u8{
        "GET /assets/nope.css HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
        "GET /assets/../style.css HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
        "GET /assets/%2e%2e/style.css HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
        "GET /assets/docs/..%2f..%2fstyle.css HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
        "GET /assets/style.css/ HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
    }) |request| {
        const got = try exchange(tmp.dir, "/assets", .{}, request, &out);
        try std.testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 404"));
    }
}

/// A GET of `/style.css` with `headers` added, on its own connection.
fn getStyle(dir: std.Io.Dir, headers: []const u8, out: []u8) ![]const u8 {
    var request_buf: [512]u8 = undefined;
    const request = try std.fmt.bufPrint(&request_buf, "GET /style.css HTTP/1.1\r\nHost: x\r\n{s}Connection: close\r\n\r\n", .{headers});
    return exchange(dir, "/", .{}, request, out);
}

test "static: a range is a 206 with that part of the file" {
    var tmp = try testDir();
    defer tmp.cleanup();

    var out: [4096]u8 = undefined;
    const got = try getStyle(tmp.dir, "Range: bytes=5-9\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 206"));
    try std.testing.expectEqualStrings("bytes 5-9/19", header(got, "Content-Range").?);
    try std.testing.expectEqualStrings("5", header(got, "Content-Length").?);
    try std.testing.expectEqualStrings("{ col", body(got));

    const suffix = try getStyle(tmp.dir, "Range: bytes=-3\r\n", &out);
    try std.testing.expectEqualStrings("bytes 16-18/19", header(suffix, "Content-Range").?);
    try std.testing.expectEqualStrings("d }", body(suffix));
}

test "static: a range past the end is a 416" {
    var tmp = try testDir();
    defer tmp.cleanup();

    var out: [4096]u8 = undefined;
    const got = try getStyle(tmp.dir, "Range: bytes=19-\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 416"));
    try std.testing.expectEqualStrings("bytes */19", header(got, "Content-Range").?);
    try std.testing.expectEqualStrings("", body(got));
}

test "static: Last-Modified drives If-Modified-Since, If-Unmodified-Since and If-Range" {
    var tmp = try testDir();
    defer tmp.cleanup();

    var out: [4096]u8 = undefined;
    const first = try getStyle(tmp.dir, "", &out);
    try std.testing.expectEqualStrings("bytes", header(first, "Accept-Ranges").?);
    var date_buf: [64]u8 = undefined;
    const last_modified = date_buf[0..header(first, "Last-Modified").?.len];
    @memcpy(last_modified, header(first, "Last-Modified").?);

    var headers_buf: [256]u8 = undefined;

    const not_modified = try getStyle(tmp.dir, try std.fmt.bufPrint(&headers_buf, "If-Modified-Since: {s}\r\n", .{last_modified}), &out);
    try std.testing.expect(std.mem.startsWith(u8, not_modified, "HTTP/1.1 304"));

    const modified = try getStyle(tmp.dir, "If-Modified-Since: Thu, 01 Jan 1970 00:00:00 GMT\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, modified, "HTTP/1.1 200"));

    const failed = try getStyle(tmp.dir, "If-Unmodified-Since: Thu, 01 Jan 1970 00:00:00 GMT\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, failed, "HTTP/1.1 412"));
    try std.testing.expectEqualStrings("", body(failed));

    const ranged = try getStyle(tmp.dir, try std.fmt.bufPrint(&headers_buf, "Range: bytes=0-3\r\nIf-Range: {s}\r\n", .{last_modified}), &out);
    try std.testing.expect(std.mem.startsWith(u8, ranged, "HTTP/1.1 206"));

    // A validator that no longer matches gets the whole file.
    const stale = try getStyle(tmp.dir, "Range: bytes=0-3\r\nIf-Range: \"stale\"\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, stale, "HTTP/1.1 200"));
    try std.testing.expectEqualStrings("body { color: red }", body(stale));
}

test "static: a precompressed copy is served to a client that accepts it" {
    const io = std.testing.io;
    var tmp = try testDir();
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "style.css.gz", .data = "gzipped" });
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/index.html.br", .data = "brotli" });
    const opts: dusty.StaticOptions = .{ .precompressed = &.{ .br, .gzip } };

    var out: [4096]u8 = undefined;
    const gzipped = try exchange(tmp.dir, "/", opts, "GET /style.css HTTP/1.1\r\nHost: x\r\nAccept-Encoding: br, gzip\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, gzipped, "HTTP/1.1 200"));
    try std.testing.expectEqualStrings("gzip", header(gzipped, "Content-Encoding").?);
    try std.testing.expectEqualStrings("text/css; charset=UTF-8", header(gzipped, "Content-Type").?);
    try std.testing.expectEqualStrings("Accept-Encoding", header(gzipped, "Vary").?);
    try std.testing.expect(std.mem.endsWith(u8, header(gzipped, "ETag").?, "-gzip\""));
    try std.testing.expectEqualStrings("gzipped", body(gzipped));

    const plain = try exchange(tmp.dir, "/", opts, "GET /style.css HTTP/1.1\r\nHost: x\r\nAccept-Encoding: br\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expectEqual(null, header(plain, "Content-Encoding"));
    try std.testing.expectEqualStrings("Accept-Encoding", header(plain, "Vary").?);
    try std.testing.expectEqualStrings("body { color: red }", body(plain));

    const index = try exchange(tmp.dir, "/", opts, "GET /docs/ HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip, br\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expectEqualStrings("br", header(index, "Content-Encoding").?);
    try std.testing.expectEqualStrings("text/html; charset=UTF-8", header(index, "Content-Type").?);
    try std.testing.expectEqualStrings("brotli", body(index));
}

test "static: something other than a regular file is a 404" {
    // Windows: not supported, a permanent limit of this fixture (no
    // /dev/null to link to, and symlinks need privilege there). The
    // file-kind check itself is the same code everywhere.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = try testDir();
    defer tmp.cleanup();
    try tmp.dir.symLink(std.testing.io, "/dev/null", "null", .{});

    var out: [4096]u8 = undefined;
    // Without `resolve_beneath`, which would refuse the link first.
    const got = try exchange(tmp.dir, "/", .{ .resolve_beneath = false }, "GET /null HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 404"));
}

/// `secret.txt` beside `root/`, which holds the files of `testDir` and symlinks:
/// out through relative and absolute links, in through relative ones, and an
/// index and a precompressed copy that point out. Returns the tmp dir; serve
/// its `root`. A platform that cannot make symlinks skips the test.
fn linkTree() !struct { tmp: std.testing.TmpDir, root: std.Io.Dir } {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    errdefer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = "secret" });
    try tmp.dir.createDir(io, "root", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{});
    errdefer root.close(io);
    try root.writeFile(io, .{ .sub_path = "style.css", .data = "body { color: red }" });
    try root.createDir(io, "docs", .default_dir);
    try root.writeFile(io, .{ .sub_path = "docs/index.html", .data = "<h1>docs</h1>" });
    try root.writeFile(io, .{ .sub_path = "plain.css", .data = "plain" });
    try root.createDir(io, "leak", .default_dir);

    // Windows: creating a symlink needs SeCreateSymbolicLinkPrivilege
    // (Developer Mode); GitHub's runners have it.
    const secret_abs = try tmp.dir.realPathFileAlloc(io, "secret.txt", std.testing.allocator);
    defer std.testing.allocator.free(secret_abs);
    const links = [_][2][]const u8{
        .{ "../secret.txt", "out.txt" },
        .{ secret_abs, "abs.txt" },
        .{ "..", "up" },
        .{ "style.css", "alias.css" },
        .{ "docs", "d" },
        .{ "../../secret.txt", "leak/index.html" },
        .{ "../secret.txt", "plain.css.br" },
    };
    for (links) |l| root.symLink(io, l[0], l[1], .{ .is_directory = std.mem.eql(u8, l[1], "up") or std.mem.eql(u8, l[1], "d") }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    return .{ .tmp = tmp, .root = root };
}

/// The three claims about escapes that hold on every tier, for `opts`.
fn expectEscapesRefused(opts: dusty.StaticOptions) !void {
    var fixture = try linkTree();
    defer fixture.tmp.cleanup();
    defer fixture.root.close(std.testing.io);

    var out: [4096]u8 = undefined;
    for ([_][]const u8{ "/out.txt", "/abs.txt", "/up/secret.txt", "/up", "/leak/" }) |path| {
        var request_buf: [128]u8 = undefined;
        const request = try std.fmt.bufPrint(&request_buf, "GET {s} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", .{path});
        const got = try exchange(fixture.root, "/", opts, request, &out);
        try std.testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 404"));
        try std.testing.expect(std.mem.find(u8, got, "secret") == null);
        try std.testing.expectEqual(null, header(got, "Location"));
    }

    // The refused copy counts as missing: the plain file is served.
    var with_br = opts;
    with_br.precompressed = &.{.br};
    const plain = try exchange(fixture.root, "/", with_br, "GET /plain.css HTTP/1.1\r\nHost: x\r\nAccept-Encoding: br\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, plain, "HTTP/1.1 200"));
    try std.testing.expectEqual(null, header(plain, "Content-Encoding"));
    try std.testing.expectEqualStrings("plain", body(plain));
}

test "static: a symlink out of the directory is a 404 by default" {
    try expectEscapesRefused(.{});
}

test "static: the real-path check refuses a symlink out of the directory" {
    // The verify code on every platform, where the natural tier may be the kernel's.
    const beneath = @import("../beneath.zig");
    beneath.test_force = .verify;
    defer beneath.test_force = null;
    try expectEscapesRefused(.{});
}

test "static: relative symlinks that stay inside the directory are served" {
    const beneath = @import("../beneath.zig");
    for ([_]?beneath.Tier{ null, .verify }) |forced| {
        beneath.test_force = forced;
        defer beneath.test_force = null;
        var fixture = try linkTree();
        defer fixture.tmp.cleanup();
        defer fixture.root.close(std.testing.io);

        var out: [4096]u8 = undefined;
        const alias = try exchange(fixture.root, "/", .{}, "GET /alias.css HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out);
        try std.testing.expect(std.mem.startsWith(u8, alias, "HTTP/1.1 200"));
        try std.testing.expectEqualStrings("body { color: red }", body(alias));
        const dir = try exchange(fixture.root, "/", .{}, "GET /d/ HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out);
        try std.testing.expect(std.mem.startsWith(u8, dir, "HTTP/1.1 200"));
        try std.testing.expectEqualStrings("<h1>docs</h1>", body(dir));
    }
}

test "static: resolve_beneath = false follows a symlink out of the directory" {
    var fixture = try linkTree();
    defer fixture.tmp.cleanup();
    defer fixture.root.close(std.testing.io);

    var out: [4096]u8 = undefined;
    const got = try exchange(fixture.root, "/", .{ .resolve_beneath = false }, "GET /out.txt HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 200"));
    try std.testing.expectEqualStrings("secret", body(got));
}

test "embedded: serves the content, with a 304 for its ETag" {
    var out: [4096]u8 = undefined;
    const got = try exchangeEmbedded(.{}, "GET /style.css HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 200"));
    try std.testing.expectEqualStrings("text/css; charset=UTF-8", header(got, "Content-Type").?);
    try std.testing.expectEqual(null, header(got, "Last-Modified"));
    try std.testing.expectEqualStrings("body { color: red }", body(got));
    var etag_buf: [64]u8 = undefined;
    const etag = etag_buf[0..header(got, "ETag").?.len];
    @memcpy(etag, header(got, "ETag").?);

    var request_buf: [256]u8 = undefined;
    const request = try std.fmt.bufPrint(&request_buf, "GET /style.css HTTP/1.1\r\nHost: x\r\nIf-None-Match: {s}\r\nConnection: close\r\n\r\n", .{etag});
    const not_modified = try exchangeEmbedded(.{}, request, &out);
    try std.testing.expect(std.mem.startsWith(u8, not_modified, "HTTP/1.1 304"));
    try std.testing.expectEqualStrings("", body(not_modified));
}

test "embedded: a range is a 206, and If-Modified-Since says nothing without an mtime" {
    var out: [4096]u8 = undefined;
    // Without an mtime, a date says nothing either way.
    const dated = try exchangeEmbedded(.{}, "GET /style.css HTTP/1.1\r\nHost: x\r\nIf-Modified-Since: Thu, 01 Jan 2099 00:00:00 GMT\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, dated, "HTTP/1.1 200"));

    const ranged = try exchangeEmbedded(.{}, "GET /style.css HTTP/1.1\r\nHost: x\r\nRange: bytes=5-9\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, ranged, "HTTP/1.1 206"));
    try std.testing.expectEqualStrings("bytes 5-9/19", header(ranged, "Content-Range").?);
    try std.testing.expectEqualStrings("{ col", body(ranged));
}

test "embedded: a compressed copy is served to a client that accepts it" {
    const opts: dusty.EmbeddedOptions = .{ .br = "brotli", .gzip = "gzipped" };

    var out: [4096]u8 = undefined;
    const gzipped = try exchangeEmbedded(opts, "GET /style.css HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expectEqualStrings("gzip", header(gzipped, "Content-Encoding").?);
    try std.testing.expectEqualStrings("text/css; charset=UTF-8", header(gzipped, "Content-Type").?);
    try std.testing.expectEqualStrings("Accept-Encoding", header(gzipped, "Vary").?);
    try std.testing.expect(std.mem.endsWith(u8, header(gzipped, "ETag").?, "-gzip\""));
    try std.testing.expectEqualStrings("gzipped", body(gzipped));

    const brotli = try exchangeEmbedded(opts, "GET /style.css HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip, br\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expectEqualStrings("br", header(brotli, "Content-Encoding").?);
    try std.testing.expectEqualStrings("brotli", body(brotli));

    const plain = try exchangeEmbedded(opts, "GET /style.css HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expectEqual(null, header(plain, "Content-Encoding"));
    try std.testing.expectEqualStrings("Accept-Encoding", header(plain, "Vary").?);
    try std.testing.expectEqualStrings("body { color: red }", body(plain));
}

test "static: the client's q-values pick the precompressed copy, a tie goes to the server's order" {
    const io = std.testing.io;
    var tmp = try testDir();
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "style.css.gz", .data = "gzipped" });
    try tmp.dir.writeFile(io, .{ .sub_path = "style.css.br", .data = "brotli" });
    const opts: dusty.StaticOptions = .{ .precompressed = &.{ .br, .gzip } };

    var out: [4096]u8 = undefined;
    // br is preferred by the server, but the client rates gzip higher.
    const gz = try exchange(tmp.dir, "/", opts, "GET /style.css HTTP/1.1\r\nHost: x\r\nAccept-Encoding: br;q=0.5, gzip\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expectEqualStrings("gzip", header(gz, "Content-Encoding").?);
    // A tie goes to the server's order.
    const br = try exchange(tmp.dir, "/", opts, "GET /style.css HTTP/1.1\r\nHost: x\r\nAccept-Encoding: gzip, br\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expectEqualStrings("br", header(br, "Content-Encoding").?);
}

test "static: Cache-Control goes out with a file, not with a 416" {
    var tmp = try testDir();
    defer tmp.cleanup();
    const opts: dusty.StaticOptions = .{ .cache_control = "public, max-age=60" };

    var out: [4096]u8 = undefined;
    const ok = try exchange(tmp.dir, "/", opts, "GET /style.css HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, ok, "HTTP/1.1 200"));
    try std.testing.expectEqualStrings("public, max-age=60", header(ok, "Cache-Control").?);
    const range = try exchange(tmp.dir, "/", opts, "GET /style.css HTTP/1.1\r\nHost: x\r\nRange: bytes=900-\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expect(std.mem.startsWith(u8, range, "HTTP/1.1 416"));
    try std.testing.expectEqual(null, header(range, "Cache-Control"));
}

test "static: newer web types have their media types" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_][2][]const u8{
        .{ "a.avif", "image/avif" },
        .{ "a.webmanifest", "application/manifest+json" },
        .{ "a.js.map", "application/json" },
        .{ "a.otf", "font/otf" },
        .{ "a.csv", "text/csv; charset=UTF-8" },
        .{ "a.md", "text/markdown; charset=UTF-8" },
    };
    for (cases) |case| try tmp.dir.writeFile(io, .{ .sub_path = case[0], .data = "x" });
    var out: [4096]u8 = undefined;
    for (cases) |case| {
        var req_buf: [128]u8 = undefined;
        const req = try std.fmt.bufPrint(&req_buf, "GET /{s} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", .{case[0]});
        const resp = try exchange(tmp.dir, "/", .{}, req, &out);
        try std.testing.expectEqualStrings(case[1], header(resp, "Content-Type").?);
    }
}

/// The directory `sendFileRoute` serves from.
var sendfile_dir: std.Io.Dir = undefined;

/// The download handler a solo developer writes: the file the request
/// names, under one directory.
fn sendFileRoute(req: *dusty.Request, res: *dusty.Response) !void {
    _ = try res.sendFile(sendfile_dir, req.params.get("name").?, .{});
}

/// The same, with the name from the query string, percent-decoded.
fn sendFileQuery(req: *dusty.Request, res: *dusty.Response) !void {
    _ = try res.sendFile(sendfile_dir, req.queryParam("file") orelse return error.NotFound, .{});
}

fn exchangeSendFile(request: []const u8, out: []u8) ![]const u8 {
    var server = dusty.Server(void).init(std.testing.allocator, std.testing.io, .{ .listeners = loopback }, {});
    defer server.deinit();
    server.router.get("/files/*name", sendFileRoute);
    server.router.get("/download", sendFileQuery);
    return send(&server, request, out);
}

test "sendFile: a request path cannot leave the directory through .. or an absolute path" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = "top secret" });
    try tmp.dir.createDir(io, "public", .default_dir);
    try tmp.dir.createDir(io, "public/sub", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "public/report.txt", .data = "report" });
    sendfile_dir = try tmp.dir.openDir(io, "public", .{});
    defer sendfile_dir.close(io);

    var out: [4096]u8 = undefined;
    for ([_][]const u8{
        "GET /files/report.txt HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
        "GET /download?file=./report.txt HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
    }) |request| {
        const ok = try exchangeSendFile(request, &out);
        try std.testing.expect(std.mem.startsWith(u8, ok, "HTTP/1.1 200"));
        try std.testing.expectEqualStrings("report", body(ok));
    }

    const top = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(top);
    var abs_buf: [1024]u8 = undefined;
    const absolute = try std.fmt.bufPrint(&abs_buf, "GET /download?file={s}/secret.txt HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", .{top});
    for ([_][]const u8{
        "GET /files/../secret.txt HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
        "GET /files/sub/../../secret.txt HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
        "GET /files/./../secret.txt HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
        "GET /download?file=..%2Fsecret.txt HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
        "GET /download?file=sub/../../secret.txt HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
        absolute,
    }) |request| {
        const got = try exchangeSendFile(request, &out);
        try std.testing.expect(std.mem.indexOf(u8, got, "top secret") == null);
        try std.testing.expect(std.mem.startsWith(u8, got, "HTTP/1.1 404"));
    }
}

test "static: serve leaves the tier alone when prepareStatic already ran" {
    // The App prepares before it starts HTTP/3 beside `serve`; `serve` running
    // it again would write what other executors read.
    const beneath = @import("../beneath.zig");
    beneath.test_force = .verify;
    defer beneath.test_force = null;
    var tmp = try testDir();
    defer tmp.cleanup();
    var server = dusty.Server(void).init(std.testing.allocator, std.testing.io, .{ .listeners = loopback }, {});
    defer server.deinit();
    server.router.static("/", tmp.dir, .{});
    try server.prepareStatic();
    try std.testing.expect(server.static_prepared);
    const root = server.router.statics.items[0].root_real.?;
    server.beneath = .kernel;
    var out: [2048]u8 = undefined;
    _ = try send(&server, "GET /style.css HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &out);
    try std.testing.expectEqual(beneath.Tier.kernel, server.beneath);
    try std.testing.expectEqual(root.ptr, server.router.statics.items[0].root_real.?.ptr);
}
