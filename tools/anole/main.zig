//! `anole`: the command line of the Anole framework. `anole new <dir>` makes a
//! project from a template: `zig init -m` (name and fingerprint), the template
//! files, the anole-zig agent skill in .claude/skills/ with a pointer to it in
//! AGENTS.md, and `zig fetch --save=anole` (the matching Anole tag). Std-only; it
//! is never linked into an application.
//!
//!     anole new <dir> [--template <name>] [--anole <ref>] [--anole-path <dir>] [--no-fetch] [--force]
//!     anole init [--template <name>] [--anole <ref>] [--anole-path <dir>] [--no-fetch] [--force]
//!     anole templates
//!     anole skill install [--project|--user] [--force]
//!     anole console [<name>|<pid>|<socket path>] [options]
//!     anole version
//!     anole help [command]
//!
//! Exit codes: 0 ok; 1 usage, or `skill install` left a copy as it is; 2 directory not empty or a file exists; 3 `zig`
//! not found; 4 `zig init` or `zig fetch` failed.
const std = @import("std");
const options = @import("cli_options");
const index = @import("templates");
const skills = @import("skills");
const banner = @import("banner");
const console_cmd = @import("console.zig");

const Io = std.Io;

/// A panic while `anole console` owns the terminal restores it (cooked mode,
/// main screen, cursor) before Zig's handler prints the message.
pub const panic = std.debug.FullPanic(panicRestoringTerminal);

fn panicRestoringTerminal(msg: []const u8, first_trace_addr: ?usize) noreturn {
    @branchHint(.cold);
    @import("anole_console_ui").term.restoreNow();
    std.debug.defaultPanic(msg, first_trace_addr orelse @returnAddress());
}

pub const exit_usage = 1;
pub const exit_exists = 2;
pub const exit_no_zig = 3;
pub const exit_zig_failed = 4;

const repo_url = "git+https://github.com/xuckless/anole";

/// Where the agent skill goes, in a project or in $HOME, and the line added to a
/// project's AGENTS.md.
const skill_dir = ".claude/skills/anole-zig";
/// In the installed copy: the CLI version that wrote it, then the SHA-256 of the
/// files it wrote, so a later CLI can tell an unmodified copy from an edited one.
const marker_name = ".anole-version";
const agents_line = "This project uses Anole; agents: load the anole-zig skill in .claude/skills/anole-zig/ before writing server code.\n";

/// The process environment, for NO_COLOR and the like.
var environ: ?std.process.Environ = null;

fn getEnv(name: []const u8) ?[]const u8 {
    if (comptime @import("builtin").os.tag == .windows) return null;
    const e = environ orelse return null;
    return e.getPosix(name);
}

/// `banner.show` and `banner.styleFor` read the environment through this.
const EnvReader = struct {
    pub fn get(_: EnvReader, name: []const u8) ?[]const u8 {
        return getEnv(name);
    }
};

fn consoleEnv(_: ?*const anyopaque, name: []const u8) ?[]const u8 {
    return getEnv(name);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    environ = init.minimal.environ;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const code = run(gpa, io, args[1..], init.environ_map.get("HOME")) catch |err| {
        std.debug.print("anole: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    if (code != 0) std.process.exit(code);
}

fn run(gpa: std.mem.Allocator, io: Io, args: []const [:0]const u8, home: ?[]const u8) !u8 {
    if (args.len == 0) {
        try say(io, usage_text, .{});
        return exit_usage;
    }
    const cmd = args[0];
    if (std.mem.eql(u8, cmd, "new")) return newCommand(gpa, io, args[1..], .new);
    if (std.mem.eql(u8, cmd, "init")) return newCommand(gpa, io, args[1..], .init);
    if (std.mem.eql(u8, cmd, "skill")) {
        if (args.len == 1) {
            try say(io, "{s}", .{skill_help});
            return 0;
        }
        const report = try skillCommand(gpa, io, args[1..], Io.Dir.cwd(), home);
        if (report.code == 0) try say(io, "{s}", .{report.message}) else std.debug.print("{s}", .{report.message});
        return report.code;
    }
    if (std.mem.eql(u8, cmd, "console")) return console_cmd.command(gpa, io, args[1..], .{ .get = consoleEnv });
    if (std.mem.eql(u8, cmd, "templates")) {
        try listTemplates(io);
        return 0;
    }
    if (std.mem.eql(u8, cmd, "version") or std.mem.eql(u8, cmd, "--version")) {
        // The art with "anole x.y.z" under it at a terminal; the plain line
        // for scripts.
        if (!printBanner(io)) try say(io, "anole {s}\n", .{options.version});
        return 0;
    }
    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        const topic: []const u8 = if (args.len > 1) args[1] else "";
        try say(io, "{s}", .{help_topics.get(topic) orelse usage_text});
        return 0;
    }
    std.debug.print("anole: unknown command \"{s}\"\n\n{s}", .{ cmd, usage_text });
    return exit_usage;
}

const usage_text =
    \\anole: the command line of the Anole framework
    \\
    \\usage:
    \\  anole new <dir> [--template <name>] [--anole <ref>] [--anole-path <dir>] [--no-fetch] [--force]
    \\  anole init [--template <name>] [--anole <ref>] [--anole-path <dir>] [--no-fetch] [--force]
    \\  anole templates
    \\  anole skill install [--project|--user] [--force]
    \\  anole console [<name>|<pid>|<socket path>] [options]
    \\  anole version
    \\  anole help [command]
    \\
;

const new_help =
    \\anole new <dir>: make a project from a template
    \\anole init: the same in the current directory (extends an existing Zig project:
    \\  build.zig.zon is kept and Anole is added to it; a file that exists is never overwritten)
    \\
    \\  --template <name>    which template (default: minimal; `anole templates` lists them)
    \\  --anole <ref>        the Anole tag, branch or commit to depend on (default: this CLI's tag)
    \\  --anole-path <dir>   depend on a local checkout instead (a path dependency)
    \\  --no-fetch           leave the dependency out and print the `zig fetch` line
    \\  --force              allow a non-empty directory (never overwrites a file)
    \\
    \\Every template writes a ready .env (copied from .env.example) unless one exists.
    \\Each also writes the anole-zig agent skill into .claude/skills/ and a line about it into AGENTS.md.
    \\
;

const skill_help =
    \\anole skill install: install the anole-zig agent skill (the copy of this CLI's version)
    \\
    \\  --project   into .claude/skills/anole-zig of the current directory, which needs a
    \\              build.zig.zon or an AGENTS.md, and add a line about it to AGENTS.md (default)
    \\  --user      into $HOME/.claude/skills/anole-zig
    \\  --force     replace a copy that was edited or installed by hand
    \\
    \\An unmodified copy that `anole` wrote is updated; any other one is left as it is.
    \\
;

const help_topics: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "new", new_help },
    .{ "init", new_help },
    .{ "skill", skill_help },
    .{ "console", console_cmd.help_text },
});

