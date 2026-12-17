//! CLI-owned `project.labelle` schema.
//!
//! Issue #217 makes `labelle-cli` a thin driver over the standalone
//! `labelle-assembler` binary — the CLI no longer compiles in the
//! assembler's `generator` module. The assembler still *owns* the
//! canonical `project.labelle` schema; this file is the minimal subset
//! the CLI itself needs to read.
//!
//! Why the CLI needs *any* of the schema: a handful of CLI-retained
//! commands (`build` / `run` / `upgrade`) parse `project.labelle` to
//! drive orchestration the CLI owns — the compatibility-warning pass,
//! lockfile writing, the declared target. None of that is code generation;
//! it is the CLI deciding *which assembler subcommand to run and with
//! what flags*, plus packaging steps the assembler never touches.
//!
//! These are PURE TYPES — no I/O, no templates. They mirror the
//! assembler's `src/config.zig` field-for-field for the fields the CLI
//! reads. The CLI parses project.labelle with `.ignore_unknown_fields
//! = true` (see `config.zig`), so the assembler can add fields without
//! breaking the CLI; only a field the CLI *uses* changing shape would
//! require a matching edit here.

const std = @import("std");

/// `BlockSize` lives with the conversion core; the schema only names it so
/// a resource can pin its own block. Pure type — no I/O pulled in.
const astc = @import("../astc/convert.zig");

// No backend enum here (RFC cli#471 D4): `project.labelle`'s `.backend`
// shorthand is the assembler's to interpret. The CLI does not mirror the
// field at all, so the tolerant parse (`ignore_unknown_fields`) skips it,
// and every backend fact the CLI needs (the generated target dir, the
// backend package's name, whether it supports the target) comes from
// `labelle-assembler describe` (`assembler_describe.zig`).
// No platform enum or asset-compression mirror either (RFC cli#471 P3):
// a target is a NAME (`provider_targets.zig`: `desktop` is core, every
// other name is declared by a pinned provider), and whether a target ships
// ASTC atlases is the assembler's answer (`describe`'s `asset_format`, which
// reads `.asset_compression` keyed by the target name). Both keys still
// parse: `ignore_unknown_fields` skips `.asset_compression`, and `.platform`
// is read as a name into `declared_target` (`declaredTarget`).

/// The name the project's `.platform` gives when it names none.
pub const default_target = "desktop";

pub const EcsChoice = enum { mock, zig_ecs, zflecs, mr_ecs };

/// CLI version — injected from build.zig via build options.
pub const CLI_VERSION = @import("build_options").cli_version;

/// Library versions — from versions.zon, injected via build options.
/// These are the tested compatible versions for this CLI release.
pub const CORE_VERSION = @import("build_options").core_version;
pub const ENGINE_VERSION = @import("build_options").engine_version;
pub const GFX_VERSION = @import("build_options").gfx_version;

/// A plugin dependency declared in project.labelle.
pub const PluginDep = struct {
    name: []const u8,
    repo: []const u8 = "",
    version: []const u8 = "",
    /// Directory inside the fetched `.repo` archive that holds the plugin
    /// (assembler#771), e.g. `"plugins/debug"` for the assembler's debug
    /// overlay. Empty = the repo root. See `plugin_slot.zig`.
    subdir: []const u8 = "",
    /// Game states this plugin runs in. Empty = all states (plugin default).
    states: []const []const u8 = &.{},
    /// NOT authorable (the assembler's strict parse rejects it): set after
    /// parsing by `plugin_slot.applyOverrides` to the checkout an active
    /// `labelle install plugin <name> local:<path>` override names
    /// (assembler#772). While set, the dep IS local to every CLI consumer —
    /// provider discovery, watch roots, atlases, manifests — exactly as the
    /// assembler builds it; `repo`/`version` keep the committed pin, which
    /// is what `labelle.lock` records.
    cli_override_source: ?[]const u8 = null,

    /// Returns true if this plugin uses a local path.
    /// Supports `local:../path` (relative to project) and `@libs/path`,
    /// and a remote pin with an active local override.
    pub fn isLocal(self: PluginDep) bool {
        return self.cli_override_source != null or
            std.mem.startsWith(u8, self.repo, "local:") or
            std.mem.startsWith(u8, self.repo, "@");
    }

    /// Returns the local path portion of the repo string (or the absolute
    /// override checkout).
    pub fn localPath(self: PluginDep) []const u8 {
        if (self.cli_override_source) |source| return source;
        if (std.mem.startsWith(u8, self.repo, "local:"))
            return self.repo["local:".len..];
        if (std.mem.startsWith(u8, self.repo, "@"))
            return self.repo["@".len..];
        return self.repo;
    }
};

