//! Serving zig-protobuf services over HTTP/2 and HTTP/3: `register` turns a service's
//! generated method table, instantiated with `Call` as its user data,
//!
//!     const Echo = echo_pb.Echo(anole.grpc.Call, anyerror);
//!     anole.grpc.register(void, app.router, Echo, .{
//!         .Unary = unary, .ServerStream = serverStream, ...
//!     });
//!
//! into one POST route per method (`/package.Service/Method`), and runs
//! each call: request frames decoded into messages, the handler, response
//! messages framed back, and the status in the trailers. A unary method
//! marked `option idempotency_level = NO_SIDE_EFFECTS` also gets a GET
//! route, for Connect's GET form, and a method annotated with
//! `google.api.http` gets REST routes that speak JSON (transcode.zig).
//!
//! Unary methods run on the stream's task. A streaming method's handler, its
//! request reader and its response writer run as tasks of one group, on the
//! stream's own executor (`placement .local`), joined
//! through `std.Io.Queue`s (zig-protobuf's streaming signatures); a failure
//! or the deadline in any of them cancels the others.
const std = @import("std");
const dusty = @import("dusty");
const frame = @import("frame.zig");
const status_mod = @import("status.zig");
const metadata_mod = @import("metadata.zig");
const deadline = @import("deadline.zig");
const Compression = @import("compression.zig").Compression;
const transcode = @import("transcode.zig");
const features = @import("build_options");
const placement = dusty.placement;

const Code = status_mod.Code;
const log = std.log.scoped(.anole_grpc);

/// The largest request message a registration takes unless its options say
/// otherwise; a larger one fails the call with RESOURCE_EXHAUSTED.
pub const default_max_message_size = 4 * 1024 * 1024;

/// Per registration (`registerWith`): the same service can be registered
/// twice, on two routers, with different options.
pub const RegisterOptions = struct {
    /// The largest request message, after decompression.
    max_message_size: usize = default_max_message_size,
    /// The most request message bytes one call takes in all, each message
    /// counted at its size plus 64. Decoded messages live in the call's
    /// arena until the call ends, so this bounds what a client-streaming
    /// or bidirectional call holds; past it the call fails with
    /// RESOURCE_EXHAUSTED. Raise it for long streams of large messages
    /// (an upload in chunks), or split them over several calls.
    max_received_bytes: usize = 64 * 1024 * 1024,
    /// How long a request message may take to arrive: from the start of
    /// the call for unary and server-streaming methods (and for the whole
    /// body of a Connect unary or gRPC-Web text call), and from its first
    /// byte in a client- or bidirectional-streaming call, whose client may
    /// pause between messages for as long as the call's deadline allows.
    /// Past it the call fails with DEADLINE_EXCEEDED. Null: no limit but
    /// the call's deadline.
    read_timeout: ?std.Io.Duration = .fromSeconds(30),
    /// The longest a call may run: a cap on the client's deadline
    /// (`grpc-timeout`, `connect-timeout-ms`) and the deadline of a call
    /// that sent none. Null (the default) lets a call without a client
    /// deadline run as long as its handler does, as gRPC servers do; set
    /// it to bound long-lived streams, which otherwise end only when the
    /// client or the handler ends them.
    max_call_duration: ?std.Io.Duration = null,
    /// Handed to every call of this registration as `Call.data`: state for
    /// handlers that serve more than one registration (`Health` keeps its
    /// registry here).
    data: ?*anyopaque = null,
    /// REST routes for the methods annotated with `google.api.http` (JSON
    /// transcoding). False registers the gRPC routes alone.
    transcode: bool = true,
    /// When response messages are gzipped. Needs `-Dcompression` and a
    /// client whose grpc-accept-encoding lists gzip, which most clients
    /// send on every call whether or not they compress themselves.
    response_compression: ResponseCompression = .mirror,
    /// The unary methods' handlers never wait (see `anole.noWait`): no
    /// database, cache or other service, no sleeping. Over HTTP/2 and HTTP/3 a call
    /// that arrives whole in one read then runs right where the connection
    /// reads it, without a task, and its `grpc-timeout` is not enforced
    /// (it has nothing to wait for). Streaming methods keep their tasks.
    no_wait: bool = false,
};

/// When a registration gzips its response messages
/// (`RegisterOptions.response_compression`).
pub const ResponseCompression = enum {
    /// When the request came gzipped too, as grpc-go does by default.
    mirror,
    /// Whenever the client accepts gzip: a deflate per message, worth it
    /// for large, compressible messages on slow links. On small ones it
    /// costs more CPU than the call itself (zlib-ng zeroes a 128 KiB hash
    /// table per message).
    accepted,
    /// Never: response messages go out uncompressed.
    never,
};

const default_options: RegisterOptions = .{};

/// What a client is told when a handler fails with an error that is not a
/// gRPC status, as grpc-java words it. The error itself is logged: its name
/// is the server's business.
pub const unknown_error_message = "Application error processing RPC";

/// One call, as its handler sees it: the request's metadata, its deadline,
/// an arena for the call, and the status and trailing metadata to send.
///
/// A handler takes it first and returns the response message, or
/// `call.fail(code, message)` to end the call with another status:
///
///     fn sayHello(call: *anole.grpc.Call, req: pb.HelloRequest) !pb.HelloReply {
///         if (req.name.len == 0) return call.fail(.invalid_argument, "name is required");
///         return .{ .message = try std.fmt.allocPrint(call.arena, "Hello, {s}", .{req.name}) };
///     }
///
/// Any other error ends the call with UNKNOWN; its name is logged, not
/// sent. `impl` is the server's own.
pub const Call = struct {
    /// The HTTP request the call came in as.
    req: *dusty.Request,
    /// The HTTP response the call goes out on. Use `addHeader` and
    /// `addTrailer` rather than writing to it.
    res: *dusty.Response,
    /// The call's arena (the request's): messages decoded for the handler
    /// live here, and what the handler returns may too. Not thread-safe
    /// (over HTTP/1.1, for Connect, gRPC-Web and transcoded calls, it is
    /// the connection's request arena): a task the handler starts needs
    /// memory of its own.
    arena: std.mem.Allocator,
    /// The server's runtime, for the handler's own I/O.
    io: std.Io,
    /// The application state of a `Server(Ctx)`, or null.
    ctx: ?*anyopaque,
    /// `RegisterOptions.data` of the registration that routed the call.
    data: ?*anyopaque = null,
    /// When the call's deadline passes: the client's grpc-timeout (or
    /// connect-timeout-ms), capped at the registration's
    /// `max_call_duration`, or that alone; null without either.
    deadline: ?std.Io.Clock.Timestamp = null,
    /// Set by `fail`, or left at OK.
    status: Code = .ok,
    /// Set by `fail`: sent as grpc-message.
    status_message: []const u8 = "",
    /// The server's own state for the call (framing, compression, the
    /// response writer). Internal: read and change the call through the
    /// fields above and the methods below.
    impl: Impl,

    /// What `impl` holds. Internal to Anole; not part of the API.
    const Impl = struct {
        /// Trailing metadata to send with the status (`addTrailer`).
        trailers: std.ArrayList(metadata_mod.Entry) = .empty,
        /// The largest request message this call accepts
        /// (`RegisterOptions.max_message_size`).
        max_message_size: usize,
        /// `RegisterOptions.max_received_bytes`, and what was received so
        /// far against it.
        max_received_bytes: usize = std.math.maxInt(usize),
        received: usize = 0,
        /// `RegisterOptions.read_timeout`.
        read_timeout: ?std.Io.Duration = null,
        /// How the client compressed its messages (grpc-encoding).
        request_compression: Compression = .identity,
        /// How the response messages are compressed
        /// (`RegisterOptions.response_compression`).
        response_compression: Compression = .identity,
        /// Where the response body goes (`Sink`).
        sink: Sink = .unset,
        /// How the response messages reach the body: the protocol's
        /// `deliveries` row, set with it by `begin`/`beginTranscoded`.
        delivery: Delivery = .framed,
        /// The call's response stream: one writer at a time, across the
        /// stream's write and flush; also orders `addHeader` against the
        /// head the first write sends. An I/O lock
        /// (held across a wait): its two takers, the handler and its streaming
        /// writer task, run on the call's executor.
        write_lock: std.Io.Mutex = .init,
        /// The wire protocol and message encoding, from the request's
        /// content type.
        protocol: Protocol = .grpc,
        codec: Codec = .proto,
        /// Connect unary: the request was read.
        unary_read: bool = false,
        /// A `.kept` delivery's message, set as the body by `finish`. Plain
        /// data, not part of the sink: `finish` reads it with a per-protocol
        /// default ("" for Connect, "[]" for JSON).
        unary_response: ?[]const u8 = null,
        /// gRPC-Web text: the request body, base64-decoded.
        text_input: ?std.Io.Reader = null,
        /// Connect GET: the call came as a GET (its message is in the
        /// query, read by `getMessage`), and the message.
        get: bool = false,
        get_message: ?[]const u8 = null,
    };

    /// Where the response body goes. Every change is a cell here: the
    /// setters are `serve*` and the C ABI (before the first write), the
    /// write transitions are `writeBytesWith`'s.
    ///
    ///   state    set (armed/collect/unset)  write                               addHeader    endBody
    ///   unset    the new state              collect (new list), append          ok           body ""
    ///   armed    the new state (a)          stream (open; error: stays), write  ok           body ""
    ///   collect  the new state (a)          append                              ok           body = items
    ///   stream   never (b)                  write + flush                       HeadersSent  end()
    ///
    /// unset: nothing was set up (a call refused or failed before it could
    /// be, as `begin` leaves it; a C ABI whole answer cleared). (a) a call
    /// is armed by its streaming task or collected by a whole answer, never
    /// both, so these follow `unset` only. (b) the setters run before the
    /// first write; a stream is never replaced.
    const Sink = union(enum) {
        unset,
        /// A stream's buffer (the caller's: on the stack of the task that
        /// writes). The stream opens with the first write, so initial
        /// metadata can be added until then.
        armed: []u8,
        /// The body is collected here and `finish` sets it: a unary
        /// response, or one written all at once with no task (the C ABI's
        /// detached calls).
        collect: *std.ArrayList(u8),
        stream: dusty.StreamingBodyWriter,

        /// Some of the body was written (every write is non-empty). A
        /// stream that failed to open stays `armed`: not started.
        fn started(s: *const Sink) bool {
            return switch (s.*) {
                .unset, .armed => false,
                .collect => |b| b.items.len > 0,
                .stream => true,
            };
        }
    };

    /// What `fail` returns: the status is on the call.
    pub const Error = error{GrpcStatus};

    /// Request metadata (a header), by lower-case name.
    pub fn metadata(self: *const Call, name: []const u8) ?[]const u8 {
        return self.req.headers.get(name);
    }

    /// The application state, as the `Ctx` it is.
    pub fn state(self: *const Call, comptime T: type) *T {
        return @ptrCast(@alignCast(self.ctx.?));
    }

    /// Ends the call with `code` and `message` (copied): return what this returns.
    pub fn fail(self: *Call, code: Code, message: []const u8) Error {
        self.status = code;
        self.status_message = self.arena.dupe(u8, message) catch "out of memory";
        return error.GrpcStatus;
    }

    /// `fail` with a formatted message.
    ///
    ///     return call.failFmt(.not_found, "no user {d}", .{id});
    pub fn failFmt(self: *Call, code: Code, comptime fmt: []const u8, args: anytype) Error {
        self.status = code;
        self.status_message = std.fmt.allocPrint(self.arena, fmt, args) catch "out of memory";
        return error.GrpcStatus;
    }

    /// Adds initial metadata (a response header; `name` and `value` are
    /// copied, and a repeated key keeps every value). A unary call's
    /// response is sent whole when the call ends, so its headers may be
    /// added until then. A streaming call's head goes out with the first
    /// response message: once it has started this returns
    /// `error.HeadersSent`; in a streaming handler, where the response
    /// writer runs as its own task, add headers before the first `putOne`.
    pub fn addHeader(self: *Call, name: []const u8, value: []const u8) !void {
        // The writer starts the head under the same lock (`writeBytes`).
        try self.impl.write_lock.lock(self.io);
        defer self.impl.write_lock.unlock(self.io);
        if (self.impl.sink == .stream) return error.HeadersSent;
        if (!metadata_mod.isSendableKey(name, .header) or !metadata_mod.isSendableValue(name, value)) return error.InvalidMetadata;
        try self.res.addHeader(try self.arena.dupe(u8, name), try self.arena.dupe(u8, value));
    }

    /// Adds trailing metadata, sent with the status. `name` is a metadata
    /// key (lower-case letters, digits, `-`, `_` and `.`) and `value`
    /// printable ASCII; under a `-bin` name, `value` is the base64 text, as
    /// `metadata` returns it (`addBinaryTrailer` takes the bytes). Anything
    /// else (or a key the protocols own: `grpc-*` but
    /// `grpc-status-details-bin`, `connect-*`, `trailer-*`, `content-type`,
    /// `te`...) fails with `error.InvalidMetadata`, so a value from the client
    /// cannot add lines to the trailers.
    pub fn addTrailer(self: *Call, name: []const u8, value: []const u8) !void {
        if (!metadata_mod.isSendableKey(name, .trailer) or !metadata_mod.isSendableValue(name, value)) return error.InvalidMetadata;
        try self.impl.trailers.append(self.arena, .{ .key = try self.arena.dupe(u8, name), .value = try self.arena.dupe(u8, value) });
    }

    /// Adds binary trailing metadata: `bytes` under a `-bin` name, base64
    /// encoded (unpadded, as gRPC recommends).
    pub fn addBinaryTrailer(self: *Call, name: []const u8, bytes: []const u8) !void {
        if (!metadata_mod.isBinaryKey(name)) return error.InvalidMetadata;
        const encoder = std.base64.standard_no_pad.Encoder;
        const text = try self.arena.alloc(u8, encoder.calcSize(bytes.len));
        return self.addTrailer(name, encoder.encode(text, bytes));
    }

    /// The client went away (reset the stream or closed the connection),
    /// or the deadline passed. On HTTP/2 and HTTP/3 under zio the handler is canceled
    /// then anyway (its next wait returns `error.Canceled`); this is for
    /// work that does not wait, and for other runtimes and protocols.
    pub fn cancelled(self: *Call) bool {
        return self.res.peerGone() or self.deadlineExceeded();
    }

    /// How the client compressed its request messages (grpc-encoding):
    /// `.identity` or `.gzip`.
    pub fn requestCompression(self: *const Call) Compression {
        return self.impl.request_compression;
    }

    /// The wire protocol the call came in on: gRPC, gRPC-Web, Connect or
    /// JSON transcoding.
    pub fn protocol(self: *const Call) Protocol {
        return self.impl.protocol;
    }

    /// How its messages are encoded: protobuf binary or JSON.
    pub fn codec(self: *const Call) Codec {
        return self.impl.codec;
    }

    /// Whether the call's deadline has passed. False without one.
    pub fn deadlineExceeded(self: *const Call) bool {
        const d = self.deadline orelse return false;
        return std.Io.Clock.Timestamp.now(self.io, .awake).compare(.gte, d);
    }
};

