// Adapted from lalinsky/dusty (MIT, Copyright (c) 2025 Lukas Lalinsky and
// contributors), base d3cb485, via Anole's fork xuckless/dusty 86d152f.
// See LICENSE.dusty and THIRD_PARTY_NOTICES.

const std = @import("std");
const Transport = @import("transport.zig").Transport;

const c = @import("llhttp");
const zlib = @import("zlib");
const zstd_io = if (build_options.use_zstd) @import("zstd_io.zig") else struct {};
const build_options = @import("build_options");

const Method = @import("http.zig").Method;
const Status = @import("http.zig").Status;
const Headers = @import("http.zig").Headers;
const ContentType = @import("http.zig").ContentType;
const ContentEncoding = @import("http.zig").ContentEncoding;
const Request = @import("request.zig").Request;

pub const ParseError = error{
    InvalidMethod,
    InvalidUrl,
    InvalidHeaderToken,
    InvalidHeaderValue,
    InvalidVersion,
    UnsupportedVersion,
    InvalidStatus,
    InvalidChunkSize,
    UnexpectedContentLength,
    ClosedConnection,
    TooManyHeaders,
    ChunkFramingTooLarge,
    ParseFailed,
};

pub const FinishError = ParseError || error{IncompleteBody};

/// Tells the parser the stream ended. Only called from inside a body, so
/// an end the message was not ready for is a body cut short.
fn finishParser(parser: *c.llhttp_t) FinishError!void {
    const err = c.llhttp_finish(parser);
    // HPE_PAUSED means our on_message_complete callback fired and paused,
    // i.e. the message was completed by EOF (connection-close framing).
    if (err == c.HPE_OK or err == c.HPE_PAUSED) return;
    if (err == c.HPE_INVALID_EOF_STATE) return error.IncompleteBody;
    return mapError(err);
}

fn mapError(err: c.llhttp_errno_t) ParseError {
    return switch (err) {
        c.HPE_INVALID_METHOD => ParseError.InvalidMethod,
        c.HPE_INVALID_URL => ParseError.InvalidUrl,
        c.HPE_INVALID_HEADER_TOKEN => ParseError.InvalidHeaderToken,
        c.HPE_INVALID_VERSION => ParseError.InvalidVersion,
        c.HPE_INVALID_STATUS => ParseError.InvalidStatus,
        // llhttp reports a failing callback by its name, not by what the
        // callback returned. `onStatusComplete` only fails on a code
        // `Status` cannot name, so this is that.
        c.HPE_CB_STATUS_COMPLETE => ParseError.InvalidStatus,
        // Likewise: `onHeaderValueComplete` only fails when `Headers.add`
        // is out of room.
        c.HPE_CB_HEADER_VALUE_COMPLETE => ParseError.TooManyHeaders,
        // `RequestParser.onVersion` only fails on a major version other
        // than 1, and its `onHeadersComplete` on a request line with none,
        // which is HTTP/0.9.
        c.HPE_CB_VERSION_COMPLETE, c.HPE_CB_HEADERS_COMPLETE => ParseError.UnsupportedVersion,
        c.HPE_INVALID_CHUNK_SIZE => ParseError.InvalidChunkSize,
        c.HPE_UNEXPECTED_CONTENT_LENGTH => ParseError.UnexpectedContentLength,
        c.HPE_CLOSED_CONNECTION => ParseError.ClosedConnection,
        else => ParseError.ParseFailed,
    };
}

/// Chunked trailers come through the header callbacks too, but in the
/// middle of body reading, where the buffer is refilled under them and a
/// trailer split across two fills is delivered from two places. Nothing
/// exposes trailers, so the callbacks drop them.
fn inTrailers(parser: *const c.llhttp_t) bool {
    return parser.flags & @as(u16, @intCast(c.F_TRAILING)) != 0;
}

fn transferEncoded(parser: *const c.llhttp_t) bool {
    return parser.flags & @as(u16, @intCast(c.F_TRANSFER_ENCODING)) != 0;
}

/// RFC 9112 6.1: HTTP/1.0 has no Transfer-Encoding, so a message with one is
/// framed by guesswork, and the connection closes after it.
fn faultyFraming(parser: *const c.llhttp_t) bool {
    return transferEncoded(parser) and parser.http_major == 1 and parser.http_minor == 0;
}

/// llhttp, with what chunked framing (extensions, trailers, chunk-size
/// lines) a message may carry held to a budget: llhttp bounds none of it,
/// and none of it is body for `max_body_size` to count, so a peer could
/// stream it for as long as the request's deadline allows (CVE-2024-22019
/// is Node's). Each chunk earns `allowance` back, so a body of many small
/// chunks is fine, but the budget never grows past `max`.
const Framing = struct {
    left: usize = max,
    /// Body bytes llhttp handed over during the current feed (`onBody`).
    body_len: usize = 0,
    /// Allowance earned by the chunks that started during it.
    earned: usize = 0,
    /// The budget is spent: llhttp is left in the middle of the message, or
    /// paused at its end, and is not fed again.
    exceeded: bool = false,

    const max = 16 * 1024;
    /// Up to 16 hex digits of size and two CRLFs, with room to spare.
    const allowance = 32;

    fn execute(self: *Framing, parser: *c.llhttp_t, headers_complete: bool, data: []const u8) (ParseError || error{Paused})!void {
        if (self.exceeded) return error.ChunkFramingTooLarge;
        // A stopped llhttp consumes nothing, and the flag is up before the
        // rest of the head is in.
        const charged = headers_complete and parser.flags & @as(u16, @intCast(c.F_CHUNKED)) != 0 and c.llhttp_get_errno(parser) == c.HPE_OK;
        self.body_len = 0;
        self.earned = 0;
        const err = c.llhttp_execute(parser, data.ptr, data.len);
        if (charged) {
            const consumed = if (err == c.HPE_OK) data.len else @intFromPtr(c.llhttp_get_error_pos(parser)) - @intFromPtr(data.ptr);
            // What a feed earned is spent before the cap applies, or a feed
            // of small chunks bigger than the budget would be refused.
            self.left = std.math.sub(usize, self.left + self.earned, consumed - self.body_len) catch {
                self.exceeded = true;
                return error.ChunkFramingTooLarge;
            };
            self.left = @min(self.left, max);
        }
        return switch (err) {
            c.HPE_OK => {},
            c.HPE_PAUSED => error.Paused,
            else => mapError(err),
        };
    }

    fn finish(self: *const Framing, parser: *c.llhttp_t) FinishError!void {
        if (self.exceeded) return error.ChunkFramingTooLarge;
        return finishParser(parser);
    }
};

