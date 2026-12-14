// Adapted from lalinsky/dusty (MIT, Copyright (c) 2025 Lukas Lalinsky and
// contributors), base d3cb485, via Anole's fork xuckless/dusty 86d152f.
// See LICENSE.dusty and THIRD_PARTY_NOTICES.

const std = @import("std");
const Request = @import("request.zig").Request;
const Response = @import("response.zig").Response;
const http = @import("http.zig");
const Action = @import("router.zig").Action;
const Connection = @import("server.zig").Connection;
const expect_log = @import("expect_log.zig");

const log = std.log.scoped(.anole);
const ErrorHandler = @import("config.zig").ErrorHandler;

/// Configuration passed to middleware init functions that accept 2 parameters.
/// Provides access to allocators for middlewares that need dynamic allocation.
pub const MiddlewareConfig = struct {
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
};

/// A middleware as the router holds it: a pointer to a value with
/// `execute(self, req, res, next) !void` (and optionally `deinit`),
/// for a server whose state is `Ctx`. `init(&value)` wraps one the caller
/// keeps alive; `app.use` and `app.middleware` copy and own it instead.
pub fn Middleware(comptime Ctx: type) type {
    return struct {
        const Self = @This();

        ptr: *anyopaque,
        executeFn: *const fn (
            ptr: *anyopaque,
            req: *Request,
            res: *Response,
            next: *Chain(Ctx),
        ) anyerror!void,
        deinitFn: ?*const fn (ptr: *anyopaque) void,
        /// The middleware declares `pub const detach_safe = true`: it does
        /// nothing after `next.call()`, or puts that work off with
        /// `Response.onFinish` when the response is detached (see
        /// `Detached`). A request that passes one that is not cannot detach.
        detach_safe: bool = false,
        /// The middleware never waits: no I/O, no sleep, no lock or event
        /// another task releases. From `pub const no_wait = true`, or
        /// `pub fn noWait(self) bool` when it depends on the value. Routes
        /// registered `no_wait` take only such middleware.
        no_wait: bool = false,
        /// `@typeName` of the middleware, for messages and the console.
        name: []const u8 = "",
        /// What the middleware tells the OpenAPI document: a pointer to
        /// Anole's own record of its `pub const openapi` (set by
        /// `Server.middleware`; this core does not read it).
        openapi: ?*const anyopaque = null,

        /// A handle on `impl`, a pointer to a middleware value that must
        /// outlive the router.
        pub fn init(impl: anytype) Self {
            const Ptr = @TypeOf(impl);
            const Impl = @typeInfo(Ptr).pointer.child;

            const gen = struct {
                fn execute(ptr: *anyopaque, req: *Request, res: *Response, next: *Chain(Ctx)) anyerror!void {
                    const self: Ptr = @ptrCast(@alignCast(ptr));
                    return self.execute(req, res, next);
                }

                fn deinit(ptr: *anyopaque) void {
                    const self: Ptr = @ptrCast(@alignCast(ptr));
                    self.deinit();
                }
            };

            return .{
                .ptr = @ptrCast(@constCast(impl)),
                .executeFn = gen.execute,
                .deinitFn = if (@hasDecl(Impl, "deinit")) gen.deinit else null,
                .detach_safe = comptime @hasDecl(Impl, "detach_safe") and Impl.detach_safe,
                .no_wait = if (comptime @hasDecl(Impl, "noWait")) impl.noWait() else comptime (@hasDecl(Impl, "no_wait") and Impl.no_wait),
                .name = @typeName(Impl),
            };
        }

        /// Runs the middleware.
        pub fn execute(self: Self, req: *Request, res: *Response, next: *Chain(Ctx)) !void {
            return self.executeFn(self.ptr, req, res, next);
        }

        /// Calls the value's `deinit`, if it has one.
        pub fn deinit(self: Self) void {
            if (self.deinitFn) |f| {
                f(self.ptr);
            }
        }
    };
}