/// The four gRPC call shapes, told apart by a generated method's
/// signature: one request or a queue of them, one response or a queue.
pub const MethodKind = enum { unary, server_streaming, client_streaming, bidi_streaming };

/// The protocols one route serves, told apart by the content type.
pub const Protocol = enum {
    /// gRPC over HTTP/2 or HTTP/3 (gRFC G2): length-prefixed messages,
    /// status in trailers.
    grpc,
    /// gRPC-Web (HTTP/1.1, 2 or 3): the status in a final body frame.
    grpc_web,
    /// gRPC-Web with the body base64-encoded.
    grpc_web_text,
    /// Connect unary: one bare message each way, errors as JSON.
    connect,
    /// Connect streaming: enveloped messages, an end-stream message.
    connect_stream,
    /// JSON transcoding (`google.api.http`): a REST request, the response
    /// as JSON (a server stream as one JSON array), errors as
    /// google.rpc.Status JSON.
    http_json,
};

/// How messages are encoded: protobuf binary, or JSON (Connect's and
/// gRPC-Web's `+json` content types, and transcoding).
pub const Codec = enum { proto, json };

/// The element type of a `*std.Io.Queue(T)` parameter.
fn QueueElem(comptime P: type) type {
    const Q = @typeInfo(P).pointer.child;
    return @typeInfo(@typeInfo(@TypeOf(Q.init)).@"fn".param_types[0].?).pointer.child;
}

/// The kind and message types of a generated method's function pointer type:
/// `kind`, `Request` and `Response`.
pub const MethodOf = Method;

fn Method(comptime F: type) type {
    const info = @typeInfo(@typeInfo(F).pointer.child).@"fn";
    const params = info.param_types;
    const ret = @typeInfo(info.return_type.?).error_union.payload;
    const second_is_queue = @typeInfo(params[1].?) == .pointer;
    return struct {
        /// Which of the four call shapes the method is.
        pub const kind: MethodKind = if (params.len == 2)
            (if (second_is_queue) .client_streaming else .unary)
        else if (second_is_queue) .bidi_streaming else .server_streaming;
        /// The request message type.
        pub const Request = if (second_is_queue) QueueElem(params[1].?) else params[1].?;
        /// The response message type.
        pub const Response = if (params.len == 3) QueueElem(params[2].?) else ret;
    };
}

/// Registers every method of `Service` (a zig-protobuf service type,
/// `Svc(anole.grpc.Call, ErrorSet)`) on `router` with the handlers in
/// `impl`. For a `Server(Ctx)`, `Ctx` is its state type and `Call.ctx`
/// points at it. `registerWith` takes options.
pub fn register(comptime Ctx: type, router: *dusty.Router(Ctx), comptime Service: type, comptime impl: Service) void {
    registerWith(Ctx, router, Service, impl, .{});
}

/// `register`, with options for this registration (a message size limit,
/// data for the handlers).
///
/// `target` is the `*dusty.Router(Ctx)` or a `dusty.Router(Ctx).Group`
/// (`app.group(...)`): the routes run behind the router's middleware and,
/// for a group, the group's. The gRPC paths (`/pkg.Service/Method`) and
/// the transcoded REST paths come from the proto, so a group's prefix does
/// not apply to them.
pub fn registerWith(comptime Ctx: type, target: anytype, comptime Service: type, comptime impl: Service, options: RegisterOptions) void {
    const router = routerOf(Ctx, target);
    // The routes hand it to each call; it lives as long as the router.
    const registration = router.arena.allocator().create(RegisterOptions) catch @panic("OOM");
    registration.* = options;
    const info = @typeInfo(Service).@"struct";
    inline for (info.field_names, info.field_types) |name, F| {
        const path = "/" ++ Service.package ++ "." ++ Service.service_name ++ "/" ++ name;
        const handler = @field(impl, name);
        const M = Method(F);
        const Adapter = struct {
            fn run(ctx: ?*anyopaque, req: *dusty.Request, res: *dusty.Response) !void {
                try serve(M, handler, ctx, req, res);
            }
        };
        const route = if (Ctx == void) struct {
            fn h(req: *dusty.Request, res: *dusty.Response) anyerror!void {
                return Adapter.run(null, req, res);
            }
        }.h else struct {
            fn h(ctx: *Ctx, req: *dusty.Request, res: *dusty.Response) anyerror!void {
                return Adapter.run(ctx, req, res);
            }
        }.h;
        const route_options: dusty.RouteOptions = .{ .data = registration, .no_wait = options.no_wait and M.kind == .unary, .kind = .grpc };
        addRoute(Ctx, target, .post, path, route, route_options);
        if (M.kind == .unary and comptime hasNoSideEffects(Service, name)) addRoute(Ctx, target, .get, path, route, route_options);
        if (comptime transcode.annotated(Service, name)) {
            if (options.transcode) transcode.registerMethod(Ctx, target, Service, name, M, handler, registration);
        }
    }
}

/// The router behind a registration target: a `*Router(Ctx)` or a
/// `Router(Ctx).Group`.
pub fn routerOf(comptime Ctx: type, target: anytype) *dusty.Router(Ctx) {
    const R = dusty.Router(Ctx);
    return if (@TypeOf(target) == *R) target else if (@TypeOf(target) == R.Group) target.router else @compileError("a gRPC service is registered on a *Router or a Router.Group");
}