/// RFC 9110 5.5: a field value excludes trailing SP/HTAB (llhttp strips the
/// leading ones). A slice shrink only: the value stays a view of the read buffer.
fn trimOws(value: []const u8) []const u8 {
    var end = value.len;
    while (end > 0 and (value[end - 1] == ' ' or value[end - 1] == '\t')) end -= 1;
    return value[0..end];
}

pub const RequestParser = struct {
    settings: c.llhttp_settings_t,
    parser: c.llhttp_t,
    request: *Request,
    state: State = .{},
    framing: Framing = .{},

    const State = struct {
        has_method: bool = false,
        has_version: bool = false,
        has_url: bool = false,

        // Temporary state for header parsing
        has_header_field: bool = false,
        header_field: []const u8 = "",
        header_value: []const u8 = "",
        /// `Cookie` fields seen: more than one are joined at the head's end.
        cookie_fields: usize = 0,

        headers_complete: bool = false,
        message_complete: bool = false,

        /// Body bytes `onBody` found, still lying in the connection's read
        /// buffer, and not yet handed to a reader.
        body: []const u8 = &.{},
    };

    pub fn init(self: *RequestParser, request: *Request) !void {
        self.* = .{
            .parser = undefined,
            .settings = undefined,
            .request = request,
        };

        self.settings = std.mem.zeroes(c.llhttp_settings_t);
        self.settings.on_method_complete = onMethod;
        self.settings.on_protocol = onProtocol;
        self.settings.on_version_complete = onVersion;
        self.settings.on_url = onUrl;
        self.settings.on_url_complete = onUrlComplete;
        self.settings.on_header_field = onHeaderField;
        self.settings.on_header_field_complete = onHeaderFieldComplete;
        self.settings.on_header_value = onHeaderValue;
        self.settings.on_header_value_complete = onHeaderValueComplete;
        self.settings.on_headers_complete = onHeadersComplete;
        self.settings.on_body = onBody;
        self.settings.on_chunk_header = onChunkHeader;
        self.settings.on_message_complete = onMessageComplete;

        c.llhttp_init(&self.parser, c.HTTP_REQUEST, &self.settings);
        // `onVersion` judges the version: llhttp would refuse HTTP/1.2, which
        // RFC 9112 2.3 says to serve as 1.1, and accept HTTP/2.0 and HTTP/0.9.
        c.llhttp_set_lenient_version(&self.parser, 1);
    }

    pub fn deinit(self: *RequestParser) void {
        _ = self;
    }

    pub fn reset(self: *RequestParser) void {
        self.state = .{};
        self.framing = .{};
        c.llhttp_reset(&self.parser);
    }

    pub fn feed(self: *RequestParser, data: []const u8) (ParseError || error{Paused})!void {
        return self.framing.execute(&self.parser, self.state.headers_complete, data);
    }

    pub fn finish(self: *RequestParser) FinishError!void {
        return self.framing.finish(&self.parser);
    }

    /// Whether the body comes in any transfer coding.
    pub fn hasTransferEncoding(self: *const RequestParser) bool {
        return transferEncoded(&self.parser);
    }

    pub fn shouldKeepAlive(self: *RequestParser) bool {
        if (faultyFraming(&self.parser)) return false;
        return c.llhttp_should_keep_alive(&self.parser) != 0;
    }

    pub fn resumeParsing(self: *RequestParser) void {
        c.llhttp_resume(&self.parser);
    }

    pub fn getConsumedBytes(self: *RequestParser, buf_start: [*c]const u8) usize {
        const pos = c.llhttp_get_error_pos(&self.parser);
        return @intFromPtr(pos) - @intFromPtr(buf_start);
    }

    pub fn isBodyComplete(self: *RequestParser) bool {
        return self.state.message_complete and !self.framing.exceeded;
    }

    pub fn messageNeedsEof(self: *RequestParser) bool {
        return c.llhttp_message_needs_eof(&self.parser) != 0;
    }

    fn appendSlice(target: *[]const u8, at: [*c]const u8, length: usize) void {
        if (target.len == 0) {
            target.* = at[0..length];
        } else {
            std.debug.assert(target.ptr + target.len == at);
            target.* = target.ptr[0 .. target.len + length];
        }
    }

    fn onMethod(parser: ?*c.llhttp_t) callconv(.c) c_int {
        const self: *RequestParser = @fieldParentPtr("parser", parser.?);
        self.state.has_method = true;
        self.request.method = @fromBackingInt(@intCast(c.llhttp_get_method(&self.parser)));
        return 0;
    }

    /// llhttp also takes RTSP and ICE, whose first piece, however the line
    /// was split, is in no part of "HTTP".
    fn onProtocol(_: ?*c.llhttp_t, at: [*c]const u8, length: usize) callconv(.c) c_int {
        return if (std.mem.indexOf(u8, "HTTP", at[0..length]) != null) 0 else c.HPE_INVALID_VERSION;
    }

    fn onVersion(parser: ?*c.llhttp_t) callconv(.c) c_int {
        const self: *RequestParser = @fieldParentPtr("parser", parser.?);
        if (c.llhttp_get_http_major(&self.parser) != 1) return -1;
        self.state.has_version = true;
        self.request.version_major = c.llhttp_get_http_major(&self.parser);
        self.request.version_minor = c.llhttp_get_http_minor(&self.parser);
        return 0;
    }

    // Callbacks - store slices directly without copying
    fn onUrl(parser: ?*c.llhttp_t, at: [*c]const u8, length: usize) callconv(.c) c_int {
        const self: *RequestParser = @fieldParentPtr("parser", parser.?);
        appendSlice(&self.request.url, at, length);
        return 0;
    }

    fn onUrlComplete(parser: ?*c.llhttp_t) callconv(.c) c_int {
        const self: *RequestParser = @fieldParentPtr("parser", parser.?);
        self.state.has_url = true;
        return 0;
    }

    fn onHeaderField(parser: ?*c.llhttp_t, at: [*c]const u8, length: usize) callconv(.c) c_int {
        if (inTrailers(parser.?)) return 0;
        const self: *RequestParser = @fieldParentPtr("parser", parser.?);
        appendSlice(&self.state.header_field, at, length);
        return 0;
    }

    fn onHeaderFieldComplete(parser: ?*c.llhttp_t) callconv(.c) c_int {
        if (inTrailers(parser.?)) return 0;
        const self: *RequestParser = @fieldParentPtr("parser", parser.?);
        std.debug.assert(self.state.header_field.len > 0);
        self.state.has_header_field = true;
        return 0;
    }

    fn onHeaderValue(parser: ?*c.llhttp_t, at: [*c]const u8, length: usize) callconv(.c) c_int {
        if (inTrailers(parser.?)) return 0;
        const self: *RequestParser = @fieldParentPtr("parser", parser.?);
        appendSlice(&self.state.header_value, at, length);
        return 0;
    }

    fn onHeaderValueComplete(parser: ?*c.llhttp_t) callconv(.c) c_int {
        if (inTrailers(parser.?)) return 0;
        const self: *RequestParser = @fieldParentPtr("parser", parser.?);

        std.debug.assert(self.state.has_header_field);

        // Headers point directly into the read buffer, no copy needed. The
        // table starts small (`parseHeaders`) and grows to the limit.
        const headers = &self.request.headers;
        const value = trimOws(self.state.header_value);
        headers.add(self.state.header_field, value) catch {
            if (!headers.grow(self.request.arena, self.request._config.max_header_count)) return -1;
            headers.add(self.state.header_field, value) catch return -1;
        };
        if (std.ascii.eqlIgnoreCase(self.state.header_field, "cookie")) self.state.cookie_fields += 1;

        self.state.header_value = "";
        self.state.header_field = "";
        self.state.has_header_field = false;

        return 0;
    }

    fn onHeadersComplete(parser: ?*c.llhttp_t) callconv(.c) c_int {
        const self: *RequestParser = @fieldParentPtr("parser", parser.?);
        if (!self.state.has_version) return -1;

        // One `Cookie`, joined with "; " as over HTTP/2 and HTTP/3. Joined
        // once here, not field by field, so many of them cost linear time.
        if (self.state.cookie_fields > 1) {
            const headers = &self.request.headers;
            var joined: std.ArrayList(u8) = .empty;
            var it = headers.iterator();
            while (it.next()) |h| {
                if (!std.ascii.eqlIgnoreCase(h.key, "cookie")) continue;
                if (joined.items.len > 0) joined.appendSlice(self.request.arena, "; ") catch return -1;
                joined.appendSlice(self.request.arena, h.value) catch return -1;
            }
            _ = headers.remove("Cookie");
            headers.add("Cookie", joined.items) catch unreachable; // `remove` made room
        }

        self.request._applyEntityHeaders();

        self.state.headers_complete = true;
        return c.HPE_PAUSED; // Always pause so we can track consumed bytes
    }

    fn onChunkHeader(parser: ?*c.llhttp_t) callconv(.c) c_int {
        const self: *RequestParser = @fieldParentPtr("parser", parser.?);
        self.framing.earned += Framing.allowance;
        return 0;
    }

    fn onBody(parser: ?*c.llhttp_t, at: [*c]const u8, length: usize) callconv(.c) c_int {
        const self: *RequestParser = @fieldParentPtr("parser", parser.?);
        // The end of a span an earlier pause split: nothing new.
        if (length == 0) return 0;
        self.framing.body_len = length;
        self.state.body = at[0..length];
        return c.HPE_PAUSED; // One piece per feed, for the body reader to hand over
    }

    fn onMessageComplete(parser: ?*c.llhttp_t) callconv(.c) c_int {
        const self: *RequestParser = @fieldParentPtr("parser", parser.?);
        self.state.message_complete = true;
        // Pause so we can detect completion
        return c.HPE_PAUSED;
    }
};

