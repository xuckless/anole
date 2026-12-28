// Adapted from lalinsky/dusty (MIT, Copyright (c) 2025 Lukas Lalinsky and
// contributors), base d3cb485, via Anole's fork xuckless/dusty 86d152f.
// See LICENSE.dusty and THIRD_PARTY_NOTICES.

const std = @import("std");
const wait = @import("anole_test_wait");
const dusty = @import("root.zig");
const loopback_addr: dusty.Address = .{ .ip = .{ .ip4 = .loopback(0) } };
const loopback: []const dusty.Listener = &.{.{ .address = loopback_addr }};

test "Client: fetch GET request" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.get("/api", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            res.body = "Hello from API!\n";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.waitReady(io);

    const port = server.address.ip.getPort();

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/api", .{port});

    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    var response = try client.fetch(url, .{});
    defer response.deinit();

    try std.testing.expectEqual(.ok, response.status());

    const body = try response.body();
    try std.testing.expect(body != null);
    try std.testing.expectEqualStrings("Hello from API!\n", body.?);
}

test "Client: pool evicts dead connection after server goes away" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.get("/test", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            res.body = "OK";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.waitReady(io);

    const port = server.address.ip.getPort();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/test", .{port});

    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    // A healthy fetch parks a keep-alive connection in the pool.
    {
        var response = try client.fetch(url, .{});
        defer response.deinit();

        try std.testing.expectEqual(.ok, response.status());
        _ = try response.body();
    }
    try std.testing.expectEqual(@as(usize, 1), client.pool().idle_len);

    // The server goes away, killing the pooled connection.
    server_future.cancel(io) catch {};

    // The fetch over the dead pooled connection fails...
    var failed = false;
    if (client.fetch(url, .{})) |response| {
        var r = response;
        r.deinit();
    } else |_| {
        failed = true;
    }
    try std.testing.expect(failed);

    // ...and the dead connection must be evicted, not returned to the pool,
    // so the next fetch dials fresh instead of re-acquiring it forever.
    try std.testing.expectEqual(@as(usize, 0), client.pool().idle_len);
}

test "Client: redirect failing after connection release does not double-release" {
    const io = std.testing.io;

    const Ctx = struct {
        location: []const u8,
    };

    // Find a port with no listener behind it: bind, note the port, close.
    // Redirecting there makes the redirect fetch fail at dial time, after
    // the first connection was already released back to the pool.
    const dead_port = blk: {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var listener = try addr.listen(io, .{});
        const p = listener.socket.address.getPort();
        listener.deinit(io);
        break :blk p;
    };

    var location_buf: [64]u8 = undefined;
    var ctx: Ctx = .{
        .location = try std.fmt.bufPrint(&location_buf, "http://127.0.0.1:{d}/", .{dead_port}),
    };

    var server = dusty.Server(Ctx).init(std.testing.allocator, io, .{ .listeners = loopback }, &ctx);
    defer server.deinit();

    server.router.get("/redirect", struct {
        fn handle(c: *Ctx, req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            res.status = .found;
            try res.header("Location", c.location);
        }
    }.handle);

    server.router.get("/ok", struct {
        fn handle(c: *Ctx, req: *dusty.Request, res: *dusty.Response) !void {
            _ = c;
            _ = req;
            res.body = "OK";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(Ctx)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.waitReady(io);

    const port = server.address.ip.getPort();
    var url_buf: [64]u8 = undefined;
    const redirect_url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/redirect", .{port});

    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    var failed = false;
    if (client.fetch(redirect_url, .{})) |response| {
        var r = response;
        r.deinit();
    } else |_| {
        failed = true;
    }
    try std.testing.expect(failed);

    // The connection was released back to the pool before the redirect
    // failed; the failure must not release it a second time.
    try std.testing.expectEqual(1, client.pool().idle_len);

    // The pooled connection is still usable.
    var ok_url_buf: [64]u8 = undefined;
    const ok_url = try std.fmt.bufPrint(&ok_url_buf, "http://127.0.0.1:{d}/ok", .{port});
    {
        var response = try client.fetch(ok_url, .{});
        defer response.deinit();

        try std.testing.expectEqual(.ok, response.status());
        _ = try response.body();
    }
    try std.testing.expectEqual(1, client.pool().idle_len);
}

test "Client: a connection with an unread response body is drained and reused" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.get("/test", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            res.body = "some response body";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.waitReady(io);

    const port = server.address.ip.getPort();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/test", .{port});

    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    {
        var response = try client.fetch(url, .{ .stream = true });
        defer response.deinit();

        try std.testing.expectEqual(.ok, response.status());
    }
    try client.pool().drains.await(io);
    try std.testing.expectEqual(1, client.pool().idle_len);

    // Reused rather than joined by a second connection.
    {
        var response = try client.fetch(url, .{});
        defer response.deinit();

        try std.testing.expectEqualStrings("some response body", (try response.body()).?);
    }
    try std.testing.expectEqual(1, client.pool().idle_len);
}

test "Client: an unread body that is too long or stalls is not drained into the pool" {
    const io = std.testing.io;
    const long_head = "HTTP/1.1 200 OK\r\nContent-Length: 300000\r\n\r\n";
    const long = try std.testing.allocator.alloc(u8, long_head.len + 300000);
    defer std.testing.allocator.free(long);
    @memcpy(long[0..long_head.len], long_head);
    @memset(long[long_head.len..], 'x');

    const heads = [_][]const u8{ long, "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\npartial" };
    for (heads) |head| {
        var peer: StallingServer = undefined;
        try peer.start(io, head);
        defer peer.stop(io);

        var client = dusty.Client.init(std.testing.allocator, io, .{});
        defer client.deinit();
        {
            var response = try client.fetch(try peer.url(), .{ .stream = true });
            defer response.deinit();
        }
        try client.pool().drains.await(io);
        try std.testing.expectEqual(0, client.pool().idle_len);
    }
}

test "Client: deinit with a drain in progress leaves no task or allocation behind" {
    const io = std.testing.io;
    var peer: StallingServer = undefined;
    try peer.start(io, "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\npartial");
    defer peer.stop(io);

    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();
    var response = try client.fetch(try peer.url(), .{ .stream = true });
    response.deinit();
}

test "Client: pool survives concurrent fetches on a shared client" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.get("/test", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            _ = req;
            res.body = "OK";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.waitReady(io);

    const port = server.address.ip.getPort();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/test", .{port});

    // More workers than idle slots, so releases keep racing against evictions.
    const max_idle = 4;
    const workers = 8;
    const rounds = 20;

    var client = dusty.Client.init(std.testing.allocator, io, .{ .max_idle_connections = max_idle });
    defer client.deinit();

    const worker = struct {
        fn run(c: *dusty.Client, u: []const u8) !void {
            for (0..rounds) |_| {
                var response = try c.fetch(u, .{});
                defer response.deinit();

                try std.testing.expectEqual(.ok, response.status());
                const body = try response.body();
                try std.testing.expectEqualStrings("OK", body.?);
            }
        }
    }.run;

    const WorkerFuture = std.Io.Future(@typeInfo(@TypeOf(worker)).@"fn".return_type.?);
    var futures: [workers]WorkerFuture = undefined;
    var started: usize = 0;
    errdefer for (futures[0..started]) |*f| f.cancel(io) catch {};

    while (started < workers) : (started += 1) {
        futures[started] = try io.concurrent(worker, .{ &client, url });
    }

    var first_err: ?anyerror = null;
    for (&futures) |*f| {
        f.await(io) catch |err| {
            if (first_err == null) first_err = err;
        };
    }
    if (first_err) |err| return err;

    // The pool respects max_idle; a corrupted idle list shows up as a leak
    // or a double free when deinit walks it under std.testing.allocator.
    try std.testing.expect(client.pool().idle_len <= max_idle);

    // Guard against the invariants above passing on a pool that never pooled
    // anything: connections must actually be getting reused.
    try std.testing.expect(client.pool().idle_len > 0);
}

/// An allocator that counts what goes through it, for tests that look at
/// what a client keeps.
const CountingAllocator = struct {
    child: std.mem.Allocator,
    live: std.atomic.Value(usize) = .init(0),
    allocs: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, a, ra) orelse return null;
        _ = self.live.fetchAdd(len, .monotonic);
        _ = self.allocs.fetchAdd(1, .monotonic);
        return p;
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(m, a, n, ra)) return false;
        _ = self.live.fetchAdd(n, .monotonic);
        _ = self.live.fetchSub(m.len, .monotonic);
        return true;
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(m, a, n, ra) orelse return null;
        _ = self.live.fetchAdd(n, .monotonic);
        _ = self.live.fetchSub(m.len, .monotonic);
        return p;
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(m, a, ra);
        _ = self.live.fetchSub(m.len, .monotonic);
    }
};

/// What a JSON API answers: about 9 KB.
const fan_in_body = body: {
    @setEvalBranchQuota(10_000);
    var body: []const u8 = "{\"items\":[";
    for (0..140) |_| body = body ++ "{\"name\":\"element-xxxxxxxxxxxxxxxxxxxxxxxx\",\"number\":1,\"group\":18},";
    break :body body ++ "{}]}";
};

test "Client: requests fanning in to one host reuse connections, not redial them" {
    // The shape that grew a server's memory without end: many handlers at
    // once calling one upstream through the shared client, which kept 8
    // idle connections. Every round closed the rest and dialed them again,
    // and their buffers went through the allocator each time.
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();
    server.router.get("/data.json", struct {
        fn handle(_: *dusty.Request, res: *dusty.Response) !void {
            res.content_type = .json;
            res.body = fan_in_body;
        }
    }.handle);
    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};
    try server.waitReady(io);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/data.json", .{server.address.ip.getPort()});

    var counting: CountingAllocator = .{ .child = std.testing.allocator };
    var client = dusty.Client.init(counting.allocator(), io, .{});
    defer client.deinit();

    const workers = 32;
    const Worker = struct {
        fn run(c: *dusty.Client, u: []const u8, rounds: usize) !void {
            for (0..rounds) |_| {
                var response = try c.fetch(u, .{});
                defer response.deinit();
                try std.testing.expectEqual(.ok, response.status());
                try std.testing.expectEqual(fan_in_body.len, (try response.body()).?.len);
            }
        }
    };
    const runAll = struct {
        fn runAll(_io: std.Io, c: *dusty.Client, u: []const u8, rounds: usize) !void {
            var futures: [workers]std.Io.Future(@typeInfo(@TypeOf(Worker.run)).@"fn".return_type.?) = undefined;
            var started: usize = 0;
            defer for (futures[0..started]) |*f| f.cancel(_io) catch {};
            while (started < workers) : (started += 1) futures[started] = try _io.concurrent(Worker.run, .{ c, u, rounds });
            var first_err: ?anyerror = null;
            for (futures[0..started]) |*f| f.await(_io) catch |err| {
                if (first_err == null) first_err = err;
            };
            started = 0;
            if (first_err) |err| return err;
        }
    }.runAll;

    try runAll(io, &client, url, 25);

    // Each worker holds one connection at a time, so there are never more
    // than `workers` busy at once, and the pool keeps every one of them:
    // nothing is closed and dialed again (with 8 kept, as before, about a
    // dial for every few requests).
    const dials = client.dials.load(.monotonic);
    try std.testing.expect(dials <= workers);
    try std.testing.expectEqual(dials, client.pool().idle_len);
    // What they hold is bounded: the buffers, and what a response's arena
    // keeps (`Connection.arena_retain_limit`).
    try std.testing.expect(counting.live.load(.monotonic) <= dials * 64 * 1024);

    // And another round takes the same connections.
    try runAll(io, &client, url, 5);
    try std.testing.expect(client.dials.load(.monotonic) <= workers);
}