/// What `anole new` was asked for.
pub const NewArgs = struct {
    dir: []const u8,
    template: []const u8 = "minimal",
    anole_ref: ?[]const u8 = null,
    anole_path: ?[]const u8 = null,
    no_fetch: bool = false,
    force: bool = false,
};

pub const ArgError = error{ Help, MissingDir, UnknownOption, MissingValue, ConflictingDependency, ExtraArgument };

/// Parses the arguments after `new`.
pub fn parseNewArgs(args: []const []const u8) ArgError!NewArgs {
    var at: usize = 0;
    return parseArgs(args, true, &at);
}

/// Parses the arguments after `init`: the directory is the current one.
pub fn parseInitArgs(args: []const []const u8) ArgError!NewArgs {
    var at: usize = 0;
    return parseArgs(args, false, &at);
}

/// `at` is left on the argument an error is about.
fn parseArgs(args: []const []const u8, want_dir: bool, at: *usize) ArgError!NewArgs {
    var out: NewArgs = .{ .dir = if (want_dir) "" else "." };
    var have_dir = !want_dir;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        at.* = i;
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) return error.Help;
        if (std.mem.eql(u8, a, "--template") or std.mem.eql(u8, a, "--anole") or std.mem.eql(u8, a, "--anole-path")) {
            i += 1;
            if (i == args.len) return error.MissingValue;
            if (std.mem.eql(u8, a, "--template")) out.template = args[i];
            if (std.mem.eql(u8, a, "--anole")) out.anole_ref = args[i];
            if (std.mem.eql(u8, a, "--anole-path")) out.anole_path = args[i];
        } else if (std.mem.eql(u8, a, "--no-fetch")) {
            out.no_fetch = true;
        } else if (std.mem.eql(u8, a, "--force")) {
            out.force = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return error.UnknownOption;
        } else if (!have_dir) {
            out.dir = a;
            have_dir = true;
        } else return error.ExtraArgument;
    }
    if (!have_dir) return error.MissingDir;
    if (out.anole_ref != null and out.anole_path != null) return error.ConflictingDependency;
    return out;
}

const Mode = enum { new, init };

