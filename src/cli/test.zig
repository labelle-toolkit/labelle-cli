const std = @import("std");
const config = @import("config.zig");
const runner = @import("runner.zig");
const pipeline = @import("pipeline.zig");

/// Directory names that hold generated, cached, or vendored output
/// rather than user-authored source. We prune them at the iterator
/// level so `labelle test` doesn't recurse into the assembler's
/// emitted build tree (which has its own `zig build test`) or into
/// large dependency caches.
///
/// `.claude` holds Claude Code worktrees (snapshot copies of the
/// project under `.claude/worktrees/<id>/`), which would otherwise
/// double-count every `.zig` file in the tree against stale checkouts.
///
/// `tests/` is the assembler convention (>=0.13.0): files there get
/// wired into the generated `.labelle/<backend>/build.zig`'s `test`
/// step, which we invoke separately after the walk. Running bare
/// `zig test <file>` on them would fail because the test compile
/// unit needs the project's full module graph.
const skip_dirs = [_][]const u8{
    ".labelle",
    "zig-out",
    "zig-cache",
    ".zig-cache",
    ".git",
    ".claude",
    "node_modules",
    "tests",
};

const TestStats = struct {
    files_run: usize = 0,
    files_with_tests: usize = 0,
    files_failed: usize = 0,
};

const usage = "  usage: labelle test [dir] [--verbose] [--no-libs]\n";

/// Run in-file Zig tests across the project's source tree.
///
/// Walks the project directory for `.zig` files, skipping generated
/// and cache directories, then invokes `zig test <file>` on each file
/// that contains a `test` block. Aggregates results and returns a
/// non-zero error on any failure so this is usable from CI.
pub fn cmdTest(allocator: std.mem.Allocator, cmd_args: []const []const u8) !void {
    var project_dir: []const u8 = ".";
    var verbose = false;
    var skip_libs = false;
    var dir_set = false;

    for (cmd_args) |arg| {
        if (std.mem.eql(u8, arg, "--verbose") or std.mem.eql(u8, arg, "-v")) {
            verbose = true;
        } else if (std.mem.eql(u8, arg, "--no-libs")) {
            // Skip the project-tree walk entirely. Useful in CI where a
            // separate job already runs `cd libs/<lib> && zig build test`
            // and the comprehensive `labelle test` job only needs the
            // game-side `.labelle/<backend>_<platform>/` step.
            skip_libs = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            std.debug.print("labelle test: unknown flag '{s}'\n", .{arg});
            std.debug.print(usage, .{});
            return error.UnknownFlag;
        } else if (!dir_set) {
            project_dir = arg;
            dir_set = true;
        } else {
            std.debug.print("labelle test: unexpected argument '{s}'\n", .{arg});
            std.debug.print(usage, .{});
            return error.TooManyArguments;
        }
    }

    // Confirm we're in a labelle project. Use the quiet variant so we
    // don't double-print: the inner reader already logs "could not
    // read ..." which would duplicate the friendly hint below.
    var probe_arena = std.heap.ArenaAllocator.init(allocator);
    defer probe_arena.deinit();
    _ = config.readProjectConfigQuiet(probe_arena.allocator(), project_dir) catch |err| {
        if (err == error.FileNotFound) {
            std.debug.print("\n  No project.labelle found in '{s}'.\n\n", .{project_dir});
            std.debug.print("  Run `labelle test` from the root of a labelle project.\n\n", .{});
        }
        // Propagate so CI exits non-zero on a misconfigured invocation.
        return err;
    };

    var stats = TestStats{};
    if (!skip_libs) {
        try discoverAndRun(allocator, project_dir, &stats, verbose);
    }

    try runGameTests(allocator, project_dir, &stats, verbose, .{});

    // "test target(s)", not "tests": each is one `zig test`/`zig build test`
    // invocation. The per-test count is Zig's own summary, printed above by
    // the game-side step (assembler#722: "1 ran tests" read as one TEST).
    std.debug.print("\nlabelle test: {d} file(s) scanned, {d} test target(s) run, {d} failed\n", .{
        stats.files_run,
        stats.files_with_tests,
        stats.files_failed,
    });

    // Return an error rather than calling `std.process.exit` so the
    // caller's `defer` blocks (allocator deinit, arena cleanup) run.
    if (stats.files_failed > 0) return error.TestsFailed;
}