/// Minimal struct for holding parsed HTTP response data.
/// Used by ResponseParser to store parsed fields.
pub const ParsedResponse = struct {
    status: Status = .ok,
    version_major: u8 = 0,
    version_minor: u8 = 0,
    headers: Headers = .{},
    content_type: ?ContentType = null,
    content_encoding: ContentEncoding = .identity,
    content_length: ?usize = null,
    arena: std.mem.Allocator,
};

/// HTTP response parser using llhttp.
/// Mirrors RequestParser but parses HTTP responses instead of requests.
pub const ResponseParser = struct {
    settings: c.llhttp_settings_t,
    parser: c.llhttp_t,
    response: *ParsedResponse,
    max_headers: usize,
    state: State = .{},
    framing: Framing = .{},
    /// The request was HEAD, so the response has no body whatever its
    /// headers say. llhttp cannot tell from the response alone.
    head_request: bool = false,
    /// The request was CONNECT, so a 2xx response has no body: the
    /// connection is a tunnel from the end of the head.
    connect_request: bool = false,

    const State = struct {
        has_status: bool = false,
        has_version: bool = false,

        // Temporary state for header parsing
        has_header_field: bool = false,
        header_field: []const u8 = "",
        header_value: []const u8 = "",

        headers_complete: bool = false,
        message_complete: bool = false,
        // Set by a failed `feed` or `finish`. llhttp keeps no record of an
        // end-of-stream the message was not ready for.
        failed: bool = false,
        // An interim response was read and dropped on the way to this one.
        saw_interim: bool = false,

        /// Body bytes `onBody` found, still lying in the connection's read
        /// buffer, and not yet handed to a reader.
        body: []const u8 = &.{},
    };

    pub fn init(self: *ResponseParser, response: *ParsedResponse, max_headers: usize) !void {
        self.* = .{
            .parser = undefined,
            .settings = undefined,
            .response = response,
            .max_headers = max_headers,
        };
        response.headers = try Headers.init(response.arena, max_headers);

        self.settings = std.mem.zeroes(c.llhttp_settings_t);
        self.settings.on_status_complete = onStatusComplete;
        self.settings.on_version_complete = onVersion;
        self.settings.on_header_field = onHeaderField;
        self.settings.on_header_field_complete = onHeaderFieldComplete;
        self.settings.on_header_value = onHeaderValue;
        self.settings.on_header_value_complete = onHeaderValueComplete;
        self.settings.on_headers_complete = onHeadersComplete;
        self.settings.on_body = onBody;
        self.settings.on_chunk_header = onChunkHeader;
        self.settings.on_message_complete = onMessageComplete;

        c.llhttp_init(&self.parser, c.HTTP_RESPONSE, &self.settings);
    }

    pub fn deinit(self: *ResponseParser) void {
        _ = self;
    }

    pub fn reset(self: *ResponseParser) void {
        self.state = .{};
        self.framing = .{};
        c.llhttp_reset(&self.parser);
    }

    /// Forgets the message parsed so far and starts on the next one in the
    /// stream: the final response behind an interim one.
    pub fn restart(self: *ResponseParser) !void {
        self.response.* = .{ .arena = self.response.arena };
        self.response.headers = try Headers.init(self.response.arena, self.max_headers);
        self.reset();
        self.state.saw_interim = true;
    }

    pub fn feed(self: *ResponseParser, data: []const u8) (ParseError || error{Paused})!void {
        self.framing.execute(&self.parser, self.state.headers_complete, data) catch |err| {
            if (err != error.Paused) self.state.failed = true;
            return err;
        };
    }

    pub fn finish(self: *ResponseParser) FinishError!void {
        errdefer self.state.failed = true;
        return self.framing.finish(&self.parser);
    }

    pub fn hasFailed(self: *const ResponseParser) bool {
        return self.state.failed;
    }

    pub fn shouldKeepAlive(self: *ResponseParser) bool {
        if (faultyFraming(&self.parser)) return false;
        return c.llhttp_should_keep_alive(&self.parser) != 0;
    }

    pub fn resumeParsing(self: *ResponseParser) void {
        c.llhttp_resume(&self.parser);
    }

    pub fn getConsumedBytes(self: *ResponseParser, buf_start: [*c]const u8) usize {
        const pos = c.llhttp_get_error_pos(&self.parser);
        return @intFromPtr(pos) - @intFromPtr(buf_start);
    }

    pub fn isBodyComplete(self: *ResponseParser) bool {
        return self.state.message_complete and !self.framing.exceeded;
    }

    pub fn messageNeedsEof(self: *ResponseParser) bool {
        return c.llhttp_message_needs_eof(&self.parser) != 0;
    }

    fn appendSlice(target: *[]const u8, at: [*c]const u8, length: usize) void {
        if (target.len == 0) {
            target.* = at[0..length];
        } else {
            std.debug.assert(target.ptr + target.len == at);
            target.* = target.ptr[0 .. target.len + length];
        }
    }

    /// Once the head is in: whether the body is under any transfer coding
    /// but a lone chunked, and so would be handed over still coded, with
    /// nothing to say so. llhttp takes a second chunked in a response, and
    /// reads a coding it does not know up to the close. A response with no
    /// body may name the codings of the one it does not have (RFC 9112 6.1).
    pub fn isBodyUndecodable(self: *const ResponseParser) bool {
        if (!transferEncoded(&self.parser) or self.parser.flags & @as(u16, @intCast(c.F_SKIPBODY)) != 0) return false;
        switch (self.response.status) {
            .no_content, .not_modified => return false,
            else => {},
        }
        var codings: usize = 0;
        var it = self.response.headers.iterator();
        while (it.next()) |h| {
            if (!std.ascii.eqlIgnoreCase(h.key, "Transfer-Encoding")) continue;
            codings += 1;
            if (!std.ascii.eqlIgnoreCase(h.value, "chunked")) return true;
        }
        return codings > 1;
    }

    fn onStatusComplete(parser: ?*c.llhttp_t) callconv(.c) c_int {
        const self: *ResponseParser = @fieldParentPtr("parser", parser.?);
        // llhttp accepts any three digit code, but `Status` only names the
        // ones llhttp knows, and `@enumFromInt` on the rest is illegal
        // behaviour. Reject here rather than store a value that cannot be
        // switched on and whose `name()` aborts inside llhttp.
        const code = std.math.cast(u16, c.llhttp_get_status_code(&self.parser)) orelse return -1;
        const status = Status.fromCode(code) catch return -1;
        self.state.has_status = true;
        self.response.status = status;
        return 0;
    }

    fn onVersion(parser: ?*c.llhttp_t) callconv(.c) c_int {
        const self: *ResponseParser = @fieldParentPtr("parser", parser.?);
        self.state.has_version = true;
        self.response.version_major = c.llhttp_get_http_major(&self.parser);
        self.response.version_minor = c.llhttp_get_http_minor(&self.parser);
        return 0;
    }

    fn onHeaderField(parser: ?*c.llhttp_t, at: [*c]const u8, length: usize) callconv(.c) c_int {
        if (inTrailers(parser.?)) return 0;
        const self: *ResponseParser = @fieldParentPtr("parser", parser.?);
        appendSlice(&self.state.header_field, at, length);
        return 0;
    }

    fn onHeaderFieldComplete(parser: ?*c.llhttp_t) callconv(.c) c_int {
        if (inTrailers(parser.?)) return 0;
        const self: *ResponseParser = @fieldParentPtr("parser", parser.?);
        std.debug.assert(self.state.header_field.len > 0);
        self.state.has_header_field = true;
        return 0;
    }

    fn onHeaderValue(parser: ?*c.llhttp_t, at: [*c]const u8, length: usize) callconv(.c) c_int {
        if (inTrailers(parser.?)) return 0;
        const self: *ResponseParser = @fieldParentPtr("parser", parser.?);
        appendSlice(&self.state.header_value, at, length);
        return 0;
    }

    fn onHeaderValueComplete(parser: ?*c.llhttp_t) callconv(.c) c_int {
        if (inTrailers(parser.?)) return 0;
        const self: *ResponseParser = @fieldParentPtr("parser", parser.?);

        std.debug.assert(self.state.has_header_field);

        // Headers point directly into arena-allocated read buffer, no copy needed
        self.response.headers.add(self.state.header_field, trimOws(self.state.header_value)) catch return -1;

        self.state.header_value = "";
        self.state.header_field = "";
        self.state.has_header_field = false;

        return 0;
    }

    fn onHeadersComplete(parser: ?*c.llhttp_t) callconv(.c) c_int {
        const self: *ResponseParser = @fieldParentPtr("parser", parser.?);

        if (self.response.headers.get("Content-Type")) |content_type| {
            self.response.content_type = ContentType.fromContentType(content_type);
        }

        if (self.response.headers.get("Content-Encoding")) |content_encoding| {
            self.response.content_encoding = ContentEncoding.fromString(content_encoding);
        }

        if (self.response.headers.get("Content-Length")) |content_length| {
            self.response.content_length = std.fmt.parseInt(usize, content_length, 10) catch null;
        }

        // Returning 1 is how a callback normally asks llhttp to skip the
        // body, but this one has to return HPE_PAUSED, so set the flag it
        // would have set.
        const tunnel = self.connect_request and @backingInt(self.response.status) / 100 == 2;
        if (self.head_request or tunnel) self.parser.flags |= @intCast(c.F_SKIPBODY);

        self.state.headers_complete = true;
        return c.HPE_PAUSED; // Always pause so we can track consumed bytes
    }

    fn onChunkHeader(parser: ?*c.llhttp_t) callconv(.c) c_int {
        const self: *ResponseParser = @fieldParentPtr("parser", parser.?);
        self.framing.earned += Framing.allowance;
        return 0;
    }

    fn onBody(parser: ?*c.llhttp_t, at: [*c]const u8, length: usize) callconv(.c) c_int {
        const self: *ResponseParser = @fieldParentPtr("parser", parser.?);
        // The end of a span an earlier pause split: nothing new.
        if (length == 0) return 0;
        self.framing.body_len = length;
        self.state.body = at[0..length];
        return c.HPE_PAUSED; // One piece per feed, for the body reader to hand over
    }

    fn onMessageComplete(parser: ?*c.llhttp_t) callconv(.c) c_int {
        const self: *ResponseParser = @fieldParentPtr("parser", parser.?);
        self.state.message_complete = true;
        // Pause so we can detect completion
        return c.HPE_PAUSED;
    }
};

