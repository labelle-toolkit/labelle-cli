//! `--docker`: build the core `desktop` target inside an `ubuntu:24.04`
//! container (a native or cross `-Dtarget` build). Provider targets never
//! reach here: their hooks, environment contributions and toolchains live
//! on the host, so the pipeline refuses `--docker` for them before anything
//! runs (RFC cli#466 D5, `pipeline/args_resolve.dockerRefused`).
const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");

const zig_toolchain = @import("zig_toolchain.zig");

const host_arch = switch (builtin.target.cpu.arch) {
    .aarch64 => "aarch64",
    .x86_64 => "x86_64",
    else => @compileError("unsupported architecture for docker builds"),
};

const host_target = host_arch ++ "-" ++ @tagName(builtin.target.os.tag);

/// The shell that downloads Zig `version` from ziglang.org into the
/// container. `version` is the one the PROJECT requires (its `zig_version`
/// pin, else the one its engine builds with, else the CLI default): the same
/// resolution a native build uses, so a project on an engine of the Zig 0.16
/// era is not handed the CLI's newer default. It reaches a shell, so anything
/// but a plain version string is refused. Caller owns the slice.
fn installZigScript(allocator: std.mem.Allocator, version: []const u8) ![]u8 {
    if (version.len == 0) return error.InvalidZigVersion;
    for (version) |c| switch (c) {
        '0'...'9', 'a'...'z', 'A'...'Z', '.', '-', '+' => {},
        else => return error.InvalidZigVersion,
    };
    return allocator.print("apt-get update -qq > /dev/null && " ++
        "apt-get install -y -qq curl xz-utils ca-certificates > /dev/null && " ++
        "curl -fsSL https://ziglang.org/download/{0s}/zig-x86_64-linux-{0s}.tar.xz | tar -xJ -C /opt > /dev/null && " ++
        "ln -sf /opt/zig-x86_64-linux-{0s}/zig /usr/local/bin/zig", .{version});
}

test "docker: the container installs the Zig version it is given, and refuses shell text" {
    const a = std.testing.allocator;
    const old = try installZigScript(a, "0.16.0");
    defer a.free(old);
    try std.testing.expect(std.mem.indexOf(u8, old, "/download/0.16.0/zig-x86_64-linux-0.16.0.tar.xz") != null);
    try std.testing.expect(std.mem.indexOf(u8, old, zig_toolchain.DEFAULT_ZIG_VERSION) == null);
    const new = try installZigScript(a, "0.17.1");
    defer a.free(new);
    try std.testing.expect(std.mem.indexOf(u8, new, "/opt/zig-x86_64-linux-0.17.1/zig") != null);
    for ([_][]const u8{ "", "0.16.0; rm -rf /", "$(id)", "0.16.0 ", "a/b" }) |bad| {
        try std.testing.expectError(error.InvalidZigVersion, installZigScript(a, bad));
    }
}

/// Recursively copy a directory tree. `src` and `dst` are absolute paths.
///
/// Nested symlinks (links *inside* the copied tree) are reproduced as
/// symlinks rather than dereferenced. This is deliberate: the assembler
/// only ever links the game's top-level `@embedFile`-able dirs (see
/// `materializeSymlinks`), and `@embedFile` does not need links *within*
/// those dirs followed. Crucially, copying nested symlinks as-is means a
/// circular symlink (e.g. an `assets/` entry pointing at an ancestor dir)
/// can never make `copyTree` recurse forever — recursion only descends
/// into real directories, which form a finite tree.
fn copyTree(allocator: std.mem.Allocator, src: []const u8, dst: []const u8) !void {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();

    try cwd.createDirPath(io, dst);

    var src_dir = try cwd.openDir(io, src, .{ .iterate = true });
    defer src_dir.close(io);

    var iter = src_dir.iterate();
    while (try iter.next(io)) |entry| {
        const src_sub = try std.fs.path.join(allocator, &.{ src, entry.name });
        defer allocator.free(src_sub);
        const dst_sub = try std.fs.path.join(allocator, &.{ dst, entry.name });
        defer allocator.free(dst_sub);

        switch (entry.kind) {
            .directory => try copyTree(allocator, src_sub, dst_sub),
            .file => try cwd.copyFile(src_sub, cwd, dst_sub, io, .{}),
            // Reproduce nested symlinks as symlinks — do NOT dereference
            // them. This avoids unbounded recursion on circular links and
            // is sufficient for `@embedFile`, which only needs the
            // top-level dir links resolved (handled by materializeSymlinks).
            .sym_link => {
                var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const target_len = cwd.readLink(io, src_sub, &link_buf) catch |err| {
                    std.debug.print("labelle: warning: skipping unreadable symlink '{s}' for docker build: {any}\n", .{ src_sub, err });
                    continue;
                };
                cwd.symLink(io, link_buf[0..target_len], dst_sub, .{}) catch |err| {
                    std.debug.print("labelle: warning: could not recreate symlink '{s}' for docker build: {any}\n", .{ dst_sub, err });
                };
            },
            else => {},
        }
    }
}