/// Open the project root and recursively walk it, pruning skip dirs.
fn discoverAndRun(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    stats: *TestStats,
    verbose: bool,
) !void {
    const io = config.globalIo();
    var root_dir = std.Io.Dir.cwd().openDir(io, project_dir, .{ .iterate = true }) catch |err| {
        std.debug.print("labelle test: could not open '{s}': {any}\n", .{ project_dir, err });
        return error.OpenFailed;
    };
    defer root_dir.close(io);

    var rel_buf: std.ArrayList(u8) = .empty;
    defer rel_buf.deinit(allocator);

    try walkDir(allocator, project_dir, &root_dir, &rel_buf, stats, verbose);
}

/// Recursive directory walker that maintains `rel_buf` as the
/// project-relative path of the entry currently being processed.
/// Prunes `skip_dirs` so the walker never descends into them.
fn walkDir(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    dir: *std.Io.Dir,
    rel_buf: *std.ArrayList(u8),
    stats: *TestStats,
    verbose: bool,
) !void {
    const io = config.globalIo();
    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        const saved_len = rel_buf.items.len;
        defer rel_buf.shrinkRetainingCapacity(saved_len);

        if (saved_len > 0) try rel_buf.append(allocator, std.fs.path.sep);
        try rel_buf.appendSlice(allocator, entry.name);

        switch (entry.kind) {
            .directory => {
                if (isSkipDir(entry.name)) continue;
                var sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch |err| {
                    std.debug.print("labelle test: could not open '{s}': {any}\n", .{ rel_buf.items, err });
                    continue;
                };
                defer sub.close(io);

                // A directory that is itself a repository root — a git
                // worktree, a submodule, or a plain nested clone — holds
                // a *different* revision of some project. Walking into
                // it recompiles and re-runs whole libraries from another
                // branch as if they were ours, and a stale copy that no
                // longer compiles fails `labelle test` for reasons that
                // are invisible in the working tree. Prune it.
                //
                // Keyed on the `.git` marker rather than on a directory
                // name: the containing folder can be called anything
                // (`.worktrees/`, `vendor/`, `wt/`), which is exactly
                // why `skip_dirs` never caught these.
                if (isNestedCheckout(&sub)) {
                    // Announce UNCONDITIONALLY, not just under
                    // `--verbose`. #691 was exactly the failure mode
                    // where `labelle test` printed a clean summary and
                    // exited 0 while a library's tests never ran; a
                    // prune that is only visible behind a flag
                    // reintroduces a quieter version of that shape. A
                    // submodule-vendored package is live build input
                    // and is indistinguishable from a parked worktree
                    // by the `.git` marker alone, so the user is the
                    // one who has to notice.
                    std.debug.print("  note: skipping {s} — nested git checkout (worktree/submodule); its tests are NOT run\n", .{rel_buf.items});
                    continue;
                }

                // If the subdir has its own build.zig, it's a
                // self-contained Zig package — defer to `zig build
                // test` there instead of walking its source tree.
                // Bare `zig test <file>` can't reconstruct the
                // module-graph wiring (`--dep`, `--mod`) that
                // standalone test files relying on `@import("<lib>")`
                // need; only the package's build.zig has that.
                if (hasBuildZig(&sub)) {
                    stats.files_with_tests += 1;
                    std.debug.print("  build-test {s}\n", .{rel_buf.items});
                    const ok = try runZigBuildTest(allocator, project_dir, rel_buf.items);
                    if (!ok) {
                        stats.files_failed += 1;
                        std.debug.print("    FAILED: {s} (zig build test)\n", .{rel_buf.items});
                    }
                    continue;
                }

                try walkDir(allocator, project_dir, &sub, rel_buf, stats, verbose);
            },
            .file => {
                if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;

                // `rel_buf.items` is reused on the next iteration, but
                // we don't append anything else within this branch, so
                // the slice is valid for the duration of the file ops.
                const rel_path = rel_buf.items;

                const full_path = try std.fs.path.join(allocator, &.{ project_dir, rel_path });
                defer allocator.free(full_path);

                stats.files_run += 1;
                const has_tests = fileHasTestBlock(allocator, full_path) catch |err| {
                    std.debug.print("labelle test: could not read '{s}': {any}\n", .{ rel_path, err });
                    stats.files_failed += 1;
                    continue;
                };
                if (!has_tests) {
                    if (verbose) std.debug.print("  skip {s} (no test blocks)\n", .{rel_path});
                    continue;
                }

                stats.files_with_tests += 1;
                std.debug.print("  test {s}\n", .{rel_path});
                const ok = try runZigTest(allocator, project_dir, rel_path);
                if (!ok) {
                    stats.files_failed += 1;
                    std.debug.print("    FAILED: {s}\n", .{rel_path});
                }
            },
            else => {},
        }
    }
}

