//! Server-sent events with topics: publish once, every subscriber gets it,
//! with heartbeats and `Last-Event-ID` replay (design-
//! realtime.md).
//!
//!     const live = try app.sseTopics(.{});
//!     app.sse("/orders/live", live, .{ .topics = &.{"orders"} });
//!     _ = try live.publish("orders", .{ .data = "{\"id\":7}" });
//!
//! A subscriber is a response nothing waits for: over HTTP/1.1, HTTP/2
//! and HTTP/3 its stream is parked (`dusty.Parked`), so an idle subscriber holds
//! no task, only a heap object, and a task exists only while it has events
//! to write. A publish queues the event for every subscriber of the topic
//! and returns; a sender task per subscriber with something queued then
//! writes up to 64 events in one write and one flush.
//!
//! Every event of a `Topics` has a number in one sequence, and its ID is
//! `<epoch>-<seq>` (the epoch is chosen at random for each `Topics`). A
//! browser that reconnects sends the last ID it saw as `Last-Event-ID`, and
//! gets what it missed from the topics' replay rings, or one `gap` event
//! when the rings no longer cover it.

const std = @import("std");
const dusty = @import("dusty");
const placement = dusty.placement;
const observe_metrics = @import("../observe/metrics.zig");
const fanout = @import("../fanout.zig");
pub const replay = @import("replay.zig");
pub const out_mod = @import("out.zig");

pub const Out = out_mod.Out;
/// Reads an event stream from another server (the client side).
pub const Parser = @import("parser.zig").Parser;
pub const Payload = replay.Payload;

pub const Duration = std.Io.Duration;

/// One event as a publisher gives it.
pub const Event = struct {
    /// UTF-8; CR, LF and CRLF split it into `data:` lines (as `EventStream`).
    data: []const u8,
    /// `event:`; null sends none (the browser's `onmessage`). No CR or LF.
    event: ?[]const u8 = null,
    /// Kept for `Last-Event-ID` resume (topic publishes only).
    replay: bool = true,
};

pub const PublishError = error{ OutOfMemory, InvalidEventField, InvalidTopic };
pub const ServeError = anyerror;
pub const JoinError = error{ OutOfMemory, InvalidTopic, TooManyTopics, Closed };
pub const SendError = error{ OutOfMemory, InvalidEventField, Full, Closed };

/// Why a subscriber ended (`ServeOptions.on_close`, ABI `ANOLE_SSE_CLOSED_*`).
pub const CloseReason = enum { client_gone, slow, drain, closed, server };

pub const HttpVersion = fanout.HttpVersion;

/// The longest topic name.
pub const max_topic_len = 255;

fn validTopic(topic: []const u8) bool {
    return topic.len >= 1 and topic.len <= max_topic_len;
}

fn validField(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "\r\n") == null;
}

const send_round = fanout.send_round;
const stack_snapshot = fanout.stack_snapshot;
/// Precomputed retry values for the drain (S12).
const drain_spread = 16;

