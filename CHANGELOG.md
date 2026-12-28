# Changelog

All notable changes to Anole. Before 1.0 there is no API stability promise;
breaking changes are listed anyway.

## 0.7.2 (2026-12-28)

Bug fixes and dependency updates, with three low-severity fixes in bundled libraries. A few Zig APIs and checks changed (see Changed); the C ABI did not.

### Security

- **zstd 1.6.0** fixes CVE-2026-124851 (low): a crafted frame made streaming decompression return up to 64 KiB of earlier buffer contents. Anole stream-decodes zstd in request bodies, client responses and Kafka batches.
- **BoringSSL ed9209cf** fixes CVE-2026-35189 (low): a crafted certificate made verification allocate memory quadratically. It affects TLS clients, and servers that verify client certificates.
- Brotli 1.2.1 (CVE-2026-111497, in the decoder), lz4 1.11.1 (GHSA-mp7c-mfw2-9h8h, in partial block decoding) and SQLite 3.55.0 (CVE-2026-119586, in the command-line shell) fix code Anole does not call.

### Added

- **`anole skill install [--project|--user] [--force]`** installs the agent skill the CLI carries into an existing project or into `$HOME`. A copy you have not edited is updated, an edited one is kept unless you give `--force`.

### Changed

- HTTP/3 runs on ngtcp2 1.26.0 and nghttp3 1.19.0, with fixes to probe retransmission, path validation and closing a connection early in the handshake.
- Also updated: libdeflate 1.27, hiredis 1.5.1, upb from protobuf 37.0.
- **`http.Params` is a list in the order the names came** (dusty #316): `params.map` is `params.entries`, with `params.put`; `get`, `getInt`, `getFloat`, `count` and `iterator` are as before.
- **`resilience.Breakers.get` holds the breaker until `breaker.release()`**: a breaker could be evicted and freed before the caller's first `allow`. Code that never releases still works, but those breakers are never evicted.
- **HTTP/2 and HTTP/3 refuse an authority that is not `host[:port]`**, whether it comes as `:authority` or `Host`, as HTTP/1.1 does since 0.7.1.
- **Present but malformed JWT dates and key IDs are refused** instead of skipping their check; an empty `sub` counts as missing. Fractional dates are floored.
- **Registering a metric name again with another kind, labels or buckets panics at setup** instead of mixing the series.
- `translate-c` and `arocc`, which generate the C bindings at build time, come from mirrors on GitHub: a build no longer needs codeberg.org.

### Fixed

- **HTTP/2: HEADERS after the head of a CONNECT stream reset it** (PROTOCOL_ERROR; RFC 9113 §8.5), as nghttp2 1.71 does; they were taken as trailers. In the client, a 2xx answer to CONNECT, 204 included, opens a tunnel without a length, and any other answer keeps its `content-length` check.
- **A WebSocket over HTTP/2 whose CONNECT carries a `content-length` works**: the length is ignored, as for a plain CONNECT; its first bytes past it used to reset the stream.
- **HTTP/2 field checks follow nghttp2 1.71**: an uppercase letter anywhere in a field name is malformed even after another bad byte, and a `host` in request trailers is dropped instead of checked (two used to reset the stream).
- **HTTP/2: DATA frames that hold only padding count toward the empty-frame budget**, as nghttp2 1.71 counts them.
- **HTTP/2 with `stream_window` under 65535: a body sent before the peer saw our SETTINGS can end with an empty DATA frame**; that frame used to close the connection with FLOW_CONTROL_ERROR.
- **The HTTP/2 client no longer charges responses that cross its own RST_STREAM to the peer's glitch budget**: cancelling calls faster than about 330/s for long enough ended the connection.
- **A handler that streams a bad request body answers 400 or 413** (dusty #283, #314): returning the reader's `ReadFailed` used to drop the connection with no answer.
- **Form errors are the client's** (dusty #346): `formData` and `multiFormData` on another content type are a 415 and a form that does not parse a 400, not a 500. A multipart `boundary` may be in any parameter position.
- **`error.NotFound` after a response has started aborts it** (dusty #345) instead of ending it as if it were complete.
- **A request body streams into a writer with no buffer** (dusty #341), such as `res.stream(&.{})`: it failed an assertion.
- **Several `Cookie` headers over HTTP/1.1 are all read**, joined as over HTTP/2 and HTTP/3.
- **HTTP client:** a second `ClientResponse.reader()` is `error.BodyReaderTaken`, not an assertion, and an upload that fails to finish no longer returns its connection to the pool.
- **Circuit breaker:** two failed probes are one step of backoff, and a lost race admits no extra probe.
- **`watch.handle` and JetStream's `consume` compile again**: since Zig 0.17 any call to them was a compile error.
- **A job, Kafka, NATS or watch handler that asks for another state type than the server's is a compile error.** It compiled, and read the state's memory as the other type. A job handler with a wrong signature gets a message that says what it takes.
- **CLI:** `anole new -h` prints the help instead of making a project named `-h`, and an unknown option is named.
- A session key that `keyFromBase64` refuses logs the format it expects, never the value.
- **HTTP/3:** after a client's address changed (a NAT rebinding), the server could hold back the check of the new address until its earlier packets were acknowledged. It now goes out first (xuckless/ngtcp2 patch).
- **WebSocket:** a frame length in a longer form than it needs is refused with 1002 (RFC 6455 5.2).
- **gRPC and Connect:** a response whose end or status cannot be written is reset instead of looking complete.
- **Response cache:** every `Cache-Control` and `Vary` header of a response counts, not only the first.
- **Webhooks:** publishing an event again after a failed first attempt delivers it; a handler that overran its claim no longer releases the next one's; a delivery no longer turns a disabled endpoint back on.
- **Jobs and cron:** a drain passes cancellation on, `.once` finds the true latest missed tick, and weekday ranges that wrap or name day 7 (`sat-sun`, `1-7/2`) cover the right days.
- **SSE:** `join` with `last` replays only the topic joined, the newest events that fit; more than 64 heartbeats due at once are all sent.
- **Configuration:** a missing environment is an error message, not a panic; a number too large for its float field is refused; `0x50` in a variable is an error, not 80; `KEY= #comment` is empty.
- **Connectors:** malformed MongoDB and Kafka messages are errors, not panics; a malformed port is no longer replaced by the default one; Redis login errors are not retried; S3 signs a header given twice and long queries correctly; SMTP LOGIN follows the server's prompts.
- **OpenAPI:** operation IDs are unique, and each security scheme lists the roles its own middleware asks for.
- **Logging:** secrets whose name ends in a digit (`password1`) are redacted, and text cut to length stays valid UTF-8.

## 0.7.1 (2026-12-28)

A security release: please upgrade. It bounds what a peer can make the HTTP/1.1, HTTP/2 and raw TCP servers hold or read, judges request heads as strictly as RFC 9112 asks, and carries the bug fixes made since 0.7.0. No API or C ABI change.

### Changed

- **HTTP/1.1 request heads are checked more strictly.** Clients that follow the RFC see no difference; these are now refused:
  - 400: an empty `Host`, or one with userinfo, a path or a comma; `*` outside OPTIONS, `host:port` outside CONNECT, a fragment in the target; RTSP and ICE request lines.
  - 414: a target longer than the head buffer. 501: a transfer coding other than a lone `chunked`. 505: a major version other than 1.
  - An absolute-form target (`GET http://host/path`) is routed by its path, with its authority as the `Host`. An HTTP/1.0 request with `Transfer-Encoding` ends its connection.
- **Chunked framing has a budget**, in requests and in the client's responses: 16 KiB of chunk sizes, extensions and trailers a message, plus 32 bytes for each chunk. Past it a request is a 400 and the connection closes, and a client read fails with `ChunkFramingTooLarge`.
- **The HTTP client** fails with `UnsupportedTransferEncoding` on a response under a transfer coding other than a lone `chunked`, instead of returning the body still coded; it does not reuse a connection after an HTTP/1.0 response with `Transfer-Encoding`; and CONNECT sends `host:port` as its target.
- **llhttp 9.5.0**, from 9.3.1.

### Fixed

- **A raw TCP listener with length or varint framing no longer reserves a frame's announced size up front**: the buffer grows with the bytes received.

- **An SSE stream served without a park (the handler's own task) no longer hangs its handler when a publish comes as the stream ends** (#266): the publish claimed a sender that nothing would run, and the end waited for it forever, leaking the connection and the subscriber. The end now lets that sender go, and a cancel caught while the stream waited is re-raised.
- **An SSE stream whose park failed after a publish past `max_queued_bytes` now ends** (#263): the end that publish queued was dropped with the queue before the fallback took over, so the stream stayed open until the peer left. It now writes the open line, the replay and the end, with `on_close` reason `.slow` counted once.
- **`anole.doc(texts, anole.cached(options, h))` caches** (#267): only an outermost `cached` installed the route's response cache, although the route's info and the OpenAPI document said it was cached; `doc` around `cached` on a POST route is now the same compile error as `cached` alone.
- **A WebSocket send from a thread off zio's executors on a socket in a flush batch no longer starts a second flusher** (#270): the batch is now always held through its backstop once it has joined one, so its flusher task has one owner; before, the frames could also sit unflushed until the next send or read.
- **A gRPC `Channel` that redials closes the connections it replaced** once the calls on them have ended (#268); it used to keep every one (sockets, buffers, QUIC state) until `close`, so a long-lived channel through GOAWAYs or network flaps grew without bound.
- **The HTTP/2 stream table uses nghttp2 1.71's hash**, with plain linear probing: 12 bytes a slot instead of 13.

## 0.7.0 (2026-11-27)

The end of S3, the simplification on the way to 1.0.0-rc: the transport, HTTP/1, server loop, C ABI engine, realtime, gRPC, connector and DX state that lived in scattered booleans is now one explicit value per concern, with its transitions declared in one place. The bugs found on the way are fixed (below), the QUIC and WebTransport interop CI jobs are green again, and the anole-zig agent skill ships with the repository and `anole new`/`anole init`. Two Zig API changes need a line each (`Rooms`/`Topics` take `app.io()`, the s3 `Client` forwarders moved to `Bucket`): docs/migrating.md. The C ABI is unchanged.

### Highlights

On my box (i7-14700F), against main before S3 (61803e50). Instructions per request are fixed-count on 1 executor; req/s, CPU and RSS are a rested A/B on 5 executors, two passes (one per order), means.

| Cell | before S3 | 0.7.0 |
|---|---|---|
| h2c baseline: user instructions per request | 11,910 | 11,631 (−2.3%) |
| unary gRPC: user instructions per request | 20,857 | 20,634 (−1.1%) |
| h2c json `/json/50`: CPU per request | 10.03 µs | 9.79 µs (−2.5%) |
| h2 TLS json: CPU per request | 11.38 µs | 11.11 µs (−2.3%) |
| unary gRPC: CPU per request | 1.97 µs | 1.93 µs (−2.2%) |
| HTTP/1.1 json: req/s | 354.4k | 360.6k (+1.8%) |
| static-h2: RSS | 606 MB | 548 MB (−9.5%) |

Everything else (HTTP/3, h2c req/s, the WebSocket and WebTransport relay's CPU) is flat within noise, and RSS is flat or lower on every HttpArena cell. The one regression is the WebSocket over HTTP/1.1 relay's memory, below. Results: bench/results/20261127-s3-ab.

### Added

- **The anole-zig agent skill** (skills/anole-zig/): how to build backends with Anole for AI coding agents, which have no training data on it and mostly know older Zig. SKILL.md holds the look-it-up-first rule, a capability index and a minimal app; references/ has one file per topic (HTTP, middleware and auth, realtime, databases, messaging, storage and clients, deployment, observability, config and the CLI, testing, the runtime rules, Zig 0.17). `apis.txt` lists every public name it mentions, and `zig build skill-test` (in CI) fails on one that does not exist. The package carries `skills/`, and `npx skills add xuckless/anole` installs it from the repository.
- **`anole new` and `anole init` write the skill into the project** as `.claude/skills/anole-zig/`, embedded in the CLI from skills/anole-zig, plus a line in `AGENTS.md` that points agents at it (added to an existing AGENTS.md; a project that already has `.claude/skills/anole-zig/` keeps its copy).

### Changed

- **`Rooms.init(allocator, io, options)` and `Topics.init/create(gpa, io, options)` take the runtime's io (`app.io()`)**; the lazy bind (`Topics.bind`) and its spin lock are gone. Set a `Rooms` after `Server.init` and free it after `app.deinit()` (`defer { app.deinit(); state.rooms.deinit(); }`: the server's teardown joins the jobs and watch readers that may still broadcast); docs/migrating.md, "0.6 to 1.0". The C ABI is unchanged.
- **The s3 `Client` forwarders are gone** (S3 batch 4, Zig API only; the C ABI is unchanged). The 15 calls `get`, `optional`, `open`, `serve`, `head`, `exists`, `put`, `upload`, `delete`, `deleteMany`, `list`, `iterate`, `copy`, `presign` and `multipart` live on `Bucket` only; the default bucket is `client.default()` (`client.default().get(c, key, .{})`). `bucket(name)` and `with(opts)` are as before. See docs/migrating.md.
- **Realtime, WebSocket, gRPC, the app server and the HTTP/2 follow-ups as explicit state** (S3 batch 4). No behaviour change beyond the fixes below and one HTTP/2 edge; include/ is unchanged.
  - Realtime: WebSocket rooms and SSE topics share one fan-out queue and payload (src/fanout.zig) and one `HttpVersion`; an SSE subscriber's life is one union with a declared table, and its output (`sse.Out`) a two-variant union instead of a vtable.
  - WebSocket: a socket's upgraded read window is one explicit mode, and `send` and the deferred send are one `sendMsg`.
  - gRPC: a server call's response sink is one union; a client channel's HTTP/3 state (alternative, link, retry gate) is one value with one `redial`, and a client stream's phase one value.
  - App server: every connector, database or not, registers through one `addConnector` and starts at once when made after serving started; the server's lifecycle is one `Phase` with a comptime table and one `prepare()`; `Server`'s route verbs delegate to a root `Group`; the handler markers (`cached`, `doc`, ...) peel through one comptime `peel`.
  - HTTP/2: the engine's stream no longer mirrors the core's head-sent fact or parses content-length a second time (it reads the core's validated value); the server's and the client's "borrowed until written" body blocks share one writer (src/http/core/h2/blocks.zig); the engine's connection options take `ServerConfig.Http2`. **A plain CONNECT (no `:protocol`) with a content-length** now sizes its body buffer by the window, as the core already ignored that length (RFC 9113 8.5), instead of by the declared length.
- **HTTP/2 and HTTP/3 transport state as explicit enums with declared transition tables** (#215). No behaviour change: wire bytes, frame order, error and reset codes and C ABI results are as before. Each state has one `next` (an exhaustive state x event switch) and a test row per cell; switches that only map a state to a value are comptime `std.EnumArray` tables.
  - HTTP/2 engine (src/http/core/h2/server.zig): a stream's response side (`Resp`: none, head sent, ended, waiting for its send), its dispatch (`Dispatch`) and its request body (`ReqBody`) are one value each; a connection's output, life and drain are one `Writer`, `Life` and `Drain` value each, with the in-flight holds derived instead of counted beside them. The test seams are one comptime `Probe`, a no-op outside tests.
  - HTTP/2 core: the inbound parser phase is one `In` union, the server's SETTINGS come from a declared table, and the never-read `Local.max_concurrent_streams` is gone; header names are classified by the core's name tokens in `onField` and the response head.
  - HTTP/3 request stream: its 17 booleans (#215) became one phase enum covering the head and start of a request and the handler's end, including inline and detached runs.
  - Holder sets (`std.EnumSet`) replace reference counts and done flags for HTTP/3 server, client and WebTransport streams and for the HTTP/2 client's streams; releasing an HTTP/3 server stream's holder twice now trips an assert in Debug.
  - Connection state: the HTTP/3 server connection's life and seat, the protocol (handshaking, HTTP/3 or hq-interop) as one union with an hq stream's phase as one enum, the HTTP/2 and HTTP/3 clients' connection phase and a client stream's request and response sides, and a WebTransport session's life and send sides are one value each.
- **`Detached.attach` takes the task function and its arguments** (`d.attach(func, args)`) and spawns the task itself, instead of returning a group for the caller to spawn into (#225, below). Code using `anole.http`'s detached responses directly needs the one-line change.
- Performance neutral: fixed-count user-space instructions per request within +0.2% on h2c, unary gRPC, static-h2, h2 TLS, HTTP/3 and HTTP/1.1; RSS flat or lower on every cell of the A/B (bench/results/20261122-s3-batch1-ab, measured before the comptime-table commit).
- Pins: pg.zig `anole` 8595bef (was 06ccba1).
- **The HTTP/1 core's state as explicit enums and unions with declared tables** (S3 batch 2). No behaviour change beyond the two fixes below: wire bytes, error results and C ABI results are as before.
  - Response: the body framing (`_body_mode`: buffered, chunked, streaming, declared length) and the body writer (`_body_writer`) are two enums instead of four booleans; the response's phase (building, head sent, writing, finished, parked) is one `Phase` enum with a comptime table, and its detach offer and detached handle one union.
  - Request body: `req.body()` and `req.reader()` share one union (unread, reader taken, cached) and each form one optional instead of a map plus a flag; a failed form parse publishes nothing.
  - Idle park: a shelf entry's lifecycle is one phase enum with a comptime table (the never-read `shelf` back pointer is gone).
  - Client: a pooled connection's role (HTTP/1, a dialed HTTP/2 session, an origin's HTTP/2 carrier, a view on a shared session) is one `Kind` union and an HTTP/2 origin's list membership one state; the dials in flight and the HTTP/1-only memory are one `Dials` type with its table; a response body is one `BodyState` union (unread, reader taken, cached).
  - WebSocket: a connection's flush-batch membership and flusher task and the write backstop are explicit states with declared tables; the four send variants go through one `sendFrame`, and the fragmentation state is one optional.
- **The HTTP/1.x server loop and the C ABI engine as explicit state** (S3 batch 3). No behaviour change beyond the fixes below; include/ (anole.h, anole.abi.json, anole.schema.json) is unchanged.
  - Server loop: a connection's in-flight count is one `count` on the connection (the `busy: *bool` thread through the loop and the HTTP/2 engine is gone); whether a request took it out of HTTP/1.x is one `Connection.mode` (http, upgraded, adopted, both) with a state x event table, changed only by `finishUpgrade`, `adopt` and `releaseAdopter`; `handleRequests` runs as named phases returning one step, the refusals go through `refuse`/`refuseHead`, and the three fixed replies are one table. `Forwarding` is gone: the proxied and secure facts are computed once per listener.
  - C ABI engine: a request slot's owner (task, detached, orphan, abandoned) is one executor-local union with one `finish`; its flavour is one enum with comptime tables for the handle kind and record type, an upgrade's accept is one union, `Route.kind` one union. Areas: one record writer, one string dupe, one call error and one table-driven failure mapper for the seven connector areas; generation, liveness and handles once on `SlotTable`; one `Lane(Cmd)` with an explicit running state for the WebSocket and SSE publish lanes; the areas' init, open, close, destroy and drain one comptime declaration; the config checks shared helpers over one declared option list (refusal texts byte for byte as before).
- **`Response.detached` is gone** (`anole.http` users): ask `res.isDetached()`; the engines read `res._detachment()`. `Response.WriteError` no longer contains `HeaderError` (`write()` can't fail on a full header table any more, #246).
- **Data and jobs state as explicit values** (S3 batch 5). No behaviour change beyond the fixes below; include/ is unchanged.
  - db/cache: a flight's lifecycle is one union (queued, running with its task, done, abandoned) instead of a state enum plus an `abandoned` flag and an optional task; `listed` stays a flag, because an invalidation clears it in any state.
  - Redis: the tests that use only the public API and the fake server moved to src/redis/root_test.zig (a pure move, test names unchanged).
  - Watch: one `Phase` (idle, running, stop_asked, stopping, stopped, failed) changed only by `advance()`, a CAS on the allowed from-phases, replaces `stopping`, `started` and `fake`; `isStopped()` and `status()` read comptime tables. A reader's link status after the watch stopped is dropped, and the first end wins (a fail after stop is ignored, a failed watch stays failed).
  - MongoDB: a change stream's cursor is one optional (`?Cursor`, holding the session), its resume point one union and its last error an optional; a topology server's life is one `life` value (new, monitoring, retired) with one writer per transition, and the topology changes are plain lists instead of intrusive links; `Context` is `internal.ErasedCtx(.mongodb)`, the copy the other connectors already share.
  - Cron: the five fields come from one comptime `Field` table; **`cron.Schedule` is a union** (`every` in milliseconds, `cron`), so code that read `every_ms` switches on it; a zone rule's daylight saving time is one optional (`dst`).
  - Jobs: the client's lifecycle is one `Phase` (new, serving, closing, draining, drained, stopped) changed by `advance()`; a run's lost, interrupted and admin-cancelled flags are one monotone `Stop` (none, interrupted, lost, admin_cancelled, raised only by a `fetchMax`), and **`Job.stopReason()` replaces `Job.lost_flag`, `interrupted_flag` and `admin_cancelled`**; the C ABI's cancel reason is a `std.EnumArray` over it. `settle` is a pure `plan()` plus the write and the record, with the metrics label as a table; the stores and the client share one `store.copyRow`, and `CronEntry.zone` is an optional instead of a zone plus `zone_loaded`.
- **Messaging, services, console and DX state as explicit values** (S3 batch 6). No behaviour change beyond the fixes below; include/ is unchanged.
  - NATS: the core client's drain is two states (**`State.draining` became `draining_subscriptions` and `draining_publishes`**, so code switching on `State` lists both) with its second step a comptime table that never overwrites a close; "a connection is up" is one comptime table read by `ping`, `shutdown`, `isConnected` and `hasConnection`. A message queue's phase is one union (open, draining by subscription, draining by the client, ended) instead of four flags. The `anole.nats` client's `started` and `closing` are one atomic `Phase` (idle, serving, closing).
  - Kafka: the producer id is one union (none, fetching, ready with id and epoch); a failed InitProducerId goes back to none and wakes the waiters. A consumer's phase is one atomic enum (created, running, stopping) and `join` waits on a done event instead of a 10 ms poll; the client's `started` and `drained` are one `Phase` (idle, serving, drained).
  - S3: an `Upload`'s lifecycle is one `Phase` (open, finishing, stopping, aborted, done) read through comptime tables, its driver leaves through one exit and a part's cleanup is one `dropPart`; the client's readiness is a `db.Readiness` (5 s ttl), so a probe that comes while a HEAD is running answers the last result instead of queueing behind it.
  - SMTP: a session's transaction is one enum (idle, mail accepted, dot sent) and only `markBroken` marks it broken. Lambda: a run's outcome, the buffered sink's head and the streaming sink's state are one enum or union each.
  - Console: the bye reason and the restart handshake are enums instead of `u8` atomics; the client list is a growing list under a blocking lock (the fixed-size buffer is gone); the in-process console stores one `Exit` and the UI one `peer` union instead of `server_gone`, `gone_reason` and `restarting`; `anole console` is split into choosing a target, listing apps and the attach loop.
  - Trace: the `Exporter` is created, running or closed in one atomic value; `close` is idempotent and the debug-mode panics and the `dead` state are gone.
  - Testing: the in-memory response sink (`anole.testing`) has one phase (open, head sent, ended) instead of `head_seen` and `ended`.
  - OpenAPI: the comptime node builders live once in json.zig, and `document.build` is a sequence of named builders over one `members()` helper.
  - Logging and access log: **`access_log.Format` is `anole.log.Format`** (it gains `.auto`, which follows the process log format, and `null` keeps meaning the same), and **`access_log.format()` is gone: call `formatLine(arena, .{ .format = f }, ...)`**. The level gate and the format are typed atomics read through comptime tables.
  - Validate and config: one edit distance in `validate` serves both comptime and runtime callers; config's unknown-key hints use it.
- **Database connections from `acquire` and transaction and rows state, without lease counters** (S3 full-path batch). include/ and the C ABI are unchanged.
  - SQLite: the lease machinery is gone (**the `Conn.lease` field is removed**; `Tx` and `Rows` have one explicit state each). **A `Tx` or `Rows` must not be copied and ended through both copies**: ending the same value twice (`defer tx.deinit()` after `commit`, `rows.deinit()` twice) still does nothing, but the old guard that logged and ignored a second end through a copy is gone, with its log lines. The second `release()` of an acquired `Conn` is still ignored and logged.
  - **A `Conn` from `acquire` (SQLite, PostgreSQL, Redis) must be released before the arena of the request or `Ctx` given to `acquire` is reset or freed**: its checkout record lives there, shared by every copy of the `Conn`. The Redis watch's stream session now acquires with an arena it never resets.
  - PostgreSQL: `Rows` holds its connection as one owner union (its own connection or its transaction's) and one phase instead of `lease`, `tx` and `done`; `Conn` gains a `checkout` field.
  - Redis: a retired connection (broken, expired or left in a state that can't be reused) is freed at once instead of kept on a spare list until `deinit`; the `Conn.lease` field and the connections' lease counters are gone. A failed dial still gives its place back and wakes one waiter. Which commands taint a connection (MULTI, WATCH, SELECT, some CLIENT subcommands...) is two comptime string maps instead of an if-chain, same set.
  - JWKS keyring: `obtain` decides each step in one pure function over a declared table, same order and outcomes; **the `failures` and `retry_at` fields are now one `backoff` field** (`Backoff`).
  - Webhooks: `Verify.check`'s five presets share one secret-matching loop and one stale-timestamp check; what is accepted or refused, and the logged reasons, are byte for byte as before, now pinned by a table test of every preset against every fault.

### Fixed

- **A response whose headers fill `response.max_header_count` is answered** (#246), without the Content-Type that has no room, instead of dropping the HTTP/1.1 connection (logged as `Malformed request: TooManyHeaders`) or resetting the HTTP/2 or HTTP/3 stream. The 500 for a handler that tries to add one header past the limit is now sent too.
- **HTTP/1.x header values lose their trailing spaces and tabs** (#247, RFC 9110 5.5), in requests and in client responses: `X-Trim: spaced   ` reached the handler with its spaces, and `Content-Length: 5 ` read as no length. HTTP/2 and HTTP/3 already refuse or drop such values.
- **A detached response's task could be spawned into a connection group that was already joined** (#225): `Detached.attach` checked the connection under its lock, let go of the lock, and the caller spawned afterwards, so on `std.Io.Threaded` a teardown could join the group in between and the task outlived the connection. The spawn now happens under the connection's lock in both engines. HTTP/2 refuses an attach once its tasks are over; HTTP/3 never needs to, because its teardown aborts every still-detached response before it joins the group.
- **Stopping a PostgreSQL watch no longer writes Terminate into a socket another task is writing to** (#221): the watch hub stops a connection with the pg.zig fork's new `Listener.interrupt` (a shutdown without Terminate), so a LISTEN, UNLISTEN or ping in flight can't be interleaved with it or blocked behind it. A listener says goodbye on close only if it was never interrupted.
- **A drain started by the server (a signal, the console, a hand-off, a failing listener) now reaches the C ABI's own areas** (#220): it went only as far as the DRAINING record, so jobs, Kafka groups, webhooks, S3 and SMTP kept running and cut requests were reported as ABORT_CLIENT. Every drain now goes through one `beginDrain`, as `anole_server_drain` does.
- **The HTTP/2 engine no longer swallows a cancel after a failed write**: shutting the socket after a failed or canceled write (`writeFailed`, `shutDrained`, `lingeringClose`) waited cancelably with a cancel already delivered, and a still-pending one was dropped by `catch {}` and left the socket open. They and the parked HTTP/1.x close use one uncancelable `Connection.shutdownBoth`.
- **A watch whose stop task can't start at a drain is stopped** (S3 batch 5): `onDrain` used to leave it running when the spawn failed; it now moves to `stop_asked`, so readers and `listen` see it stopped, and `stop()` or `deinit()` finishes the teardown.
- **A watch fails even out of memory**: `fail()` gave up when it could not copy the error text; the text is now best effort and the watch moves to `failed` anyway.
- **A MongoDB change stream gives an exhausted cursor's session back at once**: a getMore reply with cursor id 0 used to keep the cursor and its session until `deinit`. The cursor is now closed after the getMore returns (not inside it, while the command still reads the collection name), with no killCursors for it.
- **Jobs `start()` after `stopWork` or a drain began is a no-op**: it used to start tasks into a group that was already canceled. A drain after a `stopWork` that never started returns at once.
- **A job run that was drained and lost reports LEASE_LOST (or ADMIN) in the C ABI**, as `settle` already treated it, instead of DRAIN.
- **An S3 upload canceled during CreateMultipartUpload frees the part it held** (S3 batch 6): the driver returned with the part it had taken from the queue, leaking its buffer and its `upload_memory` charge. A failed part is now recorded before it leaves the in-flight count, so a driver on another thread can't complete the upload without it.
- **`Upload.abort()` after a successful finish does nothing**: it sent a pointless AbortMultipartUpload (the upload id stayed set), and `finish()` afterwards gave `upload_over` instead of the result.
- **The in-process console no longer closes its socketpair end twice** when adopting the connection fails, and **the console counts its client cap and adds a client in one lock section**, so two connections at once can't both pass the cap.
- **NATS and Kafka `start()` after `drain()` is a no-op**: it half-started a closed client (NATS connected and began handlers on a canceled group; Kafka re-ran its setup on a drained client). A NATS drain that lands during `start` stops it before JetStream setup and handlers. A Kafka consumer's start after a stop is a no-op too, and a drain canceled while it waits for a consumer's members passes the cancel on instead of swallowing it.
- **`anole console` read an uninitialised kill request after a restart**: a hand-off or exec restart now waits for the successor (20 s) without killing and relaunching it.
- **The console's `/db` shows call rates and latencies per database, and `/conns` counts HTTP/1.x, WebSocket, WebTransport and gRPC connections** (#128): `/db` listed the databases without their numbers (still open in 0.6.1) and `/conns` had no HTTP/1.x or gRPC counts.
- **A connector whose late start fails is freed once**: Kafka, S3 and SMTP clients made after serving started freed themselves when their start failed but stayed registered, so deinit freed them a second time and a console `/db` read reached freed memory. A connector whose late start fails now stays registered (what its start handed out never dangles) and is freed with the server.
- **Connectors made after the server started got no metrics, tracer or `/readyz` check** (S3 batch 4): only Kafka, S3 and SMTP started late; a PostgreSQL, SQLite, MongoDB, Redis or NATS client, jobs, webhooks, SSE topics or a watch made after `run` began were never started. Every connector made late now starts in its constructor, and a start that fails is that call's error.
- **A gRPC call canceled while its channel dialled HTTP/3 kept going over HTTP/2**: the dial swallowed `error.Canceled`, put HTTP/3 on its retry penalty and fell back. The cancel now reaches the caller (`io.recancel()`), and a canceled dial is not counted as a failed one.
- **A gRPC channel whose HTTP/3 dial ran out of memory** (the connection was dialled but could not be recorded) left no retry penalty and changed its link state anyway; it is now a failed dial: the fresh connection is closed and HTTP/3 waits `retry_after`.
- **The startup error named no cause ("unknown") when the outbound client's breaker and retry metrics could not be set up** (S3 batch 4); it names the error now.
- **C ABI gRPC: calls transcoded from REST JSON are no longer counted as gRPC on the console's `/conns`**; only gRPC, gRPC-Web and Connect calls are.
- **PostgreSQL: a connection from `acquire()` released twice is given back once** (#160), as Redis and SQLite already did: the second `release()` (or one through a copy of the `Conn`) does nothing and is logged. It used to stop or roll back a session another request might hold and put the connection in the pool twice, so two later requests could share it.
- The C ABI test of a WebSocket handshake past its deadline no longer races (#234): it runs on one executor, so a barrier request orders the check after the handshake's record instead of waiting for a delivery that may never come.

### Tests

- An hq-interop round trip on aioquic's H0 ALPN, run by tests/h3/run.sh and CI; an HTTP/3 row for requests past the task cap (rejected unprocessed, stream credit returned); HTTP/2 rows for a response head too large to submit (whole, streamed, bare and on a tunnel: reset with INTERNAL_ERROR, the connection carries on).
- test-flags builds without WebSocket or HTTP/3 compile again: the C ABI slot-size test reads those slots only with their features.
- WebTransport interop CI (#243): the handshake case closes its session and the datagram case spaces its answers, so both pass; after a timed-out case the runner's `docker compose stop` works again (its empty.env got a value for every variable), so the next case no longer captures the old container's ports.
- QUIC interop CI (#244): the simulator waits for its packet captures before it exits, so the short cases (handshake, retry) keep both; the interop server sets no handshake deadline (the product's `handshake_timeout` default stays 10 s); the rebind checks pass when every new path has an answered PATH_CHALLENGE, not only its first. Known flakes left: quic-go with handshakeloss and handshakecorruption, documented in tests/interop/run.sh.

### Known issues

- The WebSocket over HTTP/1.1 relay holds about 8 MB more at 300 users than before S3 (+9%, about 27 KB per user; CPU flat; #276). WebSocket over HTTP/2 and HTTP/3 and WebTransport are flat.
- WebTransport works with flupke in the interop runner but not yet with browsers (#262); the WebTransport datagram case is intermittent (#265).
- quic-go's handshakeloss and handshakecorruption interop cases are flaky (tests/interop/run.sh).

## 0.6.1 (2026-11-22)

The end of S2 and the first step of S3: zio stream writes gather more slices per send, PostgreSQL one-off queries take one round trip, io_uring's fallback names its cause, and the SAFETY regime is gone on the way to 1.0.0-rc. libanole is now a release asset for the bindings.

### Highlights

On my box (i7-14700F), against 0.6.0. Instructions per request are fixed-count on 1 executor; req/s, CPU and RSS are a rested A/B on 5 executors, one pass.

| Cell | 0.6.0 | 0.6.1 |
|---|---|---|
| h2c json `/json/50`: kernel instructions per request | 19,987 | 6,586 (−67%) |
| h2c json `/json/50`: sendmsg per request | 0.656 | 0.096 |
| json-h2c, 4096 connections, 120 s: req/s | 230.1k | 259.1k (+12.6%) |
| json-h2c, 4096 connections: CPU per request | 6.90 µs | 5.94 µs (−13.9%) |
| json-h2c, 4096 connections: RSS | 2466 MB | 2192 MB |

Everything else (static-h2, unary gRPC, h2c baseline, HTTP/1.1, HTTP/3, the WebSocket relay) is flat within one-pass noise. The S3 step-1 changes keep user-space instructions per request within ±0.2% on HTTP/1.1, h2c, unary gRPC and HTTP/3. Results: bench/results/20261122-s2-finish-ab, 20261122-s3-step1-gate.

### Changed

- **zio stream writes gather up to 64 iovecs (was 8)** when the caller passes 8 or more slices. This is the h2c gain above: an HTTP/2 flush round of up to 64 slices takes one sendmsg instead of up to eight (one sendmsg per 10 responses instead of per 1.5). Small responses already fit one send and don't change; TLS output was already sealed into one buffer.
- **PostgreSQL calls that skip the statement cache take one round trip after their first run** (#132; `describe_cache_size`, default 64; `databases[].postgres.describe_cache_size` in the C ABI): `.prepare = false` calls and `statement_cache_size = 0` used to take two. A connection now remembers the parameter and column types of such a statement and sends Parse, Bind, Describe, Execute and Sync in one write; nothing stays prepared on the server (pgx's `QueryExecModeCacheDescribe`). Also fixed: a cached statement that returns no columns reported 32 columns. 0 turns it off.
- **The startup line names the real reason io_uring is off** (#134; the error zio kept from the ring's setup) instead of guessing from the kernel version; only an EPERM without `kernel.io_uring_disabled` is still "likely a seccomp profile". New `io_engine` option (`.auto` or `.io_uring`, also `"io_engine"` in the C ABI config): `.io_uring` refuses to start on epoll, naming the cause.
- The rate-limit middleware resolves its policy once at init instead of per request (#204).
- gRPC routes transcoded from JSON for Zig services honour `no_wait`; a route shared by several bindings is `no_wait` only if every binding is (#50).
- QUIC `SSL`s (server and client) shed their handshake configuration after the handshake, as the TLS listeners already did (#50).
- WebSocket over HTTP/2 and HTTP/3 sizes its message buffer once from the length the frames declare, instead of growing it piece by piece (A2-7).
- Pins: zio `anole-diag` d7380db (was 3c863fc), pg.zig `anole` 06ccba1 (was 4abc2ca).

### Fixed

- **HTTP/2: a send from a task on another executor swallowed a cancel** (#236): the engine's cross-executor hop caught `error.Canceled` and turned it into a write failure, so the sender's next cancelable call didn't see it. It now re-raises the cancel (`io.recancel()`).
- **A plain GET to a `wsCallbacks` route crashed under `anole.testing`** (#237): it read the connection before checking for an upgrade. The upgrade check now runs first and the route answers 426, as it already did over a socket.
- **libanole failed to link against glibc older than 2.25**: the ngtcp2 build defined `HAVE_EXPLICIT_BZERO` on every Linux target, leaving `__explicit_bzero_chk` undefined. It is now set only for glibc >= 2.25 and musl; older glibc uses ngtcp2's own fallback.
- Console (part of #128): the `/routes` `cached` flag is filled from the route's middleware chain (it was always false), and Redis, MongoDB, NATS and Kafka report a `consoleInfo` for `/db`. The `/db` call rates and latencies are still open.

### Removed

- SAFETY.md and its rule regime, the safety lint (`zig build lint` and the CI `lint` job), the Debug safety checks (ranked lock wrappers, owner and teardown state checks, arena poisoning, allocation checks) with `zig build safety-test`, and qsbr. Release builds behave as before. The test infrastructure stays and moved to `src/testing` (the test runner, the never-reuse allocator, the `debug_cancel` swallowed-cancel check, the hang and crash probes); `allocUninit` and the spin lock are in `src/mem.zig`.
- **`zig build lint` and `zig build safety-test` no longer exist**; scripts that call them need to drop them.

### Added

- **`zig build capi-dist`**: `libanole-<arch>-<os>.a`, `anole.h`, `anole.abi.json`, `anole.schema.json` and `SHA256SUMS-libanole` for x86_64 and aarch64 `linux-gnu.2.17` and x86_64 and aarch64 macOS, stripped ReleaseSafe, into `zig-out/capi-dist`. The stripped libanole.a is about 24 MB (19 MB with `-Dprofile=web`) and exports only the `anole_*` symbols. These ship as release assets from this release on, next to the `anole` CLI binaries. New `-Dstrip` option for `zig build capi`.

### Known issues

- The QUIC and WebTransport interop CI jobs are red, on 0.6.0's code too (#244, #243).
- HTTP/3 still costs 2.4x h2c's CPU per request (h3 1.62 against h2c 0.68 µs at one connection, 64 streams).

## 0.6.0 (2026-11-16)

The HTTP/2 takeover: the HTTP/2 server and client now run on Anole's own protocol core instead of nghttp2 (milestones M3 to M6). With it come the M4 performance work, a request arena without atomics, and the first green Windows CI job.

### Performance

On my box (i7-14700F), instructions per request, 1 executor, fixed count; the rested A/B used 5 executors. The load generator caps most HTTP/2 cells at about 300k req/s on this box, so CPU per request is the signal there.

| Cell | 0.5.4 (nghttp2) | 0.6.0 |
|---|---|---|
| h2c baseline: instructions per request | 16,535 | 11,924 (−28%) |
| Unary gRPC (h2c): instructions per request | 28,872 | 20,849 (−28%) |
| h2 TLS json: instructions per request | M3's engine 151,390, which was 4.8% above nghttp2 | 136,033 (−10% against M3, about −6% against nghttp2); TLS records per request 5.9 → 0.6 |
| gRPC client, per call | 31,400 | 22,248 (−29%) |
| HTTP/1.1 `/json/50`: instructions per request | 116,691 | 116,437 (no change) |

Against the last HttpArena entry (v0.5.0), on the box: static-h2 +33% req/s with RSS about halved; CPU per request −16 to −49% across the h2, h2c, json-h2c and gRPC cells. Results: bench/results/20261113-h2-m3-gate, 20261114-h2-m4-ab, 20261114-h2-arena-vs-050.

### Changed

- **The HTTP/2 server runs on Anole's own engine** (src/http/core/h2/server.zig; M3): one reader task per connection, no writer task, output under a flush token, per-stream back-pressure, timeouts on the per-executor sweep, the two-phase GOAWAY drain, and idle connections giving back their buffers (#97). Behaviour that differs from nghttp2 on purpose is listed in src/http/core/h2/INTENTIONAL.md. h2spec passes 147/147 on h2c and TLS.
- **The HTTP/2 client runs on the same core** (M5). `anole.h2.ClientConnection` and the gRPC client keep their API.
- **HPACK field memo, gathered TLS records, window batching and burst pools** (M4): response header fields are encoded once per thread and reused (never secrets); TLS output is packed into records of 16 KiB minus 128 bytes; a burst of up to `max_concurrent_streams` responses no longer allocates on a warm connection.
- **Smaller HTTP/2 streams** (#179 groundwork): a stream's first arena node is 2 KiB, and request header tables start at 8 entries and grow.
- **`max_tasks` counts an HTTP/2 connection as two tasks** (reader and its flusher), as before; a parked connection counts none.

### Performance

- **Request arenas without atomics** (#171): the request, HTTP/2 stream
  and HTTP/3 stream arenas are Zig 0.17's arena minus its lock-free
  machinery (src/http/core/arena.zig), which cost about 9% of an HTTP/2
  request's CPU. `req.arena` was always documented as not thread-safe;
  that is unchanged, but Debug builds now panic when two tasks allocate
  from it at once, where the old arena hid it.

### Removed

- **nghttp2** (HTTP/2 takeover, M6): the HTTP/2 server and client run on
  Anole's own protocol core, and `-Dhttp2` pulls in no C code (the fork,
  its build file, the `nghttp2` entry in build.zig.zon and the sfparse
  duplicate check are gone). The rules still come from nghttp2 1.70.0,
  translated to Zig (LICENSE.nghttp2 and THIRD_PARTY_NOTICES stay).
  `anole.h2.version()` now returns "anole-h2" instead of "nghttp2/1.70.0".
  The tests that ran against a live nghttp2 now replay what it answered
  (src/http/core/h2/testdata/vectors) and use Anole's own HTTP/2 client
  where they needed a peer. The test-only `test_h2_engine` switch went with
  the old engine; no user-facing option disappears.

### Windows

- The Windows CI job is green for the first time: a test that depended on a 100 ms poll was rewritten, #229's flood test stays under the linger limit, and the test runners no longer print thousands of NTSTATUS disconnect traces. Windows stays a development target, not a supported one.

### Fixed

- **HTTP/2: a request body could stall.** A window raised by a handler's read was queued but not sent until the next write, so a client that had spent its stream window waited for an update that never left (a deadlock; found on CI).
- **HTTP/2: the lingering close sent no FIN** on std.Io.Threaded, where its timer can't bound the reads.
- **Idle park: a deadline ended by the sweep in the same pass as the park delay** left a cancel unclaimed, which later read as the server stopping.
- **HTTP/2 detached and parked responses, tunnels, gRPC** on the new engine: a file body over an extended CONNECT, a connection error waking a handler onto a borrowed block, grpc-go's closing GOAWAY, unknown frame types in a burst, and the peer's GOAWAY now ending the connection once no stream is open.
- WebSocket permessage-deflate over HTTP/2 and HTTP/3 keeps its buffers out
  of the stream's arena: tasks on other executors (`Rooms`) compress what
  they send, which the non-atomic arena does not allow.

## 0.5.4 (2026-11-12)

S2 tier 3 without the HTTP/2 engine: zio's upstream merged, HTTP/1.x deadlines on a once-a-second sweep, per-executor byte budgets and a task cap, direct UDP batches on io_uring; two batches of bug fixes; and the HTTP/2 takeover's protocol core (M1 and M2, added but not used yet).

### Performance

On my box (i7-14700F), against main before tier 3 (0.5.3 plus the first fix batch), one interleaved pass:

| Cell | Before | 0.5.4 |
|---|---|---|
| HTTP/1.1 `/json`, 1 executor: instructions per request | 8,025 | 7,750 (−3.4%) |
| Async handler (`/delay/10`, 1k connections): instructions per request | 9,370 | 9,083 (−3.1%) |
| json, 4096 connections: CPU per request | 12.44 µs | 12.17 µs (−2.1%) |
| json-tls: CPU per request | 15.81 µs | 15.42 µs (−2.4%) |
| json-h3: p99 | 77.9 ms | 62.3 ms (+1.5% req/s) |
| json-h2c: RSS | 989 MB | 948 MB (+1.5% req/s) |
| UDP echo on io_uring: syscalls per batch of 32 | 4.0 | 2.1 (−6% instructions per datagram) |

json-comp, WebSocket echo and TCP echo are within ±1%; HTTP/1.1 RSS is unchanged (45 MB at 4096 connections), and 16,384 connections waiting 10 s in a handler are all answered.

### Added

- **Per-executor buffer budget and task cap** (#131, #48):
  `limits.buffer_budget` bounds the bytes request bodies collected whole
  and WebSocket messages being reassembled hold per executor (default a
  quarter of memory over the executors). A body with a `Content-Length`
  past it gets 503 with `Retry-After` before any of it is read (and before
  `100 Continue`); one of unknown length gets it partway; a WebSocket
  message is closed 1013. `limits.max_tasks` caps request tasks per
  executor below `vm.max_map_count` (Linux): accepts wait a quarter below
  it, streams get REFUSED_STREAM / H3_REQUEST_REJECTED at it. `blocking.max_waiting` (Zig,
  opt-in) fails a caller past the bound at once with
  `error.ServiceUnavailable`. Both budgets are on the startup log and on
  `/metrics` (`anole_requests_shed_total`,
  `anole_buffer_budget_held_bytes`). Breaking: `auth.password.verify`
  returns `error{ServiceUnavailable}!bool`.
- **HTTP/3 handshake timeout** (#35): `http3.handshake_timeout` (JSON
  and C ABI: `handshake_timeout_ms`), 10 s by default. The server closes
  a QUIC connection whose handshake is not done in time, and drops the
  0-RTT requests held on it. Before, a client that replayed a 0-RTT
  flight and never finished the handshake held its requests and buffers
  until the idle timeout.
- **`listeners[].tcp.close_on_drain`** (#166, default true): see
  Changed. Set it to false to keep a C ABI listener's raw TCP
  connections open through the drain.
- **I/O engine visibility** (#134): a startup line names the engine the
  runtime runs on (io_uring, epoll, kqueue, ...), and when io_uring fell
  back to epoll, the likely cause. `/config` has a `# runtime` block
  with `io_engine`, and `/metrics` has the gauge `anole_io_engine`
  (labelled `engine`, 1 for the active one).
- **Rate-limit `Options.scope`** (#183): `ratelimit.Middleware.Options`
  takes an optional `scope`. Each `Middleware.init` gets its own scope
  by itself; set `.scope` when several processes share a
  `RedisLimiter` and do not create their middlewares in the same order.
  Two middlewares given the same scope share buckets on purpose. A
  custom `Limiter` must key its buckets on `policy.scope`.

### Changed

- **HTTP/1.x deadlines are swept once a second** (K10, #175): the
  request-head, request, keep-alive, TLS-handshake, PROXY-header and
  stream-write deadlines are now a timestamp on the connection that each
  executor checks every second, instead of a timer armed and cleared per
  step. They can fire up to about 1 s late (docs/server.md lists which
  deadlines stay exact: handler deadlines, `Deadline.run`, HTTP/2, HTTP/3).
  A request head's deadline counts from its first byte and never moves
  later; bytes a slow reader accepts never extend a write deadline. About
  3% fewer instructions per request on HTTP/1.1 `/json` (about 10% on a
  bare hello server), and 3% on a handler that waits.
- **zio** is pinned at xuckless/zio 3c863fc: upstream lalinsky/zio main
  (299a618) merged in, with its fixes for task and group-task
  use-after-free races, a socket operation completing twice, and lost
  cancels; on io_uring a full UDP batch is followed by a direct receive and
  batches are sent directly (#106).
- **TCP_NODELAY on listeners Anole opens or inherits** (dual-stack and
  systemd-activated sockets): zio now sets it on the listener instead of on
  each accepted connection, so Anole sets it on the sockets it opens itself.
- **HTTP/3 idle block pool** (#78): an idle HTTP/3 endpoint keeps at
  least 32 free 4 KiB blocks, and as many as its pooled streams still
  hold (up to 64, 256 KiB), instead of a floor of 256 (1 MiB); under
  load the pool still keeps the last 2 s window's peak, and the rest goes
  back to malloc. This lowers malloc in-use (about 0.5 MB per endpoint
  after an `h2load --h3` burst), not settled RSS: glibc keeps the freed
  chunks resident until a `malloc_trim`. An idle endpoint whose free
  blocks are already down to that no longer wakes every 2 s to trim.
- **C ABI raw TCP connections close at drain start** (#166): C ABI raw
  TCP listeners now close their connections at drain start, as callback
  handlers have since #107: what the consumer queued goes out, this side
  ends, and `ANOLE_EV_NET_CLOSE` follows with `ANOLE_NET_CLOSED_DRAIN`
  (in no set order with `ANOLE_EV_DRAINING`); a write after that answers
  `ANOLE_E_INVALID` ("Ended"), and a connection the consumer already
  closed or reset keeps its own reason. The new
  `listeners[].tcp.close_on_drain` (default true) set to false keeps the
  old behaviour. Known gaps: #199, #200.
- **Rate-limit keys** (#183): the Redis key is now
  `anole:rl:<scope>:<key>`, so buckets start over at the upgrade, and a
  mixed-version rollout can briefly allow about twice the limit.
  `max_entries` counts buckets, per policy and key.
- **HTTP/3 client** (#39): a request without a body that the server
  answers 425 Too Early is sent again once, after the handshake. A
  request with a body, one with its own `Early-Data` header, or a
  second 425 reaches the caller as before. A resend that the server's
  GOAWAY or the connection's close overtakes ends as "unprocessed", so
  a gRPC call may retry it elsewhere.
- **`-Dtest-filter`** (#167) also filters the HTTP core's tests.
- **SSE topics and WebSocket rooms** (#219): leaving a topic or room no
  longer searches its member list (each membership keeps its position),
  so many subscribers leaving at once no longer hold the hub's lock for
  a time that grows with the square of their number.
- **Docs, net (raw TCP)**: docs/net.md and docs/c-abi.md said a raw TCP
  connection that had parked (`timeouts.idle_park`) was closed at drain
  start whatever the listener asked, its queue dropped (#200). It is not:
  raw connections count for the drain while parked, the park shelf stops
  only after the drain's wait, and a parked connection gets the
  listener's drain handling (`drain`, `close_on_drain: false`, or the
  default close after its queue) like any other. Tests now cover it.
- **Docs**: `anole.h` and `c-abi.md` say who writes Content-Length,
  that WRITABLE is edge-triggered, that `:authority` arrives as `host`,
  and that WRITABLE ends a wait on a finished WebTransport stream only
  (#189).

### Fixed

- **C ABI**: `ANOLE_EV_DRAINING` was posted only when the drain came
  from `anole_server_drain`; a drain the console started, a signal (with
  `ANOLE_SERVER_SIGNALS`), a restart's hand-off or a failing listener
  posted none (#201). It is now posted when the server's drain starts,
  whatever started it, once per consumer; after `anole_server_drain` it
  is in the queue when the call returns, before anything the drain of
  jobs, Kafka or webhooks posts.
- **HTTP/3**: a request whose `host` field named another authority
  than its `:authority` was served, with the `host` value as the host
  (#202). It is now refused with 400, as over HTTP/2 (RFC 9114 §4.3.1);
  the comparison ignores case, and a `host` alone is still the host.
- **net (raw TCP)**: a connection whose write side was already ended
  (`conn.end()`, `ANOLE_NET_F_END`) and whose peer then stayed silent was
  not closed by the drain or by a later graceful close until the peer
  sent or ended, `idle_timeout`/`lifetime` or `timeouts.shutdown` (#199).
  The close now waits at most the 2 s linger for the peer, as any graceful
  close does. A graceful close that ends at its linger now reports reason
  `local` (before, a connection whose reading task had parked fell back
  to `drain`, `idle` or `lifetime`), and the end of input caused by the
  server's own shutdown (a reset, a failure, the linger) is no longer
  reported to a `half_open` handler as the peer's `end`
  (`ANOLE_EV_NET_END`).
- **watch (Redis Pub/Sub)**: a channel or pattern whose first watch
  started while the shared SUBSCRIBE connection was being opened was not
  subscribed until the connection was next lost (#216). The PostgreSQL
  and Redis Pub/Sub watches now share one hub, which subscribes such
  names (and unsubscribes names whose last watch left meanwhile) once
  the connection is open. The PostgreSQL hub, like the Redis one, now
  stops reconnecting once no watch is left, and starts again with the
  next.
- **watch (PostgreSQL, Redis Pub/Sub)**: a LISTEN/SUBSCRIBE or
  UNLISTEN/UNSUBSCRIBE sent as a watch started or stopped, or the
  PostgreSQL keep-alive's ping, could write to the shared connection
  after the hub's reader had freed it on a reconnect (#198). The reader
  now waits for the send in flight and the keep-alive before it frees
  the connection.
- **watch (PostgreSQL, Redis Pub/Sub)**: when a name's last watch left
  and a new watch of it started at about the same time, the
  UNLISTEN/UNSUBSCRIBE could be written after the new LISTEN/SUBSCRIBE,
  leaving the name unsubscribed while watched until the next reconnect.
  The verbs for a name are now written in the order they were decided.
  A Redis hub that opens its connection after the names changed sends
  every SUBSCRIBE and PSUBSCRIBE before any UNSUBSCRIBE: an UNSUBSCRIBE
  that left it subscribed to nothing for a moment ended the connection,
  and the watches saw a reconnect and a gap.
- **SSE**: a subscriber whose end task could not be started after a
  failed write or after its end went out (HTTP/1.1, where the peer's
  leaving is not reported then) was never ended: it and its connection
  stayed until the server stopped. The hub's periodic tick now starts any end
  that is due and not running.
- **SSE**: `Subscriber.close()` on a subscriber whose write had just
  failed queued an end and claimed a sender for the dead stream (#211).
  In the fallback (S3) nothing ran that sender, so ending the subscriber
  waited for it forever; otherwise `on_close` could report `closed`
  instead of `client_gone`. `close()` now does nothing once a write failed.
- **SSE**: a subscriber whose peer leaves while it is being opened (the
  head going out over HTTP/2 or HTTP/3, or `on_open` waiting) is no
  longer written after its end: its end now starts only once the open
  is done. `on_close`'s reason is read under the hub's lock.
- **watch**: `gapAll` could use a watch after free when a stop took it
  out concurrently; each watch now gets its gap under the hub's lock
  (#165).
- **kafka**: consumers made before the server started never recorded
  their metrics; they now read the producer's telemetry at use (#168).
- **kafka**: `Producer.flush` waited for other tasks' later appends and
  could run into its timeout; it now waits only for the records
  appended before it (#156).
- **SQLite**: a write on the client from the task that holds the writer
  (its own `Tx`, `iterate` or `acquire`) failed after waiting for itself
  until the timeout; it now fails at once with "this task already holds
  the writer" (#160).
- **HTTP client**: `ClientResponse.body()` sizes its buffer from the
  response's Content-Length, capped at 16 KiB, instead of growing from
  empty (#177).
- **Rate limit**: two policies on one limiter shared buckets for the
  same key, so a strict login limit could be refilled by an app-wide
  one; each now counts in buckets of its own (#183).
- **gRPC transcoding**: a trailing `**` in a template matches zero
  segments too, and the route for its prefix never outranks an exact
  route there (#45).
- **console**: `/config` shows the listeners that `listen` and
  `listenTls` set, not the ones at init (#96).
- **gRPC client, NATS URLs**: a `%` followed by a sign and a hex digit
  (`%+f`) was decoded as a byte instead of staying text; both now share
  the core's percent-decoder, which accepts hex digits only (#217).

## 0.5.3 (2026-11-05)

### Added

- **HTTP/3 send-memory bound** (#172), on by default: a listener counts
  the send buffers all its connections hold against
  `http3.send_memory` (a quarter of the cgroup's `memory.max`, else of
  RAM, at least 64 MiB). Past it, as Linux's `tcp_mem` pressure, every
  stream's cap drops to 64 KiB, a WebTransport connection queues 16
  datagrams, and new connections are refused with CONNECTION_REFUSED
  until usage is under 7/8 of it. Before, nothing bounded the total
  across connections. Metrics `anole_h3_send_memory_bytes`,
  `anole_h3_send_pressure`, `anole_h3_send_pressure_entries_total` and
  `anole_h3_connections_refused_total{reason="memory"}`; the key is in the
  JSON config and the C ABI too. See docs/server.md "Response buffering".
- **WebTransport datagrams without copies** (A2-1b, A2-1c):
  `session.nextDatagram()` waits for the next datagram and returns the
  received buffer itself; `takeDatagram`/`freeDatagram` (public again)
  do the same without waiting; `sendDatagramOwned`/`trySendDatagramOwned`
  move a buffer from `session.allocator()` into the connection's queue.
  A forward between sessions of one server costs no allocation or copy.
  See docs/webtransport.md "Datagrams".

### Changed

- WebTransport: a sent datagram no longer gets a copy with its quarter
  stream ID in front (ngtcp2 takes the ID as its own vec), so
  `sendDatagram` costs one allocation and one copy, and a C ABI datagram
  one of each instead of two. `Session.Driver.takeDatagram`,
  `freeDatagram` and `trySendDatagram` are gone: the first two are on
  `Session`, the third is `trySendDatagramOwned`.

### Fixed

- C ABI: a WebTransport session's datagram queue no longer allocates or
  frees under its spin lock, and no longer leaks datagrams when putting
  back the ones the connection could not take; its capacity
  (`datagram_queue`, now at most 4096) is set when the session opens.
- Under saturation, a connection whose response went out at once no
  longer waits a whole extra pass of the run queue for its next request
  (#184): zio's no-park yield is charged to the running task only past a
  spent tick, after 16 more operations without a park (Tokio's per-task
  budget, Netty's count), not to whichever task the tick ends in.
  On the box, json-comp at 4096 connections: p99 49.4 to 29.3 ms with
  3.8% more requests per second; echo-ws at 16,384 connections: p99 34.1
  to 20.2 ms.

### Performance

- WebSocket: the message arena is reset only after a receive that
  allocated from it, so a relayed message that borrowed the read buffer
  skips it (0.11-0.15 us per message, about 2% of relay CPU).
- WebTransport: datagram sends and credit wake-ups are cheaper: a
  datagram that goes out wakes waiting sessions only when a sender found
  the queue full, and stream credit wakes only the sessions that waited
  for that direction (A2-5). On the box, 8-12% fewer cycles per echoed
  datagram.


## 0.5.2 (2026-11-04)

### Added

- **WebSocket admission gate** (#129), on by default: each executor's
  utilization is measured over 1 s windows. While any executor stays at
  0.85 or more, the server holds its number of open WebSockets: closes
  readmit, so reconnecting clients still fit. An upgrade past that, or past
  the new optional cap `limits.max_websockets`, gets 503 with a 5-15 s
  `Retry-After` before the 101. Settings under `admission`; metrics
  `anole_executor_utilization_permille`, `anole_executor_hot`,
  `anole_websockets_admitted`, `anole_websockets_limit` and
  `anole_ws_upgrades_refused_total`; in the JSON config and the C ABI too.
  See docs/server.md "Overload". On the box, a video-call relay ramped past
  its knee froze at 830-840 users with relayed messages flat, and the
  board's WebSocket cells saw no refusals.

### Changed

- A WebSocket message over HTTP/1.1 that arrives in one frame small
  enough for the connection's read buffer is no longer copied: `msg.data`
  is a slice of the read buffer, unmasked in place (a piece of a
  fragmented message is copied once, into the whole message). It is valid
  until the next `receive`, as documented before, but a slice kept past it
  now changes under you; Debug builds fill it with 0xDD at the next
  receive. Copy what must outlive the call or go to another task.

### Performance

- TLS: a response's last record goes out from BoringSSL's own buffer
  instead of being copied into Anole's queue, and Anole's queue buffers
  are taken outside the per-connection TLS lock (#178). json over TLS
  costs 16.9% less CPU per request (+20% req/s).
- `res.json` writes numbers, booleans, null, enum names and errors
  directly, not through a std.json Stringify per value (same bytes):
  -12% instructions per request on HttpArena's /json/50.
- A buffered response body past its first 512 B moves into a pooled
  16 KiB write buffer with room for the head in front, so head and body
  leave in one write without a gather copy (memory high-water down 2-16%
  in a write-then-wait test).
- Response heads: the common status lines, the Date line and the
  Content-Length with the end of the head are one write each (-226
  instructions per request in sending the head; same bytes).
- WebSocket payloads, read blocks and TLS buffer misses skip the
  ReleaseSafe 0xAA fill of fresh memory (every byte is written before
  it is read; Debug and test builds still fill with 0xDD).
- zio: a send the socket takes at once completes without parking the
  task (`fast_send`), and such a completion still yields once the
  executor's tick is spent.
- Together, on the box against 0.5.1: CPU per relayed video-call message
  -14%, WebSocket echo +12-18% frames/s at 4-16 KiB, json-comp +13%,
  json +13%, memory high-water lower on every cell measured.

### Known

- At saturation the p99 latency is wider while throughput and the median
  improve (json-comp 37.6 to 50.5 ms, p50 28.9 to 20.3 ms; WebSocket
  echo 16 KiB 22.8 to 34.2 ms), likely from `fast_send`. Below
  saturation the tail is better (p99.9 1.99 to 0.15 ms at 500k req/s).
  Tracked in #184.

## 0.5.1 (2026-11-04)

### Changed

- `res.json` writes every type through one writer with std.json's
  default options (and `jsonWith` with only `emit_null_optional_fields`
  changed), not only types with renamed fields: keys are encoded at
  compile time and each string is escaped and checked for UTF-8 in one
  pass, so a body costs about half the instructions it did (120k vs 265k
  for HttpArena's /json/50 in a micro-benchmark). The bytes are
  std.json's, except that a string that is not UTF-8 now has U+FFFD for
  each bad byte; std.json wrote it as an array of byte values. Other
  `jsonWith` options still go to std.json itself and keep its arrays, as
  do types with their own `jsonStringify` (`std.json.Value`) and byte
  vectors.

### Performance

- `req.body()` (and Connect unary, grpc-web-text and JSON transcoding)
  sizes its buffer from an identity-coded `Content-Length`: up to 16 KiB
  up front, then growing toward the declared length only as bytes arrive.
  A 16 KiB POST no longer maps and unmaps memory per request (1.0 to
  0.0001 mmap per request; 16 KiB echo +94% on the box).
- The router keeps path segments on the stack (up to 16) instead of two
  arena arrays per dynamic lookup, and a 405 builds its `Allow` header
  without splitting the path again. A 405's `Allow` no longer lists a
  method whose own request would be refused with 400 (more parameters
  than `max_param_count`).
- TLS: a queued record starts in a pooled 2 KiB buffer (256 per
  executor) instead of a 16.9 KB block, so a small write in flight pins
  2 KiB.
- WebSocket rooms: a broadcast to more than 64 members allocates nothing
  when every member is already running.
- WebTransport: datagram and pending-stream queues are deques; a pop no
  longer shifts the queue under the connection lock.

## 0.5.0 (2026-11-01)

### Changed

- HTTP/3 lets a client open 256 requests at once per connection, up from
  100 (`http3.max_streams_bidi`). A stream's credit comes back only once
  the client has acknowledged its end, so at 64 requests in flight the old
  window could stall a client for an ACK each round. Session tickets from
  0.4.x resume without 0-RTT once, since the limit is part of their
  context (#100).

- HTTP/3 packets are no longer padded to the path MTU. A small answer went
  out as a ~1,250-byte packet that both sides had to encrypt and decrypt;
  ngtcp2 still pads what RFC 9000 requires (Initials, path validation,
  MTU probes) (#100).

- HTTP/3 sockets ask for 4 MiB receive and send buffers (the system caps
  them: on Linux `net.core.rmem_max`/`wmem_max`). The server logs what it
  got once at startup, and `/metrics` shows it as
  `anole_h3_socket_rcvbuf_bytes`/`anole_h3_socket_sndbuf_bytes` (#100).

- HTTP/3 no longer offers clients a QPACK dynamic table for their request
  headers (capacity 0, no blocked streams): requests arrive as literals
  and static-table references, and connections keep no decoder table.
  Session tickets from before resume without 0-RTT once (#100).

- HTTP/3 acknowledges a client's packets within 5 ms at most
  (`max_ack_delay`), down from 25 ms, so a request whose answer waits
  does not hold the client's stream open for a delayed ACK (#100).

- HTTP/3 acknowledges every ack-eliciting packet in the next packet it
  writes (`ack_thresh` 1, ngtcp2's default is 2), so a request's ACK
  leaves with its answer (#100).

- HTTP/3 connections write up to 48 packets (~56 KiB) per GSO send when
  pacing allows, up from 10, and each HTTP/3 endpoint's outbox holds
  256 KiB; raw `anole.net` UDP sockets keep their 128 KiB outboxes (#100).

- Static files and `Response.sendFile` no longer follow a symlink out of
  their directory: `StaticOptions.resolve_beneath` and
  `SendFileOptions.resolve_beneath` are on by default, so a path that
  resolves outside (a link, an index file or a precompressed copy that
  points out) is a 404. Links that stay inside still work; use relative
  ones, because where the OS confines the open (Linux 5.6+, macOS 26+) an
  absolute link is refused even when it points inside, while on Windows,
  macOS 15.x and Linux without `openat2` the server opens the file and
  checks its real path, which serves such a link. Layouts such as
  Capistrano's `public/system -> ../../shared/system` now answer 404:
  serve the target as its own static directory, or set
  `.resolve_beneath = false` for the old behaviour. The tier is picked once
  at startup and logged. Linux without `openat2` (kernels before 5.6, some
  sandboxes) uses the real-path check, which costs a second blocking-pool
  hop per static open; `.resolve_beneath = false` restores the old speed. A
  Linux system with neither `openat2` nor `/proc` refuses to start with a
  message naming `.resolve_beneath = false`. The real path of each static
  directory is read at startup where the server checks real paths (Windows,
  macOS 15, Linux without `openat2`), so renaming a directory while serving
  answers 404 there; with kernel confinement the open directory keeps
  serving (#133).
- C ABI 0.11: `routes[].static` takes `resolve_beneath` (default `true`; the
  default changes what the bindings' static routes serve, as above). A
  binding built for 0.11 that sends the key to a 0.10 library has its
  configuration refused, as the exact version check says before 1.0 (#133).

- Response compression is cheaper per response (#101). A client that
  offers `gzip` and `br` at the same q-value (Safari, `gzip, br`) now gets
  gzip instead of Brotli; zstd still wins a tie, and q-values still decide
  first. Brotli's default quality for responses is 4 (was 5;
  `response.brotli_quality` and `res.brotli_quality` still set it; a body
  of 1 MiB or more keeps its 512 KiB hash table rather than a 4 MiB one,
  which the 64 KiB window could not use), zstd runs at level 1 (was 3) and
  zlib-ng's gzip at level 2 (was 6).
- Buffered gzip responses go through libdeflate at level 1, a new bundled
  dependency (MIT) behind `-Dlibdeflate`, on in the `web` and `full`
  profiles; zlib-ng still gzips streamed bodies and bodies over 1 MiB, and
  does all decompression (#101).
- Each executor keeps one zstd context and one gzip encoder for buffered
  bodies and reuses them, instead of making them for every response; they
  are freed when idle for a trim interval (#101).
- Allocations of 32-64 KiB for compressors come from the per-executor
  block cache instead of malloc, which with musl mapped and unmapped each
  one (#101).
- `application/json` responses (`res.json`, `anole.json`, `content_type =
  .json`, `.js.map` static files) no longer carry `; charset=UTF-8`: RFC
  8259 defines no charset parameter for JSON (#101).

- Pipelined HTTP/1.1 requests on `noWait` routes are answered in one write
  per read: a response waits in the connection's write buffer while the
  next request is already buffered, and the batch goes out before the
  connection could wait (more input to read, a handler that is not
  `noWait`, a body still to arrive) or when the 16 KiB buffer fills. A
  pipelined batch of 16 took 16 sends; now it takes one (one TLS record
  under TLS). Bodyless requests and requests whose handler reads its body
  batch; a request with a body its handler leaves unread still flushes
  before the body is thrown away. Single requests are unchanged. New
  `Response.flushOwed()` for a `noWait` handler that may still wait on
  HTTP/1.1; the C ABI's consumer routes and gRPC methods call it.

- HTTP/2: a request body's queue is sized to the body when its length is
  known (content-length, or the one DATA frame that carries END_STREAM,
  which gRPC clients send without a content-length), instead of a whole
  64 KiB window per stream: a small body comes from the stream's arena or
  malloc's slabs, a larger one from `block_cache`. A body that overflows
  its queue resets only its stream (RST_STREAM INTERNAL_ERROR) instead of
  the connection (#99).
- HTTP/2: a stream's body window is raised in steps (64 KiB, 256 KiB,
  1 MiB at the defaults) only when the body is longer than the window or
  of unknown length and the client has sent a whole window since the
  last step (however fast the handler reads), instead of to
  1 MiB on the handler's first read. A handler that reads before its DATA
  arrives (HEADERS and DATA in separate reads, as browsers, grpc-go and
  curl often send them) no longer takes a 1 MiB buffer for a small body
  (#99).
- HTTP/2: a connection keeps up to `min(max_concurrent_streams, 128)`
  spare streams (was 16), so a client with 100 streams in flight stops
  creating and freeing them; spares unused for a whole trim interval go,
  down to 16 (#99).
- HTTP/2: a reused stream's arena keeps one 8 KiB node, its header
  included (was 128 KiB), and a new one starts with that node; the response queue (32 KiB - 64) and body writer
  (16 KiB) come from malloc's slabs instead of the arena, so a streamed
  response maps no memory on musl (#99).
- `block_cache` keeps one free list per size class (64, 128, 256 and 512
  KiB, 1 and 2 MiB) with an O(1) take and give, serves everything past
  malloc's slabs (32 KiB), and is trimmed per class, keeping two blocks of
  each class up to 512 KiB. A block maps one page past its class, where
  `alloc` keeps its header, so a power-of-two allocation (Brotli's 512 KiB
  hash table at quality 4) fits its own class. A thread keeps up to 12 MiB
  (was 4 MiB), of which the 64 KiB class may hold 128 blocks (one HTTP/2
  burst of bodies of unknown length), the others 2 MiB each, so a full
  64 KiB class leaves 4 MiB for the compressors (#99).
- HTTP/2: a handler waiting for its request body waits on its stream's own
  signal, and only the writer waits on the connection's: a DATA frame or
  the body's end wakes only its stream's handler, and the writer is kicked
  once per read instead of once per frame, with no futex call when nobody
  sleeps. A handler asleep on its body is still woken by each chunk of a
  DATA frame as it is read, not only at the frame's end. `bridge.Signal` moved to the core (`dusty.Signal`), shared with
  HTTP/3 (#99).
- HTTP/2: after running a read's `no_wait` requests on the connection's
  reader, the reader writes their responses itself, in one write, instead
  of waking the writer task for them (the writer still takes output when it
  is writing, or when something is left over); kicks during that round no
  longer wake the writer, nor does a stream closing while output is taken.
  A failed inline write ends the connection as a failed write of the writer
  does: both directions shut, and the round is never written a second time
  (#99).
- HTTP/2: a connection's streams are kept in std's array hash map (a
  dense array, backward-shift deletion, no tombstones) with room for 16
  streams made when the connection starts (a linear scan, no hash index,
  until a connection runs more at once), instead of a hash map whose
  removals left tombstones to walk past (#99).
- gRPC: a unary call's response is collected in the call's arena and sent
  whole (HTTP/2 and HTTP/3: HEADERS, DATA and trailers in one round),
  instead of through a streaming body queue; a binary gRPC message is
  encoded behind room kept for its 5-byte frame prefix, so the body is
  never copied. `Call.addHeader` in a unary call now works until the call
  ends (#99).
- The per-executor connection and stream gauges (HTTP/1.x, HTTP/2,
  HTTP/3, WebSocket, WebTransport) keep each executor's counts on a cache
  line of their own, so executors opening and closing streams at once no
  longer write the same lines (#51, #99).
- HTTP/2: a connection counts once in the server's in-flight requests
  while any of its streams is open or a finished one's last frames are not
  flushed yet, instead of once per stream: two writes to that shared
  counter per burst of streams rather than two per stream. The drain still
  waits for every stream (#99).

### Added

- `/metrics` has HTTP/3 series per endpoint: packets, packets passed on
  between endpoints and dropped, datagrams and outbox sends, requests,
  requests served inline and open connections, plus `anole_h3_steering`
  (whether the kernel steers datagrams by connection ID). The server logs
  an info line when steering is attached (#100).

### Fixed

- HTTP/3: a response could hold at most 64 KiB unacknowledged, so a
  download moved 64 KiB per round trip whatever the path allowed (1.2 MB/s
  at 50 ms RTT, against 14-38 MB/s over HTTP/1.1). A response's buffer now
  counts only what is not yet sent: what is in flight (which the congestion
  window bounds) plus 64 KiB unsent, at most 3 MiB, within the connection's
  unchanged 4 MiB. A client that stops reading still leaves up to about
  100 KiB queued (what the stack already took, plus 64 KiB). Inline
  `no_wait` answers, whose writes pass the budget, go to tasks once it is
  full, so it holds but for one inline body.
  The HTTP/3 client's request bodies had the same 64 KiB ceiling and now
  follow the path the same way when `RequestOptions.send_buffer` is null.
  Message streams (extended CONNECT, and every gRPC, gRPC-Web and Connect
  streaming request, unary gRPC included) keep their fixed 1 MiB
  unacknowledged, so a large response there still moves at most 1 MiB per
  round trip (#151).

- The docs said Anole has no runtime Brotli encoder; it has one (`-Dbrotli`).

- An HTTP/3 connection's flush, which waits up to 1 ms for the requests a
  batch of packets started, no longer starts that wait over with every
  new batch: a client sending requests faster than they answered could
  keep its answers and ACKs back well past `max_ack_delay`. The wait now
  ends 1 ms after the first batch since the last flush (#100).

## 0.4.2 (2026-10-31)

### Changed

- The JWT, API key, RBAC, CSRF and rate-limit middlewares (and the C ABI's
  `rate_limit`) refuse a request by returning `error.Unauthorized`,
  `error.BadRequest`, `error.Forbidden` or `error.TooManyRequests` with
  their protocol headers set (`WWW-Authenticate`, `Retry-After`,
  `RateLimit-*`), instead of writing a plain-text body themselves. An app
  with an `error_handler` or `uncaughtError` now receives these errors; a
  middleware of its own that does work after `try next.call()` skips it on
  a refusal, as for any handler error. The CSRF body no longer says why
  (the reason is logged at `debug`) (#33).

### Fixed

- Auth, CSRF and rate-limit refusals ignored `ServerOptions.errors`: a JSON
  API answered `{"error":...}` for its own errors and plain text for the
  middleware's. They now follow the server's error format, and their 503
  and 500 answers (a key store or limiter that failed, a weak HMAC key) do
  too (#33).

- A connection the local stack aborted after its peer vanished
  (`ConnectionAborted`: ECONNABORTED, Windows' WSAECONNABORTED) counts as a
  departed peer: no "HTTP/2 write error" log line, `peerGone()` and a gRPC
  call's `cancelled()` are true, and `anole.net` reports a reset instead of a
  failure (#34).
- `Router.middlewares` assigned directly (instead of through `use()`) was
  kept as the caller's slice by every route registered after it, so a
  stack array or reused buffer was read after it changed or went out of
  scope. A route now keeps a copy in the router's arena. `use()` is the
  supported way to add global middleware; a list assigned after the last
  route is still read as is for 404/405 answers (#38).
- A typed handler returning `anole.WithStatus(.no_content, void)`,
  `anole.Created(void)` or `anole.Accepted(void)` did not compile
  (std.json cannot write `void`). It now sends the status (and `Location`)
  with no body (#142).
- C ABI gRPC: a call canceled while it waits for its answer ends as
  canceled (DEADLINE_EXCEEDED for its deadline) even if a request read
  error or the server stopping landed first; the cancel is no longer
  swallowed (#140).
- Windows: connecting a Unix-socket client (a `.unix` listener's clients, the
  gRPC `unix:` client, `anole console`) no longer goes through ConnectEx after
  binding the socket to the all-NUL name; it uses a plain connect, as .NET and
  Go do there. One such connect failed with `ConnectEx failed: .EFAULT` (#139).
  The fix is in Anole's zio fork.
- watch: a PostgreSQL or Redis watch is always taken out of the shared
  LISTEN/SUBSCRIBE connection when it stops, also when a drain could not
  start its stop task (or a test made a started watch fake). Freed while
  still listed, it was written to when that connection reconnected (#157).
- MongoDB: a retryable write that is a new client's first call is retried
  on a retryable error, as later ones are. It used to go without a session,
  so it was never retried (#143).
- MongoDB: sessions about to expire are dropped when given back, oldest
  first, so the session pool no longer keeps every session of a burst
  (#160).
- SQLite: a call through a copy of a `Tx` whose transaction ended (`exec`,
  `one`, `commit`...) fails with "the transaction is over"; it used to run
  on the writer, inside the next holder's transaction (#160).
- SQLite: a write whose caller is canceled after the write ran to its end
  answers its own result (the cancel stays pending), not Canceled: a
  committed INSERT or COMMIT is no longer reported as canceled, and a
  constraint failure is reported as that (#160). A statement the cancel
  interrupted still answers Canceled, including one run through
  `Conn.run` (zig-sqlite's `SQLiteInterrupt`).
- Kafka: a consumer group's leader counts the partitions of a topic whose
  metadata a stale leader dropped right after the refresh, instead of
  assigning none of them (#159).
- Kafka: a producer whose resolver could not allocate its work for a round
  tries again 250 ms later; records waiting for their leader were neither
  sent nor expired (#159, #162).
- HTTP/2: a graceful drain no longer waits until `timeouts.shutdown` for a
  stream that was answered while its client keeps the request side open (a
  client-streaming gRPC call answered early, say). At drain start such a
  stream is reset with RST_STREAM(NO_ERROR), and so is one answered during
  the drain (#141).
- net: a raw TCP listener whose handler has no `drain` callback no longer
  holds a stop until `timeouts.shutdown`. At drain start each connection is
  closed as `conn.close()` does (after a callback in progress): what is
  queued goes out, Anole ends its side, and the connection closes, with
  reason `.drain`, when the peer ends its side too or after 2 s. Task-form
  handlers and the C ABI's listeners are unchanged. See docs/net.md (#107).
- HTTP/2 client: a response read after its stream closed, or released with
  its body unread, now gives its bytes back to the connection's
  flow-control window. Before, each such response kept its size of the
  window, and a connection (the shared one of `h2c_hosts`, say) stopped
  receiving response bodies after 16 MiB of them, failing every request on
  it with `Timeout` (#149).
- A stop that reaches an accept loop while it logs (that it waits for a
  connection slot under `max_connections`, or that it could not start a
  connection's handler) no longer leaves the loop blocked in its next accept
  under `std.Io.Threaded` (#158).

## 0.4.1 (2026-10-30)

### Security

- Redis: when a pooled connection had broken before a call's request was
  sent and getting a new connection for the retry failed (Redis still down,
  a dial refused, a pool timeout, a cancel), the call gave the old
  connection back a second time and freed it twice: a crash, or heap
  corruption in ReleaseFast builds. Since 0.3.0. A call now gives back only
  a connection it holds.
- C ABI: on HTTP/2 and HTTP/3, a request whose answer call failed (out of
  memory, an SSE or WebSocket accept refused) while the client reset the
  stream was freed with the stream, yet `anole_s3_serve` and
  `anole_s3_put` still took it in `opts.req` and read it. They now answer
  `ANOLE_E_GONE` for it. Since 0.4.0.
- C ABI: an S3 transfer call (`anole_s3_upload_write`, `_upload_finish`,
  `anole_s3_read_more`, `anole_handle_release`) made while its transfer
  ended could act on the transfer opened next in the same slot: one
  upload's bytes could land in another's object. It now checks the
  transfer again under the slot's lock and answers `ANOLE_E_GONE` (a
  release: `ANOLE_OK`, as for any ended handle). Since 0.4.0.

### Added

- `anole.sse.Parser`: reads a server-sent event stream from any
  `*std.Io.Reader` (a response fetched with `.stream = true`), by the WHATWG
  rules: CRLF, LF and CR line ends, a leading BOM, comments, `id` and
  `retry`, lines of any length up to `Options.max_event_size` (16 MiB), and
  an event cut off by the end of the stream dropped. See docs/realtime.md.
- `anole.db.migrate(db, c, migrations)` and `anole.db.Migration`: numbered
  SQL migrations for PostgreSQL and SQLite. Each runs once, in its own
  transaction with its record in `schema_migrations`; a failing one is
  rolled back and the ones before it stay applied. See docs/database.md.

### Fixed

- net: a UDP send racing the stop answers Closed instead of being dropped
  uncounted. It used to be taken after the sender's last drain, answer
  success and never go out.
- net: sends take no lock; a connection's helper tasks belong to it and end
  before it is freed. A send from another thread costs one allocation, as
  before; small sends from the connection's executor share one.
- C ABI: `anole_net_write` no longer allocates under a lock.
- net: one send larger than `write_max` (UDP: datagrams together larger
  than `send_queue`) answers `error.TooLarge` (C ABI: `ANOLE_E_TOOBIG`)
  instead of `QueueFull`/`ANOLE_E_AGAIN`, whose promised WRITABLE never
  came. A reset or close of a paused connection ends it even when it is
  paused again meanwhile; a task waiting in `waitWritable` when the
  connection closes answers Closed; a connection closed while its
  `writable` or `drain` callback waits keeps its own close reason.
- SSE: an event written through `EventStream.startSend` (the streaming
  `EventWriter`) now encodes its data as `send` does. Data ending in a CR or
  LF kept its last line break off the wire, so browsers delivered `"hi"` for
  `"hi\n"`, and an event with no data wrote no `data:` line, so browsers
  never dispatched it (#137).
- HTTP/1.1: a body set with `res.body` after a non-chunked stream (a
  declared `Content-Length`, an HTTP/1.0 close-delimited body, or a sink
  stream) was abandoned without `end` went out behind the streamed bytes.
  The streamed bytes are now the whole body: a short one ends with the
  connection closed, never padded with other text (#138).
- C ABI: a crash when a binding thread answered, sent or polled while the
  server stopped. The call wakes an executor through the runtime, and the
  stop could free the runtime while that wake was still under way. The stop
  now waits for wakes under way before it frees the runtime, and a wake
  after that is skipped.
- Console: log records from bindings (`anole_console_log`) carry their
  request's id and route; the `req` argument was ignored.
- Console: `/ws` shows the open WebSockets by protocol, accepted WebTransport
  sessions, the rooms (members, queued bytes, members closed as slow) and
  the SSE topics; `/db` shows PostgreSQL's target and every executor's pool.
  Both are collected by a task on the runtime, under the runtime's locks,
  which the console's own threads must not take.
- Console: text in most scripts lines up. Character widths come from a table
  generated from Unicode 16.0.0 (`tools/gen-width-table.py`); the
  hand-picked subset missed the combining marks of Bengali, Tamil and other
  scripts.
- Console: a table wider than the terminal scrolls sideways with Left/Right,
  a column at a time, keeping its first column; ‹ and › mark hidden
  columns. `/h3` showed 8 of its 15 columns at 100 columns wide, with no
  sign that more existed (#119).
- Console: `/errors` names the error a handler returned. The column was
  empty for every 5xx the server answered itself, which is nearly all of
  them: the 5xx ring got the request after the error had become the error
  response.
- Console: `/db` shows SQLite databases with their name, file and
  connections (the writer and the readers: open, idle, in use, waiting);
  they showed as "sqlite" with no target and no pool. SSE topics, the
  response cache, jobs, webhooks and watches no longer show there as
  "connector" rows with nothing in them.
- Console: `/routes` gives WebSocket, WebTransport and gRPC routes their
  kind (`ws`, `wt`, `grpc`); every route said `http`.
- Console: `/db` no longer files a connector under a database by a piece
  of its type's name. A type whose name contained "pg" (`Upgrade`, a file
  named `pg_cache.zig`) showed as PostgreSQL, and likewise for "s3",
  "nats" and the rest. Each connector now names its system itself
  (`console_system`); the strings are unchanged.
- Jobs: a job that finished while the server drained could run a second
  time. A drain past its deadline cancels the runs still going, and the
  cancel could land on a finished run's state write (logged as "finished
  but its state could not be saved: Canceled"), or mark a run interrupted
  after its handler had returned, which put it back. The write now runs to
  its end (at most 5 s, or until the drain stops waiting for canceled runs,
  3 s past its deadline), and a handler that returned keeps its outcome.
- Jobs: in an app, running jobs lost their `drain_timeout` when the HTTP
  side finished draining first (with no connection open, at once): the
  app's teardown canceled the queue's drain. A drain under way is now
  waited for.
- Jobs: `anole_jobs_outcome_unsaved_total{queue,kind}` counts runs that
  finished but whose state could not be saved (they run again after their
  lease). docs/jobs.md gives the longest stop to plan the service manager's
  stop timeout around.
- S3: `put(c, key, .request, opts)` with a request body larger than
  `limits.body_max` answered 400; it now fails with `error.BodyTooBig`, a
  413 Content Too Large (RFC 9110 §15.5.14), as the server's own body
  readers answer it. `anole.db.lastError(req)` still says `body_too_big`.
  Over HTTP/1.1 the rest of the body is then drained, or the connection
  closed when it is too long to drain; over HTTP/2 and HTTP/3 the stream is
  reset.
- S3: the C ABI's `anole_s3_serve` ignored the request's
  If-Unmodified-Since; it now forwards it as the Zig `serve` does, so an
  object changed since that date answers 412 (RFC 9110 §13.2.2; a true
  If-Match still wins, as S3 orders them). `GetOptions` gains
  `if_unmodified_since` for `get`, `open` and `head`.
- Jobs: a job enqueued from a request kept `traceparent` with the sampled
  flag always set (`-01`), so a caller's unsampled context came back
  sampled. A request recorded here now passes its own span on (`-01`);
  one passed on unrecorded, or served without the tracing middleware,
  passes the caller's `traceparent` header on as it came, every trace flag
  kept (`-00`, and W3C Level 2's random flag in `-03`). The caller's
  `tracestate` is kept beside it.
- Kafka and NATS: a produce or publish from a request passed on
  unrecorded (a caller's unsampled context, `sample_all` off) sent
  `traceparent` with the sampled flag set (`-01`); it now takes
  `trace.outgoing`'s, so the caller's `-00` stays, as outbound HTTP calls
  already did.
- C ABI: `anole_jobs_enqueue` with `opts.req` ignored the request's trace
  context; the jobs now carry its `traceparent` and `tracestate`, read
  during the call (so a request answered right after still passes it on;
  one already answered or ended adds none, and so does one whose answer
  has started streaming or that another thread's call is answering at
  that moment, such as a gRPC `send_headers`). Calls on the request from
  other threads meanwhile (its answer, `anole_handle_release`, a query or
  S3, SMTP, NATS or jobs call given it as `req`) wait for that read, a copy
  of a few hundred bytes, instead of answering `ANOLE_E_GONE`. Nothing is
  copied for requests that never enqueue.
- Jobs: stopping a client while its maintenance round or heartbeat was in
  a store call (PostgreSQL, Redis, SQLite) took the cancel for a failed
  call: the round went on to its next store call through the teardown.
  The cancel now ends the task.
- Jobs: while the heartbeat looked up a run it no longer held (a store
  round trip), no job could start or finish on any executor: the lookup
  ran under the lock every run's start and end takes. The lookups now run
  with the lock released.
- C ABI: a request (or gRPC call) is stale as soon as it is answered, as
  `anole.h` says ("until answered"): `anole_db_query`, `_exec`, `_begin` and
  the S3, SMTP, NATS and jobs calls given an answered request as `req`
  return `ANOLE_E_GONE` at once. They accepted it, and ran the call, until
  the executor had written the answer and freed the slot. A streamed answer
  is owed until `anole_req_stream_end` (or `anole_grpc_finish`).
- C ABI: a transaction its request ended (aborted, past its deadline), or
  that timed out, refuses `anole_db_tx_query`, `_exec`, `_commit` and
  `_rollback` with `ANOLE_E_GONE` at once, as documented. They were taken
  until the transaction's task had rolled it back.
- C ABI: an executor task canceled while it waited for room in a full ring
  (the consumer behind) dropped the event it was posting and swallowed the
  cancel. Those posts include the terminal events (a WebSocket's,
  WebTransport session's or raw connection's close), so the binding could
  keep a handle that never ended, and the task's next wait missed its
  cancel. The task now keeps waiting for room, uncancelably and for at most
  1 s, so the event still arrives in order, and its cancel is passed on to
  its next wait (#125). `anole_server_destroy` (the consumer hears nothing
  more) ends such waits at once, so it does not wait for room that no poll
  will make; the same goes for an HTTP/1.1 request (503) and a client- or
  bidirectional-streaming gRPC call (UNAVAILABLE) still waiting to be
  handed over, which held `destroy` until the earlier of the request's
  deadline and `timeouts.shutdown_ms` (for ever only with an unbounded
  shutdown). Such a gRPC call whose deadline passed in that wait still
  ends with DEADLINE_EXCEEDED, but no longer re-arms a cancel that was
  never delivered (a zio assertion in Debug and ReleaseSafe, a phantom
  pending cancel at the task's next wait in ReleaseFast).
- Webhooks: on PostgreSQL, `hooks.messages` paged in the database's
  collation order (en_US, ICU) instead of by bytes, so caller-supplied ids
  such as `msg_D` and `msg_c` came back in a different order than on SQLite
  and in memory. The message id and the attempts' `message_id` and
  `endpoint_id` columns are now `COLLATE "C"`. Tables made by 0.4.0 are
  changed once at the first start (an `ALTER TABLE` that rebuilds their
  indexes under an exclusive lock), unless the database's default collation
  is libc `C` or `POSIX`. One owner's listing has its own `(owner, id DESC)`
  index, which that start builds with a plain `CREATE INDEX` (writes to the
  messages table wait for it); to choose the moment, run the `ALTER TABLE`
  statements and `CREATE INDEX CONCURRENTLY IF NOT EXISTS
  anole_webhook_messages_owner ON anole_webhook_messages (owner, id DESC)`
  before upgrading (see [webhooks](docs/webhooks.md#storage)). The
  migration runs in one transaction under an advisory lock, so instances
  starting together take turns; it has no time limit, and each table lock it
  waits for is bounded by a 10 s `lock_timeout`, past which the start fails
  with a log line saying what to do (#109).
- gRPC client: a cancel of the task waiting on a call is passed on as
  `error.Canceled` from `receive`, `send` and `closeSend`, and the call is
  reset (RST_STREAM CANCEL, H3_REQUEST_CANCELLED). It was swallowed: waiting
  for the response head or the next message returned null with status
  CANCELLED, and a send waiting for flow control returned
  `error.StreamClosed`, so the canceled task went on. `s.cancel()` still
  ends the call with status CANCELLED and no error. A unary call's cancel
  no longer counts as a failure for the channel's breaker or retry
  throttle. The error sets of `receive`, `send` and `closeSend` now include
  `Canceled`, so an exhaustive `switch` on them needs the new case (#126).
- Jobs: two races on the table of running jobs. A job cancelled through the
  admin API just as its run started could be reported as a lost lease
  (`ANOLE_JOB_CANCEL_LEASE_LOST`, `job.admin_cancelled` false): the
  heartbeat could see the run before its job was built, and building it
  cleared the flag. And when a job was claimed again while its earlier,
  lost run was still ending, that run's end untracked the new one (whose
  lease then lapsed, so the job ran again), and the heartbeat took the old
  run for alive, so both ran at once. Runs are now tracked one by one, the
  job is built before the heartbeat can see it, and a run counts as alive
  only when the store renewed its own attempt. A run that cannot be
  tracked for lack of memory is put back instead of running untracked
  (#127).
- HTTP/2: a graceful drain no longer resets connections whose peer sent
  something after the final GOAWAY (a PING, a WINDOW_UPDATE). The drain let
  go of a connection as soon as its final GOAWAY was written, and its cancel
  could then skip the lingering close, so the socket was closed with that
  input unread and the kernel sent a reset instead of a FIN; a peer could
  lose the final GOAWAY or the end of a response it had not read yet. The
  drain now waits for each connection's lingering close (until the peer
  closes its side, one second at most, within `timeouts.shutdown`), as Go
  and Envoy do (#135).
- C ABI config: a watch on a SQLite database is refused with "is SQLite,
  which has no change feed"; it said the database was not PostgreSQL (or
  Redis, MongoDB), which hid the reason.
- Jobs: a job still running after the server stopped could use a connector
  the app had already freed (`app.webhooks`, or any connector made after
  `app.jobs`), crashing the process at shutdown; a webhook delivery in
  flight was enough, and so was a send on `app.udpSocket`. The app now
  ends every job run before it frees anything a handler may use (the
  connectors, the raw TCP/UDP listeners, the HTTP/3 endpoint). Connectors
  made after `app.jobs` therefore stay open, and their own tasks running,
  for the whole jobs drain at shutdown. Outside an app,
  `jobs.Client.stopWork` ends the runs before you free what the handlers
  use. `app.jobs` and `app.webhooks` failing to start while the app is
  serving no longer leave the freed client in the app's list, which the
  teardown freed again.
- Jobs: with the PostgreSQL store, a cancel during the leader's
  advisory-lock query was taken for "not the leader", so a canceled
  maintenance round carried on until its next poll. The cancel now ends
  the round, and the process reports it no longer leads
  (`anole_jobs_leader` 0), since the failed query closed the session that
  held the lock.
- Jobs: the metrics no longer allocate under a spin lock when they see a
  new job kind.
- Kafka: after the producer id was reset (UNKNOWN_PRODUCER_ID, an epoch or
  sequence error), a sender for another broker could number its next batch
  under the new id from the old sequence; the broker refused it as out of
  order and the producer asked for yet another id. A sender that had taken
  the id just before the reset could number its batch under the old id from
  the reset sequence, which the broker took for a duplicate: the batch was
  reported delivered and never stored. The reset and the renumbering are
  now one step, and a sender numbers its batches under the id of that step.
- Kafka: a consumer group whose start failed (no memory for its tasks) was
  freed while the client still listed it, and freed again with the client.
- Kafka: a call canceled while it waited for a broker's answer (a server
  stopping under a produce that was refreshing the metadata) failed as a
  lost connection, and the cancel was lost with it: the task went on and
  waited again, holding up the stop. It now ends with the cancel.
- Kafka: a send or produce to an existing topic could fail with
  UNKNOWN_TOPIC_OR_PARTITION when a stale leader dropped the topic from the
  metadata cache right after the call's own refresh; it now asks again.
- Kafka: when a partition's leader broker had no sender yet and starting
  one failed (no memory, the spawn failed), or the start another call had
  under way failed, the partition kept that leader: its records waiting in
  the open batch were neither sent nor expired, and a waiting produce
  without a timeout or a flush waited for good. A failed start now gives
  the broker's partitions back to the resolver, which assigns them again.
- C ABI: a consumer thread calling `anole_kafka_produce` without pause kept
  the produce pump running on its executor, so the engine stop posted there
  waited; the pump now lets the executor's other tasks run every 64 records.
- Tracing: `Exporter.flush` keeps its caller's cancel (it swallowed it,
  which delayed a Lambda shutdown to the next cancellation point), several
  tasks may flush at once (each waits for the spans queued when it called),
  and a flush that a `close` overtakes returns at once. Spans still queued
  at `close` count as dropped.
- gRPC: a channel that redials no longer holds its lock while it dials, so
  calls on other executors that need nothing of the dial no longer wait
  behind a TCP and TLS handshake; calls that find a dial running still wait
  for it, and only one dial runs at a time.
- NATS: `close()` no longer holds the client's lock while it shuts a
  connection attempt's socket down; publishes on other executors no longer
  wait behind it.
- Console: the log rings, the stats tables, the snapshot answers and the
  client list no longer allocate while a spin lock is held, which made log
  calls on every executor spin behind a console thread's allocation.
  `anole_console_report` keeps its metrics in fixed room (a name of 1 to 48
  bytes, a unit of at most 16).
- Metrics: a scrape renders each metric under that metric's lock only, and
  writes to the caller's writer with no lock held. A scrape held the
  registry's lock while it waited for each metric's, and wrote to the
  response under it.
- Resilience: breaker state reaches the metrics with no lock of the
  breakers held; a breaker made or observed reported its state under its
  shard's lock, which took the metrics' locks under it. A breaker whose
  state changes between that look and its report is reported again, so
  `anole_breaker_state` ends on its state.
- Lambda: a buffered answer whose body the handler streamed (`res.stream`)
  was encoded from a part list that pointed into a returned function's
  stack, so the answer could carry garbage or crash; it now lives in the
  sink. Seen as a crash in ReleaseSafe test builds.
- Redis, SQLite: a connection from `acquire()` released twice is given
  back once; the second `release()` does nothing but log. Redis handed the
  connection to two later callers at once, and SQLite rolled back the
  next holder's transaction and let the writer go under it. A SQLite
  transaction (read-only ones on a reader too) or `iterate()` rows (on a
  reader, on the writer, or a transaction's) ended through a copy of the
  value or of their transaction, then `deinit` on the original, likewise
  does nothing but log: on a reader, the second end rolled back the next
  holder's snapshot, reset the statement it was stepping and gave the
  reader back twice (two holders at once, or a write past the free list).
  A SQLite transaction's end (commit, rollback or `deinit`) resets the
  statements of its `iterate()` rows still open (finalizes them with the
  statement cache off), so the connection goes back with none of them
  mid-result, and those rows' `deinit` after it does nothing. Before, the
  connection went back with the statement stepping, which kept its old
  snapshot (later writes unseen there) and handed the next call of the same
  SQL the cached statement where the rows had left it, and the rows' later
  `deinit` reset it under the next holder. Such rows' `next` now fails with
  `error.Database` when it needs another batch, instead of stepping a
  connection given back.
- MongoDB: closing the client, or a server leaving the topology, stops
  that server's monitor by cancellation; nothing outside the monitor
  touches its connection any more, which could be shut down after the
  monitor had freed it. A server joining the topology starts its monitor
  outside the topology lock.
- Readiness (`/readyz`): a ping canceled with its request no longer
  swallows the cancel (the request's task went on uncancelable) and is not
  kept as "not ready" (for 30 s with SMTP); probes while a ping runs
  answer with the last result instead of waiting for it.
- SMTP: closing idle connections allocates nothing and never sends QUIT
  under the pool lock.
- SQLite: a `begin(req)` canceled (or timed out) while its BEGIN ran, and
  a `tx.rollback(req)` on a canceled request or past its deadline, gave
  the connection back with the transaction open, so the next call on the
  writer failed with "cannot start a transaction within a transaction" or
  had its own work rolled back. Both roll back first now, as `tx.deinit()`
  does; `rollback` fails only on a transaction that is over.

### Changed

- Test utilities: `anole.s3.testing.FakeServer` answers a header-signed
  request whose `x-amz-date` is more than 15 minutes off its clock with
  403 `RequestTimeTooSkewed`, as S3 does (`clock_offset_s` moves its
  clock); `anole.console.inprocess.drainLines`, documented as for tests and
  used by none, is removed.
- WebSocket over TLS (#85): one TLS read now returns every whole record
  already received, and a busy HTTP/1.1 WebSocket reads through a larger
  window: `upgrade()`/`next()` sockets widen their reader over the
  connection's read buffer (about 17 KiB) and callback sockets take a
  pooled 16.5 KiB block, both given back after 8 quiet waits. A relay that
  works through buffered messages now batches what it sends to the other
  members. Past its capacity the video-call relay degrades differently: at
  950 users (epoll) about 30% of calls stay fully served where 0.4.0
  served none, and on io_uring video stays above 40% up to about 1,040
  users instead of 870. Its knee (users served properly) is a little lower
  in single runs, 790 against 860 on epoll and 810 against 830 on io_uring;
  CPU per relayed message is unchanged. Raising the knee is S2 work.
- Jobs: with `app.tracing()`, each run of a job is a CONSUMER span
  `process <queue>`, linked (not parented) to the context it was enqueued
  from, with OpenTelemetry's messaging attributes and `anole.job.kind`,
  `attempt`, `max_attempts` and `outcome` (docs/jobs.md); a failed run has
  `error.type` (`Timeout` when its timeout expired) and an ERROR status, a
  run interrupted by a drain or lost has neither. Handlers see it as
  `job.trace_id`/`job.span_id`, and jobs they enqueue carry it.
  `observe.trace.Exporter` gains `close` (OpenTelemetry's Shutdown):
  `App.deinit` closes the app's exporter first, so a job run or database,
  S3 or SMTP call that settles during the rest of the teardown has its
  span dropped and counted in `dropped`, with nothing allocated; its
  memory goes last. `deinit` still closes an exporter not closed yet.
- Tests: Anole's tests no longer assume a fast machine. Waits go through one
  helper (`src/testing/wait.zig`) with a 10 s deadline, scaled by
  `ANOLE_TEST_TIMEOUT_FACTOR`, that names what it waited for when it times
  out; sleeps that stood in for "it has happened" wait on the condition
  itself, and elapsed-time upper bounds, in the Zig suites and the C ABI
  suite alike, are checked only by a new local-only step,
  `zig build test-timing` (MAINTAINING.md, "Waiting in tests"). Stress
  tests run only in another step, `zig build test-stress`.
- Tests: the shell runners (tests/*/run.sh: Kafka, NATS, PostgreSQL,
  Redis, MongoDB, S3, SMTP, HTTP/3, restart, Autobahn, h2spec, gRPC
  interop) wait for what they need instead of a fixed time: a port that
  accepts, a log line (the broker's or the server's own "ready" line), a
  process gone, or a command that succeeds, through `tests/lib/wait.sh`,
  bounded by the same `ANOLE_TEST_TIMEOUT_FACTOR`. The copied NATS client's
  tests check their elapsed-time bounds under `zig build test-timing` only
  and scale their hang guards by the factor.
- Tests: a hung unit test says where it hangs. CI runs every unit test step
  with `--test-timeout 120s`; a test still running at 110 s, its teardown
  (the test Io's and allocator's deinit) included, is named and every
  thread's backtrace goes into the timeout report (gdb on Linux, lldb or
  `sample` on macOS, each killed from outside the process after 60 s), then
  the run goes on with the next test. The test runner dies on the timeout's
  SIGTERM even when the hung test holds a SIGTERM handler; before, such a
  test held the build until the runner's own 300 s limit, and the report
  said nothing about where it hung. `zig build hang-probe` shows a dump
  (`ANOLE_TEST_DUMP_AFTER` sets the threshold in seconds).
- Tests: the hang dump also lists every live zio task after the thread
  backtraces, with each suspended task's stack. A task waiting forever is on
  no thread's stack, so the backtraces alone showed only executors parked
  in their event loops. zio (the fork's `anole-diag` branch) keeps a list of
  the live tasks per executor and a registry of its runtimes in Debug and
  test builds, and walks each suspended task's saved frame pointers.
- Debug and test builds: an executor that has not passed its scheduler for
  200 ms while tasks wait in its run queue is reported once per stall (at
  most 5 reports a minute per runtime), with what it runs and, on Linux and
  macOS, that code's stack, taken with SIGURG. A warning only; nothing
  fails on it. Release builds have neither the watchdog nor the task list.
- Tests: a passing test's log lines are not printed. The runner holds a
  test's log lines and prints them only when the test fails, leaks, logs
  an error or crashes (a panic, SIGSEGV, SIGBUS, SIGILL, SIGFPE or SIGABRT),
  and in a hang dump; before, a passing test's warnings showed up under the
  next failing test or under a misleading "failed command:" line. Text
  printed straight to stderr (`std.debug.print`, C code) still shows.
  A panic never waits for the held lines: when it comes while a log line
  is being stored (on the panicking thread, say), the lines are reported
  lost and the panic goes on. `zig build crash-probe` checks the crash
  cases.
- CI: every job and long step has a time limit sized from the last 30 green
  runs, and jobs with Docker containers keep the containers' logs and states
  as an artifact when they fail (the interop runners' jobs upload the
  runner's per-test logs, which hold every container's output). The interop
  jobs install tshark from cached packages when the Wireshark PPA is down,
  with every PPA attempt bounded so the fallback runs within the step's
  10 minutes. With neither, the interop steps are skipped with a warning
  that names the outage, instead of failing as if a test had (Ubuntu's own
  tshark is too old for the runner); the release checks still fail (#54).
- `zig build lint` (SAFETY.md E2) checks the sources against a ratchet
  baseline, `tools/safety_lint.baseline.tsv`: a per file and rule count of
  today's hits that may only go down. `-Dlint-update` lowers it; a new CI
  job runs the check. The lint now parses with `std.zig.Ast` and adds two
  rules: raw locks outside `src/safety/` (L2/L4) and runtime wakes in the C
  ABI outside an `IoGate` (T5).
- Debug builds: a request's arena is freed after each request (HTTP/1.1,
  HTTP/2, HTTP/3) and the memory it and the request buffer pools give back
  is filled with 0xDD, so a slice kept past its request (SAFETY.md M4)
  reads 0xDD or faults instead of the old request's bytes. Release builds
  keep the arena's memory for the next request, as before.
- Debug builds: a task that suspends while it holds one of Anole's ranked
  locks panics naming where each held lock was taken, as the lock-order
  reports do (zio's own panic gave only the count).
- C ABI, Debug builds: libanole allocates through std's `SafeAllocator`
  instead of `DebugAllocator` (deprecated in Zig 0.17); leaks left when
  the server stops are still logged with where they were made.
- Tests: the test allocator never reuses freed memory on macOS too, and
  test binaries built with `-Doptimize=ReleaseSafe` check a lock held
  across a suspension and swallowed cancellations, as Debug ones do.
- zio: Anole pins the fork's d4b3ba6, which adds `quiescent_state`, and
  `anole.zio_options` turns it on. Each executor reports its scheduler
  passes and parks, so the HTTP core's new `qsbr` cells (read-mostly data
  behind an atomic pointer, SAFETY.md L7) are read on the executors
  without a lock and free a replaced value once no task can still read it.
  A scheduler pass costs two loads and a compare more. A program whose own
  `zio_options` leave it out still works; its reads take a spin lock.
- Debug and test builds: a task that suspends inside a `qsbr` read
  section panics naming where the section began (SAFETY.md M3), and
  `safety.SpinCheckedAllocator` panics on an allocation while a
  `safety.SpinLock` is held, naming where the lock was taken (L5).
  `safety.IoLock` is the lock L2 now allows across a suspension (an I/O
  resource's one writer), taken only with no other lock held.
- Kafka: no lock is held while a metadata refresh, a producer id request,
  a sender start or a consumer group start waits (SAFETY.md L2, L3), and a
  waiting produce no longer allocates per call: its outcome comes through a
  generation-checked slot of the producer. Metadata refreshes still run one
  at a time. A consumer group added after the client's drain began is
  refused (`error.Closing`; over the C ABI its group ends as closed or
  drained), so the list the drain joins no longer grows under it.
  `Client.start` marks the client started only once its
  metrics, tracing, health check and the start's metadata refresh
  succeeded, so a failed start can be called again; `consume` doesn't
  start groups added before a successful start (the next `start` does).
- `anole.kafka.impl.producer`: `Slot` is gone and `Producer.append` takes no
  slot; a waiting append is `appendWaiting`, then `waitFor` or `abandon`.
- C ABI: `anole_kafka_produce` and `anole_kafka_flush` queue on a lock-free
  list instead of a spin lock. After the broker is destroyed they return the
  state error; before, the call queued a record that nothing freed.
- Test utilities: `anole.kafka.testing.FakeBroker` has `Config.nodes`
  (that many broker ids at its one address, partition `p` led by
  `p % nodes`, so a test can have several partition leaders), counts the
  batches it refused as out of order (`out_of_order`), and can answer every
  partition without a leader (`hide_leaders`).
- Debug and test builds: a `safety.IoLock` is checked per task, not per
  executor thread, so a task taking one while another task on its executor
  is suspended holding one no longer panics, and releasing one is checked
  against the task that took it.
- `anole.db.Readiness.ping` returns `std.Io.Cancelable!bool`: a ping
  returns `error.Canceled` when its caller was canceled (no answer is kept
  then), `false` for any other failure. The SQLite writer is checked out by
  one call, transaction or `acquire` at a time with no order among the
  waiters (docs said "in arrival order", which it never was).

## 0.4.0 (2026-10-25)

### Breaking

- `anole.db.Class` has three new cases, `not_found`, `precondition` and
  `invalid` (and `anole.db.ErrorMap` the matching fields, answering 404,
  409 and 400): an exhaustive `switch` on `Class` needs them. The object
  storage and mail connectors use them; no database does.
- `anole.ServerError.DeploymentUnavailable` is gone: `deployment = .lambda`
  works now. `ServerError` gains `LambdaRuntimeApiMissing`, `LambdaNotBuilt`,
  `LambdaRuntimeApiFailed` and `SnapStartUnsupported`, and for the raw
  listeners `NetNotBuilt`, `NetListenerNeedsPort`, `NetListenerHttp3`,
  `TcpAndUdp`, `UdpWithTls`, `UdpOnUnixSocket`, `UdpWithProxyProtocol`,
  `InvalidFraming` and `NetHandlerContext`; an exhaustive `switch` on it
  needs them.
- `anole.db.System` and `anole.resilience.Kind` gain `s3` and `smtp`; an
  exhaustive `switch` on either needs them.
- C ABI 0.10 (see Changed): a binding built against 0.9 rebuilds against the
  new `anole.h`.

### Added

- Raw TCP and UDP servers on Anole's runtime and listeners: `app.tcp(":7000", Handler, .{})`
  (callbacks that park idle connections, or a task per connection) and
  `app.udp(...)` (batched receive and send, one socket per core on Linux,
  optional per-peer sessions); TLS with SNI, ALPN, mutual TLS and hot reload,
  the PROXY protocol, per-listener connection caps, a drain callback, socket
  activation and SIGUSR2 restarts, counters in `app.netStats()`. `tcp` and
  `udp` on `.listeners`. `-Dnet` (on in `web` and `full`). See docs/net.md.
- Framing for TCP: lines, length prefixes (1, 2 or 4 bytes) and varints, with
  `conn.sendFrame` for the way out.
- C ABI: the `"tcp"` and `"udp"` listener keys, `anole_net_write`,
  `anole_net_close`, `anole_net_pause`, `anole_net_resume`,
  `anole_net_set_idle_timeout`, `anole_net_udp_send`, `anole_net_udp_find`,
  `anole_net_addr_format` and `anole_net_addr_parse`; events
  `ANOLE_EV_NET_OPEN` (96) to `ANOLE_EV_NET_DATAGRAMS` (100); handle kinds
  `anole_net_conn` and `anole_net_udp`; `anole_stats` net fields; listener
  flags `ANOLE_LISTENER_F_TCP` and `_UDP`.
- `anole.jobs` (`-Djobs`, on in the web and full profiles): background jobs
  with retries and backoff, delays, priorities, unique jobs, leases with
  heartbeats, an admin API and JSON routes, on the memory, SQLite, PostgreSQL
  (LISTEN/NOTIFY wake-ups) and Redis (pub/sub wake-ups) stores. Job kinds are types
  (`pub const job: anole.jobs.Kind`), `app.jobs(...)` owns the queue.
- `anole.cron`: cron expressions (5 or 6 fields, `L`, `5L`, `MON#2`,
  nicknames, `@every`), time zones from the system's tzdata with the DST
  rules written down in docs/cron.md, and `jobs.cron(...)`, which enqueues
  one job per tick across instances.
- `anole.pg.Client.session`: a connection of its own outside the pools.
- `jobs.enqueueIn`, `enqueueRawIn` and `completeIn` on SQLite and PostgreSQL transactions,
  jobs metrics, `traceparent` carried in job meta, and the queue draining when
  the server does.
- `jobs.Client.addQueue`: adds a queue the options did not list, before
  `start` (a queue that exists is left as it is). `webhooks.register` adds
  its delivery queue this way; an app's own module can too.
- C ABI: `"jobs"` in the configuration (with native `sql` cron actions),
  `anole_jobs_get`, `anole_jobs_enqueue` (optionally inside an
  `anole_db_tx`), `anole_jobs_work` and `anole_jobs_stop`, `anole_job_finish`,
  `anole_job_complete_in` and `anole_jobs_admin`; events 104-108, handle kinds
  12 and 13.
- Webhooks (`-Dwebhooks`, on in the web and full profiles; needs `-Djobs`):
  `app.webhooks(.{ .jobs = jobs })` keeps endpoints, messages and a delivery
  log in the jobs store, and `publish` sends an event to the owner's matching
  endpoints as Standard Webhooks (`webhook-id`, `webhook-timestamp`,
  `webhook-signature`). Each delivery is a job: retried with backoff for about
  three days, refused for private addresses in production, behind a circuit
  breaker per origin, with the attempts recorded. Endpoints get a `whsec_`
  secret, rotation keeps the old one signing for a while, an endpoint failing
  for five days is disabled, and `replay` and `recover` re-send. Secrets are
  encrypted at rest when `ANOLE_WEBHOOKS_KEY` is set.
- `app.webhookVerify(.{ .preset = .stripe, .secrets = &.{secret} })` checks
  incoming webhooks (Standard Webhooks, Stripe, GitHub, Slack, or any HMAC
  header) and drops duplicate deliveries (in memory, or in Redis).
  `anole.webhooks.standard` has the signing and verifying functions.
- C ABI: `anole_webhooks_publish` and `anole_webhooks_watch`, events 109 and
  110, the `"webhooks"` configuration and the `webhook_verify` middleware.
- `anole.s3` (`-Ds3`, in the `web` and `full` profiles): an S3-compatible
  object storage client for AWS S3, Cloudflare R2, MinIO, Backblaze B2 and
  Supabase Storage, in pure Zig on Anole's HTTP client with its own SigV4
  signer. Streaming uploads (a pull form from a reader, a file or the
  request, and a push form whose writes never wait for the network) and
  downloads, multipart uploads with bounded memory, `serve` for answering a
  request from an object, presigned URLs, listing, copying, and the AWS
  credential chain (environment, shared file, web identity, ECS/EKS, EC2).
  Retries are on by default (every call is idempotent). `app.s3(.{})`,
  `anole.s3.testing.FakeServer` (verifies signatures), docs/storage.md.
- C ABI: `"storage"` in the configuration and `anole_s3_*` (events 124 and
  125, handle kind 16 for uploads and downloads, `ANOLE_E_SERVICE`, error
  classes `NOT_FOUND`, `PRECONDITION` and `INVALID`). `serve` and `put_body`
  move an object to and from a request without it entering the language.
- `anole.smtp` (`-Dsmtp`): sending mail over SMTP with STARTTLS or TLS from
  the first byte, AUTH PLAIN and LOGIN, MIME with HTML, attachments and
  inline images, pooled connections per executor, and `sendRaw` for messages
  composed elsewhere. `app.smtp(.{})` reads `SMTP_URL` and falls back to
  Mailpit's port outside production; retries are opt-in, because a retry
  after the final "." could send an email twice. `anole.smtp.testing.FakeServer`
  is an SMTP server for tests. Pieces adapted from smtp_client.zig (MIT).
  See docs/email.md.
- C ABI: `"mail"` in the configuration, `anole_smtp_find`, `anole_smtp_index`,
  `anole_smtp_send` and `anole_smtp_send_raw`, and `ANOLE_EV_SMTP_RESULT` (126).
- gRPC over HTTP/3, server and client (gRFC G2). Services answer native gRPC
  on the HTTP/3 listener with no change, the C ABI's too. The client takes
  `Channel{ .h3 = conn }`, or `Channel.connect` with `.http = .h3` (prior
  knowledge) or `.auto` (switches on Alt-Svc, falls back to HTTP/2).
  Interop-tested against grpc-dotnet v2.84.0 in both directions.
- `anole.h3.RequestOptions.send_buffer`; `anole.h2.Stream.resetCode()` and
  `anole.h3.Stream.resetCode()`; `anole.h3.parseAltSvc`; `anole.h3`
  `ClientConnection.isOpen()`.
- gRPC between processes on one host over a Unix domain socket: a `unix`
  listener serves h2c with gRPC; the client and `Channel` dial `unix:/path`,
  `unix:///path` and (Linux) `unix-abstract:name`, with no TLS. The socket
  file is created `0660`; `Listener.unix_mode` changes it. A leftover socket
  file is replaced.
- AWS Lambda: with `deployment = .lambda` (or `ANOLE_DEPLOYMENT=lambda`) the
  same app serves Lambda invocations: API Gateway REST and HTTP APIs,
  Function URLs (buffered or streamed), ALB and VPC Lattice through the
  router and middleware, other events (SQS, EventBridge, ...) on
  `POST /_lambda/event`. `zig build lambda` (addApp) writes
  `provided.al2023` zips for arm64 and x86_64. Also Lambda Managed
  Instances (concurrent invocations) and Web Functions. The C ABI's
  `lambda` config group does the same for Node and Python apps. See
  docs/lambda.md.
- `anole.lambda.context(req)` and the `x-amzn-request-context` /
  `x-amzn-lambda-context` request headers.
- `client.upload`: requests whose body is written as it goes (chunked, with
  trailers), over HTTP/1.1; `client.closeIdle()` closes the idle pooled
  connections.
- `Exporter.flush(timeout)`: sends the queued spans and waits for the
  collector.
- `-Dlambda` build flag (on in every profile), and `-Ddefault-deployment`
  (the deployment a build falls back on; `zig build lambda` builds with
  `lambda`).
- `addApp`'s `AppOptions.features`: single features on or off over the
  preset (`.features = .{ .postgres = false }`), forwarded to Anole's
  dependency like its own `-D<feature>` flags, the Lambda zips included.
- `anole.h3.Stats.connections_open`: the connections an HTTP/3 endpoint
  holds now (a gauge; the live console's `/h3` view shows it).
- SSE topics (`anole.sse.Topics`, `app.sse`): publish once to every subscriber over HTTP/1.1, HTTP/2 and HTTP/3, with no task per idle subscriber; `Last-Event-ID` resume from a replay buffer, heartbeats, a slow-subscriber policy and a reconnect spread at drain.
- `app.watch`: PostgreSQL LISTEN/NOTIFY, Redis pub/sub and streams, and MongoDB change streams, straight into SSE and WebSocket topics, into handlers, or read from handlers.
- MongoDB change streams: `Collection.watch`, `Database.watch`, `Client.watch`, with automatic resume.
- C ABI: `"sse"` routes and config, `anole_sse_publish`, `anole_sse_gap`, `anole_sse_accept`/`_subscribe`/`_unsubscribe`/`_send`/`_close`; `"watches"` and `anole_watch_find`/`_listen`/`_unlisten`/`_ack`; events 112, 113, 116-118; handle kinds 14 and 15.

### Changed

- A new startup banner: the word "anole" drawn large in green with a yellow
  O, replacing the lizard. Terminals of 110 columns or more get one of two
  full-size drawings at random, narrower ones (55 or more) a half-height
  version, narrower still only the version line. 24-bit colour when
  `COLORTERM` says so, else the nearest 256 colours; uncoloured under
  `NO_COLOR`. The rules for when it shows are unchanged. `anole version` and
  `anole new` print it at a terminal, and the live console shows the small
  version until the first log line.
- A server that names only raw TCP/UDP listeners opens no HTTP listener.
- `handoff.max_listeners` is 64 TCP listeners and 1024 UDP sockets.
- `anole.http.Client`: `ClientOptions.http2` is on by default. Requests to a
  host whose server picks h2 share one connection per executor as
  concurrent streams (one dial per origin, others wait for it; 1 MiB per
  stream and 16 MiB per connection windows; a stream's buffer is sized by
  the response's `Content-Length`), and a request the server provably did
  not process is sent again on a new connection. `h2c_hosts` lists hosts
  that speak cleartext HTTP/2 with prior knowledge. `http2 = false` restores
  HTTP/1.1 over TLS.
- HTTP/3: a client's RESET_STREAM (or STOP_SENDING with an error) cancels the
  handler's task, as on HTTP/2.
- HTTP/3: while a request is open, QUIC PINGs keep the connection alive.
  Long-lived responses (gRPC streams, SSE, WebSocket and WebTransport over
  HTTP/3) no longer end at the 30 s idle timeout; idle connections still do.
  On the client this builds on 0.3.1's `ConnectOptions.keep_alive` (one
  mechanism): the PING comes after `keep_alive` or half the idle timeout,
  whichever is shorter.
- HTTP/3: gRPC and Connect streaming responses may hold 1 MiB unacknowledged
  per stream (was 64 KiB).
- `anole.grpc` client: a stream reset maps to the status gRPC specifies for
  its code (INTERNAL for most, UNAVAILABLE only for a refused stream,
  CANCELLED, RESOURCE_EXHAUSTED, PERMISSION_DENIED); it was always
  UNAVAILABLE. `Channel.retry` therefore no longer repeats a call the server
  reset with INTERNAL_ERROR.
- `Response.abort` in a gRPC handler resets the stream (the client reads
  CANCELLED) instead of answering UNKNOWN.
- `anole.grpc.Channel.conn` is optional (`h3` is the other connection); code
  that only sets it is unchanged, code that reads `channel.conn` unwraps it.
- The `RequestId` middleware keeps an ID the engine set already (Lambda's
  request ID) instead of generating another.
- C ABI 0.10: the C ABI is now 0.10 (`ANOLE_ABI_VERSION`, `x-anole-abi`;
  before 1.0 a binding needs the exact version). A handle's kind takes five
  bits (28-32), so Kafka groups and batches are kinds of their own (17 and
  18): a NATS handle given to a Kafka call is now `ANOLE_E_INVALID`
  (`WrongHandleKind`). Handles stay opaque. New status `ANOLE_E_SERVICE`
  (-13); events 96-126 and handle kinds 10-16 as listed above
  (docs/c-abi.md, "From ABI 0.9").

### Fixed

- Live console on macOS: no key reached it, Ctrl-C included, so the only way
  out was killing the terminal. macOS's poll(2) does not support devices and
  answers POLLNVAL for /dev/tty, which the console waited on; the run loop
  ignored that and spun. The console now opens the terminal by its own name
  (/dev/ttysNNN) when stdin, stderr or stdout is that terminal, and waits
  with select(2) otherwise; a terminal that cannot be read ends the console
  instead of spinning. Both `anole console` and `c` + Enter in a development
  app are affected. `anole console` also restores the terminal on SIGINT
  and on a panic. A pseudo-terminal test (tests/console/pty_test.py) runs in
  CI on Linux and macOS.
- Live console (since 0.3.0): use after free at shutdown. The console
  stopped before the drain and freed its log rings and request counters at
  once, while the drain's executors could still write a warning into the
  rings or count a 504 into the counters, and the C ABI's
  `anole_console_report` could still reach the freed service. The console
  now stops at the same point but is freed only after the runtime is gone.
  It showed as a rare crash at shutdown with the console on (the default in
  production).

## 0.3.1 (2026-10-23)

### Fixed

- HTTP/3 client: a download could stall after a NAT rebinding moved the
  client's port while it had nothing left to acknowledge (the server kept
  sending to the old port and never heard from the new one) until the
  request timed out (#98). A new `ConnectOptions.keep_alive` (5 s, null for
  none) sends a PING after that long without traffic while a stream is
  open, so the server sees the new address and follows it.
- Windows (development target): the CI job is green again. The console's
  terminal-side tests are skipped on Windows (the console comes to Windows
  later; one of them spun forever on the stub clock), its golden files keep
  LF line endings on Windows checkouts, and an HTTP/2 stream-reset test waits
  for its handler to start instead of sleeping 100 ms.

## 0.3.0 (2026-10-23)

Developer experience: settings, `.env` files and deployment modes, retries
and circuit breakers, the NATS and Kafka clients, validation and typed
handlers, JSON Lines logs, OpenAPI documents, project templates and the
`anole` command line, and a live console.

### Breaking

- A JSON body that is valid JSON but whose values do not fit the type is now
  422 with the violations, not 400. `req.bindWith` keeps the old behaviour.
- Route methods (`get`, `post`, `ws`, `webtransport`... and the same on
  groups) take `path` at compile time; `app.addRoute(method, path, handler)`
  for a run-time path. Malformed patterns are refused. `anole.cached` on a
  method other than GET or HEAD is a compile error.
- The access log's JSON lines are the shared log record: `time` (RFC 3339)
  replaces `ts`, and `level`, `scope` and `message` are added;
  `AccessLog.Options.format` is null by default and follows the log format.
  Without a `.file`, access lines go through the log sink (stderr, or the C
  ABI's callback).
- In test builds a route conflict is `error.RouteConflict` instead of a
  panic.
- `ServerOptions.listen_tls_http3`, `http.address`, `http.port`,
  `http.proxy_protocol`, `https.address`, `https.proxy_protocol`,
  `Listener.address`, `Listener.port` and `Listener.proxy_protocol` are
  optional; null means the deployment's default (0.2's values when
  standalone). Code that only sets them is unchanged; code that reads them
  unwraps. JSON: `listeners[].address`, `port` and `proxy_protocol` default
  to null.
- `timeouts.keepalive` (`keepalive_ms`) defaults to 75 s, up from 60 s, so it
  sits above the idle timeout of nginx and AWS load balancers.
- `anole.db.System` has `nats` and `kafka`; an exhaustive `switch` on it
  needs the two new cases.
- WebSocket over HTTP/2 (RFC 8441) is off by default:
  `http2.enable_connect_protocol` (Zig and the C ABI) defaults to false, so
  the HTTP/2 engine no longer advertises extended CONNECT and clients open
  WebSockets over HTTP/1.1. Measured on the x86 box, WebSocket over HTTP/2
  served 38% fewer video-call users than HTTP/1.1 at 2.1x the CPU per
  message (#91), and Firefox used it whenever it was offered. Set
  `http2.enable_connect_protocol = true` to accept it again. RFC 9220 over
  HTTP/3 (`http3.enable_connect_protocol`) stays on.

### Config and modes

- `anole.config.load(T, init, .{})`: typed settings from defaults,
  per-environment defaults, a JSON or INI file, `.env` files and the
  environment, every problem reported at once; `anole.Secret` never prints;
  durations as `"30s"`. Adapted from zefir's confy.
- `.env` files in development (`.env.development.local`, `.env.local`,
  `.env.development`, `.env`), read once and used by every environment read
  in Anole (`DATABASE_URL`, `REDIS_URL`, `OTEL_*`...); never in production or
  tests unless named (`env_files`).
- `environment` (`development` or `production`, `ANOLE_ENV`) and `deployment`
  (`standalone`, `behind_proxy`, `anole_lb`, `platform`; `lambda` from 0.4;
  `ANOLE_DEPLOYMENT`) options in Zig and the JSON config: defaults only,
  every change printed at startup.
- `proxy.trusted` (`ANOLE_PROXY_TRUSTED`): trusted proxies by address,
  network or name; the client is the rightmost untrusted X-Forwarded-For
  address; one warning for the first request that bypasses the proxy.
- `error_detail`: 500 answers name the error in development.
- Changed: X-Forwarded-For entries with a port give the address instead of
  0.0.0.0.
- Changed: with `proxy_protocol` on and no `proxy_protocol_from`, only
  `proxy.trusted` peers may connect when `proxy.trusted` is set (any peer
  otherwise, as before).

### Validation and typed handlers

- `anole.validate`: field rules on structs (`pub const field_rules`), about
  190 rules, transforms and `v.rename`; the whole of zefir's validator.
  `req.bind` checks them and answers 422 `application/problem+json` naming
  every invalid field; `req.bindQuery`, `req.bindPath`, `req.bindHeaders`,
  `req.invalid`, `res.problem`, and `anole.bindJson` for bytes without a
  request ([validation.md](docs/validation.md)).
- `anole.In(.{ .path, .query, .headers, .body })`: typed handler inputs, bound
  before the handler runs and checked at compile time; typed outputs (a
  result written as JSON, `anole.Created`, `anole.Accepted`,
  `anole.WithStatus`) and `anole.routeInfo` for tools
  ([routing.md](docs/routing.md#typed-handlers)).
- Route paths are checked at compile time (a wildcard that is not last, a
  parameter named twice, an empty name, `?` or `#`); `app.addRoute` for a
  path known at run time.

### Logging

- JSON Lines logs (`ServerOptions.log`, `anole.log`, `req.log()`), JSON by
  default in production; redaction by field name and by `anole_sensitive`
  ([logging.md](docs/logging.md)).
- Startup errors are two readable lines (what could not be done, why, the
  way out), also in the C ABI's `anole_last_error`; the startup banner (the
  anole, version, address) when a person is looking, off with
  `ServerOptions.banner = false` or `ANOLE_NO_BANNER=1`; `anole new` shows it
  too.

### Testing

- `anole.testing`: an in-memory client for routes and middleware, with
  server-sent event streams and log capture
  ([testing.md](docs/testing.md)).

### Resilience

- `anole.resilience`: retries with backoff and jitter, retry throttling and
  circuit breakers, used by the HTTP client (`ClientOptions.retry`,
  `.breaker`; `FetchOptions.retry`, `.idempotent`), gRPC channels
  (`Channel.retry`, `.breaker`, `Channel.connect` with redial) and the
  database connectors (`Options.breaker`, `Options.retry`,
  `with(.{ .retry = true })`).
- HTTP/2 and HTTP/3 client `Stream.unprocessed()`.
- Changed: PostgreSQL, Redis and MongoDB calls fail fast with 503
  (`lastError` code `circuit_open`) after 5 connection failures in a row,
  for 5 s and then while probes fail (up to 60 s). Set `breaker = null`
  (`"breaker": null`) for the old behaviour.

### Messaging: NATS

- `anole.nats` (`-Dnats`, on in `full`): NATS publish (never waits),
  request/reply, handlers with queue groups, TLS, token, NKey and `.creds`
  logins, and JetStream publish with ack and pull consumers. The client is
  adapted from zefir (MIT). `app.nats(.{})`.
- `Msg.bind(T)`: a message's JSON body bound and validated like `req.bind`.

### Messaging: Kafka

- `anole.kafka` (`-Dkafka`, on in `full`; needs `-Dcompression`): Anole's own
  Kafka client on std.Io, no librdkafka. Produce (acks 0, 1 or all,
  idempotent by default, batching, gzip/zstd/lz4, Java's partitioner),
  consumer groups with offset commits and a dead letter topic, TLS and SASL
  PLAIN/SCRAM. `send` queues and never waits; `produce` waits for the
  acknowledgement. `app.kafka(.{})` reads `KAFKA_BOOTSTRAP_SERVERS`.
- A record for a topic the cluster does not list yet (auto-create in
  progress, Kafka 4.x answers UNKNOWN_TOPIC_OR_PARTITION meanwhile) waits for
  it up to `producer.metadata_wait` (5 s, capped by the call's timeout; ABI
  `metadata_wait_ms`) before failing with `UNKNOWN_TOPIC_OR_PARTITION`.

### OpenAPI and CLI

- OpenAPI 3.1 (`-Dopenapi`, on in `web` and `full`): `app.openapi(.{})`
  serves /openapi.json and a Scalar page at /docs in development, built from
  typed handlers, the validator's rules, middleware (JWT, API keys, RBAC, rate
  limits, CSRF) and gRPC services (Connect forms and JSON transcoding);
  `anole.doc(.{ .summary = ... }, handler)` gives a route texts and, for a
  plain handler, types; `zig build openapi` writes openapi.json and `zig
  build openapi-check` checks it (`addApp`). Adapted from zefir.
- `error.OpenApiNameClash`, `OpenApiOutOfDate` and `OpenApiNotBuilt`.
- `google/api/field_behavior.proto` is bundled (`REQUIRED`, `OUTPUT_ONLY`
  show in the document).
- Generated protobuf code carries the `.proto` comments as `_doc`
  declarations (zig-protobuf pinned to xuckless/zig-protobuf e6de363).
- The `anole` command line (`zig build cli`; binaries for five targets with
  SHA256SUMS on each release): `anole new <dir>` and `anole init` make a
  project from one of five templates (`minimal`, `rest-postgres`, `realtime`,
  `grpc`, `full`), each with tests, an OpenAPI page and a ready `.env`;
  `anole templates`, `anole version` ([templates.md](docs/templates.md)).
- `zig build test -Dtest-filter=<text>` runs only the unit tests whose name
  contains the text.
- Fixed: `env.environment()` did not compile in a Debug build (`.Debug`).

### Console

- A live console: `anole console` attaches to a running app over a local
  socket (logs with filters, per-route req/s and p50/p99, recent 5xx,
  connections, databases, HTTP/3, runtime, resolved config, routes; `/reload`,
  `/drain`, `/restart`, `/full-restart`). In development, `c` + Enter opens
  it in the terminal the app runs in. `ServerOptions.console`, `-Dconsole`
  ([console.md](docs/console.md)).
- C ABI: `anole_console_open`, `anole_console_close`, `anole_console_attached`,
  `anole_console_report`, `anole_console_log`, event 132
  `ANOLE_EV_CONSOLE_CLOSED`, the `console` configuration group.
- `anole console` in the CLI (`--list`, `--snapshot <view>`).
- `RouteInfo` gains `index`; `anole_log.Context` gains `route`.

### Runtime gauges

- `/metrics` gains `anole_runtime_tasks`, `anole_runtime_run_queue`, `anole_runtime_stack_committed_bytes`, `anole_connections` and `anole_streams`, per executor, from zio's new `diagnostics` option.

### C ABI

- C ABI 0.9: the C ABI is now 0.9 (`ANOLE_ABI_VERSION`; before 1.0 a
  binding needs the exact version). It adds the `environment` and
  `deployment` keys and `anole_dotenv_read`; the brokers, NATS (events 64-69)
  and Kafka (events 80-85), with handle kinds 8 and 9 and `ANOLE_E_BROKER`;
  `ANOLE_DB_F_RETRY` and `"breaker"`/`"retry"` on databases; the `"log"`
  callback format keys; `"banner"`; and the console calls with event 132.
- `anole_dotenv_read`; JSON keys `environment`, `deployment`,
  `error_detail` and `proxy.trusted`.
- `"log": {"format", "service"}` and `"banner"` in the configuration;
  `"access_log"`'s `"format"` gains `"auto"` (the default). With
  `log.format` `"json"` (the default when `environment` is production) the
  log callback's `msg` is the whole JSON record; access lines reach the
  callback with scope `access`. A malformed route pattern is
  `ANOLE_E_CONFIG` naming the route.
- `"brokers"` in the configuration, `anole_nats_*`, events
  `ANOLE_EV_NATS_MSG`, `_REPLY`, `_JS_MSG`, `_SUB_END`, `_STATUS` and
  `_WRITABLE` (64-69), handle kinds for subscriptions and messages,
  `ANOLE_E_BROKER`, `ANOLE_DB_F_RETRY`, `"breaker"` and `"retry"` on
  databases. A NATS request or JetStream publish tied to an HTTP request
  (`req`) answers `ANOLE_E_GONE` when that request ends first (aborted or
  past its deadline); subscriptions end with `ANOLE_EV_NATS_SUB_END` when
  the server stops.
- Kafka: `"brokers"` entries with `"kafka"`, `anole_kafka_*` (produce,
  flush, group subscribe with batches, assign/revoke, find/index), events
  `ANOLE_EV_KAFKA_RECORDS`, `_DELIVERY`, `_ASSIGN`, `_REVOKE`, `_WRITABLE`
  and `_GROUP_END` (80-85).

## 0.2.1 (2026-10-23)

The relay pass: cross-task WebSocket sends, fan-out, TLS and HTTP/2
WebSocket overhead, and HTTP/3 and WebTransport memory and wake-ups. The C
ABI is now 0.8.

Measured on the x86 box against 0.2.0 (bench/results/20261023-relay-pass-rerun):
WebSocket video-call relay +9% users at less CPU per message, WebTransport +8%
users at about half the memory per user (audio now holds through a video
collapse), room fan-out 2.4x the messages at a quarter of the memory, HTTP/3
memory -35%. Known trade-offs, tracked as issues: under fan-out past
saturation a handler's reply waits behind the larger send rounds (#92);
WebSocket over HTTP/2 costs more CPU per message (#91); WebSocket over
HTTP/1.1 memory per user and HTTP/3 on io_uring are slightly behind 0.2.0
(#93, #94).

### Added

- `http2.tunnel_window` (Zig option and the C ABI JSON key, default 128 KiB):
  the one fixed window and buffer of a WebSocket over HTTP/2, in place of
  the 1 MiB window a stream gets once it reads its body. About 1 MB less
  memory per HTTP/2 WebSocket; raise it for bulk uploads over long round
  trips.
- WebTransport stream urgency: `Stream.setPriority(urgency)`, 0 (most urgent)
  to 7, RFC 9218 classes with round-robin inside each; the default stays 3
  for every stream. C ABI 0.8: `anole_wt_stream_set_priority`.

### Changed

- A WebSocket send to another socket from a task that is in the middle of
  its own batch of buffered messages now waits for the receiver's batch
  instead of costing a TLS record and a `send` each. Sends outside a batch
  are unchanged.
- A batch now continues across a message bigger than the reader window when
  the TLS layer already holds bytes of it.
- A room member's sender and the C ABI's per-socket sender write everything
  queued for a socket and flush once; `anole_ws_send` keeps a burst's bytes
  in one buffer per socket and `anole_ws_publish` makes one copy of the
  message, not three.
- TLS: a connection that receives big messages keeps its 16.5 KiB read
  block while it stays busy (one `recv` per message), `SSL_read` calls that
  could only say "want read" are skipped, the error queue is cleared only
  when it holds something, a large message's records leave together (a
  keyframe in two socket writes, not eight) and a frame header no longer
  becomes a TLS record of its own.
- HTTP/2 WebSocket: a stream's response bytes go straight into a growable
  per-stream queue (freed when idle, a send waits only past 1 MiB queued)
  instead of a fixed 32 KiB ring, the connection's writer is woken for a
  body read only when nghttp2 queued a WINDOW_UPDATE, and the socket reads
  16 KiB at a time.
- The message buffers a WebSocket keeps between messages are capped at
  64 KiB on HTTP/1.1 and HTTP/2, so a socket that once received a keyframe
  does not hold it.
- HTTP/3 receive windows no longer auto-tune past the initial ones
  (`max_window` = `max_data`, `max_stream_window` = `max_stream_data`, was
  six times each): a peer can no longer park up to 6 MiB of unread data per
  stream when the app falls behind. One stream's upload now tops out near
  `max_stream_data` per round trip (about 80 Mbit/s at 100 ms); raise
  `max_stream_data` for more.

### Fixed

- HTTP/3 and WebTransport memory: send and receive queues are shared 4 KiB
  blocks held only while data is unacknowledged or unread (a stream used to
  keep a 64 KiB ring for its whole life, plus 8 KiB reader and writer
  buffers); the request-stream pool keeps 64 streams of 4 KiB (was 256 of 8
  KiB plus rings). A connection's streams hold at most 4 MiB unacknowledged.
- WebTransport writes no longer wait for the peer's acknowledgments below
  1 MiB per stream: a 1080p keyframe larger than the old 64 KiB ring blocked
  mid-write, and audio behind the same lock waited with it.
- Every waiter of an HTTP/3 connection no longer wakes on every packet: a
  stream's reader and writer, and a session's `acceptStream`, `openStream`
  and datagram calls, each wait on their own signal.
- A WebTransport session on the server runs no tasks of its own: capsules are
  parsed as they arrive and the drain is a hook (it was two tasks).
- The WebSocket-over-HTTP/3 and WebTransport CONNECT streams hold up to 1 MiB
  unacknowledged (ordinary responses keep 64 KiB).

## 0.2.0 (2026-10-23)

The API review before the Node and Python bindings: every breaking change
of 0.2 is listed below, and [docs/migrating.md](docs/migrating.md)
has the old -> new table for each area. The C ABI is now 0.7.

### Breaking

- `ServerOptions.server` is gone. Its settings are now flat groups with the
  same names as the C ABI's JSON config: `timeouts`, `limits`, `proxy`,
  `request`, `response` (see the migration table). `errors`, `error_handler`,
  `http2` and `listeners` set inside `.server` used to be ignored without a
  word; there is no such place to put them any more.
- Durations in options are `anole.Duration` (`.fromSeconds(10)`) and lose
  their unit suffix: `restart_timeout_ms` is `restart_timeout`; `window`,
  `idle`, `ttl`, `leeway`, `max_age`, `interval`, `valid_for`, `lifetime`,
  `min_refresh`, `stale`, `retry` and `max_retry` replace the `_ms` and
  `_seconds` fields of the rate limiter, sessions, JWT verification, OIDC,
  the keyring, CORS, tracing and `tls.selfSigned`.
- TLS settings have one shape everywhere: `anole.Cert` (`.fromFiles`,
  `.fromPem`, `.dev_self_signed`) for listener and client certificates,
  `anole.Ca` (`.system`, `.fromFile(path)`, `.dir`, `.fromPem`) for trusted
  CAs, `anole.ClientAuth` for mutual TLS. `alpn_protocols` is `alpn`. The
  `dir` fields are gone (paths are relative to the working directory).
  `http.ClientConfig` is `anole.ClientOptions`, `http.TlsConfig` is
  `http.TlsOptions`. A listener that serves `.dev_self_signed` on anything
  but loopback logs a warning.
- `init`, `listen`, `listenTls`, `run` and `waitReady` return
  `anole.ServerError`, and the certificate reloads `anole.TlsLoadError`:
  named, documented sets you can switch on (`error.AddressInUse`,
  `error.KeyMismatch`, ...). `app.failedListener()` names the listener whose
  port could not be bound.
- `req.setTimeout` takes `?anole.Duration` (`req.setTimeout(.fromSeconds(60))`,
  `null` for none); the old form is `req.setDeadline(std.Io.Timeout)`.
- Every middleware is built with `init(.{ ... })` and takes `Options`
  (`Cors.Options`, `Logger.init(.{})`, `Compress.init(.{})`,
  `MemoryStore.init(gpa, io, .{})`). Struct middleware gets the chain as
  `next` and calls `next.call()`, as function middleware does (was
  `executor.next()`).
- Using a request or response out of order (a second `req.reader()`,
  `res.stream` after `res.body` was set, writing after the head went out)
  returns a named error (`anole.http.MisuseError`, answered 500) instead of
  undefined behaviour in ReleaseFast. `res.writer()` can now fail: add `try`.
- Engine fields of `Request` and `Response` are marked internal with a
  leading `_` (`res.conn`, `req.parser`, `res.headers_written`, ...). Use
  `res.headersSent()`.
- A route marked `anole.noWait` (or `RouteOptions.no_wait`, or a gRPC service
  registered `no_wait`) behind middleware that may wait is now refused at
  startup with a message naming both. Until now it registered and, under
  load, a waiting middleware (a Redis rate limiter, a session store, a JWKS
  fetch) stalled the whole HTTP/2 connection or every HTTP/3 connection on
  the core. Your own struct middleware needs `pub const no_wait = true;` to
  sit in front of `noWait` routes, and a function middleware
  `app.use(anole.noWait(f))`.
- `websocket.Socket`'s internals are `_`-prefixed (`ws.conn`, `ws.closed`,
  ...): use `ws.httpVersion()` and `ws.isClosed()`. WebTransport's
  non-waiting driver calls moved to `Session.Driver` and `Stream.Driver`.
  `Rooms.init(allocator, options)` is the one constructor (`initOptions` is
  gone).
- The graceful drain now waits 10 s by default (was 30 s in Zig; the C ABI
  already used 10 s), the same as Docker's stop grace. Set
  `timeouts.shutdown` for longer.
- WebSocket messages are limited to 1 MiB by default (was 16 MiB; the C ABI
  already used 1 MiB): set `limits.ws_max_message` or the route's
  `max_message_size`. `req.reader()` now stops at `limits.body_max` for
  chunked bodies too (`error.BodyTooBig`, 413); `req.readerLimited(buf, n)`
  takes larger ones.
- C ABI 0.7 configuration: `trusted_proxy_hops`, `trust_forwarded_proto` and
  `trust_forwarded_host` move into a `proxy` group (`proxy.trusted_hops`).
  Timeouts take `null` for none. New keys: `timeouts.read_header_ms`,
  `write_ms`, `idle_park_ms`; request head limits in `limits`; `proxy`,
  `request`, `response`, `http2` and `errors` groups; `http3.address`,
  `port`, `validate_address`, `prefer_v2`, `sockets`,
  `enable_connect_protocol`, `inline_no_wait`; `tls.client_ca_dir` and
  `client_ca_system`. `jwt.leeway_s` is `leeway_ms`, `cors.max_age` is
  `max_age_ms`. Every Zig server option now has a JSON key with the same name
  or is listed in docs/c-abi.md with the reason it has none.
- Outbound requests say `User-Agent: anole/<version>` (was `dusty/0.4.0`);
  `anole.version` is the version.
- Database calls are bounded by 30 s by default: `Options.timeout` on all
  four connectors (it was MongoDB's alone, and off), and the C ABI's
  `databases[].timeout_ms`. A call without a bound used to wait as long as the
  database did, which a stuck database turned into an exhausted pool. Set
  `timeout = null` (`"timeout_ms": 0`) for the old behaviour, or
  `.with(.{ .timeout = .max })` (`ANOLE_DB_TIMEOUT_NONE`) for one call.
  `TxOptions.timeout = null` is the connector's bound, not none.
- Databases: the run-time pair is `table` and `execValues` (was `run`) on
  both SQL connectors, and MongoDB's `with(options).dynamic(ctx, op,
  collection, docs)` takes the context first.
- Databases, one vocabulary: `anole.sqlite.Options`: `busy_timeout_ms` is
  `busy_timeout` (a Duration), `statement_cache` is `statement_cache_size`
  (`u16`), `readers` is `?u32`; `sqlite.Client.execScript` takes a context
  (`execScript(&ctx, sql)`, and `pg.Client.execScript` is new).
  `anole.mongodb.Options`: `max_idle` is `idle_timeout`; `max_connections`
  is `?u32`, null for 100, and 0 (no limit) is refused; `connect_timeout` is
  optional; `tls` is `anole.db.Tls`. Every connector: `name` is optional;
  `max_connections = 0` is refused at init; `tls` is `anole.db.Tls`
  (`ca: ?anole.Ca`, `client_certificate: ?anole.Cert`,
  `insecure_skip_verify`); `Conn.release` takes `*const Conn`. C ABI config:
  `databases[].sqlite.statement_cache` is `statement_cache_size`;
  `databases[].mongodb.max_connections` 0 is refused.
- C ABI: `anole_db_options.timeout_ms = 0` now means the database's
  `timeout_ms`, not "none"; `anole_db_options` grows to 48 bytes and
  `anole_db_result_event` to 104.
- gRPC: `Call.addHeader` and `Call.addTrailer` refuse the protocols' own keys
  (`grpc-*` but `grpc-status-details-bin` in trailers, `connect-*`,
  `trailer-*`, `content-type`, `te`...), as the C ABI did: a handler could
  send a second `grpc-status`. `addHeader` now adds a value instead of
  replacing one, so a repeated key keeps every value. The C ABI refuses
  `grpc-status-details-bin` as initial metadata (it was sent as a header,
  which no client reads).

The migration table is in [docs/migrating.md](docs/migrating.md)
and docs/c-abi.md ("From ABI 0.6").

- Before 1.0 a library serves only code built against the same ABI version,
  major and minor: compare with `ANOLE_ABI_COMPATIBLE(anole_abi_version())`.
  The header used to say a newer minor was enough, which was never true
  under 0.x. Options structs larger than the library knows are refused
  unless the extra bytes are 0, unknown flag bits are refused on every call
  (`anole_db_options.flags` was not checked), and reserved fields in
  `anole_db_value` and `anole_db_options` must be 0.
- Cleanup calls (`anole_handle_release`, `anole_req_abort`, `anole_ws_close`,
  `anole_ws_unsubscribe`, `anole_wt_close`, `anole_wt_stream_reset`,
  `anole_wt_stream_stop`) now return `ANOLE_OK` on a handle whose object is
  already over, closed or released, set no error and are not counted in
  `anole_stats.gone`, so finalizers and `finally` blocks can call them
  blindly. Answer and data calls keep `ANOLE_E_GONE`. A handle of the wrong
  kind, or 0, is now `ANOLE_E_INVALID` on every call (was `ANOLE_E_GONE`).
  New `anole_handle_release(h)` ends any handle the way the application
  giving up would; it replaces `anole_wt_stream_release`.
- Request calls share the `anole_req_` prefix every other family already had:
  `anole_respond` -> `anole_req_respond`, `anole_respond_fd` ->
  `anole_req_respond_fd` (the fd is an `intptr_t`), `anole_stream_start/write/
  write_wait/end` -> `anole_req_stream_*`. `anole_release` is gone:
  `anole_req_fail(r, status, message)` answers an error in the server's
  configured error format (status 0 for 500), `anole_req_abort(r)` drops the
  request without an answer (Zig's `res.abort()`), and `anole_handle_release(h)`
  is the generic cleanup. Constants are grouped by family (`ANOLE_DB_TYPE_*`,
  `ANOLE_DB_F_*`, `ANOLE_GRPC_STATUS_*`, `ANOLE_GRPC_KIND_*`,
  `ANOLE_GRPC_F_FINISH`, `ANOLE_WT_F_*`, `ANOLE_TLS_F_PEM`,
  `ANOLE_SERVER_F_SIGNALS`, `ANOLE_CONSUMER_F_SHARED`, `ANOLE_POLL_F_NOARM`).
  `anole_server_port`'s "one past the last is the HTTP/3 port" is replaced by
  `anole_server_listener(s, i, &info)`, which also gives the address, the UDP
  port, the protocols and, when start failed, which listener and why.
  `anole_server_reload_tls` takes `anole_str` and, with both empty, does what
  `anole_server_reload_certificates` did (removed). WebSockets signal room
  with `ANOLE_EV_WRITABLE`, as every other handle does; `ANOLE_EV_WS_DRAIN`
  (9) is gone. `anole_wt_send_datagram` takes `flags`. Enum-valued parameters
  are `uint32_t`.
- Request records are 128 bytes: `spans_off` says where the header spans
  start (`anole_request_spans` reads it), `peer_cert` is a plain span
  (`anole_request_peer_cert` is gone: `anole_event_str(r, r->peer_cert)`),
  and `timeout_us` and `subprotocol` are new. gRPC call records are 104
  bytes with `metadata_off` (`anole_grpc_metadata(c)`) and `peer_cert`. A
  record's fixed part may now grow at its end; arrays are reached through
  offsets, never `sizeof`.
- `ANOLE_EV_ABORT` now carries an `anole_abort_event`: why
  (`ANOLE_ABORT_CLIENT`, `_DEADLINE`, `_BODY`, `_DRAIN`, `_SERVER`) and what
  the client was sent.
- Event types and handle kinds have one frozen allocation table (docs/c-abi.md,
  `anole.abi.json`): consumers skip types they do not know, obligations come
  only when the configuration asks, numbers are never reused. 40
  `ANOLE_EV_WS_UPGRADE` and 41 `ANOLE_EV_DRAINING` are allocated; handle kind
  6 is a database transaction.

### Added

- `app.listen("3000")` (a bare port) listens on every interface, like
  `":3000"`. A listen address Anole cannot read is now logged with examples.
- `app.rateLimit(.{ .limit = 100 })`, a one-line in-memory rate limiter.
- `anole.websocket.UpgradeOptions.subprotocols` and `.headers`: an endpoint
  that speaks graphql-ws, STOMP or MQTT now echoes the subprotocol the browser
  asked for (browsers fail the connection without it), and the handshake can
  carry a cookie or other headers. `Socket.subprotocol` says which was
  selected. `anole.websocket.isUpgrade(req)` tells a handler it has a
  handshake before it decides.
- `req.paramDecoded(name)`: a route parameter percent-decoded
  (`/users/J%C3%BCrgen` -> `Jürgen`). `req.params` stays raw, as before, and
  now says so.
- `ws.httpVersion()` and `ws.isClosed()`.
- `req.readerLimited`, `req.setDeadline`, `res.headersSent()`.
- `EventStream.comment` (heartbeats), `end` and `draining`.
- `timeouts.write` (30 s) bounds each write once a stream or file body has
  started.
- `anole.Duration`, `anole.Ca`, `anole.ClientAuth`, `anole.ClientOptions`,
  `anole.ServerError`, `anole.TlsLoadError`, `anole.errors`.
- `Compress.Options.brotli_quality`, a per-middleware Brotli quality.
- Databases: `connect_at_start` and `ping_timeout` on MongoDB, `ping_timeout`
  on SQLite, `anole.db.Tls`; `Tx.table`, `Tx.run` and `Tx.with(options)` on
  both SQL connectors; `call.failFmt(code, fmt, args)` in gRPC.
- `Group.grpc` and `Group.grpcWith` register a gRPC service behind a group's
  middleware, for its gRPC calls and its transcoded routes alike; until now a
  transcoded `/v1/...` route skipped a `/v1` group's auth middleware.

- WebSocket handshakes can be decided by the application: `"accept":
  "consumer"` on a websocket route sends each handshake as
  `ANOLE_EV_WS_UPGRADE`, answered with `anole_ws_accept` (a subprotocol,
  extra headers) or refused like any request (401, 403, a body). A route may
  take `handler` and such a `websocket` together, so one app sees every
  request on a path. Auto routes take `"subprotocols"`, and
  `ANOLE_EV_WS_OPEN` says which was selected in the request record's new
  `subprotocol` span. This is what ASGI's `websocket.accept` and
  `websocket.close`, Bun's `server.upgrade()` and graphql-ws clients need.
- Publishes to one topic arrive in the order they were made.

- `include/anole.abi.json`, generated from `src/capi/abi.zig`
  (`zig build capi-abi-json`; checked by `capi-test`): every record with
  offsets, every constant by family, events, handle kinds and error tokens,
  for generated parsers in anole-node and anole-py. `include/anole.schema.json`
  carries `x-anole-abi` and a per-release `$id`.
- `anole_last_error_name()` gives a stable token for the last error
  (`AddressInUse`, `KeyMismatch`, `UnknownKey`...; the full list is in
  docs/c-abi.md and `anole.abi.json`) and `anole_last_errno()` the OS error
  behind it, so bindings can raise `EADDRINUSE` or `OSError(errno)` without
  parsing text. `anole_ws_publish` on a server that is not running answers
  `ANOLE_E_STATE` (was `E_GONE`); a failed `dup` in `anole_req_respond_fd` is
  `ANOLE_E_SYSTEM` (was `E_INVALID`).
- `ANOLE_E_TOOBIG` from `anole_poll` and `anole_poll_wait` now writes an
  `ANOLE_EV_NONE` header whose `len` is the size the next record needs, so a
  binding allocates once instead of doubling.
- `anole_server_open` starts Anole's threads and opens the databases without
  listening, for startup work before traffic (`anole_server_start` still
  opens by itself). `observe.health.checks` declares readiness checks that
  keep `/readyz` at 503 until `anole_server_set_ready` marks them ready;
  `observe.health.listener` serves the health routes on one listener only.
  `anole_server_destroy` on a server that was not drained no longer waits
  for answers only its caller could give: it answers what consumers still owe
  with 503 at once, so it can run on a consumer's thread (Node cleanup hooks,
  Python `atexit`). The log callback belongs to its server and is cleared by
  `anole_server_destroy`.
- In embedded mode Anole's threads block asynchronous signals, so a host's
  SIGCHLD or SIGINT handler never runs on them. A forked child no longer
  inherits a usable server: calls on the parent's server answer
  `ANOLE_E_STATE`, and the child may create its own. `anole_server_start`
  refuses a configuration with more consumers than executors (one would
  never get an event). `anole_consumer_set_wake` lets a restarted worker or a
  new event loop take over a consumer.

- Database transactions: `anole_db_begin` answers with an `anole_db_tx`
  handle; `anole_db_tx_query`/`_exec` run on its connection in order,
  `anole_db_tx_commit`/`_rollback` end it, `anole_db_tx_release` (or
  `anole_handle_release`) rolls back from a finalizer. A transaction is
  bounded as a whole by `timeout_ms` (the database's, 30 s, by default) and
  can be tied to a request. SQLite and PostgreSQL.
- `anole_db_options.req` ties a query to the request or gRPC call it serves:
  it runs on that request's executor, and is canceled (answering
  `ANOLE_E_GONE`) when the request is aborted or passes its deadline.
- `databases[]` takes `timeout_ms` and `errors` (a class to status map, as
  `anole.db.ErrorMap`), and client certificates and `insecure_skip_verify`
  for PostgreSQL, Redis and MongoDB, with the options MongoDB lacked
  (`idle_timeout_ms`, `heartbeat_ms`, `retry_reads`, `retry_writes`,
  `connect_at_start`, `ping_timeout_ms`) and SQLite's `uri` and
  `ping_timeout_ms`; `anole_db_result_event.table` names the table or
  collection of an error.
- `grpc.services[].middleware`: native middleware per gRPC service.

### Fixed

- C ABI: two `anole_ws_publish` calls to the same topic could reach a
  subscriber in the opposite order (they fanned out on different executors).
  Publishes to one topic now arrive in the order they were made.
- C ABI: a fixed-response route behind a JWKS `jwt` middleware ran inline on
  the HTTP/2 reader, where the JWKS fetch could stall the connection; it now
  keeps a task.
- Event streams, streamed responses and file downloads are no longer cut at
  the request timeout (30 s in Zig, `request_ms` + 5 s through the C ABI over
  HTTP/1.1 and tasked HTTP/2 and HTTP/3 streams). Once the head is out, the
  request deadline ends and `timeouts.write` bounds each write the client does
  not take.
- Setting any `http2` option no longer drops the concurrent-stream limit from
  250 to 100.
- `app.tracing()` reads `OTEL_EXPORTER_OTLP_ENDPOINT` and `OTEL_SERVICE_NAME`
  from the environment; it used to need `.process`.
- `iterate` that leaves a transaction open, and a connection from `acquire`
  given back inside one, are now rolled back (and logged) as plain calls
  already were in 0.1.3. A finished SQLite `Tx` fails with `error.Database`
  instead of asserting (undefined behaviour in release builds).
- `Call.fail`, `Call.addTrailer` and `Call.addHeader` copy their strings: a
  message formatted into a stack buffer used to be read after the handler
  returned.
- The C ABI's schema advertised `mongodb+srv://`, which is refused at start;
  it now says so, with the way around it.
- docs/database.md no longer says `.auto` catches a role change made inside a
  function: PostgreSQL does not report `role`; use `.always` for apps that
  switch roles.

- C ABI: `ANOLE_EV_SENT` follows every borrowing call that returned `>= 0`,
  exactly once, zero-length writes included, and is never lost to a full
  queue or a failed allocation (the record is allocated by the call, which
  answers `ANOLE_E_NOMEM` and takes nothing if it cannot). Borrowing calls
  that fail never produce one. On HTTP/2 and HTTP/3 a borrowed whole-response
  body is copied (documented).
- C ABI: a libanole built with Redis or MongoDB but neither SQLite nor
  PostgreSQL refused every `anole_db_query` and `anole_db_exec` with
  `ANOLE_E_UNSUPPORTED`.
- C ABI executors no longer spin a core at 100% while a consumer's queue is
  full: they sleep until the consumer polls. Events (`ANOLE_EV_ABORT`,
  `_WRITABLE`, `_BODY`, `_SENT`) are no longer dropped when the queue is full.

- A server busy with many thousands of connections on one executor let new
  ones in slowly: its accept loop took 128 connections per pass over the
  busy ones (64 once spawn backpressure applied), and a pass takes about
  200 ms at 25,000 connections. The clients still in the backlog waited
  10 s or more for their first answer while those already in were served
  every pass (HTTP/1.1 at 25,000 connections on one CPU: p99 6.3 s, about
  3,800 timeouts). Idle connections waking from parking queued behind the
  same limit (p50 1.6 s). zio's accept and spawn budgets now grow to the
  number of tasks that ran during the last trip to the back of the run
  queue (zio `fast_accept`, which Anole turns on).

- zio: since upstream lalinsky/zio#841, with pinned scheduling a task in the
  overflow queue (one woken by a timer or I/O included) could wait forever
  once more than 256 tasks on one executor kept yielding: the fork keeps the
  ring and its overflow one FIFO queue again. zio is now upstream main
  035d245 merged into the fork, plus that fix.

## 0.1.3 (2026-10-22)

### Security

- `res.sendFile(dir, path, ...)` no longer opens a path outside `dir`. An
  absolute path or a `..` segment (on Windows also a `\`-separated one, or
  a `:`) now fails with `error.BadPathName`, which the server answers with
  404, as static routes already did. Until now a handler that passed request
  input to it, such as `res.sendFile(dir, req.params.get("name").?, .{})`
  or a query parameter, let a client read any file the server process
  could open (`GET /files/../../etc/passwd`). To send a file your program
  names outside the directory, open the directory it is in and pass the
  name relative to that.
- A WebSocket in `anole.websocket.Rooms` now leaves every room it is in
  when it is released (`Socket.deinit`, which `app.ws`, `app.wsCallbacks`
  and the C ABI's sockets run). Until now `Rooms` kept a pointer to the
  socket until the handler called `leave`, so a handler that returned
  without leaving (an early `return` or error before its `defer`, a `close`
  callback that missed a room) left a freed socket in the room, and the
  next broadcast wrote into freed memory: a crash, or memory corruption
  that a client could trigger by joining and disconnecting. `leave` still
  works for leaving earlier.
- A room member closed for not keeping up (`on_full = .close`) now has its
  connection ended (a TCP shutdown over HTTP/1.1, a stream reset over
  HTTP/2 and HTTP/3), so its handler's `receive` ends and its `close`
  callback runs. Until now it stayed open with nothing served to it, for
  ever with the default `timeout`, holding its task and memory.
- C ABI: handle generations started at 1 again for every server, so after
  `anole_server_destroy` and a new `anole_server_create` in the same
  process, a handle kept from the first server (a late answer, a WebSocket
  send, a WebTransport write) was valid against whatever the second server
  held in the same slot: it could answer another client's request with a
  response meant for someone else. The slots of each new server now start
  past every generation an earlier server handed out, so such a handle is
  `ANOLE_E_GONE`.
- Databases (`anole_db_*` in the C ABI, and plain calls on `anole.sqlite`
  and `anole.pg`): a call that left a transaction open, such as a bare
  `BEGIN` or a script that failed before its `COMMIT`, was taken as
  done. On SQLite the shared writer connection stayed inside that
  transaction, so every later write from any request joined it, unseen by
  readers and lost by a later `ROLLBACK` from anyone. On PostgreSQL the
  connection was closed on its way back to the pool and the statements
  meant for the transaction each committed on their own. Such a call is
  now rolled back and fails (class `other`, a 500 by default) with a
  message pointing to `begin`/`transaction`; a whole transaction in one
  call without parameters still works. A transaction API for the C ABI
  comes later.

### Breaking

- C ABI 0.6: bit 0 of every send-type call's flags is `ANOLE_BODY_BORROW`,
  and a call's own flags start at bit 1. `ANOLE_WT_FIN` was 1, the same
  bit as `ANOLE_BODY_BORROW`, so a borrowing `anole_wt_stream_write` (a
  binding's usual "borrow above 64 KiB" helper) silently ended the
  WebTransport stream after its bytes. `ANOLE_WT_FIN` is now 2, in
  `anole_wt_stream_write`'s flags and in `ANOLE_EV_WT_DATA`'s; a borrowed
  write is copied as before and gets its `ANOLE_EV_SENT`; unknown flag
  bits are `ANOLE_E_INVALID`. Action: rebuild against the new `anole.h`
  (a binding built against ABI 0.5 that passes 1 to end a stream now
  borrows instead, and its streams do not end).

### Fixed

- C ABI: `anole_server_drain`, `anole_server_reload_certificates` and
  `anole_server_reload_tls` called from another thread while the server
  stopped could reach the server after its run thread had freed it (the
  server lived on that thread's stack), a use-after-free in the host
  process. The header promises these calls from any thread; they now
  either act on a server that is still serving or answer as documented
  (`ANOLE_OK` for a drain once the server is stopping, `ANOLE_E_STATE`
  for a reload), and a stop waits for a reload under way before it frees
  the server. `anole.h` states the rule: any thread, between
  `anole_server_create` and `anole_server_destroy`.
- C ABI: two routes of the configuration that the router cannot tell
  apart (the same method and path twice, two parameter names at one
  position, a method route less specific than an any-method one, or a
  route on a path Anole serves itself, such as the metrics path) made
  `anole_server_start` panic, which aborted the host process (Node,
  Python). `anole_server_start` now answers `ANOLE_E_CONFIG`, and
  `anole_last_error` names the routes. Zig's `app.get` and friends still
  panic on a conflict, at registration.

## 0.1.2 (2026-10-22)

### Breaking

- `anole.pg.Options.reset_session` is now an enum, `.auto` by default:
  a connection going back to the pool is reset only when what it ran may
  have changed its session (`SET`, `set_config(..., false)`, `SET ROLE`,
  temporary tables, advisory locks, `LISTEN`, cursors `WITH HOLD`,
  `lastval()` after an `INSERT`, `DO`/`CALL`, or a setting the server
  reports changed), with just the statements that undo it; `PREPARE`,
  `DEALLOCATE`, `DISCARD ALL` and `LOAD` close the connection. 0.1.1 reset
  every connection on every release, which cost about a fifth of the
  requests per second on pooled reads. Action: `true` becomes `.always`
  (or keep the default), `false` becomes `.off`; in the C ABI's
  configuration, `"reset_session"` takes `"auto"`, `"always"` or `"off"`.
  Use `.always` if server-side functions change session state, since
  `.auto` judges from the SQL text (docs/database.md, Session state).

### C ABI

- `anole_db_*` with SQLite (additions to ABI 0.1): databases from the
  configuration (opened at start with an `init` script), queried without
  blocking the caller;
  each answer is an `ANOLE_EV_DB_RESULT` record (column names and typed
  cells, or changes and the last rowid) with the caller's `user_data`.
  Per-query timeout, coalescing and the TTL result cache with tags and
  `anole_db_invalidate`; failures carry their class, the status Anole would
  answer and the database's detail. `anole.sqlite`'s `table` and `run`
  are the Zig side: rows and parameters known only at run time
  (`anole.sqlite.Value`).
- `anole_db_*` with PostgreSQL: a `"postgres"` database (`url`, `sslmode`,
  `ca_file`/`ca_pem`, pool bounds and timeouts, `init`), the same calls,
  options, answers and error classes. TLS is checked by default
  (verify-full for a server on another host); a CA given in the
  configuration can't be turned off by the URL. Cells come in PostgreSQL's
  text format but for bool, integers, floats and bytea, each with its
  column's type OID (`anole_db_cell.db_type`, formerly `reserved`) for a
  binding's own type parsers; `ANOLE_DB_BOOL` is a new value and cell type.
  `timeout_ms` cancels the statement on the server.
- `anole.db.Value`, `Table` and `Changes` are shared by the SQL connectors
  (`anole.sqlite`'s are now these); `anole.pg` gains `table` and `run` for
  rows and parameters known only at run time, and `Options.sslmode`.
- `anole_db_*` with Redis and Valkey: a `"redis"` database (`url`,
  `ca_file`/`ca_pem`, pool bounds and timeouts). A command is `sql` (its
  name and fixed words) plus parameters as binary-safe arguments;
  `anole_db_query` answers with the reply as a tree of cells in preorder
  (`ANOLE_DB_ARRAY`, `ANOLE_DB_MAP` and `ANOLE_DB_ERROR` are new cell
  types), `anole_db_exec` with an integer reply as `changes`. Coalescing
  and the result cache apply to read commands.
- `anole.redis`'s `Query.reply` sends a command known only at run time
  (`[]const []const u8`), through the cache for read commands; the result
  caches copy types that hold themselves (a reply tree).
- C ABI 0.3: `anole_db_*` with MongoDB: a `"mongodb"` database (`url`, `database`,
  `ca_file`/`ca_pem`, pool and selection timeouts). `sql` names the
  operation and the collection (`"find orders"`): find, findOne,
  aggregate, countDocuments, insertOne, insertMany, updateOne, updateMany,
  replaceOne, deleteOne, deleteMany, and runCommand; parameters are BSON
  documents in the drivers' order, options under the command's names.
  Answers are rows of `ANOLE_DB_BSON` documents (a new cell type), a count,
  or the driver's write result; `anole_db_exec` gives the count changed.
- `anole.mongodb.dynamic`: those operations named at run time with BSON
  arguments; `aggregate` caches a `bson.Array` pipeline that only reads.
- C ABI 0.2: a gRPC server whose methods are implemented by the consumer
  (Node, Python, C). A `"grpc"` configuration section names the services
  (with their descriptors, a `FileDescriptorSet`, or a method list); Anole
  serves gRPC over HTTP/2, gRPC-Web, Connect (GET too) and JSON
  transcoding, with framing, gzip, deadlines, per-call limits and
  `grpc.health.v1`, and the consumer gets `ANOLE_EV_GRPC_CALL`,
  `ANOLE_EV_GRPC_MESSAGE` and `ANOLE_EV_GRPC_HALF_CLOSE` with messages as
  protobuf bytes and answers with `anole_grpc_send_headers`,
  `anole_grpc_send`, `anole_grpc_send_wait`, `anole_grpc_finish` and
  `anole_grpc_read` (credit for request messages);
  `anole_grpc_health_set` sets health statuses. Unary and server-streaming
  calls that arrive whole over HTTP/2 are answered with no task, as
  `no_wait` routes are. JSON goes through upb (protobuf's C runtime,
  BSD-3-Clause, built from the protobuf 36.2 release), linked with
  `-Dgrpc`. grpc-go's interop client passes its 14 cases against a C
  implementation of the test service (`tests/capi/grpc_interop.c`). See
  docs/c-abi.md#grpc.
- C ABI 0.4: WebTransport, a `"webtransport"` route (HTTP/3) that hands
  sessions to a consumer. Events `ANOLE_EV_WT_OPEN` (the CONNECT request),
  `_WT_STREAM`, `_WT_DATA`, `_WT_STREAM_RESET`, `_WT_STREAM_STOP`,
  `_WT_DATAGRAM`, `_WT_DRAIN`, `_WT_CLOSE` (20-27); handles `anole_wt` and
  `anole_wt_stream`; calls `anole_wt_open_stream`, `anole_wt_stream_write`
  (`ANOLE_BUSY`, then `ANOLE_EV_WRITABLE`), `anole_wt_stream_reset`,
  `anole_wt_stream_stop`, `anole_wt_stream_release`,
  `anole_wt_send_datagram` (a bounded queue that drops the oldest),
  `anole_wt_max_datagram`, `anole_wt_close`; `anole_stats` gains
  `wt_sessions` and `wt_datagrams_dropped`; `anole_has_feature("webtransport")`.
- C ABI 0.5: TLS extras, mutual TLS per listener (`tls.client_auth`
  `"none"`/`"request"`/`"require"` with `client_ca_file` or
  `client_ca_pem`, HTTP/3 included); the client's certificate (DER) in
  request records (`ANOLE_REQ_PEER_CERT`, `peer_cert`, which replaces the
  reserved word, and `anole_request_peer_cert`), also on WebSocket and
  WebTransport opens; `anole_server_reload_tls` swaps in new certificate
  files or PEM (`ANOLE_TLS_PEM`) for every TLS listener and HTTP/3, and
  SIGHUP reloads with `ANOLE_SERVER_SIGNALS`; the configuration gains
  `trust_forwarded_proto`, `trust_forwarded_host` and a listener's
  `proxy_protocol_from`. `anole_server_reload_certificates` answers
  `ANOLE_E_STATE` (was `ANOLE_E_SYSTEM`) when no listener has TLS.
- `anole.webtransport.Session` and `Stream` gain calls that never wait
  (`tryAccept`, `tryOpen`, `takeDatagram`, `trySendDatagram`, `tryRead`,
  `tryWrite`, `sendError`, with `generation`/`waitChange`), for code that
  runs a session from one task.

### Fixed

- C ABI: a program linked against `libanole.a` with dead-stripping
  (`-Wl,-dead_strip`, or `zig cc -O1` and Zig's release links) crashed on
  macOS when its first TLS listener started: the packed object lost the
  symbol flags that keep BoringSSL's assembly together, so the linker cut
  it apart. The flags are restored when libanole is packed.
- C ABI: on x86_64 Linux, a program or extension linked against
  `libanole.a` with GNU ld got an executable stack (the packed object had
  no `.note.GNU-stack`); glibc 2.41 refuses to load such an extension.
  The note is added when libanole is packed.
- C ABI: a publish (`anole_ws_publish`) could overtake an
  `anole_ws_subscribe` made before it, since the subscription is applied
  on the socket's executor and the publish fans out from another, so a
  socket that had just subscribed could miss it. A publish now waits for
  the subscriptions taken before it.
- C ABI: after an error answer, `anole_last_error` could still show the
  text an earlier call left (an `ANOLE_E_GONE` read as "invalid
  argument"). Every negative answer now sets its own text.
- WebTransport: a one-way stream that arrived whole (its data and its end)
  before its session was established on the receiving side was dropped,
  so a server that opened a stream right after accepting the session could
  lose it; such a stream is now kept for the session.

### Clients

- The server's client (`anole.client(req)`, `app.client()`) no longer
  closes and redials connections when many handlers call one upstream at
  once. Its pool kept 8 idle connections in all, so with 32 requests in
  flight to one host every round closed the rest and dialed them again;
  the connections' buffers churning through the allocator grew a server's
  memory without end (Sharkbench's web workload: 19 to 39 MB in a few
  minutes, at a steady 33k req/s). Now:
  - Each executor has a pool of its own, as the database connectors do,
    so a connection stays on the executor whose requests use it.
  - `ClientConfig.max_idle_per_host` (256) bounds the idle connections to
    one host and `max_idle_connections` (1024, was 8 and a `u8`) those in
    all, per executor's pool. A pool never holds more than were in flight
    at once.
  - `ClientConfig.idle_timeout` (90 s, as Go and hyper) closes connections
    that sat idle that long, from a task per pool that runs only while
    connections are idle; a shorter `Keep-Alive: timeout` still wins.
  - A pooled connection's arena keeps at most 32 KiB of its last response
    (it kept all of it, however big).
  - `ServerOptions.client` sets the server's client's `ClientConfig` (the
    pool, timeout, CAs, HTTP/2); it had only the defaults.
  - `Client.dials` counts the connections a client opened. Breaking:
    `client.pool` is now `client.pool()` (the calling executor's pool).

### HTTP/3

Fixes from the QUIC interop runner's matrix (Anole's server against all
15 client implementations).

- Path validation after a NAT rebinding or a migration: both
  PATH_CHALLENGE probes of a round now carry the same data (xuckless/ngtcp2
  patch). Clients that answer only the latest challenge on a path (quinn,
  picoquic, s2n-quic) answered the second probe only; validation still
  succeeded, but observers that check the first challenge (the interop
  runner's rebind-port and rebind-addr cases) did not see it answered.
- The flush no longer holds (up to 1 ms, for the answers of the requests
  a batch started) when the batch carried 0-RTT requests or completed the
  handshake: the server's handshake flight, the ACK of the client's 0-RTT
  packets and HANDSHAKE_DONE go out at once.
- After a NAT rebinding, the first packet to the client's new address is
  now always the PATH_CHALLENGE (xuckless/ngtcp2 patch): while pacing held
  data back, an ACK the client's packets called for went out to the new
  address first.
- A NAT rebinding during the handshake: the server now follows the
  client to its new address once a packet from there authenticates and is
  new (xuckless/ngtcp2 patch), instead of sending to the old address while
  ignoring the new one until the handshake timed out. On Linux, with one
  UDP socket per core, a client's Initial and 0-RTT packets are now
  steered by the first byte of the connection ID the client chose, not by
  its address and port, so its packets from a new port reach the
  endpoint that holds its connection rather than starting a second one.
- A client whose first Initial reached the server without the start of
  its ClientHello got a Retry, and if it resent its whole ClientHello
  before that Retry arrived, the resent copy started a second connection
  beside the one the Retry led to. Such an Initial now gets a Retry again
  (the endpoint remembers its last 64 Retries for 10 s).
  `h3.Stats.retries` counts the Retries sent.
- `Http3.prefer_v2` (default true, as before): false keeps clients that
  offer QUIC v2 beside v1 on v1. The interop server now moves clients to
  v2 only in the runner's v2 case.
- The h3 client: `ConnectOptions.quic_v2` offers QUIC v2 beside v1, and
  `ClientConnection.quicVersion()` reports the version in use.
- Interop runner endpoint only (`hq_interop_root`): the server takes
  "hq-interop" or "h3" in the order the client lists them (msquic offers
  hq-interop first and speaks HTTP/0.9).

## 0.1.1 (2026-10-22)

### Security

Changes that need action or alter behaviour are also collected under
Breaking below.

#### HTTP/3 and WebTransport

- HTTP/3: long-header packets whose connection ID is longer than QUIC
  allows (20 bytes), and Version Negotiation packets sent to the server,
  are dropped before any lookup. Previously one such datagram could crash
  the process. Every deployment with HTTP/3 on should upgrade; no
  configuration change is needed.
- HTTP/3 server: the request head's size (64 KiB, as advertised in
  SETTINGS) and field count (`request.max_header_count`) are enforced as
  the fields arrive; a larger head is answered 431. Before, the whole head
  was kept in memory however large it was.
- HTTP/3 server: cookie fields sent separately are joined with "; " and
  other repeated request fields are all kept, as over HTTP/1.1. Before,
  only the last of each was kept, which could drop or shadow a session
  cookie.
- WebTransport: a peer's stream that is reset before it names its session
  is now freed. A peer's streams now hold its stream credit until the
  handler releases them (before, credit came back as soon as a stream
  ended, even if it was never accepted), and at most 100 streams each way
  wait to be accepted per session. A peer that opens streams a handler
  does not accept now waits for credit instead of growing server memory.
- HTTP/3 server: a new connection that is given up right after its first
  datagram (for example because that datagram also carried an error) no
  longer frees state that a 0-RTT request started from the same datagram
  still uses. Only servers with `early_data` on were affected.
- HTTP/3 server: a request the client resets now keeps counting against
  `max_streams_bidi` until its handler returns. Before, its stream credit
  came back at once, so handlers of reset requests could pile up past the
  limit (the HTTP/3 form of HTTP/2's "rapid reset").
- HTTP/3: `http3.hq_interop_root` (the QUIC interop runner's HTTP/0.9 file
  server, which bypasses the router and middleware) is refused with
  `error.HqInteropNotAllowed` unless the program's root file declares
  `pub const anole_hq_interop = true;`. Breaking only for programs that
  set it.

#### HTTP/2 and HTTP/1.1

- HTTP/2: a stream refused before it reached a handler (a header list past
  `max_header_list_size`, or one nghttp2 rejects) is freed when it closes;
  it used to be kept until the connection ended, so one connection could
  hold memory without bound. A peer whose streams keep being refused is
  sent GOAWAY(ENHANCE_YOUR_CALM) past `http2.refused_stream_burst` (100,
  refilled at `refused_stream_rate`, 10 a second).
- HTTP/2: a response whose handler has returned must be sent within
  `timeout.request` (or `timeout.keepalive` when that is off); a peer that
  gives it no flow-control window gets the stream reset, and a connection
  whose peer stops reading is closed after one write blocks that long.
  Such streams used to be held, and graceful drains to wait, indefinitely.
- HTTP/2: the raised body windows of one connection's streams share
  `http2.reading_window_budget` (16 MiB), so a connection with many uploads
  at once no longer takes 1 MiB per stream without bound. docs/server.md
  now sizes HTTP/2 memory per stream.
- HTTP/2: a request's repeated header fields are all kept (they used to
  replace each other), and cookie fields sent separately are joined with
  "; ", so no cookie is lost. `:authority` is the request's host; a `host`
  field that names another host gets 400.
- HTTP/1.1 requests without a `Host` field, and requests with two, get 400
  (RFC 9112). `server.request.require_host = false` accepts them again.
- A streamed response with a `Content-Length` no longer writes past that
  length: the write fails with `ContentLengthMismatch` (now part of
  `StreamingBodyWriter.Error`) and the connection is closed after the
  response. **Breaking:** `res.header`/`res.addHeader` refuse
  `Transfer-Encoding` and `Connection` (`error.InvalidHeaderName`); use
  `res.keepalive = false` to close the connection. A second
  `Content-Length` from `addHeader` replaces the first.
- A request body with broken framing (chunked) or a corrupt gzip/deflate
  coding is answered 400 and logged at `debug`, instead of 500 at `err`.
  Reading it fails with the new `error.MalformedBody` (was the parser's
  `InvalidChunkSize`/`ParseFailed`/... or zlib's `CorruptInput`).
- HTTP/1.1: the rest of a request body a handler left unread is drained
  only until the request's deadline, and at most `timeout.keepalive` (10 s
  when that is off); a request already past its deadline is not drained
  and its connection closes. A handler that lifted its timeout, or caught
  the timeout's error and returned, let a slow client hold the connection
  indefinitely.
- Static files: a file modified after the year 9999 no longer crashes the
  server while formatting `Last-Modified`; the date is capped at 9999.
- `anole.Server` answers 425 Too Early to unsafe requests marked
  `Early-Data: 1` on every server, not only when HTTP/3 is on, so a proxy
  that accepts TLS early data in front of an HTTP/1.1 or HTTP/2 server no
  longer gets replayable POSTs through. `app.use(anole.early_data.Guard{})`
  is no longer needed (it is harmless).

#### PROXY protocol and forwarding headers

- PROXY protocol v2: a header whose TLV length is near 65535 is refused
  instead of crashing the process (or, in ReleaseFast, reading past a
  buffer). Only listeners with `proxy_protocol = true` were affected.
- PROXY protocol listeners take `proxy_protocol_from`, a list of networks
  in CIDR notation allowed to send the header; connections from other
  peers are closed. Optional; recommended when the port is reachable by
  more than the load balancer.
- `trusted_proxy_hops`: only the selected `X-Forwarded-For` entry is parsed,
  so a malformed entry the client added no longer makes the proxy's address
  the client's; a selected entry that is not an address reports `0.0.0.0`.
- **Breaking:** `X-Forwarded-Host` is honoured only with the new
  `server.trust_forwarded_host = true`. `X-Forwarded-Proto` stays on with
  `trusted_proxy_hops` and can be turned off with
  `trust_forwarded_proto = false`. Make sure the proxy overwrites both.

#### TLS

- TLS listeners offer only ECDHE key exchange with AES-GCM or
  ChaCha20-Poly1305 over TLS 1.2 (BoringSSL's default also allowed RSA key
  exchange and CBC with SHA-1). TLS 1.2 clients that support none of these
  can no longer connect. Docs now state that revocation (CRL, OCSP) is not
  checked and that `.dev_self_signed` certificates are CAs for development
  only.
- Mutual TLS: a TLS session resumes only under the client-auth settings
  (CAs and mode) it was verified under, on TCP and QUIC listeners, and a
  certificate reload that changes them no longer carries the ticket keys
  over. Removing a client CA and reloading now stops clients whose
  certificates it vouched for from resuming with older sessions.

#### Clients (HTTP, HTTP/2, HTTP/3, gRPC)

- HTTP/2 client: a graceful GOAWAY from the server no longer ends the
  connection at once; the streams it covers finish. A stream released
  after a GOAWAY is reset and freed once the session has closed it, never
  while the session can still reach it.
- HTTP/2 and HTTP/3 clients: a response's header fields are bounded by the
  new `ConnectOptions.max_header_list_size` (64 KiB, advertised to the
  server), and at most five informational (1xx) responses may precede the
  final one. Past either the stream fails with `error.HeadersTooLarge` or
  `error.TooManyInterimResponses` (new members of `StreamError`). The HTTP/2
  client also reads a final response that follows a 1xx correctly now.
- HTTP client: a URL whose path or query holds a space, a control
  character or a byte past 0x7f is refused with `error.InvalidUrl`, for
  `fetch`, redirects, WebSocket upgrades and HTTP/2 alike, instead of being
  written into the request line. Percent-encode such bytes; URLs that
  carried raw UTF-8 now fail (breaking).
- HTTP client redirects: across origins the `Referer` is only the origin
  (browsers' default policy); a 307 or 308 that would carry the body to
  another host is not followed, and its response is returned (breaking for
  callers that relied on it; `ClientConfig.check_redirect` can allow it).
  New: `ClientConfig.check_redirect` (follow, stop or fail each redirect)
  and `ClientConfig.deny_private_addresses` (refuse loopback, private,
  link-local and similar addresses, after DNS, on every hop). Redirects are
  followed in a loop, so the stack no longer grows with `max_redirects`.
- HTTPS client: a response body delimited by the end of the connection
  (no Content-Length, not chunked) now fails with
  `error.TlsConnectionTruncated` when the TLS connection ends without
  close_notify, instead of being returned as complete.
- TLS clients: the cache of trust stores built from CA bundles and the
  HTTP/3 session-ticket cache are keyed by SHA-256 of their contents, so
  two different CA sets or client identities can never share an entry.
- gRPC client: a call takes at most `Channel.max_received_bytes` (64 MiB,
  `CallOptions.max_received_bytes` per call) of response messages in all,
  then is canceled with RESOURCE_EXHAUSTED, so a server streaming without
  end cannot grow the caller's arena without bound. Response frames are read
  and inflated outside the arena and freed once decoded. Behaviour change
  for clients of streams that send more than 64 MiB.

#### JSON, gRPC and transcoding

- `anole.json.parse` / `readBody`: a whole-number float just past the range
  of an integer field (such as `9223372036854775808.0` for an `i64`) is
  refused as `error.Overflow` (400 from `readBody`) instead of stopping the
  process. No configuration change.
- `anole.json.parse`: input nested deeper than the new
  `ParseOptions.max_depth` (128) fails with `error.NestingTooDeep`, which
  only a type that contains itself can reach, and `YYJSON_READ_INSITU` in
  `ParseOptions.flags` is ignored (the input is read-only). `json.Error`
  gains `NestingTooDeep` (breaking for exhaustive switches).
- gRPC, gRPC-Web, Connect and transcoded routes: protobuf decoding is
  hardened (zig-protobuf with Anole's patches): messages and groups nest at
  most 100 levels, string and bytes lengths are checked against the input
  before memory is allocated for them, and Timestamps with an out-of-range
  month, day or time are refused. Connect and gRPC-Web JSON request
  messages nested deeper than 100 levels fail the call. Such requests fail
  with INTERNAL (INVALID_ARGUMENT, 400, on transcoded routes) instead of
  stopping the process or allocating up to 2 GiB. No configuration change.
- JSON transcoding: a query parameter can no longer override a field the
  path template sets when the template names it by its JSON name
  (`{bookId}`) and the query by its proto name (`?book_id=`), or the other
  way around. The path's value stands, as documented. No configuration
  change.
- gRPC: new per-registration limits (`RegisterOptions`). `read_timeout`
  (default 30 s) bounds how long a request message may take to arrive,
  which a call without `grpc-timeout` used not to bound at all;
  `max_received_bytes` (default 64 MiB) bounds what one call receives in
  all, since decoded messages stay in the call's arena; `max_call_duration`
  (default none) caps every call. A message frame's memory now grows with the
  bytes that arrive instead of being allocated in full from its 5-byte
  header, and frames are freed once decoded. Transcoded routes read the body
  under the server's request timeout before the call's deadline applies.
  Behaviour change: a client-streaming call that receives more than 64 MiB
  in all now fails with RESOURCE_EXHAUSTED; raise `max_received_bytes` for
  such services.
- JSON transcoding: a binding with a `body` answers 415 to a non-empty body
  whose `Content-Type` is not `application/json` (or `+json`). Breaking for
  clients that post JSON with another content type.
- gRPC: `Call.addTrailer` refuses names that are not metadata keys and
  values that are not printable ASCII (base64 text under a `-bin` name) with
  `error.InvalidMetadata`, so client data echoed into a trailer cannot add
  trailer lines in gRPC-Web. New `Call.addBinaryTrailer` encodes raw bytes.
  Breaking for handlers that passed raw bytes or upper-case names.

#### WebSocket and Server-Sent Events

- **Breaking:** WebSocket and WebTransport handshakes from a browser page of
  another origin are refused with 403. `UpgradeOptions.allowed_origins` and
  `webtransport.AcceptOptions.allowed_origins` default to `.same_origin`
  (the request's own host and port); list other origins with
  `.{ .list = &.{"https://app.example.com"} }`, or `.any` for endpoints that
  do not rely on cookies. Clients that send no `Origin` are not affected.
  C ABI WebSocket routes take `"origins"`. Apps whose pages connect from
  another origin must list it. See docs/websocket.md#origins.
- WebSocket over HTTP/1.1: the handshake must be a GET with a
  `Sec-WebSocket-Key` of 16 bytes in base64 (RFC 6455 §4.2.1); anything else
  is not upgraded.
- WebSocket over HTTP/1.1: a control frame whose header claims more than
  125 bytes, or that is fragmented, is refused (close 1002) before its
  payload is waited for, on callback sockets too; control-frame payloads no
  longer take memory from the message being assembled. No configuration
  change needed.
- WebSocket over HTTP/2 and HTTP/3: RSV1 on a control frame or a
  continuation is refused (close 1002) when permessage-deflate is in use; a
  ping or pong over 125 bytes from the handler fails with
  `error.LargeControlFrame`; a close goes out once even when two tasks
  close at the same time, and a frame cut short ends sending.
- WebSocket `Rooms`: a broadcast no longer waits for any member. It queues
  the message once for every member, and each member's own task sends its
  queue in order on the socket's executor. A member's queue is bounded
  (`Rooms.Options.max_queued_bytes`, 1 MiB); a member whose send has been
  stuck while its queue is full is closed (`on_full = .close`, the default,
  after `close_after_ms`) or skips messages (`.drop`). `broadcast` now
  returns for how many members the message was queued. New:
  `Rooms.initOptions`. Joining a room twice is one membership, so one
  `leave` always ends it.
- permessage-deflate buffers no longer come from the request's arena, which
  is not thread-safe over HTTP/1.1, so a broadcast compressing for a socket
  from another executor cannot corrupt it. The docs now say that
  `req.arena` and `call.arena` are not thread-safe.
- Server-Sent Events: a bare CR in event data now ends a `data:` line, as
  LF and CRLF already did (in `send` and in `startSend`'s writer, also when
  a CRLF is split across two writes). Before, data relayed from one user
  could add `event`, `id` or `retry` fields to the events other users got.
  No configuration change needed.

#### Sessions, cookies and auth

- `setCookie` refuses a `path` or `domain` containing `;` or a control
  character (`error.InvalidCookiePath`, `error.InvalidCookieDomain`), so a
  value taken from a request cannot add cookie attributes.
- Session cookies: `cookie_opts` of `anole.session.Config` and of
  `anole.http.middleware.Session.Config` is now `SessionCookieOpts`, whose
  every field defaults to the safe value. Setting one field (say
  `.{ .same_site = .none }`) used to reset the others to plain cookie
  defaults: no `HttpOnly`, no `Secure`, no `Path`. Breaking: the type
  changed and has no `max_age` (the middleware sets it); struct literals
  keep compiling.
- `anole.http.middleware.Session` (the HMAC-signed cookie): every cookie
  now carries a signed expiry (`max_age`, else the new `lifetime`, 24 h,
  renewed while the session is in use), and the signature covers the
  cookie's name. Cookies signed before this release are no longer accepted
  (users sign in again); no configuration change needed.
- Server-side sessions: a request that loaded a session before it was
  destroyed (a logout, `regenerate` from another request) no longer writes
  it back when it ends. The middleware now writes a session only when the
  request changed it, and only if it still exists (`Store.update`, Redis
  `SET ... XX`), and renews an unchanged one with `Store.touch` (Redis
  `EXPIRE`). `Store.VTable` has the two new optional entries; a custom store
  without them falls back to `load` + `save`, so implement them.
- `MemoryStore` sweeps expired sessions as new ones are written, and holds
  at most `max_entries` (100,000 by default, `MemoryStore.initOptions`);
  before, sessions created and never seen again (anonymous visitors, CSRF
  tokens on a login form) stayed in memory for good.
- `anole.session.regenerate` also drops the session's CSRF token, so a
  token from before a sign-in is not valid after it. Both session
  middlewares refuse a `__Host-`/`__Secure-` cookie name that their
  `cookie_opts` do not satisfy (`error.CookiePrefixMismatch`); docs/auth.md
  recommends `__Host-anole_session` in production.
- JWT: `Keyring.verify` (and so `RequireJwt` with a keyring) refuses a
  policy without an `audience` (`error.AudienceRequired`, 500 from
  `RequireJwt` with the fix in the log), since a provider's keys also sign
  tokens for its other clients. Action needed if you verify keyring tokens
  without an audience: set `.audience`, or `.allow_any_audience = true` for
  keys that sign for your application alone. New `Policy.typ` (e.g.
  `"at+jwt"`) checks the header's `typ`, and `Policy.require_iat` makes
  `iat` mandatory.
- JWKS `Keyring`: while the provider can't be reached, keys past their TTL
  stay in use for `stale_seconds` (24 h), and failed fetches back off
  (`retry_seconds` 5, doubling up to `max_retry_seconds` 300). Before, an
  outage failed every request with 503 and turned each one into another
  fetch. No configuration change needed.
- OIDC: ID tokens must carry `iat`; `azp`, when present, must be the
  `client_id` (before, it was checked only with several audiences); the
  token request no longer follows redirects (a 307/308 would have carried
  the code and client secret on); `Provider.discover` refuses non-`https`
  issuers and endpoints (`error.InsecureEndpoint`, loopback `http` aside).
  `Identity` gains `issuer`: key accounts on `(issuer, subject)`, as
  docs/auth.md now says.
- Rate limiting: `ratelimit.clientAddress` groups IPv6 clients by their /64
  (`clientAddressPrefix(bits)` for another prefix), so a client with a
  /64 no longer gets a bucket per address. `MemoryLimiter` never evicts a
  throttled bucket to make room for a new key (a full table sends new keys
  to a shared overflow bucket instead), and forgets an idle key only once
  its bucket has refilled; before, a stream of fresh keys, or waiting
  `idle_ms` on a long window, reset a client's limit. docs/auth.md's API key
  example now keys on the verified owner, not the raw header. Rate-limit
  keys of IPv6 clients change; no configuration change needed.
- `auth.apikey.generate` and `session.devKey` take their bytes from the
  operating system (`std.Io.randomSecure`) and fail rather than fall back
  to a weaker source; `apikey.generate` can now return
  `error.EntropyUnavailable`.

#### Response cache, request IDs, logs and metrics

- Response cache: requests with a TLS client certificate bypass it like
  those with `Authorization`/`Cookie`/`X-API-Key`, and the new
  `ResponseCache.Options.cacheable` predicate refuses others per route.
  docs/routing.md now warns up front that an answer depending on anything
  else (an app-specific header, the client's address) must be excluded
  through `credential_headers` or `cacheable`. Check your cached routes.
- `RequestId` with `trust_incoming` keeps an incoming ID only if it is 1 to
  128 of `[A-Za-z0-9._:-]` (before: any visible ASCII), and the JSON access
  log escapes `request_id`, `trace_id` and `span_id`: a client-chosen ID
  could add or override fields in the JSON line.
- Access logs (`observe.AccessLog`, `middleware.Logger`) leave the query
  string out by default (`log_query = true` keeps it), since queries carry
  sign-in codes, reset tokens and API keys. `access_log.format` drops it
  too; `formatLine` takes the option. Log consumers that parsed the query
  out of `path` need `log_query`.
- `app.metrics(.{ .listener = "admin" })`, `app.health(.{ .listener = ... })`
  (and `Registry.serveOnListener`, `Health.Options.listener`) serve
  `/metrics`, `/healthz` and `/readyz` on one named listener only, 404
  elsewhere. Without it they are on every listener, as before;
  docs/observability.md now says how to keep them off the public port,
  since they name routes, errors, databases and failing checks.

#### Databases

- **PostgreSQL connects to a remote server with `verify-full` when no
  `sslmode` is given (breaking).** A server on this machine (loopback, Unix
  socket) still gets `prefer`. Action: a server reached by a name or
  address its certificate does not carry, or signed by a private CA, now
  fails to connect; set `sslrootcert` (or `Options.tls.ca`), or set
  `sslmode` explicitly (`require` encrypts without checking, `disable`
  sends plain text). The log says which.
- **PostgreSQL sends the password in clear text or as MD5 only to a
  verified server or one on this machine (breaking).** Action, only for a
  server that still asks for `password` or `md5` over the network: move
  it to SCRAM-SHA-256, verify it, or allow the method with
  `require_auth=md5`. `require_auth` and `channel_binding` (SCRAM-SHA-256-PLUS,
  used whenever the server offers it over TLS) are new URL parameters.
- PostgreSQL connections are reset when they go back to the pool, so
  session settings, roles, temporary tables and advisory locks from one
  request never reach another (`Options.reset_session`, on; no extra round
  trip). No action needed.
- A CA set in code (`tls.ca` for PostgreSQL and Redis, `Options.tls` for
  MongoDB) can no longer be switched off by the URL or the environment:
  `sslmode=disable|allow|prefer`, `ssl_cert_reqs=none`, `tls=false` and
  `tlsInsecure`/`tlsAllowInvalid*` are refused there, and logged as
  warnings everywhere else.
- The PostgreSQL client checks message lengths and every value of a
  result row before decoding it, refuses `LISTEN` channel names over 63
  bytes, and checks SCRAM's server nonce and iteration count; MongoDB's
  SCRAM caps the iteration count at one million, and Redis refuses replies
  nested deeper than 32 levels. A malformed answer now fails the call and
  closes the connection instead of crashing the process. No action needed.
- A date or time column beyond what `anole.db.Time` holds (PostgreSQL and
  SQLite) fails that read instead of crashing. No action needed.
- SQLite limits expression depth to 1000 again (it was unlimited), and a
  `file:` path is a SQLite URI only with `Options.uri = true` (breaking
  for paths that relied on it; action: set `.uri = true`).
- A database URL whose password holds `/` or `?` no longer shows the
  password in logs, and MongoDB's connection-string errors no longer quote
  parts of the string. No action needed, but percent-encode such
  passwords.
- `exec` with no arguments runs every statement in its SQL (PostgreSQL,
  SQLite); the docs now say so: never build that SQL from input.

#### Process, startup, CI and examples

- With `ServerOptions.process` set, the server keeps systemd's `NOTIFY_SOCKET`
  for itself and takes it out of the environment that programs started by
  handlers inherit (a restart passes it to the new process). Sockets
  inherited through `LISTEN_FDS` are checked to be listening TCP/unix (or,
  for `h3`, UDP) sockets; anything else stops the start with
  `error.InheritedSocketMismatch`. A CPU quota that does not fit 32 bits no
  longer stops the start.
- `anole.panic` (`pub const panic = anole.panic;` in the root file; the
  examples and libanole use it): a panic is written as one error line with
  its stack trace through the log function, then the process aborts. The
  server logs its build mode at start and warns when it is ReleaseFast or
  ReleaseSmall; `addApp` warns at build time for those modes (the build is
  not refused).
- CI: a Release checks workflow runs h2spec, Autobahn, the HTTP/3 checks,
  the QUIC interop runner, gRPC interop and the C ABI suite against
  ReleaseFast builds, and the bundled C libraries under sanitizers, at every
  release tag. Actions are pinned by commit; downloads in the sanitizer
  script and the Python test packages are checked by hash.
- Examples model the safe patterns: `examples/rest` (and the
  getting-started guide) read the API key from `API_KEY`, keep its SHA-256
  and compare in constant time instead of a hard-coded key compared with
  `std.mem.eql`; `examples/observe` serves `/metrics`, the health routes and
  its `/maintenance` switch on a loopback-only admin listener (the next
  port) instead of the public one.

#### C ABI (code new since 0.1.0, listed above under C ABI)

- C ABI: a made-up WebSocket handle, a file length past the end of the file
  (`anole_respond_fd`), and a request body read after the request was
  answered are now refused (`ANOLE_E_GONE` / `ANOLE_E_INVALID`) instead of
  reaching memory they should not. No configuration change needed.
- C ABI: publishes still being fanned out to a topic are bounded (64 per
  executor, and the larger of 16 x `limits.ws_high_water` and
  2 x `limits.ws_max_message` bytes); past that `anole_ws_publish` returns
  `ANOLE_E_AGAIN` and sends nothing. A publish larger than
  `limits.ws_max_message` is refused (`ANOLE_E_INVALID`). Bindings should
  handle `ANOLE_E_AGAIN` from publish. Topics use `Rooms`' per-member
  queues (above), each bounded by `limits.ws_high_water`, so a subscriber
  that stops reading holds up no publish.
- C ABI configuration: `limits.inline_body_max` and `limits.ws_max_message`
  are capped at 1 GiB (larger values are a configuration error).
- C ABI configuration: a `jwt` middleware with `jwks_url` needs `audience`
  (or `allow_any_audience: true` for keys that sign for this application
  alone); without it the configuration is refused.
- C ABI configuration: a fixed (`respond`) route's headers are checked when
  the configuration is read: `Connection` and `Transfer-Encoding` (the
  server's own) and invalid names or values are refused there, instead of
  failing every request to the route.
- C ABI: replies and trailers naming `Connection` or `Transfer-Encoding`
  are refused with `ANOLE_E_INVALID` (the request is still owed), instead
  of those headers being dropped without a word.
- C ABI: WebSocket messages waiting for a consumer are bounded per executor
  in bytes (the larger of 16 x `limits.ws_high_water` and
  2 x `limits.ws_max_message`), not only in count, so clients cannot make a
  slow consumer's queue hold `limits.queue` whole messages.

### Breaking

Each item is described under Security above.

- Server: `res.header`/`res.addHeader` refuse `Transfer-Encoding` and
  `Connection` (use `res.keepalive = false`); HTTP/1.1 requests without
  exactly one `Host` get 400 (`request.require_host = false` restores the
  old behaviour); `X-Forwarded-Host` needs `trust_forwarded_host = true`;
  a malformed request body reads as `error.MalformedBody`.
- `http3.hq_interop_root` needs `pub const anole_hq_interop = true;` in the
  root file.
- TLS 1.2 listeners accept only ECDHE with AES-GCM or ChaCha20-Poly1305.
- HTTP client: URLs with raw spaces, control characters or non-ASCII bytes
  in the path or query fail with `error.InvalidUrl`; a 307/308 that would
  carry the body to another host is not followed. `StreamError` gains
  `HeadersTooLarge` and `TooManyInterimResponses`.
- JSON: `json.Error` gains `NestingTooDeep`.
- gRPC: a call receives at most 64 MiB in all on the server
  (`RegisterOptions.max_received_bytes`) and on the client
  (`Channel.max_received_bytes`); `Call.addTrailer` refuses invalid
  metadata (use `addBinaryTrailer` for raw bytes); transcoded bindings with
  a `body` answer 415 to a non-JSON `Content-Type`.
- WebSocket and WebTransport: handshakes from another origin get 403 unless
  listed in `allowed_origins`; `Rooms.broadcast` returns the number of
  members it queued for.
- Sessions: signed session cookies from 0.1.0 are refused (users sign in
  again); `cookie_opts` is now `SessionCookieOpts`; custom session stores
  should implement `Store.VTable.update` and `touch`.
- Auth: a JWKS `Keyring` policy needs an `audience` (or
  `allow_any_audience = true`); OIDC discovery refuses non-`https`
  endpoints; `apikey.generate` can return `error.EntropyUnavailable`;
  rate-limit keys of IPv6 clients are their /64.
- Logs: access logs leave the query string out unless `log_query = true`;
  incoming request IDs outside `[A-Za-z0-9._:-]` are replaced.
- Databases: PostgreSQL defaults to `sslmode=verify-full` for remote servers
  and sends clear-text or MD5 passwords only to a verified or local server;
  SQLite treats `file:` paths as URIs only with `Options.uri = true`.
- `examples/rest` reads its API key from the `API_KEY` environment variable.

### C ABI (ABI 0.1)

- `libanole`, Anole as a C library for the language bindings
  ([docs/c-abi.md](docs/c-abi.md)): `include/anole.h`, `zig build capi`
  (`libanole.a`, one object with every bundled C library and only `anole_*`
  exported, packed with Zig alone; `libanole.{so,dylib}`; `anole.dll` on
  Windows). A JSON configuration (`include/anole.schema.json`) sets
  listeners, limits, native routes (fixed answers, static files, the
  response cache, health and metrics) and middleware (request ID, access
  log, compression, CORS, JWT, rate limiting); consumer routes hand requests
  to a consumer thread that polls batches of events and answers by
  generation-checked handle: whole responses (copied or borrowed), files,
  streams with trailers, request bodies read without blocking, WebSockets
  with topics. Deadlines, aborts and lost wakes are Anole's to handle.
- Detached responses in the HTTP core: an HTTP/2 or HTTP/3 request that
  arrived whole is answered later with no task waiting
  (`Response.detach`); middleware opts in with `detach_safe` (every
  built-in one that runs before the handler does). The request and response
  stay on the reader's stack unless the handler detaches. On h2c a consumer
  route serves 2.0x the requests per second at one executor and 1.48x at
  four (M2 Pro, local).

### Server

- Listeners on every interface without a family are dual-stack (#57):
  `listen(":3000")`, `listenTls(":443", ...)` and `address = ""` in the
  options bind one socket on `::` with `IPV6_V6ONLY` off, taking IPv6 and
  IPv4 clients alike, and their HTTP/3 endpoint follows (a QUIC client that
  resolves `localhost` to `::1` without falling back now connects). So do
  the per-core `SO_REUSEPORT` sockets, the per-core HTTP/3 sockets and their
  connection-ID steering, and the sockets a SIGUSR2 restart opens. Where the
  system has no IPv6 (or on Windows) they bind `0.0.0.0`. An explicit
  `"0.0.0.0"` stays IPv4 only and `"::"` keeps the system's default.
  Breaking: `":3000"` meant `0.0.0.0` before.
- IPv4-mapped client addresses (`::ffff:127.0.0.1`) are reported as plain
  IPv4 in `req.remote_address`, from the socket, `X-Forwarded-For` and the
  PROXY protocol alike, so logs and rate-limit keys see one client one way.
  `anole.http.unmapIpv4` does the same for other addresses.
- `http.Listener.ipv6_only` and `anole.http.listenIp` set `IPV6_V6ONLY` on
  a listener of your own; `checkAddressFree` takes it as a second argument.

### Databases

- `.cache = .{ .ttl, .keep_empty = false }` serves an empty result without
  keeping it (#58): `optional`'s null (a Redis nil) and `all`'s zero rows,
  so cache-aside sees the value as soon as the store is filled, with no
  `invalidateQuery` per miss. The default (`true`) keeps them as before.
- `anole.db.lastSource(req)` says where the last `.cache` or `.coalesce`
  call made with the request got its answer: `.cache`, `.coalesced` or
  `.database` (for an `X-Cache: HIT|MISS` header). A `*anole.db.Ctx` keeps
  it in `last_source`.

### Windows, as a development target

- `zig build -Dtarget=x86_64-windows` builds the library, the examples and
  the tests with every feature, and a `windows` CI job runs `zig build test`
  on Windows, and examples/hello and examples/full serve requests there
  (HTTP/1.1, h2c, HTTPS with HTTP/2). The `cross` job also
  builds every preset and edge flag combination for x86_64-windows.
- BoringSSL builds without its assembly there (NASM syntax), nghttp2,
  ngtcp2, nghttp3, zlib-ng, zstd, Brotli and hiredis get their Windows
  settings, and ngtcp2 uses its own socket address types
  (`NGTCP2_USE_GENERIC_SOCKADDR`), since mingw's `sockaddr_in6` does not
  translate.
- Compiled out on Windows: per-core `SO_REUSEPORT` sockets, HTTP/3
  connection-ID steering, UDP batching and control messages (ECN,
  `IP_PKTINFO`), listener hand-off and SIGUSR2, SIGHUP reloads,
  `LISTEN_FDS`, `sd_notify` and idle parking. Ctrl-C drains the server.
  Tests of those parts are skipped there with the reason. See
  [docs/server.md](docs/server.md#windows).
- Listeners on Windows bind without `SO_REUSEADDR`, which there would let
  another socket take a port in use.
- The examples read their arguments with `args.iterateAllocator`, which
  works on Windows too.

## 0.1.0 (2026-10-21)

The first release: one server core for REST, WebSockets, gRPC and
WebTransport over HTTP/1.1, HTTP/2 and HTTP/3, with TLS, auth, database
connectors and observability, on Zig 0.17 for macOS and Linux.

### The HTTP core is Anole code

- The HTTP/1.1 server, router, middleware, client, WebSocket and HTTP/2
  engine, which came from lalinsky/dusty through Anole's fork, now live in
  `src/http/core` (MIT, attributed in every file and in THIRD_PARTY_NOTICES).
  Anole no longer fetches a `dusty` package. `anole.http` is the core, and
  `anole.http.core` the whole core module for what it does not re-export.
- Its tests run in `zig build test` (`zig build dusty-test` is gone; `zig
  build core-test` runs them alone), on a certificate made at build time
  instead of a committed key, and its fuzz targets run with Anole's under
  `zig build test --fuzz`.
- The fork's vendored nghttp2 1.69.0 copy is dropped (Anole always built its
  own nghttp2), and llhttp is compiled once instead of once per feature
  combination.

### Server

- Memory per connection: each task's stack reserves 1 MiB by default
  (`Options.max_stack_size`, was zio's 8 MiB), about 2 KiB of page tables
  per open connection instead of 4. An idle TLS connection holds no
  ciphertext buffer (a 1 KiB stash, blocks borrowed from a per-thread pool
  while records are in flight) and BoringSSL sheds its handshake
  configuration: about 20 KB per idle TLS connection instead of 29 on Linux.
  The request-buffer pool gives back, every 5 s, the sets a burst of
  connections left unused, and a WebSocket's reply batching shares one
  backstop task per executor instead of one per socket: a busy pipelining
  WebSocket holds about 34 KB instead of 43.
- Idle connections park: an HTTP/1.1 connection that has had nothing to
  read for `timeout.idle_park` (1 s, null turns it off) ends its coroutine
  and waits as a heap object whose socket its executor watches (a readiness
  poll in a zio `CompletionQueue` that one driver task per executor owns);
  its next request starts a coroutine on the same executor. Keep-alive deadlines, the drain and the stop cover parked
  connections. `app.wsCallbacks(path, Callbacks)` serves a WebSocket
  through `open`/`message`/`close` callbacks, and over HTTP/1.1 such a
  socket parks the same way between messages (`Response.adopt` in the
  HTTP core hands the connection over to it after the handshake).
- A request waiting in its handler holds about 6 KB instead of 14: its
  head, its arena's first chunk and the set's header share one page (sets
  are carved page-aligned from slabs; a trimmed one gives its pages back
  and is reused), the request's and the response's header tables start at
  16 entries and grow to their limits, a buffered body's first segment is
  taken when the body is written, and the write buffer comes from a pool of
  its own at the response's first write and goes back once it is out. What
  a request takes from its arena beyond the set's 10 KB goes back when it
  ends rather than staying with the set. `res.addHeader` adds a header
  that may repeat (`Vary`); adding to `res.headers` directly is limited to
  its current room.
- A WebSocket holds less (cgroup per socket, 10k sockets, Linux): an
  upgraded HTTP/1.1 connection keeps one page of its request (the head the
  handler can still read, beside the arena's first chunk) and reads frames
  into the rest of that page; its writer borrows a pooled buffer only
  while it has frames waiting (a small frame sent at once is built on the
  stack), so a quiet or echoing socket holds none. A callback socket gives
  its request buffers back right after the handshake instead of when it
  first parks. A `ws.next()` socket 32 to 22 KB idle or busy (TLS 37 to
  27); a callback socket 36 to 18.5 KB during a connect burst, 22 to 15 KB
  busy, 7.8 to 3.9 KB parked. Over HTTP/2 and HTTP/3 a socket's two frame
  buffers are 4 KB each instead of 16.
- `anole.App` (`Server(void)` with `init(gpa, options)`) and `app.listen(":3000")`
  / `app.listenTls(":443", .fromFiles("cert.pem", "key.pem"))` in Go's address
  notation (`":3000"` is every interface). `listenTls` adds HTTP/3 with
  `Alt-Svc` when it is built in (`Options.listen_tls_http3`). Without
  `http`/`https` in the options, the listeners are set up by `listen`,
  `listenTls` or `run`, hand-off, `sd_notify` and `waitReady` included.
  `anole.Cert.fromFiles` / `fromPem`.
- Several listeners: `Options.listeners`, beside `http` and `https`, each
  with its own address or unix socket, TLS certificate (listeners naming the
  same one share it), protocols (`http1`, `http2`: ALPN over TLS, h2c on
  cleartext; `http3` on one TLS listener) and name. One process can serve
  e.g. HTTP/1.1 + h2c, TLS HTTP/1.1 only, h2c only and TLS h2 + HTTP/3 on
  four ports. Names go into `LISTEN_FDNAMES` for socket activation and
  SIGUSR2 restarts, and to handlers as `req.listener.name`;
  `anole.onlyOn(name)` keeps a group's routes to one listener (an admin
  port). Certificate reloads cover every TLS listener, all or none.
  `Alt-Svc` now goes out only on the TLS listener HTTP/3 serves the port of
  (no longer on cleartext responses, where browsers ignore it). The HTTP
  core's `Listener` gains `http1` (off: HTTP/2 only) and `name`.
- The open-file limit: `init` raises the soft RLIMIT_NOFILE to the hard one
  (as Go does; `Options.raise_fd_limit`), and `max_connections` defaults to
  what that limit allows less a reserve for other descriptors (64, 8 per
  executor, the listening sockets, and an eighth of the limit), instead of
  10,000. An explicit `max_connections` still wins; 10,000 on Windows.
  `anole.http.fd_limit`.
- One line per subsystem, owned by the server: `app.grpc(pb.Service,
  handlers)` (a struct literal, a namespace, or methods on a value; gRPC,
  gRPC-Web, Connect and transcoded routes), `grpcHealth()` (NOT_SERVING on
  drain), `metrics(.{})`, `health(.{})`, `tracing(.{})`,
  `staticDir(prefix, path, .{})` and `ws(path, handler)`.
- Plain `(req, res)` handlers on a `Server(App)`; function middleware
  (`fn (req, res, next: anole.Next) !void`, or `anole.func(f)`) in `use`,
  `group` and the new `with` (middleware for some routes, no prefix).
- `anole.noWait(handler)` marks a handler (and its route's middleware) as
  never waiting: on HTTP/2 its whole requests run on the connection's reader
  without a task, the responses to one read in one write; on HTTP/3 on the
  endpoint task, right after the packet that completes them. gRPC takes it per
  registration: `app.grpcWith(Service, impl, .{ .no_wait = true })` for
  unary methods.
- `anole.client(req)` / `app.client()`: the server's pooled outbound HTTP
  client, with inline headers and `response.json(T, allocator)`.
- `anole.Server(Ctx)`: one call sets up the zio runtime (one pinned executor
  per core, connections never leave the core that accepted them), the
  listeners, SIGINT/SIGTERM handling and a graceful drain with a hard
  deadline.
- HTTP/1.1 on the HTTP core: a segment-trie router with path parameters
  and wildcards, nested groups, middleware, keep-alive and pipelining,
  per-phase timeouts and body limits, static files with ranges, ETags and
  precompressed variants, and no allocation per request on a warm
  connection.
- HTTP/2 on nghttp2 1.70.0 (with an RFC 9113 strictness patch), over TLS
  through ALPN and over cleartext with prior knowledge, on the same router;
  streaming bodies, trailers, two-phase GOAWAY on drain. A client's
  RST_STREAM, or a lost connection, cancels the stream's handler. h2spec
  passes every case in strict mode, over h2c and TLS.
- HTTP/3 on ngtcp2 1.25.0 (from Anole's fork xuckless/ngtcp2, see the
  migration entry) and nghttp3 1.18.0 (from Anole's fork xuckless/nghttp3,
  which can send the SETTINGS WebTransport needs): the same handlers over QUIC,
  `Alt-Svc`, Retry, stateless reset, QUIC v2, ECN, PKTINFO, GSO and GRO on
  Linux, per-request timeouts, a GOAWAY drain and mutual TLS. The QUIC interop runner
  passes every server case it was given against ngtcp2's and quic-go's
  clients. Breaking: `http3.idle_timeout_ms` is `http3.idle_timeout`, a
  `std.Io.Duration` (30 s by default), as the HTTP/3 client's is.
- HTTP/3 0-RTT, opt-in (`http3.early_data`), after RFC 8470: GET, HEAD and
  OPTIONS from early data run at once, marked `Early-Data: 1`; other methods
  wait for the handshake, which a replay never completes.
  `anole.early_data.TooEarly` answers 425 on routes that want no early data
  at all, and with HTTP/3 on every route answers 425 to unsafe requests a
  proxy marked `Early-Data` (`anole.early_data.Guard`). Session resumption works without
  it. The interop runner's `resumption` and `zerortt` cases pass.
- HTTP/3 connection migration: clients may move to a new address or port;
  the server validates the path, answers on it (closing included), hands
  out a new token when the IP address changed, and reports the new address
  to handlers. The ngtcp2 fork fixes a migration right after a NAT
  rebinding, which stock 1.25.0 closed with CONNECTION_ID_LIMIT_ERROR.
- HTTP/3 handshakes under loss: a server PTO retransmits both Initial
  packets of a ServerHello that needs two (a post-quantum key share), so a
  client that lost the second is not sent the first again and again (an
  ngtcp2 fork patch).
- HTTP/3 on every core on Linux: one SO_REUSEPORT UDP socket and endpoint
  per executor (`http3.sockets`, one per executor by default; macOS keeps
  one). The server's connection IDs name their endpoint in one byte, and a
  classic BPF program on the socket group (Linux 4.5+) steers each datagram
  to its connection's socket, across migrations too; a datagram that lands
  on another endpoint's socket all the same is passed on to its owner and
  handled there. Endpoints share one TLS context (tickets and 0-RTT work on
  any core), the token and stateless-reset key, and the drain. The UDP port
  is probed before the group binds, as TCP's is, and a SIGUSR2 restart hands
  every socket over in order.
- WebTransport over HTTP/3, draft-02 (what Chrome, Edge and Firefox speak):
  `app.webtransport(path, handler)` or `anole.webtransport.accept` give a
  session with streams both ways in either direction, datagrams (RFC 9297),
  `close(code, reason)` and a drain (DRAIN_WEBTRANSPORT_SESSION, then a
  close). The HTTP/3 client opens sessions too (`openWebTransport`).
  Checked against aioquic both ways, and in the interop runner's
  WebTransport mode against flupke (all seven cases); the browser images
  have not been run yet. A session ends only through its CONNECT stream's
  reader, so a peer that closes its session and then its connection at
  once counts as `.peer`, with its code, in `closeInfo()`.
- TLS through BoringSSL, built from source by Zig: TLS 1.3 and 1.2, ALPN,
  mutual TLS (with the acceptable CAs named in the request, and the client's
  certificate for handlers through `req.peerCertificate()` on HTTP/1.1,
  HTTP/2 and HTTP/3), stateless session tickets, close_notify on graceful closes, and a development
  certificate generated in memory (`.dev_self_signed`).
- Certificate reload without a restart: `Server.reloadCertificates()`, also
  on SIGHUP, and `Server.setCertificate(cert)` for new PEM or files. The
  HTTPS listener and HTTP/3 switch together; connections already open keep
  their certificate, session tickets from before still resume, and a reload
  that fails changes nothing.
- Response compression with zstd or gzip (zlib-ng) by the client's q-values,
  and compressed request bodies.
- Brotli responses (`Content-Encoding: br`, google/brotli 1.2.0) with
  `-Dbrotli`, on in `web` and `full`: the Compress middleware and
  `res.compress` pick `br` by the client's q-values, after zstd and before
  gzip on a tie (`Accept-Encoding: gzip, br` gets `br`). Buffered and
  streamed bodies, flushes included. Quality 5 by default
  (`ServerConfig.response.brotli_quality`, `res.brotli_quality`): 10-15%
  smaller than gzip on JSON of a few KB. The encoder's large blocks, and
  zlib-ng's deflate state for a buffered gzip body, are cached per executor
  (at most 4 MiB, trimmed when idle) instead of mapped and unmapped per
  response or kept in each connection's arena. Precompressed `.br` files
  are served as before.
- The PROXY protocol (v1 and v2) and `X-Forwarded-*` from trusted proxies.
- Zero-downtime restart on SIGUSR2 (the new process inherits the listening
  sockets, HTTP/3's UDP sockets included; HTTP/3 connections are closed and
  reconnect), systemd socket activation, and systemd's readiness protocol
  (`READY=1`, `RELOADING=1`, `MAINPID=`, `STOPPING=1`) without libsystemd.
- `anole.Server` conveniences: `static`, `embedded` and `query` routes;
  `group(prefix, .{ ... })` and `use` copy their middleware and the server
  calls its `deinit`; `middleware(value)` for one copy shared by several
  groups. `Options.http` defaults to none when `https` is set (HTTP on
  127.0.0.1:8080 only when neither is). Anole's zio defaults to pinned
  scheduling, so `zio_options` is optional, and declaring work stealing is a
  compile error. A second `Server` on a thread that has one fails with
  `error.ServerAlreadyOnThread` instead of an assertion in zio.
  `Server.waitReady` returns `run`'s error when the server stops before it
  is listening (a certificate that will not load, a port in use) instead of
  waiting for good; a restarted process tells its predecessor it is serving
  only once it really is.
- A response can carry 64 headers (`response.max_header_count`), no longer
  capped by the request's `max_header_count` (32).
- An opt-in blocking pool (`Options.blocking`, `anole.blocking.run`):
  CPU-heavy or blocking calls run on zio's thread pool, capped at a set
  number at once, while the request's executor goes on serving.

### Handlers, errors, JSON and CORS

- Errors that carry a status: a handler or middleware returns
  `error.Unauthorized` for a 401, `error.TooManyRequests` for a 429,
  `error.ServiceUnavailable` for a 503; any standard 4xx or 5xx counts, by
  its `std.http.Status` tag in PascalCase or its RFC 9110 phrase.
  `anole.errorStatus(err)` says which.
- `res.fail(status, message)`: the status and a body in place of anything
  written before, `{"error":"..."}` for a request that takes JSON and text
  otherwise. `Options.errors` (`.auto`, `.json`, `.text`) sets that for the
  whole server, the server's own 404, 405 and error answers included.
- `Options.error_handler`, a plain function that answers handler errors
  without a `Ctx`, and `anole.defaultError(req, res, err)`, the default
  answer, for it or an `uncaughtError` to fall back on.
- `req.param(name)` and `req.queryParam(name)`: a path parameter and a
  query-string value by name (short for `req.params.get` and
  `req.query.get`).
- `req.bind(T)`: the JSON body as a `T` in the request's arena, unknown
  fields ignored, 400 when it is missing (`error.MissingBody`) or does not
  fit (`error.InvalidJsonBody`); `req.bindWith(T, options)` takes
  `std.json`'s options. `res.json(value)`; `res.jsonWith(value, options)`.
  `anole.json.readBody` keeps the same contract on yyjson.
- Request locals: `req.setLocal(key, value)` and `req.local(T, key)`, typed
  values a middleware hands to the handler. `anole.auth.claims(req)`,
  `anole.auth.subject(req)` and `anole.auth.apikey.owner(req)` read what
  `RequireJwt` and the API key middleware verified.
- `anole.middleware.Cors.init(.{})` works out of the box: any origin, the
  common methods, the request headers the browser asks for, a 600 s max
  age. Origin lists (echoed with `Vary: Origin`), `credentials` (refused
  with every origin allowed), `expose`. A `Cors` inside a group answers the
  preflights for the group's routes: an `OPTIONS` to a path whose routes are
  for other methods runs the middleware of the route it asks about.
- A port another process already listens on is `error.AddressInUse`, logged
  with the address, rather than shared through `SO_REUSEPORT`; connections
  in `TIME_WAIT` do not count, and inherited sockets are not checked.
- Startup and logs: one line per listener as it starts, with its scheme and
  protocols (`listening on https://127.0.0.1:8443 (HTTP/2, HTTP/1.1,
  HTTP/3)`); the HTTP core logs under `anole`, `access` and `anole_h2`
  itself, so `anole.logFn` is no longer needed; no per-request debug line;
  `anole.std_options` quiets zio's thread lines and Anole's debug lines; a
  TLS file that cannot be read is logged with its path. `zio_options` is
  gone from the quick start (it was already optional).
- Breaking:
  - `std.json`'s error names (`SyntaxError`, `UnknownField`, `MissingField`
    and the rest) are no longer answered 400: JSON that fails to parse
    anywhere but the request body is a 500. The body helpers (`bind`,
    `json`, `jsonValue`, `anole.json.readBody`) fail with
    `error.InvalidJsonBody` instead, and `bind` and `readBody` with
    `error.MissingBody` for no body. An `uncaughtError` that matched the old
    names should match these.
  - `req.json(T)` ignores unknown fields, as `bind` does.
  - `res.json(value, options)` is `res.jsonWith(value, options)`;
    `res.json(value)` takes no options.
  - `Cors.init` no longer returns an error union (drop the `try`), `origin`
    is optional, and `max_age` is a number of seconds (`?u32`, 600 by
    default) instead of a string.
  - An `OPTIONS` request to a path with routes for other methods runs that
    route's group middleware before the 405.
  - The HTTP core's log scopes are `anole` (was `dusty`), `access` (was
    `dusty_access`) and `anole_h2` (was `dusty_h2`); a `log_scope_levels`
    entry naming `.dusty` should name `.anole`.
- A response cache: `anole.cached(.{ .ttl }, handler)` for one route, or
  `app.responseCache(.{})` (`anole.middleware.ResponseCache`) for several
  through `with`, `group` or `use`. Answers to `GET` (and `HEAD` from a
  kept `GET`) with a cacheable status and a body in memory are kept per
  executor and served without running the handler; never one that sets a
  cookie or says `no-store`, `no-cache` or `private`, and not for requests
  that carry credentials unless `.authenticated`. `Cache-Control`'s
  `s-maxage` or `max-age` sets how long, `Vary` is honoured, and
  `invalidate(.all)` or `.{ .path }` reaches every executor at once.

### WebSockets

- RFC 6455 over HTTP/1.1, RFC 8441 over HTTP/2 and RFC 9220 over HTTP/3
  behind one `anole.websocket.upgrade`, permessage-deflate, and a rooms
  helper for broadcast. Autobahn passes every case; RFC 9220 is checked
  against aioquic's client.
- A receive that fails on the client's account sends the matching close
  code first (1009, 1007 or 1002) on every HTTP version.
- A drain closes open sockets with 1001 (going away) and ends them as soon
  as their clients answer, rather than at `timeout.shutdown`;
  `Socket.draining()` tells handlers why, `close_on_drain = false` leaves it
  to them, and `req.drain` lets any long-lived handler watch for the drain.
- `Rooms.broadcast` sends outside the lock: a slow member holds up only the
  broadcasts that include it.
- RFC 8441 and RFC 9220 sockets are logged, measured and traced as 101,
  like HTTP/1.1 upgrades.
- `app.ws(path, handler)` with `Socket.next()` (text and binary messages,
  null on close): an echo endpoint is one loop; a plain request gets 426.
- Breaking: `Rooms.init(allocator)` takes no `Io` (it comes from the first
  socket to join), so the rooms can be made before the server.

### gRPC

- Server and client over HTTP/2: all four call modes, deadlines, metadata,
  status in trailers, gzip, and handlers canceled when the client resets the
  call. grpc-go's interop client passes 14/14 cases against Anole and Anole's
  client 11/11 against grpc-go, each over h2c and TLS; grpc's
  `tools/http2_interop` server checks run too.
- Responses are gzipped only when the request was (grpc-go's rule);
  `RegisterOptions.response_compression` = `.accepted` gzips whenever the
  client accepts it, `.never` never.
- `registerWith` options per registration: the request message limit
  (`default_max_message_size`, 4 MiB, by default) and data for the handlers.
  A handler's own error reaches the client as UNKNOWN "Application error
  processing RPC" and is logged on the server, rather than sent by name.
  `Call.addHeader` returns `error.HeadersSent` once the response has started.
  `Call.requestCompression()`, `protocol()` and `codec()` say how a call
  came in; the server's own state is in `call.impl`, not part of the API.
  `anole.grpc.Status` and `Code` are the one place for statuses.
- gRPC-Web and Buf's Connect protocol on the same routes, including Connect's
  GET form for methods marked `NO_SIDE_EFFECTS`, and the `grpc.health.v1`
  service (`anole.grpc.Health`, one registry per instance).
- JSON transcoding from `google.api.http` annotations: the same
  registration adds REST routes (`get`/`put`/`post`/`delete`/`patch`,
  `custom`, `additional_bindings`), with the full path template syntax
  (`{field=a/*/b}`, `**`, nested fields, `:verb`), `body` (`*` or a field)
  with the rest from query parameters, `response_body`, errors as
  google.rpc.Status JSON under the matching HTTP status, and a server
  stream as one JSON array sent element by element. JSON through
  zig-protobuf's generated proto3 mapping. `RegisterOptions.transcode =
  false` leaves the routes out.
- Connect's JSON writes a oneof's member as a field of the message, as
  protojson does; it was nested under the oneof's name.
- The tasks of a streaming call run on the stream's own executor.
- `addProtoGen` for an application's build.zig: protoc and the Zig generator
  are pinned and built by `zig build`, nothing to install;
  `google/api/annotations.proto` and `http.proto` come with Anole.
- `addApp(b, .{ .name, .root_source_file, .protos })` makes an application's
  build.zig one call, and `addProtoModule` generates a `.proto`'s module in
  the cache as part of `zig build` (no separate step, nothing committed).

### Clients

- Outbound HTTP/1.1 and HTTPS (the HTTP core's client on BoringSSL), an
  HTTP/2 client and an HTTP/3 client, usable from handlers through `req.io`.
  The HTTP core's client speaks HTTP/2 too when a server picks it
  (`ClientConfig.http2 = true`).
- One set of TLS options for all three: the system trust store by default
  (loaded once), a CA file, directory or PEM in memory, client certificates
  for mutual TLS from files or memory, and
  `insecure_skip_verify` for tests.
- The HTTP/2 and HTTP/3 clients share their names (`ClientConnection`,
  `Stream`, `Header`, `ConnectOptions`, `RequestOptions`, `StreamError`,
  `version()`), a `connect_timeout` and a per-request `timeout` that ends in
  `error.Timeout`, and options of one name and type where they mean the
  same (`stream_window` and `max_data`, both `u31`; the stream window's
  default is 64 KiB over HTTP/2, which allocates it per stream, and 256 KiB
  over HTTP/3). Options only one protocol has say so: HTTP/2's optional
  `tls` (h2c without it) and `body_bytes`, HTTP/3's `idle_timeout` (a
  `std.Io.Duration`), `session_cache`, `early_data`, `webtransport` and
  `early`. `Stream.readError()` and `writeError()` say what a `ReadFailed`
  or `WriteFailed` was.
- Breaking: their `tls.root_ca` bundle is now `tls.ca` (an
  `anole.http.TlsCa`, the system store by default, where it trusted nothing
  before); `tls.certificate = .{ .cert_pem, .key_pem }` is
  `tls.client_certificate`, the HTTP core's shape (`.pem = .{ .cert, .key }` or
  `cert_path`/`key_path`); the HTTP/3 client's `handshake_timeout_ms` is
  `connect_timeout`.
- The HTTP/3 client resumes sessions from an `anole.h3.SessionCache`, sends
  0-RTT when asked (`early_data`), and sends again what a server refused in
  early data; `rebind` moves a connection to a new socket (a migration).

### Auth, state and limits

- JWS/JWT verification with one pinned algorithm per key (an HMAC secret
  shorter than its hash verifies nothing, `error.WeakKey`) and JWKS
  keyrings that fetch outside their lock, one fetch at a time; a bearer-token
  middleware (`anole.auth.RequireJwt`) with RFC 6750 errors, scopes and
  required claims (`required_claims`, `sub` by default), the verified token
  handed to the handler through the request's locals (`claims`, `subject`),
  never through the session; OIDC sign-in as a relying party (PKCE, Google
  and Apple presets); CSRF tokens; Argon2id passwords, hashed on the
  blocking pool when there is one; API keys from `X-API-Key` or
  `Authorization: Bearer ak_...` (the prefix tells them from JWTs), their
  owner in the locals (`apikey.owner`); RBAC with roles from the
  application's state.
- The clients these use are the server's: `Keyring.init(gpa, io, client,
  url)`, `oidc.Provider.discover(gpa, client, issuer)`,
  `RelyingParty.finish(arena, io, client, ...)` and
  `observe.trace.Exporter.init(gpa, io, client, options)` take the
  `anole.Client` that `app.client()` and `anole.client(req)` return.
- Sessions in memory or Redis/Valkey, and sealed cookie sessions
  (`anole.session.Middleware`, the one session middleware;
  `anole.middleware` has none); `anole.session.regenerate` issues a new
  session ID at sign-in. A cookie session needs a key: `Middleware.init`
  returns `error.SessionKeyMissing` for none or all zeros, there is no
  default. `anole.session.keyFromBase64` reads one from configuration, and
  `devKey(io)` makes a random one for development, with a warning. The
  HTTP core's signed-cookie session (`anole.http.middleware.Session`)
  refuses keys shorter than 32 bytes (`error.WeakSessionKey`).
- Rate limiting with token buckets in memory or Redis and a 429 middleware:
  `ratelimit.Middleware.init(limiter, .{ .limit, .window_ms, .burst, .key,
  .on_error })`, counting by client address unless `.key` says otherwise,
  and letting requests through (`.allow`, the default) or answering 503
  (`.deny`) when the limiter's store fails.
- `RedisStore` and `RedisLimiter` run on the Redis connector's pools
  (`app.redis`), with their options as before.
- JSON on yyjson.

### Databases

- One shape for every connector (`anole.db`, docs/database.md): the
  handle is each connector's `Client` (`anole.pg.Client`,
  `anole.sqlite.Client`, `anole.mongodb.Client`, `anole.redis.Client`) and
  lives in the App state, every call takes the request first (an
  `anole.db.Ctx` outside a handler), rows come back as your structs in the
  request's arena, nothing to free, and calls fail with the connector's
  `Error`. The verbs are shared, and a verb means the same thing in every
  connector: `exec` (rows changed), `one`, `optional`, `all`, `iterate`,
  `begin` (a `Tx` whose `commit(req)` and `rollback(req)` take the request
  like every other call), `transaction`, `acquire`, and
  `with(.{ .timeout, .prepare, .coalesce, .cache })` for options per call;
  each connector has the ones its database can do. A pool per
  executor, the connection limit split between them, so no lock is shared
  between threads. A request's deadline, a client gone or an HTTP/2 reset
  cancels its query (PostgreSQL is sent a CancelRequest, SQLite's statement
  is interrupted, a MongoDB or Redis connection is closed).
- Errors are statuses: `NotFound` 404, `Conflict` 409 (unique and
  exclusion violations, serialization failures and deadlocks),
  `ServiceUnavailable` 503, `GatewayTimeout` 504, anything else `Database`
  500. What the database said stays in the log and in
  `anole.db.lastError(req)`, never in the response; `.errors`
  (`anole.db.ErrorMap`) moves a class to another status, such as foreign
  keys to 422.
- Each connector reports to what the app has, in any order: `anole_db_*`
  metrics labelled `system` and `db` (`app.metrics`), a client span per
  call with OpenTelemetry's `db.*` attributes (`app.tracing`), and a check
  behind `/readyz` (`app.health`). The server closes it after the drain.
  `anole.db.Time` is a timestamp that reads and writes RFC 3339 in JSON.
- PostgreSQL (`-Dpostgres`, on in `web` and `full`; `anole.pg`,
  `app.postgres(.{})`): on Anole's fork of pg.zig, with TLS on BoringSSL
  (libpq's `sslmode`s, `sslnegotiation=direct`, client certificates). The
  connection comes from `.url`, `DATABASE_URL` or libpq's `PG*` variables.
  Statements are prepared once per connection and kept; a canceled call
  sends a CancelRequest; `transaction` runs again after a serialization
  failure or a deadlock; `listener()` opens a connection for
  `LISTEN`/`NOTIFY`. Checked against postgres:17 with scram-sha-256, in
  plain text and with `sslmode=verify-full`.
- SQLite (`-Dsqlite`, on in `web` and `full`; `anole.sqlite`,
  `app.sqlite("app.db")`): the 3.54.1 amalgamation compiled in, through
  Anole's fork of zig-sqlite. One writer thread per database owns the
  read-write connection; reads run on the blocking pool over read-only
  connections in WAL mode, and a read that turns out to write moves to the
  writer. `:memory:` is one database for the whole app. A cancel or a
  timeout interrupts the running statement, and `transaction` retries past
  `SQLITE_BUSY`. `app.sqlite` starts the blocking pool when the app has
  none.
- MongoDB (`-Dmongodb`, on in `full`; `anole.mongodb`, `app.mongodb(.{})`):
  Anole's own client on `std.Io`, written to MongoDB's driver
  specifications: OP_MSG, SCRAM-SHA-256 and SCRAM-SHA-1 (PLAIN and X.509
  too), the connection string (`MONGODB_URI`), server discovery and
  monitoring with primary selection, pools per executor, implicit
  sessions, retryable reads and writes, and TLS on BoringSSL. The calls
  are the official drivers', with the request first (`find`, `findOne`,
  `insertOne`, `updateMany`, `findOneAndUpdate`, `aggregate`, cursors,
  counts, `distinct`, indexes, `runCommand`), with filters, updates and
  pipelines as Zig literals; `one`, `optional` and `all` are `findOne`,
  `findOptional` and `find` under the shared names, and `with` takes the
  shared options on the client, a database or a collection. MongoDB 4.2 and later. CI runs 7.0 on
  ubuntu-latest, and 8.0 and 9.0 on ubuntu-22.04 only: they do not run on
  Linux kernels from 6.19 to 7.0.13 (SERVER-121912, SERVER-125742).
- BSON (`anole.bson`, with `-Dmongodb`): documents checked once and then
  read in place, a builder, struct mapping at compile time, Decimal128,
  ObjectId and Extended JSON v2. The BSON corpus of
  mongodb/specifications passes with no case skipped.
- Redis and Valkey (`-Dredis`, on in `full`; `anole.redis`,
  `app.redis(.{})`) on the same shape: `command`, `one`/`optional`/`all`
  into your types, `pipeline`, `acquire` for WATCH and MULTI,
  `subscribe`/`psubscribe` on a connection of their own that ends on the
  drain, and helpers for strings, hashes (into and from structs), lists,
  sets, sorted sets and `publish`. The URL as go-redis and redis-py read
  it (`REDIS_URL`): `redis://`, `rediss://` (TLS on BoringSSL), `unix://`,
  ACL users, the database to SELECT. hiredis only parses the replies.
- Opt-in caches for reads, off unless a call asks, so a plain call costs
  nothing extra: `with(.{ .coalesce = true })` makes identical reads in
  flight on one executor share one round trip, each caller with its own
  deadline and its own copy of the rows; `with(.{ .cache = .{ .ttl, .tag
  } })` keeps a result per executor for `ttl`. `cache.invalidate(.all)`,
  `.invalidate(.{ .tag })` and `.invalidateQuery(sql, args)` reach every
  executor at once, a statement still running included. Bounded per
  connector (`Options.cache`), with `anole_cache_*` metrics.
- `anole.net.ClientStream`: the plain or TLS client socket the connectors
  share (TCP or a Unix socket, `startTls` for PostgreSQL's SSLRequest).
- `anole.blocking.runWith(io, .{ .on_cancel = ... }, func, args)`: a hook
  called when the waiting caller is canceled while its job runs (SQLite
  interrupts the statement there); a job whose caller was canceled before
  it started no longer starts.

### Observability

- Prometheus `/metrics`, OpenTelemetry traces (W3C `traceparent`, OTLP/HTTP
  export), JSON or text access logs with request and trace IDs, `/healthz`
  and `/readyz`, and one consistent log output under Anole's own scopes.
- `Registry` and `Health` are values the application owns, each serving its
  own server, so one process can run several servers.
- An `exclude` list on the access log, HTTP metrics and tracing middleware
  keeps paths such as `anole.observe.probe_paths` (`/healthz`, `/readyz`,
  `/metrics`) out.
- Histogram sums are exact floats (seconds for durations, from
  nanoseconds), and bucket bounds are checked. `/readyz` answers 503 to
  anything still routed during a drain. `Exporter.deinit` returns without
  waiting out `interval_ms`.
- A metric registered twice under one name is one metric: `Registry`'s
  `counter`, `gauge` and `histogram` return the family already there.
- Breaking: `HttpMetrics.init` takes options, and `statusOf` the request.

### Build

- Every bundled library sits behind a build flag (`-Dtls`, `-Dhttp2`,
  `-Dhttp3`, `-Dgrpc`, `-Dwebsocket`, `-Dauth`, `-Dcompression`, `-Dbrotli`,
  `-Djson`, `-Dredis`, `-Dpostgres`, `-Dsqlite`, `-Dmongodb`) and presets
  (`-Dprofile=minimal|web|full`); what is off is neither downloaded nor
  compiled. `web` has PostgreSQL and SQLite; `full` adds MongoDB and
  Redis.
- Release binaries of examples/full on x86_64 Linux (loaded sections,
  `tools/binary_size.py`): 6.1 MB with everything, 1.3 MB minimal. Brotli adds about 0.8 MB (its encoder and the
  122 KB dictionary with its lookup tables), so `-Dbrotli=false` is the
  first flag to drop for a smaller binary that still compresses.
- The public surface (what Zig's autodoc shows from `anole`) is the API
  alone: the raw C bindings (nghttp2, ngtcp2, nghttp3, BoringSSL), the TLS
  module the HTTP core runs on, test helpers, gRPC's wire modules
  (`frame`, `status`, `metadata`, `deadline`) and the WebSocket layer over
  HTTP/2 and HTTP/3 streams stay inside. `anole.compression` keeps its
  zlib-ng, zstd and Brotli bindings, which are what it is for.
  `anole.h2.version()`, `anole.h3.version()` and `anole.tls.version()` say
  what a build links.

### Docs and examples

- docs/getting-started.md: from `zig init` and `zig fetch --save` to a
  running JSON API, then a WebSocket, static files, TLS, gRPC (with
  `addApp` and a `.proto`) and deploying (addresses, systemd, Docker).
- docs/from-fiber.md: Go Fiber v3's API next to Anole's, and what differs
  in Zig (arenas, error unions, no `recover`).
- Guides for the server, routing, WebSockets, WebTransport, gRPC, clients,
  databases, auth and observability, with every Zig snippet compiled
  against the API.
- A docs site, https://xuckless.github.io/anole/, built from docs/ with an
  API reference at /api/ (`zig build docs`, Zig's autodoc of the `anole`
  module, from doc comments on the public API), and a GitHub wiki kept in
  sync with docs/.
- SECURITY.md (private reports through GitHub's advisories) and issue
  templates.
- Examples, each with `zig build run-<name>`: `hello` (the smallest
  server), `rest` (a JSON CRUD API behind an API-key middleware, checked
  by tests/rest_test.zig), `websocket`, `grpc`, `auth`, `clients`,
  `observe`, `io`, `postgres` (a posts API with a transaction), `sqlite`
  (a to-do API), `mongodb` (a users API), `redis` (a counter, a cache, a
  leaderboard and pub/sub as Server-Sent Events), and `full` (every
  listener and option spelled out; the server that h2spec and the restart
  test drive).

### Quality

- CI on Linux and macOS: unit tests for every flag combination, the HTTP
  core's own test suite on Anole's TLS and C libraries, h2spec, Autobahn, gRPC interop,
  HTTP/3 (WebTransport and RFC 9220 included) against aioquic, the QUIC
  interop runner and its WebTransport mode, fuzzing of the parsers
  and shim boundaries (HTTP/1.1 requests whole and in pieces, a whole
  connection over HTTP/1.1 and HTTP/2, the PROXY protocol, WebSocket over
  HTTP/2 and permessage-deflate, gRPC frames, metadata and timeouts,
  Connect GET messages, JSON, session cookies, traceparent, JWS and JWK
  Sets, OIDC discovery, token responses and ID token claims,
  `LISTEN_FDS`, BSON and MongoDB's wire messages), a clean-consumer
  build, and a weekly check of the C libraries' pins (SQLite's included)
  against known advisories.
- The database connectors against real servers in Docker: postgres:17
  (plain and `verify-full` TLS), MongoDB 7.0, 8.0 and 9.0 as a replica set
  (SCRAM-SHA-256, SCRAM-SHA-1 and TLS, retries through `failCommand`; 8.0
  and 9.0 on ubuntu-22.04),
  redis:7 and valkey:8 (plain, and TLS with an ACL user). MongoDB's
  connection-string, URI-options and server discovery spec tests and the
  BSON corpus run in `zig build test`.

### Not yet

- HTTP/3: keeping ticket keys (so 0-RTT) across restarts.
- WebTransport's later drafts (13 and on, which need QUIC's RESET_STREAM_AT
  and per-session flow control), and checks against real browsers.
- gRPC over HTTP/3; JSON transcoding of client and bidirectional streaming
  methods.
- MongoDB: transactions, change streams, `mongodb+srv://`, read
  preferences other than `primary`, `loadBalanced`, compression, and the
  request's own deadline sent as `maxTimeMS`. Redis Cluster and Sentinel.
- Windows (#47): until it is a development target, use WSL2 or Docker.
- Independent benchmark results: Anole's HttpArena entry follows this
  release.

Known limitations and planned work are tracked in GitHub Issues:
https://github.com/xuckless/anole/issues
