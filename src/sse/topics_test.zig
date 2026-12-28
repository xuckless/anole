//! Tests of `anole.sse.Topics` over the fake `Out`: manual ticks with made-up
//! clocks, waits on results, no timing windows.

const std = @import("std");
const root = @import("root.zig");
const wait = @import("anole_test_wait");
const replay = @import("replay.zig");

const Topics = root.Topics;
const Subscriber = root.Subscriber;
const Fake = @import("out_fake.zig").Fake;

const gpa = std.testing.allocator;
const io = std.testing.io;

const Rec = struct {
    h: *Harness,
    sub: *Subscriber = undefined,
    done: std.atomic.Value(bool) = .init(false),
};

const Harness = struct {
    hub: Topics,
    fakes: std.ArrayList(*Fake) = .empty,
    recs: std.ArrayList(*Rec) = .empty,
    closed: std.atomic.Value(u32) = .init(0),
    last_reason: std.atomic.Value(u32) = .init(99),

    fn init(options: Topics.Options) !*Harness {
        const h = try gpa.create(Harness);
        var o = options;
        o._manual_ticks = true;
        h.* = .{ .hub = try Topics.init(gpa, io, o) };
        h.hub.fake_now_ms.store(1000, .monotonic);
        return h;
    }

    fn onClose(sub: *Subscriber, reason: root.CloseReason) void {
        const rec: *Rec = @ptrCast(@alignCast(sub.context.?));
        rec.h.last_reason.store(@backingInt(reason), .release);
        rec.done.store(true, .release);
        _ = rec.h.closed.fetchAdd(1, .release);
    }

    fn addWith(h: *Harness, topics: []const []const u8, last_header: ?[]const u8, last_n: u16, hold: bool) !*Fake {
        const f = try gpa.create(Fake);
        f.* = .init(gpa, io);
        f.hold = hold;
        try h.fakes.append(gpa, f);
        const rec = try gpa.create(Rec);
        rec.* = .{ .h = h };
        try h.recs.append(gpa, rec);
        rec.sub = try h.hub._attach(io, f.out(), .{ .topics = topics, .last = last_n, .context = rec, .on_close = onClose }, last_header);
        return f;
    }

    fn add(h: *Harness, topics: []const []const u8, last: ?[]const u8) !*Fake {
        return h.addWith(topics, last, 0, false);
    }

    fn add2(h: *Harness, topics: []const []const u8, last_n: u16) !*Fake {
        return h.addWith(topics, null, last_n, false);
    }

    fn addHeld(h: *Harness, topics: []const []const u8) !*Fake {
        return h.addWith(topics, null, 0, true);
    }

    fn subAt(h: *Harness, i: usize) *Subscriber {
        return h.recs.items[i].sub;
    }

    /// Waits until `f` has written `n` bytes.
    fn waitBytes(f: *Fake, n: usize) !void {
        const C = struct {
            f: *Fake,
            n: usize,
            fn have(c: @This()) bool {
                c.f.mutex.lockUncancelable(io);
                defer c.f.mutex.unlock(io);
                return c.f.bytes.items.len >= c.n;
            }
        };
        try wait.waitUntil(io, "the subscriber's bytes written", C{ .f = f, .n = n }, C.have);
    }

    /// Waits until `f`'s output holds `needle` (read under its lock).
    fn waitText(f: *Fake, needle: []const u8) !void {
        const C = struct {
            f: *Fake,
            needle: []const u8,
            fn has(c: @This()) bool {
                c.f.mutex.lockUncancelable(io);
                defer c.f.mutex.unlock(io);
                return std.mem.indexOf(u8, c.f.bytes.items, c.needle) != null;
            }
        };
        try wait.waitUntil(io, "the subscriber's output holds the text", C{ .f = f, .needle = needle }, C.has);
    }

    fn waitWrites(f: *Fake, n: usize) !void {
        try wait.waitAtLeast(io, "the subscriber's writes done", &f.writes_done, @intCast(n));
    }

    /// Waits until subscriber `i` is armed and its sender has finished
    /// (`last_write_ms` set by its last write, under the hub's lock).
    fn waitSettled(h: *Harness, i: usize) !void {
        const C = struct {
            h: *Harness,
            sub: *Subscriber,
            fn settled(c: @This()) bool {
                c.h.hub.mutex.lockUncancelable(io);
                defer c.h.hub.mutex.unlock(io);
                return c.sub.life != .opening and c.sub.life.sender() != .running;
            }
        };
        try wait.waitUntil(io, "the subscriber armed and its sender finished", C{ .h = h, .sub = h.subAt(i) }, C.settled);
    }

    fn waitClosed(h: *Harness, n: u32) !void {
        try wait.waitAtLeast(io, "the subscribers closed", &h.closed, n);
    }

    fn text(f: *Fake) []const u8 {
        return f.bytes.items;
    }

    fn deinit(h: *Harness) void {
        // Every subscriber still open: its peer goes, and the ends finish.
        var open: u32 = 0;
        const base = h.closed.load(.acquire);
        for (h.fakes.items) |f| f.open();
        for (h.recs.items) |rec| {
            if (!rec.done.load(.acquire)) {
                open += 1;
                Topics._gone(rec.sub);
            }
        }
        // A teardown cannot fail the test; a hang here is a bug.
        h.waitClosed(base + open) catch |err| std.debug.panic("sse test teardown: {t}", .{err});
        h.hub.deinit();
        for (h.fakes.items) |f| {
            f.open();
            f.deinit();
            gpa.destroy(f);
        }
        for (h.recs.items) |rec| gpa.destroy(rec);
        h.fakes.deinit(gpa);
        h.recs.deinit(gpa);
        gpa.destroy(h);
    }

    fn expectId(h: *Harness, buf: []u8, seq: u64) []const u8 {
        return std.fmt.bufPrint(buf, "id: {x:0>8}-{d}\n", .{ h.hub.epoch, seq }) catch unreachable;
    }
};