pub const Topics = struct {
    gpa: std.mem.Allocator,
    options: Options,
    epoch: u32,
    /// The last sequence number handed out.
    seq: u64 = 0,
    /// Over every field below and every subscriber's queue and flags;
    /// never held across I/O.
    mutex: std.Io.Mutex = .init,
    /// Signalled when a subscriber that left has no sender running.
    idle: std.Io.Condition = .init,
    topics: std.StringHashMapUnmanaged(*Topic) = .empty,
    store: replay.Store = .{},
    execs: []ExecList,
    /// The runtime's `std.Io` (`app.io()`); set at `init`.
    io: std.Io,
    ends: std.Io.Group = .init,
    tickers: std.Io.Group = .init,
    draining: std.atomic.Value(bool) = .init(false),
    drain_hook: dusty.DrainHooks.Hook = .{ .callback = onDrain },
    drain_hooks: ?*dusty.DrainHooks = null,
    next_index: std.atomic.Value(u32) = .init(0),
    heartbeat_payload: *Payload,
    end_payload: *Payload,
    last_sweep_ms: i64 = 0,
    /// Tests: a made-up clock (milliseconds); `minInt` for the real one.
    fake_now_ms: std.atomic.Value(i64) = .init(std.math.minInt(i64)),
    subscribers: std.atomic.Value(usize) = .init(0),
    n_published: std.atomic.Value(u64) = .init(0),
    n_delivered: std.atomic.Value(u64) = .init(0),
    n_dropped: std.atomic.Value(u64) = .init(0),
    n_closed_slow: std.atomic.Value(u64) = .init(0),
    n_resumed: std.atomic.Value(u64) = .init(0),
    n_resume_gap: std.atomic.Value(u64) = .init(0),
    n_gaps: std.atomic.Value(u64) = .init(0),
    /// Made by `create` (the server's): `deinit` frees it too.
    heap_owned: bool = false,
    /// In `registry` (made by `create`, until `deinit`).
    registered: bool = false,
    metrics: ?Metrics = null,
    closed_by: [5]std.atomic.Value(u64) = .{ .init(0), .init(0), .init(0), .init(0), .init(0) },
    /// Called after a sender wrote `bytes` of a subscriber's own `send`s
    /// (the C ABI's pending-bytes accounting); on the sender's task.
    written_hook: ?*const fn (sub: *Subscriber, bytes: usize) void = null,

    pub const Options = struct {
        /// A comment line to every subscriber idle this long; null: none.
        heartbeat: ?Duration = .fromSeconds(15),
        /// Sent as `retry:` at the start of each stream; null: the browser's default (about 3 s).
        retry: ?Duration = null,
        /// Null: no ids, no replay, no gap events.
        replay: ?Replay = .{},
        /// Bytes waiting for one subscriber (each event counts 64 more).
        max_queued_bytes: usize = 256 * 1024,
        on_full: OnFull = .close,
        /// `.close`: a sender stuck this long on a full subscriber aborts its stream.
        close_after: Duration = .fromSeconds(1),
        /// How long `leave`, and a subscriber's end, let a write under way finish before canceling it.
        leave_grace: Duration = .fromSeconds(1),
        max_topics_per_subscriber: u16 = 64,
        /// The gap event's name (S8); null sends no gap events. No CR or LF.
        gap_event: ?[]const u8 = "gap",
        /// The retry spread at the drain (S12); null: streams just end.
        drain_retry: ?RetrySpread = .{},
        /// Tests: no ticker tasks; `_tick` is called by hand.
        _manual_ticks: bool = false,
    };

    pub const Replay = struct {
        events: u32 = 256,
        bytes: usize = 256 * 1024,
        total_bytes: usize = 64 * 1024 * 1024,
        max_age: Duration = .fromSeconds(300),
        max_per_resume: u32 = 1024,
    };

    pub const RetrySpread = struct { min: Duration = .fromMilliseconds(500), max: Duration = .fromSeconds(5) };

    pub const OnFull = enum { close, drop };

    pub const Stats = struct {
        subscribers: usize,
        topics: usize,
        replay_bytes: usize,
        published: u64,
        delivered: u64,
        dropped: u64,
        closed_slow: u64,
        resumed: u64,
        gaps: u64,
    };

    const ExecList = struct {
        subscribers: std.DoublyLinkedList = .{},
        ticker_running: bool = false,
    };

    pub const Topic = struct {
        name: []u8,
        members: std.ArrayList(*Subscriber) = .empty,
        ring: replay.Ring = .{},
        /// Since when it has no member (kept for `replay.max_age`).
        empty_since_ms: ?i64 = null,
    };

    /// `error.InvalidEventField` for a gap_event with CR or LF;
    /// `error.InvalidOptions` for replay.events 0 or > 65535, a RetrySpread with min > max.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, options: Options) error{ InvalidEventField, InvalidOptions, OutOfMemory }!Topics {
        if (options.gap_event) |g| if (!validField(g)) return error.InvalidEventField;
        if (options.replay) |r| if (r.events == 0 or r.events > 65535) return error.InvalidOptions;
        if (options.drain_retry) |d| if (d.min.nanoseconds > d.max.nanoseconds) return error.InvalidOptions;
        const hb = try Payload.create(gpa, .heartbeat, ":\n\n");
        errdefer hb.release(gpa);
        const end_p = try Payload.create(gpa, .end, "");
        errdefer end_p.release(gpa);
        var epoch_bytes: [4]u8 = undefined;
        io.random(&epoch_bytes);
        const execs = try gpa.alloc(ExecList, placement.executorCount(io) orelse 1);
        for (execs) |*e| e.* = .{};
        return .{
            .gpa = gpa,
            .io = io,
            .options = options,
            .epoch = std.mem.readInt(u32, &epoch_bytes, .little),
            .execs = execs,
            .heartbeat_payload = hb,
            .end_payload = end_p,
        };
    }

    /// `init` on the heap, freed by `deinit` (the server's topics).
    pub fn create(gpa: std.mem.Allocator, io: std.Io, options: Options) error{ InvalidEventField, InvalidOptions, OutOfMemory }!*Topics {
        const t = try gpa.create(Topics);
        errdefer gpa.destroy(t);
        t.* = try init(gpa, io, options);
        t.heap_owned = true;
        while (!hub_registry_lock.tryLock()) std.atomic.spinLoopHint();
        defer hub_registry_lock.unlock();
        // The console's list is best effort: no room in it is no error.
        if (hub_registry.append(std.heap.page_allocator, t)) |_| t.registered = true else |_| {}
        return t;
    }

    /// Every hub `create` made, for the live console's `/ws`.
    var hub_registry: std.ArrayList(*Topics) = .empty;
    var hub_registry_lock: std.atomic.Mutex = .unlocked;

    /// The live console's rows for every hub: `{"name","subscribers"}`
    /// objects, comma separated after `first`. On a task of the runtime. A
    /// hub whose mutex is held right now is skipped this time (a blocking
    /// lock could suspend the task while it holds the registry's spin lock).
    pub fn _consoleRows(w: *std.Io.Writer, first: *bool) !void {
        while (!hub_registry_lock.tryLock()) std.atomic.spinLoopHint();
        defer hub_registry_lock.unlock();
        for (hub_registry.items) |hub| {
            const io = hub.io;
            if (!hub.mutex.tryLock()) continue;
            defer hub.mutex.unlock(io);
            var it = hub.topics.iterator();
            while (it.next()) |entry| {
                if (!first.*) try w.writeByte(',');
                first.* = false;
                try w.print("{{\"name\":{f},\"subscribers\":{d}}}", .{ std.json.fmt(entry.key_ptr.*, .{}), entry.value_ptr.*.members.items.len });
            }
        }
    }

    /// After the server stopped (no subscriber left). The drain hook is not
    /// taken out of the registry it was added to: that outlives nothing here.
    pub fn deinit(self: *Topics) void {
        if (self.registered) {
            self.registered = false;
            while (!hub_registry_lock.tryLock()) std.atomic.spinLoopHint();
            defer hub_registry_lock.unlock();
            for (hub_registry.items, 0..) |t, i| if (t == self) {
                _ = hub_registry.swapRemove(i);
                break;
            };
            if (hub_registry.items.len == 0) hub_registry.clearAndFree(std.heap.page_allocator);
        }
        self.tickers.cancel(self.io);
        self.ends.cancel(self.io);
        // The entries point into the topics' rings: first.
        self.store.clear(self.gpa);
        var it = self.topics.iterator();
        while (it.next()) |entry| {
            const t = entry.value_ptr.*;
            t.members.deinit(self.gpa);
            self.gpa.free(t.name);
            self.gpa.destroy(t);
        }
        self.topics.deinit(self.gpa);
        self.heartbeat_payload.release(self.gpa);
        self.end_payload.release(self.gpa);
        self.gpa.free(self.execs);
        if (self.heap_owned) self.gpa.destroy(self);
    }

    const Metrics = struct {
        subscribers: *observe_metrics.Gauge,
        topics: *observe_metrics.Gauge,
        replay_bytes: *observe_metrics.Gauge,
        published: *observe_metrics.Counter,
        delivered: *observe_metrics.Counter,
        dropped: *observe_metrics.Counter,
        closed: [5]*observe_metrics.Counter,
        resumes_exact: *observe_metrics.Counter,
        resumes_gap: *observe_metrics.Counter,
    };

    /// Reports to `registry` (`anole_sse_*`); the server calls it when
    /// serving starts, with the app's registry. Series are never labelled
    /// by topic: their number would be unbounded.
    pub fn start(self: *Topics, registry: ?*observe_metrics.Registry, tracer: ?*anyopaque, health: ?*anyopaque) !void {
        _ = tracer;
        _ = health;
        const r = registry orelse return;
        if (self.metrics != null) return;
        const closed_fam = try r.counter("anole_sse_subscribers_closed_total", "Server-sent-event subscribers that ended, by reason.", &.{"reason"});
        const resumes_fam = try r.counter("anole_sse_resumes_total", "Last-Event-ID resumes, exact or answered with a gap event.", &.{"result"});
        var m: Metrics = .{
            .subscribers = (try r.gauge("anole_sse_subscribers", "Open server-sent-event streams.", &.{})).with(&.{}),
            .topics = (try r.gauge("anole_sse_topics", "Topics with a member or a replay ring.", &.{})).with(&.{}),
            .replay_bytes = (try r.gauge("anole_sse_replay_bytes", "Bytes in the replay rings.", &.{})).with(&.{}),
            .published = (try r.counter("anole_sse_events_published_total", "Events published to a topic.", &.{})).with(&.{}),
            .delivered = (try r.counter("anole_sse_events_delivered_total", "Events queued for a subscriber.", &.{})).with(&.{}),
            .dropped = (try r.counter("anole_sse_events_dropped_total", "Events skipped for a full subscriber (on_full = drop).", &.{})).with(&.{}),
            .closed = undefined,
            .resumes_exact = resumes_fam.with(&.{"exact"}),
            .resumes_gap = resumes_fam.with(&.{"gap"}),
        };
        inline for (std.enums.values(CloseReason), 0..) |v, i| m.closed[i] = closed_fam.with(&.{@tagName(v)});
        self.metrics = m;
    }

    /// Copies the counters into the registry's series. Cheap; called where
    /// they change.
    fn syncMetrics(self: *Topics, topics_n: ?usize, replay_bytes: ?usize) void {
        const m = self.metrics orelse return;
        m.subscribers.set(@intCast(self.subscribers.load(.monotonic)));
        if (topics_n) |n| m.topics.set(@intCast(n));
        if (replay_bytes) |n| m.replay_bytes.set(@intCast(n));
        m.published.value.store(self.n_published.load(.monotonic), .monotonic);
        m.delivered.value.store(self.n_delivered.load(.monotonic), .monotonic);
        m.dropped.value.store(self.n_dropped.load(.monotonic), .monotonic);
        for (m.closed, 0..) |c, i| c.value.store(self.closed_by[i].load(.monotonic), .monotonic);
        const resumed = self.n_resumed.load(.monotonic);
        const gaps = self.n_resume_gap.load(.monotonic);
        m.resumes_gap.value.store(gaps, .monotonic);
        m.resumes_exact.value.store(resumed -| gaps, .monotonic);
    }

    fn nowMs(self: *Topics) i64 {
        const fake = self.fake_now_ms.load(.monotonic);
        if (fake != std.math.minInt(i64)) return fake;
        return std.Io.Clock.awake.now(self.io).toMilliseconds();
    }

    /// Registers the drain hook with `hooks` (once); a hook added after
    /// the drain started runs at once.
    pub fn _registerDrain(self: *Topics, io: std.Io, hooks: *dusty.DrainHooks) void {
        self.mutex.lockUncancelable(io);
        const already = self.drain_hooks != null;
        if (!already) self.drain_hooks = hooks;
        self.mutex.unlock(io);
        if (!already) hooks.add(io, &self.drain_hook);
    }

    // -- publishing ------------------------------------------------------

    /// Encodes `ev` into a payload (refs = 1, no id yet).
    pub fn _encode(self: *Topics, ev: Event) PublishError!*Payload {
        if (ev.event) |e| if (!validField(e)) return error.InvalidEventField;
        var aw: std.Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        dusty.writeEvent(&aw.writer, ev.data, .{ .event = ev.event }) catch return error.OutOfMemory;
        return Payload.create(self.gpa, .event, aw.written()) catch error.OutOfMemory;
    }

    /// Queues `ev` for every subscriber of `topic` (1-255 bytes); how many
    /// took it. Never waits for a subscriber. A topic nobody joined within
    /// `replay.max_age` is not created: 0.
    pub fn publish(self: *Topics, topic: []const u8, ev: Event) PublishError!usize {
        if (!validTopic(topic)) return error.InvalidTopic;
        const p = try self._encode(ev);
        defer p.release(self.gpa);
        return self._publishPayload(topic, p, ev.replay);
    }

    /// `publish` with `value` as JSON (std.json, into a scratch buffer).
    pub fn publishJson(self: *Topics, topic: []const u8, event: ?[]const u8, value: anytype) PublishError!usize {
        var aw: std.Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        std.json.Stringify.value(value, .{}, &aw.writer) catch return error.OutOfMemory;
        return self.publish(topic, .{ .data = aw.written(), .event = event });
    }

    /// `publish` for a payload already encoded (`_encode`; the caller keeps
    /// its reference, and publishes a payload once). The one place events
    /// are numbered (S16: a cluster bus would assign `seq` and `epoch` and
    /// call this on every instance).
    pub fn _publishPayload(self: *Topics, topic: []const u8, p: *Payload, record: bool) usize {
        const io = self.io;
        var stack: [stack_snapshot]*Subscriber = undefined;
        var heap: []*Subscriber = &.{};
        defer self.gpa.free(heap);
        var starting: []*Subscriber = &.{};
        var reached: usize = 0;
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const t = self.topics.get(topic) orelse return 0;
            self.seq += 1;
            if (self.options.replay != null) p.setId(self.epoch, self.seq) else p.seq = self.seq;
            const now = self.nowMs();
            if (self.options.replay) |r| {
                if (record) {
                    self.store.add(self.gpa, &t.ring, p, now, .{
                        .events = r.events,
                        .bytes = r.bytes,
                        .total_bytes = r.total_bytes,
                        .max_age_ms = r.max_age.toMilliseconds(),
                    });
                } else {
                    // Not kept: a resume cannot replay it, so the ring is
                    // incomplete up to here.
                    t.ring.complete_after = self.seq;
                }
            }
            const members = t.members.items;
            const buf: ?[]*Subscriber = if (members.len <= stack.len) &stack else if (self.gpa.alloc(*Subscriber, members.len)) |h| big: {
                heap = h;
                break :big h;
            } else |_| null;
            var n: usize = 0;
            for (members) |sub| {
                if (!sub.accepts()) {
                    self.checkStuck(sub, now);
                    continue;
                }
                if (!sub.queue.admits(p, self.options.max_queued_bytes)) {
                    if (self.options.on_full == .drop) {
                        _ = self.n_dropped.fetchAdd(1, .monotonic);
                        continue;
                    }
                    self.beginClose(sub, .slow, true);
                    self.checkStuck(sub, now);
                    if (sub.claimSender()) {
                        if (buf) |b| {
                            b[n] = sub;
                            n += 1;
                        } else {
                            // Never spawn under the hub mutex (startSender's
                            // failure path re-locks it): idle the claim; the
                            // next publish/tick starts the sender.
                            _ = sub.transition(.sender_idle);
                        }
                    }
                    continue;
                }
                sub.queue.push(self.gpa, p) catch continue;
                p.retain();
                reached += 1;
                if (!sub.claimSender()) continue;
                if (buf) |b| {
                    b[n] = sub;
                    n += 1;
                } else {
                    _ = sub.transition(.sender_idle);
                }
            }
            if (buf) |b| starting = b[0..n];
        }
        _ = self.n_published.fetchAdd(1, .monotonic);
        _ = self.n_delivered.fetchAdd(reached, .monotonic);
        if (self.metrics != null) self.syncMetrics(null, null);
        for (starting) |sub| self.startSender(io, sub);
        return reached;
    }

    /// The gap event to `topic`'s subscribers, and its ring covers only what follows (S8).
    pub fn gap(self: *Topics, topic: []const u8) void {
        self.gapMatching(topic, false);
    }

    /// `gap` for every topic starting with `prefix` ("" for all).
    pub fn gapPrefix(self: *Topics, prefix: []const u8) void {
        self.gapMatching(prefix, true);
    }

    fn gapMatching(self: *Topics, name: []const u8, prefix: bool) void {
        const io = self.io;
        var started: std.ArrayList(*Subscriber) = .empty;
        defer started.deinit(self.gpa);
        self.mutex.lockUncancelable(io);
        var it = self.topics.iterator();
        while (it.next()) |entry| {
            const matches = if (prefix) std.mem.startsWith(u8, entry.key_ptr.*, name) else std.mem.eql(u8, entry.key_ptr.*, name);
            if (!matches) continue;
            const t = entry.value_ptr.*;
            self.seq += 1;
            // Its ring's old entries cannot be told from a complete one.
            while (t.ring.list.first) |n| self.store.evict(self.gpa, replay.Entry.fromTopicNode(n));
            t.ring.complete_after = self.seq;
            const gap_name = self.options.gap_event orelse continue;
            const body = self.gapBody(gap_name, self.seq, &.{t.name}) catch continue;
            _ = self.n_gaps.fetchAdd(1, .monotonic);
            for (t.members.items) |sub| {
                if (!sub.accepts()) continue;
                sub.queue.push(self.gpa, body) catch continue;
                body.retain();
                if (sub.claimSender()) {
                    started.append(self.gpa, sub) catch {
                        _ = sub.transition(.sender_idle);
                    };
                }
            }
            body.release(self.gpa);
        }
        self.mutex.unlock(io);
        for (started.items) |sub| self.startSender(io, sub);
    }

    /// `event: <name>\nid: <epoch>-<seq>\ndata: {"topics":[...]}\n\n`.
    fn gapBody(self: *Topics, name: []const u8, seq: u64, topics: []const []const u8) std.mem.Allocator.Error!*Payload {
        var aw: std.Io.Writer.Allocating = .init(self.gpa);
        defer aw.deinit();
        const w = &aw.writer;
        w.print("event: {s}\n", .{name}) catch return error.OutOfMemory;
        if (self.options.replay != null) w.print("id: {x:0>8}-{d}\n", .{ self.epoch, seq }) catch return error.OutOfMemory;
        w.writeAll("data: {\"topics\":") catch return error.OutOfMemory;
        std.json.Stringify.value(topics, .{}, w) catch return error.OutOfMemory;
        w.writeAll("}\n\n") catch return error.OutOfMemory;
        const p = try Payload.create(self.gpa, .gap, aw.written());
        p.seq = seq;
        return p;
    }

    pub fn count(self: *Topics, topic: []const u8) usize {
        const io = self.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return if (self.topics.get(topic)) |t| t.members.items.len else 0;
    }

    pub fn stats(self: *Topics) Stats {
        var topics_n: usize = 0;
        var replay_bytes: usize = 0;
        self.mutex.lockUncancelable(self.io);
        topics_n = self.topics.count();
        replay_bytes = self.store.bytes;
        self.mutex.unlock(self.io);
        return .{
            .subscribers = self.subscribers.load(.monotonic),
            .topics = topics_n,
            .replay_bytes = replay_bytes,
            .published = self.n_published.load(.monotonic),
            .delivered = self.n_delivered.load(.monotonic),
            .dropped = self.n_dropped.load(.monotonic),
            .closed_slow = self.n_closed_slow.load(.monotonic),
            .resumed = self.n_resumed.load(.monotonic),
            .gaps = self.n_gaps.load(.monotonic),
        };
    }

    // -- serving ---------------------------------------------------------

    /// Answers `req` with an event stream subscribed to `opts.topics`: writes
    /// the head and the open line, replays what `Last-Event-ID` (header, or
    /// the `lastEventId` query parameter of EventSource polyfills) missed,
    /// and parks the stream. The handler's last call: return right after it
    /// (`try topics.serve(req, res, .{...}); return;`) and touch neither
    /// `req` nor `res` again. Returns at once when the stream parked; in the
    /// fallback (S3) only when the subscriber ended. A HEAD gets the head only.
    pub fn serve(self: *Topics, req: *dusty.Request, res: *dusty.Response, opts: ServeOptions) ServeError!void {
        if (opts.topics.len > self.options.max_topics_per_subscriber) return error.TooManyTopics;
        for (opts.topics) |t| if (!validTopic(t)) return error.InvalidTopic;
        res.compress = false;
        try res.header("Content-Type", "text/event-stream");
        try res.header("Cache-Control", "no-cache");
        try res.header("X-Accel-Buffering", "no");
        for (opts.headers) |h| try res.addHeader(h[0], h[1]);
        if (req.method == .head) return;

        const io = req.io;
        if (opts.on_drain_hooks) |hooks| self._registerDrain(io, hooks) else if (req._drain_hooks) |hooks| self._registerDrain(io, hooks);
        const last_header: ?[]const u8 = req.headers.get("Last-Event-ID") orelse req.queryParam("lastEventId");

        const sub = try self.newSubscriber(io, .{
            .context = opts.context,
            .on_close = opts.on_close,
            .version = versionOf(req, res),
        });

        if (res._canPark()) {
            self.register(io, sub, opts, last_header) catch |err| {
                self.freeSubscriber(sub);
                return err;
            };
            const owner: dusty.Parked.Owner = .{ .gone = onGone, .ctx = sub };
            if (res._park(req, owner)) |p| {
                self.arm(io, sub, opts, .{ .hub_sender = Out.fromParked(p) });
                return;
            } else |err| {
                self.abandon(io, sub);
                switch (err) {
                    error.Unsupported => {},
                    error.OutOfMemory => {
                        self.freeSubscriber(sub);
                        return error.OutOfMemory;
                    },
                    error.WriteFailed => {
                        self.freeSubscriber(sub);
                        return;
                    },
                }
            }
        }
        return self.serveFallback(req, res, sub, opts, last_header);
    }

    fn versionOf(req: *const dusty.Request, res: *const dusty.Response) HttpVersion {
        if (res._sink == null) return .http1;
        return if (req.version_major == 3) .http3 else .http2;
    }

    /// The handler's own task serves the subscriber (S3's fallback).
    fn serveFallback(self: *Topics, req: *dusty.Request, res: *dusty.Response, sub: *Subscriber, opts: ServeOptions, last_header: ?[]const u8) ServeError!void {
        const io = req.io;
        self.register(io, sub, opts, last_header) catch |err| {
            self.freeSubscriber(sub);
            return err;
        };
        const buf = req.arena.alloc(u8, 4096) catch {
            self.abandon(io, sub);
            self.freeSubscriber(sub);
            return error.OutOfMemory;
        };
        var fb: out_mod.Fallback = .{ .body = res.stream(buf) catch |err| {
            self.abandon(io, sub);
            self.freeSubscriber(sub);
            return err;
        } };
        self.arm(io, sub, opts, .{ .fallback = fb.out() });
        // Canceled (the peer reset the stream, the server stopped) is the
        // peer going away; otherwise the hub ended the stream.
        var outcome: SendOutcome = .broken;
        var canceled = false;
        while (true) {
            // Both only fail with Canceled, re-raised after the end.
            sub.wake.wait(io) catch {
                canceled = true;
                break;
            };
            sub.wake.reset();
            const o = self.sendQueued(sub) catch {
                canceled = true;
                break;
            };
            if (o != .idle) {
                outcome = o;
                break;
            }
        }
        const reason: CloseReason = if (outcome == .over) sub.close_reason else .client_gone;
        self.finishSubscriber(sub, reason);
        if (canceled) io.recancel();
        if (fb.state == .aborted) return error.ResponseAborted;
    }

    /// A subscriber made but not in the hub yet.
    const NewSub = struct {
        context: ?*anyopaque = null,
        on_close: ?*const fn (sub: *Subscriber, reason: CloseReason) void = null,
        version: HttpVersion = .http1,
    };

    fn newSubscriber(self: *Topics, io: std.Io, init_opts: NewSub) error{OutOfMemory}!*Subscriber {
        const sub = try self.gpa.create(Subscriber);
        sub.* = .{
            .hub = self,
            .context = init_opts.context,
            .on_close = init_opts.on_close,
            .version = init_opts.version,
            .executor = placement.currentExecutor(io),
            .index = self.next_index.fetchAdd(1, .monotonic),
            .last_write_ms = self.nowMs(),
        };
        return sub;
    }

    /// For a subscriber made by tests over an `Out` of their own: registers
    /// it with `opts.topics` and arms it. The pointer is valid only until
    /// its end task runs, which frees it after `opts.on_close`: a caller
    /// uses it only while it knows the subscriber cannot have ended (no
    /// `_gone`, no `close`, no failed write, no drain, and `on_close` not
    /// called). It may be freed already when this returns, if the
    /// subscriber's end was asked for while it was opened (`on_open`
    /// closing it, a failed first write, `_gone` from another task).
    pub fn _attach(self: *Topics, io: std.Io, out: Out, opts: ServeOptions, last_header: ?[]const u8) !*Subscriber {
        const sub = try self._register(io, opts, last_header);
        self.arm(io, sub, opts, .{ .hub_sender = out });
        return sub;
    }

    /// For tests: `serve` up to its park, a subscriber made and registered
    /// with `opts.topics`, not armed yet (`_fallBack` or `_attach`'s arm).
    pub fn _register(self: *Topics, io: std.Io, opts: ServeOptions, last_header: ?[]const u8) !*Subscriber {
        for (opts.topics) |t| if (!validTopic(t)) return error.InvalidTopic;
        const sub = try self.newSubscriber(io, .{ .context = opts.context, .on_close = opts.on_close });
        self.register(io, sub, opts, last_header) catch |err| {
            self.freeSubscriber(sub);
            return err;
        };
        return sub;
    }

    /// For tests: `serve` after a park that failed with `Unsupported`, up
    /// to `serveFallback`'s loop: out of the hub, registered again, armed
    /// over `out` in fallback mode. The test runs `sendQueued` by hand.
    pub fn _fallBack(self: *Topics, io: std.Io, sub: *Subscriber, out: Out, opts: ServeOptions, last_header: ?[]const u8) !void {
        self.abandon(io, sub);
        try self.register(io, sub, opts, last_header);
        self.arm(io, sub, opts, .{ .fallback = out });
    }

    /// Ends `sub` as `serveFallback` does after its loop, from a test.
    pub fn _finish(self: *Topics, sub: *Subscriber, reason: CloseReason) void {
        self.finishSubscriber(sub, reason);
    }

    /// The peer is gone, from a test or an engine without a callback.
    pub fn _gone(sub: *Subscriber) void {
        onGone(sub);
    }

    fn freeSubscriber(self: *Topics, sub: *Subscriber) void {
        sub.queue.deinit(self.gpa);
        sub.memberships.deinit(self.gpa);
        self.gpa.destroy(sub);
    }

    /// Joins `opts.topics`, queues the open line and the replay, and links
    /// the subscriber into its executor's list. Under no lock on entry.
    fn register(self: *Topics, io: std.Io, sub: *Subscriber, opts: ServeOptions, last_header: ?[]const u8) error{ OutOfMemory, TooManyTopics, InvalidTopic }!void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        // Linked first, so `unlinkLocked` undoes exactly this on failure.
        self.execs[sub.execIndex(self)].subscribers.append(&sub.exec_node);
        _ = self.subscribers.fetchAdd(1, .monotonic);
        errdefer self.unlinkLocked(sub);
        const draining = self.draining.load(.acquire);
        if (!draining) for (opts.topics) |name| try self.joinLocked(sub, name);
        try self.queueOpenLine(sub);
        if (draining) {
            try self.queueDrainEnd(sub);
        } else {
            try self.queueReplayLocked(sub, last_header, opts.last, null);
            // The end a publish past the cap queued before a failed park
            // went with the queue `abandon` dropped (#263): the queue
            // carries it, so it goes in again, after the replay.
            if (sub.life == .opening and sub.life.opening != null) self.pushEnd(sub);
        }
    }

    /// After a failed head: out of the hub again, the subscriber still ours.
    fn abandon(self: *Topics, io: std.Io, sub: *Subscriber) void {
        self.mutex.lockUncancelable(io);
        self.unlinkLocked(sub);
        sub.queue.drop(self.gpa);
        self.mutex.unlock(io);
    }

    /// Everything after the head is out: `on_open`, the first sender.
    /// Its last touch of `sub` ends the opening: an end asked for since
    /// the subscriber was made (the peer gone while `on_open` ran or the
    /// head went out, a failed first write) starts only then (`endStep(.opened)`).
    fn arm(self: *Topics, io: std.Io, sub: *Subscriber, opts: ServeOptions, mode: Subscriber.Mode) void {
        if (opts.on_open) |f| f(sub);
        var launch = false;
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            sub.mode = mode;
            _ = sub.transition(.armed);
            launch = sub.queue.len() > 0 and sub.claimSender();
        }
        if (launch) self.startSender(io, sub);
        self.ensureTickers(io, sub);
        // The opening is done: an end asked for meanwhile starts now.
        if (sub.endStep(.opened)) self.startEnd(sub);
    }

    fn joinLocked(self: *Topics, sub: *Subscriber, name: []const u8) error{ OutOfMemory, TooManyTopics, InvalidTopic }!void {
        if (!validTopic(name)) return error.InvalidTopic;
        for (sub.memberships.items) |m| if (std.mem.eql(u8, m.topic.name, name)) return;
        if (sub.memberships.items.len >= self.options.max_topics_per_subscriber) return error.TooManyTopics;
        const t = try self.topicLocked(name);
        try t.members.append(self.gpa, sub);
        errdefer _ = t.members.pop();
        try sub.memberships.append(self.gpa, .{ .topic = t, .index = @intCast(t.members.items.len - 1) });
        t.empty_since_ms = null;
    }

    fn topicLocked(self: *Topics, name: []const u8) error{OutOfMemory}!*Topic {
        if (self.topics.get(name)) |t| return t;
        const t = try self.gpa.create(Topic);
        errdefer self.gpa.destroy(t);
        const key = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(key);
        t.* = .{ .name = key, .ring = .{ .complete_after = self.seq } };
        try self.topics.put(self.gpa, key, t);
        return t;
    }

    /// `sub` out of `t.members`, where it is at `index`; the member moved
    /// into its place learns its new position (from its own memberships,
    /// at most `max_topics_per_subscriber`). Under the mutex.
    fn removeMember(t: *Topic, sub: *Subscriber, index: u32) void {
        std.debug.assert(t.members.items[index] == sub);
        _ = t.members.swapRemove(index);
        if (index == t.members.items.len) return;
        const moved = t.members.items[index];
        for (moved.memberships.items) |*m| if (m.topic == t) {
            m.index = index;
            return;
        };
        unreachable;
    }

    /// Takes `sub` out of every topic and its executor's list (once per
    /// `register`).
    fn unlinkLocked(self: *Topics, sub: *Subscriber) void {
        const now = self.nowMs();
        for (sub.memberships.items) |m| {
            removeMember(m.topic, sub, m.index);
            if (m.topic.members.items.len == 0) m.topic.empty_since_ms = now;
        }
        sub.memberships.clearRetainingCapacity();
        self.execs[sub.execIndex(self)].subscribers.remove(&sub.exec_node);
        _ = self.subscribers.fetchSub(1, .monotonic);
    }

    fn queueOpenLine(self: *Topics, sub: *Subscriber) error{OutOfMemory}!void {
        var buf: [96]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        if (self.options.retry) |r| w.print("retry: {d}\n", .{r.toMilliseconds()}) catch unreachable;
        if (self.options.replay != null) w.print("id: {x:0>8}-{d}\n", .{ self.epoch, self.seq }) catch unreachable;
        if (w.end == 0) return;
        w.writeAll("\n") catch unreachable;
        const p = try Payload.create(self.gpa, .retry, w.buffered());
        errdefer p.release(self.gpa);
        try self.enqueueLocked(sub, p);
    }

    /// Appends `p` (the caller's reference is consumed on success).
    fn enqueueLocked(self: *Topics, sub: *Subscriber, p: *Payload) error{OutOfMemory}!void {
        try sub.queue.push(self.gpa, p);
    }

    fn queueDrainEnd(self: *Topics, sub: *Subscriber) error{OutOfMemory}!void {
        if (self.options.drain_retry) |spread| {
            const p = try self.retryPayload(spread, sub.index);
            errdefer p.release(self.gpa);
            try self.enqueueLocked(sub, p);
        }
        self.end_payload.retain();
        errdefer self.end_payload.release(self.gpa);
        try self.enqueueLocked(sub, self.end_payload);
        _ = sub.transition(.end_queued);
        sub.close_reason = .drain;
    }

    /// `retry: N\n\n`, N spread over the range by the subscriber's index.
    fn retryPayload(self: *Topics, spread: RetrySpread, index: u32) error{OutOfMemory}!*Payload {
        const lo = spread.min.toMilliseconds();
        const hi = @max(lo, spread.max.toMilliseconds());
        const slot: i64 = @intCast(index % drain_spread);
        const ms = lo + @divTrunc((hi - lo) * slot, drain_spread - 1);
        var buf: [32]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "retry: {d}\n\n", .{ms}) catch unreachable;
        return Payload.create(self.gpa, .retry, text);
    }

    /// Queues the replay (S7, S8) after the joins. Under the mutex.
    /// `only` restricts the replay to one topic (a later `join`); null is all.
    fn queueReplayLocked(self: *Topics, sub: *Subscriber, last_header: ?[]const u8, last_n: u16, only: ?*Topic) error{OutOfMemory}!void {
        const cfg = self.options.replay orelse return;
        const joined = sub.memberships.items;
        if (joined.len == 0) return;
        var entries: std.ArrayList(*replay.Entry) = .empty;
        defer entries.deinit(self.gpa);
        var gap_topics: std.ArrayList([]const u8) = .empty;
        defer gap_topics.deinit(self.gpa);

        if (last_header) |text| {
            const parsed = replay.parseLastEventId(text);
            var all_gap = parsed == null or parsed.?.epoch != self.epoch;
            if (!all_gap) {
                const last = parsed.?.seq;
                for (joined) |m| {
                    if (only) |o| if (m.topic != o) continue;
                    const t = m.topic;
                    if (last < t.ring.complete_after) {
                        try gap_topics.append(self.gpa, t.name);
                        continue;
                    }
                    // Back to the first entry past `last`.
                    var node = t.ring.list.last;
                    var first: ?*std.DoublyLinkedList.Node = null;
                    while (node) |n| : (node = n.prev) {
                        if (replay.Entry.fromTopicNode(n).payload.seq <= last) break;
                        first = n;
                    }
                    var cur = first;
                    while (cur) |n| : (cur = n.next) try entries.append(self.gpa, replay.Entry.fromTopicNode(n));
                }
                if (entries.items.len > cfg.max_per_resume) all_gap = true;
                var bytes: usize = 0;
                for (entries.items) |e| bytes += e.payload.cost();
                if (bytes > self.options.max_queued_bytes) all_gap = true;
            }
            if (all_gap or gap_topics.items.len > 0) _ = self.n_resume_gap.fetchAdd(1, .monotonic);
            if (all_gap) {
                entries.clearRetainingCapacity();
                gap_topics.clearRetainingCapacity();
                for (joined) |m| {
                    if (only) |o| if (m.topic != o) continue;
                    try gap_topics.append(self.gpa, m.topic.name);
                }
            }
            _ = self.n_resumed.fetchAdd(1, .monotonic);
        } else if (last_n > 0) {
            for (joined) |m| {
                if (only) |o| if (m.topic != o) continue;
                const t = m.topic;
                var node = t.ring.list.last;
                var taken: u16 = 0;
                var first: ?*std.DoublyLinkedList.Node = null;
                while (node) |n| : (node = n.prev) {
                    if (taken >= last_n) break;
                    first = n;
                    taken += 1;
                }
                var cur = first;
                while (cur) |n| : (cur = n.next) try entries.append(self.gpa, replay.Entry.fromTopicNode(n));
            }
        } else return;

        std.mem.sort(*replay.Entry, entries.items, {}, struct {
            fn less(_: void, a: *replay.Entry, b: *replay.Entry) bool {
                return a.payload.seq < b.payload.seq;
            }
        }.less);
        // A replay is bounded in entries and queued bytes, never just by the
        // ring sizes: the newest that fit. (A resume over a cap is already
        // empty, a gap.)
        var from = entries.items.len;
        var bytes: usize = 0;
        while (from > 0 and entries.items.len - from < cfg.max_per_resume) : (from -= 1) {
            bytes += entries.items[from - 1].payload.cost();
            if (bytes > self.options.max_queued_bytes) break;
        }
        for (entries.items[from..]) |e| {
            e.payload.retain();
            errdefer e.payload.release(self.gpa);
            try self.enqueueLocked(sub, e.payload);
        }
        if (gap_topics.items.len > 0) if (self.options.gap_event) |name| {
            // The fresh id stops the next reconnect from reporting it again.
            const body = try self.gapBody(name, self.seq, gap_topics.items);
            errdefer body.release(self.gpa);
            _ = self.n_gaps.fetchAdd(1, .monotonic);
            try self.enqueueLocked(sub, body);
        };
    }

    // -- slow and stuck subscribers -------------------------------------

    /// A subscriber that takes no more events: after what is queued, its
    /// stream ends. Under the mutex.
    fn beginClose(self: *Topics, sub: *Subscriber, reason: CloseReason, count_slow: bool) void {
        if (!sub.transition(.end_queued)) return;
        sub.close_reason = reason;
        if (count_slow) _ = self.n_closed_slow.fetchAdd(1, .monotonic);
        self.pushEnd(sub);
    }

    /// Queues the end of `sub`'s stream. Under the mutex.
    fn pushEnd(self: *Topics, sub: *Subscriber) void {
        self.end_payload.retain();
        sub.queue.push(self.gpa, self.end_payload) catch {
            self.end_payload.release(self.gpa);
            // No room even for that: it is stuck, and aborted below.
            _ = sub.transition(.abort_end);
        };
    }

    /// A sender stuck on an ending subscriber past `close_after` is
    /// canceled, which aborts the stream. Under the mutex.
    fn checkStuck(self: *Topics, sub: *Subscriber, now: i64) void {
        if (sub.life != .ending or sub.life.sender() != .running) return;
        const since = sub.sending_since_ms orelse return;
        if (now - since < self.options.close_after.toMilliseconds()) return;
        _ = sub.transition(.abort_end);
        if (sub.task) |t| placement.cancelTask(t);
    }

    // -- senders ---------------------------------------------------------

    /// Starts `sub`'s sender, already claimed. Without a task to
    /// spare, what is queued waits for the next event to try again.
    fn startSender(self: *Topics, io: std.Io, sub: *Subscriber) void {
        switch (sub.mode) {
            .unbound => unreachable,
            .fallback => return sub.wake.set(io),
            .hub_sender => {},
        }
        const where: placement.Where = if (sub.executor) |i| .{ .executor = i } else .local;
        placement.concurrent(&sub.sender, io, where, senderTask, .{ self, sub }) catch {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            _ = sub.transition(.sender_idle);
            if (sub.life == .left) self.idle.broadcast(io);
        };
    }

    fn senderTask(self: *Topics, sub: *Subscriber) std.Io.Cancelable!void {
        _ = try self.sendQueued(sub);
    }

    /// How a sender's run ended.
    pub const SendOutcome = enum {
        /// The queue is empty and the stream still open.
        idle,
        /// The end was written, or the stream aborted.
        over,
        /// A write failed.
        broken,
    };

    /// A subscriber's sender: writes what is queued for it, in order, until
    /// the queue is empty or the subscriber is done. Everything queued, up
    /// to a round's worth, goes out in one write.
    pub fn sendQueued(self: *Topics, sub: *Subscriber) error{Canceled}!SendOutcome {
        const io = self.io;
        var canceled = false;
        var failed = false;
        var in_burst = false;
        var ended = false;
        var aborted = false;
        self.mutex.lockUncancelable(io);
        sub.task = placement.currentTask(io);
        const out = sub.mode.out();
        // Each pass: send until the queue is empty, end the burst. Events
        // queued while the burst ended (unlocked) found the sender running and
        // started no sender: a further pass takes them.
        pass: while (true) {
            while (sub.writable()) {
                var round: [send_round]*Payload = undefined;
                const n = sub.queue.popRound(&round);
                if (n == 0) break;
                sub.sending_since_ms = self.nowMs();
                self.mutex.unlock(io);
                var ok = true;
                if (!in_burst) {
                    if (out.begin()) in_burst = true else ok = false;
                }
                var has_end = false;
                if (ok) {
                    var parts: [send_round * 2][]const u8 = undefined;
                    var np: usize = 0;
                    var sent_bytes: usize = 0;
                    for (round[0..n]) |p| {
                        switch (p.kind) {
                            .end => {
                                has_end = true;
                                break;
                            },
                            .event => {
                                if (p.id_len > 0) {
                                    parts[np] = p.idLine();
                                    np += 1;
                                }
                                parts[np] = p.body();
                                np += 1;
                                if (p.seq == 0) sent_bytes += p.cost();
                            },
                            else => {
                                parts[np] = p.body();
                                np += 1;
                            },
                        }
                    }
                    if (np > 0) {
                        out.write(parts[0..np]) catch |err| {
                            if (err == error.Canceled) canceled = true;
                            ok = false;
                        };
                    }
                    if (ok and sent_bytes > 0) if (self.written_hook) |hook| hook(sub, sent_bytes);
                }
                for (round[0..n]) |p| p.release(self.gpa);
                self.mutex.lockUncancelable(io);
                sub.sending_since_ms = null;
                sub.last_write_ms = self.nowMs();
                if (!ok) {
                    failed = true;
                    if (canceled and sub.abortRequested()) aborted = true;
                    _ = sub.transition(.write_failed);
                    sub.queue.drop(self.gpa);
                    break;
                }
                if (has_end) {
                    ended = true;
                    sub.queue.drop(self.gpa);
                    break;
                }
            }
            self.mutex.unlock(io);
            if (in_burst) {
                if (ended) {
                    out.end();
                } else if (aborted) {
                    out.abort();
                } else {
                    out.endBurst();
                }
            }
            self.mutex.lockUncancelable(io);
            if (!ended and !aborted and !canceled and sub.writable() and sub.queue.len() > 0) {
                in_burst = false;
                continue :pass;
            }
            break :pass;
        }
        if (ended or aborted) {
            _ = sub.transition(.sender_over);
        } else {
            _ = sub.transition(.sender_idle);
        }
        sub.task = null;
        const spawn_end = (ended or aborted or failed) and sub.mode == .hub_sender;
        if (failed and !ended and !aborted) sub.close_reason = .client_gone;
        if (sub.life == .left) self.idle.broadcast(io);
        self.mutex.unlock(io);
        if (spawn_end) self.spawnEnd(sub);
        if (canceled and !aborted) return error.Canceled;
        return if (ended or aborted) .over else if (failed) .broken else .idle;
    }

    /// Starts the task that ends `sub`, once; while it is being opened,
    /// only notes that it is to start (the end of `arm` starts it). Must not wait.
    fn spawnEnd(self: *Topics, sub: *Subscriber) void {
        if (sub.endStep(.ask)) self.startEnd(sub);
    }

    fn startEnd(self: *Topics, sub: *Subscriber) void {
        const io = self.io;
        const where: placement.Where = if (sub.executor) |i| .{ .executor = i } else .local;
        placement.concurrent(&self.ends, io, where, endTask, .{ self, sub }) catch {
            // A tick tries again.
            _ = sub.endStep(.start_failed);
        };
    }

    fn endTask(self: *Topics, sub: *Subscriber) std.Io.Cancelable!void {
        self.finishSubscriber(sub, null);
    }

    /// Leaves every topic, waits for the sender, releases the stream, tells
    /// `on_close` and frees the subscriber. `reason` null: the one the hub
    /// recorded (`close_reason`, read under the mutex).
    fn finishSubscriber(self: *Topics, sub: *Subscriber, reason_arg: ?CloseReason) void {
        const io = self.io;
        self.mutex.lockUncancelable(io);
        const reason = reason_arg orelse sub.close_reason;
        _ = sub.transition(.finish);
        // A fallback's caller is its sender, and its loop is over: a sender
        // a publish claimed since then (#266) never runs, so it is let go.
        if (sub.mode == .fallback) _ = sub.transition(.sender_idle);
        self.unlinkLocked(sub);
        sub.queue.drop(self.gpa);
        const canceled = self.awaitSender(io, sub);
        self.mutex.unlock(io);
        _ = self.closed_by[@backingInt(reason)].fetchAdd(1, .monotonic);
        if (self.metrics != null) self.syncMetrics(null, null);
        sub.mode.out().release();
        sub.sender.cancel(io);
        if (sub.on_close) |f| f(sub, reason);
        self.freeSubscriber(sub);
        if (canceled) io.recancel();
    }

    /// Waits for `sub`'s sender to end: a write under way gets
    /// `leave_grace` to finish, and is canceled after. Under the mutex,
    /// which it lets go while it waits. Whether the caller was canceled
    /// meanwhile.
    fn awaitSender(self: *Topics, io: std.Io, sub: *Subscriber) bool {
        var canceled = false;
        const deadline = placement.graceDeadline(io, self.options.leave_grace);
        while (sub.life.sender() == .running) {
            self.idle.waitTimeout(io, &self.mutex, deadline) catch |err| {
                if (err == error.Canceled) canceled = true;
                break;
            };
        }
        if (sub.life.sender() == .running) {
            if (sub.task) |t| {
                placement.cancelTask(t);
            } else if (sub.mode == .hub_sender) {
                // No task to cancel by itself (std.Io.Threaded): cancel the
                // sender's group, which also waits for it; it takes the
                // mutex on its way out.
                self.mutex.unlock(io);
                sub.sender.cancel(io);
                self.mutex.lockUncancelable(io);
            }
        }
        while (sub.life.sender() == .running) self.idle.waitUncancelable(io, &self.mutex);
        return canceled;
    }

    // -- the peer going away ---------------------------------------------

    /// `Parked.Owner.gone`: must not wait. Marks the subscriber and starts
    /// its end task (or, while it is being opened, has `arm` start it).
    /// The reason needs no write: an open subscriber's `close_reason` is
    /// `client_gone` already, and an ending one keeps its own.
    fn onGone(ctx: *anyopaque) void {
        const sub: *Subscriber = @ptrCast(@alignCast(ctx));
        sub.gone.store(true, .release);
        sub.hub.spawnEnd(sub);
    }

    // -- tickers (heartbeats, stuck senders, the sweep) ------------------

    fn ensureTickers(self: *Topics, io: std.Io, sub: *Subscriber) void {
        if (self.options._manual_ticks) return;
        const exec = sub.execIndex(self);
        self.mutex.lockUncancelable(io);
        const want0 = !self.execs[0].ticker_running;
        const wantx = exec != 0 and !self.execs[exec].ticker_running;
        if (want0) self.execs[0].ticker_running = true;
        if (wantx) self.execs[exec].ticker_running = true;
        self.mutex.unlock(io);
        if (want0) self.startTicker(io, 0);
        if (wantx) self.startTicker(io, exec);
    }

    fn startTicker(self: *Topics, io: std.Io, exec: usize) void {
        placement.concurrent(&self.tickers, io, .{ .executor = exec }, tickerTask, .{ self, exec }) catch {
            self.mutex.lockUncancelable(io);
            self.execs[exec].ticker_running = false;
            self.mutex.unlock(io);
        };
    }

    fn tickerTask(self: *Topics, exec: usize) std.Io.Cancelable!void {
        const io = self.io;
        const period: i64 = if (self.options.heartbeat) |h| @min(@divTrunc(h.toMilliseconds(), 2), 5000) else 5000;
        const sleep_ms = @max(period, 1);
        while (true) {
            try io.sleep(.fromMilliseconds(sleep_ms), .awake);
            if (!self.tick(exec, self.nowMs())) return;
        }
    }

    /// One tick of executor `exec`'s ticker at `now_ms` (a test's made-up
    /// clock, which this also adopts): see `tick`.
    pub fn _tick(self: *Topics, exec: usize, now_ms: i64) bool {
        self.fake_now_ms.store(now_ms, .monotonic);
        return self.tick(exec, now_ms);
    }

    /// Heartbeats for idle subscribers of executor `exec`, stuck senders,
    /// ends that could not start, and (executor 0) the sweep of old events
    /// and empty topics. False when this ticker has nothing left to watch
    /// and ends.
    fn tick(self: *Topics, exec: usize, now_ms: i64) bool {
        const io = self.io;
        var stack: [stack_snapshot]*Subscriber = undefined;
        var n: usize = 0;
        var ends: [stack_snapshot]*Subscriber = undefined;
        var ne: usize = 0;
        var spill: std.ArrayList(*Subscriber) = .empty;
        defer spill.deinit(self.gpa);
        var more = false;
        self.mutex.lockUncancelable(io);
        if (exec < self.execs.len) {
            const list = &self.execs[exec];
            const hb_ms: ?i64 = if (self.options.heartbeat) |h| h.toMilliseconds() else null;
            var node = list.subscribers.first;
            while (node) |nd| : (node = nd.next) {
                const sub: *Subscriber = @alignCast(@fieldParentPtr("exec_node", nd));
                // An end that is wanted but not started (its start
                // failed): claimed here, under the mutex, while `sub` is
                // linked and so not freed; started below.
                if (sub.end.load(.acquire) == .none and sub.wantsEnd()) {
                    if (ne < ends.len and sub.endStep(.tick)) {
                        ends[ne] = sub;
                        ne += 1;
                    }
                    continue;
                }
                self.checkStuck(sub, now_ms);
                if (hb_ms) |hb| {
                    if (sub.life == .open and now_ms - sub.last_write_ms >= hb) {
                        self.heartbeat_payload.retain();
                        if (sub.queue.push(self.gpa, self.heartbeat_payload)) |_| {
                            sub.last_write_ms = now_ms;
                            if (sub.claimSender()) {
                                if (n < stack.len) {
                                    stack[n] = sub;
                                    n += 1;
                                } else spill.append(self.gpa, sub) catch {
                                    _ = sub.transition(.sender_idle);
                                };
                            }
                        } else |_| self.heartbeat_payload.release(self.gpa);
                    }
                }
            }
            more = list.subscribers.first != null;
        }
        if (exec == 0) {
            if (self.options.replay) |r| {
                if (now_ms - self.last_sweep_ms >= 1000 or self.options.heartbeat == null) {
                    self.last_sweep_ms = now_ms;
                    self.store.sweep(self.gpa, now_ms, r.max_age.toMilliseconds());
                }
                self.sweepTopicsLocked(now_ms, r.max_age.toMilliseconds());
            } else {
                self.sweepTopicsLocked(now_ms, 0);
            }
            more = more or self.topics.count() > 0;
        }
        if (!more and exec < self.execs.len) self.execs[exec].ticker_running = false;
        if (self.metrics != null) self.syncMetrics(self.topics.count(), self.store.bytes);
        self.mutex.unlock(io);
        for (stack[0..n]) |sub| self.startSender(io, sub);
        for (spill.items) |sub| self.startSender(io, sub);
        for (ends[0..ne]) |sub| self.startEnd(sub);
        return more;
    }

    /// Frees topics with no member for longer than `max_age_ms`. Under the mutex.
    fn sweepTopicsLocked(self: *Topics, now_ms: i64, max_age_ms: i64) void {
        var doomed: [16]*Topic = undefined;
        var nd: usize = 0;
        var it = self.topics.valueIterator();
        while (it.next()) |tp| {
            const t = tp.*;
            const since = t.empty_since_ms orelse continue;
            if (t.members.items.len != 0) continue;
            if (now_ms - since < max_age_ms) continue;
            if (nd < doomed.len) {
                doomed[nd] = t;
                nd += 1;
            }
        }
        for (doomed[0..nd]) |t| {
            while (t.ring.list.first) |node| self.store.evict(self.gpa, replay.Entry.fromTopicNode(node));
            _ = self.topics.remove(t.name);
            t.members.deinit(self.gpa);
            self.gpa.free(t.name);
            self.gpa.destroy(t);
        }
    }

    // -- the drain -------------------------------------------------------

    fn onDrain(hook: *dusty.DrainHooks.Hook) void {
        const self: *Topics = @alignCast(@fieldParentPtr("drain_hook", hook));
        self.draining.store(true, .release);
        placement.concurrent(&self.ends, self.io, .{ .executor = 0 }, drainTask, .{self}) catch {};
    }

    /// Starts the drain by hand (tests, and the C ABI's own drain).
    pub fn _drainNow(self: *Topics) void {
        self.draining.store(true, .release);
        self.drainAll();
    }

    fn drainTask(self: *Topics) std.Io.Cancelable!void {
        self.drainAll();
    }

    /// Every subscriber gets a `retry:` from the spread and then its stream
    /// ends, after what is queued (S12).
    fn drainAll(self: *Topics) void {
        const io = self.io;
        var started: std.ArrayList(*Subscriber) = .empty;
        defer started.deinit(self.gpa);
        self.mutex.lockUncancelable(io);
        for (self.execs) |*list| {
            var node = list.subscribers.first;
            while (node) |nd| : (node = nd.next) {
                const sub: *Subscriber = @alignCast(@fieldParentPtr("exec_node", nd));
                if (!sub.accepts()) continue;
                self.queueDrainEnd(sub) catch continue;
                if (sub.claimSender()) {
                    started.append(self.gpa, sub) catch {
                        _ = sub.transition(.sender_idle);
                    };
                }
            }
        }
        self.mutex.unlock(io);
        for (started.items) |sub| self.startSender(io, sub);
    }
};