/// The middleware a route registered on `target` runs: the router's, and
/// the group's after them.
pub fn chainOf(comptime Ctx: type, target: anytype) []const dusty.Middleware(Ctx) {
    return if (@TypeOf(target) == *dusty.Router(Ctx)) target.middlewares else target.chain();
}

/// Registers a route on `target` as given: a group's prefix is not added.
pub fn addRoute(comptime Ctx: type, target: anytype, method: ?dusty.Method, path: []const u8, handler: dusty.Router(Ctx).Handler, opts: dusty.RouteOptions) void {
    if (@TypeOf(target) == *dusty.Router(Ctx)) target.addRouteWith(method, path, handler, opts) else target.addRouteUnprefixed(method, path, handler, opts);
}

/// Whether the method is marked `option idempotency_level =
/// NO_SIDE_EFFECTS`, which zig-protobuf's codegen keeps in the service's
/// `_method_options`.
fn hasNoSideEffects(comptime Service: type, comptime method: []const u8) bool {
    if (!@hasDecl(Service, "_method_options")) return false;
    const all = Service._method_options;
    if (!@hasField(@TypeOf(all), method)) return false;
    const options = @field(all, method);
    if (!@hasField(@TypeOf(options), "idempotency_level")) return false;
    return std.mem.eql(u8, @tagName(options.idempotency_level), "NO_SIDE_EFFECTS");
}

fn serve(comptime M: type, comptime handler: anytype, ctx: ?*anyopaque, req: *dusty.Request, res: *dusty.Response) !void {
    const options: *const RegisterOptions = if (req.route) |route|
        (if (route.data) |d| @ptrCast(@alignCast(d)) else &default_options)
    else
        &default_options;
    var call: Call = undefined;
    const timeout_ns = begin(&call, ctx, req, res, options, M.kind, true) catch |err| switch (err) {
        error.Answered => return,
        else => |e| return e,
    };
    // A call in flight on the console's `/conns` (a refused one never began).
    dusty.gauges.add(req.io, .grpc_calls, 1);
    defer dusty.gauges.add(req.io, .grpc_calls, -1);
    // A unary response is collected in the call's arena and sent whole
    // (`endBody`): HEADERS, DATA and the trailers in one go, with no
    // streaming queue or writer between (#99). The streaming kinds stream.
    var out_buf: [16 * 1024]u8 = undefined;
    var collected: std.ArrayList(u8) = .empty;
    call.impl.sink = if (M.kind == .unary) .{ .collect = &collected } else .{ .armed = &out_buf };
    // A call can outlive the server's request timeout: the client's own
    // deadline bounds it, and `max_call_duration`; reading the request
    // messages is bounded by `read_timeout`.
    setDeadline(&call, timeout_ns, options.max_call_duration);
    defer boundTheRest(&call);

    if (call.impl.get) call.impl.get_message = getMessage(&call) catch |err| return finish(&call, err);

    var in_buf: [16 * 1024]u8 = undefined;
    // A streaming call's body has no lifetime cap: each message is bounded
    // by max_message_size.
    var body = try req.readerLimited(&in_buf, null);

    const result = switch (M.kind) {
        .unary => runUnary(M, handler, &call, &body),
        .server_streaming => runServerStreaming(M, handler, &call, &body),
        .client_streaming => runClientStreaming(M, handler, &call, &body),
        .bidi_streaming => runBidi(M, handler, &call, &body),
    };
    return finish(&call, result);
}

/// Starts a call from its request: the protocol and codec from the content
/// type (Connect GET: the query), the message encodings both ways, and the
/// response's head. Returns the client's timeout in nanoseconds (null: it
/// set none), or `error.Answered` when the call was refused and its
/// response is set (a plain HTTP status, or `finish` with a gRPC status):
/// the route has nothing more to do. A JSON codec is refused (415) unless
/// `accept_json`. `call` is set up whole; give it `impl.sink` (`.armed`
/// or `.collect`) before it writes.
pub fn begin(
    call: *Call,
    ctx: ?*anyopaque,
    req: *dusty.Request,
    res: *dusty.Response,
    options: *const RegisterOptions,
    method_kind: MethodKind,
    accept_json: bool,
) !?u64 {
    // Connect GET (only routed for unary methods without side effects):
    // the codec comes from the query, not a content type.
    const is_get = req.method == .get or req.method == .head;
    const content_type = req.headers.get("content-type") orelse "";
    const kind = (if (is_get) classifyGet(req.query.get("encoding") orelse "") else classify(content_type)) orelse {
        res.status = .unsupported_media_type;
        return error.Answered;
    };
    // gRPC proper needs trailers: HTTP/2 or HTTP/3 (gRFC G2). gRPC-Web and
    // Connect do not.
    if (kind.protocol == .grpc and req.version_major < 2) {
        res.status = .http_version_not_supported;
        return error.Answered;
    }
    // Connect's bare-message form is for unary methods only.
    if ((kind.protocol == .connect and method_kind != .unary) or (kind.codec == .json and !accept_json)) {
        res.status = .unsupported_media_type;
        return error.Answered;
    }

    call.* = .{
        .req = req,
        .res = res,
        .arena = req.arena,
        .io = req.io,
        .ctx = ctx,
        .data = options.data,
        .impl = .{
            .max_message_size = options.max_message_size,
            .max_received_bytes = options.max_received_bytes,
            .read_timeout = options.read_timeout,
            .protocol = kind.protocol,
            .delivery = deliveries.get(kind.protocol),
            .codec = kind.codec,
            .get = is_get,
        },
    };
    res.status = .ok;
    try res.header("content-type", kind.response_type);

    switch (call.impl.protocol) {
        .grpc, .grpc_web, .grpc_web_text, .connect_stream => {
            const prefix = if (call.impl.protocol == .connect_stream) "connect-" else "grpc-";
            var name_buf: [32]u8 = undefined;
            if (req.headers.get(concat(&name_buf, prefix, "content-encoding", "encoding"))) |enc| {
                call.impl.request_compression = Compression.parse(enc) orelse {
                    // Not `concat`: the response keeps the name past this frame.
                    try res.header(if (call.impl.protocol == .connect_stream) "connect-accept-encoding" else "grpc-accept-encoding", acceptEncoding());
                    try finish(call, call.fail(.unimplemented, "unsupported message encoding"));
                    return error.Answered;
                };
                if (call.impl.request_compression == .gzip and !features.compression) {
                    try finish(call, call.fail(.unimplemented, "gzip is not built in"));
                    return error.Answered;
                }
            }
            const compress = switch (options.response_compression) {
                .mirror => call.impl.request_compression == .gzip,
                .accepted => true,
                .never => false,
            };
            if (features.compression and compress) if (req.headers.get(concat(&name_buf, prefix, "accept-encoding", "accept-encoding"))) |accepted| {
                if (std.mem.indexOf(u8, accepted, "gzip") != null) call.impl.response_compression = .gzip;
            };
            if (call.impl.response_compression == .gzip) try res.header(if (call.impl.protocol == .connect_stream) "connect-content-encoding" else "grpc-encoding", "gzip");
            try res.header(if (call.impl.protocol == .connect_stream) "connect-accept-encoding" else "grpc-accept-encoding", acceptEncoding());
        },
        // HTTP's own Content-Encoding: dusty decodes the request body and
        // compresses the response (JSON; protobuf is not on its list).
        .connect => res.compress = true,
        // Only `serveTranscoded` makes these.
        .http_json => unreachable,
    }

    var timeout_ns: ?u64 = null;
    if (call.impl.protocol == .connect or call.impl.protocol == .connect_stream) {
        if (req.headers.get("connect-timeout-ms")) |value| {
            const ms = std.fmt.parseInt(u64, value, 10) catch {
                try finish(call, call.fail(.invalid_argument, "malformed connect-timeout-ms"));
                return error.Answered;
            };
            timeout_ns = ms *| std.time.ns_per_ms;
        }
    } else if (req.headers.get("grpc-timeout")) |value| {
        timeout_ns = deadline.parseTimeout(value) catch {
            try finish(call, call.fail(.internal, "malformed grpc-timeout"));
            return error.Answered;
        };
    }
    return timeout_ns;
}

/// `prefix ++ grpc_name` or `prefix ++ connect_name`: the header names
/// gRPC and Connect use for the same thing.
fn concat(buf: *[32]u8, prefix: []const u8, connect_name: []const u8, grpc_name: []const u8) []const u8 {
    const name = if (std.mem.eql(u8, prefix, "connect-")) connect_name else grpc_name;
    @memcpy(buf[0..prefix.len], prefix);
    @memcpy(buf[prefix.len..][0..name.len], name);
    return buf[0 .. prefix.len + name.len];
}

const Kind = struct { protocol: Protocol, codec: Codec, response_type: []const u8 };

/// The protocol and codec a content type asks for, and the content type to
/// answer with; null for one this does not serve.
fn classify(content_type: []const u8) ?Kind {
    const ct = std.mem.trim(u8, content_type[0 .. std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len], " \t");
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(ct, "application/grpc") or eq(ct, "application/grpc+proto"))
        return .{ .protocol = .grpc, .codec = .proto, .response_type = "application/grpc" };
    if (eq(ct, "application/grpc-web") or eq(ct, "application/grpc-web+proto"))
        return .{ .protocol = .grpc_web, .codec = .proto, .response_type = "application/grpc-web+proto" };
    if (eq(ct, "application/grpc-web-text") or eq(ct, "application/grpc-web-text+proto"))
        return .{ .protocol = .grpc_web_text, .codec = .proto, .response_type = "application/grpc-web-text+proto" };
    if (eq(ct, "application/proto"))
        return .{ .protocol = .connect, .codec = .proto, .response_type = "application/proto" };
    if (eq(ct, "application/json"))
        return .{ .protocol = .connect, .codec = .json, .response_type = "application/json" };
    if (eq(ct, "application/connect+proto"))
        return .{ .protocol = .connect_stream, .codec = .proto, .response_type = "application/connect+proto" };
    if (eq(ct, "application/connect+json"))
        return .{ .protocol = .connect_stream, .codec = .json, .response_type = "application/connect+json" };
    return null;
}

/// Connect GET's `encoding` query parameter, as `classify` answers.
fn classifyGet(encoding: []const u8) ?Kind {
    if (std.mem.eql(u8, encoding, "proto"))
        return .{ .protocol = .connect, .codec = .proto, .response_type = "application/proto" };
    if (std.mem.eql(u8, encoding, "json"))
        return .{ .protocol = .connect, .codec = .json, .response_type = "application/json" };
    return null;
}

