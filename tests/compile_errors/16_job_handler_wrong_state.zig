//! A route or call the compiler must refuse (zig build test-compile-errors).
const anole = @import("anole");
const P = struct {
    pub const job: anole.jobs.Kind = .{ .name = "p" };
};
const State = struct { n: u32 };
fn h(_: *u32, _: *anole.jobs.Job, _: P) !void {}
export fn probe() void {
    var app: anole.Server(State) = undefined;
    var jobs: anole.jobs.Client = undefined;
    jobs.handle(&app, P, .{}, h) catch {};
}