fn newCommand(gpa: std.mem.Allocator, io: Io, args: []const [:0]const u8, mode: Mode) !u8 {
    const list = try gpa.alloc([]const u8, args.len);
    defer gpa.free(list);
    for (args, list) |a, *out| out.* = a;
    const cmd_name = if (mode == .new) "new" else "init";
    var at: usize = 0;
    const parsed = parseArgs(list, mode == .new, &at) catch |err| {
        const problem = switch (err) {
            error.Help => {
                try say(io, "{s}", .{new_help});
                return 0;
            },
            error.MissingDir => "give a directory: anole new <dir>",
            error.UnknownOption => "unknown option",
            error.MissingValue => "an option is missing its value",
            error.ConflictingDependency => "--anole and --anole-path cannot be used together",
            error.ExtraArgument => if (mode == .new) "one directory only" else "init works in the current directory; it takes no directory",
        };
        // The argument itself, when the mistake is one argument.
        const named = err == error.UnknownOption or err == error.MissingValue;
        std.debug.print("anole {s}: {s}{s}{s}\n\n{s}", .{ cmd_name, problem, if (named) ": " else "", if (named) list[at] else "", new_help });
        return exit_usage;
    };

    const template = findTemplate(parsed.template) orelse {
        std.debug.print("anole {s}: no template named \"{s}\"; the templates are:\n", .{ cmd_name, parsed.template });
        for (index.templates) |t| std.debug.print("  {s}  {s}\n", .{ t.name, t.summary });
        if (index.templates.len == 0) std.debug.print("  (none built in)\n", .{});
        return exit_usage;
    };

    const cwd = Io.Dir.cwd();
    // 1. The directory: created if missing, empty unless --force.
    if (mode == .new) cwd.createDirPath(io, parsed.dir) catch |err| {
        std.debug.print("anole new: cannot create {s}: {s}\n", .{ parsed.dir, @errorName(err) });
        return exit_exists;
    };
    var dir = try cwd.openDir(io, parsed.dir, .{ .iterate = true });
    defer dir.close(io);
    if (!parsed.force) {
        var it = dir.iterate();
        if (try it.next(io)) |entry| {
            std.debug.print("anole {s}: {s} is not empty (found {s}); use an empty directory or --force\n", .{ cmd_name, parsed.dir, entry.name });
            return exit_exists;
        }
    }
    // An existing Zig project (init in a directory with a build.zig.zon) keeps
    // its manifest: Anole is added to it, and `zig init` does not run.
    const existing_project = mode == .init and exists(io, dir, "build.zig.zon");
    // A template file must not overwrite anything (build.zig, which `zig init`
    // writes, excepted in a new project).
    for (template.files) |f| {
        if (!existing_project and std.mem.eql(u8, f.path, "build.zig")) continue;
        if (exists(io, dir, f.path)) {
            std.debug.print("anole {s}: {s}/{s} exists; nothing was written\n", .{ cmd_name, parsed.dir, f.path });
            return exit_exists;
        }
    }

    // 2. zig init -m.
    const version = zigVersion(gpa, io) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print("anole {s}: `zig` was not found on PATH; install Zig 0.17.0 from https://ziglang.org/download/\n", .{cmd_name});
            return exit_no_zig;
        },
        else => return err,
    };
    defer gpa.free(version);
    if (!std.mem.startsWith(u8, version, "0.17.")) {
        std.debug.print("anole {s}: warning: Anole needs Zig 0.17.x, this is {s}\n", .{ cmd_name, version });
    }
    if (!existing_project and !(try runZig(io, &.{ "zig", "init", "-m" }, parsed.dir))) {
        std.debug.print("anole {s}: `zig init -m` failed; retry it in {s}\n", .{ cmd_name, parsed.dir });
        return exit_zig_failed;
    }

    // 3. The project name, as zig init wrote it.
    const zon_bytes = try dir.readFileAlloc(io, "build.zig.zon", gpa, .limited(1 << 20));
    defer gpa.free(zon_bytes);
    const name = projectName(zon_bytes) orelse {
        std.debug.print("anole {s}: could not read the project name from build.zig.zon\n", .{cmd_name});
        return exit_zig_failed;
    };

    // 4. The template's files, and a ready .env from .env.example.
    for (template.files) |f| {
        const text = try substitute(gpa, f.data, name);
        defer gpa.free(text);
        if (std.fs.path.dirname(f.path)) |parent| try dir.createDirPath(io, parent);
        try dir.writeFile(io, .{ .sub_path = f.path, .data = text });
        if (std.mem.eql(u8, f.path, ".env.example") and !exists(io, dir, ".env")) {
            try dir.writeFile(io, .{ .sub_path = ".env", .data = text });
        }
    }
    // The agent skill, unless the project has one (installed another way),
    // and its line in AGENTS.md, added to one that lacks it.
    if (try writeSkill(gpa, io, dir, .keep) == .kept) {
        std.debug.print("anole {s}: {s} exists; left as it is\n", .{ cmd_name, skill_dir });
    }
    try addAgentsLine(gpa, io, dir);

    // 5. The dependency.
    if (existing_project and std.mem.find(u8, zon_bytes, ".anole = ") != null) {
        std.debug.print("anole init: build.zig.zon already has an anole dependency; left as it is\n", .{});
    } else if (parsed.anole_path) |path| {
        // The manifest wants a path relative to the project, whatever the
        // path was relative to (or absolute) on the command line.
        const project_abs = try dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(project_abs);
        const cwd_abs = try cwd.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(cwd_abs);
        const rel = try relativeDependencyPath(gpa, project_abs, cwd_abs, path);
        defer gpa.free(rel);
        const edited = try insertPathDependency(gpa, zon_bytes, rel);
        defer gpa.free(edited);
        try dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = edited });
    } else {
        const ref = parsed.anole_ref orelse try std.fmt.allocPrint(gpa, "v{s}", .{options.version});
        defer if (parsed.anole_ref == null) gpa.free(ref);
        const url = try std.fmt.allocPrint(gpa, "{s}#{s}", .{ repo_url, ref });
        defer gpa.free(url);
        if (parsed.no_fetch) {
            try say(io, "no dependency added; run it yourself:\n  cd {s} && zig fetch --save=anole {s}\n", .{ parsed.dir, url });
        } else if (!(try runZig(io, &.{ "zig", "fetch", "--save=anole", url }, parsed.dir))) {
            std.debug.print("anole {s}: `zig fetch` failed; retry it:\n  cd {s} && zig fetch --save=anole {s}\n", .{ cmd_name, parsed.dir, url });
            return exit_zig_failed;
        }
    }

    // 6. Next steps, after the anole when a person is looking.
    _ = printBanner(io);
    if (mode == .new) {
        try say(io, "created {s} (template: {s}, anole v{s})\n  cd {s}\n{s}", .{ parsed.dir, template.name, options.version, parsed.dir, template.next_steps });
    } else {
        try say(io, "added the {s} template (anole v{s}) to {s}\n{s}", .{ template.name, options.version, if (std.mem.eql(u8, parsed.dir, ".")) "this directory" else parsed.dir, template.next_steps });
    }
    return 0;
}

// ------------------------------------------------------------------ the skill

/// What may happen to a copy that is already there.
const Existing = enum { keep, update, replace };
/// The copy at `skill_dir`: none; this CLI's own; an unmodified one of another
/// build; or one that was edited, or installed by hand.
const Copy = enum { absent, current, stale, foreign };
const Outcome = enum { installed, updated, up_to_date, kept };