test "sse: publish reaches every subscriber once, in publish order" {
    const h = try Harness.init(.{ .replay = .{ .events = 1000 } });
    defer h.deinit();
    const topics = [_][]const u8{"news"};
    const a = try h.add(&topics, null);
    const b = try h.add(&topics, null);
    const c = try h.add(&topics, null);
    var expect: std.Io.Writer.Allocating = .init(gpa);
    defer expect.deinit();
    // The open line: the current id (0).
    try expect.writer.print("id: {x:0>8}-0\n\n", .{h.hub.epoch});
    for (0..200) |i| {
        var data: [16]u8 = undefined;
        const d = try std.fmt.bufPrint(&data, "e{d}", .{i});
        try std.testing.expectEqual(@as(usize, 3), try h.hub.publish("news", .{ .data = d }));
        try expect.writer.print("id: {x:0>8}-{d}\ndata: {s}\n\n", .{ h.hub.epoch, i + 1, d });
    }
    for ([_]*Fake{ a, b, c }) |f| {
        try Harness.waitBytes(f, expect.written().len);
        try std.testing.expectEqualStrings(expect.written(), Harness.text(f));
    }
}

test "sse: events queued behind a write go out in one write" {
    const h = try Harness.init(.{});
    defer h.deinit();
    // The open line's write is held; ten events queue behind it.
    const f = try h.addHeld(&.{"t"});
    f.held.wait(io) catch unreachable;
    for (0..10) |i| {
        var data: [8]u8 = undefined;
        _ = try h.hub.publish("t", .{ .data = try std.fmt.bufPrint(&data, "{d}", .{i}) });
    }
    f.open();
    try Harness.waitWrites(f, 2);
    f.mutex.lockUncancelable(io);
    defer f.mutex.unlock(io);
    try std.testing.expectEqual(@as(usize, 2), f.writes.items.len);
    try std.testing.expectEqual(@as(usize, 10), std.mem.count(u8, f.writes.items[1], "data: "));
}

test "sse: ids are <epoch>-<seq>, one sequence across topics" {
    const h = try Harness.init(.{});
    defer h.deinit();
    const f = try h.add(&.{ "a", "b" }, null);
    _ = try h.hub.publish("a", .{ .data = "1" });
    _ = try h.hub.publish("b", .{ .data = "2", .event = "named" });
    _ = try h.hub.publish("a", .{ .data = "3" });
    var buf1: [40]u8 = undefined;
    var buf2: [40]u8 = undefined;
    var buf3: [40]u8 = undefined;
    var want: [256]u8 = undefined;
    const open = try std.fmt.bufPrint(&want, "id: {x:0>8}-0\n\n", .{h.hub.epoch});
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    try w.writer.writeAll(open);
    try w.writer.print("{s}data: 1\n\n", .{h.expectId(&buf1, 1)});
    try w.writer.print("{s}event: named\ndata: 2\n\n", .{h.expectId(&buf2, 2)});
    try w.writer.print("{s}data: 3\n\n", .{h.expectId(&buf3, 3)});
    try Harness.waitBytes(f, w.written().len);
    try std.testing.expectEqualStrings(w.written(), Harness.text(f));
}

test "sse: the open line carries retry when set" {
    const h = try Harness.init(.{ .retry = .fromMilliseconds(2500) });
    defer h.deinit();
    const f = try h.add(&.{"t"}, null);
    var want: [64]u8 = undefined;
    const open = try std.fmt.bufPrint(&want, "retry: 2500\nid: {x:0>8}-0\n\n", .{h.hub.epoch});
    try Harness.waitBytes(f, open.len);
    try std.testing.expectEqualStrings(open, Harness.text(f));
}

fn idOf(h: *Harness, seq: u64, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{x:0>8}-{d}", .{ h.hub.epoch, seq }) catch unreachable;
}

test "sse: resume replays exactly the missed events of two topics, merged by seq" {
    const h = try Harness.init(.{});
    defer h.deinit();
    // A first subscriber keeps both topics alive.
    _ = try h.add(&.{ "a", "b" }, null);
    _ = try h.hub.publish("a", .{ .data = "a1" }); // 1
    _ = try h.hub.publish("b", .{ .data = "b2" }); // 2
    _ = try h.hub.publish("a", .{ .data = "a3" }); // 3
    _ = try h.hub.publish("b", .{ .data = "b4" }); // 4
    var buf: [40]u8 = undefined;
    const f = try h.add(&.{ "a", "b" }, idOf(h, 2, &buf));
    try Harness.waitBytes(f, 1);
    // Open line, then 3 and 4 in order.
    var want: std.Io.Writer.Allocating = .init(gpa);
    defer want.deinit();
    var b1: [40]u8 = undefined;
    var b2: [40]u8 = undefined;
    try want.writer.print("id: {x:0>8}-4\n\n", .{h.hub.epoch});
    try want.writer.print("{s}data: a3\n\n{s}data: b4\n\n", .{ h.expectId(&b1, 3), h.expectId(&b2, 4) });
    try Harness.waitBytes(f, want.written().len);
    try std.testing.expectEqualStrings(want.written(), Harness.text(f));
}

test "sse: a resume older than the ring is one gap event, other topics replay" {
    const h = try Harness.init(.{ .replay = .{ .events = 2 } });
    defer h.deinit();
    _ = try h.add(&.{ "a", "b" }, null);
    for (0..5) |i| {
        var d: [8]u8 = undefined;
        _ = try h.hub.publish("a", .{ .data = try std.fmt.bufPrint(&d, "a{d}", .{i}) }); // seq 1..5
    }
    _ = try h.hub.publish("b", .{ .data = "b" }); // 6
    var buf: [40]u8 = undefined;
    // Last seen: seq 1. Topic a kept only 4 and 5; b is complete.
    const f = try h.add(&.{ "a", "b" }, idOf(h, 1, &buf));
    var want: std.Io.Writer.Allocating = .init(gpa);
    defer want.deinit();
    var b1: [40]u8 = undefined;
    try want.writer.print("id: {x:0>8}-6\n\n", .{h.hub.epoch});
    try want.writer.print("{s}data: b\n\n", .{h.expectId(&b1, 6)});
    try want.writer.print("event: gap\nid: {x:0>8}-6\ndata: {{\"topics\":[\"a\"]}}\n\n", .{h.hub.epoch});
    try Harness.waitBytes(f, want.written().len);
    try std.testing.expectEqualStrings(want.written(), Harness.text(f));
}

