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

/// The container's shell: install Zig, then build in the container's
/// `workdir` (the target dir, `planMounts`) ONCE with `build_cmd`. The assembler's `build.zig.zon`
/// fingerprint is already valid (cli#507), so there is no probe build and
/// no `build.zig.zon` patch first. Caller owns the slice.
fn containerScript(allocator: std.mem.Allocator, install_zig: []const u8, workdir: []const u8, build_cmd: []const u8) ![]u8 {
    // `workdir` mirrors host directory names (cli#331): single-quote it for
    // the shell, an embedded `'` as `'\''`.
    var quoted: std.ArrayList(u8) = .empty;
    defer quoted.deinit(allocator);
    try quoted.append(allocator, '\'');
    for (workdir) |c| {
        if (c == '\'') try quoted.appendSlice(allocator, "'\\''") else try quoted.append(allocator, c);
    }
    try quoted.append(allocator, '\'');
    return allocator.print("{s} && cd {s} && {s}", .{ install_zig, quoted.items, build_cmd });
}

test "docker: the container builds once and leaves build.zig.zon alone (cli#507)" {
    const a = std.testing.allocator;
    const script = try containerScript(a, "INSTALL", "/labelle/game_desktop", "zig build -Dtarget=x86_64-linux");
    defer a.free(script);
    try std.testing.expectEqualStrings("INSTALL && cd '/labelle/game_desktop' && zig build -Dtarget=x86_64-linux", script);
    const odd = try containerScript(a, "I", "/labelle/it's $(id)/d", "B");
    defer a.free(odd);
    try std.testing.expectEqualStrings("I && cd '/labelle/it'\\''s $(id)/d' && B", odd);
}

/// Every `.path = "<str>"` dependency of a `build.zig.zon` source, decoded,
/// in source order (cli#331). A lexical scan over Zig tokens — comments and
/// the `.url`/`.hash` of fetched dependencies are ignored, and a `.paths`
/// list (the package's own files) is a different identifier. Caller owns
/// the list and its items.
fn zonPathDeps(allocator: std.mem.Allocator, source: [:0]const u8) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }
    var tokenizer: std.zig.Tokenizer = .init(source);
    // The last three tokens, to match `.` `path` `=` `"…"`.
    var prev: [3]std.zig.Token.Tag = .{ .invalid, .invalid, .invalid };
    var prev_ident_is_path = false;
    while (true) {
        const tok = tokenizer.next();
        if (tok.tag == .eof) break;
        if (tok.tag == .string_literal and prev[0] == .period and prev[1] == .identifier and prev_ident_is_path and prev[2] == .equal) {
            const decoded = std.zig.string_literal.parseAlloc(allocator, source[tok.loc.start..tok.loc.end]) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidZon,
            };
            errdefer allocator.free(decoded);
            try out.append(allocator, decoded);
        }
        if (tok.tag == .identifier) prev_ident_is_path = std.mem.eql(u8, source[tok.loc.start..tok.loc.end], "path");
        prev = .{ prev[1], prev[2], tok.tag };
    }
    return out;
}

test "docker: the path dependencies of a build.zig.zon are found, nothing else (cli#331)" {
    const a = std.testing.allocator;
    const src =
        \\.{
        \\    .name = .game,
        \\    // .path = "../commented-out",
        \\    .paths = .{ "build.zig", "src" },
        \\    .dependencies = .{
        \\        .engine = .{ .url = "https://example.com/e.tar.gz", .hash = "e-1" },
        \\        .labelle_fsm = .{ .path = "../../../labelle-fsm" },
        \\        .local = .{
        \\            .path = "../../plugins/local",
        \\            .lazy = true,
        \\        },
        \\    },
        \\}
    ;
    var deps = try zonPathDeps(a, src);
    defer {
        for (deps.items) |p| a.free(p);
        deps.deinit(a);
    }
    try std.testing.expectEqual(@as(usize, 2), deps.items.len);
    try std.testing.expectEqualStrings("../../../labelle-fsm", deps.items[0]);
    try std.testing.expectEqualStrings("../../plugins/local", deps.items[1]);
}

/// Where the container mounts what it builds. `.labelle/` lands at
/// `/labelle` when nothing outside it is needed, exactly as before.
const container_root = "/labelle";