/// Connect GET: the request message from the query (`message`, `base64`,
/// `compression`), back to the codec's bytes. Unknown parameters are
/// ignored, as the protocol asks.
pub fn getMessage(call: *Call) ![]const u8 {
    const query = &call.req.query;
    if (query.get("connect")) |version| {
        if (!std.mem.eql(u8, version, "v1")) return call.fail(.invalid_argument, "unsupported connect protocol version");
    }
    const compression: Compression = if (query.get("compression")) |name|
        Compression.parse(name) orelse return call.fail(.unimplemented, "unsupported compression; supported: " ++ comptime acceptEncoding())
    else
        .identity;
    if (compression == .gzip and !features.compression) return call.fail(.unimplemented, "gzip is not built in");
    const base64 = if (query.get("base64")) |flag| std.mem.eql(u8, flag, "1") else false;
    return decodeGetMessage(call.arena, query.get("message") orelse "", base64, compression, call.impl.max_message_size) catch |err| switch (err) {
        error.InvalidBase64 => call.fail(.invalid_argument, "message is not URL-safe base64"),
        else => |e| e,
    };
}

/// The `message` query parameter of a Connect GET (already percent-decoded)
/// back to the codec's bytes: URL-safe base64 (padded or not) undone when
/// `base64`, then inflated for gzip; at most `max_message_size` bytes.
fn decodeGetMessage(arena: std.mem.Allocator, text: []const u8, base64: bool, compression: Compression, max_message_size: usize) ![]const u8 {
    var message = text;
    if (base64) {
        const trimmed = std.mem.trimEnd(u8, message, "=");
        const decoder = std.base64.url_safe_no_pad.Decoder;
        const len = decoder.calcSizeForSlice(trimmed) catch return error.InvalidBase64;
        const decoded = try arena.alloc(u8, len);
        decoder.decode(decoded, trimmed) catch return error.InvalidBase64;
        message = decoded;
    }
    // An empty message is never decompressed.
    if (compression == .gzip and message.len > 0) message = try frame.decompressGzip(arena, message, max_message_size);
    if (message.len > max_message_size) return error.MessageTooLarge;
    return message;
}

fn acceptEncoding() []const u8 {
    return if (features.compression) "identity,gzip" else "identity";
}

/// Sends the status (and trailing metadata) the protocol's way and ends
/// the response. Runs even when the call's task was canceled by its
/// deadline. `result`'s error, if any, is the status: `call.fail`'s, or
/// one this maps (a canceled call, a message over the limit, a frame that
/// does not decode...), UNKNOWN for any other.
pub fn finish(call: *Call, result: anyerror!void) !void {
    // A cancel the call's deadline did not make (the server stopping, the
    // stream reset) stays the task's: re-armed once the status is out.
    // The deadline's own is consumed: the call answers it.
    var rearm = false;
    defer if (rearm) call.io.recancel();
    const protection = call.io.swapCancelProtection(.blocked);
    defer _ = call.io.swapCancelProtection(protection);
    if (result) |_| {} else |err| switch (err) {
        error.GrpcStatus => {},
        error.Canceled => {
            rearm = !call.req._claimTimeoutCancel();
            if (call.deadlineExceeded()) {
                call.status = .deadline_exceeded;
                call.status_message = "deadline exceeded";
            } else {
                call.status = .cancelled;
                call.status_message = "cancelled";
            }
        },
        error.MessageTooLarge => {
            call.status = .resource_exhausted;
            call.status_message = "message larger than the limit";
        },
        // The buffer budget (#131): `readWhole`'s, or `Request.body`'s 503.
        error.Overloaded, error.ServiceUnavailable => {
            call.status = .unavailable;
            call.status_message = "the server's buffers are full; retry";
        },
        error.CallLimitExceeded => {
            call.status = .resource_exhausted;
            call.status_message = "request messages over the call's limit";
        },
        error.ReadTimeout => {
            call.status = .deadline_exceeded;
            call.status_message = "request message not received in time";
        },
        error.DecodeFailed, error.TruncatedFrame, error.InvalidCompressedFlag, error.CompressionMismatch, error.MalformedCompressedMessage => {
            call.status = .internal;
            call.status_message = switch (err) {
                error.DecodeFailed => "request message does not decode",
                error.TruncatedFrame => "request message frame cut short",
                error.InvalidCompressedFlag => "invalid compressed flag in a message frame",
                error.CompressionMismatch => "compressed message without a message encoding",
                else => "malformed compressed message",
            };
        },
        error.ExpectedUnaryMessage => {
            call.status = .unimplemented;
            call.status_message = "more than one request message for a unary method";
        },
        // `Response.abort`: the stream is reset, with no status to send.
        error.ResponseAborted => return err,
        // The peer is gone: nothing can be told.
        error.ConnectionResetByPeer, error.BrokenPipe => return,
        else => {
            const path = call.req.url[0 .. std.mem.indexOfScalar(u8, call.req.url, '?') orelse call.req.url.len];
            if (call.res.peerGone()) {
                log.debug("{s}: {t} after the client went away", .{ path, err });
                return;
            }
            // The error's name stays here; the client gets a generic
            // message (grpc-java's), not an internal identifier.
            if (call.req.id.len > 0) {
                log.warn("{s} failed with error.{t} (request {s}); the client gets UNKNOWN", .{ path, err, call.req.id });
            } else {
                log.warn("{s} failed with error.{t}; the client gets UNKNOWN", .{ path, err });
            }
            call.status = .unknown;
            call.status_message = unknown_error_message;
        },
    }
    switch (call.impl.protocol) {
        .grpc => {
            // Static text: the response keeps the slice, and HTTP/2 sends the
            // trailers from its writer task after this frame has returned.
            try call.res.trailer("grpc-status", statusText(call.status));
            if (call.status_message.len > 0) try call.res.trailer("grpc-message", try percentEncode(call.arena, call.status_message));
            for (call.impl.trailers.items) |t| try call.res.trailer(t.key, t.value);
            // Nothing written: the status goes out with an empty body.
            try endBody(call);
        },
        .grpc_web, .grpc_web_text => {
            // The trailers are a last frame, flagged 0x80, of HTTP/1-style
            // header lines.
            var block: std.ArrayList(u8) = .empty;
            try block.print(call.arena, "grpc-status:{d}\r\n", .{@backingInt(call.status)});
            if (call.status_message.len > 0) try block.print(call.arena, "grpc-message:{s}\r\n", .{try percentEncode(call.arena, call.status_message)});
            for (call.impl.trailers.items) |t| try block.print(call.arena, "{s}:{s}\r\n", .{ t.key, t.value });
            try writeFrame(call, 0x80, block.items);
            try endBody(call);
        },
        .connect_stream => {
            var json: std.ArrayList(u8) = .empty;
            try json.appendSlice(call.arena, "{");
            if (call.status != .ok) {
                try json.print(call.arena, "\"error\":{{\"code\":\"{s}\",\"message\":{f}}}", .{ connectCode(call.status), std.json.fmt(call.status_message, .{}) });
            }
            if (call.impl.trailers.items.len > 0) {
                if (call.status != .ok) try json.appendSlice(call.arena, ",");
                try json.appendSlice(call.arena, "\"metadata\":{");
                for (call.impl.trailers.items, 0..) |t, i| {
                    if (i > 0) try json.appendSlice(call.arena, ",");
                    try json.print(call.arena, "{f}:[{f}]", .{ std.json.fmt(t.key, .{}), std.json.fmt(t.value, .{}) });
                }
                try json.appendSlice(call.arena, "}");
            }
            try json.appendSlice(call.arena, "}");
            // End-of-stream message: flag 0x02, never compressed.
            try writeFrame(call, 0x02, json.items);
            try endBody(call);
        },
        .connect => {
            for (call.impl.trailers.items) |t| {
                try call.res.header(try std.fmt.allocPrint(call.arena, "trailer-{s}", .{t.key}), t.value);
            }
            if (call.status == .ok) {
                call.res.body = call.impl.unary_response orelse "";
            } else {
                call.res.status = connectHttpStatus(call.status);
                call.res.header("content-type", "application/json") catch |err| return cutShort(call, err);
                call.res.body = try std.fmt.allocPrint(call.arena, "{{\"code\":\"{s}\",\"message\":{f}}}", .{ connectCode(call.status), std.json.fmt(call.status_message, .{}) });
            }
        },
        .http_json => {
            if (call.impl.sink == .stream or (call.impl.sink.started() and call.status == .ok)) {
                // A server stream's array has started, under a 200: an error
                // now can only cut it short, which the client sees as a
                // reset stream (HTTP/2) or a body without its last chunk
                // (HTTP/1.1), never as a complete array. Envoy does the same.
                if (call.status != .ok) {
                    if (call.res.peerGone()) return;
                    const path = call.req.url[0 .. std.mem.indexOfScalar(u8, call.req.url, '?') orelse call.req.url.len];
                    log.warn("{s}: JSON stream cut short by {t}: {s}", .{ path, call.status, call.status_message });
                    return call.res.abort();
                }
                for (call.impl.trailers.items) |t| try call.res.trailer(t.key, t.value);
                try writeBytes(call, "]");
                try endBody(call);
            } else {
                // Nothing has gone out (an error ends a stream collected in
                // a `.collect` sink as any other call: its elements are dropped).
                // Trailing metadata as headers, as grpc-gateway sends it.
                for (call.impl.trailers.items) |t| {
                    try call.res.header(try std.fmt.allocPrint(call.arena, "grpc-trailer-{s}", .{t.key}), t.value);
                }
                if (call.status == .ok) {
                    // A server stream that sent nothing is an empty array.
                    call.res.body = call.impl.unary_response orelse "[]";
                } else {
                    call.res.status = connectHttpStatus(call.status);
                    call.res.body = try transcode.errorBody(call.arena, @backingInt(call.status), call.status_message);
                }
            }
        },
    }
}

/// The status could not be written as it had to be: the response is cut
/// short, so it cannot pass for a finished one. Nothing to do when the
/// peer is gone.
fn cutShort(call: *Call, err: anyerror) error{ResponseAborted}!void {
    if (call.res.peerGone()) return;
    const path = call.req.url[0 .. std.mem.indexOfScalar(u8, call.req.url, '?') orelse call.req.url.len];
    log.warn("{s}: response cut short: {t}", .{ path, err });
    return call.res.abort();
}