test "sse: another epoch or a malformed id is a gap for every topic" {
    const h = try Harness.init(.{});
    defer h.deinit();
    _ = try h.add(&.{ "a", "b" }, null);
    _ = try h.hub.publish("a", .{ .data = "x" });
    const f = try h.add(&.{ "a", "b" }, "ffffffff-1");
    const g = try h.add(&.{ "a", "b" }, "garbage");
    for ([_]*Fake{ f, g }) |fk| {
        try Harness.waitBytes(fk, 1);
        try Harness.waitText(fk, "event: gap");
        try std.testing.expect(std.mem.indexOf(u8, Harness.text(fk), "{\"topics\":[\"a\",\"b\"]}") != null);
        try std.testing.expect(std.mem.indexOf(u8, Harness.text(fk), "data: x") == null);
    }
}

test "sse: a resume over max_per_resume is a gap" {
    const h = try Harness.init(.{ .replay = .{ .max_per_resume = 3 } });
    defer h.deinit();
    _ = try h.add(&.{"t"}, null);
    for (0..5) |_| _ = try h.hub.publish("t", .{ .data = "x" });
    var buf: [40]u8 = undefined;
    const f = try h.add(&.{"t"}, idOf(h, 0, &buf));
    try Harness.waitText(f, "event: gap");
    try std.testing.expect(std.mem.indexOf(u8, Harness.text(f), "data: x") == null);
}

test "sse: last=N over a replay cap keeps the newest events that fit" {
    // Each event's cost against the byte cap is well over 10 and under 100.
    const data = [_][]const u8{ "data: e0", "data: e1", "data: e2", "data: e3", "data: e4" };
    for ([_]Topics.Options{ .{ .replay = .{ .max_per_resume = 2 } }, .{ .max_queued_bytes = 100 } }) |options| {
        const h = try Harness.init(options);
        defer h.deinit();
        _ = try h.add(&.{"t"}, null);
        for (data) |line| _ = try h.hub.publish("t", .{ .data = line[6..] });
        const f = try h.add2(&.{"t"}, 5);
        try Harness.waitText(f, data[4]);
        try std.testing.expect(std.mem.indexOf(u8, Harness.text(f), data[0]) == null);
    }
}

test "sse: a topic outlives its last member by max_age; after the sweep a resume is a gap" {
    const h = try Harness.init(.{ .replay = .{ .max_age = .fromSeconds(60) } });
    defer h.deinit();
    const f = try h.add(&.{"t"}, null);
    _ = f;
    _ = try h.hub.publish("t", .{ .data = "one" });
    Topics._gone(h.subAt(0));
    try h.waitClosed(1);
    // Within max_age: the topic still records, and a resume is exact.
    try std.testing.expectEqual(@as(usize, 0), try h.hub.publish("t", .{ .data = "two" }));
    var buf: [40]u8 = undefined;
    const g = try h.add(&.{"t"}, idOf(h, 1, &buf));
    var want: std.Io.Writer.Allocating = .init(gpa);
    defer want.deinit();
    var b1: [40]u8 = undefined;
    try want.writer.print("id: {x:0>8}-2\n\n{s}data: two\n\n", .{ h.hub.epoch, h.expectId(&b1, 2) });
    try Harness.waitBytes(g, want.written().len);
    try std.testing.expectEqualStrings(want.written(), Harness.text(g));
    // The last member goes again; past max_age the sweep removes the topic.
    Topics._gone(h.subAt(1));
    try h.waitClosed(2);
    _ = h.hub._tick(0, 1000 + 61_000);
    try std.testing.expectEqual(@as(usize, 0), h.hub.stats().topics);
    // A client that last saw seq 1 missed seq 2, which the swept topic forgot.
    const k = try h.add(&.{"t"}, idOf(h, 1, &buf));
    try Harness.waitText(k, "event: gap");
}

test "sse: events with replay=false are delivered, never replayed; replay=null sends no ids" {
    {
        const h = try Harness.init(.{});
        defer h.deinit();
        const live = try h.add(&.{"t"}, null);
        _ = try h.hub.publish("t", .{ .data = "typing", .replay = false });
        try Harness.waitBytes(live, 40);
        try std.testing.expect(std.mem.indexOf(u8, Harness.text(live), "data: typing") != null);
        var buf: [40]u8 = undefined;
        const late = try h.add(&.{"t"}, idOf(h, 0, &buf));
        // seq 1 is not in the ring, and the ring cannot say it is complete.
        try Harness.waitText(late, "event: gap");
    }
    {
        const h = try Harness.init(.{ .replay = null });
        defer h.deinit();
        const f = try h.add(&.{"t"}, null);
        _ = try h.hub.publish("t", .{ .data = "x" });
        try Harness.waitBytes(f, "data: x\n\n".len);
        try std.testing.expectEqualStrings("data: x\n\n", Harness.text(f));
    }
}

test "sse: last=N gives the newest N per topic, merged by seq" {
    const h = try Harness.init(.{});
    defer h.deinit();
    _ = try h.add(&.{ "a", "b" }, null);
    _ = try h.hub.publish("a", .{ .data = "a1" });
    _ = try h.hub.publish("b", .{ .data = "b2" });
    _ = try h.hub.publish("a", .{ .data = "a3" });
    const f = try h.add2(&.{ "a", "b" }, 1);
    var want: std.Io.Writer.Allocating = .init(gpa);
    defer want.deinit();
    var b1: [40]u8 = undefined;
    var b2: [40]u8 = undefined;
    // Newest one of each: b2 (seq 2) and a3 (seq 3).
    try want.writer.print("id: {x:0>8}-3\n\n{s}data: b2\n\n{s}data: a3\n\n", .{ h.hub.epoch, h.expectId(&b1, 2), h.expectId(&b2, 3) });
    try Harness.waitBytes(f, want.written().len);
    try std.testing.expectEqualStrings(want.written(), Harness.text(f));
}