/// One `docker run -v host:container[:ro]` volume.
const Mount = struct {
    host: []const u8,
    container: []const u8,
    read_only: bool,
};

/// The container layout of a `--docker` build (cli#331).
const MountPlan = struct {
    mounts: []Mount,
    /// The container directory the build runs in (the target dir).
    workdir: []const u8,
};

/// Whether `path` is `dir` or lies under it (both resolved, native).
fn isWithin(dir: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, dir)) return false;
    if (path.len == dir.len) return true;
    if (dir.len > 0 and std.fs.path.isSep(dir[dir.len - 1])) return true;
    return std.fs.path.isSep(path[dir.len]);
}

/// `container_root` + `path` relative to `base` (`path` is within `base`),
/// with `/` separators whatever the host's.
fn containerPath(allocator: std.mem.Allocator, base: []const u8, path: []const u8) ![]u8 {
    var rel = path[base.len..];
    while (rel.len > 0 and std.fs.path.isSep(rel[0])) rel = rel[1..];
    if (rel.len == 0) return allocator.dupe(u8, container_root);
    const out = try allocator.alloc(u8, container_root.len + 1 + rel.len);
    @memcpy(out[0..container_root.len], container_root);
    out[container_root.len] = '/';
    for (rel, out[container_root.len + 1 ..]) |c, *o| o.* = if (std.fs.path.isSep(c)) '/' else c;
    return out;
}

/// Plan the container's volumes so every relative path the build follows
/// resolves in-container exactly as on the host (cli#331). `labelle_dir` is
/// the host `.labelle/` (resolved), `target_dir` the target dir inside it,
/// `dep_dirs` the resolved host directories of the path dependencies the
/// generated `build.zig.zon` (transitively) references.
///
/// The host layout is mirrored under `container_root` from the deepest
/// directory containing all of them, so a `.path = "../../../labelle-fsm"`
/// from `.labelle/<target>/` lands on the sibling checkout's mount. Only
/// `.labelle/` (read-write: the build writes its cache and output there)
/// and each dependency directory outside it (read-only: the build never
/// writes there) are mounted — never their common ancestor. A dependency
/// inside an already-mounted directory needs no volume of its own.
/// Everything is allocated in `arena`.
fn planMounts(arena: std.mem.Allocator, labelle_dir: []const u8, target_dir: []const u8, dep_dirs: []const []const u8) !MountPlan {
    // The deepest common ancestor of `.labelle/` and every dependency.
    var base: []const u8 = labelle_dir;
    for (dep_dirs) |dep| {
        while (!isWithin(base, dep)) {
            // No common ancestor: e.g. two Windows drives.
            base = std.fs.path.dirname(base) orelse return error.NoCommonAncestor;
        }
    }

    var mounts: std.ArrayList(Mount) = .empty;
    try mounts.append(arena, .{ .host = labelle_dir, .container = try containerPath(arena, base, labelle_dir), .read_only = false });
    for (dep_dirs, 0..) |dep, i| {
        if (isWithin(labelle_dir, dep)) continue;
        // Covered by another dependency's volume (or a duplicate of one).
        const covered = for (dep_dirs, 0..) |other, j| {
            if (i == j or isWithin(labelle_dir, other)) continue;
            if (std.mem.eql(u8, other, dep)) {
                if (j < i) break true;
            } else if (isWithin(other, dep)) break true;
        } else false;
        if (covered) continue;
        try mounts.append(arena, .{ .host = dep, .container = try containerPath(arena, base, dep), .read_only = true });
    }
    return .{ .mounts = mounts.items, .workdir = try containerPath(arena, base, target_dir) };
}

test "docker: no path dependency keeps the old single /labelle volume" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const plan = try planMounts(arena_state.allocator(), "/home/u/game/.labelle", "/home/u/game/.labelle/desktop_core", &.{});
    try std.testing.expectEqual(@as(usize, 1), plan.mounts.len);
    try std.testing.expectEqualStrings("/home/u/game/.labelle", plan.mounts[0].host);
    try std.testing.expectEqualStrings("/labelle", plan.mounts[0].container);
    try std.testing.expect(!plan.mounts[0].read_only);
    try std.testing.expectEqualStrings("/labelle/desktop_core", plan.workdir);
}