/// What a middleware's `execute` gets as `next`: `next.call()` runs the
/// rest of the chain, and `next.ctx` is the server's state.
pub fn Chain(comptime Ctx: type) type {
    return struct {
        const Self = @This();

        index: usize = 0,
        req: *Request,
        res: *Response,
        ctx: if (Ctx == void) void else *Ctx,
        action: ?Action(Ctx),
        middlewares: []const Middleware(Ctx),
        /// With no route for the request's method, the methods that do
        /// have one for its path (`Router.allowedMethods`): the miss is a
        /// 405 with this `Allow` rather than a 404.
        allow: ?[]const u8 = null,
        /// `ServerConfig.error_handler`, for an app whose context has no
        /// `uncaughtError`.
        error_handler: ?ErrorHandler = null,
        /// The error `run` answered with an error response (and so did not
        /// return): what the live console's 5xx ring names.
        answered: ?anyerror = null,

        /// Runs the chain from the start. Called by the router.
        pub fn run(self: *Self) !void {
            self.call() catch |returned| switch (bodyFault(self.req, returned) orelse returned) {
                // Connection-level failures can't produce a response; propagate
                // so the connection loop aborts.
                error.ReadFailed, error.WriteFailed, error.Canceled => |err| return err,
                // `Response.abort`: the server ends the response itself.
                error.ResponseAborted => |err| return err,
                // Handler/middleware errors: prepare an error response (500, or
                // the app's uncaughtError) and return normally so the server
                // writes it, instead of tearing down the connection with no
                // reply.
                else => |err| {
                    // Unless the peer is what went away. `Response` resolves
                    // its writes now, so a disconnect arrives here as
                    // `ConnectionResetByPeer` rather than `WriteFailed` --
                    // just as fatal, and just as much not the handler's
                    // fault, so it is neither a 500 nor worth an error log.
                    // The connection is asked, not the error: a handler
                    // can return an `EndOfStream` of its own.
                    if (self.res.peerGone()) return err;
                    if (self.res.headersSent()) {
                        // The response already started (e.g. streaming/chunked
                        // body or a WebSocket upgrade), so headers were sent
                        // with framing that doesn't account for an error body.
                        // We can't safely rewrite it as a 500; abort the
                        // connection instead of corrupting the response.
                        if (!expect_log.swallow()) log.err("unhandled error after response headers were sent: {} ({f} {s})", .{ err, self.req.method, self.req.url });
                        return err;
                    }
                    self.handleError(err);
                    self.answered = err;
                    // By what it was answered with, which an `uncaughtError`
                    // or `error_handler` may have chosen: a 4xx is the
                    // request's fault, a 5xx the server's.
                    // A WebSocket upgrade the admission gate refused, or a
                    // body over the buffer budget (503): load shed on
                    // purpose, counted in its metrics, and not worth a
                    // line per refusal while overloaded.
                    if (@backingInt(self.res.status) < 500 or self.req._ws_admission == .refused or self.req._shed) {
                        log.debug("request rejected: {} ({f} {s})", .{ err, self.req.method, self.req.url });
                    } else {
                        if (!expect_log.swallow()) {
                            const url = self.req.url;
                            self.req.log().scoped(.anole).err("unhandled error in request handler", .{
                                .@"error" = @errorName(err),
                                .method = self.req.method.name(),
                                .path = if (std.mem.indexOfScalar(u8, url, '?')) |q| url[0..q] else url,
                            });
                        }
                    }
                },
            };
        }

        /// What the client got wrong in the body, for a handler that streams
        /// it and returns the reader's bare `ReadFailed`.
        fn bodyFault(req: *const Request, returned: anyerror) ?anyerror {
            if (returned != error.ReadFailed) return null;
            const cause = req._body_error orelse return null;
            return if (errorStatus(cause) != null) cause else null;
        }

        /// Runs the next middleware, or the handler after the last one;
        /// a middleware that does not call it ends the request with what
        /// it put in the response.
        pub fn call(self: *Self) anyerror!void {
            if (self.index < self.middlewares.len) {
                const mw = self.middlewares[self.index];
                self.index += 1;
                if (!mw.detach_safe) self.res._blockDetach();
                return mw.execute(self.req, self.res, self);
            }

            // All middlewares executed, call dispatcher or handler
            const action = self.action orelse {
                if (self.allow) |allow| return self.handleMethodNotAllowed(allow);
                return self.handleNotFound();
            };
            const result = if (comptime Ctx != void and @hasDecl(Ctx, "dispatch"))
                self.ctx.dispatch(action, self.req, self.res)
            else if (comptime Ctx == void)
                action(self.req, self.res)
            else
                action(self.ctx, self.req, self.res);
            // A handler that finds nothing to answer with answers as if no
            // route had matched, unless its answer has already started.
            result catch |err| {
                if (err != error.NotFound or self.res.headersSent()) return err;
                return self.handleNotFound();
            };
        }

        fn handleMethodNotAllowed(self: *Self, allow: []const u8) !void {
            if (!self.res.headersSent()) self.res.resetBody() catch {};
            try self.res.header("Allow", allow);
            if (comptime Ctx != void and @hasDecl(Ctx, "methodNotAllowed")) {
                try self.ctx.methodNotAllowed(self.req, self.res);
            } else {
                self.res.fail(.method_not_allowed, "");
            }
        }

        fn handleNotFound(self: *Self) !void {
            // A middleware may have written part of a body before the
            // router came up empty, and `write` would send that in place
            // of the 404. Unlike the error path, nothing has checked the
            // headers yet: a middleware that started streaming has already
            // committed the framing, so there is nothing to replace.
            if (!self.res.headersSent()) self.res.resetBody() catch {};
            if (comptime Ctx != void and @hasDecl(Ctx, "notFound")) {
                try self.ctx.notFound(self.req, self.res);
            } else {
                self.res.fail(.not_found, "");
            }
        }

        fn handleError(self: *Self, err: anyerror) void {
            // Whatever the handler managed to write is half of something
            // it did not finish, and `write` would send it in place of the
            // error response. The caller has already checked that the
            // headers are still open.
            self.res.resetBody() catch {};
            if (comptime Ctx != void and @hasDecl(Ctx, "uncaughtError")) {
                self.ctx.uncaughtError(self.req, self.res, err);
            } else if (self.error_handler) |handler| {
                handler(self.req, self.res, err);
            } else {
                defaultError(self.req, self.res, err);
            }
        }
    };
}