test "Client: idle limits per host and in all" {
    const io = std.testing.io;
    const ok = struct {
        fn handle(_: *dusty.Request, res: *dusty.Response) !void {
            res.body = "OK";
        }
    }.handle;
    const run = struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run;

    // Two hosts to the pool: two ports.
    var server_a = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server_a.deinit();
    server_a.router.get("/", ok);
    var future_a = try io.concurrent(run, .{&server_a});
    defer future_a.cancel(io) catch {};
    var server_b = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server_b.deinit();
    server_b.router.get("/", ok);
    var future_b = try io.concurrent(run, .{&server_b});
    defer future_b.cancel(io) catch {};
    try server_a.waitReady(io);
    try server_b.waitReady(io);

    var buf_a: [64]u8 = undefined;
    var buf_b: [64]u8 = undefined;
    const host_a = try std.fmt.bufPrint(&buf_a, "http://127.0.0.1:{d}/", .{server_a.address.ip.getPort()});
    const host_b = try std.fmt.bufPrint(&buf_b, "http://127.0.0.1:{d}/", .{server_b.address.ip.getPort()});

    var client = dusty.Client.init(std.testing.allocator, io, .{ .max_idle_per_host = 2, .max_idle_connections = 3, .idle_timeout = null });
    defer client.deinit();
    const pool = client.pool();

    // Three at once to one host: three connections, of which two stay.
    {
        var held: [3]dusty.ClientResponse = undefined;
        for (&held) |*r| r.* = try client.fetch(host_a, .{});
        for (&held) |*r| r.deinit();
    }
    try std.testing.expectEqual(3, client.dials.load(.monotonic));
    try std.testing.expectEqual(2, pool.idle_len);

    // Two to the other host: the pool's limit in all closes the oldest.
    {
        var held: [2]dusty.ClientResponse = undefined;
        for (&held) |*r| r.* = try client.fetch(host_b, .{});
        for (&held) |*r| r.deinit();
    }
    try std.testing.expectEqual(5, client.dials.load(.monotonic));
    try std.testing.expectEqual(3, pool.idle_len);

    // Both hosts still reuse what they have.
    for ([_][]const u8{ host_a, host_b }) |url| {
        var r = try client.fetch(url, .{});
        r.deinit();
    }
    try std.testing.expectEqual(5, client.dials.load(.monotonic));
}

test "Client: idle connections close after idle_timeout" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();
    server.router.get("/", struct {
        fn handle(_: *dusty.Request, res: *dusty.Response) !void {
            res.body = "OK";
        }
    }.handle);
    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};
    try server.waitReady(io);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{server.address.ip.getPort()});

    var client = dusty.Client.init(std.testing.allocator, io, .{ .idle_timeout = .fromMilliseconds(50) });
    defer client.deinit();

    {
        var held: [2]dusty.ClientResponse = undefined;
        for (&held) |*r| r.* = try client.fetch(url, .{});
        for (&held) |*r| r.deinit();
    }
    // Two connections dialed (not idle_len: with a 50 ms idle_timeout the
    // pool may already have closed them by now).
    try std.testing.expectEqual(2, client.dials.load(.monotonic));

    // The pool's own task closes them, with no request to notice.
    try wait.waitUntil(io, "the pool closed its idle connections", &client, struct {
        fn empty(c: *dusty.Client) bool {
            return c.pool().idle_len == 0;
        }
    }.empty);

    // And the next request dials again.
    var r = try client.fetch(url, .{});
    r.deinit();
    try std.testing.expectEqual(3, client.dials.load(.monotonic));
}

test "Client: WebSocket upgrade" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    server.router.get("/ws", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            // The core's own upgrade (underscore API): the public
            // `anole.websocket.upgrade` lives above the core.
            var ws = try res._upgradeWebSocket(req) orelse {
                res.status = .bad_request;
                return;
            };

            try ws.send(.text, "Welcome!");

            while (true) {
                const msg = ws.receive() catch |err| switch (err) {
                    error.EndOfStream => return,
                    else => return err,
                };
                if (msg.type == .close) return;
                if (msg.type == .text or msg.type == .binary) {
                    try ws.send(msg.type, msg.data);
                }
            }
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.waitReady(io);

    const port = server.address.ip.getPort();

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "ws://127.0.0.1:{d}/ws", .{port});

    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    var ws = try client.connectWebSocket(url, .{});
    defer ws.deinit();

    const welcome = try ws.receive();
    try std.testing.expectEqual(.text, welcome.type);
    try std.testing.expectEqualStrings("Welcome!", welcome.data);

    try ws.send(.text, "Hello WebSocket!");

    const echo = try ws.receive();
    try std.testing.expectEqual(.text, echo.type);
    try std.testing.expectEqualStrings("Hello WebSocket!", echo.data);

    try ws.close(.normal, "done");
}

test "Client: unix socket fetch" {
    const builtin = @import("builtin");
    // Windows has AF_UNIX, but this test's socket path (/tmp) and
    // std.c.getpid do not exist there. TODO(S3, Windows dev-target parity):
    // a path under the test's temporary directory, then drop this line.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (!std.Io.net.has_unix_sockets) return error.SkipZigTest;

    const io = std.testing.io;

    var path_buf: [64]u8 = undefined;
    const socket_path = try std.fmt.bufPrint(&path_buf, "/tmp/dusty-client-test-unix-{d}.sock", .{std.c.getpid()});
    std.Io.Dir.cwd().deleteFile(io, socket_path) catch {};

    // Listening here, before the fetch: a bind error fails the test at once.
    const unix_addr = try std.Io.net.UnixAddress.init(socket_path);
    var listener = try unix_addr.listen(io, .{});
    defer listener.deinit(io);
    defer std.Io.Dir.cwd().deleteFile(io, socket_path) catch {};

    var server_future = try io.concurrent(struct {
        fn run(l: *std.Io.net.Server, _io: std.Io) !void {
            const stream = try l.accept(_io);
            defer stream.close(_io);
            defer stream.shutdown(_io, .both) catch {};

            var read_buf: [4096]u8 = undefined;
            var reader = stream.reader(_io, &read_buf);
            while (true) {
                const line = try reader.interface.takeDelimiterExclusive('\n');
                reader.interface.toss(1);
                if (std.mem.trimEnd(u8, line, "\r").len == 0) break;
            }

            var write_buf: [512]u8 = undefined;
            var writer = stream.writer(_io, &write_buf);
            try writer.interface.writeAll(
                "HTTP/1.1 200 OK\r\n" ++
                    "Content-Length: 14\r\n" ++
                    "Connection: close\r\n" ++
                    "\r\n" ++
                    "Hello, Docker!",
            );
            try writer.interface.flush();
        }
    }.run, .{ &listener, io });
    defer server_future.cancel(io) catch {};

    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    var response = try client.fetch("http://localhost/test", .{
        .unix_socket_path = socket_path,
    });
    defer response.deinit();

    try std.testing.expectEqual(.ok, response.status());

    const b = try response.body();
    try std.testing.expect(b != null);
    try std.testing.expectEqualStrings("Hello, Docker!", b.?);
}

const build_options = @import("build_options");

// Self-signed test certificate, made at build time by tests/test_cert.zig
// (`anole.tls.selfSigned`) in the directory the tests run in. It is CA:TRUE
// with SANs for localhost, 127.0.0.1 and ::1, so the same file serves as the
// server certificate and as the CA that validates it.
const test_cert_path = "certs/cert.pem";
const test_key_path = "certs/key.pem";

test "Server: one server serves a plain listener and a TLS listener" {
    if (!build_options.use_tls) return error.SkipZigTest;
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{
        .listeners = &.{
            .{ .address = loopback_addr },
            .{
                .address = loopback_addr,
                .tls = .{ .cert_path = test_cert_path, .key_path = test_key_path },
            },
        },
    }, {});
    defer server.deinit();

    server.router.get("/", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            res.body = if (req.secure) "over tls" else "in the clear";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.waitReady(io);

    var client = dusty.Client.init(std.testing.allocator, io, .{
        .tls = .{ .ca = .{ .file = test_cert_path } },
    });
    defer client.deinit();

    var url_buf: [64]u8 = undefined;
    const plain_url = try std.fmt.bufPrint(&url_buf, "http://localhost:{d}/", .{server.addresses[0].ip.getPort()});
    var plain = try client.fetch(plain_url, .{});
    defer plain.deinit();
    try std.testing.expectEqual(.ok, plain.status());
    try std.testing.expectEqualStrings("in the clear", (try plain.body()).?);

    const tls_url = try std.fmt.bufPrint(&url_buf, "https://localhost:{d}/", .{server.addresses[1].ip.getPort()});
    var secure = try client.fetch(tls_url, .{});
    defer secure.deinit();
    try std.testing.expectEqual(.ok, secure.status());
    try std.testing.expectEqualStrings("over tls", (try secure.body()).?);
}

test "Client: a redirect from https to http drops Authorization, Cookie and the Referer" {
    if (!build_options.use_tls) return error.SkipZigTest;
    const io = std.testing.io;

    // The plain peer the TLS listener redirects to, on the same host name:
    // it answers once and keeps the request head.
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var plain = try addr.listen(io, .{ .reuse_address = true });
    defer plain.deinit(io);
    const Seen = struct {
        head: [4096]u8 = undefined,
        len: usize = 0,

        fn run(seen: *@This(), l: *std.Io.net.Server, _io: std.Io) void {
            const s = l.accept(_io) catch return;
            defer s.close(_io);
            var rbuf: [4096]u8 = undefined;
            var rd = s.reader(_io, &rbuf);
            while (std.mem.indexOf(u8, rd.interface.buffered(), "\r\n\r\n") == null) {
                rd.interface.fillMore() catch return;
            }
            const head = rd.interface.buffered();
            @memcpy(seen.head[0..head.len], head);
            seen.len = head.len;
            var wbuf: [256]u8 = undefined;
            var w = s.writer(_io, &wbuf);
            w.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nplain") catch return;
            w.interface.flush() catch return;
        }

        fn has(seen: *const @This(), name: []const u8) bool {
            var lines = std.mem.splitSequence(u8, seen.head[0..seen.len], "\r\n");
            while (lines.next()) |line| {
                if (line.len > name.len and line[name.len] == ':' and std.ascii.eqlIgnoreCase(line[0..name.len], name)) return true;
            }
            return false;
        }
    };
    var seen: Seen = .{};
    var plain_future = try io.concurrent(Seen.run, .{ &seen, &plain, io });
    defer plain_future.cancel(io);

    const Ctx = struct { location: []const u8 };
    var location_buf: [64]u8 = undefined;
    var ctx: Ctx = .{
        .location = try std.fmt.bufPrint(&location_buf, "http://localhost:{d}/landed", .{plain.socket.address.getPort()}),
    };
    var server = dusty.Server(Ctx).init(std.testing.allocator, io, .{
        .listeners = &.{.{
            .address = loopback_addr,
            .tls = .{ .cert_path = test_cert_path, .key_path = test_key_path },
        }},
    }, &ctx);
    defer server.deinit();
    server.router.get("/", struct {
        fn handle(c: *Ctx, _: *dusty.Request, res: *dusty.Response) !void {
            res.status = .found;
            try res.header("Location", c.location);
        }
    }.handle);
    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(Ctx)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};
    try server.waitReady(io);

    var client = dusty.Client.init(std.testing.allocator, io, .{
        .tls = .{ .ca = .{ .file = test_cert_path } },
    });
    defer client.deinit();
    var headers = try dusty.Headers.init(std.testing.allocator, 4);
    defer headers.deinit(std.testing.allocator);
    try headers.put("Authorization", "Bearer secret");
    try headers.put("Cookie", "session=abc");
    try headers.put("X-Custom", "keep-me");

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "https://localhost:{d}/", .{server.address.ip.getPort()});
    {
        var response = try client.fetch(url, .{ .headers = &headers });
        defer response.deinit();
        try std.testing.expectEqual(.ok, response.status());
        try std.testing.expectEqualStrings("plain", (try response.body()).?);
    }
    // The peer's task has ended (it answered and closed), so its record is
    // complete.
    plain_future.await(io);
    try std.testing.expect(std.mem.startsWith(u8, seen.head[0..seen.len], "GET /landed HTTP/1.1\r\n"));
    try std.testing.expect(!seen.has("Authorization"));
    try std.testing.expect(!seen.has("Cookie"));
    try std.testing.expect(!seen.has("Referer"));
    try std.testing.expect(seen.has("X-Custom"));
}

