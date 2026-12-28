//! The HTTP/3 server: a QUIC endpoint on one UDP socket (ngtcp2), HTTP/3
//! on each connection (nghttp3), and every request handed to the same
//! router, middleware and `(req, res)` handlers as HTTP/1.1 and HTTP/2,
//! through the core's `Server.dispatch` with a sink-backed `Response`. On
//! Linux a listener has one endpoint per executor, each on a socket of one
//! SO_REUSEPORT group (`Endpoint`, `steer`).
//!
//! Tasks, all placed on the endpoint's executor (`placement .local`):
//!
//!   * the endpoint task: the only reader of the socket. It routes each
//!     packet to its connection by destination connection ID, accepts new
//!     connections (optionally after a Retry), and answers what belongs to
//!     no connection (version negotiation, stateless reset); it passes a
//!     packet for another endpoint's connection on to that endpoint;
//!   * the inbox task: handles what other endpoints pass on;
//!   * the driver task: in rounds, writes the packets of every connection
//!     that has something to send into the endpoint's outbox, runs the
//!     connections' timers (loss detection, ACK delay, idle timeout, the
//!     closing and draining periods) from one timer heap, and sends what
//!     they wrote together (one `sendmmsg` on Linux for every connection's
//!     packets of a round). A connection costs no task of its own;
//!   * one task per request: builds the `Request` and the `Response` and
//!     runs the router. A request for a `no_wait` route that arrives whole
//!     (`RouteOptions.no_wait`) runs without one, right where its last
//!     packet was read, on the endpoint task.
//!
//! ngtcp2 and nghttp3 are not reentrant, so a connection's mutex covers
//! every call into them; under it they only compute. Socket I/O and the
//! handlers run outside it.
//!
//! Request bodies: queued per stream as nghttp3 delivers them, and the
//! stream's flow-control credit is returned as the handler reads.
//! Response bodies: written into a fixed ring per stream that nghttp3
//! reads from without copying, so bytes stay there until the peer has
//! acknowledged them; a handler blocks while the ring is full.
//!
//! Ported from ngtcp2's examples/server.cc and
//! http3_server_proto_codec.cc (MIT, ngtcp2 1.25.0); the request and
//! response plumbing follows the core's HTTP/2 engine
//! (src/http/core/h2/server.zig).
const std = @import("std");
const zio = @import("zio");
const dusty = @import("dusty");
const ngtcp2 = @import("ngtcp2.zig");
const nghttp3 = @import("nghttp3.zig");
const quic_tls = @import("quic_tls.zig");
const dusty_tls = @import("anole_dusty_tls");
const net = @import("net.zig");
const udp_net = @import("../net/udp.zig");
const Udp = udp_net.Udp;
const bridge = @import("bridge.zig");
const webtransport = @import("webtransport.zig");
const early_data = @import("../early_data.zig");
const steer = @import("steer.zig");
const builtin = @import("builtin");
const Addr = net.Addr;
const CidKey = net.CidKey;
const now = net.now;
const wallClock = net.wallClock;

const c = ngtcp2.c;
const h = nghttp3.c;
const placement = dusty.placement;
const gauges = dusty.gauges;

const log = std.log.scoped(.anole_h3);

/// What a request body read can fail with, as the core's engines report it.
const ReadError = @typeInfo(@typeInfo(@typeInfo(@FieldType(dusty.BodySource, "err")).pointer.child).@"fn".return_type.?).optional.child;
const SendError = dusty.Response.SendError;

/// Our connection IDs' length, as ngtcp2's examples use; one byte of them
/// names the endpoint (`steer`).
const scid_len = steer.cid_len;
/// Packets a connection writes at a time (one message, with GSO): 48 of
/// 1200 bytes is a ~56 KiB GSO send, under the kernel's 64 segments and
/// 64 KiB. Only taken when ngtcp2's send quantum (pacing) allows that much.
const burst = 48;
/// What a connection may write at a time at most.
const tx_round = burst * c.NGTCP2_MAX_UDP_PAYLOAD_SIZE;
comptime {
    std.debug.assert(Udp.Outbox.Size.h3.buf_len >= 2 * tx_round and Udp.Outbox.Size.h3.max_msgs >= 2 * burst);
}
/// How long a connection's flush waits at most for the requests a batch
/// of datagrams started (`Conn.holding`), so that their answers and the
/// ACK leave together in as few packets as they fit.
const hold_ns = std.time.ns_per_ms;
/// When the flush stops holding for a batch received at `ts`. A batch
/// that comes while an earlier one's hold is still on keeps that hold's
/// end: batches arriving faster than their requests answer would
/// otherwise push the flush, and the ACKs in it, back without end, past
/// the max_ack_delay we advertise (5 ms; RFC 9000 13.2.1).
fn holdUntil(held: bool, until: u64, ts: u64) u64 {
    return if (held) until else ts + hold_ns;
}

/// A server connection's protocol life: open, the two-step drain (RFC
/// 9114 §5.2) inside it, the closing and draining periods (RFC 9000
/// §10.2), the end. Locked by the connection's mutex; changed only by
/// `Conn.enter`. Every transition is a cell here: add behaviour as a row
/// or a state, not as a branch beside `enter`.
///
/// | from \ event  | drain_notice(due) | drain_final | peer_close(end) | local_close(end) | end    |
/// |---------------|-------------------|-------------|-----------------|------------------|--------|
/// | open          | notice(due)       | -           | draining(end)   | closing(end)     | closed |
/// | notice(due)   | -                 | final       | draining(end)   | closing(end)     | closed |
/// | final         | -                 | -           | draining(end)   | closing(end)     | closed |
/// | closing(end)  | -                 | -           | -               | -                | closed |
/// | draining(end) | -                 | -           | -               | -                | closed |
/// | closed        | -                 | -           | -               | -                | closed |
///
/// "-": no move, no wake, no kick. `due` is when the final GOAWAY goes,
/// `end` when the period's three PTOs are over. `open`, `notice` and
/// `final` are the open phase (`isOpen`): the drain is reachable only
/// from `open`, and a peer or local close in it drops the drain.
/// `(closing, peer_close)` is "-" on purpose: RFC 9000 §10.2.1 only lets
/// a closing endpoint enter draining; it keeps answering with its own
/// CONNECTION_CLOSE. `(closed, end)` moves (to itself): `finish` relies on
/// the wake and the kick it brings for a connection already closed.
const Life = union(enum(u8)) {
    open,
    notice: u64,
    final,
    closing: u64,
    draining: u64,
    closed,

    const Tag = std.meta.Tag(Life);

    const Event = union(enum) {
        drain_notice: u64,
        drain_final,
        peer_close: u64,
        local_close: u64,
        end,
    };

    /// The table above.
    fn next(from: Life, ev: Event) ?Life {
        return switch (ev) {
            .drain_notice => |due| if (from == .open) .{ .notice = due } else null,
            .drain_final => if (from == .notice) .final else null,
            .peer_close => |end| if (from.isOpen()) .{ .draining = end } else null,
            .local_close => |end| if (from.isOpen()) .{ .closing = end } else null,
            .end => .closed,
        };
    }

    /// The open phase, drain included: one compare (the tag order).
    fn isOpen(l: Life) bool {
        return @backingInt(@as(Tag, l)) <= @backingInt(Tag.final);
    }
};

/// Who tells a connection's streams of a move into a period or the end
/// (`Conn.enter`): `enter` itself (`now`), the driver at its next service
/// (`deferred`, `Conn.wake_pending`: the reader saw the peer's close, and
/// what came just before it is still with the tasks it woke), or nobody
/// (`none`: the drain's steps).
const Wake = enum { now, deferred, none };

/// Who holds a server connection: `accept` until it hands it to the
/// driver, the driver until it retires it. Atomic (`Conn.seat`), as
/// `kick` reads it from any thread.
///
/// | from \ event | handoff | retire  | give_up  |
/// |--------------|---------|---------|----------|
/// | accepting    | driven  | -       | given_up |
/// | given_up     | -       | -       | -        |
/// | driven       | -       | retired | -        |
/// | retired      | -       | -       | -        |
///
/// "-": no change (retire in `accepting` and give_up in `driven` never
/// happen: only a driven connection is retired, only an accepting one
/// given up). The values make each question one instruction: bit 1 is
/// "handed over" (kicks queue it, `connections_open` counts it), bit 0
/// "over" (finishing: `service` and `finishAll` leave it alone).
const Seat = enum(u8) {
    accepting = 0,
    given_up = 1,
    driven = 2,
    retired = 3,

    const Event = enum { handoff, retire, give_up };

    /// The table above, state by event: every cell is listed, every change
    /// is a row.
    const table = std.EnumArray(Seat, std.EnumArray(Event, Seat)).init(.{
        .accepting = .init(.{ .handoff = .driven, .retire = .accepting, .give_up = .given_up }),
        .given_up = .init(.{ .handoff = .given_up, .retire = .given_up, .give_up = .given_up }),
        .driven = .init(.{ .handoff = .driven, .retire = .retired, .give_up = .driven }),
        .retired = .init(.{ .handoff = .retired, .retire = .retired, .give_up = .retired }),
    });

    fn next(from: Seat, ev: Event) Seat {
        return table.get(from).get(ev);
    }

    fn handedOver(s: Seat) bool {
        return @backingInt(s) >= @backingInt(Seat.driven);
    }

    fn over(s: Seat) bool {
        return @backingInt(s) & 1 != 0;
    }
};

/// The UDP socket buffers each endpoint asks for, both ways: room for
/// bursts from many connections between two reads (aegon, goose and
/// agensio ask for 4 MiB too). The system caps it (Linux: rmem_max and
/// wmem_max, 208 KiB by default); `init` logs what was granted.
const socket_buffer = 4 << 20;
/// Stateless resets sent per second at most (ngtcp2's examples' figure).
const stateless_reset_burst = 100;
/// How often a busy driver folds its send blocks' leftover into the
/// listener's total (`Endpoint.foldSendMemory`); an idle one folds before
/// it waits. The pools fold every 64 blocks anyway: this keeps the shared
/// line out of every round.
const send_fold_ns = std.time.ns_per_ms;
/// Retries an endpoint remembers (`Endpoint.retried`), and for how long:
/// as long as a Retry's token is good.
const retried_len = 64;
const retried_ttl = 10 * std.time.ns_per_s;

/// A Retry sent for a client's first flight (`Endpoint.retried`).
const Retried = struct {
    /// The client's original destination ID; `at` 0 for an empty slot.
    dcid: net.CidKey = .{ .len = 0, .bytes = @splat(0) },
    remote: std.Io.net.IpAddress = .{ .ip4 = .unspecified(0) },
    at: u64 = 0,
};
/// The versions a connection may end up on, in order of preference
/// (`Options.prefer_v2`): RFC 9368's compatible version negotiation moves
/// a client that started in one to the first of these it also lists.
const versions_v2_first = [_]u32{ c.NGTCP2_PROTO_VER_V2, c.NGTCP2_PROTO_VER_V1 };
const versions_v1_first = [_]u32{ c.NGTCP2_PROTO_VER_V1, c.NGTCP2_PROTO_VER_V2 };

/// The versions in `options`' order of preference.
fn preferredVersions(options: *const Options) []const u32 {
    return if (options.prefer_v2) &versions_v2_first else &versions_v1_first;
}

/// An `Endpoint`'s settings (`anole.h3.EndpointOptions`). A server sets
/// them from `ServerOptions.Http3` and its TLS listener.
pub const Options = struct {
    /// The UDP address to bind.
    address: std.Io.net.IpAddress,
    /// IPV6_V6ONLY on an IPv6 `address`: false takes IPv4 clients too on
    /// the same socket (`::` serving both families), true IPv6 alone,
    /// null the system's default. Ignored for IPv4 and inherited sockets.
    ipv6_only: ?bool = null,
    /// PEM: the certificate chain (leaf first) and its key. Read by
    /// `init` only; a reload passes its own (`Endpoint.loadTls`).
    cert_pem: []const u8,
    key_pem: []const u8,
    /// Requests a client may have open at once on a connection. A request
    /// counts until its stream has ended and its handler has returned, so
    /// requests the client resets do not free room while their handlers
    /// still run. 256 lets a client keep 64 requests in flight with
    /// room for the streams whose answers wait for its ACK: a stream's
    /// credit comes back only once its FIN is acknowledged, so a window as
    /// large as the client's concurrency stalls it for an ACK each round
    /// (ngtcp2-based servers use 1024 to 65535).
    max_streams_bidi: u64 = 256,
    /// Connection and per-stream receive windows.
    max_data: u64 = 16 << 20,
    max_stream_data: u64 = 1 << 20,
    /// What one connection's streams may hold unacknowledged, all together
    /// (each stream has its own cap too). Internal; tests lower it.
    send_budget: usize = conn_budget,
    /// The bytes of send blocks the listener's connections may hold, all
    /// together, before every stream's cap drops to 64 KiB and new
    /// connections are refused (`bridge.SendMemory`). Null: a quarter of
    /// the cgroup's memory.max, else of RAM, at least 64 MiB.
    send_memory: ?usize = null,
    /// How long a connection may sit idle before it is closed.
    idle_timeout: std.Io.Duration = .fromSeconds(30),
    /// How long a new connection may take to complete its handshake before
    /// it is closed; requests held for a 0-RTT handshake end with it.
    /// Zero: no limit (only `idle_timeout`).
    handshake_timeout: std.Io.Duration = .fromSeconds(10),
    /// Validate every client address with a Retry round trip before
    /// keeping state for it (costs one RTT; resists spoofed floods).
    validate_address: bool = false,
    /// How long a drain lets requests finish before closing connections.
    drain_timeout_ms: u32 = 10_000,
    /// Largest request header section: decoded names and values plus 32
    /// bytes a field, as SETTINGS_MAX_FIELD_SECTION_SIZE counts them. A
    /// larger head, or one with more fields than the server's
    /// `request.max_header_count`, is answered 431 and never kept whole.
    max_field_section_size: u64 = 64 * 1024,
    /// Also speak HTTP/0.9 over QUIC (ALPN "hq-interop"), serving the files
    /// under this directory: what the QUIC interop runner's tests use. Only
    /// for interop testing; it bypasses the router and every middleware.
    /// `init` refuses it (`error.HqInteropNotAllowed`) unless the program's
    /// root file declares `pub const anole_hq_interop = true;`.
    hq_interop_root: ?[]const u8 = null,
    /// Move a client that offers QUIC v2 (RFC 9369) beside v1 to v2,
    /// through compatible version negotiation (RFC 9368). False keeps such
    /// a client on v1, unless it starts in v2. Either way both are spoken.
    prefer_v2: bool = true,
    /// Mutual TLS: ask for client certificates and verify them, as the TCP
    /// listener does. Handlers read the certificate with
    /// `Request.peerCertificate`.
    client_auth: ?quic_tls.ClientAuth = null,
    /// UDP sockets, each served by an endpoint on an executor of its own:
    /// on Linux several share `address` through SO_REUSEPORT, and the
    /// kernel steers datagrams among them by connection ID (`Endpoint`).
    /// Elsewhere always one. At most 255.
    sockets: u16 = 1,
    /// The name requests report in `Request.listener.name`: the TCP
    /// listener's whose port this one serves HTTP/3 for.
    listener_name: []const u8 = "",
    /// Serve this UDP socket, opened elsewhere (systemd, or the process
    /// this one replaces), instead of binding `address`.
    fd: ?std.posix.fd_t = null,
    /// Or these: one SO_REUSEPORT group's sockets, in the order they were
    /// bound in (a predecessor passes them so). `sockets` is then their
    /// count. Sockets in another order still work, through the endpoints
    /// passing packets on to each other, only slower.
    fds: []const std.posix.fd_t = &.{},
    /// The key for stateless reset and address validation tokens; random
    /// when null. A process that takes over the socket gets its
    /// predecessor's, so the predecessor's clients accept the stateless
    /// resets it sends them.
    secret: ?[32]u8 = null,
    /// Take 0-RTT from clients that resume a session: their first requests
    /// arrive with the handshake, one round trip sooner. Such a request may
    /// be a replay until the handshake completes, so GET, HEAD and OPTIONS
    /// run at once (with `Early-Data: 1` among their headers) and every
    /// other method waits for the handshake, which a replay never
    /// completes (RFC 8470 §3).
    early_data: bool = false,
    /// Advertise extended CONNECT (RFC 9220), so a client may open a
    /// WebSocket, or another protocol, on a request stream. Such a request
    /// reaches the router as a GET with `Request.protocol` set, as over
    /// HTTP/2.
    enable_connect_protocol: bool = true,
    /// Speak WebTransport (draft-02, what Chrome and Firefox use): its
    /// SETTINGS, HTTP datagrams, and its streams beside the requests.
    /// Sessions reach the router as extended CONNECTs (`:protocol
    /// webtransport`), for `anole.webtransport.accept`. Read when each
    /// connection starts, so it may be turned on after `init`.
    webtransport: bool = false,
    /// WebTransport streams the peer may open beside requests: the
    /// unidirectional ones (the bidirectional ones share
    /// `max_streams_bidi`).
    webtransport_max_streams_uni: u64 = 100,
    /// Requests for routes registered `no_wait` (`RouteOptions`) that
    /// arrive whole (their end, body included, in the packet that brought
    /// their HEADERS) run on the endpoint task right after that packet is
    /// read, rather than on a task each, as HTTP/2 runs them on the
    /// connection's reader. Never a request in 0-RTT, which may have to
    /// wait for the handshake.
    inline_no_wait: bool = true,
};

/// The SETTINGS every connection of an endpoint sends.
fn http3Settings(options: *const Options) nghttp3.Settings {
    var settings: nghttp3.Settings = undefined;
    nghttp3.settingsDefault(&settings);
    // No dynamic table for the client's requests either: it sends
    // literals (Huffman-coded) and static-table references, and no
    // connection keeps a decoder table or blocked-stream state. goose
    // (plod) does the same; aegon and cnetmod take 4096/100. Under A/B
    // against 4096/100 (#100, HA11): the trade is literal decoding for
    // table upkeep, memory and the blocked-stream path.
    settings.qpack_max_dtable_capacity = 0;
    settings.qpack_blocked_streams = 0;
    // Our responses use the static table and literals only: searching the
    // dynamic table for every field of every response was ~8% of a
    // hello-world profile (Bun's, on lsquic's encoder; nghttp3's does the
    // same work), for heads that are a few dozen bytes anyway. Nothing the
    // peer sees changes but the bytes: no encoder stream instructions, no
    // blocked streams on its side. Not advertised, so not part of the
    // 0-RTT context.
    settings.qpack_encoder_max_dtable_capacity = 0;
    settings.max_field_section_size = options.max_field_section_size;
    settings.enable_connect_protocol = @intFromBool(options.enable_connect_protocol or options.webtransport);
    settings.h3_datagram = @intFromBool(options.webtransport);
    return settings;
}

/// The transport parameters `options` decide; a connection adds its
/// connection IDs and tokens.
fn transportParams(options: *const Options) ngtcp2.TransportParams {
    var params: ngtcp2.TransportParams = undefined;
    ngtcp2.transportParamsDefault(&params);
    params.initial_max_stream_data_bidi_local = options.max_stream_data;
    params.initial_max_stream_data_bidi_remote = options.max_stream_data;
    params.initial_max_stream_data_uni = options.max_stream_data;
    params.initial_max_data = options.max_data;
    params.initial_max_streams_bidi = options.max_streams_bidi;
    // The control and QPACK streams, and WebTransport's.
    params.initial_max_streams_uni = 3 + if (options.webtransport) options.webtransport_max_streams_uni else 0;
    // HTTP datagrams (RFC 9297), for WebTransport.
    if (options.webtransport) params.max_datagram_frame_size = 65535;
    params.max_idle_timeout = std.math.lossyCast(u64, options.idle_timeout.toNanoseconds());
    // 5 ms, not RFC 9000's 25: ngtcp2 delays our ACK by
    // min(max_ack_delay, srtt/8), and h2load (like any ngtcp2 client)
    // counts a request done only once its stream closes, which needs our
    // ACK of the request. It also lowers the client's PTO for what it
    // sends us. Kept only if the qlog shows late server ACKs (#100, HA3).
    params.max_ack_delay = 5 * std.time.ns_per_ms;
    return params;
}

/// Room for `earlyDataContext`'s output.
pub const early_context_max = 1 + 256 + 6 * 8;
/// Bumped whenever the layout below changes, so older tickets stop
/// carrying 0-RTT rather than being misread.
const early_context_version = 2;

/// What 0-RTT tickets are tied to (`quic_tls.setEarlyDataContext`): a
/// version byte, ngtcp2's encoding of the transport parameters a client
/// remembers (limits, idle timeout and so on, not the per-connection IDs and
/// tokens), and the SETTINGS values a client may assume (RFC 9114 §7.2.4.2).
/// Any change to either, such as a new `max_streams_bidi`, makes old
/// tickets resume without 0-RTT.
fn earlyDataContext(q: *const c.ngtcp2_conn, settings: nghttp3.Settings, wt: bool, buf: *[early_context_max]u8) ![]const u8 {
    buf[0] = early_context_version;
    const n = c.ngtcp2_conn_encode_0rtt_transport_params2(q, buf[1..].ptr, buf.len - 1 - 6 * 8);
    if (n < 0) return error.QuicSetupFailed;
    var len: usize = 1 + @as(usize, @intCast(n));
    for ([_]u64{
        settings.max_field_section_size,
        settings.qpack_max_dtable_capacity,
        settings.qpack_blocked_streams,
        settings.enable_connect_protocol,
        settings.h3_datagram,
        // SETTINGS_ENABLE_WEBTRANSPORT, sent beside nghttp3's.
        @intFromBool(wt),
    }) |v| {
        std.mem.writeInt(u64, buf[len..][0..8], v, .little);
        len += 8;
    }
    return buf[0..len];
}

/// Packets waiting in an endpoint's inbox at most (`Endpoint.forward`);
/// more are dropped, which QUIC takes as loss.
const inbox_len = 256;

/// What one connection's streams hold unacknowledged, all together.
pub const conn_budget = 4 << 20;
/// A message stream's own cap (extended CONNECT: WebSocket over HTTP/3,
/// the WebTransport CONNECT; and gRPC or Connect streaming calls), which
/// carry messages and are latency-sensitive: fixed, so a send returns
/// once buffered up to it. An ordinary response's follows its path
/// (`bridge.pathCap`).
const message_cap = 1 << 20;

/// One endpoint's counters. Several endpoints serve one listener on Linux
/// (`Options.sockets`); these show how the kernel's steering does.
pub const Stats = struct {
    /// Packets this endpoint handled: from its own socket, and passed on to
    /// it by another endpoint (`forwarded_in`).
    packets: std.atomic.Value(u64) = .init(0),
    /// Of those, the ones another endpoint's socket received.
    forwarded_in: std.atomic.Value(u64) = .init(0),
    /// Packets this endpoint's socket received for another endpoint's
    /// connection, and passed on to it.
    forwarded_out: std.atomic.Value(u64) = .init(0),
    /// Packets for another endpoint dropped: its inbox was full, or it had
    /// stopped.
    dropped: std.atomic.Value(u64) = .init(0),
    /// Connections accepted.
    accepted: std.atomic.Value(u64) = .init(0),
    /// Connections accepted and not yet freed (a gauge; the console's /h3).
    connections_open: std.atomic.Value(u64) = .init(0),
    /// Retry packets sent: to validate an address (`validate_address`),
    /// for a ClientHello whose start was missing, and again to a client
    /// that has not yet acted on one (`Endpoint.retried`).
    retries: std.atomic.Value(u64) = .init(0),
    /// Packets handled on another thread than the endpoint's own: always
    /// zero; counted in test builds only.
    foreign: std.atomic.Value(u64) = .init(0),
    /// Datagrams the connections sent, and the outbox sends they went
    /// out in (each a `sendmmsg` per 32 messages on Linux, a `sendmsg`
    /// per message elsewhere): how well the endpoint batches.
    datagrams_out: std.atomic.Value(u64) = .init(0),
    tx_flushes: std.atomic.Value(u64) = .init(0),
    /// Requests for `no_wait` routes run inline, without a task
    /// (`Options.inline_no_wait`).
    served_inline: std.atomic.Value(u64) = .init(0),
    /// Requests given to a handler: a task spawned for them, or run
    /// inline (`served_inline`). Not those rejected for want of a task
    /// or reset before an inline run.
    requests: std.atomic.Value(u64) = .init(0),
    /// Times a connection armed QUIC keep-alive (a request opened on an
    /// idle connection).
    keep_alive_arms: std.atomic.Value(u64) = .init(0),
    /// The endpoint's 4 KiB send and receive blocks: handed out (a pooled
    /// request stream keeps one), and kept for reuse
    /// (`Endpoint.sampleStats` fills them in).
    blocks_live: std.atomic.Value(u64) = .init(0),
    blocks_pooled: std.atomic.Value(u64) = .init(0),
    /// New connections refused (CONNECTION_REFUSED) while the listener's
    /// send memory was past its limit.
    refused_memory: std.atomic.Value(u64) = .init(0),
};

/// The send-memory limit when `Options.send_memory` is null: a quarter of
/// the cgroup's limit or of RAM, whichever is lower, at least 64 MiB; 1 GiB
/// when neither can be read (`cgroup.memoryQuarter`).
pub const autoSendMemory = dusty.cgroup.memoryQuarter;