/// True when `name` is a top-level directory we never descend into.
fn isSkipDir(name: []const u8) bool {
    for (skip_dirs) |skip| {
        if (std.mem.eql(u8, name, skip)) return true;
    }
    return false;
}

/// True when `dir` is the root of its own git checkout: a linked
/// worktree, a submodule, or a nested clone.
///
/// Tests for the *existence* of a `.git` entry and deliberately
/// ignores its kind. In a plain clone `.git` is a directory; in a
/// worktree or a submodule it is a regular FILE containing a
/// `gitdir: <path>` pointer. A kind check would therefore miss the
/// two cases (#371) that actually bite: `git worktree add` and
/// submodules both drop a *file*.
fn isNestedCheckout(dir: *std.Io.Dir) bool {
    dir.access(config.globalIo(), ".git", .{}) catch return false;
    return true;
}

/// Cheap heuristic: scan the source for a `test` keyword followed by
/// either a string literal or a brace, which catches both
/// `test "name" { ... }` and `test { ... }` forms — including the
/// Zig-allowed newline-after-keyword variant. Avoids spawning a
/// `zig test` process for every .zig file in the tree, most of which
/// (components, scripts, hooks) won't have inline tests.
fn fileHasTestBlock(allocator: std.mem.Allocator, path: []const u8) !bool {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(config.globalIo(), path, allocator, .limited(4 * 1024 * 1024));
    defer allocator.free(bytes);

    var i: usize = 0;
    while (i < bytes.len) {
        const idx = std.mem.indexOfPos(u8, bytes, i, "test") orelse return false;
        const at_word_boundary = idx == 0 or isIdentifierBoundary(bytes[idx - 1]);
        const after = idx + "test".len;
        if (at_word_boundary and after < bytes.len) {
            var j = after;
            while (j < bytes.len and std.ascii.isWhitespace(bytes[j])) : (j += 1) {}
            if (j < bytes.len and (bytes[j] == '{' or bytes[j] == '"')) return true;
        }
        i = idx + 1;
    }
    return false;
}

fn isIdentifierBoundary(c: u8) bool {
    return !(std.ascii.isAlphanumeric(c) or c == '_');
}

/// Run `zig test <rel_path>` from `cwd` with inherited stdio. Running
/// in `cwd` (the project root) means tests that touch relative paths
/// see the same filesystem layout as `zig build run` would. Delegates
/// the spawn/wait dance to `runner.runZigInherit` so all CLI-driven
/// zig invocations share one process-management code path.
fn runZigTest(allocator: std.mem.Allocator, cwd: []const u8, rel_path: []const u8) !bool {
    const zig_exe = try runner.resolveZigExe(allocator, cwd);
    defer allocator.free(zig_exe);
    const code = try runner.runZigInherit(allocator, cwd, &.{ zig_exe, "test", rel_path }, null);
    return code == 0;
}

/// True when `dir` contains a `build.zig` at its top level.
fn hasBuildZig(dir: *std.Io.Dir) bool {
    dir.access(config.globalIo(), "build.zig", .{}) catch return false;
    return true;
}

/// Run `zig build test` inside `<project_dir>/<rel_path>` so the
/// package's own build script wires up modules, dependencies, and
/// test steps. This is how `libs/<lib>/` test files that use
/// `@import("<lib>")` are exercised.
fn runZigBuildTest(allocator: std.mem.Allocator, project_dir: []const u8, rel_path: []const u8) !bool {
    return runZigBuildTestArgs(allocator, project_dir, rel_path, &.{});
}

/// As `runZigBuildTest`, with extra `zig build test` arguments.
fn runZigBuildTestArgs(allocator: std.mem.Allocator, project_dir: []const u8, rel_path: []const u8, extra: []const []const u8) !bool {
    const sub_cwd = try std.fs.path.join(allocator, &.{ project_dir, rel_path });
    defer allocator.free(sub_cwd);
    const zig_exe = try runner.resolveZigExe(allocator, project_dir);
    defer allocator.free(zig_exe);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ zig_exe, "build", "test" });
    try argv.appendSlice(allocator, extra);
    const code = try runner.runZigInherit(allocator, sub_cwd, argv.items, null);
    return code == 0;
}

/// Seams for the game-side step, so its two rules — refresh FIRST, and
/// never run the staged tree when the refresh failed — are asserted by
/// tests without an assembler or a Zig toolchain in the loop.
const GameTestHooks = struct {
    refresh: *const fn (std.mem.Allocator, []const u8) anyerror!void = refreshGeneratedSources,
    run_step: *const fn (std.mem.Allocator, []const u8, []const u8, *TestStats, bool) anyerror!void = runGeneratedTestStep,
};