test "docker: sibling path deps are mounted where the build's relative paths reach (cli#331)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // `.labelle/desktop_core/build.zig.zon` -> `../../../labelle-fsm`
    // (a sibling of the project) and `../../plugins/local` (inside it).
    const plan = try planMounts(arena, "/home/u/prj/game/.labelle", "/home/u/prj/game/.labelle/desktop_core", &.{
        "/home/u/prj/labelle-fsm",
        "/home/u/prj/game/plugins/local",
        "/home/u/prj/labelle-fsm/sub", // covered by labelle-fsm's volume
        "/home/u/prj/labelle-fsm", // duplicate
        "/home/u/prj/game/.labelle/vendored", // inside .labelle/
    });
    try std.testing.expectEqual(@as(usize, 3), plan.mounts.len);
    try std.testing.expectEqualStrings("/labelle/game/.labelle", plan.mounts[0].container);
    try std.testing.expect(!plan.mounts[0].read_only);
    try std.testing.expectEqualStrings("/home/u/prj/labelle-fsm", plan.mounts[1].host);
    try std.testing.expectEqualStrings("/labelle/labelle-fsm", plan.mounts[1].container);
    try std.testing.expect(plan.mounts[1].read_only);
    try std.testing.expectEqualStrings("/labelle/game/plugins/local", plan.mounts[2].container);
    try std.testing.expectEqualStrings("/labelle/game/.labelle/desktop_core", plan.workdir);
    // The relative path the generated build.zig.zon carries resolves, in
    // the container, onto the sibling's volume.
    const resolved = try std.fs.path.resolvePosix(arena, &.{ plan.workdir, "../../../labelle-fsm" });
    try std.testing.expectEqualStrings(plan.mounts[1].container, resolved);
}

test "docker: a dependency with no common ancestor is refused, not dropped" {
    if (builtin.os.tag != .windows) return;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.NoCommonAncestor, planMounts(arena_state.allocator(), "C:\\g\\.labelle", "C:\\g\\.labelle\\d", &.{"D:\\fsm"}));
}