test "sse: a heartbeat tick writes a comment only to subscribers idle for the interval" {
    const h = try Harness.init(.{ .heartbeat = .fromSeconds(10) });
    defer h.deinit();
    const idle = try h.add(&.{"t"}, null);
    // The open line's write is over and stamped at 1000 before a tick
    // moves the made-up clock (a sender still running would stamp it with
    // the tick's time).
    try h.waitSettled(0);
    // Not yet: 5 s after the last write. A wrongly queued heartbeat is
    // written later by a sender task, so the count must stay at one.
    _ = h.hub._tick(0, 1000 + 5_000);
    try wait.expectStays(io, "no heartbeat before the interval", idle, struct {
        fn writesStillOne(f: *Fake) bool {
            return f.writes_done.load(.acquire) == 1;
        }
    }.writesStillOne, wait.short_window);
    _ = h.hub._tick(0, 1000 + 10_000);
    try Harness.waitText(idle, ":\n\n");
}

test "sse: on_full=close: what is queued goes out, then the stream ends (slow)" {
    const h = try Harness.init(.{ .max_queued_bytes = 400, .replay = null });
    defer h.deinit();
    // Without replay and retry there is no open line: the first event's
    // write is the one held.
    const f = try h.addHeld(&.{"t"});
    _ = try h.hub.publish("t", .{ .data = "first" });
    f.held.wait(io) catch unreachable;
    // Queue until the cap: 64 bytes of cost each.
    var took: usize = 0;
    for (0..20) |_| took += try h.hub.publish("t", .{ .data = "more" });
    try std.testing.expect(took >= 1 and took < 20);
    f.open();
    try h.waitClosed(1);
    try std.testing.expectEqual(@as(u32, @backingInt(root.CloseReason.slow)), h.last_reason.load(.acquire));
    try std.testing.expect(f.ended);
    try std.testing.expectEqual(@as(u64, 1), h.hub.stats().closed_slow);
    // What was queued went out before the end.
    try std.testing.expect(std.mem.count(u8, Harness.text(f), "data: more") == took);
}

test "sse: on_full=drop: the full subscriber misses the event, the others get it" {
    const h = try Harness.init(.{ .max_queued_bytes = 400, .on_full = .drop, .replay = null });
    defer h.deinit();
    const slow = try h.addHeld(&.{"t"});
    const fast = try h.add(&.{"t"}, null);
    _ = try h.hub.publish("t", .{ .data = "first" });
    try wait.waitEvent(io, "the held subscriber's first write", &slow.held);
    // One at a time, each waited for on the fast one, so only the held one
    // fills up (the fast one has the same cap).
    try Harness.waitBytes(fast, "data: first\n\n".len);
    for (1..21) |i| {
        _ = try h.hub.publish("t", .{ .data = "more" });
        try Harness.waitBytes(fast, "data: first\n\n".len + i * "data: more\n\n".len);
    }
    try std.testing.expect(h.hub.stats().dropped > 0);
    try std.testing.expectEqual(@as(usize, 20), std.mem.count(u8, Harness.text(fast), "data: more"));
}

test "sse: an event queued while the sender ends its burst still goes out" {
    const h = try Harness.init(.{});
    defer h.deinit();
    const f = try h.add(&.{"t"}, null);
    // The open line's burst: while it ends, another task sends. The
    // sender is still marked running then, so the send starts no sender;
    // the running one must take it before it stops.
    const Late = struct {
        fn send(ctx: *anyopaque) void {
            const sub: *Subscriber = @ptrCast(@alignCast(ctx));
            sub.send(.{ .data = "late" }) catch unreachable;
        }
    };
    f.mutex.lockUncancelable(io);
    f.on_end_burst = .{ .f = Late.send, .ctx = h.subAt(0) };
    const already = f.open_bursts == 0 and f.bursts > 0;
    f.mutex.unlock(io);
    // The open line was written before the hook was set: one more event
    // makes a burst whose end runs the hook.
    if (already) try h.subAt(0).send(.{ .data = "first" });
    try Harness.waitText(f, "data: late\n\n");
}

test "sse: Subscriber.send reaches one subscriber, with no id; Full past the cap" {
    const h = try Harness.init(.{ .max_queued_bytes = 300 });
    defer h.deinit();
    const a = try h.add(&.{"t"}, null);
    const b = try h.add(&.{"t"}, null);
    try Harness.waitWrites(a, 1);
    try Harness.waitWrites(b, 1);
    try h.subAt(0).send(.{ .data = "private", .event = "dm" });
    try Harness.waitText(a, "event: dm\ndata: private\n\n");
    try std.testing.expect(std.mem.indexOf(u8, Harness.text(b), "private") == null);
    // Full: a held writer so the queue fills.
    const f = try h.addHeld(&.{"t"});
    f.held.wait(io) catch unreachable;
    const sub = h.subAt(2);
    var full = false;
    for (0..20) |_| sub.send(.{ .data = "xxxxxxxxxx" }) catch |err| {
        try std.testing.expect(err == error.Full);
        full = true;
        break;
    };
    try std.testing.expect(full);
}

test "sse: an event the caller already admitted is queued past the cap, where a capped one is refused" {
    const h = try Harness.init(.{ .max_queued_bytes = 300 });
    defer h.deinit();
    const f = try h.addHeld(&.{"t"});
    f.held.wait(io) catch unreachable;
    const sub = h.subAt(0);
    const data: [200]u8 = @splat('x');
    const p = try sub.hub._encode(.{ .data = &data });
    defer p.release(sub.hub.gpa);
    try sub._sendPayload(p, .capped);
    try std.testing.expectError(error.Full, sub._sendPayload(p, .capped));
    try sub._sendPayload(p, .admitted);
}

test "sse: the peer gone with events queued: leaves every topic, on_close(client_gone)" {
    const h = try Harness.init(.{});
    defer h.deinit();
    const f = try h.addHeld(&.{ "a", "b" });
    f.held.wait(io) catch unreachable;
    _ = try h.hub.publish("a", .{ .data = "x" });
    _ = try h.hub.publish("b", .{ .data = "y" });
    Topics._gone(h.subAt(0));
    f.open();
    try h.waitClosed(1);
    try std.testing.expectEqual(@as(u32, @backingInt(root.CloseReason.client_gone)), h.last_reason.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), h.hub.count("a"));
    try std.testing.expectEqual(@as(usize, 0), h.hub.stats().subscribers);
    try std.testing.expect(f.released);
}