/// Ends the response body: the stream, or the collected body (an empty
/// one when nothing was written).
fn endBody(call: *Call) error{ResponseAborted}!void {
    switch (call.impl.sink) {
        .stream => |*o| o.end() catch |err| return cutShort(call, err),
        .collect => |b| call.res.body = b.items,
        .unset, .armed => call.res.body = "",
    }
}

/// A request a `google.api.http` binding matched (transcode.zig): the
/// request message from the path, the query and the body, the handler, and
/// the response (or each message of a server stream, as elements of one
/// array) as JSON. Client and bidirectional streaming are not transcoded:
/// they answer UNIMPLEMENTED (501).
pub fn serveTranscoded(
    comptime M: type,
    comptime handler: anytype,
    comptime body: []const u8,
    comptime response_body: []const u8,
    ctx: ?*anyopaque,
    req: *dusty.Request,
    res: *dusty.Response,
    captures: []const transcode.Capture,
    options: *const RegisterOptions,
) !void {
    var call: Call = undefined;
    const timeout_ns = beginTranscoded(&call, ctx, req, res, options, M.kind) catch |err| switch (err) {
        error.Answered => return,
        else => |e| return e,
    };
    var out_buf: [16 * 1024]u8 = undefined;
    call.impl.sink = .{ .armed = &out_buf };
    // The body is read under the server's request timeout, as on any
    // route; the call's own deadline starts once the request is in.
    defer boundTheRest(&call);
    const request = transcodedRequest(M.Request, body, &call, captures) catch |err| return transcodeFailed(&call, err);
    setDeadline(&call, timeout_ns, options.max_call_duration);
    const result = switch (M.kind) {
        .unary => runTranscodedUnary(M, handler, response_body, &call, request),
        .server_streaming => runTranscodedStream(M, handler, response_body, &call, request),
        .client_streaming, .bidi_streaming => call.fail(.unimplemented, unimplemented_streaming),
    };
    return finish(&call, result);
}

/// `begin` for a transcoded request (a `google.api.http` binding): the
/// call speaks JSON, its response is `application/json` (compressed as any
/// HTTP response), and only unary and server-streaming methods take part.
/// Returns the client's grpc-timeout in nanoseconds, or `error.Answered`.
pub fn beginTranscoded(call: *Call, ctx: ?*anyopaque, req: *dusty.Request, res: *dusty.Response, options: *const RegisterOptions, method_kind: MethodKind) !?u64 {
    call.* = .{
        .req = req,
        .res = res,
        .arena = req.arena,
        .io = req.io,
        .ctx = ctx,
        .data = options.data,
        .impl = .{
            .max_message_size = options.max_message_size,
            .max_received_bytes = options.max_received_bytes,
            .read_timeout = options.read_timeout,
            .protocol = .http_json,
            .codec = .json,
            // A server stream's messages are the elements of one JSON array.
            .delivery = if (method_kind == .server_streaming) .array else deliveries.get(.http_json),
        },
    };
    res.status = .ok;
    try res.header("content-type", "application/json");
    // HTTP's own Content-Encoding, both ways (dusty decodes the request).
    res.compress = true;
    if (method_kind == .client_streaming or method_kind == .bidi_streaming) {
        try finish(call, call.fail(.unimplemented, unimplemented_streaming));
        return error.Answered;
    }
    if (req.headers.get("grpc-timeout")) |value| {
        return deadline.parseTimeout(value) catch {
            try finish(call, call.fail(.invalid_argument, "malformed grpc-timeout"));
            return error.Answered;
        };
    }
    return null;
}

/// What a transcoded call does when its request did not make a message
/// (`transcodedBody` or the decoding failed with `err`).
pub fn transcodeFailed(call: *Call, err: anyerror) !void {
    // The body did not arrive (the request timed out, or the peer went
    // away): nothing to answer, and the connection closes.
    if (err == error.ReadFailed or err == error.Canceled) return err;
    // Only a binding with a body can fail this way.
    if (err == error.UnsupportedMediaType) {
        call.res.status = .unsupported_media_type;
        call.res.body = try transcode.errorBody(call.arena, @backingInt(Code.invalid_argument), "the request body must be JSON (Content-Type: application/json)");
        return;
    }
    return finish(call, err);
}

const unimplemented_streaming = "client and bidirectional streaming methods are not transcoded; call them over gRPC, gRPC-Web or Connect";

