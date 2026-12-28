//! The TLS side of HTTP/3: for a listener, a BoringSSL `SSL_CTX` set up by
//! ngtcp2's crypto helper for QUIC, with ALPN "h3" and the listener's
//! certificate, and the per-connection `SSL` that ngtcp2 drives; for a
//! client, one `SSL` that offers "h3" and checks the server's certificate.
//! After ngtcp2's examples/tls_{server,client}_{context,session}_boringssl.cc
//! (MIT).
const std = @import("std");
const c = @import("ngtcp2.zig").c;
const dusty_tls = @import("anole_dusty_tls");

const log = std.log.scoped(.anole_h3);

/// "h3" in ALPN wire format.
const alpn_h3 = "\x02h3";
/// HTTP/0.9 over QUIC, which the QUIC interop runner's tests speak.
const alpn_hq = "\x0ahq-interop";

/// Mutual TLS: the client certificates a listener asks for and accepts.
pub const ClientAuth = struct {
    /// The CAs that verify client certificates: DER certificates back to
    /// back (`std.crypto.Certificate.Bundle.bytes`). Copied by `init`.
    ca_der: []const u8,
    /// `.require` refuses a client that sends no certificate; `.request`
    /// asks for one and accepts none. A certificate that is sent must
    /// verify either way.
    mode: enum { request, require } = .require,
};

/// What a listener's QUIC TLS context is built from.
pub const ServerOptions = struct {
    /// The leaf certificate followed by any intermediates.
    cert_pem: []const u8,
    /// The private key, PEM.
    key_pem: []const u8,
    /// Also accept ALPN "hq-interop", and then take whichever of the two
    /// the client lists first (`accept_h3_hq`).
    hq_interop: bool = false,
    /// Ask clients for a certificate (mutual TLS).
    client_auth: ?ClientAuth = null,
    /// Accept 0-RTT (early data) from clients resuming a session. Each
    /// connection must then also get `setEarlyDataContext`.
    early_data: bool = false,
};

/// A listener's TLS context for QUIC (TLS 1.3 only, ALPN "h3"), shared by
/// its connections.
pub const Context = struct {
    ctx: *c.SSL_CTX,
    /// The session context its sessions are made in: the same for two
    /// contexts exactly when they verify client certificates the same way
    /// (`sameClientAuth`).
    session_context: [32]u8,

    /// Everything a listener's handshakes share, built in one place: a
    /// certificate reload builds a new `Context` from new options.
    pub fn init(options: ServerOptions) !Context {
        c.ERR_clear_error();
        const ctx = c.SSL_CTX_new(c.TLS_server_method()) orelse return error.OutOfMemory;
        errdefer c.SSL_CTX_free(ctx);
        // TLS 1.3 only, and the QUIC method, key callbacks and settings.
        if (c.ngtcp2_crypto_boringssl_configure_server_context(ctx) != 0) return error.TlsSetupFailed;
        try dusty_tls.preferClientGroups(ctx);
        _ = c.SSL_CTX_set_mode(ctx, c.SSL_MODE_RELEASE_BUFFERS);
        c.SSL_CTX_set_alpn_select_cb(ctx, selectAlpn, @ptrCast(@constCast(if (options.hq_interop) &accept_h3_hq else &accept_h3)));
        // A session resumes only under the client-auth policy it was made
        // under (a resumed session's client certificate is not verified
        // again): `options.client_auth` is part of the context.
        var session_context: [32]u8 = @splat(0);
        if (options.client_auth) |ca| {
            var ca_digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(ca.ca_der, &ca_digest, .{});
            session_context = dusty_tls.clientAuthSessionContext("anole h3", @backingInt(ca.mode), ca_digest);
            if (c.SSL_CTX_set_session_id_context(ctx, &session_context, session_context.len) != 1) return error.OutOfMemory;
        } else {
            const sid_ctx = "anole h3";
            @memcpy(session_context[0..sid_ctx.len], sid_ctx);
            if (c.SSL_CTX_set_session_id_context(ctx, sid_ctx, sid_ctx.len) != 1) return error.OutOfMemory;
        }
        try useIdentity(.ctx, ctx, options.cert_pem, options.key_pem);
        if (c.SSL_CTX_check_private_key(ctx) != 1) return error.TlsKeyMismatch;
        if (options.client_auth) |ca| try requestClientCertificates(ctx, ca);
        // 0-RTT is set here, so a context rebuilt for a certificate reload
        // takes it too. Its tickets are sealed with the endpoint's keys
        // (`dusty_tls.installTicketKeys`), which a reload carries over, and
        // every connection of a listener, on any executor, shares them.
        if (options.early_data) c.SSL_CTX_set_early_data_enabled(ctx, 1);
        return .{ .ctx = ctx, .session_context = session_context };
    }

    /// Whether the two verify client certificates the same way: both not
    /// at all, or the same mode against the same CAs.
    pub fn sameClientAuth(a: *const Context, b: *const Context) bool {
        return std.mem.eql(u8, &a.session_context, &b.session_context);
    }

    /// Drops this reference to the context; connections still using it
    /// keep theirs.
    pub fn deinit(self: *Context) void {
        c.SSL_CTX_free(self.ctx);
        self.* = undefined;
    }

    /// A server-side `SSL` for one QUIC connection. `conn_ref` must stay
    /// put for the life of the `SSL`: the crypto helper finds the
    /// connection through it.
    pub fn newSession(self: *const Context, conn_ref: *c.ngtcp2_crypto_conn_ref) !*c.SSL {
        const ssl = c.SSL_new(self.ctx) orelse return error.OutOfMemory;
        // Frees the SSL's handshake configuration once the handshake is
        // done (as in dusty_tls.zig); the early-data context and the
        // transport parameters are set before it starts.
        c.SSL_set_shed_handshake_config(ssl, 1);
        // SSL_set_app_data is SSL_set_ex_data(ssl, 0, ...).
        _ = c.SSL_set_ex_data(ssl, 0, conn_ref);
        c.SSL_set_accept_state(ssl);
        return ssl;
    }
};