/// Writes the skill and its marker under `root`.
fn writeSkill(gpa: std.mem.Allocator, io: Io, root: Io.Dir, existing: Existing) !Outcome {
    const copy: Copy = if (existing != .keep) try copyState(gpa, io, root) else if (exists(io, root, skill_dir)) .foreign else .absent;
    const outcome: Outcome = switch (copy) {
        .absent => .installed,
        .current => .up_to_date,
        .stale => .updated,
        .foreign => if (existing == .replace) .updated else .kept,
    };
    if (outcome == .up_to_date or outcome == .kept) return outcome;
    // The whole directory goes, so no file of the old copy is left behind (a
    // symlink is removed, not followed).
    if (outcome == .updated) try root.deleteTree(io, skill_dir);
    var dir = try root.createDirPathOpen(io, skill_dir, .{});
    defer dir.close(io);
    for (skills.anole_zig) |f| {
        if (std.fs.path.dirname(f.path)) |parent| try dir.createDirPath(io, parent);
        try dir.writeFile(io, .{ .sub_path = f.path, .data = f.data });
    }
    // Last: a copy cut short has no marker, so it is never taken for ours.
    const marker = try markerText(gpa, options.version, &skills.anole_zig);
    defer gpa.free(marker);
    try dir.writeFile(io, .{ .sub_path = marker_name, .data = marker });
    return outcome;
}

/// The marker of a copy of `files` (sorted by path) written by `version`.
fn markerText(gpa: std.mem.Allocator, version: []const u8, files: []const skills.File) ![]u8 {
    var sha: std.crypto.hash.sha2.Sha256 = .init(.{});
    for (files) |f| {
        var len: [8]u8 = undefined;
        std.mem.writeInt(u64, &len, f.data.len, .little);
        // The NUL and the length keep two different trees from hashing alike.
        sha.update(f.path);
        sha.update(&.{0});
        sha.update(&len);
        sha.update(f.data);
    }
    return std.fmt.allocPrint(gpa, "{s}\n{s}\n", .{ version, std.fmt.bytesToHex(sha.finalResult(), .lower) });
}

fn copyState(gpa: std.mem.Allocator, io: Io, root: Io.Dir) !Copy {
    var link: [Io.Dir.max_path_bytes]u8 = undefined;
    // A symlinked skill (`npx skills add` makes one) is someone else's.
    if (root.readLink(io, skill_dir, &link)) |_| return .foreign else |_| {}
    var dir = root.openDir(io, skill_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return .absent,
        error.NotDir => return .foreign,
        else => return err,
    };
    defer dir.close(io);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var files: std.ArrayList(skills.File) = .empty;
    var marker: ?[]const u8 = null;
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| switch (entry.kind) {
        .directory => {},
        .file => {
            const data = dir.readFileAlloc(io, entry.path, arena, .limited(1 << 20)) catch |err| switch (err) {
                error.StreamTooLong => return .foreign,
                else => return err,
            };
            const path = try arena.dupe(u8, entry.path);
            std.mem.replaceScalar(u8, path, '\\', '/');
            if (std.mem.eql(u8, path, marker_name)) marker = data else try files.append(arena, .{ .path = path, .data = data });
        },
        else => return .foreign,
    };
    const found = marker orelse return .foreign;
    std.mem.sort(skills.File, files.items, {}, struct {
        fn lessThan(_: void, a: skills.File, b: skills.File) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);
    // Unmodified: the marker's hash is that of the files beside it, whatever
    // version it names.
    const version = found[0 .. std.mem.findScalar(u8, found, '\n') orelse return .foreign];
    if (!std.mem.eql(u8, found, try markerText(arena, version, files.items))) return .foreign;
    const ours = try markerText(arena, options.version, &skills.anole_zig);
    return if (std.mem.eql(u8, found, ours)) .current else .stale;
}

/// Adds the line about the skill to AGENTS.md (made if missing) unless it
/// already names the skill's directory.
fn addAgentsLine(gpa: std.mem.Allocator, io: Io, root: Io.Dir) !void {
    const agents = root.readFileAlloc(io, "AGENTS.md", gpa, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => try gpa.dupe(u8, ""),
        else => return err,
    };
    defer gpa.free(agents);
    if (std.mem.find(u8, agents, skill_dir) != null) return;
    const sep: []const u8 = if (agents.len == 0) "" else if (std.mem.endsWith(u8, agents, "\n")) "\n" else "\n\n";
    const text = try std.mem.concat(gpa, u8, &.{ agents, sep, agents_line });
    defer gpa.free(text);
    try root.writeFile(io, .{ .sub_path = "AGENTS.md", .data = text });
}

/// Whether a symlink on the way to `path` leads out of `root` (or nowhere), so
/// that writing `path` would write outside it.
fn leavesDir(gpa: std.mem.Allocator, io: Io, root: Io.Dir, path: []const u8) !bool {
    const base = try root.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    var link: [Io.Dir.max_path_bytes]u8 = undefined;
    var parts = std.fs.path.componentIterator(path);
    while (parts.next()) |part| {
        _ = root.readLink(io, part.path, &link) catch continue;
        const real = root.realPathFileAlloc(io, part.path, gpa) catch return true;
        defer gpa.free(real);
        if (!std.mem.startsWith(u8, real, base) or real.len == base.len or real[base.len] != std.fs.path.sep) return true;
    }
    return false;
}

const Scope = enum { project, user };
const Report = struct { code: u8, message: []const u8 };

const outcome_reports: std.EnumArray(Outcome, Report) = .init(.{
    .installed = .{ .code = 0, .message = "installed the anole-zig skill in " ++ skill_dir ++ "\n" },
    .updated = .{ .code = 0, .message = "replaced the anole-zig skill in " ++ skill_dir ++ "\n" },
    .up_to_date = .{ .code = 0, .message = "up to date: " ++ skill_dir ++ "\n" },
    .kept = .{ .code = 1, .message = "anole skill: " ++ skill_dir ++ " was edited or installed by hand; left as it is (--force replaces it)\n" },
});

/// `anole skill <args>`: `cwd` is the project directory, `home` $HOME.
fn skillCommand(gpa: std.mem.Allocator, io: Io, args: []const []const u8, cwd: Io.Dir, home: ?[]const u8) !Report {
    const usage: Report = .{ .code = exit_usage, .message = skill_help };
    if (args.len == 0 or !std.mem.eql(u8, args[0], "install")) return usage;
    var scope: ?Scope = null;
    var existing: Existing = .update;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "--force")) {
            existing = .replace;
            continue;
        }
        const named = std.meta.stringToEnum(Scope, std.mem.cutPrefix(u8, a, "--") orelse return usage) orelse return usage;
        if (scope != null and scope != named) return .{ .code = exit_usage, .message = "anole skill: --project and --user cannot be used together\n" };
        scope = named;
    }

    switch (scope orelse .project) {
        .user => {
            const path = home orelse "";
            if (path.len == 0) return .{ .code = exit_usage, .message = "anole skill: --user needs HOME to be set\n" };
            var dir = try cwd.openDir(io, path, .{});
            defer dir.close(io);
            return outcome_reports.get(try writeSkill(gpa, io, dir, existing));
        },
        .project => {
            if (!exists(io, cwd, "build.zig.zon") and !exists(io, cwd, "AGENTS.md")) {
                return .{ .code = exit_usage, .message = "anole skill: no build.zig.zon or AGENTS.md here; run it in your project, or use --user\n" };
            }
            // Before anything is written.
            if (try leavesDir(gpa, io, cwd, std.fs.path.dirname(skill_dir).?) or try leavesDir(gpa, io, cwd, "AGENTS.md")) {
                return .{ .code = 1, .message = "anole skill: .claude or AGENTS.md is a symlink out of this directory; nothing was written\n" };
            }
            const outcome = try writeSkill(gpa, io, cwd, existing);
            if (outcome != .kept) try addAgentsLine(gpa, io, cwd);
            return outcome_reports.get(outcome);
        },
    }
}

