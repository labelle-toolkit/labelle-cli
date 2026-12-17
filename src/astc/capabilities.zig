//! Read target-specific texture data from the pinned backend package.
//!
//! Which manifest (labelle-cli#592): with an assembler that reads the v2
//! section too (protocol `v2_caps_protocol`, labelle-assembler#992),
//! `backend.manifest.v2.zon` when it declares `.texture_caps`, else
//! `backend.manifest.zon`. Older assemblers read only the legacy file, so
//! the CLI does too. KEEP IN STEP with the assembler's `src/astc_block.zig`
//! (`loadCaps`): both must pick the same file, or the CLI encodes a block
//! the assembler does not look for.
const std = @import("std");
const convert = @import("convert.zig");
const config = @import("../cli/config.zig");
const project = @import("../cli/project_config.zig");
const plugins = @import("../cli/plugins.zig");

pub const Selection = struct {
    caps: convert.BackendCaps = .{},
    source: enum { manifest, conservative_default } = .conservative_default,
    fallback: enum { png, none } = .none,
    /// The manifest has a `.texture_caps` section, whether or not it has an
    /// entry for this target. Decides between the v2 and the legacy file.
    declared: bool = false,
};

/// The assembler protocol that reads `.texture_caps` from the v2 manifest.
pub const v2_caps_protocol: u32 = 9;

pub const V2_MANIFEST = "backend.manifest.v2.zon";
pub const LEGACY_MANIFEST = "backend.manifest.zon";

/// Which manifests to read, by what the project's assembler reads.
pub const Manifests = enum {
    /// Assembler protocol < 9: `backend.manifest.zon` only.
    legacy_only,
    /// Protocol >= 9: the v2 file when it declares `.texture_caps`, else the legacy one.
    v2_first,

    pub fn forProtocol(protocol: ?u32) Manifests {
        const p = protocol orelse return .legacy_only;
        return if (p >= v2_caps_protocol) .v2_first else .legacy_only;
    }
};
const Target = struct {
    astc: struct {
        blocks: []const convert.BlockSize,
        default_block: convert.BlockSize,
    },
    fallback: @FieldType(Selection, "fallback") = .none,
};

/// Unknown root fields belong to other manifest consumers. The texture section
/// itself is strict, including declarations for targets other than this run.
pub fn parse(gpa: std.mem.Allocator, bytes: []const u8, target: []const u8) !Selection {
    // ZON diagnostics may allocate on parse failures; all parsed data is
    // temporary because Selection owns only value types.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try a.dupeSentinel(u8, bytes, 0);
    defer a.free(source);
    var ast = try std.zig.Ast.parse(a, source, .{ .mode = .zon });
    defer ast.deinit(a);
    if (ast.errors.len != 0) return error.InvalidTextureCapabilities;
    var zoir = try std.zig.ZonGen.generate(a, ast, .{ .parse_str_lits = false });
    defer zoir.deinit(a);
    if (zoir.hasCompileErrors()) return error.InvalidTextureCapabilities;
    const root = switch (std.zig.Zoir.Node.Index.root.get(&zoir)) {
        .struct_literal => |fields| fields,
        .empty_literal => return .{},
        else => return error.InvalidTextureCapabilities,
    };
    var result: Selection = .{};
    var seen = false;
    for (root.names, 0..) |name, i| {
        if (!std.mem.eql(u8, name.get(&zoir), "texture_caps")) continue;
        if (seen) return error.InvalidTextureCapabilities;
        seen = true;
        result.declared = true;
        const targets = switch (root.vals.at(@intCast(i)).get(&zoir)) {
            .struct_literal => |fields| fields,
            .empty_literal => return result,
            else => return error.InvalidTextureCapabilities,
        };
        for (targets.names, 0..) |key, j| {
            const target_name = key.get(&zoir);
            for (targets.names[0..j]) |previous| {
                if (std.mem.eql(u8, previous.get(&zoir), target_name)) return error.InvalidTextureCapabilities;
            }
            var diagnostics: std.zon.parse.Diagnostics = undefined;
            const value = std.zon.parse.fromZoir(Target, .{
                .arena = a,
                .ast = &ast,
                .zoir = &zoir,
                .node = targets.vals.at(@intCast(j)),
                .diagnostics = &diagnostics,
            }) catch |err| {
                if (err == error.OutOfMemory) return err;
                return error.InvalidTextureCapabilities;
            };
            var caps: convert.BackendCaps = .{ .blocks = .empty, .default_block = value.astc.default_block };
            for (value.astc.blocks) |block| {
                if (caps.blocks.contains(block)) return error.InvalidTextureCapabilities;
                caps.blocks.insert(block);
            }
            if (!caps.supports(caps.default_block)) return error.InvalidTextureCapabilities;
            if (std.mem.eql(u8, target, target_name)) result = .{ .caps = caps, .source = .manifest, .fallback = value.fallback, .declared = true };
        }
    }
    return result;
}