/// What a 0-RTT ticket is tied to, for BoringSSL to compare byte for byte
/// when the client comes back (RFC 9001 §4.6.1 and RFC 9114 §7.2.4.2: the
/// server must not take early data under settings it cannot honour):
/// ngtcp2's encoding of the transport parameters a client remembers, and
/// the HTTP/3 SETTINGS. A mismatch still resumes, without 0-RTT. Before
/// the handshake starts.
pub fn setEarlyDataContext(ssl: *c.SSL, context: []const u8) !void {
    if (c.SSL_set_quic_early_data_context(ssl, context.ptr, context.len) != 1) return error.OutOfMemory;
}

/// Why the server took or refused this connection's early data, for logs.
pub fn earlyDataReason(ssl: *const c.SSL) []const u8 {
    const text: ?[*:0]const u8 = c.SSL_early_data_reason_string(c.SSL_get_early_data_reason(ssl));
    return if (text) |t| std.mem.span(t) else "unknown";
}

/// What a listener accepts.
const Accept = struct {
    protocols: []const []const u8,
    /// Take the first protocol the client lists that is among
    /// `protocols`, rather than the first of `protocols` the client lists.
    client_order: bool = false,
};
const accept_h3: Accept = .{ .protocols = &.{alpn_h3} };
/// The interop runner's clients say what a test case wants by the order
/// they list protocols in: msquic's offers "hq-interop" first, "h3" after,
/// and speaks HTTP/0.9 whatever comes back, so by our order it got "h3"
/// and failed every hq case. A client that wants HTTP/3 lists "h3" first
/// (or alone).
const accept_h3_hq: Accept = .{ .protocols = &.{ alpn_h3, alpn_hq }, .client_order = true };

/// Picks a protocol of ours (`arg`) the client offers, by `Accept`'s
/// order, or refuses the handshake: an HTTP/3 endpoint speaks nothing
/// else.
fn selectAlpn(
    _: ?*c.SSL,
    out: [*c][*c]const u8,
    out_len: [*c]u8,
    in: [*c]const u8,
    in_len: c_uint,
    arg: ?*anyopaque,
) callconv(.c) c_int {
    const accept: *const Accept = @ptrCast(@alignCast(arg.?));
    if (pickAlpn(accept, in[0..in_len])) |p| {
        out.* = p.ptr;
        out_len.* = @intCast(p.len);
        return c.SSL_TLSEXT_ERR_OK;
    }
    log.debug("client offered no ALPN we speak", .{});
    return c.SSL_TLSEXT_ERR_ALERT_FATAL;
}