/// `path` (relative to `cwd_abs`, or absolute) as a path relative to the
/// project directory `project_abs`, '/'-separated as a manifest wants it.
pub fn relativeDependencyPath(gpa: std.mem.Allocator, project_abs: []const u8, cwd_abs: []const u8, path: []const u8) ![]u8 {
    const target = try std.fs.path.resolve(gpa, &.{ cwd_abs, path });
    defer gpa.free(target);
    const rel = try std.fs.path.relativeAlloc(gpa, project_abs, null, project_abs, target);
    if (rel.len == 0) {
        gpa.free(rel);
        return gpa.dupe(u8, ".");
    }
    std.mem.replaceScalar(u8, rel, '\\', '/');
    return rel;
}

fn exists(io: Io, dir: Io.Dir, path: []const u8) bool {
    dir.access(io, path, .{}) catch return false;
    return true;
}

/// The anole art and "anole x.y.z", when stdout is a terminal (uncoloured
/// under NO_COLOR, none with ANOLE_NO_BANNER=1); whether it was shown.
fn printBanner(io: Io) bool {
    const out = Io.File.stdout();
    const tty = out.isTty(io) catch false;
    const env: EnvReader = .{};
    if (!banner.show(true, true, tty, env)) return false;
    var buf: [4096]u8 = undefined;
    var w = out.writer(io, &buf);
    banner.write(&w.interface, .{ .version = options.version }, banner.styleFor(banner.terminalColumns(io, out), env, banner.coin(io))) catch return false;
    w.interface.flush() catch return false;
    return true;
}

fn findTemplate(name: []const u8) ?index.Template {
    for (index.templates) |t| {
        if (std.mem.eql(u8, t.name, name)) return t;
    }
    return null;
}

fn listTemplates(io: Io) !void {
    if (index.templates.len == 0) {
        try say(io, "no templates are built into this anole\n", .{});
        return;
    }
    for (index.templates) |t| try say(io, "{s}  {s}\n", .{ t.name, t.summary });
}

/// `zig version`'s first line; the caller frees it.
fn zigVersion(gpa: std.mem.Allocator, io: Io) ![]u8 {
    const result = try std.process.run(gpa, io, .{ .argv = &.{ "zig", "version" } });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    return gpa.dupe(u8, std.mem.trim(u8, result.stdout, " \r\n"));
}

/// Runs a zig command in `cwd` with its output passed through; whether it succeeded.
fn runZig(io: Io, argv: []const []const u8, cwd: []const u8) !bool {
    var child = try std.process.spawn(io, .{ .argv = argv, .cwd = .{ .path = cwd } });
    const term = try child.wait(io);
    return term.success();
}

fn say(io: Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [1024]u8 = undefined;
    var w = Io.File.stdout().writer(io, &buf);
    try w.interface.print(fmt, args);
    try w.interface.flush();
}

// ------------------------------------------------------------------ text helpers

/// The project name `zig init` wrote: `.name = .my_api,` in build.zig.zon.
pub fn projectName(zon: []const u8) ?[]const u8 {
    const key = ".name = .";
    const at = std.mem.find(u8, zon, key) orelse return null;
    const rest = zon[at + key.len ..];
    const end = std.mem.findAny(u8, rest, ",\r\n ") orelse return null;
    if (end == 0) return null;
    return rest[0..end];
}

/// Replaces `{{name}}` by `name` everywhere; nothing else is touched.
pub fn substitute(gpa: std.mem.Allocator, text: []const u8, name: []const u8) ![]u8 {
    return std.mem.replaceOwned(u8, gpa, text, "{{name}}", name);
}