/// Replace every immediate-child symlink of `target_dir` with a real
/// recursive copy of its resolved content.
///
/// The assembler links the game's `@embedFile`-able directories
/// (`scenes/`, `prefabs/`, `assets/`, `components/`, …) into the target
/// dir as relative symlinks pointing at `../../<folder>` in the project
/// root. The native build resolves those links fine. The Docker build
/// only volume-mounts `.labelle/` (the target dir's parent), so a link
/// like `.labelle/<target>/scenes -> ../../scenes` dangles inside the
/// container — `@embedFile("scenes/main.jsonc")` then fails with
/// FileNotFound at compile time.
///
/// Materializing the links into real directories on the host, before
/// the mount, makes the embedded sources resolve in-container. This is
/// Docker-path-only; the native build path is left untouched. Folder
/// set isn't hard-coded — whatever the assembler linked gets copied —
/// so it can't drift from the assembler's behavior.
///
/// No staleness on iterative builds: this only acts on entries that are
/// *currently symlinks*, but every `labelle build --docker` invocation
/// runs the assembler's `generate` step first (cli.zig calls
/// `assembler_proc.generate` unconditionally before `docker.runBuild`).
/// The assembler's `linkDir` is idempotent and explicitly recreates each
/// game-dir symlink even when the path is already a real directory left
/// over from a prior `materializeSymlinks` run — it detects the
/// `error.NotLink` case, `deleteTree`s the stale copy, and writes a fresh
/// symlink (see labelle-assembler/src/scanner.zig:linkDir). So the
/// materialized copies are transient: they exist only between one
/// `generate` and that build's `docker run`, and are blown away by the
/// next `generate`. A second `--docker` build therefore always sees fresh
/// symlinks here, never a stale real dir.
fn materializeSymlinks(allocator: std.mem.Allocator, target_dir: []const u8) !void {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();

    var dir = cwd.openDir(io, target_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);

    // Collect symlink names first; mutating the tree mid-iteration is
    // unsafe.
    var links: std.ArrayList([]const u8) = .empty;
    defer {
        for (links.items) |n| allocator.free(n);
        links.deinit(allocator);
    }

    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .sym_link) continue;
        try links.append(allocator, try allocator.dupe(u8, entry.name));
    }

    for (links.items) |name| {
        const link_path = try std.fs.path.join(allocator, &.{ target_dir, name });
        defer allocator.free(link_path);

        // Resolve the link to its real on-host location while the link
        // still exists.
        const resolved = std.Io.Dir.cwd().realPathFileAlloc(io, link_path, allocator) catch |err| {
            std.debug.print("labelle: warning: could not resolve '{s}' for docker build: {any}\n", .{ link_path, err });
            continue;
        };
        defer allocator.free(resolved);

        const stat = try cwd.statFile(io, link_path, .{});

        // Replace the link with a real copy of its target.
        try cwd.deleteTree(io, link_path);
        if (stat.kind == .directory) {
            try copyTree(allocator, resolved, link_path);
        } else {
            try cwd.copyFile(resolved, cwd, link_path, io, .{});
        }
    }
}

fn zigCacheDir(allocator: std.mem.Allocator) ![]const u8 {
    const env = config.globalEnviron();
    if (env.getAlloc(allocator, "ZIG_GLOBAL_CACHE_DIR")) |dir| {
        return dir;
    } else |_| {}

    if (env.getAlloc(allocator, "HOME")) |home| {
        defer allocator.free(home);
        return std.fs.path.join(allocator, &.{ home, ".cache", "zig" });
    } else |_| {}

    return error.NoCacheDir;
}

/// Sanitize a user-supplied target triple to prevent shell injection.
/// Only allows [A-Za-z0-9_.-]; replaces any other byte with '_'.
fn sanitizeTarget(allocator: std.mem.Allocator, target: []const u8) ![]u8 {
    var sanitized = try allocator.alloc(u8, target.len);
    for (target, 0..) |c, i| {
        sanitized[i] = switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-' => c,
            else => '_',
        };
    }
    return sanitized;
}