test "sse: the drain gives each subscriber a retry from the spread, then ends the stream" {
    const h = try Harness.init(.{ .drain_retry = .{ .min = .fromMilliseconds(500), .max = .fromSeconds(5) } });
    defer h.deinit();
    const a = try h.add(&.{"t"}, null);
    const b = try h.add(&.{"t"}, null);
    h.hub._drainNow();
    try h.waitClosed(2);
    for ([_]*Fake{ a, b }) |f| {
        try std.testing.expect(f.ended);
        try std.testing.expect(std.mem.indexOf(u8, Harness.text(f), "retry: ") != null);
    }
    try std.testing.expectEqual(@as(u32, @backingInt(root.CloseReason.drain)), h.last_reason.load(.acquire));
    // The spread differs between the two (indexes 0 and 1).
    const ta = Harness.text(a);
    const tb = Harness.text(b);
    try std.testing.expect(!std.mem.eql(u8, ta[std.mem.indexOf(u8, ta, "retry: ").?..], tb[std.mem.indexOf(u8, tb, "retry: ").?..]));
    // A subscribe during the drain: open line, retry, end.
    const late = try h.add(&.{"t"}, null);
    try h.waitClosed(3);
    try std.testing.expect(late.ended);
}

test "sse: publish to an unknown topic is 0 and allocates nothing; bad input is an error" {
    const h = try Harness.init(.{});
    defer h.deinit();
    // Set up at init: one exec list on a Threaded io, nothing counted yet.
    try std.testing.expectEqual(@as(usize, 1), h.hub.execs.len);
    try std.testing.expectEqual(@as(usize, 0), h.hub.count("t"));
    try std.testing.expectEqual(@as(usize, 0), h.hub.stats().topics);
    _ = try h.add(&.{"t"}, null);
    try std.testing.expectEqual(@as(usize, 0), try h.hub.publish("nobody", .{ .data = "x" }));
    try std.testing.expectError(error.InvalidTopic, h.hub.publish("", .{ .data = "x" }));
    const long: [256]u8 = @splat('x');
    try std.testing.expectError(error.InvalidTopic, h.hub.publish(&long, .{ .data = "x" }));
    try std.testing.expectError(error.InvalidEventField, h.hub.publish("t", .{ .data = "x", .event = "a\nb" }));
    try std.testing.expectError(error.InvalidEventField, Topics.init(gpa, io, .{ .gap_event = "g\n" }));
}

test "sse: Topics sizes one exec list per executor of the runtime at init" {
    const rt = try @import("zio").Runtime.init(gpa, .{ .executors = .exact(3) });
    defer rt.deinit();
    var hub = try Topics.init(gpa, rt.io(), .{});
    defer hub.deinit();
    try std.testing.expectEqual(@as(usize, 3), hub.execs.len);
}

test "sse: Subscriber.join and leave: events after the call" {
    const h = try Harness.init(.{});
    defer h.deinit();
    const f = try h.add(&.{"a"}, null);
    try Harness.waitWrites(f, 1);
    try std.testing.expectEqual(@as(usize, 0), try h.hub.publish("b", .{ .data = "before" }));
    try h.subAt(0).join("b", .{});
    try std.testing.expectEqual(@as(usize, 1), try h.hub.publish("b", .{ .data = "after-join" }));
    h.subAt(0).leave("b");
    try std.testing.expectEqual(@as(usize, 0), try h.hub.publish("b", .{ .data = "after-leave" }));
    try Harness.waitText(f, "after-join");
    try std.testing.expect(std.mem.indexOf(u8, Harness.text(f), "after-leave") == null);
}

test "sse: a write error ends the subscriber (client_gone)" {
    const h = try Harness.init(.{});
    defer h.deinit();
    const f = try h.add(&.{"t"}, null);
    _ = f;
    try h.waitClosed(0);
    // The first write (the open line) may already be done: fail the next.
    try Harness.waitWrites(h.fakes.items[0], 1);
    h.fakes.items[0].fail_with = error.Gone;
    _ = try h.hub.publish("t", .{ .data = "x" });
    try h.waitClosed(1);
    try std.testing.expectEqual(@as(u32, @backingInt(root.CloseReason.client_gone)), h.last_reason.load(.acquire));
}

test "sse: close after a failed write does nothing: no sender claimed, the reason stays client_gone" {
    const h = try Harness.init(.{});
    defer h.deinit();
    const f = try h.add(&.{"t"}, null);
    try h.waitSettled(0);
    const sub = h.subAt(0);
    // Its sender runs here, by hand, as the fallback's own task runs it
    // (S3): between the failed write and the end there is a window.
    h.hub.mutex.lockUncancelable(io);
    const out = sub.mode.hub_sender;
    sub.mode = .{ .fallback = out };
    h.hub.mutex.unlock(io);
    f.fail_with = error.Gone;
    _ = try h.hub.publish("t", .{ .data = "x" });
    try std.testing.expectEqual(Topics.SendOutcome.broken, try h.hub.sendQueued(sub));

    sub.close();
    h.hub.mutex.lockUncancelable(io);
    // Before #211 this claimed a sender nothing would run (the fallback
    // had stopped), so the end waited for it forever, and the reason
    // became `closed`.
    const running = sub.life.sender() == .running;
    const queued = sub.queue.len();
    const reason = sub.close_reason;
    h.hub.mutex.unlock(io);
    try std.testing.expect(!running);
    try std.testing.expectEqual(@as(usize, 0), queued);
    try std.testing.expectEqual(root.CloseReason.client_gone, reason);

    Topics._gone(sub);
    try h.waitClosed(1);
    try std.testing.expectEqual(@as(u32, @backingInt(root.CloseReason.client_gone)), h.last_reason.load(.acquire));
}