pub const ServeOptions = struct {
    topics: []const []const u8 = &.{},
    /// Without `Last-Event-ID`: the newest `last` events of each topic first
    /// (merged by sequence). 0: none.
    last: u16 = 0,
    /// Extra response headers (Set-Cookie...), copied before the head goes out.
    headers: []const [2][]const u8 = &.{},
    context: ?*anyopaque = null,
    /// Right after the head is out, before replay: keep the pointer to
    /// join, leave, send or close later. On the request's executor.
    on_open: ?*const fn (sub: *Subscriber) void = null,
    /// Once, when the subscriber ends; the pointer is invalid after it
    /// returns. Must not wait. On the subscriber's executor.
    on_close: ?*const fn (sub: *Subscriber, reason: CloseReason) void = null,
    /// The registry whose drain this hub follows when the request has none
    /// (the C ABI's own).
    on_drain_hooks: ?*dusty.DrainHooks = null,
};

/// One subscriber's stream. Valid from `on_open` until `on_close` returns;
/// its methods are safe from any task of the runtime.
pub const Subscriber = struct {
    context: ?*anyopaque,
    hub: *Topics,
    on_close: ?*const fn (sub: *Subscriber, reason: CloseReason) void,
    version: HttpVersion,
    executor: ?usize,
    /// Spreads the drain's retry over the range.
    index: u32,
    mode: Mode = .unbound,
    queue: fanout.Queue(Payload) = .{},
    /// Its lifecycle, sender included; changed only by `transition`.
    life: Life = .{ .opening = null },
    /// The peer is gone (set from the engine's callback).
    gone: std.atomic.Value(bool) = .init(false),
    /// Its end task (`spawnEnd`), started once.
    end: std.atomic.Value(EndTask) = .init(.opening),
    close_reason: CloseReason = .client_gone,
    sending_since_ms: ?i64 = null,
    last_write_ms: i64,
    /// The topics it is in, each with its position in the topic's
    /// `members`. Under the hub's mutex.
    memberships: std.ArrayList(Membership) = .empty,
    exec_node: std.DoublyLinkedList.Node = .{},
    sender: std.Io.Group = .init,
    task: ?placement.Task = null,
    wake: std.Io.Event = .unset,

    pub const JoinOptions = struct { last: u16 = 0 };

    /// Where its end task is. A subscriber is `opening` from its making
    /// until `arm` has touched it for the last time: the owner's `gone`
    /// can come as soon as `Response._park` has the owner (the peer
    /// leaving while the head goes out or `on_open` runs), and an end
    /// started then would free the subscriber under `arm`.
    ///
    /// Lock-free (the engine's `gone`, senders, the ticker and `arm` move
    /// it from any task), so it is not under the hub's mutex: `endStep` is its
    /// only writer, one CAS over `table`. `*`: the caller starts the end
    /// task; `-`: no change; `!`: never raised there (no change).
    ///
    ///   state   | ask (gone, sender done) | opened (end of arm) | start_failed | tick (wanted, none)
    ///   opening | asked                   | none                | !            | -
    ///   asked   | -                       | started *           | !            | -
    ///   none    | started *               | !                   | !            | started *
    ///   started | -                       | !                   | none         | -
    pub const EndTask = enum(u8) {
        /// Being opened (`serve`, `_attach`): an end asked for waits.
        opening,
        /// Asked for while opening: the end of `arm` starts it.
        asked,
        /// Not asked for (or its start failed: a tick tries again).
        none,
        started,

        /// Every move of the end task is a cell here, not a branch in a caller.
        pub const table = std.EnumArray(EndTask, std.EnumArray(EndEvent, ?EndTask)).init(.{
            .opening = .init(.{ .ask = .asked, .opened = .none, .start_failed = null, .tick = null }),
            .asked = .init(.{ .ask = null, .opened = .started, .start_failed = null, .tick = null }),
            .none = .init(.{ .ask = .started, .opened = null, .start_failed = null, .tick = .started }),
            .started = .init(.{ .ask = null, .opened = null, .start_failed = .none, .tick = null }),
        });
    };

    pub const EndEvent = enum { ask, opened, start_failed, tick };

    /// Moves `end` by `ev`; true when this call moved it to `started` (the
    /// caller starts the end task). Must not wait.
    fn endStep(sub: *Subscriber, ev: EndEvent) bool {
        var cur = sub.end.load(.acquire);
        while (true) {
            const next = EndTask.table.get(cur).get(ev) orelse return false;
            cur = sub.end.cmpxchgWeak(cur, next, .acq_rel, .acquire) orelse return next == .started;
        }
    }

    pub const Membership = struct { topic: *Topics.Topic, index: u32 };

    /// Who writes its stream, and to what. Bound with `armed` under the
    /// hub's mutex and fixed after; nothing reads it before.
    pub const Mode = union(enum) {
        unbound,
        /// The hub's sender task (a parked stream, a test's `Out`).
        hub_sender: Out,
        /// The handler's own task (S3's fallback): woken, never spawned.
        fallback: Out,

        fn out(mode: Mode) Out {
            return switch (mode) {
                .unbound => unreachable,
                .hub_sender, .fallback => |o| o,
            };
        }
    };

    /// Whether a sender is started or running; it alone takes from the queue.
    pub const Sender = enum { idle, running };

    /// Where the subscriber is in its life. Every cell runs under the hub's
    /// mutex (`gone` and `end` are the lock-free facts, outside it). `-`:
    /// refused, `transition` returns false and nothing changes; `!`: no
    /// path raises it there (`unreachable`); e = its End, s = its Sender.
    ///
    ///   state      | armed      | end_queued   | abort_end    | claim        | write_failed | sender_idle  | sender_over | finish
    ///   opening(-) | open(idle) | opening(gr.) | -            | -            | !            | !            | !           | !
    ///   opening(e) | ending(e,i)| -            | opening(ab.) | -            | !            | !            | !           | !
    ///   open(s)    | !          | ending(gr,s) | -            | idle: run    | broken(s)    | open(idle)   | !           | left(-,s)
    ///   ending(e,s)| !          | -            | ending(ab,s) | idle: run    | broken(s)    | ending(e,i)  | over        | left(e,s)
    ///   over       | !          | -            | -            | -            | !            | !            | !           | left(-,idle)
    ///   broken(s)  | !          | -            | -            | -            | !            | broken(idle) | over        | left(-,s)
    ///   left(e,s)  | !          | -            | -            | -            | = (stays)    | left(e,idle) | left(e,idle)| !
    ///
    /// `broken` and `over` forget the End: `close_reason` holds the reason,
    /// and a failed write turns it into `client_gone` anyway. `left` keeps
    /// it: a sender still writing then aborts the stream as before. Every
    /// move is a cell of `step`; add behaviour as a cell, not as a branch in
    /// a caller.
    pub const Life = union(enum) {
        /// Made, the head not out yet (`register` .. `arm`): no sender may
        /// start. The End already queued, if any (a subscribe during the
        /// drain, `close` from `on_open`, a publish past the cap).
        opening: ?End,
        /// Takes events.
        open: Sender,
        /// The end is queued (slow, drain, `close`): it takes no more
        /// events. `abort`: no room for the end, or stuck past `close_after`.
        ending: struct { end: End, sender: Sender },
        /// The end was written, or the stream aborted.
        over,
        /// A write failed.
        broken: Sender,
        /// Out of the hub (`finishSubscriber`); the End it had queued.
        left: struct { end: ?End, sender: Sender },

        pub const End = enum { graceful, abort };
        pub const Tag = std.meta.Tag(Life);

        /// The next life after `ev`, null when `ev` is refused here.
        pub inline fn step(life: Life, ev: LifeEvent) ?Life {
            return switch (life) {
                .opening => |e| switch (ev) {
                    .armed => if (e) |end| .{ .ending = .{ .end = end, .sender = .idle } } else .{ .open = .idle },
                    .end_queued => if (e == null) .{ .opening = .graceful } else null,
                    .abort_end => if (e != null) .{ .opening = .abort } else null,
                    .claim => null,
                    // No sender before the head is out; the end task waits for `arm`.
                    .write_failed, .sender_idle, .sender_over, .finish => unreachable,
                },
                .open => |s| switch (ev) {
                    .end_queued => .{ .ending = .{ .end = .graceful, .sender = s } },
                    .abort_end => null,
                    .claim => if (s == .idle) .{ .open = .running } else null,
                    .write_failed => .{ .broken = s },
                    .sender_idle => .{ .open = .idle },
                    .finish => .{ .left = .{ .end = null, .sender = s } },
                    // Armed once; no end is queued while open.
                    .armed, .sender_over => unreachable,
                },
                .ending => |x| switch (ev) {
                    .end_queued => null,
                    .abort_end => .{ .ending = .{ .end = .abort, .sender = x.sender } },
                    .claim => if (x.sender == .idle) .{ .ending = .{ .end = x.end, .sender = .running } } else null,
                    .write_failed => .{ .broken = x.sender },
                    .sender_idle => .{ .ending = .{ .end = x.end, .sender = .idle } },
                    .sender_over => .over,
                    .finish => .{ .left = .{ .end = x.end, .sender = x.sender } },
                    .armed => unreachable,
                },
                .over => switch (ev) {
                    .end_queued, .abort_end, .claim => null,
                    .finish => .{ .left = .{ .end = null, .sender = .idle } },
                    // Its sender ended with `sender_over`, and none starts again.
                    .armed, .write_failed, .sender_idle, .sender_over => unreachable,
                },
                .broken => |s| switch (ev) {
                    .end_queued, .abort_end, .claim => null,
                    .sender_idle => .{ .broken = .idle },
                    // A canceled write of an aborting stream.
                    .sender_over => .over,
                    .finish => .{ .left = .{ .end = null, .sender = s } },
                    // It writes no more after the failed write.
                    .armed, .write_failed => unreachable,
                },
                .left => |x| switch (ev) {
                    .end_queued, .abort_end, .claim => null,
                    .write_failed => life,
                    .sender_idle, .sender_over => .{ .left = .{ .end = x.end, .sender = .idle } },
                    // It leaves once, after the head is out.
                    .armed, .finish => unreachable,
                },
            };
        }

        /// Its sender, `idle` where none can be.
        pub fn sender(life: Life) Sender {
            return switch (life) {
                .opening, .over => .idle,
                .open, .broken => |s| s,
                .ending => |x| x.sender,
                .left => |x| x.sender,
            };
        }
    };

    /// What moves `life` (the table on `Life`).
    pub const LifeEvent = enum {
        /// The head is out (`arm`).
        armed,
        /// The end is queued: `close`, slow, the drain.
        end_queued,
        /// Its end is to be aborted: no room for it, or stuck.
        abort_end,
        /// A sender is to start (`claimSender`).
        claim,
        /// A write failed (after `abortRequested` was read).
        write_failed,
        /// The sender stopped with the stream still going, or failed to start.
        sender_idle,
        /// The sender wrote the end, or aborted the stream.
        sender_over,
        /// `finishSubscriber`.
        finish,
    };

    /// The only writer of `life`. False: refused, nothing changed.
    inline fn transition(sub: *Subscriber, ev: LifeEvent) bool {
        sub.life = Life.step(sub.life, ev) orelse return false;
        return true;
    }

    /// Neither failed nor left: its sender may write.
    const writable_table = std.EnumArray(Life.Tag, bool).init(.{
        .opening = true,
        .open = true,
        .ending = true,
        .over = true,
        .broken = false,
        .left = false,
    });

    /// The hub's sender is done with it: its end task is wanted.
    const ends_when_over = std.EnumArray(Life.Tag, bool).init(.{
        .opening = false,
        .open = false,
        .ending = false,
        .over = true,
        .broken = true,
        .left = false,
    });

    /// Its queued end is to be aborted. Under the hub's mutex.
    fn abortRequested(sub: *const Subscriber) bool {
        return switch (sub.life) {
            .ending => |x| x.end == .abort,
            .left => |x| x.end == .abort,
            else => false,
        };
    }

    /// Its end task is wanted: the peer is gone, or (served by the hub's
    /// sender, not the handler's own task) a write failed or the end went
    /// out. Under the hub's mutex.
    fn wantsEnd(sub: *const Subscriber) bool {
        if (sub.gone.load(.acquire)) return true;
        if (sub.mode == .fallback) return false;
        return ends_when_over.get(sub.life);
    }

    /// Whether it still takes events (and a `close`): where `step` takes
    /// `end_queued`, so the rule lives in the table once. Under the hub's mutex.
    fn accepts(sub: *const Subscriber) bool {
        return Life.step(sub.life, .end_queued) != null;
    }

    /// Under the hub's mutex.
    fn writable(sub: *const Subscriber) bool {
        return writable_table.get(sub.life);
    }

    /// Marks a sender as started when none runs and the head is out; the
    /// caller then starts it (`startSender`). Under the hub's mutex.
    fn claimSender(sub: *Subscriber) bool {
        return sub.transition(.claim);
    }

    fn execIndex(sub: *const Subscriber, hub: *const Topics) usize {
        const e = sub.executor orelse return 0;
        return e % hub.execs.len;
    }

    /// Joins `topic`; events published after this returns reach the stream.
    pub fn join(sub: *Subscriber, topic: []const u8, opts: JoinOptions) JoinError!void {
        const hub = sub.hub;
        const io = hub.io;
        if (!validTopic(topic)) return error.InvalidTopic;
        var start = false;
        {
            hub.mutex.lockUncancelable(io);
            defer hub.mutex.unlock(io);
            if (!sub.accepts()) return error.Closed;
            hub.joinLocked(sub, topic) catch |err| return err;
            if (opts.last > 0) {
                var only: ?*Topics.Topic = null;
                for (sub.memberships.items) |m| if (std.mem.eql(u8, m.topic.name, topic)) {
                    only = m.topic;
                };
                hub.queueReplayLocked(sub, null, opts.last, only) catch return error.OutOfMemory;
                start = sub.queue.len() > 0 and sub.claimSender();
            }
        }
        if (start) hub.startSender(io, sub);
    }

    /// Leaves `topic`: events published after this returns do not reach
    /// the stream (those already queued still go out).
    pub fn leave(sub: *Subscriber, topic: []const u8) void {
        const hub = sub.hub;
        const io = hub.io;
        hub.mutex.lockUncancelable(io);
        defer hub.mutex.unlock(io);
        var i: usize = 0;
        while (i < sub.memberships.items.len) : (i += 1) {
            const m = sub.memberships.items[i];
            const t = m.topic;
            if (!std.mem.eql(u8, t.name, topic)) continue;
            _ = sub.memberships.swapRemove(i);
            Topics.removeMember(t, sub, m.index);
            if (t.members.items.len == 0) t.empty_since_ms = hub.nowMs();
            break;
        }
    }

    /// One event to this subscriber only: no id, never replayed. `error.Full`
    /// past `max_queued_bytes` (nothing queued; S11).
    pub fn send(sub: *Subscriber, ev: Event) SendError!void {
        const hub = sub.hub;
        const p = hub._encode(ev) catch |err| return switch (err) {
            error.InvalidEventField => error.InvalidEventField,
            else => error.OutOfMemory,
        };
        defer p.release(hub.gpa);
        return sub._sendPayload(p, .capped);
    }

    /// Whether `_sendPayload` refuses past `max_queued_bytes`.
    pub const Admission = enum {
        /// `error.Full` past `max_queued_bytes` of everything queued.
        capped,
        /// Already admitted by the caller's own count of this subscriber's
        /// events (the C ABI's `anole_sse_send`): queued regardless of the
        /// open line, replay and topic events ahead of it, so an event the
        /// caller was told is taken is never dropped.
        admitted,
    };

    /// `send` for a payload already encoded (`Topics._encode`; the caller
    /// keeps its reference).
    pub fn _sendPayload(sub: *Subscriber, p: *Payload, admission: Admission) SendError!void {
        const hub = sub.hub;
        const io = hub.io;
        var launch = false;
        {
            hub.mutex.lockUncancelable(io);
            defer hub.mutex.unlock(io);
            if (!sub.accepts() or sub.gone.load(.acquire)) return error.Closed;
            if (admission == .capped and !sub.queue.admits(p, hub.options.max_queued_bytes)) return error.Full;
            sub.queue.push(hub.gpa, p) catch return error.OutOfMemory;
            p.retain();
            launch = sub.claimSender();
        }
        if (launch) hub.startSender(io, sub);
    }

    /// Ends the stream after what is queued (`on_close` reason `.closed`).
    /// Nothing once it ends anyway: after the end is queued, after a
    /// failed write (`client_gone` follows) and after it left.
    pub fn close(sub: *Subscriber) void {
        const hub = sub.hub;
        const io = hub.io;
        var start = false;
        {
            hub.mutex.lockUncancelable(io);
            defer hub.mutex.unlock(io);
            if (!sub.accepts()) return;
            hub.beginClose(sub, .closed, false);
            start = sub.claimSender();
        }
        if (start) hub.startSender(io, sub);
    }

    pub fn httpVersion(sub: *const Subscriber) HttpVersion {
        return sub.version;
    }
};