/// One keep-alive request on a TLS connection of the test's own; the
/// handler answers "ok".
fn tlsRoundTrip(conn: anytype) !void {
    var wbuf: [256]u8 = undefined;
    var w = conn.writer(&wbuf);
    try w.interface.writeAll("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try w.interface.flush();
    var rbuf: [4096]u8 = undefined;
    var r = conn.reader(&rbuf);
    const status = try r.interface.takeDelimiterInclusive('\n');
    try std.testing.expect(std.mem.startsWith(u8, status, "HTTP/1.1 200"));
    while (true) {
        const line = try r.interface.takeDelimiterInclusive('\n');
        if (std.mem.eql(u8, line, "\r\n")) break;
    }
    try std.testing.expectEqualStrings("ok", try r.interface.take(2));
}

test "Server: reloadTls swaps a listener's certificate; open connections keep theirs, a failed reload changes nothing" {
    if (!build_options.use_tls) return error.SkipZigTest;
    const tls = @import("tls");
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const cert_pem = try std.Io.Dir.cwd().readFileAlloc(io, test_cert_path, gpa, .limited(64 * 1024));
    defer gpa.free(cert_pem);
    const key_pem = try std.Io.Dir.cwd().readFileAlloc(io, test_key_path, gpa, .limited(64 * 1024));
    defer gpa.free(key_pem);

    // The caller's configuration, which a reload reads again.
    var listeners = [_]dusty.Listener{.{ .address = loopback_addr, .tls = .{ .pem = .{ .cert = cert_pem, .key = key_pem } } }};
    var server = dusty.Server(void).init(gpa, io, .{ .listeners = &listeners }, {});
    defer server.deinit();
    server.router.get("/", struct {
        fn handle(_: *dusty.Request, res: *dusty.Response) !void {
            res.body = "ok";
        }
    }.handle);

    // Not running: only checks that it loads.
    try server.reloadTls();
    listeners[0].tls.?.pem.?.key = "not a key";
    try std.testing.expect(std.meta.isError(server.reloadTls()));
    listeners[0].tls.?.pem.?.key = key_pem;

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.waitReady(io);
    const ca: dusty.Ca = .{ .file = test_cert_path };
    var bundle = try ca.load(std.testing.allocator, io);
    defer bundle.deinit(std.testing.allocator);

    // A connection from before the reload.
    const stream = try server.address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var read_buf: [tls.input_buffer_len]u8 = undefined;
    var write_buf: [tls.output_buffer_len]u8 = undefined;
    var tcp_reader = stream.reader(io, &read_buf);
    var tcp_writer = stream.writer(io, &write_buf);
    var rng: std.Random.IoSource = .{ .io = io };
    var conn = try tls.client(&tcp_reader.interface, &tcp_writer.interface, .{
        .host = "localhost",
        .root_ca = bundle,
        .now = std.Io.Clock.real.now(io),
        .rng = rng.interface(),
    });
    try tlsRoundTrip(&conn);

    try server.reloadTls();
    // It keeps working, and new connections are served.
    try tlsRoundTrip(&conn);
    var client = dusty.Client.init(std.testing.allocator, io, .{ .tls = .{ .ca = ca } });
    defer client.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "https://localhost:{d}/", .{server.address.ip.getPort()});
    {
        var response = try client.fetch(url, .{});
        defer response.deinit();
        try std.testing.expectEqualStrings("ok", (try response.body()).?);
    }

    // A key that does not load: an error, and the listener
    // goes on with the one it has.
    listeners[0].tls.?.pem.?.key = "not a key";
    try std.testing.expect(std.meta.isError(server.reloadTls()));
    listeners[0].tls.?.pem.?.key = key_pem;
    {
        var response = try client.fetch(url, .{});
        defer response.deinit();
        try std.testing.expectEqualStrings("ok", (try response.body()).?);
    }
    try tlsRoundTrip(&conn);
}

test "Server: pipelined no_wait requests in one TLS record are answered in one write" {
    if (!build_options.use_tls) return error.SkipZigTest;
    const tls = @import("tls");
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{
        .listeners = &.{.{ .address = loopback_addr, .tls = .{ .cert_path = test_cert_path, .key_path = test_key_path } }},
    }, {});
    defer server.deinit();
    server.router.addRouteWith(.get, "/", struct {
        fn handle(_: *dusty.Request, res: *dusty.Response) !void {
            res.body = "ok";
        }
    }.handle, .{ .no_wait = true });
    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};
    try server.waitReady(io);

    const ca: dusty.Ca = .{ .file = test_cert_path };
    var bundle = try ca.load(std.testing.allocator, io);
    defer bundle.deinit(std.testing.allocator);
    const stream = try server.address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var read_buf: [tls.input_buffer_len]u8 = undefined;
    var write_buf: [tls.output_buffer_len]u8 = undefined;
    var tcp_reader = stream.reader(io, &read_buf);
    var tcp_writer = stream.writer(io, &write_buf);
    var rng: std.Random.IoSource = .{ .io = io };
    var conn = try tls.client(&tcp_reader.interface, &tcp_writer.interface, .{
        .host = "localhost",
        .root_ca = bundle,
        .now = std.Io.Clock.real.now(io),
        .rng = rng.interface(),
    });
    // One request first: the server is past the handshake, so what it
    // writes from here on is answers.
    try tlsRoundTrip(&conn);

    const before = dusty.Connection.TestSocketWrites.get();
    // One flush of a buffer that holds all three: one record, which the
    // server decrypts whole, so all three are buffered when the first is
    // answered.
    var wbuf: [256]u8 = undefined;
    var w = conn.writer(&wbuf);
    for (0..3) |_| try w.interface.writeAll("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n");
    try w.interface.flush();
    var rbuf: [4096]u8 = undefined;
    var r = conn.reader(&rbuf);
    for (0..3) |_| {
        const status = try r.interface.takeDelimiterInclusive('\n');
        try std.testing.expect(std.mem.startsWith(u8, status, "HTTP/1.1 200"));
        while (true) {
            const line = try r.interface.takeDelimiterInclusive('\n');
            if (std.mem.eql(u8, line, "\r\n")) break;
        }
        try std.testing.expectEqualStrings("ok", try r.interface.take(2));
    }
    try std.testing.expectEqual(@as(usize, 1), dusty.Connection.TestSocketWrites.get() - before);
}

/// A JSON string `n` bytes long, as the promoted-body tests send it: a
/// pattern between quotes.
fn promotedJson(arena: std.mem.Allocator, n: usize) ![]u8 {
    const s = try arena.alloc(u8, n - 2);
    for (s, 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i % 26));
    return s;
}

/// The body `promotedJson` makes `n` bytes of, with its quotes.
fn expectPromotedJson(body: []const u8, n: usize) !void {
    try std.testing.expectEqual(n, body.len);
    try std.testing.expectEqual('"', body[0]);
    try std.testing.expectEqual('"', body[n - 1]);
    for (body[1 .. n - 1], 0..) |c, i| try std.testing.expectEqual('a' + @as(u8, @intCast(i % 26)), c);
}

test "Server: a buffered body past 512 bytes written before the handler waits goes out whole, over TCP and TLS" {
    if (!build_options.use_tls) return error.SkipZigTest;
    const io = std.testing.io;

    const sync = struct {
        var started: std.Io.Event = .unset;
        var release: std.Io.Event = .unset;
    };

    var server = dusty.Server(void).init(std.testing.allocator, io, .{
        .listeners = &.{
            .{ .address = loopback_addr },
            .{ .address = loopback_addr, .tls = .{ .cert_path = test_cert_path, .key_path = test_key_path } },
        },
    }, {});
    defer server.deinit();
    // The body moves into a write buffer as it is written, and the handler
    // then waits holding it (a database call after `res.json`).
    server.router.get("/json/:n", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            const n = try std.fmt.parseInt(usize, req.params.get("n").?, 10);
            try res.json(try promotedJson(req.arena, n));
            sync.started.set(req.io);
            try sync.release.wait(req.io);
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};
    try server.waitReady(io);

    var client = dusty.Client.init(std.testing.allocator, io, .{ .tls = .{ .ca = .{ .file = test_cert_path } } });
    defer client.deinit();

    for ([_][]const u8{ "http", "https" }, 0..) |scheme, i| {
        for ([_]usize{ 513, 4096, 16384 - 512 }) |n| {
            sync.started = .unset;
            sync.release = .unset;
            var url_buf: [64]u8 = undefined;
            const url = try std.fmt.bufPrint(&url_buf, "{s}://localhost:{d}/json/{d}", .{ scheme, server.addresses[i].ip.getPort(), n });
            var fetch = try io.concurrent(struct {
                fn run(c: *dusty.Client, u: []const u8, len: usize) !void {
                    var response = try c.fetch(u, .{});
                    defer response.deinit();
                    try std.testing.expectEqual(.ok, response.status());
                    try expectPromotedJson((try response.body()).?, len);
                }
            }.run, .{ &client, url, n });
            errdefer fetch.cancel(io) catch {};
            try sync.started.wait(io);
            sync.release.set(io);
            try fetch.await(io);
        }
    }
}

test "Server: pipelined no_wait requests with 8 KiB bodies over TLS are answered whole and in order" {
    if (!build_options.use_tls) return error.SkipZigTest;
    const tls = @import("tls");
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{
        .listeners = &.{.{ .address = loopback_addr, .tls = .{ .cert_path = test_cert_path, .key_path = test_key_path } }},
    }, {});
    defer server.deinit();
    // The first is promoted and corked, the next ones go in behind it.
    server.router.addRouteWith(.get, "/json/:n", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            const n = try std.fmt.parseInt(usize, req.params.get("n").?, 10);
            try res.json(try promotedJson(req.arena, n));
        }
    }.handle, .{ .no_wait = true });
    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};
    try server.waitReady(io);

    const ca: dusty.Ca = .{ .file = test_cert_path };
    var bundle = try ca.load(std.testing.allocator, io);
    defer bundle.deinit(std.testing.allocator);
    const stream = try server.address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var read_buf: [tls.input_buffer_len]u8 = undefined;
    var write_buf: [tls.output_buffer_len]u8 = undefined;
    var tcp_reader = stream.reader(io, &read_buf);
    var tcp_writer = stream.writer(io, &write_buf);
    var rng: std.Random.IoSource = .{ .io = io };
    var conn = try tls.client(&tcp_reader.interface, &tcp_writer.interface, .{
        .host = "localhost",
        .root_ca = bundle,
        .now = std.Io.Clock.real.now(io),
        .rng = rng.interface(),
    });

    const sizes = [_]usize{ 8192, 8193, 600 };
    var wbuf: [512]u8 = undefined;
    var w = conn.writer(&wbuf);
    for (sizes) |n| try w.interface.print("GET /json/{d} HTTP/1.1\r\nHost: localhost\r\n\r\n", .{n});
    try w.interface.flush();
    var rbuf: [16384]u8 = undefined;
    var r = conn.reader(&rbuf);
    for (sizes) |n| {
        const status = try r.interface.takeDelimiterInclusive('\n');
        try std.testing.expect(std.mem.startsWith(u8, status, "HTTP/1.1 200"));
        var length: ?usize = null;
        while (true) {
            const line = try r.interface.takeDelimiterInclusive('\n');
            if (std.mem.eql(u8, line, "\r\n")) break;
            if (std.ascii.startsWithIgnoreCase(line, "content-length: ")) {
                length = try std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length: ".len..], " \r\n"), 10);
            }
        }
        try std.testing.expectEqual(n, length.?);
        try expectPromotedJson(try r.interface.take(n), n);
    }
}