/// Packages without the extension retain the conservative default. A missing
/// package is different from an old manifest: ask for install rather than let
/// a cold cache silently change the selected block size.
pub fn resolve(a: std.mem.Allocator, project_dir: []const u8, package: ?project.PluginDep, target: []const u8, manifests: Manifests) !Selection {
    const dep = package orelse return .{};
    const root = try plugins.resolvePluginDir(a, project_dir, dep);
    defer a.free(root);
    return resolveAt(a, dep.name, root, target, manifests);
}

/// `resolve` for a package whose directory is already known: the one the
/// assembler's `describe` reports for a backend given by the `.backend`
/// shorthand (cli#471 D3a), which has no `.backend_package` to resolve.
pub fn resolveAt(a: std.mem.Allocator, name: []const u8, root: []const u8, target: []const u8, manifests: Manifests) !Selection {
    var dir = std.Io.Dir.cwd().openDir(config.globalIo(), root, .{}) catch {
        std.debug.print("labelle astc: backend package '{s}' is unavailable at '{s}'; run labelle install first\n", .{ name, root });
        return error.InvalidTextureCapabilities;
    };
    defer dir.close(config.globalIo());
    if (manifests == .v2_first) {
        if (try readManifest(a, dir, root, V2_MANIFEST, target)) |sel| {
            if (sel.declared) return sel;
        }
    }
    return try readManifest(a, dir, root, LEGACY_MANIFEST, target) orelse .{};
}

/// One manifest's selection; null when the file does not exist.
fn readManifest(a: std.mem.Allocator, dir: std.Io.Dir, root: []const u8, file: []const u8, target: []const u8) !?Selection {
    const bytes = dir.readFileAlloc(config.globalIo(), file, a, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.OutOfMemory => return err,
        else => {
            std.debug.print("labelle astc: cannot read '{s}/{s}': {s}\n", .{ root, file, @errorName(err) });
            return error.InvalidTextureCapabilities;
        },
    };
    defer a.free(bytes);
    return parse(a, bytes, target) catch |err| {
        std.debug.print("labelle astc: invalid texture_caps in '{s}/{s}': {s}\n", .{ root, file, @errorName(err) });
        return err;
    };
}

test "resolveAt reads a known package directory; a missing manifest is the conservative default" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = config.globalIo();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPathFile(io, ".", &root_buf)];
    try std.testing.expectEqual(.conservative_default, (try resolveAt(a, "acme", root, "custom_target", .legacy_only)).source);
    try tmp.dir.writeFile(io, .{ .sub_path = "backend.manifest.zon", .data = ".{ .texture_caps = .{ .custom_target = .{ .astc = .{ .blocks = .{ .@\"4x4\", .@\"8x8\" }, .default_block = .@\"8x8\" } } } }" });
    const sel = try resolveAt(a, "acme", root, "custom_target", .legacy_only);
    try std.testing.expectEqual(.manifest, sel.source);
    try std.testing.expectEqual(convert.BlockSize.@"8x8", sel.caps.defaultBlock());
}

test "texture capabilities distinguish manifest and conservative paths even for identical blocks" {
    const a = std.testing.allocator;
    const bytes = ".{ .other_runtime_field = true, .texture_caps = .{ .custom_target = .{ .astc = .{ .blocks = .{ .@\"4x4\" }, .default_block = .@\"4x4\" }, .fallback = .png } } }";
    const declared = try parse(a, bytes, "custom_target");
    const fallback = try parse(a, bytes, "missing_target");
    try std.testing.expectEqual(.manifest, declared.source);
    try std.testing.expectEqual(.conservative_default, fallback.source);
    try std.testing.expectEqual(declared.caps.defaultBlock(), fallback.caps.defaultBlock());
    try std.testing.expectEqual(.conservative_default, (try parse(a, ".{ .unrelated = .{} }", "custom_target")).source);
}