/// What an error stands for when no `uncaughtError` or `error_handler`
/// answers it: a status, and the body the default answer sends.
pub const ErrorAnswer = struct { status: http.Status, body: []const u8 };

/// The status an error stands for, or null for any other error (a 500).
///
/// - An error named after a status, as its tag (`NotFound`, `Unauthorized`,
///   `TooManyRequests`, `ServiceUnavailable`) or its RFC 9110 reason
///   phrase (`ContentTooLarge`, `UnprocessableContent`), means that status:
///   a handler or middleware returns `error.Unauthorized` for a 401. Only
///   the standard 4xx and 5xx codes count.
/// - The faults this server's own helpers report (`fault_statuses`): a
///   request body, form or path the client got wrong, and an open circuit
///   breaker.
///
/// Any other error is the server's: a `SyntaxError` from parsing something
/// other than the request body is a 500, not a 400.
pub fn errorStatus(err: anyerror) ?http.Status {
    return status_errors.get(@errorName(err));
}

/// `errorStatus` for the error named `name`, at compile time (the OpenAPI
/// document lists the statuses a handler's error set can answer with).
pub fn comptimeErrorStatus(comptime name: []const u8) ?u16 {
    const status = status_errors.get(name) orelse return null;
    return @backingInt(status);
}

/// Errors not named after their status. A new one is a row here.
const fault_statuses = [_]struct { []const u8, http.Status }{
    .{ "BodyTooBig", .payload_too_large },
    .{ "UnsupportedContentEncoding", .unsupported_media_type },
    // The framing or the coding is broken, or the body stops early.
    .{ "MalformedBody", .bad_request },
    .{ "IncompleteBody", .bad_request },
    .{ "InvalidZstd", .bad_request },
    .{ "InvalidJsonBody", .bad_request },
    .{ "MissingBody", .bad_request },
    // `req.bind` and friends found problems in the input (`req.violations()`).
    .{ "ValidationFailed", .unprocessable_entity },
    // `formData` and `multiFormData`: not a form, or one that does not parse.
    .{ "NotForm", .unsupported_media_type },
    .{ "NotMultipartForm", .unsupported_media_type },
    .{ "InvalidEscapeSequence", .bad_request },
    .{ "InvalidMultiPartFormDataHeader", .bad_request },
    .{ "InvalidMultiPartEncoding", .bad_request },
    .{ "TooManyFormFields", .bad_request },
    .{ "TooManyMultiFormFields", .bad_request },
    // The path `Response.sendFile` refuses because it would leave its
    // directory, as a static route answers it.
    .{ "BadPathName", .not_found },
    // An open circuit breaker (`anole.resilience`): the same 503 a handler answers.
    .{ "CircuitOpen", .service_unavailable },
};

/// `errorStatus` with the body the default answer sends in text form
/// ("404 Not Found\n"). Null for an error that is a 500.
pub fn clientError(err: anyerror) ?ErrorAnswer {
    const status = errorStatus(err) orelse return null;
    return .{ .status = status, .body = statusBody(status) };
}