/// The container's shell: install Zig, then build `subdir` of the mounted
/// `.labelle/` ONCE with `build_cmd`. The assembler's `build.zig.zon`
/// fingerprint is already valid (cli#507), so there is no probe build and
/// no `build.zig.zon` patch first. Caller owns the slice.
fn containerScript(allocator: std.mem.Allocator, install_zig: []const u8, subdir: []const u8, build_cmd: []const u8) ![]u8 {
    return allocator.print("{s} && cd /labelle/{s} && {s}", .{ install_zig, subdir, build_cmd });
}

test "docker: the container builds once and leaves build.zig.zon alone (cli#507)" {
    const a = std.testing.allocator;
    const script = try containerScript(a, "INSTALL", "game_desktop", "zig build -Dtarget=x86_64-linux");
    defer a.free(script);
    try std.testing.expectEqualStrings("INSTALL && cd /labelle/game_desktop && zig build -Dtarget=x86_64-linux", script);
}

/// Run `zig build` inside a Docker container with inherited stdio, sharing
/// the host Zig cache. macOS targets never get here: argument parsing refuses
/// them (cli#471 X3). Returns the exit code of the docker process.
pub fn runBuild(allocator: std.mem.Allocator, project_dir: []const u8, target_dir: []const u8, target_override: ?[]const u8, optimize: ?[]const u8) !u8 {
    const required = try zig_toolchain.resolveRequiredVersion(allocator, project_dir);
    defer allocator.free(required.version);
    const install_zig = try installZigScript(allocator, required.version);
    defer allocator.free(install_zig);
    const abs_target = try std.Io.Dir.cwd().realPathFileAlloc(config.globalIo(), target_dir, allocator);
    defer allocator.free(abs_target);

    // The assembler links the game's @embedFile-able dirs (scenes/,
    // prefabs/, assets/, …) into the target dir as relative symlinks
    // pointing outside .labelle/. The docker volume only mounts
    // .labelle/, so those links dangle in-container and @embedFile
    // fails at compile time. Dereference them into real copies on the
    // host before the mount. Native builds never call this.
    try materializeSymlinks(allocator, abs_target);

    const parent = std.fs.path.dirname(abs_target) orelse return error.InvalidPath;
    const subdir = std.fs.path.basename(abs_target);

    const labelle_vol = try allocator.print("{s}:/labelle", .{parent});
    defer allocator.free(labelle_vol);

    // Build the zig command with -Dtarget and optional -Doptimize flags.
    // Sanitize target_override to prevent shell injection.
    const sanitized_target = if (target_override) |t| try sanitizeTarget(allocator, t) else null;
    defer if (sanitized_target) |s| allocator.free(s);
    const effective_target: []const u8 = sanitized_target orelse host_target;

    const optimize_part = if (optimize) |opt|
        try allocator.print(" -Doptimize={s}", .{opt})
    else
        null;
    defer if (optimize_part) |o| allocator.free(o);

    const effective_cmd = try allocator.print("zig build -Dtarget={s}{s}", .{ effective_target, optimize_part orelse "" });
    defer allocator.free(effective_cmd);

    const script = try containerScript(allocator, install_zig, subdir, effective_cmd);
    defer allocator.free(script);

    // Share the host Zig cache for pre-fetched packages.
    if (zigCacheDir(allocator)) |cache_dir| {
        defer allocator.free(cache_dir);
        const cache_vol = try allocator.print("{s}:/root/.cache/zig", .{cache_dir});
        defer allocator.free(cache_vol);

        return spawnAndWait(allocator, &.{ "docker", "run", "--rm", "-v", labelle_vol, "-v", cache_vol, "ubuntu:24.04", "bash", "-c", script });
    } else |_| {}

    return spawnAndWait(allocator, &.{ "docker", "run", "--rm", "-v", labelle_vol, "ubuntu:24.04", "bash", "-c", script });
}

fn spawnAndWait(allocator: std.mem.Allocator, argv: []const []const u8) !u8 {
    _ = allocator;
    const io = config.globalIo();
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });

    const term = try child.wait(io);
    return switch (term) {
        .exited => |code| code,
        .signal => |sig| {
            std.debug.print("labelle: docker killed by signal {d}\n", .{@backingInt(sig)});
            return 1;
        },
        .stopped => |sig| {
            std.debug.print("labelle: docker stopped by signal {d}\n", .{@backingInt(sig)});
            return 1;
        },
        .unknown => |val| {
            std.debug.print("labelle: docker unknown termination {d}\n", .{val});
            return 1;
        },
    };
}