test "texture capabilities honor per-target defaults without backend identity" {
    const a = std.testing.allocator;
    const bytes = ".{ .texture_caps = .{ .custom_target = .{ .astc = .{ .blocks = .{ .@\"4x4\", .@\"8x8\" }, .default_block = .@\"8x8\" } }, .other_target = .{ .astc = .{ .blocks = .{ .@\"6x6\" }, .default_block = .@\"6x6\" }, .fallback = .none } } }";
    const wide = try parse(a, bytes, "custom_target");
    try std.testing.expectEqual(.manifest, wide.source);
    try std.testing.expectEqual(convert.BlockSize.@"8x8", wide.caps.defaultBlock());
    try std.testing.expect(!wide.caps.supports(.@"6x6"));
    const other = try parse(a, bytes, "other_target");
    try std.testing.expectEqual(convert.BlockSize.@"6x6", other.caps.defaultBlock());
    try std.testing.expectEqual(.none, other.fallback);
}

test "texture capabilities reject malformed declarations rather than silently defaulting" {
    const a = std.testing.allocator;
    for ([_][]const u8{
        ".{ .texture_caps = true }",
        ".{ .texture_caps = .{ .custom_target = .{ .astc = .{ .blocks = .{ .@\"4x4\" }, .default_block = .@\"8x8\" } } } }",
        ".{ .texture_caps = .{ .custom_target = .{ .astc = .{ .blocks = .{}, .default_block = .@\"4x4\" } } } }",
        ".{ .texture_caps = .{ .custom_target = .{ .astc = .{ .blocks = .{ .@\"4x4\", .@\"4x4\" }, .default_block = .@\"4x4\" } } } }",
        ".{ .texture_caps = .{ .custom_target = .{ .astc = .{ .blocks = .{ .@\"7x7\" }, .default_block = .@\"4x4\" } } } }",
        ".{ .texture_caps = .{ .custom_target = .{ .astc = .{ .blocks = .{ .@\"4x4\" }, .default_block = .@\"4x4\", .typo = true } } } }",
        ".{ .texture_caps = .{ .custom_target = .{ .astc = .{ .blocks = .{ .@\"4x4\" }, .default_block = .@\"4x4\" }, .typo = true } } }",
    }) |bytes| try std.testing.expectError(error.InvalidTextureCapabilities, parse(a, bytes, "custom_target"));
}

const fixture_wide = ".{ .texture_caps = .{ .custom_target = .{ .astc = .{ .blocks = .{ .@\"4x4\", .@\"8x8\" }, .default_block = .@\"8x8\" }, .fallback = .png } } }";

test "texture capabilities resolve local package declarations and legacy absence" {
    const a = std.testing.allocator;
    const io = config.globalIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try tmp.dir.createDirPath(io, "backend");
    const dep: project.PluginDep = .{ .name = "custom", .repo = "local:backend" };
    try std.testing.expectEqual(.conservative_default, (try resolve(a, root, dep, "custom_target", .legacy_only)).source);
    try tmp.dir.writeFile(io, .{ .sub_path = "backend/backend.manifest.zon", .data = fixture_wide });
    const selected = try resolve(a, root, dep, "custom_target", .legacy_only);
    try std.testing.expectEqual(.manifest, selected.source);
    try std.testing.expectEqual(convert.BlockSize.@"8x8", selected.caps.defaultBlock());
    try tmp.dir.writeFile(io, .{ .sub_path = "backend/backend.manifest.zon", .data = ".{ .texture_caps = false }" });
    try std.testing.expectError(error.InvalidTextureCapabilities, resolve(a, root, dep, "custom_target", .legacy_only));
    try std.testing.expectError(error.InvalidTextureCapabilities, resolve(a, root, .{ .name = "missing", .repo = "local:missing" }, "custom_target", .legacy_only));
    try std.testing.expectEqual(.conservative_default, (try resolve(a, root, null, "custom_target", .legacy_only)).source);
}