/// Read `zon_dir/build.zig.zon` (absent: no dependencies) and, for each
/// relative `.path` dependency, resolve it against `zon_dir`, record it in
/// `found` and follow its own `build.zig.zon` — a sibling's path deps are
/// the build's too (cli#331). An absolute `.path` cannot be mirrored into
/// the container and is refused loudly; a directory missing on the host is
/// left unmounted with a warning (the in-container build then reports it, as
/// a native build would). Everything is allocated in `arena`.
fn collectPathDeps(arena: std.mem.Allocator, zon_dir: []const u8, found: *std.ArrayList([]const u8)) !void {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    const zon_path = try std.fs.path.join(arena, &.{ zon_dir, "build.zig.zon" });
    const source = cwd.readFileAllocOptions(io, zon_path, arena, .limited(16 << 20), .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    var deps = zonPathDeps(arena, source) catch |err| {
        if (err == error.InvalidZon) std.debug.print("labelle: --docker: could not read the path dependencies of '{s}'\n", .{zon_path});
        return err;
    };
    defer deps.deinit(arena);
    for (deps.items) |rel| {
        if (std.fs.path.isAbsolute(rel)) {
            std.debug.print("labelle: --docker: '{s}' has an absolute path dependency '{s}', which cannot be mounted into the build container\n" ++
                "  make it relative, or build without --docker\n", .{ zon_path, rel });
            return error.AbsolutePathDependency;
        }
        const dir = try std.fs.path.resolveAlloc(arena, &.{ zon_dir, rel });
        const seen = for (found.items) |f| {
            if (std.mem.eql(u8, f, dir)) break true;
        } else false;
        if (seen) continue;
        cwd.access(io, dir, .{}) catch {
            std.debug.print("labelle: warning: --docker: path dependency '{s}' of '{s}' does not exist on this host; it is not mounted\n", .{ dir, zon_path });
            continue;
        };
        try found.append(arena, dir);
        try collectPathDeps(arena, dir, found);
    }
}

test "docker: path deps are collected transitively, resolved against their own package" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = config.globalIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "prj/game/.labelle/desktop_core");
    try tmp.dir.createDirPath(io, "prj/labelle-fsm");
    try tmp.dir.createDirPath(io, "prj/labelle-core");
    try tmp.dir.writeFile(io, .{ .sub_path = "prj/game/.labelle/desktop_core/build.zig.zon", .data = ".{ .dependencies = .{ .fsm = .{ .path = \"../../../labelle-fsm\" }, .gone = .{ .path = \"../../../missing\" } } }" });
    // A cycle back to the target must terminate.
    try tmp.dir.writeFile(io, .{ .sub_path = "prj/labelle-fsm/build.zig.zon", .data = ".{ .dependencies = .{ .core = .{ .path = \"../labelle-core\" }, .back = .{ .path = \"../game/.labelle/desktop_core\" } } }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "prj/labelle-core/build.zig.zon", .data = ".{ .dependencies = .{ .fsm = .{ .path = \"../labelle-fsm\" } } }" });
    const prj = try tmp.dir.realPathFileAlloc(io, "prj", arena);
    const target = try std.fs.path.join(arena, &.{ prj, "game", ".labelle", "desktop_core" });

    var found: std.ArrayList([]const u8) = .empty;
    try collectPathDeps(arena, target, &found);
    try std.testing.expectEqual(@as(usize, 3), found.items.len);
    try std.testing.expectEqualStrings(try std.fs.path.join(arena, &.{ prj, "labelle-fsm" }), found.items[0]);
    try std.testing.expectEqualStrings(try std.fs.path.join(arena, &.{ prj, "labelle-core" }), found.items[1]);
    try std.testing.expectEqualStrings(target, found.items[2]);

    try tmp.dir.writeFile(io, .{ .sub_path = "prj/labelle-core/build.zig.zon", .data = ".{ .dependencies = .{ .abs = .{ .path = \"/opt/abs\" } } }" });
    var found2: std.ArrayList([]const u8) = .empty;
    try std.testing.expectError(error.AbsolutePathDependency, collectPathDeps(arena, target, &found2));
}

/// One `--mount` bind spec. `-v` splits its value on `:`, so a directory
/// named e.g. `fsm:dev` cannot be described with it; `--mount` takes
/// comma-separated `key=value` fields parsed as CSV, so a field holding a
/// `,` or `"` is quoted (with `"` doubled). Allocated in `arena`.
fn bindMountSpec(arena: std.mem.Allocator, host: []const u8, container: []const u8, read_only: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "type=bind,");
    try appendCsvField(arena, &out, "source=", host);
    try out.append(arena, ',');
    try appendCsvField(arena, &out, "target=", container);
    if (read_only) try out.appendSlice(arena, ",readonly");
    return out.items;
}

fn appendCsvField(arena: std.mem.Allocator, out: *std.ArrayList(u8), key: []const u8, value: []const u8) !void {
    const quote = std.mem.indexOfAny(u8, value, ",\"") != null;
    if (quote) try out.append(arena, '"');
    try out.appendSlice(arena, key);
    for (value) |c| {
        if (c == '"') try out.append(arena, '"');
        try out.append(arena, c);
    }
    if (quote) try out.append(arena, '"');
}

/// The `docker run` argv for `plan`, with the optional shared Zig cache
/// volume. Allocated in `arena`.
fn dockerArgv(arena: std.mem.Allocator, plan: MountPlan, cache_dir: ?[]const u8, script: []const u8) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "docker", "run", "--rm" });
    for (plan.mounts) |m| {
        try argv.append(arena, "--mount");
        try argv.append(arena, try bindMountSpec(arena, m.host, m.container, m.read_only));
    }
    if (cache_dir) |dir| {
        try argv.append(arena, "--mount");
        try argv.append(arena, try bindMountSpec(arena, dir, "/root/.cache/zig", false));
    }
    try argv.appendSlice(arena, &.{ "ubuntu:24.04", "bash", "-c", script });
    return argv.items;
}