/// One HTTP/3 listener, serving `server`'s router: one endpoint per UDP
/// socket. On Linux a listener may have several (`Options.sockets`), each
/// bound to the same address with SO_REUSEPORT and served by an endpoint on
/// an executor of its own, so HTTP/3 uses every core as TCP does. The
/// kernel steers each datagram to the socket whose endpoint owns its
/// connection, by a byte of the connection ID (`steer`); a datagram that
/// lands on another endpoint's socket all the same is passed on to the
/// owner's inbox and handled there, never where it landed. `init` returns
/// the first endpoint, which owns the others: `run`, `deinit`, `handOver`,
/// `loadTls`, `useTls` and `address` act on the whole listener through it.
pub fn Endpoint(comptime Ctx: type) type {
    return struct {
        const Self = @This();
        const HttpServer = dusty.Server(Ctx);

        gpa: std.mem.Allocator,
        io: std.Io,
        http: *HttpServer,
        /// A copy per endpoint of the listener's options. They must stay
        /// the same on every endpoint: a client resumes on whichever one
        /// the kernel picks, and its 0-RTT is refused where the SETTINGS or
        /// limits differ. Change them through the listener (as
        /// `enableWebTransport` does), never on one endpoint.
        options: Options,
        udp: Udp,
        local: Addr,
        /// This endpoint's place among the listener's: its socket's index in
        /// the reuseport group (the order they were bound in), the executor
        /// it runs on (modulo their count), and the byte its connection IDs
        /// carry when there are several.
        index: u8,
        /// What the listener's endpoints share.
        shared: *Shared,
        /// Keys stateless reset tokens and address validation tokens: the
        /// same in every endpoint of the listener.
        secret: [32]u8,
        /// The connection IDs in use, ours and the clients' first ones: this
        /// endpoint's connections only.
        map_mutex: std.Io.Mutex = .init,
        conns: std.AutoHashMapUnmanaged(CidKey, *Conn) = .empty,
        /// The connections the driver is to service in its next round
        /// (`queue`): a stack any task pushes to, which the driver takes
        /// whole.
        dirty: std.atomic.Value(?*Conn) = .init(null),
        /// Bumped to wake the driver.
        drive_gen: std.atomic.Value(u32) = .init(0),
        /// Every connection the driver owns, by when it next needs the
        /// driver (`Conn.timer_at`): a binary heap that only the driver
        /// touches.
        timers: std.ArrayList(*Conn) = .empty,
        /// Connections that closed with request tasks still running, each
        /// waiting for them in a task of its own (`retire`).
        finishers: std.Io.Group = .init,
        /// Tests only: the next accepted connection fails after its first
        /// packet was read, as when its IDs cannot be registered.
        test_fail_accept: if (builtin.is_test) bool else void = if (builtin.is_test) false else {},
        /// Tests only: new connections given up with request tasks
        /// already running.
        test_given_up_with_tasks: if (builtin.is_test) std.atomic.Value(u32) else void = if (builtin.is_test) .init(0) else {},
        draining: bool = false,
        /// `Shared.send_memory.entries` when this endpoint last looked
        /// (`foldSendMemory`).
        send_entries_seen: u64 = 0,
        /// When it last folded (`foldSendMemory`).
        send_fold_at: u64 = 0,
        /// Stateless resets left in the current second.
        reset_budget: u32 = 0,
        reset_window: u64 = 0,
        /// The latest Retries sent because a client's first Initial
        /// arrived without the start of its ClientHello (ngtcp2 then wants
        /// a Retry rather than keep the rest unvalidated): until the client
        /// acts on the Retry, it may resend its whole ClientHello without a
        /// token, which would otherwise start a second connection beside
        /// the one the Retry leads to (neqo, whose ClientHello leads with
        /// a later piece, in the runner's handshakecorruption case). Such
        /// an Initial gets a Retry again. A ring: under a flood, older
        /// entries are overwritten, and their clients merely get the
        /// second connection. Only the endpoint task touches it.
        retried: [retried_len]Retried = @splat(.{}),
        retried_next: usize = 0,
        /// The listener requests report (address, `secure`).
        listener: dusty.Listener,
        /// Requests that came in 0-RTT: run before the handshake completed
        /// (GET, HEAD, OPTIONS), and held until it had (the rest).
        early_served: std.atomic.Value(u64) = .init(0),
        early_held: std.atomic.Value(u64) = .init(0),
        /// Packets other endpoints' sockets received for this one's
        /// connections, handled by a task of this endpoint's.
        inbox: std.Io.Queue(*Forwarded),
        inbox_buf: [inbox_len]*Forwarded = undefined,
        /// What the socket is read into.
        rx: []u8,
        /// What the connections have written and not yet sent: they fill
        /// one outbox (`tx_fill`) while the other is being sent.
        /// `tx_lock` covers the filling one, and is never held across a
        /// yield; `tx_send` lets one task at a time send.
        tx: [2]Udp.Outbox,
        tx_fill: u1 = 0,
        tx_lock: std.atomic.Mutex = .unlocked,
        tx_send: std.Io.Mutex = .init,
        stats: Stats = .{},
        /// Request streams kept for the next ones, with their arenas and
        /// small response rings (`Stream.create`, `Stream.free`). Every
        /// connection's tasks run on the endpoint's executor, so the lock
        /// is never contended there; it only keeps other `Io`s safe.
        pool_lock: std.atomic.Mutex = .unlocked,
        pool: std.ArrayList(*Stream) = .empty,
        /// Free 4 KiB blocks for the streams' send and receive queues.
        blocks: bridge.BlockPool,
        /// The thread serving the endpoint, in test builds (`Stats.foreign`).
        thread: ?std.Thread.Id = null,

        /// What a listener's endpoints share; the first endpoint owns it.
        const Shared = struct {
            /// In socket order: `endpoints[i].index == i`.
            endpoints: []*Self,
            /// What new connections handshake with, on every endpoint, so a
            /// session ticket from one resumes (with 0-RTT) on any other;
            /// `useTls` replaces it, so it is read under `tls_lock`
            /// (`newTlsSession`).
            tls: quic_tls.Context,
            tls_lock: std.atomic.Mutex = .unlocked,
            /// The sockets go to another process: close every connection at
            /// once and stop reading (see `handOver`).
            hand_over: std.atomic.Value(bool) = .init(false),
            /// The kernel steers each datagram to its connection's
            /// endpoint (`steer.attach` took): false with one socket, or
            /// where the program could not be attached.
            steering: bool = false,
            /// The send blocks every endpoint's connections hold, and the
            /// pressure past its limit (#172).
            send_memory: bridge.SendMemory,
        };

        /// A datagram passed from the endpoint whose socket received it to
        /// the one that owns its connection.
        const Forwarded = struct {
            from: std.Io.net.IpAddress,
            local: ?std.Io.net.IpAddress,
            ecn: u8,
            data: []u8,
        };

        /// The listener: its endpoints, their sockets bound (or adopted) in
        /// order, and the steering program on them. Returns the first.
        pub fn init(gpa: std.mem.Allocator, io: std.Io, http: *HttpServer, options: Options) !*Self {
            if (options.hq_interop_root != null and !hq_interop_allowed) return error.HqInteropNotAllowed;
            const inherited: []const std.posix.fd_t = if (options.fd) |*fd| fd[0..1] else options.fds;
            const count: usize = if (inherited.len > 0)
                inherited.len
            else if (builtin.os.tag == .linux) options.sockets else 1;
            if (count == 0 or count > steer.max_sockets) return error.InvalidSocketCount;

            const send_limit = try sendMemoryLimit(io, options.send_memory);
            const shared = try gpa.create(Shared);
            errdefer gpa.destroy(shared);
            shared.* = .{ .endpoints = try gpa.alloc(*Self, count), .tls = undefined, .send_memory = .init(send_limit) };
            errdefer gpa.free(shared.endpoints);
            shared.tls = try newTlsContext(options);
            errdefer shared.tls.deinit();
            var secret: [32]u8 = undefined;
            if (options.secret) |s| secret = s else io.random(&secret);

            // Several sockets share the port: none but ours may be on it
            // already. An inherited group is ours.
            if (inherited.len == 0 and count > 1) try udp_net.checkUdpAddressFree(options.address, options.ipv6_only);
            // Only an IPv6 socket takes IPV6_V6ONLY (zio refuses it on IPv4).
            const ipv6_only: ?bool = if (options.address == .ip6) options.ipv6_only else null;
            var made: usize = 0;
            errdefer for (shared.endpoints[0..made]) |ep| ep.deinitOne();
            var bind_to = options.address;
            for (0..count) |i| {
                const socket = if (inherited.len > 0)
                    try adoptSocket(io, inherited[i], options.address)
                else if (count == 1)
                    try bind_to.bind(io, .{ .mode = .dgram, .protocol = .udp, .ip6_only = ipv6_only })
                else
                    try bindMember(io, bind_to, ipv6_only);
                shared.endpoints[i] = initOne(gpa, io, http, options, socket, @intCast(i), shared, secret) catch |err| {
                    socket.close(io);
                    return err;
                };
                made += 1;
                // The port the first got, when 0 was asked for.
                bind_to = socket.address;
            }
            // The group numbers its sockets in bind order, as we did, so
            // the program's index is the endpoint's. Inherited sockets keep
            // the order their first owner bound them in.
            {
                const u = &shared.endpoints[0].udp;
                log.info("HTTP/3: UDP socket buffers {d} KiB receive, {d} KiB send as the system reports them (asked {d} KiB each; Linux caps them at net.core.rmem_max/wmem_max and reports twice what it grants)", .{ u.rcvbuf / 1024, u.sndbuf / 1024, socket_buffer / 1024 });
            }
            if (count > 1) {
                if (steer.attach(shared.endpoints[0].udp.socket.handle, @intCast(count))) {
                    shared.steering = true;
                    log.info("HTTP/3: connection-ID steering attached on {d} sockets", .{count});
                } else |_| log.warn("HTTP/3: no connection-ID steering (classic BPF on SO_REUSEPORT needs Linux 4.5+); the {d} endpoints pass packets on to each other instead", .{count});
            }
            net.rand_io = io;
            return shared.endpoints[0];
        }

        /// `Options.send_memory`, or the automatic limit, in bytes; logged.
        fn sendMemoryLimit(io: std.Io, set: ?usize) std.Io.Cancelable!u64 {
            if (set) |n| {
                log.info("HTTP/3: send memory limit {d} KiB (set)", .{n / 1024});
                return n;
            }
            const cgroup_max = try dusty.cgroup.memoryLimit(io);
            const ram = std.process.totalSystemMemory() catch null;
            const limit = autoSendMemory(cgroup_max, ram);
            const of = if (cgroup_max != null and (ram == null or cgroup_max.? <= ram.?)) "the cgroup's memory.max" else if (ram != null) "RAM" else "neither could be read: 1 GiB";
            log.info("HTTP/3: send memory limit {d} MiB (a quarter of {s}, at least 64 MiB)", .{ limit >> 20, of });
            return limit;
        }

        /// One more socket of the group, SO_REUSEPORT, as zio wants it.
        fn bindMember(io: std.Io, at: std.Io.net.IpAddress, ipv6_only: ?bool) !std.Io.net.Socket {
            // One socket per listener there (`init`).
            if (comptime builtin.os.tag == .windows) unreachable;
            const fd = try udp_net.bindReusePort(at, ipv6_only);
            return adoptSocket(io, fd, at) catch |err| {
                _ = std.c.close(fd);
                return err;
            };
        }

        fn initOne(gpa: std.mem.Allocator, io: std.Io, http: *HttpServer, options: Options, socket: std.Io.net.Socket, index: u8, shared: *Shared, secret: [32]u8) !*Self {
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            var tx0: Udp.Outbox = try .init(gpa, .h3);
            errdefer tx0.deinit(gpa);
            var tx1: Udp.Outbox = try .init(gpa, .h3);
            errdefer tx1.deinit(gpa);
            self.* = .{
                .gpa = gpa,
                .io = io,
                .http = http,
                .options = options,
                .udp = .init(socket, .{ .rcvbuf = socket_buffer, .sndbuf = socket_buffer }),
                .local = .from(socket.address),
                .index = index,
                .shared = shared,
                .secret = secret,
                .listener = .{ .address = .{ .ip = socket.address }, .name = options.listener_name },
                .inbox = undefined,
                .rx = try gpa.alloc(u8, Udp.batch_buffer_len),
                .tx = .{ tx0, tx1 },
                .blocks = .initAdaptive(gpa, block_floor),
            };
            self.blocks.send = &shared.send_memory;
            self.inbox = .init(&self.inbox_buf);
            return self;
        }

        /// Wraps a UDP socket this process did not open. Under zio, which
        /// drives its own sockets non-blocking, it is made so too.
        fn adoptSocket(io: std.Io, fd: std.posix.fd_t, configured: std.Io.net.IpAddress) !std.Io.net.Socket {
            // Inherited sockets come from hand-off, which is Unix only.
            if (comptime builtin.os.tag == .windows) return error.InheritedSocketUnsupported;
            const sc = std.c;
            var kind: c_int = 0;
            var kind_len: std.posix.socklen_t = @sizeOf(c_int);
            if (sc.getsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.TYPE, @ptrCast(&kind), &kind_len) != 0 or
                kind != std.posix.SOCK.DGRAM) return error.InheritedSocketNotDatagram;
            if (placement.executorCount(io) != null) {
                const flags = sc.fcntl(fd, sc.F.GETFL, @as(c_int, 0));
                if (flags < 0) return error.InvalidInheritedSocket;
                _ = sc.fcntl(fd, sc.F.SETFL, flags | @as(c_int, 1 << @bitOffsetOf(std.posix.O, "NONBLOCK")));
            }
            var storage: std.Io.Threaded.PosixAddress = undefined;
            var len: std.posix.socklen_t = @sizeOf(std.Io.Threaded.PosixAddress);
            const bound: std.Io.net.IpAddress = if (sc.getsockname(fd, &storage.any, &len) == 0 and
                (storage.any.family == std.posix.AF.INET or storage.any.family == std.posix.AF.INET6))
                std.Io.Threaded.addressFromPosix(&storage)
            else
                configured;
            return .{ .handle = fd, .address = bound };
        }

        /// For a restart that passes the sockets to a new process: when
        /// `run` is canceled next, every connection gets a final GOAWAY and
        /// a CONNECTION_CLOSE at once, and the endpoints stop reading, so
        /// every datagram goes to the new process. Requests in flight are
        /// cut. Safe from any task or thread.
        pub fn handOver(self: *Self) void {
            self.shared.hand_over.store(true, .release);
        }

        /// The whole listener; on the first endpoint, once `run` is over.
        pub fn deinit(self: *Self) void {
            const shared = self.shared;
            const gpa = self.gpa;
            for (shared.endpoints) |ep| ep.deinitOne();
            // Every pool gave its send blocks back and folded them.
            if (builtin.is_test) std.debug.assert(shared.send_memory.total.load(.monotonic) == 0);
            shared.tls.deinit();
            gpa.free(shared.endpoints);
            gpa.destroy(shared);
        }

        fn deinitOne(self: *Self) void {
            self.udp.socket.close(self.io);
            self.conns.deinit(self.gpa);
            self.timers.deinit(self.gpa);
            // What other endpoints passed on after this one stopped.
            var left: [1]*Forwarded = undefined;
            while ((self.inbox.getUncancelable(self.io, &left, 0) catch 0) == 1) self.freeForwarded(left[0]);
            self.gpa.free(self.rx);
            for (&self.tx) |*o| o.deinit(self.gpa);
            for (self.pool.items) |s| s.destroy(self.gpa, &self.blocks);
            self.pool.deinit(self.gpa);
            self.blocks.deinit();
            self.gpa.destroy(self);
        }

        /// Streams kept at most per endpoint.
        const pool_max = 64;

        /// The free send and receive blocks an idle endpoint keeps at the
        /// least (128 KiB); it keeps as many as its pooled streams still
        /// hold if that is more (up to `pool_max`), and under load the last
        /// window's peak, so a floor only sizes the first burst after an
        /// idle spell. It was 256 (1 MiB), held by every endpoint (one per
        /// executor) once a burst had filled it (#78).
        const block_floor = 32;

        /// Copies the block pool's counts into `stats`.
        pub fn sampleStats(self: *Self) void {
            self.stats.blocks_live.store(self.blocks.liveCount(), .monotonic);
            self.stats.blocks_pooled.store(self.blocks.pooled(), .monotonic);
        }

        fn takeStream(self: *Self) ?*Stream {
            while (!self.pool_lock.tryLock()) std.atomic.spinLoopHint();
            defer self.pool_lock.unlock();
            return self.pool.pop();
        }

        /// Keeps `s` for reuse; false when the pool is full.
        fn keepStream(self: *Self, s: *Stream) bool {
            while (!self.pool_lock.tryLock()) std.atomic.spinLoopHint();
            defer self.pool_lock.unlock();
            if (self.pool.items.len >= pool_max) return false;
            self.pool.append(self.gpa, s) catch return false;
            return true;
        }

        /// The listener's endpoints, in socket order (`sockets` of them):
        /// their sockets, to hand to a successor, and their `stats`.
        pub fn endpoints(self: *const Self) []const *Self {
            return self.shared.endpoints;
        }

        /// The listener's send memory (`Shared.send_memory`).
        pub fn sendMemory(self: *const Self) *bridge.SendMemory {
            return &self.shared.send_memory;
        }

        /// Whether the kernel steers the listener's datagrams by
        /// connection ID (`Shared.steering`).
        pub fn steering(self: *const Self) bool {
            return self.shared.steering;
        }

        /// The TLS context for `options`, with session ticket keys of its
        /// own (see `useTls`).
        fn newTlsContext(options: Options) !quic_tls.Context {
            var tls = try quic_tls.Context.init(.{
                .cert_pem = options.cert_pem,
                .key_pem = options.key_pem,
                .hq_interop = hq_interop_allowed and options.hq_interop_root != null,
                .client_auth = options.client_auth,
                .early_data = options.early_data,
            });
            errdefer tls.deinit();
            try dusty_tls.installTicketKeys(tls.ctx);
            return tls;
        }

        /// A certificate reload, first step: the TLS context for a new
        /// certificate and key (PEM) and client CAs, the rest as before.
        /// Nothing changes until `useTls`; `deinit` it to drop it.
        pub fn loadTls(self: *const Self, cert_pem: []const u8, key_pem: []const u8, client_auth: ?quic_tls.ClientAuth) !quic_tls.Context {
            var options = self.options;
            options.cert_pem = cert_pem;
            options.key_pem = key_pem;
            options.client_auth = client_auth;
            return newTlsContext(options);
        }

        /// Turns WebTransport on for every endpoint of the listener, for
        /// connections that start from now on.
        pub fn enableWebTransport(self: *Self) void {
            for (self.shared.endpoints) |e| e.options.webtransport = true;
        }

        /// A certificate reload, second step: connections that start from
        /// now on, on every endpoint of the listener, handshake with `tls`,
        /// which takes over the session ticket keys, so tickets issued
        /// before still resume, unless the client CAs or mode changed:
        /// those sessions must not outlive the policy that verified them. Connections already open keep the context
        /// they started with (each `SSL` holds a reference to it). Safe from
        /// any task or thread.
        pub fn useTls(self: *Self, tls: quic_tls.Context) void {
            const shared = self.shared;
            lockTls(shared);
            if (tls.sameClientAuth(&shared.tls)) dusty_tls.carryTicketKeys(tls.ctx, shared.tls.ctx);
            var old = shared.tls;
            shared.tls = tls;
            shared.tls_lock.unlock();
            old.deinit();
        }

        fn lockTls(shared: *Shared) void {
            while (!shared.tls_lock.tryLock()) std.atomic.spinLoopHint();
        }

        /// A server `SSL` for a new connection, from the context in place.
        fn newTlsSession(self: *Self, conn_ref: *c.ngtcp2_crypto_conn_ref) !*c.SSL {
            const shared = self.shared;
            lockTls(shared);
            var tls = shared.tls;
            // A reference of our own, so a reload cannot free it between
            // here and `SSL_new`, which takes the `SSL`'s.
            _ = c.SSL_CTX_up_ref(tls.ctx);
            shared.tls_lock.unlock();
            defer tls.deinit();
            return tls.newSession(conn_ref);
        }

        /// A connection ID of ours, new: random, and with several endpoints
        /// this one's index in the byte the kernel steers by (`steer`).
        fn newCid(self: *const Self, bytes: []u8) void {
            self.io.random(bytes);
            if (self.shared.endpoints.len > 1 and bytes.len > steer.index_byte) bytes[steer.index_byte] = self.index;
        }

        /// The bound address (the real port when 0 was asked for); the
        /// same for every endpoint of the listener.
        pub fn address(self: *const Self) std.Io.net.IpAddress {
            return self.udp.socket.address;
        }

        /// Serves until canceled, then drains: every connection gets a
        /// GOAWAY, requests in flight finish (within `drain_timeout_ms`),
        /// and the connections close. Every endpoint of the listener, each
        /// on its executor; call it on the first.
        pub fn run(self: *Self) !void {
            const io = self.io;
            var group: std.Io.Group = .init;
            for (self.shared.endpoints) |ep| placement.concurrent(&group, io, .{ .executor = ep.index }, serve, .{ep}) catch |err| {
                group.cancel(io);
                return err;
            };
            // Canceled: the endpoints have drained by the time it returns.
            group.await(io) catch io.recancel();
        }

        /// One endpoint, on its executor: reads its socket, with its inbox
        /// and its driver in tasks beside it.
        fn serve(self: *Self) std.Io.Cancelable!void {
            const io = self.io;
            if (builtin.is_test) self.thread = std.Thread.getCurrentId();
            var reader: std.Io.Group = .init;
            // Without the task, packets passed on to it are dropped.
            placement.concurrent(&reader, io, .local, readInbox, .{self}) catch self.inbox.close(io);
            placement.concurrent(&reader, io, .local, drive, .{self}) catch |err| {
                log.err("HTTP/3: no task to drive the connections of {f}: {t}", .{ self.address(), err });
                self.inbox.close(io);
                reader.cancel(io);
                return;
            };
            var batch: Udp.Batch = .{};
            while (true) {
                const n = self.udp.receiveBatch(io, self.rx, &batch, .none) catch |err| switch (err) {
                    error.Canceled => break,
                    else => {
                        log.debug("receive: {t}", .{err});
                        continue;
                    },
                };
                // One clock read for the batch: it came in at once.
                const ts = now(io);
                for (0..n) |i| {
                    var dg = batch.datagram(&self.udp, i);
                    self.onDatagram(&dg, ts);
                }
            }
            self.shutdown(&batch.controls[0]);
            self.inbox.close(io);
            // The driver closes and frees whatever connections are left.
            reader.cancel(io);
            // What the connections wrote last (their CONNECTION_CLOSEs on
            // a hand-over, say).
            self.txFlush();
        }

        // -- Packets out -----------------------------------------------------

        fn lockTx(self: *Self) void {
            while (!self.tx_lock.tryLock()) std.atomic.spinLoopHint();
        }

        /// The outbox to write a connection's packets into, locked, with
        /// room for `tx_round`; null when it has none (send it, then try
        /// again).
        fn txReserve(self: *Self) ?*Udp.Outbox {
            self.lockTx();
            const o = &self.tx[self.tx_fill];
            if (o.fits(tx_round, burst)) return o;
            self.tx_lock.unlock();
            return null;
        }

        /// Sends whatever the connections have written. Never with a
        /// connection's lock held: it may wait for the socket.
        fn txFlush(self: *Self) void {
            const io = self.io;
            self.tx_send.lockUncancelable(io);
            defer self.tx_send.unlock(io);
            self.lockTx();
            const o = &self.tx[self.tx_fill];
            if (o.count == 0) {
                self.tx_lock.unlock();
                return;
            }
            self.tx_fill +%= 1;
            self.tx_lock.unlock();
            _ = self.stats.datagrams_out.fetchAdd(o.datagrams, .monotonic);
            _ = self.stats.tx_flushes.fetchAdd(1, .monotonic);
            self.udp.sendOutbox(io, o);
        }

        // -- The driver ------------------------------------------------------

        /// The driver: in rounds, services every connection kicked since
        /// the last round (`queue`) and every one whose timer is due, then
        /// sends what they wrote, together. Between rounds it waits for a
        /// kick or the earliest timer. When canceled, closes and frees the
        /// connections left.
        fn drive(self: *Self) std.Io.Cancelable!void {
            const io = self.io;
            const on_zio = placement.executorCount(io) != null;
            defer self.finishAll();
            while (true) {
                const gen = self.drive_gen.load(.acquire);
                if (self.dirty.load(.acquire) == null) {
                    const t = now(io);
                    // The block pool's trim is due too, while it has
                    // free blocks to give back.
                    const next = @min(self.nextTimer(), self.blocks.trimAt());
                    if (next > t) {
                        // Whatever the send blocks moved since the last
                        // fold, before going quiet.
                        self.foldSendMemory(t);
                        const wait: std.Io.Timeout = if (next == std.math.maxInt(u64)) .none else .{ .duration = .{
                            .raw = .fromNanoseconds(@intCast(next - t)),
                            .clock = .awake,
                        } };
                        try io.futexWaitTimeout(u32, &self.drive_gen.raw, gen, wait);
                        continue;
                    }
                }
                // Let the tasks already queued on this executor run first:
                // a batch of datagrams starts many requests, and their
                // responses then go out together, in as few packets and
                // sends as they fit, instead of one flush for the first
                // response and more for the rest.
                if (on_zio) try zio.yield();
                self.round();
                self.txFlush();
            }
        }

        /// One round: the kicked connections, in the order they were
        /// kicked, then the ones whose timer is due.
        fn round(self: *Self) void {
            var list = takeDirty(self);
            while (list) |conn| {
                // Read before the flag goes: a kick from here on pushes
                // the connection again, over `next_dirty`.
                list = conn.next_dirty;
                conn.queued.store(false, .release);
                conn.service();
                conn.unref();
            }
            // Servicing a connection moves its timer past the clock reading
            // it took, which is no earlier than `t`.
            const t = now(self.io);
            while (self.timers.items.len > 0 and self.timers.items[0].timer_at <= t) self.timers.items[0].service();
            self.blocks.trim(t);
            if (t -% self.send_fold_at >= send_fold_ns) self.foldSendMemory(t);
        }

        /// Publishes what this endpoint's send blocks moved, and checks the
        /// total, so a pressure flag a reader cleared on a stale total is
        /// set again within `send_fold_ns` (or before the driver waits).
        /// Warns of pressure once per 10 s.
        fn foldSendMemory(self: *Self, t: u64) void {
            const m = &self.shared.send_memory;
            self.send_fold_at = t;
            self.blocks.foldSend();
            m.check(m.total.load(.monotonic));
            const entries = m.entries.load(.monotonic);
            if (entries == self.send_entries_seen) return;
            self.send_entries_seen = entries;
            const last = m.warned_at.load(.monotonic);
            if (last != 0 and t -% last < 10 * std.time.ns_per_s) return;
            if (m.warned_at.cmpxchgStrong(last, @max(t, 1), .monotonic, .monotonic) != null) return;
            log.warn("HTTP/3 send memory past its limit ({d} MiB): stream caps at 64 KiB, new connections refused until it is under 7/8 of it", .{@as(u64, @intCast(m.limit.load(.monotonic))) * bridge.block_size >> 20});
        }

        /// Has the driver service `conn` in its next round, waking it if it
        /// waits. Safe from any task or thread; never waits.
        fn queue(self: *Self, conn: *Conn) void {
            if (conn.queued.swap(true, .acq_rel)) return;
            // The list's reference, until the round that services it.
            conn.ref();
            var head = self.dirty.load(.monotonic);
            while (true) {
                conn.next_dirty = head;
                head = self.dirty.cmpxchgWeak(head, conn, .release, .monotonic) orelse break;
            }
            // The list was empty: the driver may be waiting.
            if (head == null) {
                _ = self.drive_gen.fetchAdd(1, .release);
                self.io.futexWake(u32, &self.drive_gen.raw, 1);
            }
        }

        /// The kicked connections, oldest first.
        fn takeDirty(self: *Self) ?*Conn {
            var stack = self.dirty.swap(null, .acquire);
            var list: ?*Conn = null;
            while (stack) |conn| {
                stack = conn.next_dirty;
                conn.next_dirty = list;
                list = conn;
            }
            return list;
        }

        /// When the earliest timer is due; never when there is none.
        fn nextTimer(self: *const Self) u64 {
            return if (self.timers.items.len > 0) self.timers.items[0].timer_at else std.math.maxInt(u64);
        }

        /// Sets when `conn` next needs the driver, keeping it in the heap.
        /// On the driver only.
        fn setTimer(self: *Self, conn: *Conn, at: u64) error{OutOfMemory}!void {
            if (conn.heap_index == Conn.no_timer) {
                try self.timers.append(self.gpa, conn);
                conn.heap_index = @intCast(self.timers.items.len - 1);
                conn.timer_at = at;
                return self.siftUp(conn.heap_index);
            }
            const earlier = at < conn.timer_at;
            conn.timer_at = at;
            if (earlier) self.siftUp(conn.heap_index) else self.siftDown(conn.heap_index);
        }

        /// Takes `conn` out of the heap. On the driver only.
        fn removeTimer(self: *Self, conn: *Conn) void {
            const i = conn.heap_index;
            if (i == Conn.no_timer) return;
            conn.heap_index = Conn.no_timer;
            const last = self.timers.pop().?;
            if (last == conn) return;
            self.timers.items[i] = last;
            last.heap_index = i;
            self.siftUp(i);
            self.siftDown(last.heap_index);
        }

        fn siftUp(self: *Self, start: u32) void {
            const items = self.timers.items;
            var i = start;
            const conn = items[i];
            while (i > 0) {
                const parent = (i - 1) / 2;
                if (items[parent].timer_at <= conn.timer_at) break;
                items[i] = items[parent];
                items[i].heap_index = i;
                i = parent;
            }
            items[i] = conn;
            conn.heap_index = i;
        }

        fn siftDown(self: *Self, start: u32) void {
            const items = self.timers.items;
            const n: u32 = @intCast(items.len);
            var i = start;
            const conn = items[i];
            while (true) {
                var child = 2 * i + 1;
                if (child >= n) break;
                if (child + 1 < n and items[child + 1].timer_at < items[child].timer_at) child += 1;
                if (conn.timer_at <= items[child].timer_at) break;
                items[i] = items[child];
                items[i].heap_index = i;
                i = child;
            }
            items[i] = conn;
            conn.heap_index = i;
        }

        /// A connection that is over: out of the heap, then its requests
        /// end, its IDs go, and the driver's reference with them. Requests
        /// still running may take a while to see the cancel, so they are
        /// waited for in a task of their own, not here. On the driver only.
        fn retire(self: *Self, conn: *Conn) void {
            self.removeTimer(conn);
            conn.take(.retire);
            if (conn.tasks.load(.acquire) == 0) return conn.finish();
            placement.concurrent(&self.finishers, self.io, .local, Conn.finishTask, .{conn}) catch conn.finish();
        }

        /// Closes `conn` at once and frees it once its requests have ended,
        /// waiting for them. On the driver only.
        fn closeNow(self: *Self, conn: *Conn) void {
            conn.abort();
            self.removeTimer(conn);
            conn.take(.retire);
            conn.finish();
        }

        /// The driver's end: closes every connection left, and frees it
        /// once its requests have ended.
        fn finishAll(self: *Self) void {
            const io = self.io;
            const protection = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(protection);
            // Connections the driver has yet to see, then the rest.
            var list = takeDirty(self);
            while (list) |conn| {
                list = conn.next_dirty;
                conn.queued.store(false, .release);
                if (!conn.seat.load(.monotonic).over() and conn.heap_index == Conn.no_timer) self.closeNow(conn);
                conn.unref();
            }
            while (self.timers.items.len > 0) self.closeNow(self.timers.items[0]);
            self.finishers.await(io) catch io.recancel();
            // What the closing connections kicked on their way out holds a
            // reference each.
            list = takeDirty(self);
            while (list) |conn| {
                list = conn.next_dirty;
                conn.queued.store(false, .release);
                conn.unref();
            }
        }

        /// Handles what other endpoints pass on, until the inbox closes.
        fn readInbox(self: *Self) std.Io.Cancelable!void {
            while (true) {
                const f = self.inbox.getOne(self.io) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    error.Closed => return,
                };
                defer self.freeForwarded(f);
                _ = self.stats.forwarded_in.fetchAdd(1, .monotonic);
                self.onPacket(f.from, f.local, f.ecn, f.data, now(self.io));
            }
        }

        fn freeForwarded(self: *Self, f: *Forwarded) void {
            self.gpa.free(f.data);
            self.gpa.destroy(f);
        }

        /// The endpoint that owns the connection `packet`'s destination
        /// connection ID names, when that is another one: the steering
        /// program's rule, so user space and the kernel agree.
        fn owner(self: *const Self, packet: []const u8) ?*Self {
            const eps = self.shared.endpoints;
            if (eps.len < 2) return null;
            const i = steer.indexOf(packet, eps.len) orelse return null;
            return if (i == self.index) null else eps[i];
        }

        /// Passes a packet to the endpoint that owns its connection: it
        /// landed here because the kernel had no program to steer by, or a
        /// GRO batch began with another connection's packet, or a client
        /// moved before the program could see its new ID.
        fn forward(self: *Self, to: *Self, from: std.Io.net.IpAddress, local: ?std.Io.net.IpAddress, ecn: u8, data: []const u8) void {
            const f = self.gpa.create(Forwarded) catch return self.dropForwarded(null);
            f.* = .{ .from = from, .local = local, .ecn = ecn, .data = self.gpa.dupe(u8, data) catch {
                self.gpa.destroy(f);
                return self.dropForwarded(null);
            } };
            // Never waits: a full inbox drops it, as a full socket would.
            const n = to.inbox.putUncancelable(self.io, &.{f}, 0) catch 0;
            if (n == 0) return self.dropForwarded(f);
            _ = self.stats.forwarded_out.fetchAdd(1, .monotonic);
        }

        fn dropForwarded(self: *Self, f: ?*Forwarded) void {
            if (f) |p| self.freeForwarded(p);
            _ = self.stats.dropped.fetchAdd(1, .monotonic);
        }

        /// `ts`: when it came in.
        fn onDatagram(self: *Self, dg: *Udp.Datagram, ts: u64) void {
            while (dg.next()) |data| self.onPacket(dg.from, dg.local, dg.ecn, data, ts);
        }

        fn shutdown(self: *Self, control: *align(std.Io.net.cmsg_align) Udp.Control) void {
            const protection = self.io.swapCancelProtection(.blocked);
            defer _ = self.io.swapCancelProtection(protection);
            self.draining = true;
            if (self.shared.hand_over.load(.acquire)) {
                // Not another read: what arrives now is the new process's.
                const conns = self.liveConns();
                for (conns) |conn| {
                    conn.handOver();
                    conn.unref();
                }
                self.gpa.free(conns);
                self.txFlush();
                return;
            }
            const live = self.liveConns();
            for (live) |conn| {
                conn.beginDrain();
                conn.unref();
            }
            self.gpa.free(live);
            // Keep reading: the connections need the peers' ACKs and
            // requests to finish. Until every endpoint's are done, since
            // packets for another's may land on this socket.
            const deadline = now(self.io) + @as(u64, self.options.drain_timeout_ms) * std.time.ns_per_ms;
            while (now(self.io) < deadline) {
                if (self.listenerIdle()) break;
                var dg = self.udp.receive(self.io, self.rx, control, .{ .duration = .{
                    .raw = .fromMilliseconds(50),
                    .clock = .awake,
                } }) catch continue;
                self.onDatagram(&dg, now(self.io));
            }
            // Whatever is left is closed now; the driver frees it.
            const left = self.liveConns();
            for (left) |conn| {
                conn.abort();
                conn.unref();
            }
            self.gpa.free(left);
        }

        /// No endpoint of the listener has a connection left.
        fn listenerIdle(self: *Self) bool {
            for (self.shared.endpoints) |ep| {
                ep.map_mutex.lockUncancelable(self.io);
                const remaining = ep.conns.count();
                ep.map_mutex.unlock(self.io);
                if (remaining > 0) return false;
            }
            return true;
        }

        /// Tests only: every connection in its closing or draining period
        /// ends it now, as if its three PTOs (RFC 9000 §10.2) had passed,
        /// so a test that waits for a closed connection to be gone doesn't
        /// wait for a period that grows with the RTTs it saw. Production
        /// periods are untouched.
        pub fn testExpirePeriods(self: *Self) void {
            if (!builtin.is_test) @compileError("tests only");
            const live = self.liveConns();
            defer self.gpa.free(live);
            for (live) |conn| {
                conn.lock();
                switch (conn.life) {
                    .closing, .draining => |*end| {
                        end.* = 0;
                        conn.kick();
                    },
                    .open, .notice, .final, .closed => {},
                }
                conn.unlock();
                conn.unref();
            }
        }

        /// Each live connection once, with a reference each.
        fn liveConns(self: *Self) []*Conn {
            self.map_mutex.lockUncancelable(self.io);
            defer self.map_mutex.unlock(self.io);
            var list: std.ArrayList(*Conn) = .empty;
            var it = self.conns.valueIterator();
            while (it.next()) |conn| {
                if (std.mem.indexOfScalar(*Conn, list.items, conn.*) != null) continue;
                list.append(self.gpa, conn.*) catch break;
                conn.*.ref();
            }
            return list.toOwnedSlice(self.gpa) catch &.{};
        }

        fn lookup(self: *Self, key: CidKey) ?*Conn {
            self.map_mutex.lockUncancelable(self.io);
            defer self.map_mutex.unlock(self.io);
            const conn = self.conns.get(key) orelse return null;
            conn.ref();
            return conn;
        }

        fn associate(self: *Self, key: CidKey, conn: *Conn) !void {
            self.map_mutex.lockUncancelable(self.io);
            defer self.map_mutex.unlock(self.io);
            try self.conns.put(self.gpa, key, conn);
        }

        fn dissociate(self: *Self, key: CidKey) void {
            self.map_mutex.lockUncancelable(self.io);
            defer self.map_mutex.unlock(self.io);
            _ = self.conns.remove(key);
        }

        /// A stateless reply, from `from` (a wildcard socket's address the
        /// packet answered was sent to).
        fn send(self: *Self, to: std.Io.net.IpAddress, from: ?std.Io.net.IpAddress, data: []const u8) void {
            self.udp.send(self.io, to, from, 0, data, data.len);
        }

        // -- Packets in ------------------------------------------------------

        /// One packet, from this endpoint's socket or passed on to it. The
        /// endpoint task and its inbox task both call it, on one executor,
        /// so it keeps nothing in the endpoint across a yield.
        fn onPacket(self: *Self, from: std.Io.net.IpAddress, local: ?std.Io.net.IpAddress, ecn: u8, data: []u8, ts: u64) void {
            const vc, const dcid = switch (net.classify(data, scid_len)) {
                .drop => return,
                .version_negotiation => |vc| return self.sendVersionNegotiation(from, local, &vc),
                .packet => |p| .{ p.vc, p.dcid },
            };
            if (self.owner(data)) |ep| return self.forward(ep, from, local, ecn, data);
            _ = self.stats.packets.fetchAdd(1, .monotonic);
            if (builtin.is_test) if (self.thread) |t| if (t != std.Thread.getCurrentId()) {
                _ = self.stats.foreign.fetchAdd(1, .monotonic);
            };
            const remote: Addr = .from(from);
            if (self.lookup(dcid)) |conn| {
                defer conn.unref();
                conn.onPacket(remote, local, ecn, data, ts);
                return;
            }
            if (self.draining) return;
            self.accept(remote, local, ecn, data, &vc);
        }

        fn accept(self: *Self, remote_in: Addr, local: ?std.Io.net.IpAddress, ecn: u8, data: []u8, vc: *const c.ngtcp2_version_cid) void {
            var remote = remote_in;
            var hd: c.ngtcp2_pkt_hd = undefined;
            if (c.ngtcp2_accept(&hd, data.ptr, data.len) != 0) {
                // A short-header packet for a connection we do not know:
                // tell the peer it is gone, if it is long enough to be one.
                if (data[0] & 0x80 == 0 and data.len >= scid_len + 21)
                    self.sendStatelessReset(remote.ip(), local, data.len, vc.dcid[0..vc.dcidlen]);
                return;
            }
            // Past the send-memory limit: no new connections until it is
            // under again (RFC 9000 §5.2.2). Before any token or Retry
            // work, which would be spent on a refusal anyway. No
            // amplification: ngtcp2_accept took an Initial of at least
            // 1200 bytes, and the close is smaller.
            if (self.shared.send_memory.under()) {
                _ = self.stats.refused_memory.fetchAdd(1, .monotonic);
                return self.sendStatelessClose(&hd, remote, local, c.NGTCP2_CONNECTION_REFUSED);
            }

            var ocid: c.ngtcp2_cid = undefined;
            var pocid: ?*c.ngtcp2_cid = null;
            var token_type: c.ngtcp2_token_type = c.NGTCP2_TOKEN_TYPE_UNKNOWN;
            if (self.options.validate_address or hd.tokenlen > 0) {
                if (hd.tokenlen == 0) return self.sendRetry(&hd, remote, local, data.len * 3);
                if (hd.token[0] != c.NGTCP2_CRYPTO_TOKEN_MAGIC_RETRY2 and hd.dcid.datalen < c.NGTCP2_MIN_INITIAL_DCIDLEN)
                    return self.sendStatelessClose(&hd, remote, local, c.NGTCP2_INVALID_TOKEN);
                switch (hd.token[0]) {
                    c.NGTCP2_CRYPTO_TOKEN_MAGIC_RETRY2 => {
                        const rv = c.ngtcp2_crypto_verify_retry_token2(&ocid, hd.token, hd.tokenlen, &self.secret, self.secret.len, hd.version, @ptrCast(&remote.storage), remote.len, &hd.dcid, 10 * c.NGTCP2_SECONDS, wallClock(self.io));
                        if (rv == 0) {
                            pocid = &ocid;
                            token_type = c.NGTCP2_TOKEN_TYPE_RETRY;
                        } else if (rv == c.NGTCP2_CRYPTO_ERR_VERIFY_TOKEN or self.options.validate_address) {
                            return self.sendStatelessClose(&hd, remote, local, c.NGTCP2_INVALID_TOKEN);
                        } else {
                            hd.token = null;
                            hd.tokenlen = 0;
                        }
                    },
                    c.NGTCP2_CRYPTO_TOKEN_MAGIC_REGULAR => {
                        if (c.ngtcp2_crypto_verify_regular_token(hd.token, hd.tokenlen, &self.secret, self.secret.len, @ptrCast(&remote.storage), remote.len, 3600 * c.NGTCP2_SECONDS, wallClock(self.io)) == 0) {
                            token_type = c.NGTCP2_TOKEN_TYPE_NEW_TOKEN;
                        } else if (self.options.validate_address) {
                            return self.sendRetry(&hd, remote, local, data.len * 3);
                        } else {
                            hd.token = null;
                            hd.tokenlen = 0;
                        }
                    },
                    else => {
                        if (self.options.validate_address) return self.sendRetry(&hd, remote, local, data.len * 3);
                        hd.token = null;
                        hd.tokenlen = 0;
                    },
                }
            }

            if (hd.tokenlen == 0 and self.wasRetried(&hd.dcid, remote.ip())) {
                // Its ClientHello again, sent before our Retry reached it.
                return self.sendRetry(&hd, remote, local, data.len * 3);
            }

            const conn = Conn.create(self, remote, local, &hd, pocid, token_type) catch |err| {
                log.debug("new connection: {t}", .{err});
                return;
            };
            // From here the connection is reached through the map; the
            // driver holds the first reference once it is handed over.
            conn.lock();
            const pi: c.ngtcp2_pkt_info = .{ .ecn = ecn };
            const rv = ngtcp2.connReadPkt(conn.q, &conn.path(), &pi, data, now(self.io));
            if (rv != 0) {
                conn.unlock();
                if (rv == c.NGTCP2_ERR_RETRY) {
                    self.rememberRetry(&hd.dcid, remote.ip());
                    self.sendRetry(&hd, remote, local, data.len * 3);
                }
                self.giveUp(conn);
                return;
            }
            conn.unlock();

            if (builtin.is_test) if (self.test_fail_accept) {
                self.test_fail_accept = false;
                return self.giveUp(conn);
            };
            self.associate(.ofCid(&hd.dcid), conn) catch {
                self.giveUp(conn);
                return;
            };
            var scids: [8]c.ngtcp2_cid = undefined;
            const n = c.ngtcp2_conn_get_scid2(conn.q, null);
            _ = c.ngtcp2_conn_get_scid2(conn.q, &scids);
            for (scids[0..@min(n, scids.len)]) |*cid| self.associate(.ofCid(cid), conn) catch {};

            // To the driver, which sends the handshake's packets and owns
            // the connection from now on.
            conn.take(.handoff);
            self.queue(conn);
            _ = self.stats.accepted.fetchAdd(1, .monotonic);
            _ = self.stats.connections_open.fetchAdd(1, .monotonic);
        }

        /// Frees a connection `accept` will not keep. Its first packet may
        /// already have started request tasks (0-RTT), which hold it: then
        /// it ends as any other does, once they have.
        fn giveUp(self: *Self, conn: *Conn) void {
            if (conn.tasks.load(.acquire) == 0) return conn.destroy();
            if (builtin.is_test) _ = self.test_given_up_with_tasks.fetchAdd(1, .release);
            conn.take(.give_up);
            placement.concurrent(&self.finishers, self.io, .local, Conn.finishTask, .{conn}) catch conn.finish();
        }

        fn sendVersionNegotiation(self: *Self, to: std.Io.net.IpAddress, from: ?std.Io.net.IpAddress, vc: *const c.ngtcp2_version_cid) void {
            var buf: [c.NGTCP2_MAX_UDP_PAYLOAD_SIZE]u8 = undefined;
            var unused: [1]u8 = undefined;
            self.io.random(&unused);
            // A reserved version (RFC 9000 §15) first, as greasing.
            const versions = [_]u32{ (vc.version & 0xf0f0f0f0) | 0x0a0a0a0a, c.NGTCP2_PROTO_VER_V2, c.NGTCP2_PROTO_VER_V1 };
            const n = c.ngtcp2_pkt_write_version_negotiation(&buf, buf.len, unused[0], vc.scid, vc.scidlen, vc.dcid, vc.dcidlen, &versions, versions.len);
            if (n > 0) self.send(to, from, buf[0..@intCast(n)]);
        }

        fn rememberRetry(self: *Self, dcid: *const c.ngtcp2_cid, remote: std.Io.net.IpAddress) void {
            self.retried[self.retried_next] = .{ .dcid = .ofCid(dcid), .remote = remote, .at = @max(now(self.io), 1) };
            self.retried_next = (self.retried_next + 1) % retried_len;
        }

        /// Whether `rememberRetry` saw this client's first flight lately.
        fn wasRetried(self: *Self, dcid: *const c.ngtcp2_cid, remote: std.Io.net.IpAddress) bool {
            const key: net.CidKey = .ofCid(dcid);
            const t = now(self.io);
            for (&self.retried) |*r| {
                if (r.at == 0 or t -| r.at > retried_ttl) continue;
                if (r.dcid.len == key.len and std.mem.eql(u8, r.dcid.bytes[0..r.dcid.len], key.bytes[0..key.len]) and r.remote.eql(&remote)) return true;
            }
            return false;
        }

        fn sendRetry(self: *Self, chd: *const c.ngtcp2_pkt_hd, remote_in: Addr, from: ?std.Io.net.IpAddress, max_len: usize) void {
            var remote = remote_in;
            var scid: c.ngtcp2_cid = undefined;
            scid.datalen = scid_len;
            // Ours, so the Initial that answers it comes back here.
            self.newCid(scid.data[0..scid_len]);
            var token: [c.NGTCP2_CRYPTO_MAX_RETRY_TOKENLEN2]u8 = undefined;
            const token_len = c.ngtcp2_crypto_generate_retry_token2(&token, &self.secret, self.secret.len, chd.version, @ptrCast(&remote.storage), remote.len, &scid, &chd.dcid, wallClock(self.io));
            if (token_len < 0) return;
            var buf: [c.NGTCP2_MAX_UDP_PAYLOAD_SIZE]u8 = undefined;
            const n = c.ngtcp2_crypto_write_retry(&buf, @min(buf.len, max_len), chd.version, &chd.scid, &scid, &chd.dcid, &token, @intCast(token_len));
            if (n <= 0) return;
            _ = self.stats.retries.fetchAdd(1, .monotonic);
            self.send(remote.ip(), from, buf[0..@intCast(n)]);
        }

        fn sendStatelessClose(self: *Self, chd: *const c.ngtcp2_pkt_hd, remote: Addr, from: ?std.Io.net.IpAddress, error_code: u64) void {
            var buf: [c.NGTCP2_MAX_UDP_PAYLOAD_SIZE]u8 = undefined;
            const n = c.ngtcp2_crypto_write_connection_close(&buf, buf.len, chd.version, &chd.scid, &chd.dcid, error_code, null, 0);
            if (n > 0) self.send(remote.ip(), from, buf[0..@intCast(n)]);
        }

        /// At most `NGTCP2_STATELESS_RESET_BURST` a second, so the endpoint
        /// cannot be made to amplify a flood of garbage.
        fn sendStatelessReset(self: *Self, to: std.Io.net.IpAddress, from: ?std.Io.net.IpAddress, pkt_len: usize, dcid: []const u8) void {
            const t = now(self.io);
            if (t -% self.reset_window >= std.time.ns_per_s) {
                self.reset_window = t;
                self.reset_budget = stateless_reset_burst;
            }
            if (self.reset_budget == 0) return;
            self.reset_budget -= 1;

            var cid: c.ngtcp2_cid = undefined;
            c.ngtcp2_cid_init(&cid, dcid.ptr, dcid.len);
            var token: c.ngtcp2_stateless_reset_token = undefined;
            if (c.ngtcp2_crypto_generate_stateless_reset_token(&token.data, &self.secret, self.secret.len, &cid) != 0) return;
            const max_rand = c.NGTCP2_MAX_CIDLEN + 22 - c.NGTCP2_STATELESS_RESET_TOKENLEN;
            // Smaller than the packet that caused it (RFC 9000 §10.3).
            const rand_len: usize = if (pkt_len <= 43) pkt_len - c.NGTCP2_STATELESS_RESET_TOKENLEN - 1 else max_rand;
            var rand: [max_rand]u8 = undefined;
            self.io.random(rand[0..rand_len]);
            var buf: [c.NGTCP2_MAX_UDP_PAYLOAD_SIZE]u8 = undefined;
            const n = c.ngtcp2_pkt_write_stateless_reset2(&buf, buf.len, &token, &rand, rand_len);
            if (n > 0) self.send(to, from, buf[0..@intCast(n)]);
        }

        // -- A connection ----------------------------------------------------

        const Conn = struct {
            ep: *Self,
            q: *c.ngtcp2_conn,
            ssl: *c.SSL,
            conn_ref: c.ngtcp2_crypto_conn_ref,
            scid: c.ngtcp2_cid,
            local: Addr,
            remote: Addr,
            mutex: std.Io.Mutex = .init,
            /// Bumped to wake the stream tasks waiting on the connection
            /// (`kick`, which also queues it for the driver).
            gen: bridge.Signal = .{},
            /// What all of the connection's send queues hold unacknowledged.
            budget: bridge.Budget,
            refs: std.atomic.Value(u32) = .init(1),
            /// Who holds it (`Seat`'s table): written by `accept` before
            /// its handoff, then by the driver (`take`); read by `kick` on
            /// any thread. With `wake_pending`, the only lifecycle word
            /// not under the lock.
            seat: std.atomic.Value(Seat) = .init(.accepting),
            /// In the endpoint's `dirty` list, linked through `next_dirty`.
            queued: std.atomic.Value(bool) = .init(false),
            next_dirty: ?*Conn = null,
            /// Its place in the endpoint's timer heap and when it is due;
            /// the driver's alone.
            heap_index: u32 = no_timer,
            timer_at: u64 = 0,
            /// Request tasks running, and parked responses not released
            /// (`H3Parked`): while any, the connection ends on a finisher
            /// task.
            tasks: std.atomic.Value(u32) = .init(0),
            /// Parked responses whose owner has not called `release`;
            /// `finish` waits for none (`parked_idle`). Locked.
            parked_open: u32 = 0,
            parked_idle: std.Io.Condition = .init,
            /// Open, draining, closing, closed (`Life`'s table), with when
            /// the final GOAWAY is due or the period ends. Locked; changed
            /// only by `enter`.
            life: Life = .open,
            /// ngtcp2's keep-alive is armed: a request stream is open.
            keep_alive_on: bool = false,
            last_error: c.ngtcp2_ccerr = undefined,
            /// The CONNECTION_CLOSE to repeat in the closing period.
            close_pkt: []u8 = &.{},
            close_pkts_seen: u32 = 0,
            close_next_reply: u32 = 1,
            /// The peer closed the connection, and the streams have yet to
            /// hear of it: set by `enter(.., .deferred)` on the reader,
            /// swapped by the driver, which tells them (`wakeStreams`).
            wake_pending: std.atomic.Value(bool) = .init(false),
            /// The request streams. An array map: removing leaves no
            /// tombstones behind, which in a hash map with a stream opening
            /// and one closing for every request soon made each insert and
            /// lookup walk most of the table.
            streams: std.AutoArrayHashMapUnmanaged(i64, *Stream) = .empty,
            /// The request tasks.
            group: std.Io.Group = .init,
            /// Requests of `no_wait` routes that arrived whole, to run
            /// inline once the packet that completed them is read
            /// (`onPacket`).
            ready: std.ArrayList(*Stream) = .empty,
            /// Requests of `no_wait` routes whose body was still coming
            /// when their head was complete: inline too if it ends within
            /// the same packet, else a task each once the packet is read.
            awaiting: std.ArrayList(*Stream) = .empty,
            /// The receive round (`Endpoint.serve`'s batch, by its clock
            /// reading) that last brought this connection packets, and
            /// when the flush stops waiting for the requests it started.
            round_ts: u64 = 0,
            round: std.atomic.Value(u32) = .init(0),
            hold_until: u64 = 0,
            /// A batch came since the last flush: `hold_until` stays where
            /// that batch set it (`holdUntil`).
            hold_set: bool = false,
            /// Requests of the latest round whose handlers have yet to
            /// answer or wait: the flush holds for them (`hold_ns`).
            holding: std.atomic.Value(u32) = .init(0),
            /// The latest round carried 0-RTT requests or completed the
            /// handshake: its flush does not hold. A client that sent 0-RTT
            /// sees its data acknowledged, and its handshake finished, in
            /// the very next flight, not a hold later: clients whose RTT
            /// guess is still tiny otherwise count that data lost and send
            /// it again in 1-RTT.
            hold_off: std.atomic.Value(bool) = .init(false),
            /// Which protocol the connection speaks, decided once at the
            /// 1-RTT tx key (`onRecvTxKey`); each protocol's state exists
            /// only in its own case. Until then nobody is set up
            /// (0-RTT data takes the HTTP/3 paths and finds no nghttp3).
            proto: union(enum) {
                handshaking,
                h3: *h.nghttp3_conn,
                /// "hq-interop": the request streams.
                hq: std.AutoArrayHashMapUnmanaged(i64, *HqStream),
            } = .handshaking,
            /// WebTransport's streams, sessions and datagrams, when the
            /// endpoint speaks it.
            wt: ?*webtransport.Core = null,

            const no_timer = std.math.maxInt(u32);

            fn create(ep: *Self, remote: Addr, local: ?std.Io.net.IpAddress, hd: *const c.ngtcp2_pkt_hd, ocid: ?*const c.ngtcp2_cid, token_type: c.ngtcp2_token_type) !*Conn {
                const gpa = ep.gpa;
                const conn = try gpa.create(Conn);
                errdefer gpa.destroy(conn);
                conn.* = .{
                    .ep = ep,
                    .q = undefined,
                    .ssl = undefined,
                    .conn_ref = .{ .get_conn = getConn, .user_data = conn },
                    .scid = undefined,
                    .local = if (local) |l| .from(l) else ep.local,
                    .remote = remote,
                    .budget = .init(ep.io, ep.options.send_budget),
                };
                c.ngtcp2_ccerr_default(&conn.last_error);
                conn.scid.datalen = scid_len;
                ep.newCid(conn.scid.data[0..scid_len]);

                var settings: ngtcp2.Settings = undefined;
                ngtcp2.settingsDefault(&settings);
                settings.initial_ts = now(ep.io);
                const handshake_ns = ep.options.handshake_timeout.toNanoseconds();
                settings.handshake_timeout = if (handshake_ns > 0) std.math.lossyCast(u64, handshake_ns) else std.math.maxInt(u64);
                settings.token = hd.token;
                settings.tokenlen = hd.tokenlen;
                settings.token_type = token_type;
                settings.rand_ctx = .{ .native_handle = conn };
                settings.max_window = ep.options.max_data;
                // QUIC v2 (RFC 9369) when the client offers it and
                // `prefer_v2` is on, through compatible version
                // negotiation; v1 otherwise.
                const versions = preferredVersions(&ep.options);
                settings.preferred_versions = versions.ptr;
                settings.preferred_versionslen = versions.len;
                settings.max_stream_window = ep.options.max_stream_data;
                // Every ack-eliciting packet is acknowledged in the next
                // packet we write (ngtcp2's default waits for 2, or the
                // ACK delay): the ACK of a request rides on its answer, so
                // the client closes the stream at once. agensio, goose and
                // cnetmod carry a pending ACK on every packet the same way.
                // Kept only if the qlog shows late server ACKs after
                // max_ack_delay 5 ms (#100, HA1).
                settings.ack_thresh = 1;
                // qlog stays off: both of ngtcp2's high-severity
                // advisories were in its qlog code.
                settings.qlog_write = null;
                var initial_pkt_num: [4]u8 = undefined;
                ep.io.random(&initial_pkt_num);
                settings.initial_pkt_num = std.mem.readInt(u32, &initial_pkt_num, .little) & 0x7fffffff;

                var params = transportParams(&ep.options);
                params.stateless_reset_token_present = 1;
                params.active_connection_id_limit = 7;
                params.grease_quic_bit = 1;
                if (ocid) |o| {
                    params.original_dcid = o.*;
                    params.retry_scid = hd.dcid;
                    params.retry_scid_present = 1;
                } else {
                    params.original_dcid = hd.dcid;
                }
                params.original_dcid_present = 1;
                if (c.ngtcp2_crypto_generate_stateless_reset_token(&params.stateless_reset_token, &ep.secret, ep.secret.len, &conn.scid) != 0)
                    return error.QuicSetupFailed;

                var p = conn.path();
                var q: ?*c.ngtcp2_conn = null;
                if (ngtcp2.connServerNew(&q, &hd.scid, &conn.scid, &p, hd.version, &callbacks, &settings, &params, null, conn) != 0)
                    return error.QuicSetupFailed;
                conn.q = q.?;
                errdefer c.ngtcp2_conn_del(conn.q);
                conn.ssl = try ep.newTlsSession(&conn.conn_ref);
                errdefer c.SSL_free(conn.ssl);
                if (ep.options.early_data) {
                    var buf: [early_context_max]u8 = undefined;
                    try quic_tls.setEarlyDataContext(conn.ssl, try earlyDataContext(conn.q, http3Settings(&ep.options), ep.options.webtransport, &buf));
                }
                c.ngtcp2_conn_set_tls_native_handle(conn.q, conn.ssl);
                return conn;
            }

            fn getConn(conn_ref: [*c]c.ngtcp2_crypto_conn_ref) callconv(.c) ?*c.ngtcp2_conn {
                const conn: *Conn = @ptrCast(@alignCast(conn_ref.*.user_data));
                return conn.q;
            }

            /// Frees everything. Nothing may reach the connection anymore.
            fn destroy(conn: *Conn) void {
                const gpa = conn.ep.gpa;
                if (conn.seat.load(.monotonic).handedOver()) _ = conn.ep.stats.connections_open.fetchSub(1, .monotonic);
                gauges.add(conn.ep.io, .h3_streams, -@as(i64, @intCast(conn.streams.count())));
                for (conn.streams.values()) |s| s.free();
                conn.streams.deinit(gpa);
                conn.ready.deinit(gpa);
                conn.awaiting.deinit(gpa);
                if (conn.wt) |w| w.destroy();
                switch (conn.proto) {
                    .handshaking => {},
                    .h3 => |hc| h.nghttp3_conn_del(hc),
                    .hq => |*streams| {
                        for (streams.values()) |hs| hs.free(gpa);
                        streams.deinit(gpa);
                    },
                }
                c.ngtcp2_conn_del(conn.q);
                c.SSL_free(conn.ssl);
                if (conn.close_pkt.len > 0) gpa.free(conn.close_pkt);
                gpa.destroy(conn);
            }

            fn ref(conn: *Conn) void {
                _ = conn.refs.fetchAdd(1, .monotonic);
            }

            fn unref(conn: *Conn) void {
                if (conn.refs.fetchSub(1, .acq_rel) == 1) conn.destroy();
            }

            fn lock(conn: *Conn) void {
                conn.mutex.lockUncancelable(conn.ep.io);
            }

            fn unlock(conn: *Conn) void {
                conn.mutex.unlock(conn.ep.io);
            }

            /// Something changed: the stream tasks waiting look again, and
            /// the driver services the connection in its next round.
            fn kick(conn: *Conn) void {
                conn.gen.notify(conn.ep.io);
                if (conn.seat.load(.monotonic).handedOver()) conn.ep.queue(conn);
            }

            /// The one writer of `seat`: `accept` before the handoff, the
            /// driver after it.
            fn take(conn: *Conn, ev: Seat.Event) void {
                conn.seat.store(conn.seat.load(.monotonic).next(ev), .release);
            }

            /// Arms ngtcp2's keep-alive while a request stream is open, and
            /// disarms it when the last one goes, so a quiet gRPC stream or
            /// SSE response outlives the idle timeout and an idle connection
            /// still closes at it. Locked.
            fn updateKeepAlive(conn: *Conn) void {
                const want = conn.streams.count() > 0 and conn.life.isOpen();
                if (want == conn.keep_alive_on) return;
                conn.keep_alive_on = want;
                if (want) _ = conn.ep.stats.keep_alive_arms.fetchAdd(1, .monotonic);
                c.ngtcp2_conn_set_keep_alive_timeout(conn.q, if (want) conn.keepAliveInterval() else std.math.maxInt(u64));
                conn.kick();
            }

            /// Half the smaller of our idle timeout and the peer's (0: none),
            /// at least 1 s; ours alone before the peer's parameters are known.
            fn keepAliveInterval(conn: *Conn) u64 {
                var idle: u64 = std.math.lossyCast(u64, conn.ep.options.idle_timeout.toNanoseconds());
                if (c.ngtcp2_conn_get_remote_transport_params2(conn.q)) |p| {
                    const peer = p.*.max_idle_timeout;
                    if (peer != 0 and peer < idle) idle = peer;
                }
                return @max(idle / 2, std.time.ns_per_s);
            }

            /// How WebTransport's sessions and streams reach the
            /// connection.
            fn wtHost(conn: *Conn) webtransport.Host {
                const S = struct {
                    fn of(ctx: *anyopaque) *Conn {
                        return @ptrCast(@alignCast(ctx));
                    }
                    fn lock(ctx: *anyopaque) void {
                        of(ctx).lock();
                    }
                    fn unlock(ctx: *anyopaque) void {
                        of(ctx).unlock();
                    }
                    fn kick(ctx: *anyopaque) void {
                        of(ctx).kick();
                    }
                    fn bind(ctx: *anyopaque, id: i64, session: *webtransport.Session) void {
                        of(ctx).bindSession(id, session);
                    }
                    fn end(ctx: *anyopaque, id: i64) bool {
                        return of(ctx).endConnect(id);
                    }
                };
                return .{
                    .ctx = conn,
                    .gen = &conn.gen,
                    .pool = &conn.ep.blocks,
                    .budget = &conn.budget,
                    .bind_session_fn = S.bind,
                    .end_connect_fn = S.end,
                    .lock_fn = S.lock,
                    .unlock_fn = S.unlock,
                    .kick_fn = S.kick,
                };
            }

            fn path(conn: *Conn) c.ngtcp2_path {
                return .{ .local = conn.local.ngtcp2Addr(), .remote = conn.remote.ngtcp2Addr(), .user_data = null };
            }

            /// A WebTransport session on request stream `id` (its CONNECT):
            /// the stream's later bytes go to the session as capsules, and
            /// the ones queued already go now. Locked.
            fn bindSession(conn: *Conn, id: i64, session: *webtransport.Session) void {
                const s = conn.streams.get(id) orelse return session.onChannelEnd(.connection);
                s.wt_session = session;
                var buf: [1024]u8 = undefined;
                while (s.body.len > 0) {
                    const n = s.body.take(&conn.ep.blocks, &buf);
                    session.onCapsuleBytes(buf[0..n]);
                    if (!s.reset) conn.consume(id, n);
                }
                if (s.recv == .done) session.onChannelEnd(.peer) else if (s.reset) session.onChannelEnd(.connection);
            }

            /// Ends the CONNECT stream's response (its FIN) without
            /// waiting, from a callback. False while the 200 has not gone
            /// out. Locked.
            fn endConnect(conn: *Conn, id: i64) bool {
                const s = conn.streams.get(id) orelse return true;
                if (s.send.hasEnded()) return true;
                if (!s.send.isSubmitted()) return false;
                s.trailer_nv = &.{};
                s.send = .ended;
                s.resume_();
                s.unhold();
                conn.kick();
                return true;
            }

            /// Takes the connection's IDs out of the endpoint's map.
            fn forget(conn: *Conn) void {
                const ep = conn.ep;
                ep.dissociate(.ofCid(c.ngtcp2_conn_get_client_initial_dcid2(conn.q)));
                var scids: [16]c.ngtcp2_cid = undefined;
                const n = c.ngtcp2_conn_get_scid2(conn.q, null);
                if (n <= scids.len) {
                    _ = c.ngtcp2_conn_get_scid2(conn.q, &scids);
                    for (scids[0..n]) |*cid| ep.dissociate(.ofCid(cid));
                }
                // And any left over (a CID retired while we were not looking).
                ep.map_mutex.lockUncancelable(ep.io);
                defer ep.map_mutex.unlock(ep.io);
                var stale: std.ArrayList(CidKey) = .empty;
                defer stale.deinit(ep.gpa);
                var it = ep.conns.iterator();
                while (it.next()) |e| if (e.value_ptr.* == conn) stale.append(ep.gpa, e.key_ptr.*) catch {};
                for (stale.items) |k| _ = ep.conns.remove(k);
            }

            // -- In: a packet from the endpoint task --------------------

            /// Then runs the `no_wait` requests the packet completed, in
            /// the order they came.
            fn onPacket(conn: *Conn, remote: Addr, local: ?std.Io.net.IpAddress, ecn: u8, data: []u8, ts: u64) void {
                conn.lock();
                conn.readPacket(remote, local, ecn, data, ts);
                if (conn.ready.items.len == 0) return conn.unlock();
                // Taken out of the connection: a handler that waits after
                // all lets another packet of this connection in meanwhile.
                var ready = conn.ready;
                conn.ready = .empty;
                conn.unlock();
                for (ready.items) |s| s.runInline();
                ready.clearRetainingCapacity();
                conn.lock();
                if (conn.ready.capacity == 0) conn.ready = ready else ready.deinit(conn.ep.gpa);
                conn.unlock();
            }

            /// Locked.
            fn readPacket(conn: *Conn, remote: Addr, local: ?std.Io.net.IpAddress, ecn: u8, data: []u8, ts: u64) void {
                switch (conn.life) {
                    .open, .notice, .final => {},
                    .closing => {
                        // Answer with the CONNECTION_CLOSE again, less and
                        // less often (RFC 9000 §10.2.1).
                        conn.close_pkts_seen += 1;
                        if (conn.close_pkts_seen >= conn.close_next_reply and conn.close_pkt.len > 0) {
                            conn.close_next_reply *= 2;
                            // Back the way the packet came: the client may
                            // have moved since the connection began.
                            conn.ep.udp.send(conn.ep.io, remote.ip(), local, 0, conn.close_pkt, conn.close_pkt.len);
                        }
                        return;
                    },
                    .draining, .closed => return,
                }
                if (ts != conn.round_ts) {
                    // The first packet of a new batch: what it starts
                    // is what the next flush waits for.
                    conn.round_ts = ts;
                    _ = conn.round.fetchAdd(1, .monotonic);
                    conn.holding.store(0, .monotonic);
                    conn.hold_off.store(false, .monotonic);
                    conn.hold_until = holdUntil(conn.hold_set, conn.hold_until, ts);
                    conn.hold_set = true;
                }
                var r = remote;
                var l: Addr = if (local) |a| .from(a) else conn.local;
                var p: c.ngtcp2_path = .{ .local = l.ngtcp2Addr(), .remote = r.ngtcp2Addr(), .user_data = null };
                const pi: c.ngtcp2_pkt_info = .{ .ecn = ecn };
                // Never earlier than what the driver has already used.
                const rv = ngtcp2.connReadPkt(conn.q, &p, &pi, data, @max(ts, c.ngtcp2_conn_get_timestamp(conn.q)));
                if (conn.awaiting.items.len > 0) conn.startAwaiting();
                if (rv != 0) {
                    switch (rv) {
                        c.NGTCP2_ERR_DRAINING => {
                            // The peer closed. What it sent just before
                            // (a WebTransport session's close capsule, a
                            // request's last bytes) may still be with the
                            // tasks that earlier packets of this batch
                            // woke, so the streams hear of the end from
                            // the driver, after those have run, not here.
                            _ = conn.enter(.{ .peer_close = conn.periodEnd() }, .deferred);
                            return;
                        },
                        c.NGTCP2_ERR_DROP_CONN => {
                            _ = conn.enter(.end, .now);
                            return;
                        },
                        c.NGTCP2_ERR_CRYPTO => if (conn.last_error.error_code == 0)
                            c.ngtcp2_ccerr_set_tls_alert(&conn.last_error, c.ngtcp2_conn_get_tls_alert2(conn.q), null, 0),
                        else => if (conn.last_error.error_code == 0)
                            c.ngtcp2_ccerr_set_liberr(&conn.last_error, rv, null, 0),
                    }
                    log.debug("read_pkt: {s}", .{c.ngtcp2_strerror(rv)});
                    conn.fail();
                }
                conn.kick();
            }

            // -- Out: on the endpoint's driver --------------------------

            /// Writes what the connection has to send, runs its timers
            /// that are due, and its closing and draining periods, then
            /// sets when it next needs the driver. On the driver only.
            fn service(conn: *Conn) void {
                const ep = conn.ep;
                const io = ep.io;
                if (conn.seat.load(.monotonic).over()) return;
                while (true) {
                    if (conn.wake_pending.load(.monotonic)) {
                        conn.lock();
                        if (conn.wake_pending.swap(false, .monotonic)) conn.wakeStreams();
                        conn.unlock();
                    }
                    if (conn.holding.load(.monotonic) > 0 and !conn.hold_off.load(.monotonic) and now(io) < conn.hold_until) {
                        // Requests of the latest batch are still on their
                        // way to an answer: their packets, and the ACK
                        // that would otherwise leave alone, wait a little
                        // for them. Each answer kicks.
                        ep.setTimer(conn, conn.hold_until) catch return conn.lost();
                        return;
                    }
                    conn.hold_set = false;
                    const flushed_at = conn.flush();

                    conn.lock();
                    const life = conn.life;
                    // The flush's last clock read, when nothing went out
                    // after it, which is how a flush ends; else a fresh one.
                    const t = @max(flushed_at, c.ngtcp2_conn_get_timestamp(conn.q));
                    const deadline: u64 = switch (life) {
                        .open => c.ngtcp2_conn_get_expiry2(conn.q),
                        .notice, .final => drain: {
                            const expiry = c.ngtcp2_conn_get_expiry2(conn.q);
                            const step = conn.drainStep(t);
                            // The drain may have closed the connection, its
                            // CONNECTION_CLOSE written at a later time than
                            // `t`. ngtcp2 must never see time go back (it
                            // asserts so, and its timers assume it), so `t`
                            // is done with: start over.
                            if (!conn.life.isOpen()) {
                                conn.unlock();
                                continue;
                            }
                            break :drain @min(expiry, step);
                        },
                        .closing, .draining => |end| end,
                        .closed => {
                            conn.unlock();
                            return ep.retire(conn);
                        },
                    };
                    if (deadline <= t) {
                        switch (life) {
                            .open, .notice, .final => if (deadline == c.ngtcp2_conn_get_expiry2(conn.q)) conn.expire(t),
                            .closing, .draining => _ = conn.enter(.end, .now),
                            .closed => unreachable,
                        }
                        conn.unlock();
                        continue;
                    }
                    conn.unlock();
                    ep.setTimer(conn, deadline) catch return conn.lost();
                    return;
                }
            }

            /// No room to keep the connection's timer: it closes now.
            fn lost(conn: *Conn) void {
                log.err("HTTP/3: no memory for a connection's timer; closing it", .{});
                conn.abort();
                conn.ep.retire(conn);
            }

            /// Writes whatever the connection has to send into the
            /// endpoint's outbox, which the driver sends with every other
            /// connection's. Returns a clock reading no earlier than
            /// any time ngtcp2 was given.
            fn flush(conn: *Conn) u64 {
                const ep = conn.ep;
                while (true) {
                    conn.lock();
                    if (!conn.life.isOpen()) {
                        conn.unlock();
                        return now(ep.io);
                    }
                    const out = ep.txReserve() orelse {
                        // Full: send it, outside the connection's lock.
                        conn.unlock();
                        ep.txFlush();
                        continue;
                    };
                    var ps: c.ngtcp2_path_storage = undefined;
                    c.ngtcp2_path_storage_zero(&ps);
                    var pi: c.ngtcp2_pkt_info = undefined;
                    var gso: usize = 0;
                    const ts = now(ep.io);
                    const quantum = c.ngtcp2_conn_get_send_quantum(conn.q);
                    const len = @min(tx_round, @max(quantum, c.NGTCP2_MAX_UDP_PAYLOAD_SIZE));
                    const n = ngtcp2.connWriteAggregatePkt2(conn.q, &ps.path, &pi, out.space()[0..len], &gso, writePkt, burst, ts);
                    if (n <= 0) {
                        ep.tx_lock.unlock();
                        if (n < 0) {
                            if (conn.last_error.error_code == 0)
                                c.ngtcp2_ccerr_set_liberr(&conn.last_error, @intCast(n), null, 0);
                            conn.fail();
                            conn.unlock();
                            return now(ep.io);
                        }
                        c.ngtcp2_conn_update_pkt_tx_time(conn.q, ts);
                        conn.unlock();
                        return ts;
                    }
                    c.ngtcp2_conn_update_pkt_tx_time(conn.q, ts);
                    out.commit(&ep.udp, Addr.fromNgtcp2(ps.path.remote).ip(), Addr.fromNgtcp2(ps.path.local).ip(), pi.ecn, @intCast(n), gso);
                    ep.tx_lock.unlock();
                    conn.unlock();
                }
            }

            /// Timers: loss detection, ACK delay, idle timeout. Locked.
            fn expire(conn: *Conn, t: u64) void {
                const rv = c.ngtcp2_conn_handle_expiry(conn.q, t);
                if (rv == 0) return;
                c.ngtcp2_ccerr_set_liberr(&conn.last_error, rv, null, 0);
                conn.fail();
            }

            /// Drains in two steps (RFC 9114 §5.2): a GOAWAY that still
            /// takes the requests in flight, then the final one a few RTTs
            /// later. Then, once nghttp3 has no streams left, close.
            /// Returns when to look again. Locked.
            fn drainStep(conn: *Conn, t: u64) u64 {
                const hc = conn.h3() orelse {
                    conn.closeGracefully();
                    return t;
                };
                switch (conn.life) {
                    .notice => |due| {
                        if (t < due) return due;
                        _ = h.nghttp3_conn_shutdown(hc);
                        _ = conn.enter(.drain_final, .none);
                        return t + 50 * std.time.ns_per_ms;
                    },
                    .final => {
                        if (h.nghttp3_conn_is_drained(hc) != 0) {
                            conn.closeGracefully();
                            return t;
                        }
                        return t + 50 * std.time.ns_per_ms;
                    },
                    .open, .closing, .draining, .closed => unreachable,
                }
            }

            fn beginDrain(conn: *Conn) void {
                conn.lock();
                defer conn.unlock();
                if (!conn.enter(.{ .drain_notice = conn.periodEnd() }, .none)) return;
                if (conn.h3()) |hc| _ = h.nghttp3_conn_submit_shutdown_notice(hc);
            }

            /// The final GOAWAY, sent, then CONNECTION_CLOSE: for a hand-over,
            /// which cannot wait for requests to finish.
            fn handOver(conn: *Conn) void {
                conn.lock();
                if (conn.life.isOpen()) if (conn.h3()) |hc| {
                    _ = h.nghttp3_conn_shutdown(hc);
                };
                conn.unlock();
                _ = conn.flush();
                // The GOAWAY out before the CONNECTION_CLOSE.
                conn.ep.txFlush();
                conn.abort();
            }

            /// CONNECTION_CLOSE with H3_NO_ERROR. Locked.
            fn closeGracefully(conn: *Conn) void {
                c.ngtcp2_ccerr_set_application_error(&conn.last_error, h.NGHTTP3_H3_NO_ERROR, null, 0);
                conn.fail();
            }

            /// Closes now, for a shutdown that cannot wait any longer.
            fn abort(conn: *Conn) void {
                conn.lock();
                defer conn.unlock();
                conn.abortLocked();
            }

            fn abortLocked(conn: *Conn) void {
                if (conn.life.isOpen()) {
                    c.ngtcp2_ccerr_set_application_error(&conn.last_error, h.NGHTTP3_H3_NO_ERROR, null, 0);
                    conn.fail();
                }
                _ = conn.enter(.end, .now);
            }

            /// The connection failed or ends: send CONNECTION_CLOSE and
            /// enter the closing period, or go quietly for an idle timeout.
            /// Locked.
            fn fail(conn: *Conn) void {
                if (!conn.life.isOpen()) return;
                if (conn.last_error.type == c.NGTCP2_CCERR_TYPE_IDLE_CLOSE) {
                    _ = conn.enter(.end, .now);
                    return;
                }
                if (c.ngtcp2_conn_in_draining_period2(conn.q) != 0) {
                    _ = conn.enter(.{ .peer_close = conn.periodEnd() }, .now);
                    return;
                }
                var ps: c.ngtcp2_path_storage = undefined;
                c.ngtcp2_path_storage_zero(&ps);
                var pi: c.ngtcp2_pkt_info = undefined;
                var buf: [c.NGTCP2_MAX_UDP_PAYLOAD_SIZE]u8 = undefined;
                const n = ngtcp2.connWriteConnectionClose(conn.q, &ps.path, &pi, &buf, &conn.last_error, now(conn.ep.io));
                // Its clock read after the write, which read one first:
                // ngtcp2 never sees time go back.
                _ = conn.enter(.{ .local_close = conn.periodEnd() }, .now);
                if (n > 0) {
                    conn.close_pkt = conn.ep.gpa.dupe(u8, buf[0..@intCast(n)]) catch &.{};
                    // On the path in use now, which a migration may have
                    // changed since the connection began.
                    const to = Addr.fromNgtcp2(ps.path.remote).ip();
                    const from = Addr.fromNgtcp2(ps.path.local).ip();
                    conn.ep.udp.send(conn.ep.io, to, from, 0, buf[0..@intCast(n)], @intCast(n));
                }
            }

            /// The one place `life` changes (`Life`'s table): the move,
            /// then the streams told (`wake`), then the kick. False when
            /// the table has no move: nothing changes, nothing wakes.
            /// Locked.
            fn enter(conn: *Conn, ev: Life.Event, wake: Wake) bool {
                conn.life = conn.life.next(ev) orelse return false;
                switch (wake) {
                    .now => conn.wakeStreams(),
                    .deferred => conn.wake_pending.store(true, .monotonic),
                    .none => {},
                }
                conn.kick();
                return true;
            }

            /// When a period or drain step that starts now ends: three
            /// PTOs (RFC 9000 §10.2). Locked.
            fn periodEnd(conn: *Conn) u64 {
                return now(conn.ep.io) + 3 * c.ngtcp2_conn_get_pto2(conn.q);
            }

            /// Every stream's handler sees the connection gone.
            fn wakeStreams(conn: *Conn) void {
                for (conn.streams.values()) |s| {
                    s.reset = true;
                    s.wakeAll();
                    if (s.wt_session) |session| session.onChannelEnd(.connection);
                }
                if (conn.wt) |w| w.connectionClosed();
            }

            /// The end: requests finish, the IDs go, the driver's reference
            /// goes. Waits for the request tasks.
            fn finish(conn: *Conn) void {
                const io = conn.ep.io;
                const protection = io.swapCancelProtection(.blocked);
                defer _ = io.swapCancelProtection(protection);
                conn.lock();
                _ = conn.enter(.end, .now);
                // Responses still detached have nobody to go to.
                var i: usize = 0;
                while (i < conn.streams.count()) {
                    const s = conn.streams.values()[i];
                    const before = conn.streams.count();
                    if (s.phase.owns()) {
                        s.reset = true;
                        s.wakeAll();
                        abortDetached(s);
                    }
                    // Freed (and swapped out) by the abort: look at the
                    // same index again.
                    if (conn.streams.count() == before) i += 1;
                }
                conn.unlock();
                conn.group.cancel(io);
                // The owners of parked responses touch their streams until
                // `Parked.release` (they heard of the end above): wait.
                conn.lock();
                while (conn.parked_open != 0) conn.parked_idle.waitUncancelable(io, &conn.mutex);
                conn.unlock();
                conn.forget();
                conn.unref();
            }

            fn finishTask(conn: *Conn) std.Io.Cancelable!void {
                conn.finish();
            }

            // -- The HTTP/3 layer ---------------------------------------

            /// Once 1-RTT keys are there: the control and QPACK streams.
            /// Locked (inside an ngtcp2 callback).
            fn setupHttp3(conn: *Conn) !void {
                if (c.ngtcp2_conn_get_streams_uni_left2(conn.q) < 3) return error.Http3SetupFailed;
                const options = &conn.ep.options;
                const settings = http3Settings(options);
                var hc: ?*h.nghttp3_conn = null;
                if (nghttp3.connServerNew(&hc, &h3_callbacks, &settings, h.nghttp3_mem_default(), conn) != 0) return error.Http3SetupFailed;
                errdefer h.nghttp3_conn_del(hc);
                if (options.webtransport) {
                    // Chrome and Firefox (draft-02), and Safari (draft-07
                    // on), through the nghttp3 fork's extra SETTINGS.
                    if (h.nghttp3_conn_add_extra_setting(hc, webtransport.setting_enable_webtransport, 1) != 0 or
                        h.nghttp3_conn_add_extra_setting(hc, webtransport.setting_max_sessions, 1) != 0)
                        return error.Http3SetupFailed;
                    conn.wt = webtransport.Core.create(conn.ep.gpa, conn.ep.io, conn.q, conn.wtHost(), true, .{}) catch return error.Http3SetupFailed;
                }
                errdefer if (conn.wt) |w| {
                    w.destroy();
                    conn.wt = null;
                };
                const params = c.ngtcp2_conn_get_local_transport_params2(conn.q);
                h.nghttp3_conn_set_max_client_streams_bidi(hc, params.*.initial_max_streams_bidi);
                var ctrl: i64 = 0;
                var enc: i64 = 0;
                var dec: i64 = 0;
                if (c.ngtcp2_conn_open_uni_stream(conn.q, &ctrl, null) != 0) return error.Http3SetupFailed;
                if (h.nghttp3_conn_bind_control_stream(hc, ctrl) != 0) return error.Http3SetupFailed;
                if (c.ngtcp2_conn_open_uni_stream(conn.q, &enc, null) != 0) return error.Http3SetupFailed;
                if (c.ngtcp2_conn_open_uni_stream(conn.q, &dec, null) != 0) return error.Http3SetupFailed;
                if (h.nghttp3_conn_bind_qpack_streams(hc, enc, dec) != 0) return error.Http3SetupFailed;
                conn.proto = .{ .h3 = hc.? };
            }

            /// The nghttp3 connection, once HTTP/3 is set up.
            fn h3(conn: *Conn) ?*h.nghttp3_conn {
                return switch (conn.proto) {
                    .h3 => |hc| hc,
                    .handshaking, .hq => null,
                };
            }

            fn side(conn: *Conn) bridge.Side {
                return .{ .q = conn.q, .h3 = conn.h3(), .last_error = &conn.last_error, .wt = conn.wt };
            }

            fn consume(conn: *Conn, stream_id: i64, n: u64) void {
                bridge.consume(conn.q, stream_id, n);
            }

            /// How much of a request body nobody wants is read and dropped
            /// before the peer is asked to stop (`lingerRead`).
            const linger_max: u64 = 256 * 1024;

            /// The answer is done before the request body: the rest is not
            /// wanted (RFC 9114 §4.1). It is read and dropped, up to
            /// `linger_max`, rather than refused at once with STOP_SENDING:
            /// a peer still sending when STOP_SENDING arrives can fail the
            /// whole call though its response came complete (.NET's HTTP/3
            /// client did, in the gRPC interop's early-status cases). Past
            /// `linger_max`, STOP_SENDING (H3_NO_ERROR). Only while the body
            /// is open (callers check `done` and `reset`). Locked.
            fn lingerRead(conn: *Conn, s: *Stream) void {
                if (s.recv != .open) return;
                s.recv = .lingering;
                // What the handler left unread: dropped, its credit given
                // back so the peer can send the rest and end the stream.
                const left = s.body.len;
                s.body.deinit(&conn.ep.blocks);
                if (left > 0) conn.consume(s.id, left);
                conn.lingered(s, left);
            }

            /// `n` more bytes of an unwanted body were dropped. Locked.
            fn lingered(conn: *Conn, s: *Stream, n: u64) void {
                s.lingered += n;
                if (s.lingered <= linger_max or s.recv == .stopped) return;
                s.recv = .stopped;
                _ = c.ngtcp2_conn_shutdown_stream_read(conn.q, 0, s.id, h.NGHTTP3_H3_NO_ERROR);
            }

            /// The client's Finished has arrived: what it sent can no longer
            /// be a replay. Locked.
            fn handshakeDone(conn: *Conn) bool {
                return c.ngtcp2_conn_get_handshake_completed2(conn.q) != 0;
            }

            // -- hq-interop (HTTP/0.9), for the QUIC interop runner -------

            /// A request line in; once complete, the file it names becomes
            /// the response. Locked (inside an ngtcp2 callback).
            fn hqRecv(conn: *Conn, flags: u32, stream_id: i64, data: []const u8) c_int {
                const gpa = conn.ep.gpa;
                bridge.consume(conn.q, stream_id, data.len);
                const hs = conn.proto.hq.get(stream_id) orelse return 0;
                if (hs.phase != .reading_request) return 0;
                hs.request.appendSlice(gpa, data) catch return c.NGTCP2_ERR_CALLBACK_FAILURE;
                const fin = flags & c.NGTCP2_STREAM_DATA_FLAG_FIN != 0;
                const line_end = std.mem.indexOfScalar(u8, hs.request.items, '\n');
                if (line_end == null and !fin) {
                    if (hs.request.items.len > 4096) _ = c.ngtcp2_conn_shutdown_stream(conn.q, 0, stream_id, 0);
                    return 0;
                }
                const line = std.mem.trim(u8, hs.request.items[0 .. line_end orelse hs.request.items.len], " \r\n");
                hs.response = conn.hqLoad(line) catch |err| blk: {
                    log.debug("hq-interop {s}: {t}", .{ line, err });
                    break :blk &.{};
                };
                hs.phase = .sending;
                conn.kick();
                return 0;
            }

            /// "GET /path": the file at path under the root, or an error.
            fn hqLoad(conn: *Conn, line: []const u8) ![]u8 {
                const root = conn.ep.options.hq_interop_root.?;
                if (!std.mem.startsWith(u8, line, "GET /")) return error.BadRequest;
                const file = line["GET /".len..];
                var parts = std.mem.splitScalar(u8, file, '/');
                while (parts.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".")) return error.BadPath;
                const io = conn.ep.io;
                var dir = try std.Io.Dir.cwd().openDir(io, root, .{});
                defer dir.close(io);
                return dir.readFileAlloc(io, file, conn.ep.gpa, .limited(1 << 30));
            }

            /// Like `bridge.writePacket`, with the hq streams' responses for
            /// data. Locked (inside `flush`).
            fn hqWritePacket(conn: *Conn, p: [*c]c.ngtcp2_path, pi: [*c]c.ngtcp2_pkt_info, dest: [*c]u8, dest_len: usize, ts: u64) c.ngtcp2_ssize {
                var next: usize = 0;
                while (true) {
                    var picked: ?*HqStream = null;
                    var stream_id: i64 = -1;
                    const streams = &conn.proto.hq;
                    while (next < streams.count()) : (next += 1) {
                        const hs = streams.values()[next];
                        if (hs.phase == .sending) {
                            picked = hs;
                            stream_id = streams.keys()[next];
                            break;
                        }
                    }
                    var vec: [1]c.ngtcp2_vec = undefined;
                    var datav: []const c.ngtcp2_vec = &.{};
                    // Unpadded, as `bridge.writePacket`.
                    var flags: u32 = c.NGTCP2_WRITE_STREAM_FLAG_MORE;
                    if (picked) |hs| {
                        const rest = hs.response[hs.sent..];
                        vec[0] = .{ .base = @constCast(rest.ptr), .len = rest.len };
                        datav = &vec;
                        flags |= c.NGTCP2_WRITE_STREAM_FLAG_FIN;
                    }
                    var data_len: c.ngtcp2_ssize = -1;
                    const n = ngtcp2.connWritevStream(conn.q, p, pi, dest[0..dest_len], &data_len, flags, stream_id, datav, ts);
                    if (picked) |hs| if (data_len >= 0) {
                        hs.sent += @intCast(data_len);
                        if (hs.sent == hs.response.len) hs.phase = .done;
                    };
                    if (n < 0) switch (n) {
                        // This one waits for credit or is gone; try the next.
                        c.NGTCP2_ERR_STREAM_DATA_BLOCKED, c.NGTCP2_ERR_STREAM_SHUT_WR => {
                            next += 1;
                            continue;
                        },
                        c.NGTCP2_ERR_WRITE_MORE => continue,
                        else => {
                            c.ngtcp2_ccerr_set_liberr(&conn.last_error, @intCast(n), null, 0);
                            return c.NGTCP2_ERR_CALLBACK_FAILURE;
                        },
                    };
                    return n;
                }
            }

            fn streamOf(conn: *Conn, stream_id: i64) ?*Stream {
                return conn.streams.get(stream_id);
            }

            /// A request's head is complete: give it a task. Locked.
            fn startStream(conn: *Conn, stream: *Stream) void {
                stream.phase = stream.phase.next(.start);
                stream.holders.insert(.handler);
                // The flush waits for its answer (`Stream.unhold`).
                stream.round = conn.round.load(.monotonic);
                stream.holds = true;
                _ = conn.holding.fetchAdd(1, .monotonic);
                // 0-RTT: the handshake's flight and the ACK go at once.
                if (!conn.handshakeDone()) conn.hold_off.store(true, .monotonic);
                _ = conn.tasks.fetchAdd(1, .acq_rel);
                // At the task cap the stream is refused as one with no task
                // to be had: H3_REQUEST_REJECTED, safe for the client to
                // retry (RFC 9114 §4.1.1).
                const adm = &conn.ep.http.admission;
                stream.task_row = adm.currentRow(conn.ep.io);
                const slot = if (stream.task_row) |r| adm.reserveTask(r, .stream) else true;
                const spawned = if (!slot) error.TaskCap else placement.concurrent(&conn.group, conn.ep.io, .local, Stream.run, .{stream});
                if (spawned) |_| {
                    _ = conn.ep.stats.requests.fetchAdd(1, .monotonic);
                } else |err| {
                    _ = conn.tasks.fetchSub(1, .acq_rel);
                    if (slot) if (stream.task_row) |r| adm.releaseTask(conn.ep.io, r);
                    stream.task_row = null;
                    if (err == error.TaskCap)
                        log.debug("HTTP/3: stream {d} refused at the task cap", .{stream.id})
                    else
                        log.err("HTTP/3: no task for stream {d}", .{stream.id});
                    // The handler never started: its hold goes without a
                    // free. QUIC still holds the stream (every caller runs
                    // for one QUIC has not closed), so the lines below
                    // touch a live stream and QUIC's close frees it.
                    stream.holders.remove(.handler);
                    stream.unhold();
                    _ = c.ngtcp2_conn_shutdown_stream(conn.q, 0, stream.id, h.NGHTTP3_H3_REQUEST_REJECTED);
                    conn.kick();
                }
            }

            /// Whether the request's route was registered `no_wait`, to run
            /// inline. Not in 0-RTT, which may wait for the handshake, and
            /// never an extended CONNECT: it is a tunnel, whatever it
            /// routes as. Locked.
            fn noWaitRoute(conn: *Conn, stream: *Stream) bool {
                const ep = conn.ep;
                if (!ep.options.inline_no_wait or stream.early) return false;
                const method = parseMethod(stream.method) orelse return false;
                if (method == .connect) return false;
                return ep.http.router.noWait(method, stream.path);
            }

            /// A `no_wait` request is whole: it runs once the packet is
            /// read (`onPacket`). Locked.
            fn queueInline(conn: *Conn, stream: *Stream) void {
                conn.ready.append(conn.ep.gpa, stream) catch return conn.startStream(stream);
                stream.holders.insert(.handler);
                stream.phase = stream.phase.next(.queue);
            }

            /// After a packet: the `no_wait` requests whose body did not
            /// end in it get a task, as any other request; one reset
            /// meanwhile is let go. Locked.
            fn startAwaiting(conn: *Conn) void {
                defer conn.awaiting.clearRetainingCapacity();
                for (conn.awaiting.items) |stream| {
                    // A stale entry: its body ended within the packet.
                    if (stream.phase != .awaiting_body) continue;
                    if (stream.reset) {
                        // Let go, so a later FIN cannot queue it.
                        stream.phase = stream.phase.next(.start);
                        stream.release(.handler);
                        continue;
                    }
                    conn.startStream(stream);
                }
            }
        };

        /// An hq-interop request: its line in, then the file out.
        const HqStream = struct {
            request: std.ArrayList(u8) = .empty,
            /// The file; stays until the stream closes (ngtcp2 resends
            /// from it until the peer acknowledges).
            response: []u8 = &.{},
            sent: usize = 0,
            phase: enum {
                /// The request line is still arriving.
                reading_request,
                /// The file is loaded and goes out; the FIN rides the write
                /// of its last byte (the only one, if it is empty).
                sending,
                /// All sent, FIN included; the file stays for resends.
                done,
            } = .reading_request,

            fn free(hs: *HqStream, gpa: std.mem.Allocator) void {
                hs.request.deinit(gpa);
                if (hs.response.len > 0) gpa.free(hs.response);
                gpa.destroy(hs);
            }
        };

        // -- A request -------------------------------------------------------

        const Field = struct { name: []const u8, value: []const u8 };

        const Stream = struct {
            conn: *Conn,
            id: i64,
            arena: dusty.LocalArena,
            method: []const u8 = "",
            path: []const u8 = "",
            authority: []const u8 = "",
            headers: std.ArrayList(Field) = .empty,
            /// Request body bytes not yet read by the handler.
            body: bridge.RecvQueue = .{},
            /// Woken when the body changes (data, end, reset), and when the
            /// response has room (acknowledgments, budget, reset, or, under
            /// the path cap, nghttp3 taking queued bytes in `readData`).
            rx: bridge.Signal = .{},
            tx: bridge.Signal = .{},
            waiter: bridge.Budget.Waiter = .{ .signal = undefined },
            /// A WebTransport session on this CONNECT stream with its
            /// capsules parsed as they arrive (`Session.Options.inline_capsules`).
            wt_session: ?*webtransport.Session = null,
            /// The request body's receive side (`Recv`). Locked.
            recv: Recv = .open,
            /// Bytes of an unwanted body dropped so far (`lingerRead`).
            lingered: u64 = 0,
            /// The peer reset the stream, or the connection is gone.
            reset: bool = false,
            /// The task running the handler, published for `cancelHandler`;
            /// taken back under the lock before the task ends. Null for
            /// inline and detached requests (they don't wait).
            task: ?placement.Task = null,
            /// The row of the server's task cap (`max_tasks`) the task
            /// counts against, given back when it ends.
            task_row: ?*dusty.admission.Row = null,
            /// The request's content type says it carries messages (gRPC,
            /// gRPC-Web, Connect streaming): the larger send cap.
            message: bool = false,
            /// Where the request runs: its head, an awaited body, the
            /// endpoint task, or a task; then where a response that outlives
            /// its handler is: detached (`dusty.Detached`, the request and
            /// response live on in the stream's arena), attached, or parked
            /// (`Response._park`: bursts from whichever task has something
            /// to send, no task holding it in between, `H3Parked`).
            /// Locked, but one read (`Phase`).
            phase: Phase = .head,
            /// The request's head came in 0-RTT, before the handshake
            /// completed.
            early: bool = false,
            /// `:protocol`, on an extended CONNECT (RFC 9220).
            protocol: []const u8 = "",
            /// The head's decoded size so far (names, values and 32 bytes a
            /// field, as SETTINGS_MAX_FIELD_SECTION_SIZE counts it).
            head_bytes: u64 = 0,
            /// The head went past `max_field_section_size` or the request's
            /// `max_header_count`: the rest of it is not kept, and the
            /// request is answered 431 without reaching a handler.
            head_too_large: bool = false,
            /// Who still holds the stream (`Holder`); the last `release`
            /// frees it.
            holders: std.EnumSet(Holder) = .initOne(.quic),
            /// The connection's flush waits for this request's answer
            /// (`Conn.holding`), counted in receive round `round`. Only the
            /// stream's task changes it once the task runs.
            holds: bool = false,
            round: u32 = 0,

            // The response.
            response_nv: []h.nghttp3_nv = &.{},
            trailer_nv: []h.nghttp3_nv = &.{},
            /// The response's send side (`Send`). Locked.
            send: Send = .none,
            /// nghttp3 asked for data and got none: resume it on the next.
            deferred: bool = false,
            /// A writer found no room under the cap: the next bytes nghttp3
            /// takes (`readData`) wake it, as well as acknowledgements.
            /// Locked.
            wants_room: bool = false,
            /// The response body until the peer acknowledges it.
            /// Keeps its first block across responses while the stream is
            /// pooled, so a small response takes none from the pool.
            out: bridge.SendQueue = .{ .keep_first = true },
            /// The response's Content-Length, when the head named one:
            /// sizes the body buffer.
            length_hint: ?usize = null,
            /// The response body's buffer (`StreamSink.body`) for a body
            /// past 4 KiB, taken from the endpoint's allocator the first
            /// time the stream needs one and kept while it is pooled: in the arena, a 16 KiB buffer
            /// grew it past `arena_keep` into a node too big for malloc's
            /// slabs, an mmap and munmap per request.
            sink_buf: []u8 = &.{},

            /// Who may still touch the stream; the set (`holders`) empty
            /// means freed, by `release`, the one place a holder goes
            /// (but startStream's spawn failure, which QUIC outlives).
            /// QUIC holds it from creation to its close, the handler from
            /// `startStream`/`queueInline`/an awaited body until `serve`
            /// returns, a response that outlives the handler while its
            /// phase `owns` it (detached, attached or parked; `move`).
            ///
            ///   {quic}                   + handler  -> {quic,handler}
            ///   {quic}                   - quic     -> freed (credit +1)
            ///   {quic,handler}           - quic     -> {handler} (a reset request
            ///                                          keeps its credit until
            ///                                          its handler ends)
            ///   {quic,handler}           - handler  -> {quic}
            ///   {quic,handler}           + response -> {quic,handler,response}
            ///   {quic,handler,response}  - handler  -> {quic,response}
            ///   {quic,handler,response}  - quic     -> {handler,response}
            ///   {quic,handler,response}  - response -> {quic,handler} (ended
            ///                                          inside the handler)
            ///   {quic,response} | {handler,response}
            ///                            - either   -> the other one stays
            ///   {handler} | {response}   - it       -> freed
            ///
            /// Inserting a holder already in the set (queueInline, then
            /// startStream from runInline) and removing one already gone
            /// are no-ops. QUIC never comes back once gone, and a response
            /// takes its hold only while the handler holds the stream.
            const Holder = enum { quic, handler, response };

            /// Where a request runs, from its head through its handler to
            /// the end of a response that outlived the handler:
            ///
            ///   phase \ event  queue     await_body     start    returned  park    attach    end    abort  release
            ///   head           endpoint  awaiting_body  started  -         -       -         -      -      -
            ///   awaiting_body  endpoint  -              started  -         -       -         -      -      -
            ///   endpoint       -         -              started  detached  parked  attached  ended  -      -
            ///   started        -         -              -        -         parked  -         ended  -      -
            ///   detached       -         -              -        -         -       attached  ended  ended  -
            ///   attached       -         -              -        -         -       -         ended  -      -
            ///   parked         -         -              -        -         -       -         -      -      ended
            ///   ended          -         -              -        -         -       -         -      -      -
            ///
            /// The head: `queue`: a `no_wait` request is whole, in
            /// `Conn.ready` (`queueInline`; FIN in the head block, or in the
            /// same packet as the head). `await_body`: a `no_wait` head is
            /// complete with its body still coming, in `Conn.awaiting`.
            /// `start`: it never runs inline from here: `startStream` (a
            /// task, or the task cap's or a failed spawn's
            /// REQUEST_REJECTED), let go in `startAwaiting` on a reset, or
            /// the budget full in `runInline`. `endpoint` is both queued and
            /// running inline (`Conn.ready` membership tells them apart);
            /// `started` covers a task, a refusal and a let-go (`holders`,
            /// `reset` and `task` tell them apart). A later state never
            /// re-enters the head (a let-go stream must not be queued by a
            /// later FIN).
            ///
            /// The handler's end (`dusty.Detached`): `returned`: `serve`
            /// is back with the response detached on the endpoint task, its
            /// owner to `finish` it, moved by `runInline` under the lock it
            /// takes for the handler's release (a task's handler only
            /// parks: `-`, and `run` does not move it).
            /// `park`: `detachedPark` (refused, `error.WriteFailed`, where
            /// `-`: a response detached already cannot park). `attach`: the
            /// response goes on from a task (`detachedAttach`; `Detached`
            /// asserts it was detached, so only from these two). `end`:
            /// `detachedEnd`'s finish of a response that is not parked (or
            /// a park that failed); a parked one's end writes FIN and stays
            /// parked until `release`. `abort`: `abortDetached`, the stream
            /// or the connection gone while the owner has no task and has
            /// not begun to finish (`d.state == .detached`, the owner's
            /// side); an attached task is canceled with the group instead,
            /// and a parked owner hears `peerGone` (`ParkedNotice`).
            /// `release`: `H3Parked.release`. An end that comes while
            /// `serve` still runs (a park that failed, a finish or a release
            /// from inside the handler) is the same `ended`: the handler's
            /// hold goes with `serve`'s caller, as for any answer.
            ///
            /// Holds: the response holds the stream (`.response`) exactly
            /// while the phase `owns` it (detached, attached, parked):
            /// taken on entering, dropped on leaving, in `move`. The
            /// handler's hold is the runner's, let go when `serve` returns
            /// (`runInline`, `run`), whatever the response does; no hold
            /// passes from one to the other.
            ///
            /// Access: every move and every read is under the connection
            /// lock, but one: `detachedEnd` picks the parked end before it
            /// writes (the write takes the lock itself). That read is
            /// stable: only this response's own `finish` moves a phase whose
            /// owner has begun to finish (`abortDetached` skips it), and
            /// everything here runs on the endpoint's executor. `serve`
            /// takes the mode at its entry as a parameter (attach and park
            /// change the phase under the handler). Every move is a cell
            /// here, made through `next`; add a state or a row, not a flag
            /// beside it. The inline phases come last: `inlineWrites` is
            /// one compare.
            const Phase = union(enum(u8)) {
                head,
                awaiting_body,
                started,
                attached,
                parked: *H3Parked,
                ended,
                /// Queued or running inline: writes pass the cap.
                endpoint,
                /// Detached on the endpoint task: its writes too.
                detached: *Exchange,

                const Tag = @typeInfo(Phase).@"union".tag_type.?;

                const Event = union(enum) {
                    queue,
                    await_body,
                    start,
                    returned: *Exchange,
                    park: *H3Parked,
                    attach,
                    end,
                    abort,
                    release,
                };

                fn next(p: Phase, ev: Event) Phase {
                    return switch (p) {
                        .head => switch (ev) {
                            .queue => .endpoint,
                            .await_body => .awaiting_body,
                            .start => .started,
                            .returned, .park, .attach, .end, .abort, .release => p,
                        },
                        .awaiting_body => switch (ev) {
                            .queue => .endpoint,
                            .start => .started,
                            .await_body, .returned, .park, .attach, .end, .abort, .release => p,
                        },
                        .endpoint => switch (ev) {
                            .start => .started,
                            .returned => |ex| .{ .detached = ex },
                            .park => |hp| .{ .parked = hp },
                            .attach => .attached,
                            .end => .ended,
                            .queue, .await_body, .abort, .release => p,
                        },
                        .started => switch (ev) {
                            .park => |hp| .{ .parked = hp },
                            .end => .ended,
                            .queue, .await_body, .start, .returned, .attach, .abort, .release => p,
                        },
                        .detached => switch (ev) {
                            .attach => .attached,
                            .end, .abort => .ended,
                            .queue, .await_body, .start, .returned, .park, .release => p,
                        },
                        .attached => switch (ev) {
                            .end => .ended,
                            .queue, .await_body, .start, .returned, .park, .attach, .abort, .release => p,
                        },
                        .parked => switch (ev) {
                            .release => .ended,
                            .queue, .await_body, .start, .returned, .park, .attach, .end, .abort => p,
                        },
                        .ended => p,
                    };
                }

                /// The response holds the stream (`.response`).
                const owns_stream = std.EnumArray(Tag, bool).init(.{
                    .head = false,
                    .awaiting_body = false,
                    .started = false,
                    .attached = true,
                    .parked = true,
                    .ended = false,
                    .endpoint = false,
                    .detached = true,
                });

                fn owns(p: Phase) bool {
                    return owns_stream.get(@as(Tag, p));
                }

                /// On the endpoint task: writes pass the stream's cap.
                fn inlineWrites(p: Phase) bool {
                    return @backingInt(@as(Tag, p)) >= @backingInt(Tag.endpoint);
                }
            };

            /// The request body's receive side:
            ///
            ///   open -> done                    the body's end (FIN) came
            ///   open -> lingering               the answer is done first: the
            ///                                   rest is read and dropped
            ///                                   (`lingerRead`)
            ///   lingering -> stopped            past `linger_max`: STOP_SENDING
            ///                                   went out (`lingered`)
            ///   lingering | stopped -> done     the FIN came anyway (it may be
            ///                                   in the same read as the bytes
            ///                                   past `linger_max`)
            ///
            /// `done` is final: nothing after it asks whether the body
            /// lingered, and no data follows a FIN. Lingering starts only
            /// from `open` (its callers check `done` and `reset`). Whether
            /// the peer reset the stream is `reset`, which covers the
            /// response too. The values make `dropping` one compare.
            const Recv = enum(u8) {
                open = 0,
                done = 1,
                lingering = 2,
                stopped = 3,

                /// What arrives is read and dropped (lingering, or past it).
                fn dropping(r: Recv) bool {
                    return @backingInt(r) >= @backingInt(Recv.lingering);
                }
            };

            /// The response's send side:
            ///
            ///   none -> submitted               the head went to nghttp3
            ///                                   (`StreamSink.submit`)
            ///   submitted -> ended              the body's end is queued
            ///                                   (`StreamSink.end`, `endConnect`)
            ///   none -> ended_unsubmitted       `end` with no head out yet:
            ///                                   ended, then the head is
            ///                                   submitted, or it never is
            ///                                   (the stream was reset, the
            ///                                   connection gone, nghttp3
            ///                                   refused it)
            ///   ended_unsubmitted -> ended      that submit went through
            ///
            /// All four are real, so this is the old pair of flags named:
            /// bit 0 is "ended", bit 1 "submitted", and each test is one
            /// instruction, as a flag's was.
            const Send = enum(u8) {
                none = 0,
                ended_unsubmitted = 1,
                submitted = 2,
                ended = 3,

                /// The head went to nghttp3.
                fn isSubmitted(t: Send) bool {
                    return @backingInt(t) >= @backingInt(Send.submitted);
                }

                /// The response ended (`end`), its head out or not.
                fn hasEnded(t: Send) bool {
                    return @backingInt(t) & 1 != 0;
                }

                /// After the head's submit: none -> submitted,
                /// ended_unsubmitted -> ended (bit 1 set, an `or`).
                fn submit(t: Send) Send {
                    return @fromBackingInt(@intCast(@backingInt(t) | @backingInt(Send.submitted)));
                }

                /// At `end`: none -> ended_unsubmitted, submitted -> ended
                /// (bit 0 set).
                fn end(t: Send) Send {
                    return @fromBackingInt(@intCast(@backingInt(t) | @backingInt(Send.ended_unsubmitted)));
                }
            };

            /// The most a stream's arena keeps when it goes back to the pool:
            /// a typical request's head and response, so the reset at close
            /// reallocates nothing. Its send queue keeps its first block;
            /// the receive queue keeps nothing.
            const arena_keep = 16 * 1024;

            fn create(conn: *Conn, id: i64) !*Stream {
                const ep = conn.ep;
                if (ep.takeStream()) |s| {
                    const arena = s.arena;
                    const first = s.out.first;
                    const sink_buf = s.sink_buf;
                    s.* = .{ .conn = conn, .id = id, .arena = arena, .sink_buf = sink_buf };
                    s.out.first = first;
                    return s;
                }
                const s = try ep.gpa.create(Stream);
                s.* = .{ .conn = conn, .id = id, .arena = .init(ep.gpa) };
                return s;
            }

            /// Back to the endpoint's pool, or freed when it is full.
            fn free(s: *Stream) void {
                const ep = s.conn.ep;
                const gpa = ep.gpa;
                s.conn.budget.unlink(&s.waiter);
                s.out.deinit(&ep.blocks, &s.conn.budget);
                s.body.deinit(&ep.blocks);
                // One chunk within the limit, as usual, is kept as it is.
                _ = s.arena.reset(.{ .retain_with_limit = arena_keep });
                if (!ep.keepStream(s)) s.destroy(gpa, &ep.blocks);
            }

            fn destroy(s: *Stream, gpa: std.mem.Allocator, blocks: *bridge.BlockPool) void {
                s.out.releaseFirst(blocks);
                gpa.free(s.sink_buf);
                s.arena.deinit();
                gpa.destroy(s);
            }

            /// Drops one holder; the last frees the stream. Locked.
            fn release(s: *Stream, who: Holder) void {
                // Released once: a second would free the stream again.
                std.debug.assert(s.holders.contains(who));
                s.holders.remove(who);
                if (s.holders.count() != 0) return;
                const conn = s.conn;
                if (conn.streams.swapRemove(s.id)) {
                    gauges.add(conn.ep.io, .h3_streams, -1);
                    conn.updateKeepAlive();
                }
                // The client may open another request only now: one it
                // reset still counts while its handler runs.
                _ = c.ngtcp2_conn_extend_max_streams_bidi(conn.q, 1);
                s.free();
            }

            /// A handler-end move (`Phase.next`) with the response's hold:
            /// taken on entering a phase that `owns` the stream, dropped on
            /// leaving one, which may free the stream: the caller's last
            /// use of it, and of what lives in its arena. Locked.
            fn move(s: *Stream, ev: Phase.Event) void {
                const owned = s.phase.owns();
                s.phase = s.phase.next(ev);
                const owns = s.phase.owns();
                if (owns and !owned) s.holders.insert(.response);
                if (owned and !owns) s.release(.response);
            }

            /// The flush need not wait for this request any longer: it has
            /// answered, or waits for something itself (the peer, most
            /// likely, which the flush must let hear from us first).
            fn unhold(s: *Stream) void {
                if (!s.holds) return;
                s.holds = false;
                const conn = s.conn;
                // A later round has started counting afresh.
                if (s.round != conn.round.load(.monotonic)) return;
                const left = conn.holding.fetchSub(1, .monotonic);
                if (left == 0) conn.holding.store(0, .monotonic);
            }

            /// The peer is gone or reset the stream before the response
            /// ended: cancel the handler, so a wait it is in returns
            /// `error.Canceled`. Locked.
            fn cancelHandler(s: *Stream) void {
                if (s.send.hasEnded()) return;
                if (s.task) |t| placement.cancelTask(t);
            }

            fn run(s: *Stream) std.Io.Cancelable!void {
                const conn = s.conn;
                // Last: the driver may free the connection once none run.
                defer _ = conn.tasks.fetchSub(1, .acq_rel);
                // Read before the stream can go (its release, below).
                const task_row = s.task_row;
                defer if (task_row) |r| conn.ep.http.admission.releaseTask(conn.ep.io, r);
                conn.lock();
                s.task = placement.currentTask(conn.ep.io);
                const gone = s.reset;
                conn.unlock();
                defer {
                    s.unhold();
                    conn.lock();
                    // A burst of the response this handler parked may be
                    // under way (or ending: `over` before its last
                    // `finishBurst`) on another task, which owns `task`
                    // now; after the end that task has cleared it.
                    const burst_owns = switch (s.phase) {
                        .parked => |p| p.notice.inBurst() or p.notice == .over,
                        else => false,
                    };
                    if (!burst_owns) s.task = null;
                    // A handler done before the request body is: the rest
                    // is not wanted (RFC 9114 §4.1).
                    if (s.recv != .done and !s.reset) conn.lingerRead(s);
                    s.release(.handler);
                    conn.unlock();
                    conn.kick();
                }
                if (gone) return;
                // A parked response (`.detached`, the only detach a task's
                // handler may do) holds the stream itself (`.response`):
                // the handler's hold goes as for any other.
                _ = s.serve(false) catch |err| return s.failed(err);
            }

            /// A `no_wait` route's request, whole, on the endpoint task.
            fn runInline(s: *Stream) void {
                const conn = s.conn;
                conn.lock();
                const gone = s.reset;
                // An inline answer's writes pass the connection's budget
                // (they cannot wait): once the answers before it filled
                // the budget, it goes to a task, whose writes wait on it.
                // So the budget holds but for one inline body.
                if (!gone and conn.budget.room() == 0) {
                    conn.startStream(s);
                    conn.unlock();
                    return;
                }
                conn.unlock();
                var detached: ?*Exchange = null;
                if (!gone) {
                    _ = conn.ep.stats.served_inline.fetchAdd(1, .monotonic);
                    _ = conn.ep.stats.requests.fetchAdd(1, .monotonic);
                    detached = s.serve(true) catch |err| blk: {
                        s.failed(err) catch {
                            // The endpoint task itself is canceled: it stops
                            // reading once these requests are done.
                            conn.ep.io.recancel();
                        };
                        break :blk null;
                    };
                }
                conn.lock();
                // Detached: it becomes `detached` and holds the stream
                // itself; over already (a park that failed, a finish or a
                // release inside the handler) or parked, it is where it
                // is. One lock with the handler's release: no yield since
                // the handler returned.
                if (detached) |ex| s.move(.{ .returned = ex });
                // Read before the release, which may free the stream.
                const owned = s.phase.owns();
                s.release(.handler);
                conn.unlock();
                // A response that outlives the handler holds the stream
                // itself, and is kicked as it goes on.
                if (!owned) conn.kick();
            }

            /// What a handler's error means for its stream.
            /// `error.Canceled` to pass on.
            fn failed(s: *Stream, err: anyerror) error{Canceled}!void {
                const conn = s.conn;
                if (err == error.Canceled) {
                    s.resetStream(h.NGHTTP3_H3_REQUEST_CANCELLED);
                    return error.Canceled;
                }
                // `Response.abort`: the reset is the abort.
                if (err == error.ResponseAborted) {
                    log.debug("HTTP/3 stream {d}: response aborted", .{s.id});
                    s.resetStream(h.NGHTTP3_H3_REQUEST_CANCELLED);
                    return;
                }
                conn.lock();
                const gone = s.reset;
                conn.unlock();
                if (gone) {
                    log.debug("HTTP/3 stream {d} reset: {t}", .{ s.id, err });
                } else {
                    log.err("HTTP/3 stream {d}: {t}", .{ s.id, err });
                    s.resetStream(h.NGHTTP3_H3_INTERNAL_ERROR);
                }
            }

            fn setTimeout(context: *anyopaque, _: std.Io, timeout: std.Io.Timeout) void {
                const timer: *zio.AutoCancel = @ptrCast(@alignCast(context));
                timer.setClock(.fromStd(timeout), .fromStdTimeout(timeout));
            }

            /// Whether the task's cancel was this timer's (consumed if so).
            fn claimTimeout(context: *anyopaque) bool {
                const timer: *zio.AutoCancel = @ptrCast(@alignCast(context));
                return timer.check(error.Canceled);
            }

            fn resetStream(s: *Stream, code: u64) void {
                const conn = s.conn;
                conn.lock();
                defer conn.unlock();
                if (s.reset) return;
                s.reset = true;
                s.wakeAll();
                _ = c.ngtcp2_conn_shutdown_stream(conn.q, 0, s.id, code);
                conn.kick();
            }

            /// `inline_mode`: on the endpoint task (a `no_wait` route),
            /// with no request timeout, whose timer would cancel that task;
            /// its response may be detached (`dusty.Detached`), and then the
            /// stream is held until it is finished. Returns the exchange of
            /// a detached response, for the caller to move (`.returned`);
            /// on a task, only a park detaches, and it has moved already.
            fn serve(s: *Stream, inline_mode: bool) !?*Exchange {
                const conn = s.conn;
                const ep = conn.ep;
                const server = ep.http;
                const arena = s.arena.allocator();
                const io = ep.io;

                // `timeout.request` bounds the whole exchange, as on HTTP/1.1
                // and HTTP/2; a handler may move it (`Request.setTimeout`).
                // Running out cancels the task, which resets the stream.
                var timer: zio.AutoCancel = .init;
                defer timer.clear();
                if (!inline_mode) if (server.config.timeout.request) |d| setTimeout(&timer, io, .{ .duration = .{ .raw = d, .clock = .awake } });

                // On the stack (warm, no allocation); `detachedRelocate`
                // moves it to the stream's arena if the handler detaches.
                var on_stack: Exchange = undefined;
                const ex: *Exchange = &on_stack;
                const request = &ex.request;
                request.* = .{
                    .arena = arena,
                    .io = io,
                    ._parser = undefined,
                    ._transport = undefined,
                    ._config = server.config.request,
                    .listener = &ep.listener,
                    .secure = true,
                    .version_major = 3,
                    .version_minor = 0,
                    .drain = &server.draining,
                    ._drain_hooks = &server.drain_hooks,
                    ._timeout_context = if (inline_mode) null else &timer,
                    ._set_timeout = if (inline_mode) null else setTimeout,
                    ._claim_timeout = if (inline_mode) null else claimTimeout,
                    // Its entry table is never read past `len`: not zeroed.
                    .session = undefined,
                };
                request.session._empty();
                const body_reader = &ex.body_reader;
                body_reader.* = .init(s);
                request._body_source = .{ .reader = &body_reader.interface, .err = BodyReader.errorOf };

                const sink_state = &ex.sink_state;
                sink_state.* = .{ .stream = s };
                const response = &ex.response;
                response.* = try dusty.Response._initSink(arena, io, sink_state.sink(), server.config.response.max_header_count);
                server.configureResponse(response);
                // A detached response is its owner's (or over already, a
                // park that failed having handled the error), whatever the
                // handler returned: the stack copy is not freed here.
                defer if (response._detachment() == null) response.deinit();
                response._request = request;
                request._response = response;
                // On the endpoint task the response may detach; on its own
                // task only to be parked (an event stream, `Response._park`).
                response._offerDetach(&detach_engine, ex, if (inline_mode) .full else .park_only);

                if (s.head_too_large) {
                    response.status = .request_header_fields_too_large;
                    try response.write();
                    return null;
                }
                if (s.method.len == 0 or s.path.len == 0) {
                    response.status = .bad_request;
                    {
                        try response.write();
                        return null;
                    }
                }
                request.method = parseMethod(s.method) orelse {
                    response.status = .not_implemented;
                    {
                        try response.write();
                        return null;
                    }
                };
                if (request.method == .connect) {
                    // A plain CONNECT (a proxy's tunnel) is not served.
                    if (s.protocol.len == 0) {
                        response.status = .not_implemented;
                        {
                            try response.write();
                            return null;
                        }
                    }
                    // An extended CONNECT (RFC 9220; nghttp3 has checked
                    // its pseudo-headers) is routed as the GET that the
                    // HTTP/1.1 upgrade it replaces would be, as over
                    // HTTP/2.
                    request.method = .get;
                    request.protocol = s.protocol;
                    // A WebTransport session: `anole.webtransport.accept`
                    // finds the connection's WebTransport here.
                    if (conn.wt) |w| if (isWebTransport(s.protocol))
                        try request.setLocal(webtransport.local_key, webtransport.Connect{ .core = w, .session_id = s.id });
                }
                response.head = request.method == .head;
                request.url = s.path;

                // 0-RTT (RFC 8470 §3): what came in early data may be a
                // replay until the handshake completes, which a replay
                // never does. Safe methods run now and say so with
                // `Early-Data: 1`, as a proxy would; the rest wait.
                conn.lock();
                var early = s.early and !conn.handshakeDone();
                conn.unlock();
                // A WebSocket or WebTransport session (an extended
                // CONNECT, routed as a GET) waits too: what runs on it is
                // anything but a safe request.
                if (early and (!early_data.isSafe(request.method) or request.protocol != null)) {
                    _ = ep.early_held.fetchAdd(1, .monotonic);
                    try s.awaitHandshake();
                    early = false;
                }

                request.headers = dusty.Headers.init(arena, server.config.request.max_header_count) catch return error.OutOfMemory;
                var too_many = false;
                for (s.headers.items) |f| request.headers.addRequestField(arena, f.name, f.value) catch |err| switch (err) {
                    error.TooManyHeaders => {
                        too_many = true;
                        break;
                    },
                    error.OutOfMemory => return error.OutOfMemory,
                };
                // One host, from `:authority` when it is there (RFC 9114
                // §4.3.1), as over HTTP/2: a `host` field naming another
                // makes the request malformed. nghttp3 has already refused
                // a second or empty `host`, an empty `:authority`, and a
                // request with neither; a `host` alone is the authority.
                const host = request.headers.get("Host");
                const named: ?[]const u8 = if (s.authority.len > 0) s.authority else host;
                if (!too_many) if (named) |authority| {
                    // The authority is host[:port], as HTTP/1.1 takes a Host.
                    if (!dusty.isHost(authority) or (host != null and !std.ascii.eqlIgnoreCase(host.?, authority))) {
                        response.status = .bad_request;
                        {
                            try response.write();
                            return null;
                        }
                    }
                    if (host == null) request.headers.add("Host", authority) catch {
                        too_many = true;
                    };
                };
                if (!too_many and early) {
                    _ = ep.early_served.fetchAdd(1, .monotonic);
                    if (request.headers.get(early_data.header) == null) request.headers.put(early_data.header, "1") catch {
                        too_many = true;
                    };
                }
                if (too_many) {
                    response.status = .request_header_fields_too_large;
                    {
                        try response.write();
                        return null;
                    }
                }
                request._applyEntityHeaders();
                if (server.config.request.max_content_length) |max| {
                    if (request.content_length) |len| if (len > max) {
                        response.status = .payload_too_large;
                        response.content_type = .text;
                        response.body = "413 Content Too Large\n";
                        {
                            try response.write();
                            return null;
                        }
                    };
                }
                // Where the client is now: a migration moves it.
                conn.lock();
                const peer = Addr.fromNgtcp2(c.ngtcp2_conn_get_path2(conn.q).*.remote).ip();
                request.peer_certificate = quic_tls.peerCertificate(conn.ssl);
                conn.unlock();
                server.applyForwardedFrom(request, peer);
                server.applyRequestIdHeader(request);
                // The client is on our TLS, whatever proxies say.
                request.secure = true;

                if (request.headers.get("Expect")) |expect| {
                    if (std.ascii.eqlIgnoreCase(expect, "100-continue")) {
                        conn.lock();
                        request._expects_continue = s.recv != .done;
                        conn.unlock();
                    } else {
                        response.status = .expectation_failed;
                        {
                            try response.write();
                            return null;
                        }
                    }
                }

                const dispatched = server.dispatch(request, response);
                // Detached: not written here; the caller moves it.
                if (response._detachment()) |d| return exchangeOf(d);
                dispatched catch |err| switch (err) {
                    error.ReadFailed => return body_reader.err orelse error.Unexpected,
                    error.WriteFailed => return sink_state.err orelse error.Unexpected,
                    else => |e| return e,
                };
                try response.write();
                return null;
            }

            /// Every byte of the response body is queued and handed to
            /// nghttp3. Locked.
            fn allSent(s: *const Stream) bool {
                return s.out.allSent();
            }

            /// Wakes this stream's waiters (reader and writer). The
            /// connection's own are woken by `Conn.kick`.
            fn wakeAll(s: *Stream) void {
                const io = s.conn.ep.io;
                s.rx.notify(io);
                s.tx.notify(io);
            }

            /// The send cap of this stream's queue: fixed for a message
            /// stream, else following the connection's path
            /// (`bridge.pathCap`). Locked.
            fn sendCap(s: *const Stream) usize {
                if (!s.usesPathCap()) return message_cap;
                return bridge.pathCapOf(&s.out, s.conn.budget.max);
            }

            /// Whether the send cap follows the path. Only then does
            /// nghttp3 taking queued bytes (`readData`) make room: a fixed
            /// cap counts what is unacknowledged, sent or not.
            fn usesPathCap(s: *const Stream) bool {
                return !(s.protocol.len > 0 or s.message);
            }

            /// Tells nghttp3 there is more of the body, if it was waiting
            /// for some. Locked.
            fn resume_(s: *Stream) void {
                if (!s.deferred) return;
                s.deferred = false;
                if (s.conn.h3()) |hc| _ = h.nghttp3_conn_resume_stream(hc, s.id);
            }

            /// Waits for `signal` to change after `seen`. Unlocked.
            fn wait(s: *Stream, signal: *bridge.Signal, seen: u32) std.Io.Cancelable!void {
                if (s.holds) {
                    // The flush must not wait for a request that waits
                    // for it; the kick lets a holding driver go on.
                    s.unhold();
                    s.conn.kick();
                    return;
                }
                try signal.wait(s.conn.ep.io, seen);
            }

            /// Waits until the handshake completes; fails if the stream or
            /// the connection goes first (a replayed 0-RTT flight: its
            /// connection never completes). Unlocked.
            fn awaitHandshake(s: *Stream) !void {
                const conn = s.conn;
                while (true) {
                    const seen = conn.gen.epoch();
                    conn.lock();
                    const done = conn.handshakeDone();
                    const gone = s.reset;
                    conn.unlock();
                    if (done) return;
                    if (gone) return error.ConnectionResetByPeer;
                    try s.wait(&conn.gen, seen);
                }
            }
        };

        /// One request and its response, with what they point at: on the
        /// handler's stack, or in the stream's arena for a request that
        /// runs on the endpoint task, whose response may be detached.
        const Exchange = struct {
            request: dusty.Request,
            response: dusty.Response,
            sink_state: StreamSink,
            body_reader: BodyReader,
        };

        /// How a detached response is finished, attached to a task, or let
        /// go (`dusty.Detached`).
        const detach_engine: dusty.Detached.Engine = .{ .relocate = detachedRelocate, .end = detachedEnd, .attach = detachedAttach, .enter = detachedEnter, .park = detachedPark };

        /// The exchange, from the endpoint's stack into the stream's
        /// arena, its pointers into itself moved along.
        fn detachedRelocate(d: *dusty.Detached) error{OutOfMemory}!*anyopaque {
            const old = exchangeOf(d);
            const ex = try old.response.arena.create(Exchange);
            ex.* = old.*;
            // The body's share of the buffer budget moves with the request:
            // `Server.dispatch` then gives back nothing of the old one, and
            // the end of the exchange gives back what the copy holds (a body
            // read after the handler returned included).
            old.request._body_held = .{};
            ex.request._response = &ex.response;
            ex.response._request = &ex.request;
            ex.request._body_source = .{ .reader = &ex.body_reader.interface, .err = BodyReader.errorOf };
            ex.response._sink = ex.sink_state.sink();
            // A task's request timer lives on the task's stack.
            ex.request._timeout_context = null;
            ex.request._set_timeout = null;
            ex.request._claim_timeout = null;
            d.request = &ex.request;
            d.response = &ex.response;
            return ex;
        }

        fn exchangeOf(d: *dusty.Detached) *Exchange {
            return @ptrCast(@alignCast(d.engine_ctx));
        }

        /// Writes the response (or handles `result`'s error as a handler's),
        /// then lets go of the stream. On the endpoint's executor: the
        /// owner's task, or the task `detachedAttach` was for.
        fn detachedEnd(d: *dusty.Detached, result: anyerror!void) void {
            const ex = exchangeOf(d);
            ex.request._body_held.release();
            const s = ex.sink_state.stream;
            const conn = s.conn;
            // Unlocked (`Phase`): only this finish moves a parked phase
            // before the release, and the write below takes the lock.
            if (s.phase == .parked) {
                // The end of a parked response: FIN after what was queued
                // (or the failure's reset). The park keeps the stream until
                // the owner's `Parked.release`.
                if (result) |_| {
                    StreamSink.end(@ptrCast(&ex.sink_state), if (ex.response.trailers) |*t| t else null) catch {};
                } else |err| s.failed(err) catch {};
                ex.response.deinit();
                conn.kick();
                return;
            }
            if (result) |_| {
                ex.response.write() catch |err| s.failed(err) catch {};
            } else |err| s.failed(err) catch {};
            ex.response.deinit();
            conn.lock();
            const was = s.phase;
            // A park that failed on a handler's task: that task still runs
            // and reads the rest of the body when it ends.
            if (was != .started and s.recv != .done and !s.reset) conn.lingerRead(s);
            // May free the stream, `ex` with it.
            s.move(.end);
            conn.unlock();
            conn.kick();
            // Last: the driver may free the connection once no task runs.
            if (was == .attached) _ = conn.tasks.fetchSub(1, .acq_rel);
        }

        /// The response goes on from a task, in the connection's group:
        /// its body writes may now wait for the peer. Spawned under the
        /// lock `finish` aborts every still-detached response under before
        /// it cancels the group, so an attach always comes before that and
        /// its task is joined by the cancel: never refused, even once the
        /// state is `.closed` (refusing there would leave the owner outside
        /// the group while `finish` frees the connection). Counted first:
        /// on a spawn error `detachedEnd` undoes it when the owner's
        /// `finish` ends the request.
        fn detachedAttach(d: *dusty.Detached, spawn: dusty.Detached.Spawn) dusty.Detached.AttachError!void {
            const ex = exchangeOf(d);
            const s = ex.sink_state.stream;
            const conn = s.conn;
            conn.lock();
            defer conn.unlock();
            // Taken back at its end (`detachedEnd`, from the phase).
            _ = conn.tasks.fetchAdd(1, .acq_rel);
            s.move(.attach);
            return spawn.into(&conn.group, conn.ep.io);
        }

        fn detachedEnter(_: *dusty.Detached) void {}

        /// The stream or its connection ended with the response still
        /// detached (not attached): the owner hears of it, and the stream
        /// is let go. Locked.
        fn abortDetached(s: *Stream) void {
            switch (s.phase) {
                .parked => |p| p.peerGone(),
                .detached => |ex| {
                    const d = ex.response._detachment().?;
                    // Its owner has begun to finish it.
                    if (d.state != .detached) return;
                    d.abort();
                    ex.request._body_held.release();
                    ex.response.deinit();
                    // May free the stream, `ex` with it.
                    s.move(.abort);
                },
                .head, .awaiting_body, .started, .attached, .ended, .endpoint => {},
            }
        }

        /// A parked response (`Response._park`; design-realtime §3.4): its
        /// head is out, its handler has returned, and whichever task has
        /// something to send (an SSE subscriber's sender, say) writes to it
        /// in bursts. Between bursts it costs this object and the stream,
        /// no task: what a burst queues goes out through the endpoint's
        /// driver (`Conn.kick`), and the peer leaving reaches the owner
        /// from the QUIC callbacks (`peerGone`). The stream and the
        /// connection live until the owner's `release`.
        const H3Parked = struct {
            parked: dusty.Parked = .{ .vtable = &vtable },
            s: *Stream,
            ex: *Exchange,
            d: *dusty.Detached,
            owner: dusty.Parked.Owner,
            /// Under the connection's lock. The stream's own `reset`
            /// is checked next to it.
            notice: dusty.ParkedNotice = .idle,

            const vtable: dusty.Parked.VTable = .{
                .begin = begin,
                .write = write,
                .endBurst = endBurst,
                .end = end,
                .abort = abort,
                .release = release,
            };

            fn of(p: *dusty.Parked) *H3Parked {
                return @alignCast(@fieldParentPtr("parked", p));
            }

            fn begin(p: *dusty.Parked) bool {
                const self = of(p);
                const conn = self.s.conn;
                conn.lock();
                defer conn.unlock();
                if (self.s.reset or !self.notice.begin()) return false;
                // A reset cancels the burst's task (`cancelHandler`).
                self.s.task = placement.currentTask(conn.ep.io);
                return true;
            }

            /// Copies `parts` into the stream's send queue (waiting past
            /// its cap for room), then one kick.
            fn write(p: *dusty.Parked, parts: []const []const u8) dusty.Parked.WriteError!void {
                const self = of(p);
                const conn = self.s.conn;
                conn.lock();
                const over = self.notice == .over or self.s.reset;
                conn.unlock();
                if (over) return error.Gone;
                const sink_state = &self.ex.sink_state;
                sink_state.putParts(parts) catch {
                    if (sink_state.err) |e| switch (e) {
                        error.Canceled => return error.Canceled,
                        error.SystemResources => return error.SystemResources,
                        else => {},
                    };
                    return error.Gone;
                };
            }

            /// Ends the burst `begin` started; a `gone` that came during
            /// it is delivered now.
            fn finishBurst(self: *H3Parked) void {
                const conn = self.s.conn;
                conn.lock();
                self.s.task = null;
                const deliver = self.notice.endBurst();
                conn.unlock();
                if (deliver) self.owner.gone(self.owner.ctx);
            }

            fn endBurst(p: *dusty.Parked) void {
                of(p).finishBurst();
            }

            fn end(p: *dusty.Parked) void {
                const self = of(p);
                const conn = self.s.conn;
                conn.lock();
                const already = self.notice.finish();
                const reset = self.s.reset;
                conn.unlock();
                // The middleware finishers, then FIN (`detachedEnd`).
                if (!already and !reset) self.d.finish({});
                self.finishBurst();
            }

            fn abort(p: *dusty.Parked) void {
                const self = of(p);
                const conn = self.s.conn;
                conn.lock();
                _ = self.notice.finish();
                conn.unlock();
                self.s.resetStream(h.NGHTTP3_H3_REQUEST_CANCELLED);
                self.finishBurst();
            }

            /// The stream was reset or the connection is gone. Locked;
            /// never waits.
            fn peerGone(self: *H3Parked) void {
                // A burst running was canceled with the stream
                // (`cancelHandler`): `endBurst` tells the owner.
                if (self.notice.peerGone() == .tell) self.owner.gone(self.owner.ctx);
            }

            fn release(p: *dusty.Parked) void {
                const self = of(p);
                const s = self.s;
                const conn = s.conn;
                self.ex.request._body_held.release();
                self.ex.response.deinit();
                conn.lock();
                defer conn.unlock();
                // Let go before it ended (the owner gave up on a stream the
                // peer still has open): reset it, so QUIC closes it.
                if (!s.send.hasEnded() and s.holders.contains(.quic)) {
                    s.reset = true;
                    s.wakeAll();
                    _ = c.ngtcp2_conn_shutdown_stream(conn.q, 0, s.id, h.NGHTTP3_H3_REQUEST_CANCELLED);
                } else if (s.recv != .done and !s.reset and s.holders.contains(.quic)) {
                    conn.lingerRead(s);
                }
                conn.parked_open -= 1;
                _ = conn.tasks.fetchSub(1, .acq_rel);
                // May free the stream, `self` with it.
                s.move(.release);
                conn.kick();
                if (conn.parked_open == 0) conn.parked_idle.broadcast(conn.ep.io);
            }
        };

        /// `Detached.Engine.park`: the exchange is relocated, the head is
        /// recorded by the caller next; the body goes to the stream's queue
        /// in bursts from now on.
        fn detachedPark(d: *dusty.Detached, parked_owner: dusty.Parked.Owner) error{ OutOfMemory, WriteFailed }!*dusty.Parked {
            const ex = exchangeOf(d);
            const s = ex.sink_state.stream;
            const conn = s.conn;
            const p = try ex.response.arena.create(H3Parked);
            p.* = .{ .s = s, .ex = ex, .d = d, .owner = parked_owner };
            conn.lock();
            defer conn.unlock();
            if (s.reset) return error.WriteFailed;
            // Bursts run on tasks, which may wait for the peer: the stream's
            // cap applies (not a `no_wait` request's queue past it).
            s.move(.{ .park = p });
            if (s.phase != .parked) return error.WriteFailed;
            // Its handler has answered as far as the flush is concerned.
            s.unhold();
            conn.parked_open += 1;
            // The connection ends on a finisher task, which waits for the
            // release (`Conn.finish`).
            _ = conn.tasks.fetchAdd(1, .acq_rel);
            return &p.parked;
        }

        fn isWebTransport(protocol: []const u8) bool {
            // "webtransport" in draft-02 (Chrome, Firefox) and up to
            // draft-14, "webtransport-h3" since draft-15.
            return std.mem.eql(u8, protocol, "webtransport") or std.mem.eql(u8, protocol, "webtransport-h3");
        }

        fn parseMethod(name: []const u8) ?dusty.Method {
            var lower: [16]u8 = undefined;
            if (name.len == 0 or name.len > lower.len) return null;
            return std.meta.stringToEnum(dusty.Method, std.ascii.lowerString(&lower, name));
        }

        /// The request body, from the stream's queue. Gives the stream its
        /// flow-control credit back as the handler reads.
        const BodyReader = struct {
            stream: *Stream,
            interface: std.Io.Reader,
            err: ?ReadError = null,

            fn init(stream: *Stream) BodyReader {
                return .{ .stream = stream, .interface = .{
                    .vtable = &.{ .stream = streamFn },
                    .buffer = &.{},
                    .seek = 0,
                    .end = 0,
                } };
            }

            fn errorOf(r: *std.Io.Reader) ?ReadError {
                const self: *BodyReader = @alignCast(@fieldParentPtr("interface", r));
                return self.err;
            }

            fn streamFn(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
                const self: *BodyReader = @alignCast(@fieldParentPtr("interface", r));
                const s = self.stream;
                const conn = s.conn;
                const dest = limit.slice(try w.writableSliceGreedy(1));
                if (dest.len == 0) return 0;
                while (true) {
                    const seen = s.rx.epoch();
                    conn.lock();
                    if (s.body.len > 0) {
                        const n = s.body.take(&conn.ep.blocks, dest);
                        if (!s.reset) conn.consume(s.id, n);
                        conn.unlock();
                        conn.kick();
                        w.advance(n);
                        return n;
                    }
                    const done = s.recv == .done;
                    const reset = s.reset;
                    conn.unlock();
                    if (done) return error.EndOfStream;
                    if (reset) return self.fail(error.ConnectionResetByPeer);
                    s.wait(&s.rx, seen) catch return self.fail(error.Canceled);
                }
            }

            fn fail(self: *BodyReader, err: ReadError) std.Io.Reader.StreamError {
                self.err = err;
                return error.ReadFailed;
            }
        };

        /// Tests only: how often a response body's buffered bytes were
        /// handed to a stream (`StreamSink`'s drains and flushes), so a test
        /// can tell the body buffer's size from the hand-offs a body took.
        pub var test_sink_handoffs: std.atomic.Value(usize) = .init(0);

        /// Tests only: how many streams took a body buffer of their own
        /// (`Stream.sink_buf`).
        pub var test_sink_bufs: std.atomic.Value(usize) = .init(0);

        /// The response side of a stream, for `Response.initSink`.
        const StreamSink = struct {
            stream: *Stream,
            writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain, .flush = flushFn }, .buffer = &.{} },
            err: ?SendError = null,

            fn sink(self: *StreamSink) dusty.Sink {
                return .{ .ptr = self, .vtable = &.{
                    .head = head,
                    .interim = interim,
                    .body = body,
                    .end = end,
                    .writeError = writeError,
                    .peerGone = peerGone,
                } };
            }

            fn fromPtr(ptr: *anyopaque) *StreamSink {
                return @ptrCast(@alignCast(ptr));
            }

            fn fail(self: *StreamSink, err: SendError) std.Io.Writer.Error {
                self.err = err;
                return error.WriteFailed;
            }

            /// Records the head; it goes out with the first body bytes, a
            /// flush, or the end.
            fn head(ptr: *anyopaque, status: dusty.Status, headers: *const dusty.Headers, content_length: ?usize) std.Io.Writer.Error!void {
                const self = fromPtr(ptr);
                const s = self.stream;
                const arena = s.arena.allocator();
                // The status, every header, and a length: one allocation.
                const nv = arena.alloc(h.nghttp3_nv, headers.count() + 2) catch return self.fail(error.SystemResources);
                var n: usize = 0;
                nv[n] = field(":status", statusText(arena, status) catch return self.fail(error.SystemResources));
                n += 1;
                var has_length = false;
                var it = headers.iterator();
                while (it.next()) |entry| {
                    // RFC 9114 §4.2: connection-specific fields are malformed.
                    if (isConnectionSpecific(entry.key)) continue;
                    if (std.ascii.eqlIgnoreCase(entry.key, "content-length")) has_length = true;
                    nv[n] = field(lowerName(arena, entry.key) catch return self.fail(error.SystemResources), entry.value);
                    n += 1;
                }
                s.length_hint = content_length;
                if (!has_length and statusHasLength(status)) {
                    if (content_length) |len| {
                        const text = std.fmt.allocPrint(arena, "{d}", .{len}) catch return self.fail(error.SystemResources);
                        nv[n] = field("content-length", text);
                        n += 1;
                    }
                }
                s.response_nv = nv[0..n];
            }

            fn interim(ptr: *anyopaque, status: dusty.Status) std.Io.Writer.Error!void {
                const self = fromPtr(ptr);
                const s = self.stream;
                const conn = s.conn;
                var status_buf: [3]u8 = undefined;
                const text = std.fmt.bufPrint(&status_buf, "{d}", .{@backingInt(status)}) catch unreachable;
                const nva = [_]h.nghttp3_nv{field(":status", text)};
                conn.lock();
                defer conn.unlock();
                if (s.reset) return self.fail(error.ConnectionResetByPeer);
                const hc = conn.h3() orelse return self.fail(error.ConnectionResetByPeer);
                if (h.nghttp3_conn_submit_info(hc, s.id, &nva, nva.len) != 0) return self.fail(error.Unexpected);
                conn.kick();
            }

            fn body(ptr: *anyopaque) *std.Io.Writer {
                const self = fromPtr(ptr);
                // Sized once the head is recorded, as it names the length.
                // Before that the writer only goes to `Response.sendHeader`
                // (which a sink's head ignores), or takes a whole body in
                // memory, which needs no buffer. `Response.stream` asks
                // again once the head is in, on the handler's task: the
                // arena is not thread-safe, and a WebSocket's first frame
                // may be written from a task on another executor.
                if (self.writer.buffer.len == 0 and self.stream.response_nv.len != 0) {
                    // A known length needs no more; at least a little, so
                    // that a body written in pieces is not sent in pieces.
                    // Up to 16 KiB for a known length (a file read into it
                    // takes a quarter of the reads 4 KiB would); 4 KiB for
                    // a stream of unknown length.
                    // Past 4 KiB the buffer is the stream's own
                    // (`Stream.sink_buf`), taken once and kept while the
                    // stream is pooled; up to 4 KiB it comes from the arena
                    // as before, so a long-lived stream (SSE, a CONNECT
                    // stream) holds no more than it needs. A stream that
                    // already has its buffer uses it.
                    const s = self.stream;
                    const size = if (s.length_hint) |n| std.math.clamp(n, 256, known_length_max) else 4096;
                    if (s.sink_buf.len == 0 and size > 4096) {
                        s.sink_buf = s.conn.ep.gpa.alloc(u8, known_length_max) catch &.{};
                        if (builtin.is_test and s.sink_buf.len != 0) _ = test_sink_bufs.fetchAdd(1, .monotonic);
                    }
                    self.writer.buffer = if (s.sink_buf.len >= size) s.sink_buf[0..size] else s.arena.allocator().alloc(u8, size) catch &.{};
                }
                return &self.writer;
            }

            /// Submits the head, with the body reader, once. Locked.
            fn submit(self: *StreamSink) std.Io.Writer.Error!void {
                const s = self.stream;
                const conn = s.conn;
                if (s.send.isSubmitted()) return;
                if (s.reset) return self.fail(error.ConnectionResetByPeer);
                const hc = conn.h3() orelse return self.fail(error.ConnectionResetByPeer);
                const reader: h.nghttp3_data_reader = .{ .read_data = readData };
                const rv = h.nghttp3_conn_submit_response(hc, s.id, s.response_nv.ptr, s.response_nv.len, &reader);
                if (rv != 0) {
                    log.debug("nghttp3_conn_submit_response: {s}", .{h.nghttp3_strerror(rv)});
                    return self.fail(error.ConnectionResetByPeer);
                }
                s.send = s.send.submit();
                conn.kick();
            }

            /// The size of a stream's body buffer (`Stream.sink_buf`): the
            /// most a body of known length gets of it. Just under 16 KiB:
            /// Zig's malloc adds a 16 B header, and 16 KiB plus that would
            /// take a 32 KiB slot of the SmpAllocator; three of these still
            /// carry a 47 KiB file.
            const known_length_max = 16 * 1024 - 64;

            fn flushFn(w: *std.Io.Writer) std.Io.Writer.Error!void {
                const self: *StreamSink = @alignCast(@fieldParentPtr("writer", w));
                if (builtin.is_test) _ = test_sink_handoffs.fetchAdd(1, .monotonic);
                try self.put(w.buffered());
                w.end = 0;
                const conn = self.stream.conn;
                conn.lock();
                defer conn.unlock();
                try self.submit();
                // The handler wants what it wrote sent now (an event of a
                // stream, say): the flush need not wait for it.
                self.stream.unhold();
                conn.kick();
            }

            fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
                const self: *StreamSink = @alignCast(@fieldParentPtr("writer", w));
                if (builtin.is_test) _ = test_sink_handoffs.fetchAdd(1, .monotonic);
                try self.put(w.buffered());
                w.end = 0;
                var n: usize = 0;
                if (data.len > 0) {
                    for (data[0 .. data.len - 1]) |bytes| {
                        try self.put(bytes);
                        n += bytes.len;
                    }
                    const pattern = data[data.len - 1];
                    for (0..splat) |_| {
                        try self.put(pattern);
                        n += pattern.len;
                    }
                }
                return n;
            }

            /// Copies body bytes into the stream's queue, waiting while the
            /// stream (or the connection) holds as much unacknowledged as
            /// its cap allows. A `no_wait` request on the endpoint task
            /// never waits: its bytes go in past the cap.
            fn put(self: *StreamSink, bytes: []const u8) std.Io.Writer.Error!void {
                const s = self.stream;
                const conn = s.conn;
                var rest = bytes;
                while (rest.len > 0) {
                    const seen = s.tx.epoch();
                    conn.lock();
                    if (s.reset) {
                        conn.unlock();
                        return self.fail(error.ConnectionResetByPeer);
                    }
                    self.submit() catch |err| {
                        conn.unlock();
                        return err;
                    };
                    // Inline, the write passes the cap: no need to ask it.
                    const inline_write = s.phase.inlineWrites();
                    const cap = if (inline_write) 0 else s.sendCap();
                    const n = s.out.write(&conn.ep.blocks, &conn.budget, rest, cap, inline_write) catch {
                        conn.unlock();
                        return self.fail(error.SystemResources);
                    };
                    if (n > 0) {
                        rest = rest[n..];
                        s.resume_();
                    } else {
                        // Woken by an acknowledgment, by the budget, or
                        // (path cap only) by nghttp3 taking queued bytes
                        // (`readData`).
                        if (s.usesPathCap()) s.wants_room = true;
                        s.waiter.signal = &s.tx;
                        conn.budget.link(&s.waiter);
                    }
                    conn.unlock();
                    // Kick only for new bytes: a kick would also move the
                    // connection's epoch on and, with the wait below,
                    // would spin the handler.
                    if (n > 0) conn.kick() else s.wait(&s.tx, seen) catch return self.fail(error.Canceled);
                }
            }

            /// `put` for a parked response's burst (`H3Parked.write`): every
            /// part in order, one kick for what was queued (and one before
            /// each wait, so the driver sends what the acknowledgments
            /// waited for are about).
            fn putParts(self: *StreamSink, parts: []const []const u8) std.Io.Writer.Error!void {
                const s = self.stream;
                const conn = s.conn;
                var queued = false;
                defer if (queued) conn.kick();
                for (parts) |part| {
                    var rest = part;
                    while (rest.len > 0) {
                        const seen = s.tx.epoch();
                        conn.lock();
                        if (s.reset) {
                            conn.unlock();
                            return self.fail(error.ConnectionResetByPeer);
                        }
                        self.submit() catch |err| {
                            conn.unlock();
                            return err;
                        };
                        const n = s.out.write(&conn.ep.blocks, &conn.budget, rest, s.sendCap(), false) catch {
                            conn.unlock();
                            return self.fail(error.SystemResources);
                        };
                        if (n > 0) {
                            rest = rest[n..];
                            s.resume_();
                        } else {
                            if (s.usesPathCap()) s.wants_room = true;
                            s.waiter.signal = &s.tx;
                            conn.budget.link(&s.waiter);
                        }
                        conn.unlock();
                        if (n > 0) {
                            queued = true;
                        } else {
                            if (queued) {
                                queued = false;
                                conn.kick();
                            }
                            s.wait(&s.tx, seen) catch return self.fail(error.Canceled);
                        }
                    }
                }
            }

            fn end(ptr: *anyopaque, trailers: ?*const dusty.Headers) std.Io.Writer.Error!void {
                const self = fromPtr(ptr);
                const s = self.stream;
                const conn = s.conn;
                const arena = s.arena.allocator();
                var trailer_nv: std.ArrayList(h.nghttp3_nv) = .empty;
                if (trailers) |t| {
                    var it = t.iterator();
                    while (it.next()) |entry| {
                        const name = std.ascii.allocLowerString(arena, entry.key) catch return self.fail(error.SystemResources);
                        trailer_nv.append(arena, field(name, entry.value)) catch return self.fail(error.SystemResources);
                    }
                }
                conn.lock();
                defer conn.unlock();
                s.trailer_nv = trailer_nv.items;
                s.send = s.send.end();
                try self.submit();
                s.resume_();
                s.unhold();
                conn.kick();
            }

            fn writeError(ptr: *anyopaque) ?SendError {
                return fromPtr(ptr).err;
            }

            fn peerGone(ptr: *anyopaque) bool {
                const s = fromPtr(ptr).stream;
                s.conn.lock();
                defer s.conn.unlock();
                return s.reset;
            }
        };

        fn field(name: []const u8, value: []const u8) h.nghttp3_nv {
            return .{
                .name = name.ptr,
                .namelen = name.len,
                .value = value.ptr,
                .valuelen = value.len,
                .flags = h.NGHTTP3_NV_FLAG_NONE,
            };
        }

        /// Every three-digit status as text, so that a head formats none.
        const status_texts: [900][3]u8 = blk: {
            @setEvalBranchQuota(20_000);
            var t: [900][3]u8 = undefined;
            for (&t, 100..) |*e, code| e.* = .{ '0' + code / 100, '0' + code / 10 % 10, '0' + code % 10 };
            break :blk t;
        };

        fn statusText(arena: std.mem.Allocator, status: dusty.Status) ![]const u8 {
            const code: usize = @backingInt(status);
            if (code >= 100 and code < 1000) return &status_texts[code - 100];
            return std.fmt.allocPrint(arena, "{d}", .{code});
        }

        /// HTTP/3 field names are lowercase (RFC 9114 §4.2): `name` itself
        /// when it already is, a lowercase copy otherwise.
        fn lowerName(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
            for (name) |ch| {
                if (std.ascii.isUpper(ch)) return std.ascii.allocLowerString(arena, name);
            }
            return name;
        }

        fn isConnectionSpecific(name: []const u8) bool {
            const banned = [_][]const u8{ "connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade" };
            for (banned) |b| if (std.ascii.eqlIgnoreCase(name, b)) return true;
            return false;
        }

        fn statusHasLength(status: dusty.Status) bool {
            const code = @backingInt(status);
            return !(code < 200 or code == 204 or code == 304);
        }

        // -- ngtcp2 callbacks: each runs inside an ngtcp2_conn_* call, with
        // -- the connection's mutex held by the caller.

        const callbacks: c.ngtcp2_callbacks = blk: {
            var cb = std.mem.zeroes(c.ngtcp2_callbacks);
            cb.recv_client_initial = c.ngtcp2_crypto_recv_client_initial_cb;
            cb.recv_crypto_data = c.ngtcp2_crypto_recv_crypto_data_cb;
            cb.handshake_completed = onHandshakeCompleted;
            cb.encrypt = c.ngtcp2_crypto_encrypt_cb;
            cb.decrypt = c.ngtcp2_crypto_decrypt_cb;
            cb.hp_mask = c.ngtcp2_crypto_hp_mask_cb;
            cb.recv_stream_data = onRecvStreamData;
            cb.acked_stream_data_offset = onAckedStreamDataOffset;
            cb.stream_open = onStreamOpen;
            cb.rand = onRand;
            cb.remove_connection_id = onRemoveConnectionId;
            cb.update_key = c.ngtcp2_crypto_update_key_cb;
            cb.stream_reset = onStreamReset;
            cb.extend_max_remote_streams_bidi = onExtendMaxRemoteStreamsBidi;
            cb.extend_max_stream_data = onExtendMaxStreamData;
            cb.delete_crypto_aead_ctx = c.ngtcp2_crypto_delete_crypto_aead_ctx_cb;
            cb.delete_crypto_cipher_ctx = c.ngtcp2_crypto_delete_crypto_cipher_ctx_cb;
            cb.stream_stop_sending = onStreamStopSending;
            cb.recv_stop_sending = onRecvStopSending;
            cb.version_negotiation = c.ngtcp2_crypto_version_negotiation_cb;
            cb.recv_tx_key = onRecvTxKey;
            cb.get_new_connection_id2 = onGetNewConnectionId;
            cb.get_path_challenge_data2 = c.ngtcp2_crypto_get_path_challenge_data2_cb;
            cb.stream_close2 = onStreamClose;
            cb.path_validation = onPathValidation;
            cb.recv_datagram = onRecvDatagram;
            cb.extend_max_local_streams_bidi = onExtendMaxLocalStreamsBidi;
            cb.extend_max_local_streams_uni = onExtendMaxLocalStreamsUni;
            break :blk cb;
        };

        fn connOf(user_data: ?*anyopaque) *Conn {
            return @ptrCast(@alignCast(user_data.?));
        }

        fn onHandshakeCompleted(_: ?*c.ngtcp2_conn, user_data: ?*anyopaque) callconv(.c) c_int {
            const conn = connOf(user_data);
            // A token for the next connection from this address, so it
            // can skip the Retry round trip.
            var token: [c.NGTCP2_CRYPTO_MAX_REGULAR_TOKENLEN]u8 = undefined;
            const p = c.ngtcp2_conn_get_path2(conn.q);
            const n = c.ngtcp2_crypto_generate_regular_token(&token, &conn.ep.secret, conn.ep.secret.len, p.*.remote.addr, p.*.remote.addrlen, wallClock(conn.ep.io));
            if (n > 0) _ = c.ngtcp2_conn_submit_new_token(conn.q, &token, @intCast(n));
            // HANDSHAKE_DONE and the ACK of the client's Finished go in the
            // next flight, not after the requests of this round.
            conn.hold_off.store(true, .monotonic);
            if (conn.ep.options.early_data and c.SSL_session_reused(conn.ssl) != 0)
                log.debug("resumed; 0-RTT: {s}", .{quic_tls.earlyDataReason(conn.ssl)});
            // Requests held for the handshake may go on.
            conn.kick();
            return 0;
        }

        /// The client moved (a NAT rebinding, or a migration of its own) and
        /// the new path checked out. If its address changed, not just the
        /// port, a token for that address lets its next connection skip
        /// the Retry round trip, as at the handshake.
        fn onPathValidation(_: ?*c.ngtcp2_conn, flags: u32, p: [*c]const c.ngtcp2_path, _: [*c]const c.ngtcp2_path, res: c.ngtcp2_path_validation_result, user_data: ?*anyopaque) callconv(.c) c_int {
            if (res != c.NGTCP2_PATH_VALIDATION_RESULT_SUCCESS or flags & c.NGTCP2_PATH_VALIDATION_FLAG_NEW_TOKEN == 0) return 0;
            const conn = connOf(user_data);
            var token: [c.NGTCP2_CRYPTO_MAX_REGULAR_TOKENLEN]u8 = undefined;
            const n = c.ngtcp2_crypto_generate_regular_token(&token, &conn.ep.secret, conn.ep.secret.len, p.*.remote.addr, p.*.remote.addrlen, wallClock(conn.ep.io));
            if (n <= 0) return 0;
            if (c.ngtcp2_conn_submit_new_token(conn.q, &token, @intCast(n)) != 0) return c.NGTCP2_ERR_CALLBACK_FAILURE;
            return 0;
        }

        fn onRecvStreamData(_: ?*c.ngtcp2_conn, flags: u32, stream_id: i64, offset: u64, data: [*c]const u8, len: usize, user_data: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
            const conn = connOf(user_data);
            const bytes: []const u8 = if (len == 0) &.{} else data[0..len];
            if (conn.proto == .hq) return conn.hqRecv(flags, stream_id, bytes);
            const rv = bridge.recvStreamData(conn.side(), flags, stream_id, offset, bytes);
            // A bidirectional stream WebTransport took is no request.
            if (conn.wt) |w| if (w.owns(stream_id)) if (conn.streams.fetchSwapRemove(stream_id)) |e| {
                e.value.free();
                gauges.add(conn.ep.io, .h3_streams, -1);
                conn.updateKeepAlive();
            };
            return rv;
        }

        fn onRecvDatagram(_: ?*c.ngtcp2_conn, _: u32, data: [*c]const u8, len: usize, user_data: ?*anyopaque) callconv(.c) c_int {
            const conn = connOf(user_data);
            if (conn.wt) |w| w.onDatagram(if (len == 0) &.{} else data[0..len]);
            return 0;
        }

        fn onExtendMaxLocalStreamsBidi(_: ?*c.ngtcp2_conn, _: u64, user_data: ?*anyopaque) callconv(.c) c_int {
            return onExtendMaxLocalStreams(user_data, .bidi);
        }

        fn onExtendMaxLocalStreamsUni(_: ?*c.ngtcp2_conn, _: u64, user_data: ?*anyopaque) callconv(.c) c_int {
            return onExtendMaxLocalStreams(user_data, .uni);
        }

        fn onExtendMaxLocalStreams(user_data: ?*anyopaque, comptime dir: webtransport.Session.Driver.Direction) c_int {
            // A WebTransport handler waiting to open a stream that way may
            // go on; the kick wakes the C ABI's session driver, which waits
            // on the connection's change count.
            const conn = connOf(user_data);
            if (conn.wt) |w| w.onStreamCredit(dir);
            conn.kick();
            return 0;
        }

        fn onAckedStreamDataOffset(_: ?*c.ngtcp2_conn, stream_id: i64, _: u64, len: u64, user_data: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
            const conn = connOf(user_data);
            if (conn.wt) |w| if (w.onAcked(stream_id, len)) return 0;
            const hc = conn.h3() orelse return 0;
            if (h.nghttp3_conn_add_ack_offset(hc, stream_id, len) != 0) return c.NGTCP2_ERR_CALLBACK_FAILURE;
            return 0;
        }

        fn onStreamOpen(_: ?*c.ngtcp2_conn, stream_id: i64, user_data: ?*anyopaque) callconv(.c) c_int {
            const conn = connOf(user_data);
            if (c.ngtcp2_is_bidi_stream(stream_id) == 0) return 0;
            if (conn.proto == .hq) {
                const hs = conn.ep.gpa.create(HqStream) catch return c.NGTCP2_ERR_CALLBACK_FAILURE;
                hs.* = .{};
                conn.proto.hq.put(conn.ep.gpa, stream_id, hs) catch {
                    conn.ep.gpa.destroy(hs);
                    return c.NGTCP2_ERR_CALLBACK_FAILURE;
                };
                return 0;
            }
            const s = Stream.create(conn, stream_id) catch return c.NGTCP2_ERR_CALLBACK_FAILURE;
            conn.streams.put(conn.ep.gpa, stream_id, s) catch {
                s.free();
                return c.NGTCP2_ERR_CALLBACK_FAILURE;
            };
            gauges.add(conn.ep.io, .h3_streams, 1);
            conn.updateKeepAlive();
            return 0;
        }

        fn onStreamClose(_: ?*c.ngtcp2_conn, flags: u32, stream_id: i64, rx_code: u64, tx_code: u64, user_data: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
            const conn = connOf(user_data);
            // WebTransport's: nghttp3 never knew it, and the core gives
            // the peer its stream credit back.
            if (conn.wt) |w| if (w.onClose(stream_id)) {
                conn.kick();
                return 0;
            };
            const rv = bridge.closeStream(conn.side(), flags, stream_id, rx_code, tx_code);
            if (rv != 0) return rv;
            switch (conn.proto) {
                .hq => |*m| if (m.fetchSwapRemove(stream_id)) |e| e.value.free(conn.ep.gpa),
                .handshaking, .h3 => {},
            }
            if (c.ngtcp2_is_bidi_stream(stream_id) != 0) {
                if (conn.streamOf(stream_id)) |s| {
                    // Unless it ended cleanly, the handler sees it gone.
                    if (!(s.send.hasEnded() and s.allSent() and s.recv == .done)) {
                        s.reset = true;
                        s.cancelHandler();
                    }
                    s.wakeAll();
                    if (s.wt_session) |session| session.onChannelEnd(.connection);
                    // Gone with its response detached: the owner lets go now.
                    if (s.reset) abortDetached(s);
                    // Its credit comes back once the handler is done too.
                    s.release(.quic);
                } else {
                    _ = c.ngtcp2_conn_extend_max_streams_bidi(conn.q, 1);
                }
            }
            conn.kick();
            return 0;
        }

        fn onStreamReset(_: ?*c.ngtcp2_conn, stream_id: i64, _: u64, code: u64, user_data: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
            const conn = connOf(user_data);
            if (conn.wt) |w| if (w.onReset(stream_id, code)) return 0;
            if (conn.h3()) |hc| if (h.nghttp3_conn_shutdown_stream_read(hc, stream_id) != 0) return c.NGTCP2_ERR_CALLBACK_FAILURE;
            if (conn.streamOf(stream_id)) |s| {
                s.reset = true;
                s.wakeAll();
                s.cancelHandler();
                if (s.wt_session) |session| session.onChannelEnd(.connection);
                // A parked response's owner hears of it now.
                switch (s.phase) {
                    .parked => |p| p.peerGone(),
                    else => {},
                }
            }
            conn.kick();
            return 0;
        }

        /// We stopped reading the stream (`ngtcp2_conn_shutdown_stream_read`;
        /// ngtcp2 calls this as the STOP_SENDING goes out): nghttp3 is to
        /// read no more of it either.
        fn onStreamStopSending(_: ?*c.ngtcp2_conn, stream_id: i64, _: u64, user_data: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
            const conn = connOf(user_data);
            if (conn.h3()) |hc| if (h.nghttp3_conn_shutdown_stream_read(hc, stream_id) != 0) return c.NGTCP2_ERR_CALLBACK_FAILURE;
            return 0;
        }

        /// The peer sent STOP_SENDING: it wants no more of what we send on
        /// the stream (ngtcp2 has reset our sending side).
        fn onRecvStopSending(_: ?*c.ngtcp2_conn, stream_id: i64, code: u64, user_data: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
            const conn = connOf(user_data);
            if (conn.wt) |w| if (w.onStopSending(stream_id, code)) return 0;
            // The peer wants no more of the response.
            if (conn.streamOf(stream_id)) |s| {
                s.reset = true;
                s.wakeAll();
                if (code != h.NGHTTP3_H3_NO_ERROR) s.cancelHandler();
                switch (s.phase) {
                    .parked => |p| p.peerGone(),
                    else => {},
                }
            }
            conn.kick();
            return 0;
        }

        fn onRand(dest: [*c]u8, len: usize, rand_ctx: [*c]const c.ngtcp2_rand_ctx) callconv(.c) void {
            const conn: *Conn = @ptrCast(@alignCast(rand_ctx.*.native_handle));
            conn.ep.io.random(dest[0..len]);
        }

        fn onGetNewConnectionId(_: ?*c.ngtcp2_conn, cid: [*c]c.ngtcp2_cid, token: [*c]c.ngtcp2_stateless_reset_token, len: usize, user_data: ?*anyopaque) callconv(.c) c_int {
            const conn = connOf(user_data);
            const ep = conn.ep;
            ep.newCid(cid.*.data[0..len]);
            cid.*.datalen = len;
            if (c.ngtcp2_crypto_generate_stateless_reset_token(&token.*.data, &ep.secret, ep.secret.len, cid) != 0)
                return c.NGTCP2_ERR_CALLBACK_FAILURE;
            ep.associate(.ofCid(cid), conn) catch return c.NGTCP2_ERR_CALLBACK_FAILURE;
            return 0;
        }

        fn onRemoveConnectionId(_: ?*c.ngtcp2_conn, cid: [*c]const c.ngtcp2_cid, user_data: ?*anyopaque) callconv(.c) c_int {
            const conn = connOf(user_data);
            conn.ep.dissociate(.ofCid(cid));
            return 0;
        }

        fn onExtendMaxRemoteStreamsBidi(_: ?*c.ngtcp2_conn, max_streams: u64, user_data: ?*anyopaque) callconv(.c) c_int {
            const conn = connOf(user_data);
            if (conn.h3()) |hc| h.nghttp3_conn_set_max_client_streams_bidi(hc, max_streams);
            return 0;
        }

        fn onExtendMaxStreamData(_: ?*c.ngtcp2_conn, stream_id: i64, _: u64, user_data: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
            const conn = connOf(user_data);
            // More credit: the driver writes again.
            if (conn.proto == .hq) conn.kick();
            if (conn.wt) |w| if (w.onUnblocked(stream_id)) return 0;
            const hc = conn.h3() orelse return 0;
            if (h.nghttp3_conn_unblock_stream(hc, stream_id) != 0) return c.NGTCP2_ERR_CALLBACK_FAILURE;
            return 0;
        }

        fn onRecvTxKey(_: ?*c.ngtcp2_conn, level: c.ngtcp2_encryption_level, user_data: ?*anyopaque) callconv(.c) c_int {
            if (level != c.NGTCP2_ENCRYPTION_LEVEL_1RTT) return 0;
            const conn = connOf(user_data);
            switch (conn.proto) {
                .handshaking => if (hq_interop_allowed and quic_tls.isHq(conn.ssl)) {
                    conn.proto = .{ .hq = .empty };
                } else conn.setupHttp3() catch return c.NGTCP2_ERR_CALLBACK_FAILURE,
                .h3, .hq => {},
            }
            return 0;
        }

        fn writePkt(_: ?*c.ngtcp2_conn, p: [*c]c.ngtcp2_path, pi: [*c]c.ngtcp2_pkt_info, dest: [*c]u8, len: usize, ts: c.ngtcp2_tstamp, user_data: ?*anyopaque) callconv(.c) c.ngtcp2_ssize {
            const conn = connOf(user_data);
            if (conn.proto == .hq) return conn.hqWritePacket(p, pi, dest, len, ts);
            return bridge.writePacket(conn.side(), p, pi, dest, len, ts);
        }

        // -- nghttp3 callbacks: inside nghttp3_conn_* calls, locked.

        const h3_callbacks: h.nghttp3_callbacks = blk: {
            var cb = std.mem.zeroes(h.nghttp3_callbacks);
            cb.acked_stream_data = onH3AckedStreamData;
            cb.recv_data = onH3RecvData;
            cb.deferred_consume = onH3DeferredConsume;
            cb.begin_headers = onH3BeginHeaders;
            cb.recv_header = onH3RecvHeader;
            cb.end_headers = onH3EndHeaders;
            cb.stop_sending = onH3StopSending;
            cb.end_stream = onH3EndStream;
            cb.reset_stream = onH3ResetStream;
            cb.rand = net.h3Rand;
            break :blk cb;
        };

        fn streamOfUser(stream_user_data: ?*anyopaque) ?*Stream {
            return @ptrCast(@alignCast(stream_user_data orelse return null));
        }

        fn onH3AckedStreamData(_: ?*h.nghttp3_conn, _: i64, len: u64, _: ?*anyopaque, sud: ?*anyopaque) callconv(.c) c_int {
            const s = streamOfUser(sud) orelse return 0;
            s.out.ack(&s.conn.ep.blocks, &s.conn.budget, len);
            // Room in the queue: a handler waiting to write may go on.
            s.tx.notify(s.conn.ep.io);
            s.conn.kick();
            return 0;
        }

        fn onH3RecvData(_: ?*h.nghttp3_conn, stream_id: i64, data: [*c]const u8, len: usize, user_data: ?*anyopaque, sud: ?*anyopaque) callconv(.c) c_int {
            const conn = connOf(user_data);
            const s = streamOfUser(sud) orelse {
                conn.consume(stream_id, len);
                return 0;
            };
            // The CONNECT stream of a WebTransport session: capsules, parsed
            // as they arrive; their credit comes back at once.
            if (s.wt_session) |session| {
                session.onCapsuleBytes(data[0..len]);
                conn.consume(stream_id, len);
                return 0;
            }
            // Nobody wants the rest of this body: dropped, its credit back.
            if (s.recv.dropping()) {
                conn.consume(stream_id, len);
                conn.lingered(s, len);
                // The window update (or the STOP_SENDING) goes out.
                conn.kick();
                return 0;
            }
            // The peer cannot send past the stream's window, so this is
            // bounded by `max_stream_data`.
            s.body.append(&conn.ep.blocks, data[0..len]) catch return h.NGHTTP3_ERR_CALLBACK_FAILURE;
            s.rx.notify(conn.ep.io);
            conn.kick();
            return 0;
        }

        fn onH3DeferredConsume(_: ?*h.nghttp3_conn, stream_id: i64, n: usize, user_data: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
            connOf(user_data).consume(stream_id, n);
            return 0;
        }

        fn onH3BeginHeaders(hc: ?*h.nghttp3_conn, stream_id: i64, user_data: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
            const conn = connOf(user_data);
            const s = conn.streamOf(stream_id) orelse return 0;
            _ = h.nghttp3_conn_set_stream_user_data(hc, stream_id, s);
            return 0;
        }

        /// Request content types that carry a stream of messages (gRPC,
        /// gRPC-Web, Connect streaming): a case-insensitive prefix.
        fn isMessageType(value: []const u8) bool {
            return std.ascii.startsWithIgnoreCase(value, "application/grpc") or
                std.ascii.startsWithIgnoreCase(value, "application/connect+");
        }

        fn onH3RecvHeader(_: ?*h.nghttp3_conn, _: i64, token: i32, name: ?*h.nghttp3_rcbuf, value: ?*h.nghttp3_rcbuf, _: u8, _: ?*anyopaque, sud: ?*anyopaque) callconv(.c) c_int {
            const s = streamOfUser(sud) orelse return 0;
            // Trailers on a request are not passed on.
            if (s.phase != .head or s.head_too_large) return 0;
            const arena = s.arena.allocator();
            const v = h.nghttp3_rcbuf_get_buf(value);
            const n = h.nghttp3_rcbuf_get_buf(name);
            // nghttp3 only advertises the limit; it is enforced here, as
            // the fields arrive, so nothing past it is kept.
            s.head_bytes += @as(u64, n.len) + v.len + 32;
            if (s.head_bytes > s.conn.ep.options.max_field_section_size) {
                s.head_too_large = true;
                return 0;
            }
            const val = arena.dupe(u8, v.base[0..v.len]) catch return h.NGHTTP3_ERR_CALLBACK_FAILURE;
            switch (token) {
                h.NGHTTP3_QPACK_TOKEN__PATH => s.path = val,
                h.NGHTTP3_QPACK_TOKEN__METHOD => s.method = val,
                h.NGHTTP3_QPACK_TOKEN__AUTHORITY => s.authority = val,
                h.NGHTTP3_QPACK_TOKEN__PROTOCOL => s.protocol = val,
                h.NGHTTP3_QPACK_TOKEN__SCHEME => {},

                else => {
                    if (s.headers.items.len >= s.conn.ep.http.config.request.max_header_count) {
                        s.head_too_large = true;
                        return 0;
                    }
                    if (token == h.NGHTTP3_QPACK_TOKEN_CONTENT_TYPE and isMessageType(val)) s.message = true;
                    const key = arena.dupe(u8, n.base[0..n.len]) catch return h.NGHTTP3_ERR_CALLBACK_FAILURE;
                    s.headers.append(arena, .{ .name = key, .value = val }) catch return h.NGHTTP3_ERR_CALLBACK_FAILURE;
                },
            }
            return 0;
        }

        fn onH3EndHeaders(_: ?*h.nghttp3_conn, _: i64, fin: c_int, user_data: ?*anyopaque, sud: ?*anyopaque) callconv(.c) c_int {
            const conn = connOf(user_data);
            const s = streamOfUser(sud) orelse return 0;
            if (s.phase != .head) return 0;
            if (fin != 0) s.recv = .done;
            // On a server, 1-RTT data is only read once the handshake has
            // completed, so a head that ends before came in 0-RTT.
            s.early = !conn.handshakeDone();
            if (!conn.noWaitRoute(s)) {
                conn.startStream(s);
            } else if (s.recv == .done) {
                conn.queueInline(s);
            } else if (conn.awaiting.append(conn.ep.gpa, s)) |_| {
                s.holders.insert(.handler);
                s.phase = s.phase.next(.await_body);
            } else |_| conn.startStream(s);
            return 0;
        }

        fn onH3EndStream(_: ?*h.nghttp3_conn, _: i64, user_data: ?*anyopaque, sud: ?*anyopaque) callconv(.c) c_int {
            const conn = connOf(user_data);
            const s = streamOfUser(sud) orelse return 0;
            s.recv = .done;
            s.rx.notify(conn.ep.io);
            if (s.wt_session) |session| session.onChannelEnd(.peer);
            // Whole within the packet: inline after all.
            if (s.phase == .awaiting_body) conn.queueInline(s);
            conn.kick();
            return 0;
        }

        fn onH3StopSending(_: ?*h.nghttp3_conn, stream_id: i64, code: u64, user_data: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
            const conn = connOf(user_data);
            if (c.ngtcp2_conn_shutdown_stream_read(conn.q, 0, stream_id, code) != 0) return h.NGHTTP3_ERR_CALLBACK_FAILURE;
            return 0;
        }

        fn onH3ResetStream(_: ?*h.nghttp3_conn, stream_id: i64, code: u64, user_data: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
            const conn = connOf(user_data);
            if (c.ngtcp2_conn_shutdown_stream_write(conn.q, 0, stream_id, code) != 0) return h.NGHTTP3_ERR_CALLBACK_FAILURE;
            return 0;
        }

        /// nghttp3 pulls response body bytes: what is in the ring and not
        /// yet handed over, then the end (with trailers, if any). Locked.
        fn readData(_: ?*h.nghttp3_conn, stream_id: i64, vec: [*c]h.nghttp3_vec, veccnt: usize, pflags: [*c]u32, _: ?*anyopaque, sud: ?*anyopaque) callconv(.c) h.nghttp3_ssize {
            const s = streamOfUser(sud) orelse return h.NGHTTP3_ERR_CALLBACK_FAILURE;
            if (s.out.allSent()) {
                if (!s.send.hasEnded() or !s.allSent()) {
                    s.deferred = true;
                    return h.NGHTTP3_ERR_WOULDBLOCK;
                }
                pflags.* |= h.NGHTTP3_DATA_FLAG_EOF;
                if (s.trailer_nv.len > 0) {
                    pflags.* |= h.NGHTTP3_DATA_FLAG_NO_END_STREAM;
                    if (h.nghttp3_conn_submit_trailers(s.conn.h3(), stream_id, s.trailer_nv.ptr, s.trailer_nv.len) != 0)
                        return h.NGHTTP3_ERR_CALLBACK_FAILURE;
                }
                return 0;
            }
            const count = s.out.take(vec, veccnt);
            // Taken bytes leave room under the unsent part of the cap
            // (`bridge.pathCap`): a writer waiting for it goes on now,
            // not at the next acknowledgement.
            if (count > 0 and s.wants_room) {
                s.wants_room = false;
                s.tx.notify(s.conn.ep.io);
            }
            if (s.send.hasEnded() and s.allSent()) {
                pflags.* |= h.NGHTTP3_DATA_FLAG_EOF;
                if (s.trailer_nv.len > 0) {
                    pflags.* |= h.NGHTTP3_DATA_FLAG_NO_END_STREAM;
                    if (h.nghttp3_conn_submit_trailers(s.conn.h3(), stream_id, s.trailer_nv.ptr, s.trailer_nv.len) != 0)
                        return h.NGHTTP3_ERR_CALLBACK_FAILURE;
                }
            }
            return @intCast(count);
        }
    };
}