/// Generic streaming body reader for HTTP messages.
/// Works with any parser type that has the standard body reading interface:
/// - `state.body: []const u8`, set by a `feed` that found body bytes, which
///   then stops as `error.Paused`
/// - `isBodyComplete() bool`
/// - `resumeParsing() void`
/// - `feed(data: []const u8) (ParseError || error{Paused})!void`
/// - `finish() ParseError!void`
/// - `getConsumedBytes(ptr: [*c]const u8) usize`
///
/// `feed` and `finish` must fail within `ParseError`, because what they
/// return ends up in `err` and from there in the error set of every public
/// body read. A parser free to invent its own errors would put its internals
/// in that set -- `Paused` included, which is signalling between the parser
/// and this loop and means nothing to a caller.
///
/// Read through `interface` and find out what a failed read was from `err`,
/// the same way the response body writers work. Passed around by value: it
/// holds an interface and pointers, and nothing points back at it.
///
/// Both transforms between wire bytes and the body a caller asked for are
/// this type's job. It undoes the transfer framing itself; for a content
/// coding it stacks, because `zlib.Decompress` reads from a
/// `std.Io.Reader` and so needs one underneath it handing over raw framed
/// bytes. That one is another `BodyReader` -- same type, lower role -- and
/// `startDecoding` puts it and the decoder in one allocation.
/// A request body that arrives already unframed, from a protocol engine
/// rather than through the HTTP/1.x parser: an HTTP/2 stream's DATA frames.
pub const BodySource = struct {
    reader: *std.Io.Reader,
    /// What an `error.ReadFailed` from `reader` actually was; null when
    /// nothing was recorded. A peer that reset the stream is
    /// `ConnectionResetByPeer`.
    err: *const fn (reader: *std.Io.Reader) ?Transport.ReadError,
};