/// The protocol name (without its length byte) `selectAlpn` picks from
/// the client's list `offer` (ALPN wire format), or null.
fn pickAlpn(accept: *const Accept, offer: []const u8) ?[]const u8 {
    if (accept.client_order) {
        var rest = offer;
        while (rest.len > 0) {
            const n = rest[0];
            if (1 + @as(usize, n) > rest.len) return null;
            for (accept.protocols) |want| if (std.mem.eql(u8, rest[0 .. 1 + n], want)) return rest[1 .. 1 + n];
            rest = rest[1 + n ..];
        }
        return null;
    }
    for (accept.protocols) |want| {
        var rest = offer;
        while (rest.len > 0) {
            const n = rest[0];
            if (1 + @as(usize, n) > rest.len) break;
            if (std.mem.eql(u8, rest[0 .. 1 + n], want)) return rest[1 .. 1 + n];
            rest = rest[1 + n ..];
        }
    }
    return null;
}

test "h3 ALPN: h3 alone normally; with hq-interop, the client's order decides" {
    const msquic = "\x0ahq-interop\x02h3\x05hq-29\x05h3-29";
    const h3_first = "\x02h3\x0ahq-interop";
    const neither = "\x05h3-29\x08http/1.1";
    const truncated = "\x02h3\x0ahq-int";
    try std.testing.expectEqualStrings("h3", pickAlpn(&accept_h3, msquic).?);
    try std.testing.expectEqualStrings("h3", pickAlpn(&accept_h3, h3_first).?);
    try std.testing.expectEqual(null, pickAlpn(&accept_h3, "\x0ahq-interop"));
    try std.testing.expectEqual(null, pickAlpn(&accept_h3, neither));
    // msquic's interop client lists hq-interop first and speaks HTTP/0.9.
    try std.testing.expectEqualStrings("hq-interop", pickAlpn(&accept_h3_hq, msquic).?);
    try std.testing.expectEqualStrings("h3", pickAlpn(&accept_h3_hq, h3_first).?);
    try std.testing.expectEqualStrings("h3", pickAlpn(&accept_h3_hq, "\x05h3-29\x02h3").?);
    try std.testing.expectEqual(null, pickAlpn(&accept_h3_hq, neither));
    // A malformed list: what precedes the bad entry still counts.
    try std.testing.expectEqualStrings("h3", pickAlpn(&accept_h3_hq, truncated).?);
    try std.testing.expectEqual(null, pickAlpn(&accept_h3_hq, "\x0ahq-int"));
    try std.testing.expectEqual(null, pickAlpn(&accept_h3_hq, ""));
}

/// The listener's policy, as the TCP listener's (src/tls/dusty_tls.zig)
/// sets it per connection: verify against `ca.ca_der`, and name those CAs
/// in the CertificateRequest so a client holding several certificates can
/// pick the right one.
fn requestClientCertificates(ctx: *c.SSL_CTX, ca: ClientAuth) !void {
    const store = c.X509_STORE_new() orelse return error.OutOfMemory;
    // The context holds its own reference from here.
    defer c.X509_STORE_free(store);
    const names = c.sk_CRYPTO_BUFFER_new_null() orelse return error.OutOfMemory;
    var names_owned = true;
    defer if (names_owned) c.sk_CRYPTO_BUFFER_pop_free(names, c.CRYPTO_BUFFER_free);
    var p: [*c]const u8 = ca.ca_der.ptr;
    const end = ca.ca_der.ptr + ca.ca_der.len;
    while (p != end) {
        const x = c.d2i_X509(null, &p, @intCast(end - p)) orelse break;
        defer c.X509_free(x);
        _ = c.X509_STORE_add_cert(store, x);
        var name_der: [*c]const u8 = undefined;
        var name_len: usize = 0;
        if (c.X509_NAME_get0_der(c.X509_get_subject_name(x), &name_der, &name_len) != 1) continue;
        const buf = c.CRYPTO_BUFFER_new(name_der, name_len, null) orelse return error.OutOfMemory;
        if (c.sk_CRYPTO_BUFFER_push(names, buf) == 0) {
            c.CRYPTO_BUFFER_free(buf);
            return error.OutOfMemory;
        }
    }
    c.ERR_clear_error();
    if (c.SSL_CTX_set1_verify_cert_store(ctx, store) != 1) return error.OutOfMemory;
    c.SSL_CTX_set0_client_CAs(ctx, names);
    names_owned = false;
    const mode: c_int = switch (ca.mode) {
        .request => c.SSL_VERIFY_PEER,
        .require => c.SSL_VERIFY_PEER | c.SSL_VERIFY_FAIL_IF_NO_PEER_CERT,
    };
    c.SSL_CTX_set_verify(ctx, mode, null);
}