/// Game-side `tests/` are exercised through an assembler-generated
/// `build.zig`'s `test` step, not via bare `zig test <file>`: the generated
/// build wires the full module graph the exe sees, so a test file can
/// `@import` game modules the same way `main.zig` does.
///
/// That generated tree is a SNAPSHOT of the project, and running it as found
/// reports on the project as it was at the last `generate` (assembler#722):
///
///   * discovery is baked in — `__tests_root.zig` lists the `tests/*.zig` that
///     existed then, so a test file added since is never compiled, on ANY OS;
///   * where the staged convention dirs are copies rather than links (Windows
///     with neither symlink privilege nor a junction), edits to a test or to
///     anything it imports never reach the staged tree at all.
///
/// Both fail in the direction that hides mistakes — `0 failed` for code that
/// was never run. So the tree is REFRESHED first, every time: `generate`
/// reconciles links and copies alike and rewrites the test root, which covers
/// edits, additions, deletions and renames. And it fails CLOSED: if the
/// refresh fails, the stale tree is not run as a consolation — a pass from it
/// would be the exact false green this exists to remove.
///
/// A project with no authored `tests/` and no generated tree (a library-only
/// project that was never generated) has nothing to refresh or run, and is
/// left alone. A generated tree with `tests/` since DELETED still refreshes,
/// so orphaned tests are not run from the old snapshot.
fn runGameTests(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    stats: *TestStats,
    verbose: bool,
    hooks: GameTestHooks,
) !void {
    const tests_build_zig = try std.fs.path.join(allocator, &.{ project_dir, ".labelle", "tests", "build.zig" });
    defer allocator.free(tests_build_zig);
    const authored = try std.fs.path.join(allocator, &.{ project_dir, "tests" });
    defer allocator.free(authored);

    // A generated tree is one with a `build.zig`: `.labelle/` also holds
    // state that is no generation at all (prebuild recipes, locks, a failed
    // generation's leftovers), and a project with no tests must stay a
    // no-op there (Codex P2 on #517).
    const generated_before = pathExists(tests_build_zig) or try hasGeneratedTree(allocator, project_dir);
    if (!pathExists(authored) and !generated_before) return;

    hooks.refresh(allocator, project_dir) catch |err| {
        std.debug.print(
            "labelle test: could not refresh the generated sources ({s}); NOT running the previously generated tests — they describe the project as it was, and a pass from them would mean nothing. Fix the error above (`labelle generate` reproduces it), then re-run.\n",
            .{@errorName(err)},
        );
        return error.GenerateFailed;
    };

    // The assembler emits a backend-agnostic `.labelle/tests/` dir dedicated
    // to the test step (>= 0.14.0), so the test build never pulls in the
    // active backend. Every assembler the refresh accepts (protocol 7,
    // cli#471 D4) writes it, so the old fallback to the backend's exe dir —
    // named by a backend tag the CLI no longer knows — is gone: a refresh
    // that left no `tests/build.zig` is an error, not a reason to guess.
    if (!pathExists(tests_build_zig)) {
        // No tests backend declared, and no tests written for one: there is
        // nothing to run, as in a project that was never generated.
        if (!pathExists(authored)) return;
        std.debug.print("labelle test: the refreshed generation has no .labelle/tests/build.zig. " ++
            "Since labelle-assembler 0.155.0 a project names the backend its tests build on, in `.tests_backend_package`; " ++
            "`labelle generate` prints the line to add to project.labelle (docs/migrating-to-7.0.md). " ++
            "If it is there already, check that command's output.\n", .{});
        return error.GenerateFailed;
    }
    try hooks.run_step(allocator, project_dir, "tests", stats, verbose);
}

/// Whether any `.labelle/<dir>/build.zig` exists: a generated target tree
/// (the backend's own dir — named by `describe`, which is not asked here —
/// or `tests/`).
fn hasGeneratedTree(allocator: std.mem.Allocator, project_dir: []const u8) !bool {
    const io = config.globalIo();
    const root = try std.fs.path.join(allocator, &.{ project_dir, ".labelle" });
    defer allocator.free(root);
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return false) |entry| {
        if (entry.kind != .directory) continue;
        const build_zig = try std.fs.path.join(allocator, &.{ root, entry.name, "build.zig" });
        defer allocator.free(build_zig);
        if (pathExists(build_zig)) return true;
    }
    return false;
}

fn pathExists(path: []const u8) bool {
    std.Io.Dir.cwd().access(config.globalIo(), path, .{}) catch return false;
    return true;
}