pub fn BodyReader(comptime Parser: type) type {
    return struct {
        parser: *Parser,
        transport: Transport,
        request: ?*Request = null,
        /// The body as a plain reader, already unframed, in place of the
        /// parser and transport: an HTTP/2 stream's DATA. See
        /// `Request.body_source`.
        raw: ?BodySource = null,
        /// Set when the headers called for a content coding. Null both when
        /// nothing is coded and on the lower reader that feeds the decoder.
        decode: ?*Decode = null,
        interface: std.Io.Reader,
        /// The real cause behind the generic `error.ReadFailed` that the
        /// `std.Io.Reader` interface has to return. `stream` is the one path
        /// that cannot hand a cause back, its error set being fixed by the
        /// vtable, so it is the one place this is written.
        ///
        /// Not every cause is the transport's. A body that stops mid-chunk,
        /// framing the parser rejects, or a corrupt deflate stream fails the
        /// read just as surely and the connection has nothing to say about
        /// it.
        err: ?Error = null,
        /// The most bytes the reader hands out (after decoding); past it
        /// reading fails with `error.BodyTooBig`. Null: no limit.
        body_limit: ?usize = null,
        body_count: usize = 0,

        const Self = @This();

        comptime {
            // Stated above, checked here: a parser outside `ParseError` would
            // otherwise fail somewhere inside `stream` with no hint as to why.
            assertFailsWithin(@TypeOf(Parser.feed), ParseError || error{Paused});
            assertFailsWithin(@TypeOf(Parser.finish), FinishError);
        }

        /// What the decoder recorded, said in terms a caller can act on.
        /// Switched on rather than compared so what it rewrites drops out of
        /// the inferred error set as well as out of the answer, the same way
        /// tls.zig's `ReadFailed` does in `Transport`.
        fn decodeCause(e: zlib.Decompress.Error) !void {
            switch (e) {
                // The reader below it failed, and that reader knows why:
                // keep descending.
                error.ReadFailed => {},
                // The compressed stream stopped early -- the same condition
                // the framing half reports as `IncompleteBody`, and the same
                // name is what it needs.
                error.TruncatedInput => return error.IncompleteBody,
                else => |cause| return cause,
            }
        }

        /// `decodeCause` for zstd: a frame cut short is an incomplete body.
        fn zstdCause(e: anyerror) error{ IncompleteBody, InvalidZstd, OutOfMemory } {
            return switch (e) {
                error.TruncatedInput => error.IncompleteBody,
                error.OutOfMemory => error.OutOfMemory,
                else => error.InvalidZstd,
            };
        }

        /// What reading a body can fail with, once the sentinel is resolved.
        pub const Error = Transport.ReadError || Transport.WriteError ||
            ParseError || @typeInfo(@TypeOf(decodeCause(undefined))).error_union.error_set ||
            error{ IncompleteBody, InvalidZstd, MalformedBody, BodyTooBig, WriteTimeout, Unexpected };

        /// Stores what actually went wrong and reports the sentinel the
        /// vtable requires. Mirrors `fail` on the buffered body writer.
        fn fail(self: *Self, cause: Error) std.Io.Reader.StreamError {
            self.err = if (Parser == RequestParser) requestCause(cause) else cause;
            if (self.request) |req| req._body_error = self.err;
            return error.ReadFailed;
        }

        /// A request body the parser or the decoder refused is the client's
        /// fault, whatever the detail: `MalformedBody`, which the server
        /// answers 400 (`errorStatus`). Kept apart from the same names out
        /// of a response parser, which are an upstream's fault.
        fn requestCause(cause: Error) Error {
            if (cause == error.CorruptInput) return error.MalformedBody;
            inline for (comptime @typeInfo(ParseError).error_set.error_names.?) |name| {
                if (cause == @field(anyerror, name)) return error.MalformedBody;
            }
            return cause;
        }

        pub fn init(parser: *Parser, transport: Transport, buffer: []u8) Self {
            return .{
                .parser = parser,
                .transport = transport,
                .interface = .{
                    .vtable = &.{ .stream = stream },
                    .buffer = buffer,
                    .seek = 0,
                    .end = 0,
                },
            };
        }

        /// The decoder and the reader handing it raw framed bytes, in one
        /// allocation so the pointers between them stay put while the body
        /// reader above is copied around by value. zlib's own state is
        /// allocated from the same allocator when decoding starts.
        pub const Decode = struct {
            source: Self,
            source_buffer: [source_buffer_len]u8,
            decoder: Decoder,

            const Decoder = union(enum) {
                zlib: zlib.Decompress,
                zstd: if (build_options.use_zstd) zstd_io.Decompress else void,
            };

            /// What the decoder pulls raw framed bytes in. It takes all of
            /// it at once, so this is about how often that goes back through
            /// the parser, not about correctness.
            const source_buffer_len = 4096;
        };

        pub const StartDecodingError = std.mem.Allocator.Error ||
            error{UnsupportedContentEncoding};

        /// Undo `encoding` as the body is read, so `interface` yields the
        /// representation the message was about rather than the one it was
        /// shipped in. `.identity` is a no-op, and an encoding we cannot
        /// undo is refused rather than guessed at.
        ///
        /// Call once, on a reader that has not been read from: what it is
        /// now is copied down to become the reader underneath, and its
        /// buffer position is copied with it.
        ///
        /// Allocated rather than inline because the decoder reads from the
        /// reader underneath by pointer, and a body reader is embedded in
        /// `Request` and in `ClientResponse` and copied around by value; zlib
        /// allocates its window, sized to the stream, only once decoding
        /// starts. It lives as long as the reader does; both callers hand
        /// over a per-message arena, so nothing here is freed.
        pub fn startDecoding(
            self: *Self,
            allocator: std.mem.Allocator,
            encoding: ContentEncoding,
        ) StartDecodingError!void {
            if (encoding == .identity) return;
            if (encoding == .zstd) {
                if (!build_options.use_zstd) return error.UnsupportedContentEncoding;
            } else if (!build_options.use_zlib) {
                // Built without zlib, nothing here can undo gzip or deflate.
                return error.UnsupportedContentEncoding;
            }
            const container: zlib.Container = switch (encoding) {
                .identity => unreachable,
                .gzip => .gzip,
                // HTTP's "deflate" is zlib-wrapped, whatever the name says.
                .deflate => .zlib,
                .zstd => .raw, // unused
                .unknown => return error.UnsupportedContentEncoding,
            };
            // Stated above, checked here. A reader that has been read from
            // would carry positions into the caller's buffer down into a
            // copy whose buffer is `source_buffer`, and they would mean
            // something else there.
            std.debug.assert(self.decode == null);
            std.debug.assert(self.interface.seek == self.interface.end);

            const decode = try allocator.create(Decode);
            decode.source = self.*;
            decode.source.interface.buffer = &decode.source_buffer;
            // No buffer of its own: it is only ever read through `stream`,
            // which writes into the caller's writer.
            if (encoding == .zstd) {
                if (!build_options.use_zstd) unreachable;
                decode.decoder = .{ .zstd = undefined };
                // RFC 9659: HTTP's zstd window is at most 8 MiB.
                decode.decoder.zstd.init(allocator, &decode.source.interface, &.{}, 23) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.UnsupportedContentEncoding,
                };
            } else {
                decode.decoder = .{ .zlib = try .init(allocator, &decode.source.interface, &.{}, container, .{}) };
            }
            self.decode = decode;
        }

        /// Pulls decoded bytes from the decoder, and on failure descends to
        /// whichever layer knows why: the decoder itself, then the reader
        /// under it, which has already resolved through the transport.
        fn streamDecoded(
            self: *Self,
            decode: *Decode,
            w: *std.Io.Writer,
            limit: std.Io.Limit,
        ) std.Io.Reader.StreamError!usize {
            switch (decode.decoder) {
                .zlib => |*d| return d.reader.stream(w, limit) catch |err| switch (err) {
                    error.ReadFailed => {
                        if (d.err) |e| {
                            if (decodeCause(e)) |_| {} else |cause| return self.fail(cause);
                        }
                        return self.fail(decode.source.err orelse error.Unexpected);
                    },
                    else => |e| return e,
                },
                .zstd => |*d| if (build_options.use_zstd) {
                    return d.reader.stream(w, limit) catch |err| switch (err) {
                        error.ReadFailed => {
                            if (d.err) |e| return self.fail(zstdCause(e));
                            return self.fail(decode.source.err orelse error.Unexpected);
                        },
                        else => |e| return e,
                    };
                } else unreachable,
            }
        }

        fn stream(io_r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const self: *Self = @alignCast(@fieldParentPtr("interface", io_r));
            const n = if (self.decode) |decode| try self.streamDecoded(decode, w, limit) else try self.streamFramed(w, limit);
            if (self.body_limit) |max| {
                self.body_count +|= n;
                if (self.body_count > max) return self.fail(error.BodyTooBig);
            }
            return n;
        }

        fn streamFramed(self: *Self, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            // Send 100 Continue on first body read if client expects it
            if (self.request) |req| {
                if (req._expects_continue) {
                    if (req._response) |res| {
                        // A final response has started, and 100 can no
                        // longer precede it. The peer may still be holding
                        // the body, so the flag stays.
                        if (!res.headersSent()) {
                            req._expects_continue = false;
                            // A write, on a read: the caller asked for the body
                            // and this is what unblocks the peer from sending it.
                            if (res._sink) |sink| {
                                sink.interim(.@"continue") catch
                                    return self.fail(sink.writeError() orelse error.Unexpected);
                            } else {
                                sendContinue(res._conn.?.writer) catch
                                    return self.fail(self.transport.getWriteError() orelse error.Unexpected);
                            }
                        }
                    }
                }
            }

            if (self.raw) |src| {
                return src.reader.stream(w, limit) catch |err| switch (err) {
                    error.ReadFailed => return self.fail(src.err(src.reader) orelse error.Unexpected),
                    else => |e| return e,
                };
            }

            if (limit == .nothing) return 0;
            const parser = self.parser;
            const conn = self.transport.reader;

            // A feed can take in framing (a chunk header) and find no body,
            // and this must not return 0 in the middle of one.
            while (true) {
                // Straight from the read buffer. What `w` does not take, or
                // fails to, stays for the next read.
                if (parser.state.body.len > 0) {
                    const n = try w.write(limit.sliceConst(parser.state.body));
                    parser.state.body = parser.state.body[n..];
                    // Go on with what is here, so a message whose end has
                    // arrived is complete with its last body byte: a reader
                    // that takes exactly the body, as a decoder does, never
                    // asks again. The parser repeats a failure on the next
                    // read, which reports it.
                    if (parser.state.body.len == 0) self.feedBuffered() catch {};
                    return n;
                }

                if (parser.isBodyComplete()) return error.EndOfStream;

                if (conn.bufferedLen() == 0) {
                    conn.fillMore() catch |err| switch (err) {
                        error.EndOfStream => {
                            // Connection closed - call finish() to complete the message
                            parser.finish() catch |e| return self.fail(e);

                            // Check if body is now complete after finish()
                            if (parser.isBodyComplete()) {
                                // The end of the connection was the end of
                                // the body. Over TLS that end must be the
                                // peer's close_notify: a bare EOF can come
                                // from anyone on the path.
                                if (comptime build_options.use_tls) {
                                    if (self.transport.tlsEndedWithoutCloseNotify()) return self.fail(error.TlsConnectionTruncated);
                                }
                                return error.EndOfStream;
                            }

                            // The peer stopped mid-body. Nothing is wrong with
                            // the connection, so it has no cause to offer.
                            return self.fail(error.IncompleteBody);
                        },
                        error.ReadFailed => return self.fail(
                            self.transport.getReadError() orelse error.Unexpected,
                        ),
                    };
                }

                self.feedBuffered() catch |e| return self.fail(e);
            }
        }

        /// Feeds the parser what has arrived, up to the next piece of body
        /// or the end of the message.
        fn feedBuffered(self: *Self) ParseError!void {
            const conn = self.transport.reader;
            const buffered = conn.buffered();
            // It stopped at the last piece of body, if there was one.
            self.parser.resumeParsing();
            if (self.parser.feed(buffered)) {
                conn.toss(buffered.len);
            } else |err| switch (err) {
                error.Paused => conn.toss(self.parser.getConsumedBytes(buffered.ptr)),
                else => |e| {
                    // Found in a feed that then went past the framing budget.
                    self.parser.state.body = &.{};
                    return e;
                },
            }
        }
    };
}