pub const LayerSpace = enum { world, screen, screen_fill };

pub const LayerDef = struct {
    name: []const u8,
    order: i8 = 0,
    space: LayerSpace = .world,
};

/// Half-open codepoint range `[first, last)` baked into a font atlas.
pub const CodepointRange = struct {
    first: u32,
    last: u32,
};

/// Bake-time parameters for a font resource.
pub const FontBakeParams = struct {
    pixel_height: f32 = 16,
    ranges: []const CodepointRange = &.{.{ .first = 0x20, .last = 0x7F }},
    atlas_width: u32 = 512,
    atlas_height: u32 = 512,
};

/// Discriminator for `ResourceDef`.
pub const ResourceKind = enum {
    atlas,
    sound,
    font,
    invalid,
};

/// Sentinel returned by `ResourceDef.validate`.
pub const ResourceValidationError = enum {
    ok,
    no_path,
    multiple_paths,
    atlas_incomplete,
    font_params_misplaced,
};

pub const ResourceDef = struct {
    name: []const u8,

    // ── Atlas (JSON sprite map + PNG/RGBA texture)
    json: []const u8 = "",
    texture: []const u8 = "",

    // ── Sound — `.wav` / `.ogg` path relative to the project root.
    sound: []const u8 = "",

    // ── Font — `.ttf` / `.otf` path.
    font: []const u8 = "",

    /// Bake parameters for font resources. Ignored on atlas/sound entries.
    font_params: ?FontBakeParams = null,

    /// Eager (`false`) vs lazy (`true`) decode; `null` lets the assembler pick.
    lazy: ?bool = null,

    /// Per-atlas ASTC block size, overriding the backend default for THIS
    /// atlas only. Ignored unless the target actually compresses
    /// (`asset_compression`), and ignored on sound/font resources.
    ///
    /// Block size trades fidelity against memory at a fixed 128 bits per
    /// block: `8x8` is 2 bpp, `4x4` is 8 bpp — 4x the memory for 4x the
    /// bits per pixel. One global setting cannot serve both kinds of
    /// atlas in a real project: character and UI sheets carry 1px
    /// outlines and small glyphs that 8x8 visibly mangles, while a large
    /// room/background sheet is mostly flat and survives 8x8 fine while
    /// being the biggest VRAM line item. Hence per-atlas.
    astc_block: ?astc.BlockSize = null,

    /// Classify which kind of asset this resource declares.
    pub fn kind(self: ResourceDef) ResourceKind {
        const has_atlas = self.json.len > 0 or self.texture.len > 0;
        const has_sound = self.sound.len > 0;
        const has_font = self.font.len > 0;
        const count: u8 = @as(u8, @intFromBool(has_atlas)) + @intFromBool(has_sound) + @intFromBool(has_font);
        if (count != 1) return .invalid;
        if (has_atlas) {
            if (self.json.len == 0 or self.texture.len == 0) return .invalid;
            return .atlas;
        }
        if (has_sound) return .sound;
        return .font;
    }

    /// Structured validation result.
    pub fn validate(self: ResourceDef) ResourceValidationError {
        const has_atlas = self.json.len > 0 or self.texture.len > 0;
        const has_sound = self.sound.len > 0;
        const has_font = self.font.len > 0;
        const count: u8 = @as(u8, @intFromBool(has_atlas)) + @intFromBool(has_sound) + @intFromBool(has_font);
        if (count == 0) return .no_path;
        if (count > 1) return .multiple_paths;
        if (has_atlas and (self.json.len == 0 or self.texture.len == 0)) return .atlas_incomplete;
        if (self.font_params != null and !has_font) return .font_params_misplaced;
        return .ok;
    }
};

// ── Pre-build hooks (cli#355) ──────────────────────────────────────