/// The zon with `.dependencies = .{ .anole = .{ .path = "<path>" } }`: in
/// the existing `.dependencies` table when there is one, else after the
/// `.version` line.
pub fn insertPathDependency(gpa: std.mem.Allocator, zon: []const u8, path: []const u8) ![]u8 {
    const entry = try std.fmt.allocPrint(gpa, "        .anole = .{{ .path = \"{s}\" }},\n", .{path});
    defer gpa.free(entry);
    if (std.mem.find(u8, zon, ".dependencies = .{")) |at| {
        const open = at + ".dependencies = .{".len;
        // `.dependencies = .{}` (empty, closed on the same line) or a table.
        if (zon[open] == '}') {
            const close = open + 1;
            const comma = if (zon[close] == ',') close + 1 else close;
            return std.fmt.allocPrint(gpa, "{s}\n{s}    }}{s}", .{ zon[0..open], entry, zon[comma..] }) catch error.OutOfMemory;
        }
        const nl = std.mem.findScalarPos(u8, zon, open, '\n') orelse return error.InvalidZon;
        return std.mem.concat(gpa, u8, &.{ zon[0 .. nl + 1], entry, zon[nl + 1 ..] });
    }
    const v = std.mem.find(u8, zon, ".version = ") orelse return error.InvalidZon;
    const nl = std.mem.findScalarPos(u8, zon, v, '\n') orelse return error.InvalidZon;
    const block = try std.fmt.allocPrint(gpa, "    .dependencies = .{{\n{s}    }},\n", .{entry});
    defer gpa.free(block);
    return std.mem.concat(gpa, u8, &.{ zon[0 .. nl + 1], block, zon[nl + 1 ..] });
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

/// What `zig init -m` writes with Zig 0.17 (the fixture the CLI's parsing is pinned to).
const zig_init_zon =
    \\.{
    \\    .name = .my_api,
    \\    .version = "0.0.0",
    \\    .fingerprint = 0x1234567890abcdef,
    \\    .minimum_zig_version = "0.17.0",
    \\    .paths = .{
    \\        "build.zig",
    \\        "build.zig.zon",
    \\        "src",
    \\    },
    \\}
    \\
;

test "project name as zig init writes it" {
    try testing.expectEqualStrings("my_api", projectName(zig_init_zon).?);
    try testing.expectEqual(null, projectName(".{ .version = \"1\" }"));
}

test "path dependency inserted" {
    const edited = try insertPathDependency(testing.allocator, zig_init_zon, "../anole");
    defer testing.allocator.free(edited);
    const Zon = struct {
        name: enum { my_api },
        version: []const u8,
        fingerprint: u64,
        minimum_zig_version: []const u8,
        dependencies: struct { anole: struct { path: []const u8 } },
        paths: []const []const u8,
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const source = try arena_state.allocator().dupeSentinel(u8, edited, 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const parsed = try std.zon.parse.fromSlice(Zon, .{ .gpa = testing.allocator, .arena = arena_state.allocator(), .source = source, .diagnostics = &diagnostics });
    try testing.expectEqualStrings("../anole", parsed.dependencies.anole.path);
    try testing.expectEqualStrings("0.0.0", parsed.version);
}

test "path dependency goes into an existing dependencies table, empty or not" {
    const empty = "    .version = \"0.0.0\",\n    .dependencies = .{},\n    .paths = .{},\n";
    const a = try insertPathDependency(testing.allocator, empty, "p");
    defer testing.allocator.free(a);
    try testing.expect(std.mem.find(u8, a, ".anole = .{ .path = \"p\" }") != null);
    try testing.expect(std.mem.find(u8, a, ".dependencies = .{\n") != null);
    const table = "    .version = \"0.0.0\",\n    .dependencies = .{\n        .x = .{ .path = \"x\" },\n    },\n";
    const b = try insertPathDependency(testing.allocator, table, "p");
    defer testing.allocator.free(b);
    try testing.expect(std.mem.find(u8, b, ".x = .{ .path = \"x\" }") != null);
    try testing.expect(std.mem.find(u8, b, ".anole = .{ .path = \"p\" }") != null);
}

test "the path dependency is relative to the project" {
    const a = try relativeDependencyPath(testing.allocator, "/work/apps/my_api", "/work/apps", "../anole");
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("../../anole", a);
    const b = try relativeDependencyPath(testing.allocator, "/work/apps/my_api", "/elsewhere", "/work/anole");
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("../../anole", b);
}

test "init takes no directory" {
    const ok = try parseInitArgs(&.{ "--template", "grpc", "--force" });
    try testing.expectEqualStrings(".", ok.dir);
    try testing.expectEqualStrings("grpc", ok.template);
    try testing.expectError(error.ExtraArgument, parseInitArgs(&.{"dir"}));
    try testing.expectError(error.ConflictingDependency, parseInitArgs(&.{ "--anole", "main", "--anole-path", "../anole" }));
}

test "template placeholders: {{name}} is replaced, other braces are left" {
    const out = try substitute(testing.allocator, "name={{name}} again={{name}} keep={{other}} {name}", "my_api");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("name=my_api again=my_api keep={{other}} {name}", out);
}

test "anole new: arguments parse with defaults, and each mistake is refused by name" {
    const ok = try parseNewArgs(&.{ "app", "--template", "grpc", "--no-fetch", "--force" });
    try testing.expectEqualStrings("app", ok.dir);
    try testing.expectEqualStrings("grpc", ok.template);
    try testing.expect(ok.no_fetch and ok.force);
    try testing.expectEqualStrings("minimal", (try parseNewArgs(&.{"app"})).template);
    try testing.expectError(error.ConflictingDependency, parseNewArgs(&.{ "app", "--anole", "main", "--anole-path", "../anole" }));
    try testing.expectError(error.MissingDir, parseNewArgs(&.{"--force"}));
    try testing.expectError(error.UnknownOption, parseNewArgs(&.{ "app", "--bogus" }));
    // Never taken for the directory's name.
    try testing.expectError(error.UnknownOption, parseNewArgs(&.{"-x"}));
    for ([_][]const u8{ "-h", "--help" }) |help| try testing.expectError(error.Help, parseNewArgs(&.{help}));
    var at: usize = 0;
    try testing.expectError(error.UnknownOption, parseArgs(&.{ "app", "--template=full" }, true, &at));
    try testing.expectEqual(1, at);
    try testing.expectError(error.MissingValue, parseNewArgs(&.{ "app", "--template" }));
    try testing.expectError(error.ExtraArgument, parseNewArgs(&.{ "a", "b" }));
}

test "an unknown template is not found" {
    try testing.expectEqual(null, findTemplate("no-such-template"));
}

test "index lists every template file" {
    const io = testing.io;
    // `zig build cli-test` runs this at the repository root (setCwd in
    // build.zig); a missing templates/ is a failure, not a skip.
    var root = Io.Dir.cwd().openDir(io, "templates", .{ .iterate = true }) catch |err| {
        std.debug.print("templates/ not found from the cwd ({t}); run through zig build cli-test\n", .{err});
        return err;
    };
    defer root.close(io);
    var walker = try root.walk(testing.allocator);
    defer walker.deinit();
    var found: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        // templates/index.zig itself is the index.
        if (std.mem.eql(u8, entry.path, "index.zig")) continue;
        found += 1;
        // entry.path is "<template>/<file path>".
        const slash = std.mem.findScalar(u8, entry.path, '/') orelse continue;
        const tname = entry.path[0..slash];
        const fpath = entry.path[slash + 1 ..];
        const template = findTemplate(tname) orelse {
            std.debug.print("templates/{s} is not in templates/index.zig\n", .{entry.path});
            return error.TemplateNotIndexed;
        };
        var listed = false;
        for (template.files) |f| {
            if (std.mem.eql(u8, f.path, fpath)) listed = true;
        }
        if (!listed) {
            std.debug.print("templates/{s} is not in templates/index.zig\n", .{entry.path});
            return error.FileNotIndexed;
        }
    }
    var indexed: usize = 0;
    for (index.templates) |t| indexed += t.files.len;
    try testing.expectEqual(found, indexed);
}

test "skill index lists every skill file" {
    const io = testing.io;
    var root = try Io.Dir.cwd().openDir(io, "skills/anole-zig", .{ .iterate = true });
    defer root.close(io);
    var walker = try root.walk(testing.allocator);
    defer walker.deinit();
    var found: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        found += 1;
        for (skills.anole_zig) |f| {
            if (std.mem.eql(u8, f.path, entry.path)) break;
        } else {
            std.debug.print("skills/anole-zig/{s} is not in skills/index.zig\n", .{entry.path});
            return error.FileNotIndexed;
        }
    }
    try testing.expectEqual(found, skills.anole_zig.len);
}

/// Runs `anole skill <args>` with `dir` as the current directory.
fn expectSkill(dir: Io.Dir, args: []const []const u8, home: ?[]const u8, code: u8, says: []const u8) !void {
    const report = try skillCommand(testing.allocator, testing.io, args, dir, home);
    try testing.expectEqual(code, report.code);
    testing.expect(std.mem.find(u8, report.message, says) != null) catch |err| {
        std.debug.print("message: {s}", .{report.message});
        return err;
    };
}

fn expectFile(dir: Io.Dir, path: []const u8, data: []const u8) !void {
    const found = try dir.readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(found);
    try testing.expectEqualStrings(data, found);
}

/// The installed copy is this CLI's: every embedded file, the marker, no more.
fn expectInstalled(root: Io.Dir) !void {
    var dir = try root.openDir(testing.io, skill_dir, .{ .iterate = true });
    defer dir.close(testing.io);
    for (skills.anole_zig) |f| try expectFile(dir, f.path, f.data);
    const marker = try markerText(testing.allocator, options.version, &skills.anole_zig);
    defer testing.allocator.free(marker);
    try testing.expect(std.mem.startsWith(u8, marker, options.version ++ "\n"));
    try expectFile(dir, marker_name, marker);
    var walker = try dir.walk(testing.allocator);
    defer walker.deinit();
    var found: usize = 0;
    while (try walker.next(testing.io)) |entry| {
        if (entry.kind != .directory) found += 1;
    }
    try testing.expectEqual(skills.anole_zig.len + 1, found);
}

test "skill install: writes the skill and its marker, then is up to date" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "build.zig.zon", .data = zig_init_zon });
    try expectSkill(tmp.dir, &.{"install"}, null, 0, "installed");
    try expectInstalled(tmp.dir);
    try expectFile(tmp.dir, "AGENTS.md", agents_line);
    for ([_][]const []const u8{ &.{"install"}, &.{ "install", "--project", "--force" } }) |args| {
        try expectSkill(tmp.dir, args, null, 0, "up to date");
        try expectInstalled(tmp.dir);
        try expectFile(tmp.dir, "AGENTS.md", agents_line);
    }
}