/// `labelle generate` for `project_dir`, through the same pipeline the
/// command itself uses — assembler resolution, staging, hooks — so a
/// refreshed tree is exactly what `labelle generate && labelle test` gave.
fn refreshGeneratedSources(allocator: std.mem.Allocator, project_dir: []const u8) !void {
    std.debug.print("  refreshing generated sources (labelle generate)\n", .{});
    const code = try pipeline.run(allocator, .{ .command = .generate, .project_dir = project_dir });
    if (code != 0) return error.GenerateFailed;
}

/// Run `zig build test` in `<project_dir>/.labelle/<target_name>/`.
/// The generated build.zig there exposes a `test` step (assembler
/// >=0.13.0) that wires every `tests/**/*.zig` file into the same
/// module graph the exe uses. When the directory is missing we print
/// a hint pointing at `labelle generate` and continue — non-fatal so
/// projects without a `tests/` folder still get a clean run.
fn runGeneratedTestStep(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    target_name: []const u8,
    stats: *TestStats,
    verbose: bool,
) !void {
    _ = verbose;
    const rel_path = try std.fs.path.join(allocator, &.{ ".labelle", target_name });
    defer allocator.free(rel_path);

    const abs_path = try std.fs.path.join(allocator, &.{ project_dir, rel_path });
    defer allocator.free(abs_path);

    const io = config.globalIo();
    var sub = std.Io.Dir.cwd().openDir(io, abs_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            const tests_path = try std.fs.path.join(allocator, &.{ project_dir, "tests" });
            defer allocator.free(tests_path);
            if (std.Io.Dir.cwd().access(io, tests_path, .{})) |_| {
                std.debug.print(
                    "  (skipping tests/ — no .labelle/{s}/ found; run `labelle generate` first)\n",
                    .{target_name},
                );
            } else |_| {}
            return;
        },
        else => return err,
    };
    defer sub.close(io);

    if (!hasBuildZig(&sub)) return;

    stats.files_with_tests += 1;
    std.debug.print("  build-test {s}\n", .{rel_path});
    // `--summary all`: Zig prints "N/N tests passed" for the step, which is
    // the only enumerated count there is — the line at the end counts test
    // TARGETS, so without this a run that compiled none of your tests looks
    // identical to one that ran them all (assembler#722).
    const ok = runZigBuildTestArgs(allocator, project_dir, rel_path, &.{ "--summary", "all" }) catch |err| {
        std.debug.print("    FAILED: {s} ({any})\n", .{ rel_path, err });
        stats.files_failed += 1;
        return;
    };
    if (!ok) {
        stats.files_failed += 1;
        std.debug.print("    FAILED: {s} (zig build test)\n", .{rel_path});
    }
}

// --- Tests ---
//
// The specs below are surfaced from `cli.zig` via `pub const`
// re-exports so `zspec.runAll(@This())` in the cli.zig test root
// discovers them. We don't add a `test { runAll(@This()) }` block
// here to avoid double-registering the same tests.

const expect = @import("zspec").expect;

pub const IsSkipDirSpec = struct {
    pub const skips = struct {
        test "skips .labelle" {
            try expect.equal(isSkipDir(".labelle"), true);
        }
        test "skips zig-out" {
            try expect.equal(isSkipDir("zig-out"), true);
        }
        test "skips .zig-cache" {
            try expect.equal(isSkipDir(".zig-cache"), true);
        }
        test "skips .git" {
            try expect.equal(isSkipDir(".git"), true);
        }
        test "skips .claude" {
            try expect.equal(isSkipDir(".claude"), true);
        }
        test "skips tests" {
            // Game-side tests/ is delegated to the assembler-generated
            // build.zig's `test` step, not walked file-by-file.
            try expect.equal(isSkipDir("tests"), true);
        }
        test "skips node_modules" {
            try expect.equal(isSkipDir("node_modules"), true);
        }
    };

    pub const keeps = struct {
        test "keeps components" {
            try expect.equal(isSkipDir("components"), false);
        }
        test "keeps scripts" {
            try expect.equal(isSkipDir("scripts"), false);
        }
        test "keeps hooks" {
            try expect.equal(isSkipDir("hooks"), false);
        }
    };
};