test "sse: a publish after the fallback's loop ended claims no sender its end waits for (#266)" {
    const h = try Harness.init(.{});
    defer h.deinit();
    _ = try h.add(&.{"t"}, null);
    try h.waitSettled(0);
    const sub = h.subAt(0);
    h.hub.mutex.lockUncancelable(io);
    const out = sub.mode.hub_sender;
    sub.mode = .{ .fallback = out };
    h.hub.mutex.unlock(io);
    // The fallback's loop is over (canceled); this publish claims a sender
    // and only sets `wake`, which nothing waits on any more.
    _ = try h.hub.publish("t", .{ .data = "late" });
    h.hub.mutex.lockUncancelable(io);
    const running = sub.life.sender() == .running;
    h.hub.mutex.unlock(io);
    try std.testing.expect(running);

    // Before #266 this waited for that sender forever.
    h.hub._finish(sub, .client_gone);
    try std.testing.expectEqual(@as(u32, 1), h.closed.load(.acquire));
    try std.testing.expectEqual(@as(u32, @backingInt(root.CloseReason.client_gone)), h.last_reason.load(.acquire));
}

test "sse: a park that fails after a publish past the cap still ends the fallback's stream (#263)" {
    const Row = struct { draining: bool, reason: root.CloseReason, slow: u64 };
    for ([_]Row{
        .{ .draining = false, .reason = .slow, .slow = 1 },
        // queueDrainEnd queues the end again itself: one end, not two.
        .{ .draining = true, .reason = .drain, .slow = 0 },
    }) |row| {
        errdefer std.debug.print("draining: {}\n", .{row.draining});
        const h = try Harness.init(.{ .max_queued_bytes = 64, .replay = null, .retry = .fromSeconds(1), .drain_retry = null });
        defer h.deinit();
        if (row.draining) h.hub._drainNow();
        const f = try gpa.create(Fake);
        f.* = .init(gpa, io);
        try h.fakes.append(gpa, f);
        const rec = try gpa.create(Rec);
        rec.* = .{ .h = h };
        try h.recs.append(gpa, rec);
        const opts: root.ServeOptions = .{ .topics = &.{"t"}, .context = rec, .on_close = Harness.onClose };
        const sub = try h.hub._register(io, opts, null);
        rec.sub = sub;
        // Between the register and the failed park: past the cap, so the
        // stream is to end after what it queued.
        const big: [100]u8 = @splat('x');
        _ = try h.hub.publish("t", .{ .data = &big });
        try h.hub._fallBack(io, sub, f.out(), opts, null);
        h.hub.mutex.lockUncancelable(io);
        const queued = sub.queue.len();
        h.hub.mutex.unlock(io);
        // The open line and the end.
        try std.testing.expectEqual(@as(usize, 2), queued);
        try std.testing.expectEqual(Topics.SendOutcome.over, try h.hub.sendQueued(sub));
        try std.testing.expect(f.ended);
        try std.testing.expect(sub.life == .over);
        h.hub._finish(sub, sub.close_reason);
        try std.testing.expectEqual(@as(u32, @backingInt(row.reason)), h.last_reason.load(.acquire));
        try std.testing.expectEqual(row.slow, h.hub.stats().closed_slow);
    }
}

test "sse: routes: templates are checked against the path" {
    try std.testing.expect(root.templatesMatch("/rooms/:room/events", .{ .topics = &.{ "news", "room:{room}" } }));
    try std.testing.expect(!root.templatesMatch("/rooms/:id/events", .{ .topics = &.{"room:{room}"} }));
    try std.testing.expect(root.templatesMatch("/a/*rest", .{ .topics = &.{"{rest}"} }));
}

/// A hub and one held subscriber on a zio runtime, whose tasks can be
/// canceled one by one (the stuck-sender and leave paths cancel the
/// sender's task).
const ZioCase = struct {
    rt: *@import("zio").Runtime,
    hub: Topics,
    f: Fake,
    closed: std.atomic.Value(u32) = .init(0),
    reason: std.atomic.Value(u32) = .init(99),

    fn onClose(sub: *Subscriber, reason: root.CloseReason) void {
        const c: *ZioCase = @ptrCast(@alignCast(sub.context.?));
        c.reason.store(@backingInt(reason), .release);
        _ = c.closed.fetchAdd(1, .release);
    }

    fn init(c: *ZioCase, options: Topics.Options) !*Subscriber {
        c.rt = try @import("zio").Runtime.init(gpa, .{});
        const rio = c.rt.io();
        var o = options;
        o._manual_ticks = true;
        c.hub = try Topics.init(gpa, rio, o);
        c.hub.fake_now_ms.store(1000, .monotonic);
        c.f = .init(gpa, rio);
        c.f.hold = true;
        c.closed = .init(0);
        c.reason = .init(99);
        return c.hub._attach(rio, c.f.out(), .{ .topics = &.{"t"}, .context = c, .on_close = onClose }, null);
    }

    fn waitClosed(c: *ZioCase) !void {
        try wait.waitAtLeast(c.rt.io(), "the subscriber closed", &c.closed, 1);
    }

    fn deinit(c: *ZioCase) void {
        c.f.open();
        c.hub.deinit();
        c.f.deinit();
        c.rt.deinit();
    }
};

test "sse: on_full=close with a stuck sender: the tick past close_after aborts the stream" {
    var c: ZioCase = undefined;
    _ = try c.init(.{ .max_queued_bytes = 400, .replay = null, .close_after = .fromSeconds(1) });
    defer c.deinit();
    const rio = c.rt.io();
    _ = try c.hub.publish("t", .{ .data = "first" });
    try wait.waitEvent(rio, "the stuck sender's first write", &c.f.held);
    // Fill the queue: the subscriber is ending (slow) with its sender stuck.
    for (0..20) |_| _ = try c.hub.publish("t", .{ .data = "more" });
    try std.testing.expectEqual(@as(u64, 1), c.hub.stats().closed_slow);
    // Before close_after: nothing happens. An abort would cancel the
    // sender and report on_close later, so the count must stay at zero.
    _ = c.hub._tick(0, 1000 + 500);
    try wait.expectStays(rio, "no abort before close_after", &c.closed, struct {
        fn isZero(v: *std.atomic.Value(u32)) bool {
            return v.load(.acquire) == 0;
        }
    }.isZero, wait.short_window);
    // Past it: the sender is canceled and the stream aborted.
    _ = c.hub._tick(0, 1000 + 1_500);
    try c.waitClosed();
    try std.testing.expectEqual(@as(u32, @backingInt(root.CloseReason.slow)), c.reason.load(.acquire));
    try std.testing.expect(c.f.aborted);
    try std.testing.expect(!c.f.ended);
    try std.testing.expectEqual(@as(u32, 0), c.f.writes_done.load(.acquire));
}