test "Server: Expect: 100-continue with a body past 512 bytes written before the request body is read" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();
    // The 100 Continue goes out while the response body sits promoted.
    server.router.post("/upload", struct {
        fn handle(req: *dusty.Request, res: *dusty.Response) !void {
            try res.json(try promotedJson(req.arena, 2048));
            const body = (try req.body()) orelse "";
            try res.header("X-Got", try req.arena.dupe(u8, body));
        }
    }.handle);
    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};
    try server.waitReady(io);

    const stream = try server.address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var write_buf: [1024]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    var read_buf: [4096]u8 = undefined;
    var reader = stream.reader(io, &read_buf);

    try writer.interface.writeAll("POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\nExpect: 100-continue\r\n\r\n");
    try writer.interface.flush();
    try std.testing.expect(std.mem.indexOf(u8, try reader.interface.takeDelimiterInclusive('\n'), "100 Continue") != null);
    try std.testing.expectEqualStrings("\r\n", try reader.interface.takeDelimiterInclusive('\n'));
    try writer.interface.writeAll("hello");
    try writer.interface.flush();

    try std.testing.expect(std.mem.startsWith(u8, try reader.interface.takeDelimiterInclusive('\n'), "HTTP/1.1 200 "));
    var got = false;
    var length: ?usize = null;
    while (true) {
        const line = try reader.interface.takeDelimiterInclusive('\n');
        if (std.mem.eql(u8, line, "\r\n")) break;
        if (std.mem.eql(u8, line, "X-Got: hello\r\n")) got = true;
        if (std.ascii.startsWithIgnoreCase(line, "content-length: ")) {
            length = try std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length: ".len..], " \r\n"), 10);
        }
    }
    try std.testing.expect(got);
    try std.testing.expectEqual(@as(usize, 2048), length.?);
    try expectPromotedJson(try reader.interface.take(2048), 2048);
}

test "Server: tls.alpn_protocols is offered to the client through ALPN" {
    if (!build_options.use_tls) return error.SkipZigTest;
    const tls = @import("tls");
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{
        .listeners = &.{.{ .address = loopback_addr, .tls = .{
            .cert_path = test_cert_path,
            .key_path = test_key_path,
            .alpn_protocols = &.{"http/1.1"},
        } }},
    }, {});
    defer server.deinit();

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.waitReady(io);
    const ca: dusty.Ca = .{ .file = test_cert_path };
    var bundle = try ca.load(std.testing.allocator, io);
    defer bundle.deinit(std.testing.allocator);

    const stream = try server.address.ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var read_buf: [tls.input_buffer_len]u8 = undefined;
    var write_buf: [tls.output_buffer_len]u8 = undefined;
    var tcp_reader = stream.reader(io, &read_buf);
    var tcp_writer = stream.writer(io, &write_buf);
    var rng: std.Random.IoSource = .{ .io = io };

    // The client prefers h2; the server only lists http/1.1.
    const conn = try tls.client(&tcp_reader.interface, &tcp_writer.interface, .{
        .host = "localhost",
        .root_ca = bundle,
        .now = std.Io.Clock.real.now(io),
        .rng = rng.interface(),
        .alpn_protocols = &.{ "h2", "http/1.1" },
    });
    try std.testing.expectEqualStrings("http/1.1", conn.alpn_protocol orelse return error.NoAlpn);
}

test "Client: presents a client certificate for mutual TLS" {
    if (!build_options.use_tls) return error.SkipZigTest;
    const io = std.testing.io;

    // The test certificate is CA:TRUE and self-signed, so the same file serves
    // as the server certificate, the client certificate, and the CA that
    // validates both.
    var server = dusty.Server(void).init(std.testing.allocator, io, .{
        .listeners = &.{.{ .address = loopback_addr, .tls = .{
            .cert_path = test_cert_path,
            .key_path = test_key_path,
            .client_auth = .{ .ca = .{ .file = test_cert_path } },
        } }},
    }, {});
    defer server.deinit();

    server.router.get("/", struct {
        fn handle(_: *dusty.Request, res: *dusty.Response) !void {
            res.body = "authed";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.waitReady(io);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "https://localhost:{d}/", .{server.address.ip.getPort()});

    var client = dusty.Client.init(std.testing.allocator, io, .{
        .tls = .{
            .ca = .{ .file = test_cert_path },
            .client_certificate = .fromFiles(test_cert_path, test_key_path),
        },
    });
    defer client.deinit();

    var response = try client.fetch(url, .{});
    defer response.deinit();

    try std.testing.expectEqual(.ok, response.status());
    try std.testing.expectEqualStrings("authed", (try response.body()).?);
}

test "Client: CA and client certificate as PEM in memory, against a listener checking clients with a PEM CA" {
    if (!build_options.use_tls) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    // Read here only to have PEM text; nothing below sees a path.
    const cert_pem = try std.Io.Dir.cwd().readFileAlloc(io, test_cert_path, gpa, .limited(64 * 1024));
    defer gpa.free(cert_pem);
    const key_pem = try std.Io.Dir.cwd().readFileAlloc(io, test_key_path, gpa, .limited(64 * 1024));
    defer gpa.free(key_pem);

    var server = dusty.Server(void).init(gpa, io, .{
        .listeners = &.{.{ .address = loopback_addr, .tls = .{
            .pem = .{ .cert = cert_pem, .key = key_pem },
            .client_auth = .{ .ca = .{ .pem = cert_pem } },
        } }},
    }, {});
    defer server.deinit();

    server.router.get("/", struct {
        fn handle(_: *dusty.Request, res: *dusty.Response) !void {
            res.body = "authed from memory";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.waitReady(io);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "https://localhost:{d}/", .{server.address.ip.getPort()});

    var client = dusty.Client.init(std.testing.allocator, io, .{
        .tls = .{
            .ca = .{ .pem = cert_pem },
            .client_certificate = .{ .pem = .{ .cert = cert_pem, .key = key_pem } },
        },
    });
    defer client.deinit();

    var response = try client.fetch(url, .{});
    defer response.deinit();

    try std.testing.expectEqual(.ok, response.status());
    try std.testing.expectEqualStrings("authed from memory", (try response.body()).?);
}

test "TlsCa: .pem loads what .file loads" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const cert_pem = try std.Io.Dir.cwd().readFileAlloc(io, test_cert_path, gpa, .limited(64 * 1024));
    defer gpa.free(cert_pem);

    const from_file: dusty.Ca = .{ .file = test_cert_path };
    var a = try from_file.load(gpa, io);
    defer a.deinit(gpa);
    // Twice over, with CRLF line ends: the same certificate, kept once.
    const doubled = try std.mem.concat(gpa, u8, &.{ cert_pem, cert_pem });
    defer gpa.free(doubled);
    const crlf = try std.mem.replaceOwned(u8, gpa, doubled, "\n", "\r\n");
    defer gpa.free(crlf);
    const from_pem: dusty.Ca = .{ .pem = crlf };
    var b = try from_pem.load(gpa, io);
    defer b.deinit(gpa);

    try std.testing.expect(a.bytes.items.len > 0);
    try std.testing.expectEqualSlices(u8, a.bytes.items, b.bytes.items);
    try std.testing.expectEqual(a.map.count(), b.map.count());

    const cut: dusty.Ca = .{ .pem = cert_pem[0 .. cert_pem.len - 30] };
    try std.testing.expectError(error.MissingEndCertificateMarker, cut.load(gpa, io));
    const empty: dusty.Ca = .{ .pem = "" };
    var none = try empty.load(gpa, io);
    defer none.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), none.bytes.items.len);
}

test "Server: client_auth .require rejects a client with no certificate" {
    if (!build_options.use_tls) return error.SkipZigTest;
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{
        .listeners = &.{.{ .address = loopback_addr, .tls = .{
            .cert_path = test_cert_path,
            .key_path = test_key_path,
            .client_auth = .{ .ca = .{ .file = test_cert_path }, .mode = .require },
        } }},
    }, {});
    defer server.deinit();

    server.router.get("/", struct {
        fn handle(_: *dusty.Request, res: *dusty.Response) !void {
            res.body = "unreachable";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.waitReady(io);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "https://localhost:{d}/", .{server.address.ip.getPort()});

    var client = dusty.Client.init(std.testing.allocator, io, .{
        .tls = .{ .ca = .{ .file = test_cert_path } },
    });
    defer client.deinit();

    // In TLS 1.3 the client finishes its flight before the server can
    // reject the missing certificate, so the refusal surfaces on the
    // first read rather than as a handshake error -- and as the alert
    // the server actually sent, which is a layer below what the read
    // itself could report.
    try std.testing.expectError(error.TlsAlertCertificateRequired, client.fetch(url, .{}));
}

test "Server: client_auth .request accepts a client with no certificate" {
    if (!build_options.use_tls) return error.SkipZigTest;
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{
        .listeners = &.{.{ .address = loopback_addr, .tls = .{
            .cert_path = test_cert_path,
            .key_path = test_key_path,
            .client_auth = .{ .ca = .{ .file = test_cert_path }, .mode = .request },
        } }},
    }, {});
    defer server.deinit();

    server.router.get("/", struct {
        fn handle(_: *dusty.Request, res: *dusty.Response) !void {
            res.body = "anonymous";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.waitReady(io);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "https://localhost:{d}/", .{server.address.ip.getPort()});

    var client = dusty.Client.init(std.testing.allocator, io, .{
        .tls = .{ .ca = .{ .file = test_cert_path } },
    });
    defer client.deinit();

    var response = try client.fetch(url, .{});
    defer response.deinit();

    try std.testing.expectEqual(.ok, response.status());
    try std.testing.expectEqualStrings("anonymous", (try response.body()).?);
}

test "Client: rejects a server certificate the configured CA does not cover" {
    if (!build_options.use_tls) return error.SkipZigTest;
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{
        .listeners = &.{.{ .address = loopback_addr, .tls = .{ .cert_path = test_cert_path, .key_path = test_key_path } }},
    }, {});
    defer server.deinit();

    server.router.get("/", struct {
        fn handle(_: *dusty.Request, res: *dusty.Response) !void {
            res.body = "ok";
        }
    }.handle);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    try server.waitReady(io);
    const port = server.address.ip.getPort();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "https://localhost:{d}/", .{port});

    // The system trust store does not contain the self-signed test
    // cert, and says so: which certificate check failed is the whole
    // point of the answer here.
    var strict = dusty.Client.init(std.testing.allocator, io, .{});
    defer strict.deinit();
    try std.testing.expectError(error.CertificateIssuerNotFound, strict.fetch(url, .{}));

    // insecure_skip_verify takes it anyway.
    var lax = dusty.Client.init(std.testing.allocator, io, .{
        .tls = .{ .ca = .none, .insecure_skip_verify = true },
    });
    defer lax.deinit();
    var response = try lax.fetch(url, .{});
    defer response.deinit();
    try std.testing.expectEqual(.ok, response.status());
}

test "Client: ca .none without insecure_skip_verify is rejected" {
    if (!build_options.use_tls) return error.SkipZigTest;
    const io = std.testing.io;

    var client = dusty.Client.init(std.testing.allocator, io, .{
        .tls = .{ .ca = .none },
    });
    defer client.deinit();

    // Fails while loading the TLS material, before any connection is attempted.
    try std.testing.expectError(error.NoCertificateAuthority, client.fetch("https://localhost:1/", .{}));
}

test "Client: a response head too large for the buffer is rejected, not a panic" {
    const io = std.testing.io;

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    // A peer whose head never ends inside the client's buffer.
    var peer_future = try io.concurrent(struct {
        fn run(l: *std.Io.net.Server, _io: std.Io) void {
            const s = l.accept(_io) catch return;
            defer s.close(_io);
            var rbuf: [4096]u8 = undefined;
            var rd = s.reader(_io, &rbuf);
            rd.interface.fillMore() catch return;
            var wbuf: [1024]u8 = undefined;
            var w = s.writer(_io, &wbuf);
            w.interface.writeAll("HTTP/1.1 200 OK\r\nX-Big: ") catch {};
            w.interface.splatByteAll('A', 20000) catch {};
            w.interface.writeAll("\r\nContent-Length: 0\r\n\r\n") catch {};
            w.interface.flush() catch {};
            s.shutdown(_io, .both) catch {};
        }
    }.run, .{ &listener, io });
    defer peer_future.cancel(io);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port});

    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    try std.testing.expectError(error.HeadersTooLarge, client.fetch(url, .{}));

    peer_future.cancel(io);
}