pub const FileHasTestBlockSpec = struct {
    pub fn writeAndCheck(contents: []const u8) !bool {
        const io = config.globalIo();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "x.zig", .data = contents });
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const n = try tmp.dir.realPath(io, &buf);
        const path = try std.fs.path.join(std.testing.allocator, &.{ buf[0..n], "x.zig" });
        defer std.testing.allocator.free(path);
        return try fileHasTestBlock(std.testing.allocator, path);
    }

    pub const detects = struct {
        test "named test block" {
            try expect.equal(try writeAndCheck("test \"trivial\" { }\n"), true);
        }
        test "anonymous test block" {
            try expect.equal(try writeAndCheck("test {\n    return;\n}\n"), true);
        }
        test "test block after other code" {
            try expect.equal(try writeAndCheck(
                \\const std = @import("std");
                \\pub fn foo() void {}
                \\test "foo works" { }
                \\
            ), true);
        }
        test "newline between keyword and brace" {
            try expect.equal(try writeAndCheck("test\n{\n    return;\n}\n"), true);
        }
    };

    pub const ignores = struct {
        test "no test blocks" {
            try expect.equal(try writeAndCheck(
                \\const std = @import("std");
                \\pub fn foo() void {}
                \\
            ), false);
        }
        test "test substring inside identifier" {
            try expect.equal(try writeAndCheck(
                \\const latest = 1;
                \\const mytest = 2;
                \\
            ), false);
        }
        test "the word test in a comment without a block" {
            try expect.equal(try writeAndCheck("// no test here\n"), false);
        }
    };
};

/// #371: `labelle test` used to descend into git worktrees and
/// submodules nested inside the project, recompiling and re-running
/// whole libraries from other branches. These specs pin the prune.
///
/// The fixtures are hand-built (a `.git` marker written by hand, no
/// `git` invocation) so they run identically on the ubuntu and windows
/// CI runners, which have no real checkout to point at. Every fixture
/// `.zig` file is deliberately test-free and no `build.zig` is written,
/// so the walk stays in-process: nothing spawns `zig test` or
/// `zig build test`.
pub const NestedCheckoutSpec = struct {
    const TmpTree = struct {
        tmp: std.testing.TmpDir,
        abs_buf: [std.Io.Dir.max_path_bytes]u8 = undefined,

        fn deinit(self: *TmpTree) void {
            self.tmp.cleanup();
        }

        fn write(self: *TmpTree, rel_path: []const u8, contents: []const u8) !void {
            const io = config.globalIo();
            if (std.fs.path.dirname(rel_path)) |parent| {
                try self.tmp.dir.createDirPath(io, parent);
            }
            try self.tmp.dir.writeFile(io, .{ .sub_path = rel_path, .data = contents });
        }

        fn mkdir(self: *TmpTree, rel_path: []const u8) !void {
            try self.tmp.dir.createDirPath(config.globalIo(), rel_path);
        }

        /// Number of `.zig` files the walker reports as scanned —
        /// the "N file(s) scanned" figure from #371.
        fn scanned(self: *TmpTree) !usize {
            const n = try self.tmp.dir.realPath(config.globalIo(), &self.abs_buf);
            var stats = TestStats{};
            try discoverAndRun(std.testing.allocator, self.abs_buf[0..n], &stats, false);
            return stats.files_run;
        }
    };

    /// The project's own source: one test-free `.zig` file.
    fn writeOwnSource(t: *TmpTree) !void {
        try t.write("src/main.zig",
            \\const std = @import("std");
            \\pub fn main() void {}
            \\
        );
    }

    /// A duplicate library that must never be walked, planted under an
    /// arbitrarily-named directory to prove the prune is not keyed on
    /// the folder's name.
    fn writeNestedCopy(t: *TmpTree) !void {
        try t.write("verify-821/libs/ui_kit/root.zig",
            \\pub fn stale() void {}
            \\
        );
    }

    pub const prunes = struct {
        test "a nested worktree (.git is a FILE) is not scanned" {
            var baseline = TmpTree{ .tmp = std.testing.tmpDir(.{}) };
            defer baseline.deinit();
            try writeOwnSource(&baseline);

            var nested = TmpTree{ .tmp = std.testing.tmpDir(.{}) };
            defer nested.deinit();
            try writeOwnSource(&nested);
            try writeNestedCopy(&nested);
            // `git worktree add` writes a *file*, not a directory.
            try nested.write("verify-821/.git", "gitdir: /somewhere/.git/worktrees/verify-821\n");

            try expect.equal(try nested.scanned(), try baseline.scanned());
        }

        test "a nested clone (.git is a DIRECTORY) is not scanned" {
            var baseline = TmpTree{ .tmp = std.testing.tmpDir(.{}) };
            defer baseline.deinit();
            try writeOwnSource(&baseline);

            var nested = TmpTree{ .tmp = std.testing.tmpDir(.{}) };
            defer nested.deinit();
            try writeOwnSource(&nested);
            try writeNestedCopy(&nested);
            try nested.mkdir("verify-821/.git");

            try expect.equal(try nested.scanned(), try baseline.scanned());
        }
    };

    pub const keeps = struct {
        test "an ordinary directory named worktrees is still scanned" {
            // The prune keys on the `.git` marker, never on the name:
            // a plain folder that happens to be called `worktrees`
            // holds real project source and must be walked.
            var t = TmpTree{ .tmp = std.testing.tmpDir(.{}) };
            defer t.deinit();
            try writeOwnSource(&t);
            try t.write("worktrees/helper.zig",
                \\pub fn helper() void {}
                \\
            );

            try expect.equal(try t.scanned(), @as(usize, 2));
        }

        test "a nested checkout's sibling source is still scanned" {
            // Only the checkout subtree disappears; everything beside
            // it in the project keeps being tested.
            var t = TmpTree{ .tmp = std.testing.tmpDir(.{}) };
            defer t.deinit();
            try writeOwnSource(&t);
            try t.write("libs/ui_kit/root.zig",
                \\pub fn live() void {}
                \\
            );
            try writeNestedCopy(&t);
            try t.write("verify-821/.git", "gitdir: /somewhere\n");

            try expect.equal(try t.scanned(), @as(usize, 2));
        }
    };
};