/// BodyReader specialized for HTTP requests.
/// Fails to compile unless every error `Fn` can return is in `Allowed`.
fn assertFailsWithin(comptime Fn: type, comptime Allowed: type) void {
    const returned = @typeInfo(@typeInfo(Fn).@"fn".return_type.?).error_union.error_set;
    for (std.meta.fieldNames(returned)) |name| {
        // A member of `Allowed` coerces; anything else is a compile error
        // naming the offending parser and error.
        const member: Allowed = @field(Allowed, name);
        _ = &member;
    }
}

fn sendContinue(w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll("HTTP/1.1 100 Continue\r\n\r\n");
    return w.flush();
}

pub const RequestBodyReader = BodyReader(RequestParser);

/// BodyReader specialized for HTTP responses.
pub const ResponseBodyReader = BodyReader(ResponseParser);

/// Parsed Keep-Alive header parameters.
pub const KeepAliveParams = struct {
    timeout: ?u32 = null, // seconds until idle connection closes
    max: ?u32 = null, // max requests on this connection
};

/// Parse Keep-Alive header value into structured parameters.
/// Format: "timeout=5, max=100" or "timeout=5" or "max=100"
pub fn parseKeepAliveHeader(value: []const u8) KeepAliveParams {
    var params: KeepAliveParams = .{};

    var it = std.mem.splitSequence(u8, value, ",");
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (std.mem.startsWith(u8, trimmed, "timeout=")) {
            params.timeout = std.fmt.parseInt(u32, trimmed["timeout=".len..], 10) catch null;
        } else if (std.mem.startsWith(u8, trimmed, "max=")) {
            params.max = std.fmt.parseInt(u32, trimmed["max=".len..], 10) catch null;
        }
    }

    return params;
}