/// Serves one response whose head is exactly `head_len` bytes -- a header
/// value padded so the terminating CRLFCRLF lands on the byte asked for --
/// with a five-byte body behind it, and checks what the client makes of it.
///
/// The body is the point: what the head does not use of the read buffer is
/// all the body reader gets, so a head that parses but leaves nothing behind
/// it fails only once something reads a body.
fn expectClientResultForHeadOfLength(head_len: usize, expected_body: ?[]const u8) !void {
    const io = std.testing.io;

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var peer_future = try io.concurrent(struct {
        fn run(l: *std.Io.net.Server, len: usize, _io: std.Io) void {
            const s = l.accept(_io) catch return;
            defer s.close(_io);
            var rbuf: [4096]u8 = undefined;
            var rd = s.reader(_io, &rbuf);
            rd.interface.fillMore() catch return;

            const prefix = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nX-Pad: ";
            const suffix = "\r\n\r\n";
            var wbuf: [1024]u8 = undefined;
            var w = s.writer(_io, &wbuf);
            w.interface.writeAll(prefix) catch {};
            w.interface.splatByteAll('A', len - prefix.len - suffix.len) catch {};
            w.interface.writeAll(suffix) catch {};
            w.interface.writeAll("hello") catch {};
            w.interface.flush() catch {};
            s.shutdown(_io, .both) catch {};
        }
    }.run, .{ &listener, head_len, io });
    defer peer_future.cancel(io);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port});

    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    if (expected_body) |want| {
        var resp = try client.fetch(url, .{});
        defer resp.deinit();
        try std.testing.expectEqualStrings(want, (try resp.body()) orelse "");
    } else {
        try std.testing.expectError(error.HeadersTooLarge, client.fetch(url, .{}));
    }

    peer_future.cancel(io);
}

test "Client: a response head of exactly the limit is read, body and all" {
    try expectClientResultForHeadOfLength(16384, "hello");
}

test "Client: a response head one byte over the limit is rejected" {
    try expectClientResultForHeadOfLength(16385, null);
}

test "Client: a response head ending exactly at the buffer end is rejected, not a panic" {
    try expectClientResultForHeadOfLength(16384 + 1024, null);
}

/// Serves `first` to whatever arrives, then `second` to the next request on
/// the same connection, and holds the connection open so that a client
/// waiting for a body that is not coming waits on the socket.
fn twoResponsePeer(comptime first: []const u8, comptime second: []const u8) type {
    return struct {
        fn run(l: *std.Io.net.Server, _io: std.Io) void {
            const s = l.accept(_io) catch return;
            defer s.close(_io);
            var rbuf: [4096]u8 = undefined;
            var rd = s.reader(_io, &rbuf);
            var wbuf: [1024]u8 = undefined;
            var w = s.writer(_io, &wbuf);
            rd.interface.fillMore() catch return;
            rd.interface.tossBuffered();
            w.interface.writeAll(first) catch return;
            w.interface.flush() catch return;
            rd.interface.fillMore() catch return;
            w.interface.writeAll(second) catch return;
            w.interface.flush() catch return;
            rd.interface.fillMore() catch {};
        }
    };
}

/// A HEAD response is allowed to carry the headers a GET would have, body
/// length and coding included, without the body. The client must not wait
/// for that body, and the connection must be reusable afterwards.
fn expectHeadThenGet(comptime head_response: []const u8) !void {
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var peer_future = try io.concurrent(twoResponsePeer(
        head_response,
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
    ).run, .{ &listener, io });
    defer peer_future.cancel(io);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port});
    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    {
        var resp = try client.fetch(url, .{ .method = .head });
        defer resp.deinit();
        try std.testing.expectEqual(.ok, resp.status());
        try std.testing.expectEqual(null, try resp.body());
    }
    {
        var resp = try client.fetch(url, .{});
        defer resp.deinit();
        try std.testing.expectEqualStrings("ok", (try resp.body()).?);
    }
    peer_future.cancel(io);
}

test "Client: HEAD response with Content-Length has no body and keeps the connection" {
    try expectHeadThenGet("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n");
}

test "Client: HEAD response with chunked Transfer-Encoding has no body" {
    try expectHeadThenGet("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n");
}

test "Client: HEAD response with Content-Encoding has no body to decode" {
    try expectHeadThenGet("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 25\r\n\r\n");
}

/// Answers the first connection keep-alive and closes it without reading
/// another request, then answers "fresh" on the next connection.
fn closeIdlePeer(l: *std.Io.net.Server, io: std.Io) void {
    const responses = [_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nfirst",
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nfresh",
    };
    for (responses) |response| {
        const s = l.accept(io) catch return;
        defer s.close(io);
        var rbuf: [4096]u8 = undefined;
        var rd = s.reader(io, &rbuf);
        var wbuf: [256]u8 = undefined;
        var w = s.writer(io, &wbuf);
        rd.interface.fillMore() catch return;
        w.interface.writeAll(response) catch return;
        w.interface.flush() catch return;
    }
}

test "Client: a stale pooled connection is retried for GET, not for POST" {
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port});
    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    for ([_]dusty.Method{ .get, .post }) |method| {
        var peer_future = try io.concurrent(closeIdlePeer, .{ &listener, io });
        defer peer_future.cancel(io);
        // On the second pass this is retried too: the peer closed "fresh".
        {
            var resp = try client.fetch(url, .{});
            defer resp.deinit();
            try std.testing.expectEqualStrings("first", (try resp.body()).?);
        }
        try std.testing.expectEqual(1, client.pool().idle_len);

        if (client.fetch(url, .{ .method = method, .body = "x" })) |r| {
            var resp = r;
            defer resp.deinit();
            try std.testing.expectEqual(.get, method);
            try std.testing.expectEqualStrings("fresh", (try resp.body()).?);
        } else |err| {
            try std.testing.expectEqual(.post, method);
            if (err == error.Canceled or err == error.Timeout) return err;
        }
    }
}

test "Client: a 2xx CONNECT response has no body and its connection is not pooled" {
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var peer_future = try io.concurrent(twoResponsePeer("HTTP/1.1 200 OK\r\n\r\n", "").run, .{ &listener, io });
    defer peer_future.cancel(io);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port});
    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    {
        var resp = try client.fetch(url, .{ .method = .connect });
        defer resp.deinit();
        try std.testing.expectEqual(.ok, resp.status());
        try std.testing.expectEqual(null, try resp.body());
    }
    try std.testing.expectEqual(0, client.pool().idle_len);
    peer_future.cancel(io);
}

// The exchange in #159: a server that sends Early Hints ahead of the real
// response, and then answers a second request on the same connection.
// That second answer is what shows the first one left nothing behind.
test "Client: an interim response is not the response, and does not poison the connection" {
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var peer_future = try io.concurrent(struct {
        fn run(l: *std.Io.net.Server, _io: std.Io) void {
            const s = l.accept(_io) catch return;
            defer s.close(_io);
            var rbuf: [4096]u8 = undefined;
            var rd = s.reader(_io, &rbuf);
            var wbuf: [1024]u8 = undefined;
            var w = s.writer(_io, &wbuf);
            rd.interface.fillMore() catch return;
            rd.interface.tossBuffered();
            w.interface.writeAll("HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\n") catch return;
            w.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nfirst") catch return;
            w.interface.flush() catch return;
            rd.interface.fillMore() catch return;
            w.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nsecond") catch return;
            w.interface.flush() catch return;
            rd.interface.fillMore() catch {};
        }
    }.run, .{ &listener, io });
    defer peer_future.cancel(io);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port});
    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    {
        var resp = try client.fetch(url, .{});
        defer resp.deinit();
        try std.testing.expectEqual(.ok, resp.status());
        try std.testing.expectEqual(null, resp.headers().get("Link"));
        try std.testing.expectEqualStrings("first", (try resp.body()).?);
    }
    {
        var resp = try client.fetch(url, .{});
        defer resp.deinit();
        try std.testing.expectEqualStrings("second", (try resp.body()).?);
    }
    peer_future.cancel(io);
}

test "Client: a redirect the client cannot follow does not leave its body for the next request" {
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    // A Location the client cannot resolve, on a response with a body and
    // a connection the server keeps open. The second response is served to
    // the next request wherever it arrives: on that connection, if the
    // client kept it, or on a new one.
    var peer_future = try io.concurrent(struct {
        fn run(l: *std.Io.net.Server, _io: std.Io) void {
            const responses = [_][]const u8{
                "HTTP/1.1 302 Found\r\nLocation: mailto:someone@example.com\r\nContent-Length: 2\r\n\r\nok",
                "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nsecond",
            };
            var next: usize = 0;
            while (next < responses.len) {
                const s = l.accept(_io) catch return;
                defer s.close(_io);
                var rbuf: [4096]u8 = undefined;
                var rd = s.reader(_io, &rbuf);
                var wbuf: [1024]u8 = undefined;
                var w = s.writer(_io, &wbuf);
                while (next < responses.len) {
                    rd.interface.fillMore() catch break;
                    rd.interface.tossBuffered();
                    w.interface.writeAll(responses[next]) catch return;
                    w.interface.flush() catch return;
                    next += 1;
                }
            }
        }
    }.run, .{ &listener, io });
    defer peer_future.cancel(io);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port});
    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    try std.testing.expectError(error.UnsupportedScheme, client.fetch(url, .{}));

    // Either a fresh connection, or the same one with nothing left over.
    var resp = try client.fetch(url, .{});
    defer resp.deinit();
    try std.testing.expectEqualStrings("second", (try resp.body()).?);
    peer_future.cancel(io);
}

test "Client: an IPv6 literal URL connects, with the brackets kept in the Host header" {
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parse("::1", 0);
    var listener = addr.listen(io, .{ .reuse_address = true }) catch |err| switch (err) {
        // No IPv6 loopback here.
        error.AddressUnavailable, error.AddressFamilyUnsupported => return error.SkipZigTest,
        else => |e| return e,
    };
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var peer_future = try io.concurrent(struct {
        fn run(l: *std.Io.net.Server, _io: std.Io, expected_port: u16) !void {
            const s = l.accept(_io) catch return;
            defer s.close(_io);
            var rbuf: [4096]u8 = undefined;
            var rd = s.reader(_io, &rbuf);
            var wbuf: [256]u8 = undefined;
            var w = s.writer(_io, &wbuf);
            try rd.interface.fillMore();
            var host_line_buf: [64]u8 = undefined;
            const host_line = try std.fmt.bufPrint(&host_line_buf, "Host: [::1]:{d}\r\n", .{expected_port});
            try std.testing.expect(std.mem.indexOf(u8, rd.interface.buffered(), host_line) != null);
            try w.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok");
            try w.interface.flush();
        }
    }.run, .{ &listener, io, port });
    defer peer_future.cancel(io) catch {};

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://[::1]:{d}/", .{port});
    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    var resp = try client.fetch(url, .{});
    defer resp.deinit();
    try std.testing.expectEqualStrings("ok", (try resp.body()).?);
    try peer_future.await(io);
}