pub const IsNestedCheckoutSpec = struct {
    fn probe(build: *const fn (dir: *std.Io.Dir) anyerror!void) !bool {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var dir: std.Io.Dir = tmp.dir;
        try build(&dir);
        return isNestedCheckout(&dir);
    }

    test "true for a .git file (worktree / submodule)" {
        try expect.equal(try probe(struct {
            fn f(dir: *std.Io.Dir) anyerror!void {
                try dir.writeFile(config.globalIo(), .{ .sub_path = ".git", .data = "gitdir: /elsewhere\n" });
            }
        }.f), true);
    }

    test "true for a .git directory (plain clone)" {
        try expect.equal(try probe(struct {
            fn f(dir: *std.Io.Dir) anyerror!void {
                try dir.createDirPath(config.globalIo(), ".git");
            }
        }.f), true);
    }

    test "false with no .git marker at all" {
        try expect.equal(try probe(struct {
            fn f(dir: *std.Io.Dir) anyerror!void {
                try dir.createDirPath(config.globalIo(), "src");
            }
        }.f), false);
    }
};

/// Records what the game-side step did, in order. File-level because the
/// hooks are plain function pointers with no context argument.
var hook_log: [8]u8 = undefined;
var hook_log_len: usize = 0;
var hook_refresh_fails: bool = false;

fn resetHookLog(refresh_fails: bool) void {
    hook_log_len = 0;
    hook_refresh_fails = refresh_fails;
}
fn recordingRefresh(_: std.mem.Allocator, _: []const u8) anyerror!void {
    hook_log[hook_log_len] = 'R';
    hook_log_len += 1;
    if (hook_refresh_fails) return error.AssemblerExploded;
}
var hook_ran_target: [32]u8 = undefined;
var hook_ran_target_len: usize = 0;
fn recordingRunStep(_: std.mem.Allocator, _: []const u8, target: []const u8, _: *TestStats, _: bool) anyerror!void {
    hook_log[hook_log_len] = 'T';
    hook_log_len += 1;
    @memcpy(hook_ran_target[0..target.len], target);
    hook_ran_target_len = target.len;
}
const recording_hooks: GameTestHooks = .{ .refresh = recordingRefresh, .run_step = recordingRunStep };

fn tmpProjectPath(tmp: *std.testing.TmpDir, buf: []u8) ![]const u8 {
    const n = try tmp.dir.realPath(config.globalIo(), buf);
    return buf[0..n];
}