test "docker: the argv mounts .labelle read-write, siblings read-only, then the cache" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const plan = try planMounts(arena, "/p/game/.labelle", "/p/game/.labelle/desktop_core", &.{"/p/labelle-fsm"});
    const argv = try dockerArgv(arena, plan, "/home/u/.cache/zig", "SCRIPT");
    const expected = [_][]const u8{
        "docker",
        "run",
        "--rm",
        "--mount",
        "type=bind,source=/p/game/.labelle,target=/labelle/game/.labelle",
        "--mount",
        "type=bind,source=/p/labelle-fsm,target=/labelle/labelle-fsm,readonly",
        "--mount",
        "type=bind,source=/home/u/.cache/zig,target=/root/.cache/zig",
        "ubuntu:24.04",
        "bash",
        "-c",
        "SCRIPT",
    };
    try std.testing.expectEqual(expected.len, argv.len);
    for (expected, argv) |e, got| try std.testing.expectEqualStrings(e, got);
    const no_cache = try dockerArgv(arena, plan, null, "SCRIPT");
    try std.testing.expectEqual(expected.len - 2, no_cache.len);
}

test "docker: mount specs keep ':' in paths and quote ',' and '\"'" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "type=bind,source=/p/fsm:dev,target=/labelle/fsm:dev,readonly",
        try bindMountSpec(arena, "/p/fsm:dev", "/labelle/fsm:dev", true),
    );
    try std.testing.expectEqualStrings(
        "type=bind,\"source=/p/a,b\",\"target=/labelle/a\"\"b\"",
        try bindMountSpec(arena, "/p/a,b", "/labelle/a\"b", false),
    );
}

/// Run `zig build` inside a Docker container with inherited stdio, sharing
/// the host Zig cache. macOS targets never get here: argument parsing refuses
/// them (cli#471 X3), and provider targets (any `--platform` but `desktop`) are
/// refused before anything runs (RFC cli#466 D5) — so the `-Dtarget` is the
/// `desktop` target's: `--target`, else this (non-macOS) host's. Returns the
/// exit code of the docker process.
pub fn runBuild(allocator: std.mem.Allocator, project_dir: []const u8, target_dir: []const u8, target_override: ?[]const u8, optimize: ?[]const u8) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const required = try zig_toolchain.resolveRequiredVersion(allocator, project_dir);
    defer allocator.free(required.version);
    const install_zig = try installZigScript(arena, required.version);
    const abs_target = try std.Io.Dir.cwd().realPathFileAlloc(config.globalIo(), target_dir, arena);

    // The assembler links the game's @embedFile-able dirs (scenes/,
    // prefabs/, assets/, …) into the target dir as relative symlinks
    // pointing outside .labelle/. The docker volume only mounts
    // .labelle/, so those links dangle in-container and @embedFile
    // fails at compile time. Dereference them into real copies on the
    // host before the mount. Native builds never call this.
    try materializeSymlinks(allocator, abs_target);

    const labelle_dir = std.fs.path.dirname(abs_target) orelse return error.InvalidPath;

    // The generated build.zig.zon may reference checkouts outside
    // .labelle/ by relative path (a local plugin next to the project):
    // mount them where those paths reach in-container (cli#331).
    var dep_dirs: std.ArrayList([]const u8) = .empty;
    try collectPathDeps(arena, abs_target, &dep_dirs);
    const plan = planMounts(arena, labelle_dir, abs_target, dep_dirs.items) catch |err| switch (err) {
        error.NoCommonAncestor => {
            std.debug.print("labelle: --docker: the path dependencies of '{s}' share no common directory with it (different drives?), so they cannot be mounted; build without --docker\n", .{abs_target});
            return err;
        },
        else => return err,
    };

    // Build the zig command with -Dtarget and optional -Doptimize flags.
    // Sanitize target_override to prevent shell injection.
    const effective_target: []const u8 = if (target_override) |t| try sanitizeTarget(arena, t) else host_target;
    const optimize_part: []const u8 = if (optimize) |opt| try arena.print(" -Doptimize={s}", .{opt}) else "";
    const effective_cmd = try arena.print("zig build -Dtarget={s}{s}", .{ effective_target, optimize_part });

    const script = try containerScript(arena, install_zig, plan.workdir, effective_cmd);

    // Share the host Zig cache for pre-fetched packages. Unlike `-v`,
    // `--mount` refuses a missing source, so create it first; if that
    // fails, build without the (optional) shared cache.
    const cache_dir: ?[]const u8 = blk: {
        const dir = zigCacheDir(arena) catch break :blk null;
        std.Io.Dir.cwd().createDirPath(config.globalIo(), dir) catch break :blk null;
        break :blk dir;
    };
    return spawnAndWait(allocator, try dockerArgv(arena, plan, cache_dir, script));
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