/// The request message of a transcoded call; a request that does not make
/// one fails the call with INVALID_ARGUMENT.
fn transcodedRequest(comptime Req: type, comptime body: []const u8, call: *Call, captures: []const transcode.Capture) !Req {
    const body_text = try transcodedBody(call, body.len > 0, null);
    const query = if (std.mem.indexOfScalar(u8, call.req.url, '?')) |q| call.req.url[q + 1 ..] else "";
    var diag: transcode.Diagnostic = .{};
    return transcode.decodeRequest(Req, call.arena, body, body_text, captures, query, &diag) catch |err| switch (err) {
        error.InvalidArgument => call.fail(.invalid_argument, diag.message),
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// The body of a transcoded request whose binding takes one (`has_body`),
/// read in (or `whole`, when it is in memory already): at most the call's
/// `max_message_size`, and JSON (`error.UnsupportedMediaType` otherwise).
/// Empty when the binding takes none.
pub fn transcodedBody(call: *Call, has_body: bool, whole: ?[]const u8) ![]const u8 {
    if (!has_body) return "";
    const body_text = whole orelse blk: {
        var in_buf: [16 * 1024]u8 = undefined;
        // Bounded by max_message_size below, not by limits.body_max.
        var reader = try call.req.readerLimited(&in_buf, null);
        const hint = if (reader.decode == null) call.req.content_length else null;
        break :blk dusty.allocRemainingHinted(&reader.interface, call.arena, call.impl.max_message_size +| 1, hint, bodyBudget(call)) catch |err| switch (err) {
            error.StreamTooLong => return error.MessageTooLarge,
            else => |e| return e,
        };
    };
    if (body_text.len > call.impl.max_message_size) return error.MessageTooLarge;
    // A body of another type is refused, so that a cross-site form or
    // `text/plain` request, which browsers send without asking first,
    // cannot reach the handler.
    if (std.mem.trim(u8, body_text, " \t\r\n").len > 0 and !isJsonType(call.req.headers.get("content-type") orelse ""))
        return error.UnsupportedMediaType;
    return body_text;
}

/// Whether a Content-Type is JSON: `application/json` or a `+json` type,
/// with any parameters.
fn isJsonType(content_type: []const u8) bool {
    const media = std.mem.trim(u8, content_type[0 .. std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len], " \t");
    if (std.ascii.eqlIgnoreCase(media, "application/json")) return true;
    return media.len > 5 and std.ascii.eqlIgnoreCase(media[media.len - 5 ..], "+json") and std.mem.indexOfScalar(u8, media, '/') != null;
}

fn runTranscodedUnary(comptime M: type, comptime handler: anytype, comptime response_body: []const u8, call: *Call, request: M.Request) !void {
    const response = try handler(call, request);
    call.impl.unary_response = try transcode.encodeResponse(M.Response, call.arena, response, response_body);
}

/// A server stream as one JSON array, sent element by element: `[` with
/// the first message, `,` before each next one, and `]` from `finish`.
fn runTranscodedStream(comptime M: type, comptime handler: anytype, comptime response_body: []const u8, call: *Call, request: M.Request) !void {
    var buf: [queue_len]M.Response = undefined;
    var responses: std.Io.Queue(M.Response) = .init(&buf);
    var group: std.Io.Group = .init;
    defer group.cancel(call.io);
    var handler_result: anyerror!void = {};
    try placement.concurrent(&group, call.io, .local, Tasks(M, handler).serverStreaming, .{ call, request, &responses, &handler_result });
    while (true) {
        const message = responses.getOne(call.io) catch |err| switch (err) {
            error.Closed => break,
            error.Canceled => return error.Canceled,
        };
        try writePayload(call, try transcode.encodeResponse(M.Response, call.arena, message, response_body));
    }
    try group.await(call.io);
    return handler_result;
}

/// Connect's name for a code: gRPC's, but "canceled".
fn connectCode(code: Code) []const u8 {
    return if (code == .cancelled) "canceled" else @tagName(code);
}

/// The HTTP status of a Connect unary error.
fn connectHttpStatus(code: Code) dusty.Status {
    return switch (code) {
        .ok => .ok,
        .cancelled => @fromBackingInt(@intCast(499)),
        .unknown, .internal, .data_loss => .internal_server_error,
        .invalid_argument, .failed_precondition, .out_of_range => .bad_request,
        .deadline_exceeded => .gateway_timeout,
        .not_found => .not_found,
        .already_exists, .aborted => .conflict,
        .permission_denied => .forbidden,
        .resource_exhausted => .too_many_requests,
        .unimplemented => .not_implemented,
        .unavailable => .service_unavailable,
        .unauthenticated => .unauthorized,
    };
}

/// grpc-message is percent-encoded UTF-8 (gRPC over HTTP/2, "Responses").
fn percentEncode(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |ch| {
        if (ch >= 0x20 and ch <= 0x7e and ch != '%') {
            try out.append(arena, ch);
        } else {
            try out.print(arena, "%{X:0>2}", .{ch});
        }
    }
    return out.items;
}

/// Where request frames are read and inflated, to be freed as soon as
/// they are decoded into the call's arena (the client's too).
pub const scratch = if (@import("builtin").is_test) std.testing.allocator else std.heap.smp_allocator;

/// What a request message counts against `max_received_bytes` beyond its
/// size: decoding allocates even for an empty one.
pub const per_message_charge = 64;

/// The next request message, or null at the end of the request. `streaming`
/// for the reader of a client- or bidirectional-streaming call, whose
/// client may wait before a message as long as it likes.
fn readRequest(comptime Req: type, call: *Call, body: *dusty.RequestBodyReader, streaming: bool) !?Req {
    const p = (try readPayload(call, body, streaming)) orelse return null;
    defer p.deinit();
    return try decodePayload(Req, call.arena, call.impl.codec, p.bytes);
}

/// A request message's bytes (`readPayload`): `bytes` until `deinit`.
pub const Payload = struct {
    bytes: []const u8,
    /// What `deinit` frees (in `scratch`), when the bytes are not the
    /// call's own.
    owned: ?[]u8 = null,

    pub fn deinit(p: Payload) void {
        if (p.owned) |o| scratch.free(o);
    }
};

/// The next request message as the client sent it (inflated, still in the
/// call's codec), or null at the end of the request; held to the call's
/// limits (`max_message_size`, `max_received_bytes`, `read_timeout`).
/// `streaming` as for `readRequest`.
pub fn readPayload(call: *Call, body: *dusty.RequestBodyReader, streaming: bool) !?Payload {
    var owned: ?[]u8 = null;
    errdefer if (owned) |p| scratch.free(p);
    const payload = switch (call.impl.protocol) {
        .connect => blk: {
            // The whole body is the one message (Connect GET: the query's).
            if (call.impl.unary_read) return null;
            call.impl.unary_read = true;
            if (call.impl.get_message) |message| break :blk message;
            break :blk try readWhole(call, body, call.impl.max_message_size +| 1, streaming);
        },
        .grpc_web_text => blk: {
            if (call.impl.text_input == null) {
                const text = try readWhole(call, body, call.impl.max_message_size *| 2 +| 4096, streaming);
                call.impl.text_input = .fixed(try decodeBase64Chunks(call.arena, text));
            }
            const msg = (try frame.readMessage(&call.impl.text_input.?, scratch, call.impl.max_message_size, call.impl.request_compression)) orelse return null;
            owned = msg.payload;
            break :blk msg.payload;
        },
        else => blk: {
            const msg = (try readFrame(call, &body.interface, streaming)) orelse return null;
            owned = msg.payload;
            break :blk msg.payload;
        },
    };
    if (payload.len > call.impl.max_message_size) return error.MessageTooLarge;
    call.impl.received +|= payload.len + per_message_charge;
    if (call.impl.received > call.impl.max_received_bytes) return error.CallLimitExceeded;
    return .{ .bytes = payload, .owned = owned };
}

/// The next message frame off the body, read into `scratch` within the
/// call's `read_timeout`.
fn readFrame(call: *Call, reader: *std.Io.Reader, streaming: bool) !?frame.Decoder.DecodedMessage {
    const timeout = call.impl.read_timeout orelse
        return frame.readMessage(reader, scratch, call.impl.max_message_size, call.impl.request_compression);
    if (streaming) {
        // Waiting for the next message is not timed; its bytes are.
        _ = reader.peekByte() catch |err| switch (err) {
            error.EndOfStream => return null,
            else => |e| return e,
        };
    }
    // A frame already whole in the buffer takes no waiting: no timer.
    if (frameBuffered(reader)) return frame.readMessage(reader, scratch, call.impl.max_message_size, call.impl.request_compression);
    const limit: dusty.Deadline = .init(call.io, .{ .duration = .{ .raw = timeout, .clock = .awake } });
    return limit.run(frame.readMessage, .{ reader, scratch, call.impl.max_message_size, call.impl.request_compression }) catch |err| switch (err) {
        error.Timeout => error.ReadTimeout,
        else => |e| e,
    };
}

/// Whether `reader` holds a whole message frame (header and payload).
fn frameBuffered(reader: *std.Io.Reader) bool {
    const buffered = reader.buffered();
    if (buffered.len < frame.header_size) return false;
    const length = std.mem.readInt(u32, buffered[1..5], .big);
    return buffered.len - frame.header_size >= length;
}

/// The request's share of the server's buffer budget (#131), given back
/// where the request's chain ends; null off a server.
fn bodyBudget(call: *Call) ?dusty.admission.Budget {
    const a = call.req._config._admission orelse return null;
    return .{ .state = a, .held = &call.req._body_held, .io = call.io };
}

/// The rest of the body, of at most `limit - 1` bytes, in the call's
/// arena, read within the call's `read_timeout`. Sized by the declared
/// length while nothing decodes it (`dusty.allocRemainingHinted`).
fn readWhole(call: *Call, body: *dusty.RequestBodyReader, limit: usize, streaming: bool) ![]u8 {
    const reader = &body.interface;
    const hint = if (body.decode == null) call.req.content_length else null;
    // A unary request is collected whole, so it counts against the
    // buffer budget like `Request.body`; a stream's messages don't (a
    // long stream would hold a reservation per message).
    const budget = if (streaming) null else bodyBudget(call);
    const read = struct {
        fn all(r: *std.Io.Reader, arena: std.mem.Allocator, max: usize, declared: ?usize, b: ?dusty.admission.Budget) ![]u8 {
            return dusty.allocRemainingHinted(r, arena, max, declared, b) catch |err| switch (err) {
                error.StreamTooLong => error.MessageTooLarge,
                else => |e| e,
            };
        }
    }.all;
    const timeout = call.impl.read_timeout orelse return read(reader, call.arena, limit, hint, budget);
    if (streaming) {
        _ = reader.peekByte() catch |err| switch (err) {
            error.EndOfStream => return &.{},
            else => |e| return e,
        };
    }
    const bound: dusty.Deadline = .init(call.io, .{ .duration = .{ .raw = timeout, .clock = .awake } });
    return bound.run(read, .{ reader, call.arena, limit, hint, budget }) catch |err| switch (err) {
        error.Timeout => error.ReadTimeout,
        else => |e| e,
    };
}

/// Once the call is done, what the server still does for the request
/// (send the response, read what is left of the body) is bounded by
/// `read_timeout` rather than by the call's deadline, or by none.
pub fn boundTheRest(call: *Call) void {
    const timeout = call.impl.read_timeout orelse return;
    call.req.setTimeout(timeout);
}

/// Sets the call's deadline: the client's (`client_ns`), capped at
/// `max_call_duration`, or that alone. With neither, the request's own
/// timeout is lifted: the call runs as long as its handler does.
pub fn setDeadline(call: *Call, client_ns: ?u64, max_call_duration: ?std.Io.Duration) void {
    call.deadline = deadlineOf(call.io, client_ns, max_call_duration);
    call.req.setDeadline(if (call.deadline) |d| .{ .deadline = d } else .none);
}

/// A call's deadline from now: the client's timeout (`client_ns`), capped
/// at `max_call_duration`, or that alone; null with neither.
pub fn deadlineOf(io: std.Io, client_ns: ?u64, max_call_duration: ?std.Io.Duration) ?std.Io.Clock.Timestamp {
    var ns = client_ns;
    if (max_call_duration) |max| {
        const cap: u64 = @intCast(std.math.clamp(max.toNanoseconds(), 0, std.math.maxInt(i64)));
        ns = if (ns) |n| @min(n, cap) else cap;
    }
    const n = ns orelse return null;
    return std.Io.Clock.Timestamp.now(io, .awake).addDuration(.{ .raw = .fromNanoseconds(@intCast(@min(n, std.math.maxInt(i64)))), .clock = .awake });
}

/// One request message's bytes decoded as `Req`, into `arena`, in `codec`:
/// `error.DecodeFailed` for bytes that are not a `Req`. The result does
/// not point into `payload`. Protobuf input nests at most zig-protobuf's
/// `recursion_limit` deep; JSON input, `transcode.max_json_depth`.
pub fn decodePayload(comptime Req: type, arena: std.mem.Allocator, codec: Codec, payload: []const u8) error{ DecodeFailed, OutOfMemory }!Req {
    switch (codec) {
        .proto => {
            var reader: std.Io.Reader = .fixed(payload);
            return Req.decode(&reader, arena) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.DecodeFailed,
            };
        },
        .json => {
            // Parsing into a message type that contains itself recurses
            // once per level.
            if (!transcode.jsonDepthWithin(payload, transcode.max_json_depth)) return error.DecodeFailed;
            const parsed = Req.jsonDecode(payload, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }, arena) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.DecodeFailed,
            };
            return parsed.value;
        },
    }
}

/// gRPC-Web text bodies may be several base64 chunks, each with its own
/// padding: decoded four characters at a time.
fn decodeBase64Chunks(arena: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var quad: [4]u8 = undefined;
    var n: usize = 0;
    for (text) |ch| {
        if (ch == '\r' or ch == '\n' or ch == ' ') continue;
        quad[n] = ch;
        n += 1;
        if (n == 4) {
            var bytes: [3]u8 = undefined;
            const len = std.base64.standard.Decoder.calcSizeForSlice(&quad) catch return error.DecodeFailed;
            std.base64.standard.Decoder.decode(bytes[0..len], &quad) catch return error.DecodeFailed;
            try out.appendSlice(arena, bytes[0..len]);
            n = 0;
        }
    }
    if (n != 0) return error.DecodeFailed;
    return out.items;
}

/// JSON as the proto3 mapping writes it (protojson, which Connect and JSON
/// transcoding both speak): a oneof's member is a field of the message.
/// zig-protobuf's default nests it in an object named after the oneof.
pub const json_options: @import("protobuf").json.Options = .{ .emit_oneof_field_name = false };

fn encodeMessage(comptime Msg: type, call: *Call, message: Msg) ![]const u8 {
    switch (call.impl.codec) {
        .proto => {
            var encoded: std.Io.Writer.Allocating = .init(call.arena);
            try message.encode(&encoded.writer, call.arena);
            return encoded.written();
        },
        .json => return message.jsonEncode(.{}, json_options, call.arena),
    }
}

fn writeResponse(comptime Resp: type, call: *Call, message: Resp) !void {
    // A collected, uncompressed binary gRPC response encodes straight into
    // the body, behind room kept for the frame's 5-byte prefix, which is
    // filled in once the length is known (nilo's `prefixed`): the body is
    // the encoded message itself, never copied.
    if (call.impl.sink == .collect and call.impl.sink.collect.items.len == 0 and call.impl.codec == .proto and
        call.impl.response_compression == .identity and
        (call.impl.protocol == .grpc or call.impl.protocol == .grpc_web))
    {
        var encoded: std.Io.Writer.Allocating = .init(call.arena);
        try encoded.writer.splatByteAll(0, frame.header_size);
        try message.encode(&encoded.writer, call.arena);
        var list = encoded.toArrayList();
        std.mem.writeInt(u32, list.items[1..5], @intCast(list.items.len - frame.header_size), .big);
        call.impl.sink.collect.* = list;
        return;
    }
    return writePayload(call, try encodeMessage(Resp, call, message));
}