/// One `.prebuild` entry: a command the CLI runs — with the project root
/// as cwd — BEFORE the assembler generates (see `cli/prebuild.zig` for
/// execution, the trust posture and the `--progress=json` handling).
///
/// ```zon
/// .prebuild = .{
///     .{
///         .run = .{ "python3", "tools/gen_tiles.py" },
///         .inputs = .{ "tools/gen_tiles.py", "tools/OverworldTileset.tsx" },
///         .outputs = .{ "assets/out.png", "scripts/tiles_data.zig" },
///     },
/// },
/// ```
///
/// OWNERSHIP CAVEAT — read before authoring this in a real project. The
/// canonical `project.labelle` schema lives in `labelle-assembler`
/// (`src/config.zig`), and the assembler parses the manifest with
/// `ignore_unknown_fields = false` (`plugin_params.parseProjectConfig`).
/// The CLI's mirror here is tolerant, so the CLI reads `.prebuild` fine —
/// but until the assembler mirrors the field, `labelle-assembler generate`
/// rejects the manifest with `error: unexpected field 'prebuild'`. The
/// assembler-side companion change is a pure schema addition (an accepted,
/// otherwise-unused field): execution stays CLI-side, because only the CLI
/// orchestrates the build and can run a step before generation. See #355.
pub const PrebuildStep = struct {
    /// argv, executed verbatim: no shell, no env expansion, no globbing.
    /// `argv[0]` is resolved on PATH, or taken as a path relative to the
    /// project root.
    run: []const []const u8 = &.{},
    /// Source files the step reads, relative to the project root. Used
    /// only for the mtime staleness check — declaring neither `.inputs`
    /// nor `.outputs` means the step runs on every build.
    ///
    /// Declare the GENERATOR ITSELF here too, not just the data it reads:
    /// freshness compares exactly these paths against `.outputs`, so a
    /// script left out of `.inputs` can be edited and the step will still
    /// be skipped as up to date, silently keeping the old output — the
    /// staleness bug this feature exists to kill.
    inputs: []const []const u8 = &.{},
    /// Files the step writes, relative to the project root. The step is
    /// skipped when every output exists, is at least as new as every
    /// input, AND was produced by the `.run` declared today — the CLI
    /// fingerprints the recipe into `.labelle/prebuild-recipes`, so
    /// editing `.run` alone (which moves no mtime) forces a re-run
    /// instead of silently reusing the artifact the old command made.
    ///
    /// Under `labelle run --watch` these paths are also excluded from the
    /// watched tree: the hook writes them, so counting them as source
    /// edits fired a second, redundant rebuild+reload.
    outputs: []const []const u8 = &.{},
};

/// Returns true if a version string is a local path override.
///
/// BOTH dev-override spellings count: `local:<path>` and the shorthand
/// `@<path>`, exactly as `PluginDep.isLocal` reads a plugin's `repo`. Missing
/// the `@` form here made every caller treat `@../labelle-engine` as a
/// semver, where it parses as 0.0.0 — so the compat check read a developer's
/// sibling checkout as "behind the curated major" and warned on every build
/// (#357), and `pack --trim` read it as a pre-1.30.1 gfx.
pub fn isLocalVersion(version: []const u8) bool {
    return std.mem.startsWith(u8, version, "local:") or
        std.mem.startsWith(u8, version, "@");
}

/// Returns the path portion of a local override version string, for either
/// spelling accepted by `isLocalVersion`.
pub fn localVersionPath(version: []const u8) []const u8 {
    if (std.mem.startsWith(u8, version, "local:")) return version["local:".len..];
    if (std.mem.startsWith(u8, version, "@")) return version["@".len..];
    return version;
}

// ── GUI Plugin System ────────────────────────────────────────────────

/// GUI plugin reference as declared in project.labelle.
pub const GuiPlugin = struct {
    path: ?[]const u8 = null,
    /// Reference a declared plugin by name (from .plugins list).
    plugin: ?[]const u8 = null,
    package: ?[]const u8 = null,
    version: ?[]const u8 = null,
    url: ?[]const u8 = null,
    hash: ?[]const u8 = null,
};

/// How a GUI plugin renders — determines whether a bridge is needed.
pub const RenderingMode = enum { render_interface, raw_backend };

/// Lifecycle hooks declared by a GUI plugin.
pub const GuiLifecycle = struct {
    init: bool = false,
    shutdown: bool = false,
};