/// Whether `Options.hq_interop_root` may be used: only in a program built
/// for the QUIC interop runner, whose root file says so.
const hq_interop_allowed = blk: {
    const root = @import("root");
    break :blk @hasDecl(root, "anole_hq_interop") and root.anole_hq_interop;
};

/// The 0-RTT context a connection of an endpoint with `options` gets, from
/// a throwaway connection with fixed IDs: for tests that compare endpoints
/// or settings.
pub fn earlyDataContextOf(options: *const Options, buf: *[early_context_max]u8) ![]const u8 {
    const S = struct {
        fn rand(dest: [*c]u8, len: usize, _: [*c]const c.ngtcp2_rand_ctx) callconv(.c) void {
            @memset(dest[0..len], 7);
        }
        fn newCid(_: ?*c.ngtcp2_conn, cid: [*c]c.ngtcp2_cid, token: [*c]c.ngtcp2_stateless_reset_token, len: usize, _: ?*anyopaque) callconv(.c) c_int {
            @memset(cid.*.data[0..len], 9);
            cid.*.datalen = len;
            @memset(&token.*.data, 9);
            return 0;
        }
    };
    var settings: ngtcp2.Settings = undefined;
    ngtcp2.settingsDefault(&settings);
    settings.initial_ts = 1;
    var params = transportParams(options);
    var cid: c.ngtcp2_cid = undefined;
    const bytes: [8]u8 = @splat(1);
    c.ngtcp2_cid_init(&cid, &bytes, bytes.len);
    params.original_dcid = cid;
    params.original_dcid_present = 1;
    var local: net.Addr = .from(.{ .ip4 = .loopback(4433) });
    var remote: net.Addr = .from(.{ .ip4 = .loopback(50000) });
    const p: c.ngtcp2_path = .{ .local = local.ngtcp2Addr(), .remote = remote.ngtcp2Addr(), .user_data = null };
    var cb = std.mem.zeroes(c.ngtcp2_callbacks);
    cb.recv_client_initial = c.ngtcp2_crypto_recv_client_initial_cb;
    cb.recv_crypto_data = c.ngtcp2_crypto_recv_crypto_data_cb;
    cb.encrypt = c.ngtcp2_crypto_encrypt_cb;
    cb.decrypt = c.ngtcp2_crypto_decrypt_cb;
    cb.hp_mask = c.ngtcp2_crypto_hp_mask_cb;
    cb.update_key = c.ngtcp2_crypto_update_key_cb;
    cb.delete_crypto_aead_ctx = c.ngtcp2_crypto_delete_crypto_aead_ctx_cb;
    cb.delete_crypto_cipher_ctx = c.ngtcp2_crypto_delete_crypto_cipher_ctx_cb;
    cb.get_path_challenge_data2 = c.ngtcp2_crypto_get_path_challenge_data2_cb;
    cb.rand = S.rand;
    cb.get_new_connection_id2 = S.newCid;
    var q: ?*c.ngtcp2_conn = null;
    if (ngtcp2.connServerNew(&q, &cid, &cid, &p, c.NGTCP2_PROTO_VER_V1, &cb, &settings, &params, null, null) != 0)
        return error.QuicSetupFailed;
    defer c.ngtcp2_conn_del(q);
    return earlyDataContext(q.?, http3Settings(options), options.webtransport, buf);
}