/// Answers `err` as the server does when nothing else does: the status
/// `errorStatus` gives it (else 500), with the status line's text as the
/// body, or `{"error":"..."}` (see `ServerConfig.errors`). For an
/// `uncaughtError` or `error_handler` that handles some errors itself and
/// leaves the rest to this.
pub fn defaultError(req: *Request, res: *Response, err: anyerror) void {
    // The body was JSON and the answer says which fields are wrong, whatever
    // `ServerConfig.errors` says.
    if (err == error.ValidationFailed) {
        const found = req.violations();
        return res.problem(.{ .errors = found.items, .truncated = found.truncated });
    }
    const status = errorStatus(err);
    if (status == null and res._error_detail) {
        const text = std.fmt.allocPrint(res.arena, "Internal Server Error: {t}", .{err}) catch "";
        return res.fail(.internal_server_error, text);
    }
    res.fail(status orelse .internal_server_error, "");
}

/// The standard 4xx and 5xx codes, the ones an error can be named after.
const standard_error_codes = [_]u16{
    400, 401, 402, 403, 404, 405, 406, 407, 408, 409, 410, 411, 412, 413, 414, 415, 416, 417, 418,
    421, 422, 423, 424, 425, 426, 428, 429, 431, 451, 500, 501, 502, 503, 504, 505, 506, 507, 508,
    510, 511,
};

/// "not_found" or "Not Found" as "NotFound": each word capitalised, and
/// anything but letters and digits left out.
fn pascalCase(comptime text: []const u8) []const u8 {
    comptime {
        var out: [text.len]u8 = undefined;
        var n = 0;
        var start = true;
        for (text) |ch| {
            if (std.ascii.isAlphanumeric(ch)) {
                out[n] = if (start) std.ascii.toUpper(ch) else ch;
                n += 1;
                start = false;
            } else if (ch == '_' or ch == ' ' or ch == '-') {
                start = true;
            }
        }
        const final = out[0..n].*;
        return &final;
    }
}

const status_errors = blk: {
    @setEvalBranchQuota(100_000);
    var kvs: [fault_statuses.len + standard_error_codes.len * 2]struct { []const u8, http.Status } = undefined;
    var n = 0;
    for (fault_statuses) |row| {
        kvs[n] = row;
        n += 1;
    }
    for (standard_error_codes) |code| {
        const status: http.Status = @fromBackingInt(@intCast(code));
        kvs[n] = .{ pascalCase(@tagName(status)), status };
        n += 1;
        const from_phrase = pascalCase(standardPhrase(code));
        if (!std.mem.eql(u8, from_phrase, kvs[n - 1][0])) {
            kvs[n] = .{ from_phrase, status };
            n += 1;
        }
    }
    break :blk std.StaticStringMap(http.Status).initComptime(kvs[0..n]);
};

/// `Status.phrase` for a standard code, at compile time (the fallback
/// there asks llhttp, which compile time cannot).
fn standardPhrase(comptime code: u16) []const u8 {
    const status: http.Status = @fromBackingInt(@intCast(code));
    return status.phrase();
}

const status_bodies = blk: {
    @setEvalBranchQuota(100_000);
    var bodies: [standard_error_codes.len][]const u8 = undefined;
    for (standard_error_codes, &bodies) |code, *body| body.* = std.fmt.comptimePrint("{d} {s}\n", .{ code, standardPhrase(code) });
    break :blk bodies;
};

/// "404 Not Found\n" for a standard 4xx or 5xx code; empty for another.
pub fn statusBody(status: http.Status) []const u8 {
    const code = @backingInt(status);
    for (standard_error_codes, status_bodies) |c, body| if (c == code) return body;
    return "";
}