/// A certificate chain (leaf first) and its key, from PEM, onto a server's
/// context or a client's connection.
fn useIdentity(comptime on: enum { ctx, ssl }, target: if (on == .ctx) *c.SSL_CTX else *c.SSL, cert_pem: []const u8, key_pem: []const u8) !void {
    const cert_bio = c.BIO_new_mem_buf(cert_pem.ptr, @intCast(cert_pem.len)) orelse return error.OutOfMemory;
    defer _ = c.BIO_free(cert_bio);
    const cert = c.PEM_read_bio_X509(cert_bio, null, null, null) orelse return error.TlsInvalidCertificate;
    defer c.X509_free(cert);
    const use_cert = if (on == .ctx) c.SSL_CTX_use_certificate else c.SSL_use_certificate;
    const add_chain = if (on == .ctx) c.SSL_CTX_add1_chain_cert else c.SSL_add1_chain_cert;
    const use_key = if (on == .ctx) c.SSL_CTX_use_PrivateKey else c.SSL_use_PrivateKey;
    if (use_cert(target, cert) != 1) return error.TlsInvalidCertificate;
    while (c.PEM_read_bio_X509(cert_bio, null, null, null)) |x| {
        defer c.X509_free(x);
        if (add_chain(target, x) != 1) return error.TlsInvalidCertificate;
    }
    // The loop ends on "no start line", the normal end of the file.
    c.ERR_clear_error();

    const key_bio = c.BIO_new_mem_buf(key_pem.ptr, @intCast(key_pem.len)) orelse return error.OutOfMemory;
    defer _ = c.BIO_free(key_bio);
    const key = c.PEM_read_bio_PrivateKey(key_bio, null, null, null) orelse return error.TlsInvalidPrivateKey;
    defer c.EVP_PKEY_free(key);
    if (use_key(target, key) != 1) return error.TlsInvalidPrivateKey;
}

/// The client's certificate (the leaf, DER) once the handshake has
/// verified one, else null. Owned by the `SSL`'s session, which a server
/// never replaces, so valid until `SSL_free`.
pub fn peerCertificate(ssl: *const c.SSL) ?[]const u8 {
    const certs = c.SSL_get0_peer_certificates(ssl) orelse return null;
    if (c.sk_CRYPTO_BUFFER_num(certs) == 0) return null;
    const leaf = c.sk_CRYPTO_BUFFER_value(certs, 0);
    return c.CRYPTO_BUFFER_data(leaf)[0..c.CRYPTO_BUFFER_len(leaf)];
}

pub const ClientOptions = struct {
    /// The server's name: SNI (unless an IP literal) and the certificate
    /// check.
    host: []const u8,
    /// The trust store, from `dusty_tls.clientStore` (cached there); the
    /// `SSL` takes its own reference. Required unless
    /// `insecure_skip_verify`.
    store: ?*c.X509_STORE = null,
    insecure_skip_verify: bool = false,
    /// A certificate to present when the server asks (mutual TLS).
    certificate: ?Identity = null,
    /// A session from an earlier connection to resume (not consumed).
    session: ?*c.SSL_SESSION = null,
    /// Send early data (0-RTT) when `session` allows it.
    early_data: bool = false,
    /// Called with each session ticket the server sends; returns 1 when it
    /// keeps the session (its reference), 0 when not.
    on_new_session: ?*const fn (?*c.SSL, ?*c.SSL_SESSION) callconv(.c) c_int = null,
};