/// Route options for `app.sse`.
pub const RouteOptions = struct {
    /// `{name}` is replaced by the route parameter `name` (percent-decoded).
    topics: []const []const u8,
    last: u16 = 0,
};

/// What an `app.sse` route keeps: the hub it serves.
pub const RouteData = struct {
    topics: *Topics,
};

/// The handler body of an `app.sse` route: the topics of `options` with
/// `{name}` replaced by the route's parameters, served from the hub the
/// route was registered with.
pub fn serveRoute(req: *dusty.Request, res: *dusty.Response, comptime options: RouteOptions) !void {
    const info = req.route orelse return error.NotFound;
    const data: *const RouteData = @ptrCast(@alignCast(info.data orelse return error.NotFound));
    var topics: [options.topics.len][]const u8 = undefined;
    inline for (options.topics, 0..) |tmpl, i| topics[i] = try renderTopic(req, tmpl);
    return data.topics.serve(req, res, .{ .topics = &topics, .last = options.last });
}

/// `tmpl` with each `{name}` replaced by the route parameter `name`, in the
/// request's arena.
pub fn renderTopic(req: *dusty.Request, tmpl: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, tmpl, '{') == null) return tmpl;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < tmpl.len) {
        if (tmpl[i] == '{') {
            const close_at = std.mem.indexOfScalarPos(u8, tmpl, i, '}') orelse return error.InvalidTopic;
            const name = tmpl[i + 1 .. close_at];
            const value = (try req.paramDecoded(name)) orelse return error.InvalidTopic;
            try out.appendSlice(req.arena, value);
            i = close_at + 1;
        } else {
            try out.append(req.arena, tmpl[i]);
            i += 1;
        }
    }
    return out.items;
}

/// Whether every `{name}` of the topic templates names a parameter of
/// `path` (comptime, for `app.sse`).
pub fn templatesMatch(path: []const u8, options: RouteOptions) bool {
    for (options.topics) |tmpl| {
        var i: usize = 0;
        while (i < tmpl.len) : (i += 1) {
            if (tmpl[i] != '{') continue;
            const close_at = std.mem.indexOfScalarPos(u8, tmpl, i, '}') orelse return false;
            const name = tmpl[i + 1 .. close_at];
            if (!pathHasParam(path, name)) return false;
            i = close_at;
        }
    }
    return true;
}

fn pathHasParam(path: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len > 1 and (seg[0] == ':' or seg[0] == '*') and std.mem.eql(u8, seg[1..], name)) return true;
    }
    return false;
}

test {
    _ = replay;
    _ = @import("parser.zig");
    _ = @import("topics_test.zig");
    _ = @import("serve_test.zig");
}