test "skill install: an edited or hand-installed copy is kept without --force" {
    const io = testing.io;
    const Case = struct { name: []const u8, marked: bool, path: []const u8 };
    for ([_]Case{
        .{ .name = "one file edited", .marked = true, .path = "SKILL.md" },
        .{ .name = "a file added", .marked = true, .path = "mine.md" },
        .{ .name = "the marker edited", .marked = true, .path = marker_name },
        .{ .name = "no marker", .marked = false, .path = "SKILL.md" },
    }) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "# mine\n" });
        if (case.marked) {
            try testing.expectEqual(.installed, try writeSkill(testing.allocator, io, tmp.dir, .update));
        } else try tmp.dir.createDirPath(io, skill_dir);
        var dir = try tmp.dir.openDir(io, skill_dir, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = case.path, .data = "mine\n" });

        try expectSkill(tmp.dir, &.{"install"}, null, 1, "--force");
        try expectFile(dir, case.path, "mine\n");
        try expectFile(tmp.dir, "AGENTS.md", "# mine\n");

        try expectSkill(tmp.dir, &.{ "install", "--force" }, null, 0, "replaced");
        try expectInstalled(tmp.dir);
    }
}

test "skill install: an unmodified copy of another version is replaced" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "" });
    // Another version's copy, with a file this one no longer has.
    const old = [_]skills.File{ .{ .path = "SKILL.md", .data = "old\n" }, .{ .path = "references/gone.md", .data = "gone\n" } };
    var dir = try tmp.dir.createDirPathOpen(io, skill_dir, .{});
    defer dir.close(io);
    try dir.createDirPath(io, "references");
    for (old) |f| try dir.writeFile(io, .{ .sub_path = f.path, .data = f.data });
    const marker = try markerText(testing.allocator, "0.0.1", &old);
    defer testing.allocator.free(marker);
    try dir.writeFile(io, .{ .sub_path = marker_name, .data = marker });

    try expectSkill(tmp.dir, &.{"install"}, null, 0, "replaced");
    try expectInstalled(tmp.dir);
}