test "0-RTT context: the same for the same settings, different when a limit or a SETTINGS value changes" {
    const Ctx = struct {
        fn of(options: Options, buf: *[early_context_max]u8) ![]const u8 {
            return earlyDataContextOf(&options, buf);
        }
    };
    const base: Options = .{ .address = .{ .ip4 = .loopback(0) }, .cert_pem = "", .key_pem = "" };
    var a: [early_context_max]u8 = undefined;
    var b: [early_context_max]u8 = undefined;
    try std.testing.expectEqualSlices(u8, try Ctx.of(base, &a), try Ctx.of(base, &b));
    var more_streams = base;
    more_streams.max_streams_bidi += 1;
    try std.testing.expect(!std.mem.eql(u8, try Ctx.of(base, &a), try Ctx.of(more_streams, &b)));
    var bigger_headers = base;
    bigger_headers.max_field_section_size *= 2;
    try std.testing.expect(!std.mem.eql(u8, try Ctx.of(base, &a), try Ctx.of(bigger_headers, &b)));
    var with_webtransport = base;
    with_webtransport.webtransport = true;
    try std.testing.expect(!std.mem.eql(u8, try Ctx.of(base, &a), try Ctx.of(with_webtransport, &b)));
    try std.testing.expectEqual(@as(u8, early_context_version), (try Ctx.of(base, &a))[0]);
}

