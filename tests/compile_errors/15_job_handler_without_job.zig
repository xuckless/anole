//! A route or call the compiler must refuse (zig build test-compile-errors).
const anole = @import("anole");
const P = struct {
    pub const job: anole.jobs.Kind = .{ .name = "p" };
};
fn h(_: P) !void {}
export fn probe() void {
    var app: anole.App = undefined;
    var jobs: anole.jobs.Client = undefined;
    jobs.handle(&app, P, .{}, h) catch {};
}