test "sse: leave while a write is under way: nothing is written after the end returns" {
    var c: ZioCase = undefined;
    const sub = try c.init(.{ .replay = null, .leave_grace = .fromMilliseconds(20) });
    defer c.deinit();
    const rio = c.rt.io();
    _ = try c.hub.publish("t", .{ .data = "x" });
    c.f.held.wait(rio) catch unreachable;
    Topics._gone(sub);
    try c.waitClosed();
    try std.testing.expectEqual(@as(u32, @backingInt(root.CloseReason.client_gone)), c.reason.load(.acquire));
    try std.testing.expect(c.f.released);
    // The held write was canceled: letting it go writes nothing.
    c.f.open();
    try std.testing.expectEqual(@as(u32, 0), c.f.writes_done.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), c.f.bytes.items.len);
    try std.testing.expectEqual(@as(usize, 0), c.hub.count("t"));
}

/// Every member of every topic stores its own position in the topic's
/// list, and every membership points back at its subscriber.
fn expectIndexed(h: *Harness) !void {
    h.hub.mutex.lockUncancelable(io);
    defer h.hub.mutex.unlock(io);
    var it = h.hub.topics.valueIterator();
    while (it.next()) |tp| {
        const t = tp.*;
        for (t.members.items, 0..) |sub, i| {
            const m = for (sub.memberships.items) |m| {
                if (m.topic == t) break m;
            } else return error.TestUnexpectedResult;
            try std.testing.expectEqual(@as(u32, @intCast(i)), m.index);
        }
    }
    for (h.recs.items) |rec| {
        if (rec.done.load(.acquire)) continue;
        for (rec.sub.memberships.items) |m| try std.testing.expectEqual(rec.sub, m.topic.members.items[m.index]);
    }
}

/// The subscriber at `pos` of topic `name` (`null`: the last one).
fn memberAt(h: *Harness, name: []const u8, pos: ?usize) *Subscriber {
    h.hub.mutex.lockUncancelable(io);
    defer h.hub.mutex.unlock(io);
    const members = h.hub.topics.get(name).?.members.items;
    return members[pos orelse members.len - 1];
}

test "sse: leaving from the front, middle and end keeps every member's index" {
    const h = try Harness.init(.{});
    defer h.deinit();
    // The first three are in "u" too.
    for (0..3) |_| _ = try h.add(&.{ "t", "u" }, null);
    for (0..3) |_| _ = try h.add(&.{"t"}, null);
    try expectIndexed(h);

    // Leave (one topic) and an end (every topic), from the front, the
    // middle and the end, down to the last member.
    var closed: u32 = 0;
    const Op = struct { pos: ?usize, end: bool };
    for ([_]Op{
        .{ .pos = 0, .end = false },
        .{ .pos = 2, .end = true },
        .{ .pos = null, .end = false },
        .{ .pos = null, .end = true },
        .{ .pos = 0, .end = true },
        .{ .pos = 0, .end = false },
    }, 0..) |op, done| {
        const sub = memberAt(h, "t", op.pos);
        if (op.end) {
            Topics._gone(sub);
            closed += 1;
            try h.waitClosed(closed);
        } else sub.leave("t");
        try std.testing.expectEqual(@as(usize, 5 - done), h.hub.count("t"));
        try expectIndexed(h);
    }
    try std.testing.expectEqual(@as(usize, 0), h.hub.count("t"));
    // "u" kept its members that did not end, and they still leave it.
    while (h.hub.count("u") > 0) {
        memberAt(h, "u", 0).leave("u");
        try expectIndexed(h);
    }
}

test "sse: the peer leaving while on_open runs: the end waits for the open, then frees the subscriber" {
    const h = try Harness.init(.{});
    defer h.deinit();
    const f = try gpa.create(Fake);
    f.* = .init(gpa, io);
    try h.fakes.append(gpa, f);
    const rec = try gpa.create(Rec);
    rec.* = .{ .h = h };
    try h.recs.append(gpa, rec);
    const Open = struct {
        // The engine's `gone` while the subscriber is being opened (the
        // owner is reachable from `Response._park` on), then every end
        // task that started has run: before the fix that freed the
        // subscriber, and the rest of the open wrote to freed memory.
        fn onOpen(sub: *Subscriber) void {
            Topics._gone(sub);
            sub.hub.ends.await(io) catch unreachable;
        }
    };
    rec.sub = try h.hub._attach(io, f.out(), .{ .topics = &.{"t"}, .context = rec, .on_open = Open.onOpen, .on_close = Harness.onClose }, null);
    try h.waitClosed(1);
    try std.testing.expectEqual(@as(u32, @backingInt(root.CloseReason.client_gone)), h.last_reason.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), h.hub.count("t"));
    try std.testing.expectEqual(@as(usize, 0), h.hub.stats().subscribers);
    try std.testing.expect(f.released);
}