/// One response message, encoded in the call's codec already: framed (and
/// compressed) and written, or kept for `finish` (Connect unary, a unary
/// transcoded call), or written as the next element of a JSON array (a
/// server stream transcoded). `payload` must live as long as the call.
pub fn writePayload(call: *Call, payload: []const u8) !void {
    switch (call.impl.delivery) {
        .kept => call.impl.unary_response = payload,
        .array => try writeBytes(call, try std.mem.concat(call.arena, u8, &.{ if (call.impl.sink.started()) "," else "[", payload })),
        .framed => {
            // Collected and not compressed: the frame goes straight into
            // the body, one copy.
            if (call.impl.sink == .collect and call.impl.response_compression == .identity and call.impl.protocol != .grpc_web_text) {
                const b = call.impl.sink.collect;
                var head: [frame.header_size]u8 = undefined;
                head[0] = 0;
                std.mem.writeInt(u32, head[1..5], @intCast(payload.len), .big);
                try b.ensureUnusedCapacity(call.arena, head.len + payload.len);
                b.appendSliceAssumeCapacity(&head);
                b.appendSliceAssumeCapacity(payload);
                return;
            }
            try writeBytes(call, try frame.encodeWithCompression(call.arena, payload, call.impl.response_compression));
        },
    }
}

/// The decimal text of a status code, for the grpc-status trailer. Static,
/// so it outlives the call: a response holds its trailer values by
/// reference until they are on the wire.
fn statusText(code: status_mod.Code) []const u8 {
    const texts = comptime blk: {
        const values = @typeInfo(status_mod.Code).@"enum".field_values;
        var out: [values.len][]const u8 = undefined;
        for (values) |v| out[v] = std.fmt.comptimePrint("{d}", .{v});
        break :blk out;
    };
    return texts[@backingInt(code)];
}

/// How a protocol's response messages reach the body: each framed (and
/// written), the last one kept for `finish` to send whole, or each an
/// element of one JSON array (a transcoded server stream, which
/// `beginTranscoded` picks per method).
const Delivery = enum { framed, kept, array };

/// Each protocol's `Delivery`, stored on the call by `begin`. Add a
/// protocol by adding its row (the compiler checks every one is here).
const deliveries: std.EnumArray(Protocol, Delivery) = .init(.{
    .grpc = .framed,
    .grpc_web = .framed,
    .grpc_web_text = .framed,
    .connect = .kept,
    .connect_stream = .framed,
    .http_json = .kept,
});

/// One frame with these flags (gRPC-Web's trailers, Connect's end of
/// stream).
fn writeFrame(call: *Call, flags: u8, payload: []const u8) !void {
    const framed = try call.arena.alloc(u8, frame.header_size + payload.len);
    framed[0] = flags;
    std.mem.writeInt(u32, framed[1..5], @intCast(payload.len), .big);
    @memcpy(framed[frame.header_size..], payload);
    try writeBytes(call, framed);
}

/// One response message of a stream of any length, in the call's codec:
/// `writePayload`, but framed (compressed, base64 for gRPC-Web text) in
/// `scratch` and freed once written, so that a long stream does not grow
/// the call's arena. Collected calls (a `.collect` sink) and the
/// protocols that keep the message for `finish` go through `writePayload`.
pub fn writeStreamed(call: *Call, payload: []const u8) !void {
    if (call.impl.sink == .collect) return writePayload(call, payload);
    switch (call.impl.delivery) {
        .framed => {
            const framed = try frame.encodeWithCompression(scratch, payload, call.impl.response_compression);
            defer scratch.free(framed);
            return writeBytesWith(call, framed, scratch);
        },
        .array => {
            try writeBytesWith(call, if (call.impl.sink.started()) "," else "[", scratch);
            return writeBytesWith(call, payload, scratch);
        },
        .kept => return writePayload(call, payload),
    }
}

/// Response body bytes, base64-encoded for gRPC-Web text, starting the
/// response with the first.
fn writeBytes(call: *Call, bytes: []const u8) !void {
    return writeBytesWith(call, bytes, call.arena);
}

/// `writeBytes`, with gRPC-Web text's base64 made with `allocator` (and
/// freed after, unless it is the call's arena).
fn writeBytesWith(call: *Call, bytes: []const u8, allocator: std.mem.Allocator) !void {
    const encoded: ?[]u8 = if (call.impl.protocol == .grpc_web_text)
        try allocator.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len))
    else
        null;
    defer if (encoded) |enc| if (allocator.ptr != call.arena.ptr) allocator.free(enc);
    const data = if (encoded) |enc| std.base64.standard.Encoder.encode(enc, bytes) else bytes;
    try call.impl.write_lock.lock(call.io);
    defer call.impl.write_lock.unlock(call.io);
    // On the tag, so the writer is not copied out of the sink.
    const sink = &call.impl.sink;
    sw: switch (std.meta.activeTag(sink.*)) {
        // No stream was set up (a call refused or failed before it could
        // be, as `begin` leaves it): the body is collected and sent whole.
        .unset => {
            const b = try call.arena.create(std.ArrayList(u8));
            b.* = .empty;
            sink.* = .{ .collect = b };
            continue :sw .collect;
        },
        .armed => {
            // Opened before the store: a failed open leaves the sink armed.
            const out = try call.res.stream(sink.armed);
            sink.* = .{ .stream = out };
            continue :sw .stream;
        },
        .collect => return sink.collect.appendSlice(call.arena, data),
        .stream => {
            const out = &sink.stream;
            out.interface.writeAll(data) catch return out.err orelse error.WriteFailed;
            out.interface.flush() catch return out.err orelse error.WriteFailed;
        },
    }
}

fn runUnary(comptime M: type, comptime handler: anytype, call: *Call, body: *dusty.RequestBodyReader) !void {
    const request = (try readRequest(M.Request, call, body, false)) orelse
        return call.fail(.unimplemented, "a unary call needs one request message");
    if (try readRequest(M.Request, call, body, false) != null) return error.ExpectedUnaryMessage;
    const response = try handler(call, request);
    try writeResponse(M.Response, call, response);
}

const queue_len = 16;

fn runServerStreaming(comptime M: type, comptime handler: anytype, call: *Call, body: *dusty.RequestBodyReader) !void {
    const request = (try readRequest(M.Request, call, body, false)) orelse
        return call.fail(.unimplemented, "a server-streaming call needs one request message");
    if (try readRequest(M.Request, call, body, false) != null) return error.ExpectedUnaryMessage;
    var buf: [queue_len]M.Response = undefined;
    var responses: std.Io.Queue(M.Response) = .init(&buf);
    var group: std.Io.Group = .init;
    defer group.cancel(call.io);
    var handler_result: anyerror!void = {};
    try placement.concurrent(&group, call.io, .local, Tasks(M, handler).serverStreaming, .{ call, request, &responses, &handler_result });
    try pumpResponses(M.Response, call, &responses);
    try group.await(call.io);
    return handler_result;
}

/// The tasks of a streaming call, made concrete per method (a task cannot
/// be a generic function).
fn Tasks(comptime M: type, comptime handler: anytype) type {
    return struct {
        fn serverStreaming(call: *Call, request: M.Request, responses: *std.Io.Queue(M.Response), result: *anyerror!void) std.Io.Cancelable!void {
            defer responses.close(call.io);
            handler(call, request, responses) catch |err| {
                result.* = err;
            };
        }

        fn bidi(call: *Call, requests: *std.Io.Queue(M.Request), responses: *std.Io.Queue(M.Response), result: *anyerror!void) std.Io.Cancelable!void {
            defer responses.close(call.io);
            defer requests.close(call.io);
            handler(call, requests, responses) catch |err| {
                result.* = err;
            };
        }

        /// Decodes each request message into the queue, closing it at the
        /// end of the body.
        fn readRequests(call: *Call, body: *dusty.RequestBodyReader, requests: *std.Io.Queue(M.Request), result: *anyerror!void) std.Io.Cancelable!void {
            defer requests.close(call.io);
            while (true) {
                const message = readRequest(M.Request, call, body, true) catch |err| {
                    result.* = err;
                    return;
                } orelse return;
                requests.putOne(call.io, message) catch |err| switch (err) {
                    // The handler is done reading.
                    error.Closed => return,
                    error.Canceled => return error.Canceled,
                };
            }
        }
    };
}

/// Frames each response the handler queues until it closes the queue.
fn pumpResponses(comptime Resp: type, call: *Call, responses: *std.Io.Queue(Resp)) !void {
    while (true) {
        const message = responses.getOne(call.io) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => return error.Canceled,
        };
        try writeResponse(Resp, call, message);
    }
}

fn runClientStreaming(comptime M: type, comptime handler: anytype, call: *Call, body: *dusty.RequestBodyReader) !void {
    var buf: [queue_len]M.Request = undefined;
    var requests: std.Io.Queue(M.Request) = .init(&buf);
    var group: std.Io.Group = .init;
    defer group.cancel(call.io);
    var reader_result: anyerror!void = {};
    try placement.concurrent(&group, call.io, .local, Tasks(M, handler).readRequests, .{ call, body, &requests, &reader_result });
    const response = handler(call, &requests) catch |err| {
        // The reader's failure, if it failed first, says more.
        reader_result catch |rerr| return rerr;
        return err;
    };
    requests.close(call.io);
    try group.await(call.io);
    try reader_result;
    try writeResponse(M.Response, call, response);
}

fn runBidi(comptime M: type, comptime handler: anytype, call: *Call, body: *dusty.RequestBodyReader) !void {
    var in_buf: [queue_len]M.Request = undefined;
    var requests: std.Io.Queue(M.Request) = .init(&in_buf);
    var out_buf: [queue_len]M.Response = undefined;
    var responses: std.Io.Queue(M.Response) = .init(&out_buf);
    var group: std.Io.Group = .init;
    defer group.cancel(call.io);
    var reader_result: anyerror!void = {};
    var handler_result: anyerror!void = {};
    try placement.concurrent(&group, call.io, .local, Tasks(M, handler).readRequests, .{ call, body, &requests, &reader_result });
    try placement.concurrent(&group, call.io, .local, Tasks(M, handler).bidi, .{ call, &requests, &responses, &handler_result });
    try pumpResponses(M.Response, call, &responses);
    try group.await(call.io);
    try reader_result;
    return handler_result;
}