/// Resolved GUI plugin. The CLI never populates this — GUI resolution is
/// owned by the assembler's `generate` subcommand. It is kept here only
/// so `ProjectConfig` matches the assembler's schema shape; the field is
/// always `null` in the CLI.
pub const ResolvedGui = struct {
    name: []const u8,
    rendering: RenderingMode,
    lifecycle: GuiLifecycle = .{},
    plugin_dir: []const u8,
    bridge_dir: ?[]const u8 = null,
    bridge_artifact: []const u8 = "",
};

pub const ProjectConfig = struct {
    name: []const u8,
    description: []const u8 = "",
    version: []const u8 = "0.1.0",
    title: []const u8 = "LaBelle v2",
    width: u32 = 800,
    height: u32 = 600,
    target_fps: u32 = 60,
    // `.backend` is deliberately absent (RFC cli#471 D4): see the note
    // at the top of this file.
    /// NOT a `project.labelle` key: the target the project declares with
    /// `.platform = .<name>`, as a name (`declaredTarget`). The assembler
    /// owns `.platform`'s strictness; the CLI only needs the name, for the
    /// target a command resolves when no `--platform` overrides it.
    /// `config.readProjectConfig` fills it in after the tolerant parse.
    declared_target: []const u8 = default_target,
    ecs: EcsChoice = .mock,
    /// GUI plugin reference — parsed from project.labelle.
    gui: ?GuiPlugin = null,
    layers: []const LayerDef = &.{
        .{ .name = "background", .order = 0, .space = .screen },
        .{ .name = "world", .order = 1, .space = .world },
        .{ .name = "ui", .order = 2, .space = .screen },
    },

    // Framework version pinning (defaults from versions.zon)
    core_version: []const u8 = CORE_VERSION,
    engine_version: []const u8 = ENGINE_VERSION,
    gfx_version: []const u8 = GFX_VERSION,
    labelle_version: []const u8 = CLI_VERSION,

    /// The graphics backend package, pinned like a plugin.
    /// The assembler is the primary consumer; the CLI parses it so
    /// `upgrade --check` can REPORT the pin instead of silently omitting
    /// it from the version report (cli#336). Shape matches `PluginDep`
    /// (`.name` / `.repo` / `.version`).
    backend_package: ?PluginDep = null,

    /// Explicit initial prefab name. RFC #560 / issue #565 (unify scenes
    /// and prefabs) renamed `.initial_scene` to `.initial_prefab`. The
    /// legacy `.initial_scene` field below is still accepted for backward
    /// compatibility but is deprecated; `initial_prefab` wins when both
    /// are set. Mirrors `labelle-assembler` `src/config.zig`.
    initial_prefab: ?[]const u8 = null,
    /// Deprecated legacy alias for `initial_prefab`. Still accepted in
    /// `project.labelle` so existing projects keep parsing; when both are
    /// set, `initial_prefab` wins. Prefer reading
    /// `resolvedInitialPrefab()` instead of this field directly.
    initial_scene: ?[]const u8 = null,
    /// Sprite atlas / sound / font resources.
    resources: []const ResourceDef = &.{},
    /// Commands run — in declared order, project root as cwd — before the
    /// assembler generates, so a project can declare that a resource or a
    /// script is GENERATED instead of hand-written (cli#355). Empty by
    /// default: a project without `.prebuild` behaves exactly as before.
    /// See `PrebuildStep` for the shape and the assembler-side ownership
    /// caveat.
    prebuild: []const PrebuildStep = &.{},
    /// App icon — a PNG path relative to the PROJECT ROOT. The assembler
    /// owns this field (`labelle-assembler` `src/config.zig` /
    /// `src/app_icon.zig`); the CLI mirrors it because the packaging the
    /// CLI still owns (`labelle bundle` of the core target) turns it into
    /// the bundle's icon (labelle-cli#340, #359).
    ///
    /// `null` or `""` both mean "unset" — the assembler then writes its
    /// bundled default to `<target_dir>/default_icon.png` and packaging
    /// picks that up instead. Do NOT read this field directly; go through
    /// `app_icon.zig`'s `resolve`, which is the single home of that
    /// precedence.
    app_icon: ?[]const u8 = null,
    /// `CFBundleVersion` that `labelle bundle` writes (cli#363, #547): a
    /// positive integer or up to three period-separated integers
    /// (`42`, `1.2.3`). The CLI owns this field — packaging is a CLI job —
    /// and the assembler only accepts it in its strict manifest parse
    /// (labelle-assembler#686, shipped in v0.132.0; see
    /// `assembler.DEFAULT_ASSEMBLER_VERSION`). A project that pins an
    /// older `assembler_version` gets that assembler's `unexpected field`
    /// error at generate.
    ///
    /// `null` or `""` both mean "unset", like `.app_icon`. Precedence and
    /// validation live in `bundle.resolveBuildVersion`: `--build-number`,
    /// then this field, then the rule derived from `.version`.
    ///
    /// Desktop-only (cli#558): only the core macOS desktop packager reads
    /// it. A provider target's `bundle` hooks never see it — their contract
    /// `build_number` is the `--build-number` flag alone — because the
    /// dotted `a.b.c` shape it accepts is the macOS one, and a provider
    /// whose packaging needs a plain integer would reject a value that is
    /// valid here, failing projects that are otherwise valid.
    build_number: ?[]const u8 = null,
    /// When true, the window is created hidden (headless CI).
    hidden: bool = false,
    /// Plugins — each declares its repo and version.
    plugins: []const PluginDep = &.{},
    /// Provider-owned JSON settings; shared with the assembler project schema.
    provider_config: []const @import("provider_settings.zig").Entry = &.{},

    /// Game states for the state machine. First element is the initial state.
    states: []const []const u8 = &.{"running"},

    /// Pinned assembler version (RFC #122). When set, the CLI resolves the
    /// assembler binary from the cache instead of the paired default.
    assembler_version: ?[]const u8 = null,

    /// Resolved GUI plugin — NOT parsed from ZON, NOT populated by the CLI.
    /// Owned by the assembler; kept here only for schema-shape parity.
    resolved_gui: ?ResolvedGui = null,

    /// Check if a plugin is enabled by name.
    pub fn hasPlugin(self: ProjectConfig, name: []const u8) bool {
        for (self.plugins) |p| {
            if (std.mem.eql(u8, p.name, name)) return true;
        }
        return false;
    }

    /// Get a plugin by name.
    pub fn getPlugin(self: ProjectConfig, name: []const u8) ?PluginDep {
        for (self.plugins) |p| {
            if (std.mem.eql(u8, p.name, name)) return p;
        }
        return null;
    }

    /// Returns true if a GUI plugin is resolved and active.
    pub fn hasGui(self: ProjectConfig) bool {
        return self.resolved_gui != null;
    }

    /// Returns the effective initial-prefab name, preferring the new
    /// `initial_prefab` field and falling back to the deprecated
    /// `initial_scene` legacy alias. `initial_prefab` wins when both are
    /// set. Mirrors `labelle-assembler` `src/config.zig`.
    pub fn resolvedInitialPrefab(self: ProjectConfig) ?[]const u8 {
        return self.initial_prefab orelse self.initial_scene;
    }

    /// Normalizes the deprecated `initial_scene` alias into
    /// `initial_prefab` and clears the legacy field. Emits a deprecation
    /// warning when the legacy alias was present. RFC #560 / issue #565.
    pub fn normalizeInitialPrefab(self: *ProjectConfig) void {
        if (self.initial_scene) |legacy| {
            if (self.initial_prefab == null) {
                std.debug.print(
                    "project.labelle: `.initial_scene` is deprecated; rename it to `.initial_prefab` (`.initial_scene` will be removed in a future release)\n",
                    .{},
                );
                self.initial_prefab = legacy;
            } else {
                std.debug.print(
                    "project.labelle: both `.initial_prefab` and `.initial_scene` are set; `.initial_scene` is deprecated and ignored\n",
                    .{},
                );
            }
            self.initial_scene = null;
        }
    }
};