/// A peer answers with `status_line` and a Location; following it would
/// fetch the second response, so the first one coming back is the proof.
fn expectLocationNotFollowed(comptime status_line: []const u8, expected: dusty.Status) !void {
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var peer_future = try io.concurrent(twoResponsePeer(
        status_line ++ "\r\nLocation: /elsewhere\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\nfollowed",
    ).run, .{ &listener, io });
    defer peer_future.cancel(io);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port});
    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    var resp = try client.fetch(url, .{});
    defer resp.deinit();
    try std.testing.expectEqual(expected, resp.status());
    try std.testing.expectEqual(null, try resp.body());
    peer_future.cancel(io);
}

test "Client: a 304 with a Location is not a redirect" {
    try expectLocationNotFollowed("HTTP/1.1 304 Not Modified", .not_modified);
}

test "Client: a 300 with a Location is not a redirect" {
    try expectLocationNotFollowed("HTTP/1.1 300 Multiple Choices", .multiple_choices);
}

test "Client: a 305 with a Location is not a redirect" {
    try expectLocationNotFollowed("HTTP/1.1 305 Use Proxy", .use_proxy);
}

/// Buffers one request, headers and Content-Length body, and returns it.
fn readWholeRequest(r: *std.Io.Reader) ![]const u8 {
    while (true) {
        const buf = r.buffered();
        if (std.mem.indexOf(u8, buf, "\r\n\r\n")) |end| {
            var len: usize = 0;
            var lines = std.mem.splitSequence(u8, buf[0..end], "\r\n");
            while (lines.next()) |line| {
                const prefix = "content-length:";
                if (line.len > prefix.len and std.ascii.eqlIgnoreCase(line[0..prefix.len], prefix)) {
                    len = try std.fmt.parseInt(usize, std.mem.trim(u8, line[prefix.len..], " "), 10);
                }
            }
            if (buf.len >= end + 4 + len) return buf[0 .. end + 4 + len];
        }
        try r.fillMore();
    }
}

/// A QUERY answered with `status_line` and a Location; the peer echoes the
/// redirected request back as the body.
fn expectQueryRedirect(comptime status_line: []const u8, expected_start: []const u8, expected_end: []const u8) !void {
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var peer_future = try io.concurrent(struct {
        fn run(l: *std.Io.net.Server, _io: std.Io) void {
            const s = l.accept(_io) catch return;
            defer s.close(_io);
            var rbuf: [4096]u8 = undefined;
            var rd = s.reader(_io, &rbuf);
            var wbuf: [4096]u8 = undefined;
            var w = s.writer(_io, &wbuf);
            const first = readWholeRequest(&rd.interface) catch return;
            rd.interface.toss(first.len);
            w.interface.writeAll(status_line ++ "\r\nLocation: /next\r\nContent-Length: 0\r\n\r\n") catch return;
            w.interface.flush() catch return;
            const request = readWholeRequest(&rd.interface) catch return;
            w.interface.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n{s}", .{ request.len, request }) catch return;
            w.interface.flush() catch return;
            rd.interface.fillMore() catch {};
        }
    }.run, .{ &listener, io });
    defer peer_future.cancel(io);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port});
    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    var resp = try client.fetch(url, .{ .method = .query, .body = "q=1" });
    defer resp.deinit();
    const echoed = (try resp.body()).?;
    try std.testing.expectStringStartsWith(echoed, expected_start);
    try std.testing.expectStringEndsWith(echoed, expected_end);
    peer_future.cancel(io);
}

test "Client: QUERY keeps its method and body on 302, and becomes GET on 303" {
    try expectQueryRedirect("HTTP/1.1 302 Found", "QUERY /next ", "\r\n\r\nq=1");
    try expectQueryRedirect("HTTP/1.1 303 See Other", "GET /next ", "\r\n\r\n");
}

/// Reads the request head, answers with `response` unless it is empty, and
/// closes with the body unread, which resets the connection under the
/// client's write.
fn rejectingPeer(listener: *std.Io.net.Server, io: std.Io, response: []const u8) void {
    const s = listener.accept(io) catch return;
    defer s.close(io);
    var rbuf: [4096]u8 = undefined;
    var rd = s.reader(io, &rbuf);
    var w = s.writer(io, &.{});
    while (std.mem.indexOf(u8, rd.interface.buffered(), "\r\n\r\n") == null) {
        rd.interface.fillMore() catch return;
    }
    w.interface.writeAll(response) catch return;
}

fn fetchRejected(client: *dusty.Client, response: []const u8) !dusty.ClientResponse {
    const io = client.io;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var peer_future = try io.concurrent(rejectingPeer, .{ &listener, io, response });
    defer peer_future.cancel(io);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{listener.socket.address.getPort()});

    // Well past what the socket buffers on both ends can take in.
    const body = try std.testing.allocator.alloc(u8, 16 << 20);
    defer std.testing.allocator.free(body);
    @memset(body, 'x');

    return client.fetch(url, .{ .method = .post, .body = body });
}

test "Client: a response sent while the request body is still going out is returned" {
    // Not supported on Windows (docs/clients.md, "HTTP/1.1 and HTTPS"):
    // the OS drops what was received once the connection is reset.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var client = dusty.Client.init(std.testing.allocator, std.testing.io, .{});
    defer client.deinit();

    {
        var resp = try fetchRejected(&client, "HTTP/1.1 413 Payload Too Large\r\nContent-Length: 8\r\nConnection: close\r\n\r\ntoo much");
        defer resp.deinit();
        try std.testing.expectEqual(.payload_too_large, resp.status());
        try std.testing.expectEqualStrings("too much", (try resp.body()).?);
    }
    try std.testing.expectEqual(0, client.pool().idle_len);

    // No answer: the write error, not the read that found nothing.
    if (fetchRejected(&client, "")) |r| {
        var unexpected = r;
        unexpected.deinit();
        return error.TestUnexpectedResult;
    } else |err| switch (err) {
        error.ConnectionResetByPeer, error.SocketUnconnected => {},
        else => return err,
    }
}

/// A peer that accepts one connection, sends `head` once the request has
/// arrived, and then holds the connection open without another byte until
/// canceled.
fn stallingPeer(listener: *std.Io.net.Server, io: std.Io, head: []const u8) void {
    const s = listener.accept(io) catch return;
    defer s.close(io);
    var rbuf: [4096]u8 = undefined;
    var rd = s.reader(io, &rbuf);
    var wbuf: [256]u8 = undefined;
    var w = s.writer(io, &wbuf);
    rd.interface.fillMore() catch return;
    w.interface.writeAll(head) catch return;
    w.interface.flush() catch return;
    // Nothing more is coming. The peer hanging up ends this early.
    rd.interface.fillMore() catch {};
}

const StallingServer = struct {
    listener: std.Io.net.Server,
    future: std.Io.Future(void),
    url_buf: [64]u8 = undefined,

    /// In place: the peer task holds a pointer to `listener`.
    fn start(self: *StallingServer, io: std.Io, head: []const u8) !void {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.listener = try addr.listen(io, .{ .reuse_address = true });
        errdefer self.listener.deinit(io);
        self.future = try io.concurrent(stallingPeer, .{ &self.listener, io, head });
    }

    fn url(self: *StallingServer) ![]const u8 {
        const port = self.listener.socket.address.getPort();
        return std.fmt.bufPrint(&self.url_buf, "http://127.0.0.1:{d}/", .{port});
    }

    fn stop(self: *StallingServer, io: std.Io) void {
        self.future.cancel(io);
        self.listener.deinit(io);
    }
};

fn millisSince(io: std.Io, started: std.Io.Clock.Timestamp) i64 {
    const ended = std.Io.Clock.Timestamp.now(io, .awake);
    return @intCast(@divTrunc(ended.raw.nanoseconds - started.raw.nanoseconds, std.time.ns_per_ms));
}

test "Client: a response head that never arrives is cut off by ClientOptions.timeout" {
    const io = std.testing.io;
    var peer: StallingServer = undefined;
    try peer.start(io, "");
    defer peer.stop(io);

    var client = dusty.Client.init(std.testing.allocator, io, .{
        .timeout = .fromMilliseconds(150),
    });
    defer client.deinit();

    const started = std.Io.Clock.Timestamp.now(io, .awake);
    try std.testing.expectError(error.Timeout, client.fetch(try peer.url(), .{}));
    const elapsed = millisSince(io, started);
    try std.testing.expect(elapsed >= 150);
    if (wait.timing()) try std.testing.expect(elapsed < 3000);

    // A request cut short leaves nothing behind to be reused.
    try std.testing.expectEqual(0, client.pool().idle_len);
}

test "Client: FetchOptions.timeout replaces the client default" {
    const io = std.testing.io;

    { // no default, but a limit on this request
        var peer: StallingServer = undefined;
        try peer.start(io, "");
        defer peer.stop(io);
        var client = dusty.Client.init(std.testing.allocator, io, .{ .timeout = null });
        defer client.deinit();
        try std.testing.expectError(error.Timeout, client.fetch(try peer.url(), .{
            .timeout = .{ .duration = .{ .raw = .fromMilliseconds(150), .clock = .awake } },
        }));
    }
    { // a default, lifted for this request
        var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
        defer server.deinit();
        server.router.get("/slow", struct {
            fn handle(req: *dusty.Request, res: *dusty.Response) !void {
                try req.io.sleep(.fromMilliseconds(300), .awake);
                res.body = "late";
            }
        }.handle);
        var server_future = try io.concurrent(struct {
            fn run(s: *dusty.Server(void)) !void {
                try s.run();
            }
        }.run, .{&server});
        defer server_future.cancel(io) catch {};
        try server.waitReady(io);

        var client = dusty.Client.init(std.testing.allocator, io, .{ .timeout = .fromMilliseconds(100) });
        defer client.deinit();
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/slow", .{server.address.ip.getPort()});

        var response = try client.fetch(url, .{ .timeout = .none });
        defer response.deinit();
        try std.testing.expectEqualStrings("late", (try response.body()).?);
    }
}

test "Client: the request deadline covers a body fetch reads" {
    const io = std.testing.io;
    // Ten bytes promised, five delivered, and then silence.
    var peer: StallingServer = undefined;
    try peer.start(io, "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nhello");
    defer peer.stop(io);
    var client = dusty.Client.init(std.testing.allocator, io, .{ .timeout = .fromMilliseconds(150) });
    defer client.deinit();

    // fetch reads the body, so it is fetch that runs out of time.
    try std.testing.expectError(error.Timeout, client.fetch(try peer.url(), .{}));
    try std.testing.expectEqual(0, client.pool().idle_len);
}

test "Client: a streamed body is read on the caller's time, past the request deadline [timing]" {
    // Sleeps past a 1 s deadline (K1), and needs the head to arrive within
    // it (D6): local test-timing only.
    try wait.requireTiming();
    const io = std.testing.io;
    // Ten bytes promised, five delivered, and then silence.
    var peer: StallingServer = undefined;
    try peer.start(io, "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nhello");
    defer peer.stop(io);
    // Room for the head on a loaded machine (scaled by the timeout
    // factor), and the body read only once the whole timeout has passed
    // since the fetch began (a lower bound, however long the head took).
    const timeout: std.Io.Duration = .fromMilliseconds(@as(i64, 1000) * wait.timeoutFactor());
    var client = dusty.Client.init(std.testing.allocator, io, .{ .timeout = timeout });
    defer client.deinit();

    // Streamed: fetch returns at the head, and what follows is on the
    // caller's time.
    const began = std.Io.Clock.awake.now(io);
    var response = try client.fetch(try peer.url(), .{ .stream = true });
    defer response.deinit();
    try std.testing.expectEqual(.ok, response.status());

    const past = timeout.nanoseconds + 200 * std.time.ns_per_ms - began.untilNow(io, .awake).nanoseconds;
    if (past > 0) try io.sleep(.fromNanoseconds(past), .awake);
    var buf: [64]u8 = undefined;
    var reader = try response.reader(&buf);
    try std.testing.expectEqualStrings("hello", try reader.interface.take(5));
}