pub const GameTestFreshnessSpec = struct {
    test "refreshes BEFORE running — a staged tree is never run as found (assembler#722)" {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const io = config.globalIo();
        try tmp.dir.createDirPath(io, "tests");
        try tmp.dir.createDirPath(io, ".labelle/tests");
        try tmp.dir.writeFile(io, .{ .sub_path = ".labelle/tests/build.zig", .data = "// stale\n" });
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = try tmpProjectPath(&tmp, &buf);

        resetHookLog(false);
        var stats = TestStats{};
        try runGameTests(std.testing.allocator, dir, &stats, false, recording_hooks);
        // The ORDER is the assertion: refresh, then the test step.
        try std.testing.expectEqualStrings("RT", hook_log[0..hook_log_len]);
        try std.testing.expectEqualStrings("tests", hook_ran_target[0..hook_ran_target_len]);
    }

    test "fails CLOSED — a failed refresh never falls back to the previously generated tests" {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const io = config.globalIo();
        try tmp.dir.createDirPath(io, "tests");
        try tmp.dir.createDirPath(io, ".labelle/tests");
        // A previously PASSING tree is sitting right there, runnable.
        try tmp.dir.writeFile(io, .{ .sub_path = ".labelle/tests/build.zig", .data = "// yesterday's green\n" });
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = try tmpProjectPath(&tmp, &buf);

        resetHookLog(true);
        var stats = TestStats{};
        try std.testing.expectError(error.GenerateFailed, runGameTests(std.testing.allocator, dir, &stats, false, recording_hooks));
        // Refresh was attempted; the test step was NOT reached.
        try std.testing.expectEqualStrings("R", hook_log[0..hook_log_len]);
        try std.testing.expectEqual(@as(usize, 0), stats.files_with_tests);
    }

    test "tests/ deleted but a generated tree remains — still refreshed, so orphans are not run from the snapshot" {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const io = config.globalIo();
        try tmp.dir.createDirPath(io, ".labelle/tests");
        try tmp.dir.writeFile(io, .{ .sub_path = ".labelle/tests/build.zig", .data = "// lists tests that no longer exist\n" });
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = try tmpProjectPath(&tmp, &buf);

        resetHookLog(false);
        var stats = TestStats{};
        try runGameTests(std.testing.allocator, dir, &stats, false, recording_hooks);
        try std.testing.expectEqualStrings("RT", hook_log[0..hook_log_len]);
    }

    test "no tests/ and nothing generated — a library-only project is left alone (no generate, no step)" {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = try tmpProjectPath(&tmp, &buf);

        resetHookLog(false);
        var stats = TestStats{};
        try runGameTests(std.testing.allocator, dir, &stats, false, recording_hooks);
        try std.testing.expectEqual(@as(usize, 0), hook_log_len);
    }

    test "no tests/ and a .labelle/ holding only unrelated state — still left alone (Codex P2 on #517)" {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const io = config.globalIo();
        try tmp.dir.createDirPath(io, ".labelle/.watch");
        try tmp.dir.createDirPath(io, ".labelle/fixture_desktop");
        try tmp.dir.writeFile(io, .{ .sub_path = ".labelle/prebuild-recipes.json", .data = "{}" });
        try tmp.dir.writeFile(io, .{ .sub_path = ".labelle/fixture_desktop/.build-progress.json", .data = "{}" });
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = try tmpProjectPath(&tmp, &buf);

        resetHookLog(false);
        var stats = TestStats{};
        try runGameTests(std.testing.allocator, dir, &stats, false, recording_hooks);
        try std.testing.expectEqual(@as(usize, 0), hook_log_len);
        // A generated backend dir (a `build.zig`) is a tree: refreshed.
        try tmp.dir.writeFile(io, .{ .sub_path = ".labelle/fixture_desktop/build.zig", .data = "//\n" });
        try runGameTests(std.testing.allocator, dir, &stats, false, recording_hooks);
        try std.testing.expectEqualStrings("R", hook_log[0..hook_log_len]);
    }

    test "no tests/ and no tests target is a no-op, not an error (labelle-assembler#1052)" {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const io = config.globalIo();
        try tmp.dir.createDirPath(io, ".labelle/fixture_desktop");
        try tmp.dir.writeFile(io, .{ .sub_path = ".labelle/fixture_desktop/build.zig", .data = "//\n" });
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = try tmpProjectPath(&tmp, &buf);

        resetHookLog(false);
        var stats = TestStats{};
        try runGameTests(std.testing.allocator, dir, &stats, false, recording_hooks);
        try std.testing.expectEqualStrings("R", hook_log[0..hook_log_len]);
    }

    test "a refresh that leaves no .labelle/tests/ fails, never guessing a backend dir (cli#471 D4)" {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const io = config.globalIo();
        try tmp.dir.createDirPath(io, "tests");
        try tmp.dir.createDirPath(io, ".labelle/fixture_desktop");
        try tmp.dir.writeFile(io, .{ .sub_path = ".labelle/fixture_desktop/build.zig", .data = "//\n" });
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir = try tmpProjectPath(&tmp, &buf);

        resetHookLog(false);
        var stats = TestStats{};
        try std.testing.expectError(error.GenerateFailed, runGameTests(std.testing.allocator, dir, &stats, false, recording_hooks));
        // Refreshed; the test step was NOT reached.
        try std.testing.expectEqualStrings("R", hook_log[0..hook_log_len]);
    }
};