test "flush hold: a later batch never moves the hold's end, so ACKs leave within max_ack_delay" {
    // The first batch since a flush sets it.
    var until = holdUntil(false, 0, 1000);
    try std.testing.expectEqual(@as(u64, 1000 + hold_ns), until);
    // Batches every 0.8 ms before that flush: the end stays put.
    var ts: u64 = 1000;
    for (0..10) |_| {
        ts += 800 * std.time.ns_per_us;
        until = holdUntil(true, until, ts);
        try std.testing.expectEqual(@as(u64, 1000 + hold_ns), until);
    }
    // After the flush, the next batch starts a new hold.
    try std.testing.expectEqual(ts + hold_ns, holdUntil(false, until, ts));
    try std.testing.expect(hold_ns < 5 * std.time.ns_per_ms);
}

test "transport parameters: 256 concurrent requests per connection by default, and a 5 ms max_ack_delay" {
    const base: Options = .{ .address = .{ .ip4 = .loopback(0) }, .cert_pem = "", .key_pem = "" };
    const params = transportParams(&base);
    try std.testing.expectEqual(@as(u64, 256), params.initial_max_streams_bidi);
    try std.testing.expectEqual(@as(u64, 5 * std.time.ns_per_ms), params.max_ack_delay);
}

test "send memory: the automatic limit, in blocks, rounded up" {
    const MiB: u64 = 1 << 20;
    // `cgroup.memoryQuarter`'s tests cover the formula.
    try std.testing.expectEqual(@as(i64, 16384), bridge.SendMemory.init(autoSendMemory(null, 256 * MiB)).limit.load(.monotonic));
}