test "Client: redirects share the request's budget" {
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();
    const Hops = struct {
        fn first(req: *dusty.Request, res: *dusty.Response) !void {
            try req.io.sleep(.fromMilliseconds(100), .awake);
            res.status = .found;
            try res.headers.put("Location", "/second");
        }
        fn second(req: *dusty.Request, res: *dusty.Response) !void {
            try req.io.sleep(.fromMilliseconds(100), .awake);
            res.body = "done";
        }
    };
    server.router.get("/first", Hops.first);
    server.router.get("/second", Hops.second);
    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};
    try server.waitReady(io);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/first", .{server.address.ip.getPort()});

    // Each hop alone is within the limit; the two together are not.
    var client = dusty.Client.init(std.testing.allocator, io, .{ .timeout = .fromMilliseconds(150) });
    defer client.deinit();
    try std.testing.expectError(error.Timeout, client.fetch(url, .{}));

    // The wait helper's deadline: a hang guard, not a claim on speed.
    var patient = dusty.Client.init(std.testing.allocator, io, .{ .timeout = wait.deadline() });
    defer patient.deinit();
    var response = try patient.fetch(url, .{});
    defer response.deinit();
    try std.testing.expectEqualStrings("done", (try response.body()).?);
}

fn expectRedirectFollowedWithoutDrain(comptime redirect_head: []const u8, config: dusty.ClientOptions) !void {
    const io = std.testing.io;
    var target: StallingServer = undefined;
    try target.start(io, "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\ndone");
    defer target.stop(io);

    var head_buf: [256]u8 = undefined;
    const head = try std.fmt.bufPrint(&head_buf, redirect_head, .{try target.url()});
    var redirector: StallingServer = undefined;
    try redirector.start(io, head);
    defer redirector.stop(io);

    var client = dusty.Client.init(std.testing.allocator, io, config);
    defer client.deinit();
    var response = try client.fetch(try redirector.url(), .{});
    defer response.deinit();
    try std.testing.expectEqualStrings("done", (try response.body()).?);
}

test "Client: a redirect body is not drained from a connection that won't be reused" {
    // The redirect bodies never finish, so draining one runs into the timeout.
    try expectRedirectFollowedWithoutDrain(
        "HTTP/1.1 301 Moved Permanently\r\nLocation: {s}\r\nConnection: close\r\n\r\npartial",
        .{ .timeout = .fromMilliseconds(2000) },
    );
    try expectRedirectFollowedWithoutDrain(
        "HTTP/1.1 301 Moved Permanently\r\nLocation: {s}\r\nContent-Length: 100\r\n\r\npartial",
        .{ .timeout = .fromMilliseconds(2000), .max_idle_connections = 0 },
    );
}

test "Server: res.compress gzips buffered and streamed bodies for a client that accepts it" {
    if (!@import("build_options").use_zlib) return error.SkipZigTest;
    const io = std.testing.io;

    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();

    const Handlers = struct {
        const line = "the quick brown fox jumps over the lazy dog\n";

        fn buffered(_: *dusty.Request, res: *dusty.Response) !void {
            res.compress = true;
            var w = try res.writer();
            for (0..100) |_| try w.interface.writeAll(line);
            try w.end();
        }

        fn streamed(_: *dusty.Request, res: *dusty.Response) !void {
            res.compress = true;
            var buf: [256]u8 = undefined;
            var w = try res.stream(&buf);
            for (0..50) |_| try w.interface.writeAll(line);
            try w.interface.flush();
            for (0..50) |_| try w.interface.writeAll(line);
            try w.end();
        }

        fn events(_: *dusty.Request, res: *dusty.Response) !void {
            res.compress = true;
            var buf: [256]u8 = undefined;
            var stream = try res.startEventStream(&buf);
            for (0..3) |_| try stream.send(line, .{ .event = "fox" });
            try stream.body.end();
        }

        fn short(_: *dusty.Request, res: *dusty.Response) !void {
            res.compress = true;
            res.body = line;
        }
    };
    server.router.get("/buffered", Handlers.buffered);
    server.router.get("/streamed", Handlers.streamed);
    server.router.get("/short", Handlers.short);
    server.router.get("/events", Handlers.events);

    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};

    const check = struct {
        fn fetch(client: *dusty.Client, port: u16, path: []const u8, identity: bool, encoding: dusty.ContentEncoding, expected: []const u8) !void {
            var url_buf: [64]u8 = undefined;
            const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}{s}", .{ port, path });
            var headers = try dusty.Headers.init(std.testing.allocator, 4);
            defer headers.deinit(std.testing.allocator);
            if (identity) try headers.put("Accept-Encoding", "identity");

            var response = try client.fetch(url, .{ .headers = &headers });
            defer response.deinit();
            try std.testing.expectEqual(encoding, response.contentEncoding());
            try std.testing.expectEqualStrings("Accept-Encoding", response.headers().get("Vary").?);
            try std.testing.expectEqualStrings(expected, (try response.body()).?);
        }
    }.fetch;

    try server.waitReady(io);
    const port = server.address.ip.getPort();

    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    const long = repeat(Handlers.line, 100);
    try check(&client, port, "/buffered", false, .gzip, long);
    try check(&client, port, "/streamed", false, .gzip, long);
    try check(&client, port, "/short", false, .identity, Handlers.line);
    const event = "event: fox\ndata: the quick brown fox jumps over the lazy dog\ndata: \n\n";
    try check(&client, port, "/events", false, .gzip, repeat(event, 3));
    try check(&client, port, "/buffered", true, .identity, long);
    try check(&client, port, "/streamed", true, .identity, long);
}

/// `s` repeated `n` times, for test fixtures. Zig 0.17 removed `**`.
fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    return comptime blk: {
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        const final = out;
        break :blk &final;
    };
}

// ---------------------------------------------------------------------------
// Retries and the circuit breaker (all by counting what the server saw; no
// timing is asserted).

const fast_retry: @import("resilience_core").Retry = .{
    .attempts = 4,
    .backoff = .{ .base = .fromMilliseconds(1), .max = .fromMilliseconds(1), .jitter = .none },
    .throttle = null,
};

const Flaky = struct {
    var hits: std.atomic.Value(u32) = .init(0);
    var methods_seen: std.atomic.Value(u32) = .init(0);
    /// The first `fail_first` requests answer `fail_status`.
    var fail_first: u32 = 0;
    var fail_status: dusty.Status = .service_unavailable;
    var retry_after: ?[]const u8 = null;

    fn reset(first: u32, status: dusty.Status, after: ?[]const u8) void {
        hits.store(0, .monotonic);
        methods_seen.store(0, .monotonic);
        fail_first = first;
        fail_status = status;
        retry_after = after;
    }

    fn handle(req: *dusty.Request, res: *dusty.Response) !void {
        _ = req;
        const n = hits.fetchAdd(1, .monotonic);
        if (n < fail_first) {
            res.status = fail_status;
            if (retry_after) |v| try res.header("Retry-After", v);
            res.body = "no\n";
            return;
        }
        res.body = "yes\n";
    }
};

fn withFlakyServer(comptime body: fn (std.Io, u16) anyerror!void) !void {
    const io = std.testing.io;
    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();
    server.router.get("/x", Flaky.handle);
    server.router.post("/x", Flaky.handle);
    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};
    try server.waitReady(io);
    try body(io, server.address.ip.getPort());
}

fn flakyUrl(buf: []u8, port: u16) ![]const u8 {
    return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}/x", .{port});
}

test "client retry: 503 twice then 200 is one fetch and three requests at the server" {
    Flaky.reset(2, .service_unavailable, null);
    try withFlakyServer(struct {
        fn run(io: std.Io, port: u16) !void {
            var buf: [64]u8 = undefined;
            var client = dusty.Client.init(std.testing.allocator, io, .{ .retry = fast_retry });
            defer client.deinit();
            var response = try client.fetch(try flakyUrl(&buf, port), .{});
            defer response.deinit();
            try std.testing.expectEqual(.ok, response.status());
            try std.testing.expectEqual(@as(u32, 3), Flaky.hits.load(.monotonic));
        }
    }.run);
}

test "client retry: the attempts run out and the last answer is returned" {
    Flaky.reset(100, .bad_gateway, null);
    try withFlakyServer(struct {
        fn run(io: std.Io, port: u16) !void {
            var buf: [64]u8 = undefined;
            var client = dusty.Client.init(std.testing.allocator, io, .{ .retry = fast_retry });
            defer client.deinit();
            var response = try client.fetch(try flakyUrl(&buf, port), .{});
            defer response.deinit();
            try std.testing.expectEqual(.bad_gateway, response.status());
            try std.testing.expectEqual(@as(u32, 4), Flaky.hits.load(.monotonic));
        }
    }.run);
}

test "client retry: POST is not retried; idempotent = true and an Idempotency-Key make it so" {
    try withFlakyServer(struct {
        fn run(io: std.Io, port: u16) !void {
            var buf: [64]u8 = undefined;
            const url = try flakyUrl(&buf, port);
            var client = dusty.Client.init(std.testing.allocator, io, .{ .retry = fast_retry });
            defer client.deinit();

            Flaky.reset(1, .service_unavailable, null);
            {
                var response = try client.fetch(url, .{ .method = .post, .body = "a" });
                defer response.deinit();
                try std.testing.expectEqual(.service_unavailable, response.status());
                try std.testing.expectEqual(@as(u32, 1), Flaky.hits.load(.monotonic));
            }

            Flaky.reset(1, .service_unavailable, null);
            {
                var response = try client.fetch(url, .{ .method = .post, .body = "a", .idempotent = true });
                defer response.deinit();
                try std.testing.expectEqual(.ok, response.status());
                try std.testing.expectEqual(@as(u32, 2), Flaky.hits.load(.monotonic));
            }

            Flaky.reset(1, .service_unavailable, null);
            {
                var headers = try dusty.Headers.init(std.testing.allocator, 4);
                defer headers.deinit(std.testing.allocator);
                try headers.put("Idempotency-Key", "k-1");
                var response = try client.fetch(url, .{ .method = .post, .body = "a", .headers = &headers });
                defer response.deinit();
                try std.testing.expectEqual(.ok, response.status());
                try std.testing.expectEqual(@as(u32, 2), Flaky.hits.load(.monotonic));
            }
        }
    }.run);
}

test "client retry: Retry-After above max_retry_after returns that answer at once; 0 retries" {
    try withFlakyServer(struct {
        fn run(io: std.Io, port: u16) !void {
            var buf: [64]u8 = undefined;
            const url = try flakyUrl(&buf, port);
            var policy = fast_retry;
            policy.max_retry_after = .fromSeconds(5);
            var client = dusty.Client.init(std.testing.allocator, io, .{ .retry = policy });
            defer client.deinit();

            // 3600 s is past the cap: one request, the 429 comes back.
            Flaky.reset(1, .too_many_requests, "3600");
            {
                var response = try client.fetch(url, .{});
                defer response.deinit();
                try std.testing.expectEqual(.too_many_requests, response.status());
                try std.testing.expectEqual(@as(u32, 1), Flaky.hits.load(.monotonic));
            }
            // 0 s: obeyed, the retry follows at once.
            Flaky.reset(1, .too_many_requests, "0");
            {
                var response = try client.fetch(url, .{});
                defer response.deinit();
                try std.testing.expectEqual(.ok, response.status());
                try std.testing.expectEqual(@as(u32, 2), Flaky.hits.load(.monotonic));
            }
            // An HTTP date in the past is no wait either.
            Flaky.reset(1, .service_unavailable, "Sun, 06 Nov 1994 08:49:37 GMT");
            {
                var response = try client.fetch(url, .{});
                defer response.deinit();
                try std.testing.expectEqual(.ok, response.status());
                try std.testing.expectEqual(@as(u32, 2), Flaky.hits.load(.monotonic));
            }
        }
    }.run);
}