/// The target `project.labelle` declares with `.platform = .<name>`, as a
/// name owned by `a`; null when the key is absent. Any enum literal is a
/// name here: the CLI keeps no list of targets (the resolution judges it,
/// `provider_targets.provisional`, and the assembler judges whether it can
/// generate it). `error.InvalidDeclaredTarget` when `.platform` is not an
/// enum literal. Pure: parses `source`, reads nothing else.
pub fn declaredTarget(a: std.mem.Allocator, source: [:0]const u8) !?[]const u8 {
    var ast = try std.zig.Ast.parse(a, source, .{ .mode = .zon });
    defer ast.deinit(a);
    if (ast.errors.len != 0) return null; // The owning project parser diagnoses it.
    var zoir = try std.zig.ZonGen.generate(a, ast, .{ .parse_str_lits = false });
    defer zoir.deinit(a);
    if (zoir.hasCompileErrors()) return null;
    const fields = switch (std.zig.Zoir.Node.Index.root.get(&zoir)) {
        .struct_literal => |fields| fields,
        else => return null,
    };
    for (fields.names, 0..) |name, i| {
        if (!std.mem.eql(u8, name.get(&zoir), "platform")) continue;
        return switch (fields.vals.at(@intCast(i)).get(&zoir)) {
            .enum_literal => |literal| try a.dupe(u8, literal.get(&zoir)),
            else => error.InvalidDeclaredTarget,
        };
    }
    return null;
}