test "h3 stream phase: every state x event cell, and what each phase writes and holds" {
    const E = Endpoint(void);
    const Phase = E.Stream.Phase;
    const Tag = Phase.Tag;
    const ex: *E.Exchange = @ptrFromInt(0x1000);
    const hp: *E.H3Parked = @ptrFromInt(0x2000);
    const events = [_]Phase.Event{ .queue, .await_body, .start, .{ .returned = ex }, .{ .park = hp }, .attach, .end, .abort, .release };
    // One row a phase, in declaration order; `want` in the order of
    // `events`. The cells' reasons are in `Phase`'s doc comment.
    const rows = [_]struct { from: Phase, want: [events.len]Tag, inline_writes: bool, owns: bool }{
        .{ .from = .head, .want = .{ .endpoint, .awaiting_body, .started, .head, .head, .head, .head, .head, .head }, .inline_writes = false, .owns = false },
        .{ .from = .awaiting_body, .want = .{ .endpoint, .awaiting_body, .started, .awaiting_body, .awaiting_body, .awaiting_body, .awaiting_body, .awaiting_body, .awaiting_body }, .inline_writes = false, .owns = false },
        .{ .from = .started, .want = .{ .started, .started, .started, .started, .parked, .started, .ended, .started, .started }, .inline_writes = false, .owns = false },
        .{ .from = .attached, .want = .{ .attached, .attached, .attached, .attached, .attached, .attached, .ended, .attached, .attached }, .inline_writes = false, .owns = true },
        .{ .from = .{ .parked = hp }, .want = .{ .parked, .parked, .parked, .parked, .parked, .parked, .parked, .parked, .ended }, .inline_writes = false, .owns = true },
        .{ .from = .ended, .want = .{ .ended, .ended, .ended, .ended, .ended, .ended, .ended, .ended, .ended }, .inline_writes = false, .owns = false },
        .{ .from = .endpoint, .want = .{ .endpoint, .endpoint, .started, .detached, .parked, .attached, .ended, .endpoint, .endpoint }, .inline_writes = true, .owns = false },
        .{ .from = .{ .detached = ex }, .want = .{ .detached, .detached, .detached, .detached, .detached, .attached, .ended, .ended, .detached }, .inline_writes = true, .owns = true },
    };
    try std.testing.expectEqual(std.enums.values(Tag).len, rows.len);
    for (rows, 0..) |r, i| {
        errdefer std.debug.print("phase: {s}\n", .{@tagName(r.from)});
        try std.testing.expectEqual(i, @backingInt(@as(Tag, r.from)));
        try std.testing.expectEqual(r.inline_writes, r.from.inlineWrites());
        try std.testing.expectEqual(r.owns, r.from.owns());
        for (events, r.want) |ev, want| {
            errdefer std.debug.print("event: {s}\n", .{@tagName(ev)});
            const got = r.from.next(ev);
            try std.testing.expectEqual(want, @as(Tag, got));
            // A payload comes from the event, or stays.
            switch (got) {
                .detached => |p| try std.testing.expectEqual(ex, p),
                .parked => |p| try std.testing.expectEqual(hp, p),
                else => {},
            }
        }
    }
}
test "h3 conn life: every state x event cell of the transition table" {
    comptime std.debug.assert(@sizeOf(Life) == 16);
    const due = 7;
    const end = 9;
    const events = [_]Life.Event{ .{ .drain_notice = due }, .drain_final, .{ .peer_close = end }, .{ .local_close = end }, .end };
    // One row a state, in declaration order (`isOpen` is one compare on
    // it); `want` in the order of `events`, null for "-".
    const rows = [_]struct { from: Life, want: [events.len]?Life, open: bool }{
        .{ .from = .open, .want = .{ .{ .notice = due }, null, .{ .draining = end }, .{ .closing = end }, .closed }, .open = true },
        .{ .from = .{ .notice = 3 }, .want = .{ null, .final, .{ .draining = end }, .{ .closing = end }, .closed }, .open = true },
        .{ .from = .final, .want = .{ null, null, .{ .draining = end }, .{ .closing = end }, .closed }, .open = true },
        .{ .from = .{ .closing = 3 }, .want = .{ null, null, null, null, .closed }, .open = false },
        .{ .from = .{ .draining = 3 }, .want = .{ null, null, null, null, .closed }, .open = false },
        .{ .from = .closed, .want = .{ null, null, null, null, .closed }, .open = false },
    };
    try std.testing.expectEqual(std.enums.values(Life.Tag).len, rows.len);
    for (rows, 0..) |r, i| {
        errdefer std.debug.print("life: {s}\n", .{@tagName(r.from)});
        try std.testing.expectEqual(i, @backingInt(@as(Life.Tag, r.from)));
        try std.testing.expectEqual(r.open, r.from.isOpen());
        for (events, r.want) |ev, want| {
            errdefer std.debug.print("event: {s}\n", .{@tagName(ev)});
            // Payloads included: `due` and `end` come from the event.
            try std.testing.expectEqual(want, r.from.next(ev));
        }
    }
}