test "skill install --user: writes under HOME and leaves AGENTS.md alone" {
    const io = testing.io;
    var home = testing.tmpDir(.{});
    defer home.cleanup();
    var project = testing.tmpDir(.{});
    defer project.cleanup();
    const home_path = try home.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(home_path);
    try project.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "# mine\n" });

    try expectSkill(project.dir, &.{ "install", "--user" }, home_path, 0, "installed");
    try expectInstalled(home.dir);
    try expectFile(project.dir, "AGENTS.md", "# mine\n");
    try testing.expect(!exists(io, project.dir, skill_dir));
    try testing.expect(!exists(io, home.dir, "AGENTS.md"));
}

test "skill install: usage errors write nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const Case = struct { args: []const []const u8, says: []const u8 };
    for ([_]Case{
        .{ .args = &.{ "install", "--project", "--user" }, .says = "cannot be used together" },
        .{ .args = &.{ "install", "--user", "--project" }, .says = "cannot be used together" },
        .{ .args = &.{ "install", "--bogus" }, .says = "anole skill install" },
        .{ .args = &.{ "install", "dir" }, .says = "anole skill install" },
        .{ .args = &.{"remove"}, .says = "anole skill install" },
        .{ .args = &.{ "install", "--user" }, .says = "HOME" },
        .{ .args = &.{"install"}, .says = "no build.zig.zon or AGENTS.md" },
    }) |case| try expectSkill(tmp.dir, case.args, null, exit_usage, case.says);
    try testing.expect(!exists(testing.io, tmp.dir, ".claude"));
}

test "skill install: nothing is written through a symlink that leaves the project" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // making a symlink needs a privilege there
    const io = testing.io;
    const Case = struct { link: []const u8, target: []const u8, code: u8 };
    for ([_]Case{
        .{ .link = ".claude", .target = "../outside", .code = 1 },
        .{ .link = "AGENTS.md", .target = "../outside/AGENTS.md", .code = 1 },
        .{ .link = ".claude", .target = "inside", .code = 0 },
        // The skill itself: kept, and with --force the link goes, not its target.
        .{ .link = skill_dir, .target = "../../../outside", .code = 1 },
    }) |case| {
        errdefer std.debug.print("case: {s} -> {s}\n", .{ case.link, case.target });
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io, "outside");
        var project = try tmp.dir.createDirPathOpen(io, "project", .{});
        defer project.close(io);
        try project.createDirPath(io, "inside");
        try project.writeFile(io, .{ .sub_path = "build.zig.zon", .data = zig_init_zon });
        if (std.fs.path.dirname(case.link)) |parent| try project.createDirPath(io, parent);
        try project.symLink(io, case.target, case.link, .{});

        try expectSkill(project, &.{"install"}, null, case.code, "");
        var outside = try tmp.dir.openDir(io, "outside", .{ .iterate = true });
        defer outside.close(io);
        var it = outside.iterate();
        try testing.expectEqual(null, try it.next(io));
        if (std.mem.eql(u8, case.link, skill_dir)) {
            try expectSkill(project, &.{ "install", "--force" }, null, 0, "replaced");
            try expectInstalled(project);
            var again = outside.iterate();
            try testing.expectEqual(null, try again.next(io));
        }
    }
}

test "the AGENTS.md line is added once, to the file as it was" {
    const io = testing.io;
    const Case = struct { before: ?[]const u8, after: []const u8 };
    for ([_]Case{
        .{ .before = null, .after = agents_line },
        .{ .before = "", .after = agents_line },
        .{ .before = "# mine\n", .after = "# mine\n\n" ++ agents_line },
        .{ .before = "# mine", .after = "# mine\n\n" ++ agents_line },
        .{ .before = "see " ++ skill_dir ++ "\n", .after = "see " ++ skill_dir ++ "\n" },
    }) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        if (case.before) |data| try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = data });
        try addAgentsLine(testing.allocator, io, tmp.dir);
        try addAgentsLine(testing.allocator, io, tmp.dir);
        try expectFile(tmp.dir, "AGENTS.md", case.after);
    }
}

test "new and init write the skill with its marker and keep one that is there" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectEqual(.installed, try writeSkill(testing.allocator, testing.io, tmp.dir, .keep));
    try expectInstalled(tmp.dir);
    var dir = try tmp.dir.openDir(testing.io, skill_dir, .{});
    defer dir.close(testing.io);
    try dir.writeFile(testing.io, .{ .sub_path = "SKILL.md", .data = "mine\n" });
    try testing.expectEqual(.kept, try writeSkill(testing.allocator, testing.io, tmp.dir, .keep));
    try expectFile(dir, "SKILL.md", "mine\n");
}