test "declaredTarget: `.platform` is read as a name, any name" {
    const a = std.testing.allocator;
    try std.testing.expect((try declaredTarget(a, ".{ .name = \"x\" }")) == null);
    const cases = [_][2][:0]const u8{
        .{ ".{ .name = \"x\", .platform = .desktop }", "desktop" },
        .{ ".{ .name = \"x\", .platform = .other_target }", "other_target" },
        .{ ".{ .platform = .@\"probe-target\", .name = \"x\" }", "probe-target" },
    };
    for (cases) |case| {
        const got = (try declaredTarget(a, case[0])).?;
        defer a.free(got);
        try std.testing.expectEqualStrings(case[1], got);
    }
    try std.testing.expectError(error.InvalidDeclaredTarget, declaredTarget(a, ".{ .platform = \"desktop\" }"));
    // A key the CLI never parses stays unread; the project parser skips it too.
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const src: [:0]const u8 = ".{ .name = \"x\", .platform = .probe, .asset_compression = .{ .probe = .astc, .desktop = .png } }";
    const cfg = try @import("util.zig").parseZon(ProjectConfig, arena.allocator(), src, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings(default_target, cfg.declared_target);
}

test "a target block the CLI does not model still parses (the assembler owns its strictness)" {
    // Target settings blocks left the CLI with their targets (cli#405,
    // cli#471 I5): their keys belong to the target providers' settings
    // (`providers/<name>.json`) and the assembler's codegen. The CLI's
    // lenient read (`config.zig`, `ignore_unknown_fields`) must keep
    // accepting a project that still carries one, and simply ignores it.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src: [:0]const u8 =
        \\.{ .name = "legacy", .probe_target = .{ .package_name = "com.x.y", .orientation = .landscape, .immersive_mode = true },
        \\   .other_target = .{ .app_name = "Legacy", .bundle_id = "com.x.y", .minimum = "15.0", .orientation = .sensor_landscape } }
    ;
    const cfg = try @import("util.zig").parseZon(ProjectConfig, arena.allocator(), src, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings("legacy", cfg.name);
}

test "a leftover .gamepad key still parses in the CLI; the assembler names it (cli#573)" {
    // `.gamepad` / `.gamepad_hidapi` left labelle (labelle-assembler#954):
    // the assembler refuses them with the "declare the labelle-gamepad
    // plugin" hint. The CLI's lenient read must not pre-empt that with a
    // bare parse error of its own.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src: [:0]const u8 = ".{ .name = \"pad\", .gamepad = .none, .gamepad_hidapi = true }";
    const cfg = try @import("util.zig").parseZon(ProjectConfig, arena.allocator(), src, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings("pad", cfg.name);
    try std.testing.expect(!@hasField(ProjectConfig, "gamepad"));
}

test "project.labelle .build_number parses; absent means null (cli#547)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const util = @import("util.zig");
    const set: [:0]const u8 = ".{ .name = \"x\", .version = \"0.9.0\", .build_number = \"42\" }";
    const cfg = try util.parseZon(ProjectConfig, arena.allocator(), set, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqualStrings("42", cfg.build_number.?);
    const unset: [:0]const u8 = ".{ .name = \"x\" }";
    const plain = try util.parseZon(ProjectConfig, arena.allocator(), unset, .{ .ignore_unknown_fields = true });
    try std.testing.expect(plain.build_number == null);
    // Same type as the assembler schema (a string): a bare integer is a
    // parse error, not a silently ignored key.
    const int: [:0]const u8 = ".{ .name = \"x\", .build_number = 42 }";
    try std.testing.expectError(error.ParseZon, util.parseZon(ProjectConfig, arena.allocator(), int, .{ .ignore_unknown_fields = true }));
}