test "h3 conn seat: every state x event cell, and what each seat answers" {
    comptime std.debug.assert(@sizeOf(Seat) == 1);
    const events = [_]Seat.Event{ .handoff, .retire, .give_up };
    const rows = [_]struct { from: Seat, want: [events.len]Seat, handed_over: bool, over: bool }{
        .{ .from = .accepting, .want = .{ .driven, .accepting, .given_up }, .handed_over = false, .over = false },
        .{ .from = .given_up, .want = .{ .given_up, .given_up, .given_up }, .handed_over = false, .over = true },
        .{ .from = .driven, .want = .{ .driven, .retired, .driven }, .handed_over = true, .over = false },
        .{ .from = .retired, .want = .{ .retired, .retired, .retired }, .handed_over = true, .over = true },
    };
    try std.testing.expectEqual(std.enums.values(Seat).len, rows.len);
    for (rows) |r| {
        errdefer std.debug.print("seat: {s}\n", .{@tagName(r.from)});
        try std.testing.expectEqual(r.handed_over, r.from.handedOver());
        try std.testing.expectEqual(r.over, r.from.over());
        for (events, r.want) |ev, want| {
            errdefer std.debug.print("event: {s}\n", .{@tagName(ev)});
            try std.testing.expectEqual(want, r.from.next(ev));
        }
    }
}