/// A certificate chain (leaf first) and its private key, in PEM.
pub const Identity = struct { cert_pem: []const u8, key_pem: []const u8 };

/// A client-side `SSL` for one QUIC connection, offering ALPN "h3". As with
/// `Context.newSession`, `conn_ref` must stay put for the life of the `SSL`.
pub fn clientSession(conn_ref: *c.ngtcp2_crypto_conn_ref, options: ClientOptions) !*c.SSL {
    c.ERR_clear_error();
    const ctx = c.SSL_CTX_new(c.TLS_client_method()) orelse return error.OutOfMemory;
    // The SSL holds its own reference.
    defer c.SSL_CTX_free(ctx);
    if (c.ngtcp2_crypto_boringssl_configure_client_context(ctx) != 0) return error.TlsSetupFailed;
    if (options.on_new_session) |cb| {
        // On a client this only turns the callback on: BoringSSL keeps no
        // client cache of its own.
        _ = c.SSL_CTX_set_session_cache_mode(ctx, c.SSL_SESS_CACHE_CLIENT);
        c.SSL_CTX_sess_set_new_cb(ctx, cb);
    }
    const ssl = c.SSL_new(ctx) orelse return error.OutOfMemory;
    errdefer c.SSL_free(ssl);
    // Shed the handshake configuration once the handshake is done; tickets
    // arrive through the CTX's new-session callback, not the config.
    c.SSL_set_shed_handshake_config(ssl, 1);
    _ = c.SSL_set_ex_data(ssl, 0, conn_ref);
    c.SSL_set_connect_state(ssl);
    // BoringSSL returns 0 on success here.
    if (c.SSL_set_alpn_protos(ssl, alpn_h3, alpn_h3.len) != 0) return error.OutOfMemory;

    var host_buf: [256]u8 = undefined;
    if (options.host.len >= host_buf.len or std.mem.indexOfScalar(u8, options.host, 0) != null) return error.TlsInvalidHostname;
    const host = std.fmt.bufPrintSentinel(&host_buf, "{s}", .{options.host}, 0) catch unreachable;
    const host_is_ip = if (std.Io.net.IpAddress.parse(options.host, 0)) |_| true else |_| false;
    if (options.insecure_skip_verify) {
        c.SSL_set_verify(ssl, c.SSL_VERIFY_NONE, null);
    } else {
        const store = options.store orelse return error.NoCertificateAuthority;
        if (c.SSL_set1_verify_cert_store(ssl, store) != 1) return error.OutOfMemory;
        c.SSL_set_verify(ssl, c.SSL_VERIFY_PEER, null);
        const ok = if (host_is_ip)
            c.X509_VERIFY_PARAM_set1_ip_asc(c.SSL_get0_param(ssl), host.ptr)
        else
            c.SSL_set1_host(ssl, host.ptr);
        if (ok != 1) return error.TlsInvalidHostname;
    }
    // RFC 6066: SNI carries host names only, never IP literals.
    if (!host_is_ip and c.SSL_set_tlsext_host_name(ssl, host.ptr) != 1) return error.TlsInvalidHostname;
    if (options.certificate) |id| {
        try useIdentity(.ssl, ssl, id.cert_pem, id.key_pem);
        if (c.SSL_check_private_key(ssl) != 1) return error.TlsKeyMismatch;
    }
    if (options.session) |session| {
        if (c.SSL_set_session(ssl, session) != 1) return error.OutOfMemory;
        if (options.early_data and c.SSL_SESSION_early_data_capable(session) != 0) c.SSL_set_early_data_enabled(ssl, 1);
    }
    return ssl;
}

/// The ALPN protocol the handshake settled on, if any.
pub fn negotiated(ssl: *c.SSL) []const u8 {
    var p: [*c]const u8 = null;
    var n: c_uint = 0;
    c.SSL_get0_alpn_selected(ssl, &p, &n);
    return if (n == 0) "" else p[0..n];
}

/// The connection negotiated "hq-interop" (HTTP/0.9), not "h3".
pub fn isHq(ssl: *c.SSL) bool {
    return std.mem.eql(u8, negotiated(ssl), alpn_hq[1..]);
}