test "parseKeepAliveHeader: both params" {
    const params = parseKeepAliveHeader("timeout=5, max=100");
    try std.testing.expectEqual(5, params.timeout);
    try std.testing.expectEqual(100, params.max);
}

test "parseKeepAliveHeader: timeout only" {
    const params = parseKeepAliveHeader("timeout=30");
    try std.testing.expectEqual(30, params.timeout);
    try std.testing.expectEqual(null, params.max);
}

test "parseKeepAliveHeader: max only" {
    const params = parseKeepAliveHeader("max=10");
    try std.testing.expectEqual(null, params.timeout);
    try std.testing.expectEqual(10, params.max);
}

test "parseKeepAliveHeader: whitespace tolerance" {
    const params = parseKeepAliveHeader("timeout=5 , max=100");
    try std.testing.expectEqual(5, params.timeout);
    try std.testing.expectEqual(100, params.max);
}

test "parseKeepAliveHeader: invalid values ignored" {
    const params = parseKeepAliveHeader("timeout=abc, max=100");
    try std.testing.expectEqual(null, params.timeout);
    try std.testing.expectEqual(100, params.max);
}

test "parseKeepAliveHeader: empty string" {
    const params = parseKeepAliveHeader("");
    try std.testing.expectEqual(null, params.timeout);
    try std.testing.expectEqual(null, params.max);
}