test "client retry: retryAfterValue reads seconds and HTTP dates against an injected clock" {
    const C = dusty.Client;
    try std.testing.expectEqual(@as(i64, 7), C.retryAfterValue("7", 0).?.toSeconds());
    try std.testing.expectEqual(@as(i64, 0), C.retryAfterValue(" 0 ", 0).?.toSeconds());
    // 1994-11-06 08:49:37 GMT is 784111777.
    try std.testing.expectEqual(@as(i64, 30), C.retryAfterValue("Sun, 06 Nov 1994 08:49:37 GMT", 784111747).?.toSeconds());
    try std.testing.expectEqual(@as(i64, 0), C.retryAfterValue("Sun, 06 Nov 1994 08:49:37 GMT", 784111800).?.toSeconds());
    try std.testing.expect(C.retryAfterValue("soon", 0) == null);
    try std.testing.expect(C.retryAfterValue("", 0) == null);
}

test "client breaker: refused connects open it and the next fetch fails CircuitOpen without dialing" {
    const io = std.testing.io;
    var client = dusty.Client.init(std.testing.allocator, io, .{
        .breaker = .{ .consecutive_failures = 3, .failure_ratio = 0 },
    });
    defer client.deinit();

    // A port nobody listens on: bind and close one.
    const probe_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var probe = try probe_addr.listen(io, .{ .reuse_address = true });
    const port = probe.socket.address.getPort();
    probe.deinit(io);
    var buf: [64]u8 = undefined;
    const url = try flakyUrl(&buf, port);

    // Each refused connect is a breaker failure (design R9). `dials`
    // counts connections opened, so refused ones leave it at 0.
    for (0..3) |_| try std.testing.expectError(error.ConnectionRefused, client.fetch(url, .{}));
    try std.testing.expectEqual(@as(u64, 0), client.dials.load(.monotonic));
    // Open: the next fetch fails before any connect is tried.
    try std.testing.expectError(error.CircuitOpen, client.fetch(url, .{}));
    try std.testing.expectEqual(@as(u64, 0), client.dials.load(.monotonic));
}

test "client breaker: 404 answers never open it" {
    Flaky.reset(1000, .not_found, null);
    try withFlakyServer(struct {
        fn run(io: std.Io, port: u16) !void {
            var buf: [64]u8 = undefined;
            const url = try flakyUrl(&buf, port);
            var client = dusty.Client.init(std.testing.allocator, io, .{
                .breaker = .{ .consecutive_failures = 3, .failure_ratio = 0 },
            });
            defer client.deinit();
            for (0..10) |_| {
                var response = try client.fetch(url, .{});
                defer response.deinit();
                try std.testing.expectEqual(.not_found, response.status());
            }
            try std.testing.expectEqual(@as(u32, 10), Flaky.hits.load(.monotonic));
        }
    }.run);
}

/// A one-connection server that records the raw bytes of a chunked request
/// (through its last chunk and trailers) and answers 202.
const UploadServer = struct {
    listener: std.Io.net.Server,
    seen: [4096]u8 = undefined,
    seen_len: usize = 0,
    /// Set when `serve` returns: after the head and body, once its read
    /// hits the end of the connection.
    done: std.atomic.Value(bool) = .init(false),

    fn serve(self: *UploadServer, io: std.Io) void {
        defer self.done.store(true, .release);
        const stream = self.listener.accept(io) catch return;
        defer stream.close(io);
        var rbuf: [1024]u8 = undefined;
        var wbuf: [256]u8 = undefined;
        var reader = stream.reader(io, &rbuf);
        var writer = stream.writer(io, &wbuf);
        var in_head = true;
        var in_trailers = false;
        var chunk_left: ?usize = null;
        while (true) {
            if (chunk_left) |n| if (n > 0) {
                const data = reader.interface.take(n + 2) catch return;
                self.record(data);
                chunk_left = null;
                continue;
            };
            const line = reader.interface.takeDelimiterInclusive('\n') catch return;
            self.record(line);
            if (in_head) {
                if (std.mem.eql(u8, line, "\r\n")) in_head = false;
                continue;
            }
            if (in_trailers) {
                if (std.mem.eql(u8, line, "\r\n")) break;
                continue;
            }
            const size = std.fmt.parseInt(usize, std.mem.trimEnd(u8, line, "\r\n"), 16) catch return;
            if (size == 0) in_trailers = true else chunk_left = size;
        }
        writer.interface.writeAll("HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\n\r\n") catch return;
        writer.interface.flush() catch return;
        // Keeps the connection until the client closes it.
        _ = reader.interface.takeByte() catch {};
    }

    fn record(self: *UploadServer, bytes: []const u8) void {
        @memcpy(self.seen[self.seen_len..][0..bytes.len], bytes);
        self.seen_len += bytes.len;
    }
};

test "client: upload chunked with trailers" {
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var fake: UploadServer = .{ .listener = try addr.listen(io, .{ .reuse_address = true }) };
    defer fake.listener.deinit(io);
    var fake_future = try io.concurrent(UploadServer.serve, .{ &fake, io });
    defer fake_future.cancel(io);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/stream", .{fake.listener.socket.address.getPort()});
    var client = dusty.Client.init(std.testing.allocator, io, .{ .user_agent = "t" });
    defer client.deinit();

    var headers = try dusty.Headers.init(std.testing.allocator, 4);
    defer headers.deinit(std.testing.allocator);
    try headers.put("Content-Type", "text/plain");
    var up = try client.upload(url, .{ .headers = &headers, .trailer_names = &.{ "X-A", "X-B" } });
    try up.writer.writeAll("hello");
    try up.writer.flush();
    try up.writer.writeAll(" world");
    var trailers = try dusty.Headers.init(std.testing.allocator, 2);
    defer trailers.deinit(std.testing.allocator);
    try trailers.put("X-A", "1");
    var response = try up.finish(&trailers);
    defer response.deinit();
    try std.testing.expectEqual(.accepted, response.status());

    const raw = fake.seen[0..fake.seen_len];
    try std.testing.expect(std.mem.startsWith(u8, raw, "POST /stream HTTP/1.1\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, raw, "Transfer-Encoding: chunked\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "Trailer: X-A, X-B\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "Content-Type: text/plain\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "Content-Length") == null);
    try std.testing.expect(std.mem.endsWith(u8, raw, "\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\nX-A: 1\r\n\r\n"));
}

test "client: upload abort closes the connection and does not pool it" {
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var fake: UploadServer = .{ .listener = try addr.listen(io, .{ .reuse_address = true }) };
    defer fake.listener.deinit(io);
    var fake_future = try io.concurrent(UploadServer.serve, .{ &fake, io });
    defer fake_future.cancel(io);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/x", .{fake.listener.socket.address.getPort()});
    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    var up = try client.upload(url, .{});
    try up.writer.writeAll("partial");
    up.abort();
    try std.testing.expectEqual(@as(usize, 0), client.pool().idle_len);
    // The peer's read ends: the connection was closed, not leaked.
    try wait.waitFlag(io, "the peer saw the aborted upload's connection end", &fake.done);
    fake_future.await(io);
}

test "client: upload with an invalid trailer closes the connection and does not pool it" {
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var fake: UploadServer = .{ .listener = try addr.listen(io, .{ .reuse_address = true }) };
    defer fake.listener.deinit(io);
    var fake_future = try io.concurrent(UploadServer.serve, .{ &fake, io });
    defer fake_future.cancel(io);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/x", .{fake.listener.socket.address.getPort()});
    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    var up = try client.upload(url, .{ .trailer_names = &.{"X-A"} });
    try up.writer.writeAll("hello");
    var trailers = try dusty.Headers.init(std.testing.allocator, 1);
    defer trailers.deinit(std.testing.allocator);
    try trailers.put("X-A", "1\r\nX-B: 2");
    try std.testing.expectError(error.InvalidHeaderValue, up.finish(&trailers));
    try std.testing.expectEqual(@as(usize, 0), client.pool().idle_len);
    try wait.waitFlag(io, "the peer saw the failed upload's connection end", &fake.done);
    fake_future.await(io);
}

test "client: closeIdle closes idle pooled connections" {
    const io = std.testing.io;
    var server = dusty.Server(void).init(std.testing.allocator, io, .{ .listeners = loopback }, {});
    defer server.deinit();
    server.router.get("/", struct {
        fn handle(_: *dusty.Request, res: *dusty.Response) !void {
            res.body = "OK";
        }
    }.handle);
    var server_future = try io.concurrent(struct {
        fn run(s: *dusty.Server(void)) !void {
            try s.run();
        }
    }.run, .{&server});
    defer server_future.cancel(io) catch {};
    try server.waitReady(io);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{server.address.ip.getPort()});
    var client = dusty.Client.init(std.testing.allocator, io, .{});
    defer client.deinit();

    var held = try client.fetch(url, .{});
    held.deinit();
    try std.testing.expectEqual(@as(usize, 1), client.pool().idle_len);
    client.closeIdle();
    try std.testing.expectEqual(@as(usize, 0), client.pool().idle_len);
    // The next fetch dials again.
    var again = try client.fetch(url, .{});
    again.deinit();
    try std.testing.expectEqual(@as(u64, 2), client.dials.load(.monotonic));
}

test "Client: the body is cached once, whichever of body() and reader() asks first" {
    const io = std.testing.io;
    const Row = struct {
        name: []const u8,
        wire: []const u8,
        max: usize = 1024,
        // body() twice: same slice, or null
        expect_body: ?[]const u8,
    };
    const rows = [_]Row{
        .{ .name = "fixed length", .wire = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello", .expect_body = "hello" },
        .{ .name = "empty body", .wire = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", .expect_body = null },
        .{ .name = "204 has no body", .wire = "HTTP/1.1 204 No Content\r\n\r\n", .expect_body = null },
    };
    inline for (rows) |row| {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var listener = try addr.listen(io, .{ .reuse_address = true });
        defer listener.deinit(io);
        const port = listener.socket.address.getPort();
        var peer_future = try io.concurrent(twoResponsePeer(row.wire, "").run, .{ &listener, io });
        defer peer_future.cancel(io);

        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port});
        var client = dusty.Client.init(std.testing.allocator, io, .{});
        defer client.deinit();
        var resp = try client.fetch(url, .{});
        defer resp.deinit();

        const first = try resp.body();
        const second = try resp.body();
        if (row.expect_body) |want| {
            try std.testing.expectEqualStrings(want, first.?);
            try std.testing.expectEqual(first.?.ptr, second.?.ptr);
            try std.testing.expectEqual(first.?.len, second.?.len);
        } else {
            try std.testing.expectEqual(null, first);
            try std.testing.expectEqual(null, second);
        }

        // reader() after body() serves the cache; nothing is on the wire.
        var buf: [16]u8 = undefined;
        var r = try resp.reader(&buf);
        const got = try r.interface.allocRemaining(std.testing.allocator, .unlimited);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(row.expect_body orelse "", got);
        peer_future.cancel(io);
    }
}

test "Client: a body past max_response_size is ResponseTooLarge and not cached" {
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    var peer_future = try io.concurrent(twoResponsePeer("HTTP/1.1 200 OK\r\nContent-Length: 64\r\n\r\nxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", "").run, .{ &listener, io });
    defer peer_future.cancel(io);

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port});
    var client = dusty.Client.init(std.testing.allocator, io, .{ .max_response_size = 8 });
    defer client.deinit();
    var resp = try client.fetch(url, .{ .stream = true });
    defer resp.deinit();
    try std.testing.expectError(error.ResponseTooLarge, resp.body());
    // The failed read took the wire; nothing was cached.
    try std.testing.expectEqual(.reader_taken, std.meta.activeTag(resp._body_state));
    peer_future.cancel(io);
}