test "sse: the subscriber's state tables: every decided cell" {
    const Life = Subscriber.Life;
    const op = struct {
        fn ending(e: Life.End, s: Subscriber.Sender) Life {
            return .{ .ending = .{ .end = e, .sender = s } };
        }
        fn left(e: ?Life.End, s: Subscriber.Sender) Life {
            return .{ .left = .{ .end = e, .sender = s } };
        }
    };
    const life_rows = [_]struct { from: Life, ev: Subscriber.LifeEvent, to: ?Life }{
        .{ .from = .{ .opening = null }, .ev = .armed, .to = .{ .open = .idle } },
        .{ .from = .{ .opening = .graceful }, .ev = .armed, .to = op.ending(.graceful, .idle) },
        .{ .from = .{ .opening = .abort }, .ev = .armed, .to = op.ending(.abort, .idle) },
        .{ .from = .{ .opening = null }, .ev = .end_queued, .to = .{ .opening = .graceful } },
        .{ .from = .{ .opening = .graceful }, .ev = .end_queued, .to = null },
        .{ .from = .{ .opening = .graceful }, .ev = .abort_end, .to = .{ .opening = .abort } },
        .{ .from = .{ .opening = null }, .ev = .abort_end, .to = null },
        .{ .from = .{ .opening = null }, .ev = .claim, .to = null },
        .{ .from = .{ .open = .idle }, .ev = .end_queued, .to = op.ending(.graceful, .idle) },
        .{ .from = .{ .open = .running }, .ev = .end_queued, .to = op.ending(.graceful, .running) },
        .{ .from = .{ .open = .idle }, .ev = .abort_end, .to = null },
        .{ .from = .{ .open = .idle }, .ev = .claim, .to = .{ .open = .running } },
        .{ .from = .{ .open = .running }, .ev = .claim, .to = null },
        .{ .from = .{ .open = .running }, .ev = .write_failed, .to = .{ .broken = .running } },
        .{ .from = .{ .open = .running }, .ev = .sender_idle, .to = .{ .open = .idle } },
        .{ .from = .{ .open = .idle }, .ev = .finish, .to = op.left(null, .idle) },
        .{ .from = .{ .open = .running }, .ev = .finish, .to = op.left(null, .running) },
        .{ .from = op.ending(.graceful, .idle), .ev = .abort_end, .to = op.ending(.abort, .idle) },
        .{ .from = op.ending(.graceful, .running), .ev = .abort_end, .to = op.ending(.abort, .running) },
        .{ .from = op.ending(.graceful, .idle), .ev = .end_queued, .to = null },
        .{ .from = op.ending(.graceful, .idle), .ev = .claim, .to = op.ending(.graceful, .running) },
        .{ .from = op.ending(.graceful, .running), .ev = .claim, .to = null },
        .{ .from = op.ending(.abort, .running), .ev = .write_failed, .to = .{ .broken = .running } },
        .{ .from = op.ending(.abort, .running), .ev = .sender_idle, .to = op.ending(.abort, .idle) },
        .{ .from = op.ending(.graceful, .running), .ev = .sender_over, .to = .over },
        .{ .from = op.ending(.abort, .running), .ev = .finish, .to = op.left(.abort, .running) },
        .{ .from = .over, .ev = .end_queued, .to = null },
        .{ .from = .over, .ev = .abort_end, .to = null },
        .{ .from = .over, .ev = .claim, .to = null },
        .{ .from = .over, .ev = .finish, .to = op.left(null, .idle) },
        .{ .from = .{ .broken = .running }, .ev = .end_queued, .to = null },
        .{ .from = .{ .broken = .idle }, .ev = .claim, .to = null },
        .{ .from = .{ .broken = .running }, .ev = .sender_idle, .to = .{ .broken = .idle } },
        .{ .from = .{ .broken = .running }, .ev = .sender_over, .to = .over },
        .{ .from = .{ .broken = .running }, .ev = .finish, .to = op.left(null, .running) },
        .{ .from = op.left(null, .idle), .ev = .claim, .to = null },
        .{ .from = op.left(.abort, .running), .ev = .write_failed, .to = op.left(.abort, .running) },
        .{ .from = op.left(.abort, .running), .ev = .sender_idle, .to = op.left(.abort, .idle) },
        .{ .from = op.left(.graceful, .running), .ev = .sender_over, .to = op.left(.graceful, .idle) },
        .{ .from = op.left(null, .running), .ev = .end_queued, .to = null },
        .{ .from = op.left(null, .running), .ev = .abort_end, .to = null },
    };
    for (life_rows, 0..) |row, i| {
        errdefer std.debug.print("life row {d}\n", .{i});
        try std.testing.expectEqual(row.to, Life.step(row.from, row.ev));
    }
    const EndTask = Subscriber.EndTask;
    const end_rows = [_]struct { from: EndTask, ev: Subscriber.EndEvent, to: ?EndTask }{
        .{ .from = .opening, .ev = .ask, .to = .asked },
        .{ .from = .opening, .ev = .opened, .to = .none },
        .{ .from = .opening, .ev = .tick, .to = null },
        .{ .from = .asked, .ev = .ask, .to = null },
        .{ .from = .asked, .ev = .opened, .to = .started },
        .{ .from = .asked, .ev = .tick, .to = null },
        .{ .from = .none, .ev = .ask, .to = .started },
        .{ .from = .none, .ev = .tick, .to = .started },
        .{ .from = .started, .ev = .ask, .to = null },
        .{ .from = .started, .ev = .tick, .to = null },
        .{ .from = .started, .ev = .start_failed, .to = .none },
    };
    for (end_rows) |row| try std.testing.expectEqual(row.to, EndTask.table.get(row.from).get(row.ev));
}

test "sse: on_open closing, or publishing past the cap, ends the stream after what it queued" {
    const Open = struct {
        var taken: usize = 0;
        fn close(sub: *Subscriber) void {
            sub.close();
        }
        fn flood(sub: *Subscriber) void {
            for (0..8) |_| taken += sub.hub.publish("t", .{ .data = "0123456789" }) catch unreachable;
        }
    };
    const Row = struct { on_open: *const fn (*Subscriber) void, reason: root.CloseReason, slow: u64 };
    for ([_]Row{
        .{ .on_open = Open.close, .reason = .closed, .slow = 0 },
        .{ .on_open = Open.flood, .reason = .slow, .slow = 1 },
    }) |row| {
        Open.taken = 0;
        const h = try Harness.init(.{ .max_queued_bytes = 400, .replay = null });
        defer h.deinit();
        const f = try gpa.create(Fake);
        f.* = .init(gpa, io);
        try h.fakes.append(gpa, f);
        const rec = try gpa.create(Rec);
        rec.* = .{ .h = h };
        try h.recs.append(gpa, rec);
        rec.sub = try h.hub._attach(io, f.out(), .{ .topics = &.{"t"}, .context = rec, .on_open = row.on_open, .on_close = Harness.onClose }, null);
        try h.waitClosed(1);
        try std.testing.expectEqual(@as(u32, @backingInt(row.reason)), h.last_reason.load(.acquire));
        try std.testing.expectEqual(row.slow, h.hub.stats().closed_slow);
        try std.testing.expect(f.ended and f.released);
        try std.testing.expectEqual(Open.taken, std.mem.count(u8, Harness.text(f), "data: "));
        if (row.slow > 0) try std.testing.expect(Open.taken > 0 and Open.taken < 8);
    }
}