test "RequestParser: a request fed one byte at a time yields its method, version, URL and headers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var req: Request = .{
        .arena = arena.allocator(),
        ._parser = undefined,
        ._transport = undefined,
        // Allocated by `parseHeaders`, which this test goes around.
        .headers = try Headers.init(arena.allocator(), 32),
    };

    var parser: RequestParser = undefined;
    try parser.init(&req);
    defer parser.deinit();

    const request = "GET /example HTTP/1.1\r\nHost: example.com\r\n\r\n";

    // We will feed it the requst 1 byte at a time
    for (0..request.len) |i| {
        parser.feed(request[i .. i + 1]) catch |err| switch (err) {
            error.Paused => break, // Headers complete, parser paused - we're done
            else => return err,
        };
    }

    try std.testing.expectEqual(.get, req.method);
    try std.testing.expectEqual(1, req.version_major);
    try std.testing.expectEqual(1, req.version_minor);
    try std.testing.expectEqualStrings("/example", req.url);

    const host_val = req.headers.get("Host");
    try std.testing.expect(host_val != null);
    try std.testing.expectEqualStrings("example.com", host_val.?);
}

test "ResponseParser: a response fed one byte at a time yields its status, version and headers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var response: ParsedResponse = .{
        .arena = arena.allocator(),
    };

    var parser: ResponseParser = undefined;
    try parser.init(&response, 64);
    defer parser.deinit();

    const http_response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\n\r\nhello";

    // Feed the response 1 byte at a time
    for (0..http_response.len) |i| {
        parser.feed(http_response[i .. i + 1]) catch |err| switch (err) {
            error.Paused => break, // Headers complete, parser paused - we're done
            else => return err,
        };
    }

    try std.testing.expectEqual(.ok, response.status);
    try std.testing.expectEqual(1, response.version_major);
    try std.testing.expectEqual(1, response.version_minor);

    const content_type = response.headers.get("Content-Type");
    try std.testing.expect(content_type != null);
    try std.testing.expectEqualStrings("text/plain", content_type.?);

    const content_length = response.headers.get("Content-Length");
    try std.testing.expect(content_length != null);
    try std.testing.expectEqualStrings("5", content_length.?);
}

const long_value: [2000]u8 = @splat('y');
const ows_rows = [_]struct { raw: []const u8, want: []const u8 }{
    .{ .raw = "x", .want = "x" },
    .{ .raw = "x ", .want = "x" },
    .{ .raw = "x   ", .want = "x" },
    .{ .raw = "x\t", .want = "x" },
    .{ .raw = "x \t ", .want = "x" },
    .{ .raw = " x ", .want = "x" },
    .{ .raw = "   ", .want = "" },
    .{ .raw = "\t", .want = "" },
    .{ .raw = "", .want = "" },
    .{ .raw = "a b ", .want = "a b" },
    .{ .raw = "a\tb\t", .want = "a\tb" },
    .{ .raw = &long_value ++ "   ", .want = &long_value },
};

test "RequestParser: trailing OWS of a header value is trimmed, whole and one byte at a time" {
    for ([_]bool{ false, true }) |bytewise| for (ows_rows) |row| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var req: Request = .{
            .arena = arena.allocator(),
            ._parser = undefined,
            ._transport = undefined,
            .headers = try Headers.init(arena.allocator(), 32),
        };
        var parser: RequestParser = undefined;
        try parser.init(&req);
        defer parser.deinit();

        const wire = try std.fmt.allocPrint(arena.allocator(), "GET / HTTP/1.1\r\nA: 1 \r\nX-Trim:{s}\r\nB: 2 \t\r\n\r\n", .{row.raw});
        const step = if (bytewise) 1 else wire.len;
        var i: usize = 0;
        while (i < wire.len) : (i += step) {
            parser.feed(wire[i..@min(i + step, wire.len)]) catch |err| switch (err) {
                error.Paused => break,
                else => return err,
            };
        }
        try std.testing.expectEqualStrings(row.want, req.headers.get("X-Trim").?);
        try std.testing.expectEqualStrings("1", req.headers.get("A").?);
        try std.testing.expectEqualStrings("2", req.headers.get("B").?);
    };
}

test "ResponseParser: trailing OWS of a header value is trimmed, whole and one byte at a time" {
    for ([_]bool{ false, true }) |bytewise| for (ows_rows) |row| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var response: ParsedResponse = .{ .arena = arena.allocator() };
        var parser: ResponseParser = undefined;
        try parser.init(&response, 64);
        defer parser.deinit();

        const wire = try std.fmt.allocPrint(arena.allocator(), "HTTP/1.1 200 OK\r\nA: 1 \r\nX-Trim:{s}\r\nB: 2 \t\r\nContent-Length: 0\r\n\r\n", .{row.raw});
        const step = if (bytewise) 1 else wire.len;
        var i: usize = 0;
        while (i < wire.len) : (i += step) {
            parser.feed(wire[i..@min(i + step, wire.len)]) catch |err| switch (err) {
                error.Paused => break,
                else => return err,
            };
        }
        try std.testing.expectEqualStrings(row.want, response.headers.get("X-Trim").?);
        try std.testing.expectEqualStrings("1", response.headers.get("A").?);
        try std.testing.expectEqualStrings("2", response.headers.get("B").?);
    };
}

test "ResponseParser: 404 status" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var response: ParsedResponse = .{
        .arena = arena.allocator(),
    };

    var parser: ResponseParser = undefined;
    try parser.init(&response, 64);
    defer parser.deinit();

    const http_response = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n";

    parser.feed(http_response) catch |err| switch (err) {
        error.Paused => {},
        else => return err,
    };

    try std.testing.expectEqual(.not_found, response.status);
    try std.testing.expectEqual(1, response.version_major);
    try std.testing.expectEqual(1, response.version_minor);
}

test "ResponseParser: rejects a status code Status cannot name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var response: ParsedResponse = .{
        .arena = arena.allocator(),
    };

    var parser: ResponseParser = undefined;
    try parser.init(&response, 64);
    defer parser.deinit();

    // llhttp is happy with any three digits, so without the check in
    // onStatusComplete this reached @enumFromInt and took the process down.
    try std.testing.expectError(
        error.InvalidStatus,
        parser.feed("HTTP/1.1 250 Weird\r\nContent-Length: 0\r\n\r\n"),
    );
    try std.testing.expectEqual(false, parser.state.has_status);
}