test "errorStatus: status-named errors, body faults, and nothing else" {
    try std.testing.expectEqual(http.Status.payload_too_large, errorStatus(error.BodyTooBig).?);
    try std.testing.expectEqual(http.Status.service_unavailable, errorStatus(error.CircuitOpen).?);
    try std.testing.expectEqual(http.Status.unsupported_media_type, errorStatus(error.UnsupportedContentEncoding).?);
    try std.testing.expectEqual(http.Status.bad_request, errorStatus(error.InvalidJsonBody).?);
    try std.testing.expectEqual(http.Status.bad_request, errorStatus(error.MissingBody).?);
    try std.testing.expectEqual(http.Status.unsupported_media_type, errorStatus(error.NotForm).?);
    try std.testing.expectEqual(http.Status.bad_request, errorStatus(error.InvalidMultiPartEncoding).?);
    try std.testing.expectEqual(http.Status.not_found, errorStatus(error.BadPathName).?);
    try std.testing.expectEqual(http.Status.unauthorized, errorStatus(error.Unauthorized).?);
    try std.testing.expectEqual(http.Status.forbidden, errorStatus(error.Forbidden).?);
    try std.testing.expectEqual(http.Status.not_found, errorStatus(error.NotFound).?);
    try std.testing.expectEqual(http.Status.conflict, errorStatus(error.Conflict).?);
    try std.testing.expectEqual(http.Status.too_many_requests, errorStatus(error.TooManyRequests).?);
    try std.testing.expectEqual(http.Status.service_unavailable, errorStatus(error.ServiceUnavailable).?);
    // By tag and by RFC 9110 phrase.
    try std.testing.expectEqual(http.Status.unprocessable_entity, errorStatus(error.UnprocessableEntity).?);
    try std.testing.expectEqual(http.Status.unprocessable_entity, errorStatus(error.UnprocessableContent).?);
    try std.testing.expectEqual(http.Status.payload_too_large, errorStatus(error.ContentTooLarge).?);
    try std.testing.expectEqual(http.Status.im_a_teapot, errorStatus(error.ImATeapot).?);
    // A JSON error from parsing something other than the request body is
    // the server's fault, and so is anything else unnamed.
    try std.testing.expect(errorStatus(error.SyntaxError) == null);
    try std.testing.expect(errorStatus(error.UnexpectedEndOfInput) == null);
    try std.testing.expect(errorStatus(error.UnknownField) == null);
    try std.testing.expect(errorStatus(error.OutOfMemory) == null);
    // llhttp's non-standard codes are not error names: a library's
    // `InvalidToken` is no 498.
    try std.testing.expect(errorStatus(error.InvalidToken) == null);
    try std.testing.expect(errorStatus(error.Ok) == null);
}

test "clientError: the default text body" {
    try std.testing.expectEqualStrings("413 Content Too Large\n", clientError(error.BodyTooBig).?.body);
    try std.testing.expectEqualStrings("401 Unauthorized\n", clientError(error.Unauthorized).?.body);
    try std.testing.expectEqualStrings("503 Service Unavailable\n", clientError(error.ServiceUnavailable).?.body);
    try std.testing.expect(clientError(error.SyntaxError) == null);
}

// Tests

// Simple call tracker using fixed-size array
const CallTracker = struct {
    calls: [8]u8 = undefined,
    len: usize = 0,

    fn append(self: *CallTracker, id: u8) void {
        if (self.len < self.calls.len) {
            self.calls[self.len] = id;
            self.len += 1;
        }
    }

    fn items(self: *const CallTracker) []const u8 {
        return self.calls[0..self.len];
    }
};

const TestMiddleware = struct {
    tracker: *CallTracker,
    id: u8,

    pub fn execute(self: *const TestMiddleware, req: *Request, res: *Response, next: *Chain(void)) !void {
        _ = req;
        _ = res;
        self.tracker.append(self.id);
        return next.call();
    }
};

const ShortCircuitMiddleware = struct {
    tracker: *CallTracker,
    id: u8,

    pub fn execute(self: *const ShortCircuitMiddleware, req: *Request, res: *Response, next: *Chain(void)) !void {
        _ = req;
        _ = next;
        self.tracker.append(self.id);
        res.body = "short-circuited";
        // Don't call next.call() - short circuit
    }
};

fn testHandler(req: *Request, res: *Response) !void {
    _ = req;
    res.body = "handler called";
}

/// A request with a method and a path, which the error log reads.
fn testRequest() Request {
    return .{ .arena = undefined, ._transport = undefined, ._parser = undefined, .method = .get, .url = "/test" };
}

fn makeTestResponse(conn: *Connection) Response {
    return Response{
        .body = "",
        .status = .ok,
        .headers = .{},
        .content_type = null,
        .arena = undefined,
        ._conn = conn,
        .keepalive = true,
    };
}

/// A handler that records its call in the same tracker as the middlewares.
const TrackingHandler = struct {
    var tracker: ?*CallTracker = null;

    fn handle(_: *Request, res: *Response) !void {
        tracker.?.append(9);
        res.body = "handler called";
    }
};