test "fuzz: Connect GET messages, base64 and gzip" {
    try @import("../fuzz.zig").bytes(struct {
        fn check(input: []const u8) !void {
            if (input.len == 0) return;
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer arena.deinit();
            // The first byte picks base64 and gzip, and a limit.
            const base64 = input[0] & 1 != 0;
            const compression: Compression = if (input[0] & 2 != 0 and features.compression) .gzip else .identity;
            const max: usize = if (input[0] & 4 != 0) 64 else 1024;
            // Refusing the input is fine; running out of memory is not.
            const message = decodeGetMessage(arena.allocator(), input[1..], base64, compression, max) catch |err| {
                if (err == error.OutOfMemory) return err;
                return;
            };
            if (message.len > max) return error.OverLimit;
        }
    }.check, &.{
        "\x01CgJoaQ",
        "\x01CgJoaQ==",
        "\x00{\"message\":\"hi\"}",
        "\x03H4sIAAAAAAAAA-PiYGFgYGRgAAA",
        "\x07H4sIAAAAAAAA",
        "\x02\x1f\x8b\x08\x00",
    });
}

test "addTrailer refuses names and values that are not metadata" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var call: Call = .{ .req = undefined, .res = undefined, .arena = arena.allocator(), .io = undefined, .ctx = null, .impl = .{ .max_message_size = 0 } };
    try call.addTrailer("x-ok", "a value: 1");
    try call.addTrailer("x-empty", "");
    try call.addTrailer("x-data-bin", "AAEC/w==");
    try call.addBinaryTrailer("x-raw-bin", "\x00\r\n\xff");
    // A trailer, not a header: grpc-status-details-bin is sendable here.
    try call.addTrailer("grpc-status-details-bin", "AAEC");
    for ([_][2][]const u8{
        // Names the protocol owns.
        .{ "grpc-status", "v" },
        .{ "grpc-message", "v" },
        .{ "content-type", "v" },
        .{ "te", "v" },
        .{ "connect-x", "v" },
        .{ "trailer-x", "v" },
        // Not metadata.
        .{ "x-a", "one\r\ngrpc-status:0" },
        .{ "x-a", "nul\x00" },
        .{ "x-a", "caf\xc3\xa9" },
        .{ "X-Upper", "v" },
        .{ "x-a:b", "v" },
        .{ "x-a\r\nb", "v" },
        .{ "", "v" },
        .{ "x-data-bin", "AA\r\n" },
        .{ "x-data-bin", "not base64!" },
    }) |case| try std.testing.expectError(error.InvalidMetadata, call.addTrailer(case[0], case[1]));
    try std.testing.expectError(error.InvalidMetadata, call.addBinaryTrailer("x-text", "v"));
}

test "grpc: fail copies its message" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var call: Call = .{ .req = undefined, .res = undefined, .arena = arena.allocator(), .io = undefined, .ctx = null, .impl = .{ .max_message_size = 0 } };
    var buf: [16]u8 = undefined;
    const msg = try std.fmt.bufPrint(&buf, "no user {d}", .{7});
    try std.testing.expect(call.fail(.not_found, msg) == error.GrpcStatus);
    @memset(&buf, 'x');
    try std.testing.expectEqualStrings("no user 7", call.status_message);
}

test "grpc: failFmt sets the code and a formatted message" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var call: Call = .{ .req = undefined, .res = undefined, .arena = arena.allocator(), .io = undefined, .ctx = null, .impl = .{ .max_message_size = 0 } };
    try std.testing.expect(call.failFmt(.not_found, "no user {d}", .{42}) == error.GrpcStatus);
    try std.testing.expectEqualStrings("no user 42", call.status_message);
    try std.testing.expectEqual(Code.not_found, call.status);
}

test "percentEncode leaves printable ASCII and escapes the rest" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("not found: %25x%0A%C3%A9", try percentEncode(arena.allocator(), "not found: %x\né"));
}

test "grpc: writePayload and writeStreamed per protocol and sink" {
    const Row = struct {
        name: []const u8,
        protocol: Protocol,
        array: bool = false, // a transcoded server stream
        unset: bool = false, // no sink set up (a refused call)
        streamed: bool = false, // writeStreamed instead of writePayload
        gzip: bool = false, // body: the reference encoder's frame of each message
        messages: []const []const u8 = &.{"hi"},
        body: []const u8 = "",
        kept: ?[]const u8 = null,
    };
    const hi = "\x00\x00\x00\x00\x02hi";
    for ([_]Row{
        .{ .name = "grpc unary", .protocol = .grpc, .body = hi },
        .{ .name = "grpc_web unary", .protocol = .grpc_web, .body = hi },
        .{ .name = "connect_stream unary", .protocol = .connect_stream, .body = hi },
        .{ .name = "grpc_web_text: base64, no fast path", .protocol = .grpc_web_text, .body = "AAAAAAJoaQ==" },
        .{ .name = "grpc gzip", .protocol = .grpc, .gzip = true },
        .{ .name = "connect keeps the last", .protocol = .connect, .messages = &.{ "a", "hi" }, .kept = "hi" },
        .{ .name = "http_json unary keeps the last", .protocol = .http_json, .messages = &.{ "a", "hi" }, .kept = "hi" },
        .{ .name = "http_json array", .protocol = .http_json, .array = true, .messages = &.{ "{\"a\":1}", "{\"a\":2}" }, .body = "[{\"a\":1},{\"a\":2}" },
        .{ .name = "grpc server stream, collected", .protocol = .grpc, .streamed = true, .messages = &.{ "hi", "hi" }, .body = hi ++ hi },
        .{ .name = "grpc_web on unset collects", .protocol = .grpc_web, .unset = true, .body = hi },
        .{ .name = "grpc_web streamed on unset collects", .protocol = .grpc_web, .unset = true, .streamed = true, .body = hi },
        .{ .name = "array on unset", .protocol = .http_json, .array = true, .unset = true, .messages = &.{ "1", "2" }, .body = "[1,2" },
        .{ .name = "array streamed", .protocol = .http_json, .array = true, .streamed = true, .messages = &.{ "1", "2" }, .body = "[1,2" },
    }) |row| {
        errdefer std.debug.print("row: {s}\n", .{row.name});
        if (row.gzip and !features.compression) continue;
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var list: std.ArrayList(u8) = .empty;
        var call: Call = .{ .req = undefined, .res = undefined, .arena = arena, .io = std.testing.io, .ctx = null, .impl = .{
            .max_message_size = 0,
            .protocol = row.protocol,
            .delivery = if (row.array) .array else deliveries.get(row.protocol),
            .response_compression = if (row.gzip) .gzip else .identity,
            .sink = if (row.unset) .unset else .{ .collect = &list },
        } };
        var expected: std.ArrayList(u8) = .empty;
        try expected.appendSlice(arena, row.body);
        for (row.messages) |m| {
            try if (row.streamed) writeStreamed(&call, m) else writePayload(&call, m);
            if (row.gzip) try expected.appendSlice(arena, try frame.encodeWithCompression(arena, m, .gzip));
        }
        const body: []const u8 = switch (call.impl.sink) {
            .collect => |b| b.items,
            .unset, .armed, .stream => "",
        };
        try std.testing.expectEqualStrings(expected.items, body);
        try std.testing.expectEqual(row.kept, call.impl.unary_response);
        try std.testing.expectEqual(body.len > 0, call.impl.sink.started());
    }
    // Sink.started's cells without a write (the stream cell: the end-to-end tests).
    var empty: std.ArrayList(u8) = .empty;
    var x = "x".*;
    var one: std.ArrayList(u8) = .fromOwnedSlice(&x);
    for ([_]struct { Call.Sink, bool }{ .{ .unset, false }, .{ .{ .armed = &.{} }, false }, .{ .{ .collect = &empty }, false }, .{ .{ .collect = &one }, true } }) |c|
        try std.testing.expectEqual(c[1], c[0].started());
}

test "grpc: finish resets the response when its end or its content-type cannot be written" {
    // A stream whose end fails.
    const Broken = struct {
        var buf: [256]u8 = undefined;
        var out: std.Io.Writer = undefined;
        fn head(_: *anyopaque, _: dusty.Status, _: *const dusty.Headers, _: ?usize) std.Io.Writer.Error!void {}
        fn interim(_: *anyopaque, _: dusty.Status) std.Io.Writer.Error!void {}
        fn body(_: *anyopaque) *std.Io.Writer {
            return &out;
        }
        fn end(_: *anyopaque, _: ?*const dusty.Headers) std.Io.Writer.Error!void {
            return error.WriteFailed;
        }
        fn writeError(_: *anyopaque) ?dusty.Response.SendError {
            return null;
        }
        fn peerGone(_: *anyopaque) bool {
            return false;
        }
        const vtable: dusty.Sink.VTable = .{ .head = head, .interim = interim, .body = body, .end = end, .writeError = writeError, .peerGone = peerGone };
    };
    // The warnings are expected.
    const level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = level;
    for ([_]struct { name: []const u8, protocol: Protocol, max_headers: usize = 32, streamed: bool = true }{
        .{ .name = "grpc end", .protocol = .grpc },
        .{ .name = "grpc_web end", .protocol = .grpc_web },
        .{ .name = "connect_stream end", .protocol = .connect_stream },
        .{ .name = "http_json array end", .protocol = .http_json },
        .{ .name = "connect error content-type", .protocol = .connect, .max_headers = 0, .streamed = false },
    }) |row| {
        errdefer std.debug.print("row: {s}\n", .{row.name});
        var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        Broken.out = .fixed(&Broken.buf);
        var res = try dusty.Response._initSink(arena, std.testing.io, .{ .ptr = undefined, .vtable = &Broken.vtable }, row.max_headers);
        defer res.deinit();
        var req: dusty.Request = undefined;
        req.url = "/t";
        req.id = "";
        var stream_buf: [16]u8 = undefined;
        var call: Call = .{ .req = &req, .res = &res, .arena = arena, .io = std.testing.io, .ctx = null, .impl = .{
            .max_message_size = 0,
            .protocol = row.protocol,
            .delivery = deliveries.get(row.protocol),
            .response_compression = .identity,
            .sink = if (row.streamed) .{ .stream = try res.stream(&stream_buf) } else .unset,
        } };
        const result: anyerror!void = if (row.streamed) {} else error.MessageTooLarge;
        try std.testing.expectError(error.ResponseAborted, finish(&call, result));
    }
}