test "texture capabilities resolve exactly the remote version pin" {
    const cache = @import("../cli/asm_cache.zig");
    const a = std.testing.allocator;
    const io = config.globalIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    cache.setCacheRootOverride(root);
    defer cache.clearCacheRootOverride();
    const old = "packages/plugins/github.com/example/custom/old";
    const new = "packages/plugins/github.com/example/custom/new";
    try tmp.dir.createDirPath(io, old);
    try tmp.dir.createDirPath(io, new);
    try tmp.dir.writeFile(io, .{ .sub_path = old ++ "/backend.manifest.zon", .data = ".{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = new ++ "/backend.manifest.zon", .data = fixture_wide });
    const dep: project.PluginDep = .{ .name = "custom", .repo = "github.com/example/custom", .version = "new" };
    const selected = try resolve(a, root, dep, "custom_target", .legacy_only);
    try std.testing.expectEqual(.manifest, selected.source);
    var earlier = dep;
    earlier.version = "old";
    try std.testing.expectEqual(.conservative_default, (try resolve(a, root, earlier, "custom_target", .legacy_only)).source);
    earlier.version = "not-installed";
    try std.testing.expectError(error.InvalidTextureCapabilities, resolve(a, root, earlier, "custom_target", .legacy_only));
}

test "resolveAt v2_first: the v2 manifest's texture_caps win, else the legacy file's (cli#592)" {
    const a = std.testing.allocator;
    const io = config.globalIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    const v2 = ".{ .id = \"acme\", .texture_caps = .{ .custom_target = .{ .astc = .{ .blocks = .{ .@\"4x4\", .@\"6x6\" }, .default_block = .@\"6x6\" } } } }";
    const legacy = ".{ .texture_caps = .{ .custom_target = .{ .astc = .{ .blocks = .{ .@\"4x4\", .@\"8x8\" }, .default_block = .@\"8x8\" } } } }";

    // A v2-only backend: its declaration counts with v2_first, and an older
    // assembler (legacy_only) keeps the conservative default, as it does.
    try tmp.dir.writeFile(io, .{ .sub_path = V2_MANIFEST, .data = v2 });
    try std.testing.expectEqual(convert.BlockSize.@"6x6", (try resolveAt(a, "acme", root, "custom_target", .v2_first)).caps.defaultBlock());
    try std.testing.expectEqual(.conservative_default, (try resolveAt(a, "acme", root, "custom_target", .legacy_only)).source);

    // Both declare: v2 wins with v2_first; legacy_only reads the legacy file.
    try tmp.dir.writeFile(io, .{ .sub_path = LEGACY_MANIFEST, .data = legacy });
    try std.testing.expectEqual(convert.BlockSize.@"6x6", (try resolveAt(a, "acme", root, "custom_target", .v2_first)).caps.defaultBlock());
    try std.testing.expectEqual(convert.BlockSize.@"8x8", (try resolveAt(a, "acme", root, "custom_target", .legacy_only)).caps.defaultBlock());

    // A v2 manifest without the section (today's backends): the legacy file's.
    try tmp.dir.writeFile(io, .{ .sub_path = V2_MANIFEST, .data = ".{ .id = \"acme\" }" });
    try std.testing.expectEqual(convert.BlockSize.@"8x8", (try resolveAt(a, "acme", root, "custom_target", .v2_first)).caps.defaultBlock());

    // A v2 section without this target: the default, not the legacy entry.
    try tmp.dir.writeFile(io, .{ .sub_path = V2_MANIFEST, .data = ".{ .texture_caps = .{ .other_target = .{ .astc = .{ .blocks = .{.@\"4x4\"}, .default_block = .@\"4x4\" } } } }" });
    try std.testing.expectEqual(.conservative_default, (try resolveAt(a, "acme", root, "custom_target", .v2_first)).source);

    // An invalid v2 section is an error, as an invalid legacy one is.
    try tmp.dir.writeFile(io, .{ .sub_path = V2_MANIFEST, .data = ".{ .texture_caps = false }" });
    try std.testing.expectError(error.InvalidTextureCapabilities, resolveAt(a, "acme", root, "custom_target", .v2_first));
}

test "Manifests.forProtocol: v2 only from protocol 9 (cli#592)" {
    try std.testing.expectEqual(Manifests.legacy_only, Manifests.forProtocol(null));
    try std.testing.expectEqual(Manifests.legacy_only, Manifests.forProtocol(8));
    try std.testing.expectEqual(Manifests.v2_first, Manifests.forProtocol(9));
}