test "Middleware: multiple middlewares execute in order" {
    var tracker = CallTracker{};

    var mw1 = TestMiddleware{ .tracker = &tracker, .id = 1 };
    var mw2 = TestMiddleware{ .tracker = &tracker, .id = 2 };
    var mw3 = TestMiddleware{ .tracker = &tracker, .id = 3 };

    const middlewares = [_]Middleware(void){
        Middleware(void).init(&mw1),
        Middleware(void).init(&mw2),
        Middleware(void).init(&mw3),
    };

    var req = testRequest();
    var connection: Connection = undefined;
    connection.initWriterForTesting(undefined);
    var res = makeTestResponse(&connection);

    var chain = Chain(void){
        .req = &req,
        .res = &res,
        .ctx = {},
        .action = TrackingHandler.handle,
        .middlewares = &middlewares,
    };

    TrackingHandler.tracker = &tracker;
    defer TrackingHandler.tracker = null;
    try chain.call();

    // The middlewares in order, then the handler (9).
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 9 }, tracker.items());
    try std.testing.expectEqualStrings("handler called", res.body);
}

test "Middleware: short-circuit prevents handler execution" {
    var tracker = CallTracker{};

    var mw1 = TestMiddleware{ .tracker = &tracker, .id = 1 };
    var mw2 = ShortCircuitMiddleware{ .tracker = &tracker, .id = 2 };
    var mw3 = TestMiddleware{ .tracker = &tracker, .id = 3 };

    const middlewares = [_]Middleware(void){
        Middleware(void).init(&mw1),
        Middleware(void).init(&mw2),
        Middleware(void).init(&mw3),
    };

    var req = testRequest();
    var connection: Connection = undefined;
    connection.initWriterForTesting(undefined);
    var res = makeTestResponse(&connection);

    var chain = Chain(void){
        .req = &req,
        .res = &res,
        .ctx = {},
        .action = testHandler,
        .middlewares = &middlewares,
    };

    try chain.call();

    // mw1 runs, mw2 short-circuits, mw3 and handler don't run
    try std.testing.expectEqual(2, tracker.len);
    try std.testing.expectEqual(1, tracker.items()[0]);
    try std.testing.expectEqual(2, tracker.items()[1]);
    try std.testing.expectEqualStrings("short-circuited", res.body);
}

test "Middleware: no middlewares calls handler directly" {
    var req = testRequest();
    var connection: Connection = undefined;
    connection.initWriterForTesting(undefined);
    var res = makeTestResponse(&connection);

    var chain = Chain(void){
        .req = &req,
        .res = &res,
        .ctx = {},
        .action = testHandler,
        .middlewares = &.{},
    };

    try chain.call();

    try std.testing.expectEqualStrings("handler called", res.body);
}

test "Executor: a handler returning NotFound gets the 404" {
    var req = testRequest();
    var connection: Connection = undefined;
    connection.initWriterForTesting(undefined);
    var res = makeTestResponse(&connection);

    var chain = Chain(void){
        .req = &req,
        .res = &res,
        .ctx = {},
        .action = struct {
            fn handle(_: *Request, r: *Response) !void {
                r.body = "partial";
                return error.NotFound;
            }
        }.handle,
        .middlewares = &.{},
    };

    try chain.run();

    try std.testing.expectEqual(.not_found, res.status);
    try std.testing.expectEqualStrings("404 Not Found\n", res.body);
}

test "Middleware: no action returns 404" {
    var tracker = CallTracker{};
    var mw = TestMiddleware{ .tracker = &tracker, .id = 1 };
    const middlewares = [_]Middleware(void){Middleware(void).init(&mw)};

    var req = testRequest();
    var connection: Connection = undefined;
    connection.initWriterForTesting(undefined);
    var res = makeTestResponse(&connection);

    var chain = Chain(void){
        .req = &req,
        .res = &res,
        .ctx = {},
        .action = null,
        .middlewares = &middlewares,
    };

    try chain.call();

    try std.testing.expectEqual(1, tracker.len);
    try std.testing.expectEqual(.not_found, res.status);
    try std.testing.expectEqualStrings("404 Not Found\n", res.body);
}

fn goneHandler(_: *Request, _: *Response) !void {
    return error.ConnectionResetByPeer;
}

test "Executor: a departed peer is not the handler's fault" {
    var req = testRequest();
    var connection: Connection = undefined;
    connection.initWriterForTesting(undefined);
    var res = makeTestResponse(&connection);

    var chain = Chain(void){
        .req = &req,
        .res = &res,
        .ctx = {},
        .action = goneHandler,
        .middlewares = &.{},
    };

    // What the connection recorded when the write failed under the handler.
    connection.tcp_writer.err = error.ConnectionResetByPeer;

    // Propagated rather than turned into a 500: there is nothing left to
    // write one to, and the handler did nothing wrong.
    try std.testing.expectError(error.ConnectionResetByPeer, chain.run());
    try std.testing.expectEqual(.ok, res.status);
}

test "Executor: a peer-shaped error of the handler's own is still a 500" {
    var req = testRequest();
    var connection: Connection = undefined;
    connection.initWriterForTesting(undefined);
    var res = makeTestResponse(&connection);

    var chain = Chain(void){
        .req = &req,
        .res = &res,
        .ctx = {},
        .action = goneHandler,
        .middlewares = &.{},
    };

    // Nothing failed on this connection, so the error came from elsewhere:
    // a file, an upstream call, a std helper at the end of the body.
    try chain.run();
    try std.testing.expectEqual(.internal_server_error, res.status);
}

test "Executor: error after headers written propagates instead of rewriting or ending the response" {
    var req = testRequest();
    var connection: Connection = undefined;
    connection.initWriterForTesting(undefined);
    var res = makeTestResponse(&connection);
    // Simulate a response that already started (e.g. a streamed/chunked body
    // or a WebSocket upgrade) before the handler failed.
    res._phase = .head_sent;

    inline for (.{ error.TestError, error.NotFound }) |err| {
        var chain = Chain(void){
            .req = &req,
            .res = &res,
            .ctx = {},
            .action = struct {
                fn fail(_: *Request, _: *Response) !void {
                    return err;
                }
            }.fail,
            .middlewares = &.{},
        };

        try std.testing.expectError(err, chain.run());

        // handleError() must not run: the already-sent headers can't be
        // undone, so status/body are left untouched rather than rewritten.
        try std.testing.expectEqual(.ok, res.status);
        try std.testing.expectEqualStrings("", res.body);
    }
}

const CustomCtx = struct {
    not_found_called: bool = false,
    uncaught_error_called: bool = false,
    dispatch_called: bool = false,
    last_error: ?anyerror = null,

    pub fn notFound(self: *CustomCtx, _: *Request, res: *Response) !void {
        self.not_found_called = true;
        res.status = .not_found;
        res.body = "custom 404";
    }

    pub fn uncaughtError(self: *CustomCtx, _: *Request, res: *Response, err: anyerror) void {
        self.uncaught_error_called = true;
        self.last_error = err;
        res.status = .internal_server_error;
        res.body = "custom 500";
    }

    pub fn dispatch(self: *CustomCtx, action: Action(CustomCtx), req: *Request, res: *Response) !void {
        self.dispatch_called = true;
        res.body = "before dispatch | ";
        try action(self, req, res);
    }
};

fn customCtxHandler(ctx: *CustomCtx, _: *Request, res: *Response) !void {
    _ = ctx;
    res.body = "custom handler";
}

fn customCtxErrorHandler(_: *CustomCtx, _: *Request, _: *Response) !void {
    return error.CustomError;
}

const ErrorMiddleware = struct {
    pub fn execute(_: *const ErrorMiddleware, _: *Request, _: *Response, _: *Chain(CustomCtx)) !void {
        return error.MiddlewareError;
    }
};

test "Executor: custom notFound handler" {
    var ctx = CustomCtx{};
    var req = testRequest();
    var connection: Connection = undefined;
    connection.initWriterForTesting(undefined);
    var res = makeTestResponse(&connection);

    var chain = Chain(CustomCtx){
        .req = &req,
        .res = &res,
        .ctx = &ctx,
        .action = null,
        .middlewares = &.{},
    };

    try chain.run();

    try std.testing.expect(ctx.not_found_called);
    try std.testing.expectEqual(.not_found, res.status);
    try std.testing.expectEqualStrings("custom 404", res.body);
}

test "Executor: custom uncaughtError handler" {
    var ctx = CustomCtx{};
    var req = testRequest();
    var connection: Connection = undefined;
    connection.initWriterForTesting(undefined);
    var res = makeTestResponse(&connection);

    var chain = Chain(CustomCtx){
        .req = &req,
        .res = &res,
        .ctx = &ctx,
        .action = customCtxErrorHandler,
        .middlewares = &.{},
    };

    try chain.run();

    try std.testing.expect(ctx.uncaught_error_called);
    try std.testing.expectEqual(error.CustomError, ctx.last_error.?);
    try std.testing.expectEqual(.internal_server_error, res.status);
    try std.testing.expectEqualStrings("custom 500", res.body);
}

test "Executor: custom dispatch method" {
    var ctx = CustomCtx{};
    var req = testRequest();
    var connection: Connection = undefined;
    connection.initWriterForTesting(undefined);
    var res = makeTestResponse(&connection);

    var chain = Chain(CustomCtx){
        .req = &req,
        .res = &res,
        .ctx = &ctx,
        .action = customCtxHandler,
        .middlewares = &.{},
    };

    try chain.run();

    try std.testing.expect(ctx.dispatch_called);
    try std.testing.expectEqualStrings("custom handler", res.body);
}

test "Executor: middleware error triggers custom uncaughtError" {
    var ctx = CustomCtx{};
    var req = testRequest();
    var connection: Connection = undefined;
    connection.initWriterForTesting(undefined);
    var res = makeTestResponse(&connection);

    var mw = ErrorMiddleware{};
    const middlewares = [_]Middleware(CustomCtx){Middleware(CustomCtx).init(&mw)};

    var chain = Chain(CustomCtx){
        .req = &req,
        .res = &res,
        .ctx = &ctx,
        .action = customCtxHandler,
        .middlewares = &middlewares,
    };

    try chain.run();

    try std.testing.expect(ctx.uncaught_error_called);
    try std.testing.expectEqual(error.MiddlewareError, ctx.last_error.?);
    try std.testing.expectEqual(.internal_server_error, res.status);
    try std.testing.expectEqualStrings("custom 500", res.body);
}

test "Executor: a handler that fails mid-body does not send the fragment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    var req: Request = .{ .arena = arena.allocator(), ._transport = undefined, ._parser = undefined, .method = .get, .url = "/test" };
    var res = try Response._init(arena.allocator(), &connection, 32);

    var chain = Chain(void){
        .req = &req,
        .res = &res,
        .ctx = {},
        .action = struct {
            fn handle(_: *Request, r: *Response) !void {
                r.content_type = .json;
                var body = try r.writer();
                try body.interface.writeAll("{\"half\":");
                // Flushed, so the response holds the fragment the error
                // path has to throw away.
                try body.interface.flush();
                return error.Boom;
            }
        }.handle,
        .middlewares = &.{},
    };

    try chain.run();
    try std.testing.expectEqual(.internal_server_error, res.status);

    try res.write();
    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "half") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, "application/json") == null);
    try std.testing.expect(std.mem.endsWith(u8, written, "500 Internal Server Error\n"));
}

const WritingMiddleware = struct {
    pub fn execute(_: *const WritingMiddleware, _: *Request, res: *Response, next: *Chain(void)) !void {
        res.content_type = .json;
        var body = try res.writer();
        try body.interface.writeAll("{\"half\":");
        try body.interface.flush();
        return next.call();
    }
};

test "Executor: a middleware that wrote a body does not supply the 404" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);

    var req: Request = .{ .arena = arena.allocator(), ._transport = undefined, ._parser = undefined, .method = .get, .url = "/test" };
    var res = try Response._init(arena.allocator(), &connection, 32);

    var mw = WritingMiddleware{};
    const middlewares = [_]Middleware(void){Middleware(void).init(&mw)};
    var chain = Chain(void){
        .req = &req,
        .res = &res,
        .ctx = {},
        // No route matched, so the chain falls through to the 404.
        .action = null,
        .middlewares = &middlewares,
    };

    try chain.run();
    try std.testing.expectEqual(.not_found, res.status);

    try res.write();
    const written = conn_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, written, "half") == null);
    try std.testing.expect(std.mem.indexOf(u8, written, "application/json") == null);
    try std.testing.expect(std.mem.endsWith(u8, written, "404 Not Found\n"));
}

test "errorStatus: ValidationFailed is 422" {
    try std.testing.expectEqual(http.Status.unprocessable_entity, errorStatus(error.ValidationFailed).?);
}

test "defaultError: ValidationFailed answers problem+json with the request's violations, also with errors = .text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buf: [1024]u8 = undefined;
    var conn_writer: std.Io.Writer = .fixed(&buf);
    var connection: Connection = undefined;
    connection.initWriterForTesting(&conn_writer);
    var response = try Response._init(arena.allocator(), &connection, 32);
    response._error_format = .text;
    var req: Request = .{ .arena = arena.allocator(), ._parser = undefined, ._transport = undefined };
    req.addViolation("title", "users.bad", "is bad");
    defaultError(&req, &response, error.ValidationFailed);
    try std.testing.expectEqual(http.Status.unprocessable_entity, response.status);
    try std.testing.expectEqual(http.ContentType.problem_json, response.content_type.?);
    try std.testing.expect(std.mem.indexOf(u8, response.body, "\"field\":\"title\",\"code\":\"users.bad\"") != null);
}
