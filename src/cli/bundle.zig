//! `labelle bundle` — macOS application bundle output (labelle-cli#359).
//!
//! `labelle build` / `labelle run` emit a BARE binary in `zig-out/bin`.
//! macOS only reads an application's icon from a bundle
//! (`.app/Contents/Info.plist` → `CFBundleIconFile` →
//! `Contents/Resources/*.icns`), so a bare binary shows the generic
//! executable glyph in the Dock, Finder and Launchpad no matter what
//! `project.labelle` `.app_icon` says. This module gives desktop macOS
//! the icon a platform packager already stages (cli#340).
//!
//! It runs AFTER the normal generate+build pipeline (see `pipeline.zig`)
//! and wraps the built exe:
//!
//!     <out>/<Title>.app/
//!       Contents/
//!         Info.plist                  CFBundle* keys, see `renderInfoPlist`
//!         PkgInfo                     "APPL????" (legacy Finder hint)
//!         MacOS/<exe>                 POSIX sh launcher, see `renderLauncher`
//!         MacOS/<exe>-bin             copy of zig-out/bin/<exe>, mode preserved
//!         Resources/AppIcon.icns      from the resolved icon PNG, via iconutil
//!         Resources/assets/           copy of the project's `assets/` tree
//!
//! `<out>` defaults to the target dir's `zig-out/bundle/desktop/` (the
//! step output-directory contract shared with provider `bundle` hooks,
//! see `docs/provider-hooks.md`), or `--output <dir>`. The exe keeps the name the generated build.zig
//! produced (`util.sanitizeExeName(project.name)`, labelle-assembler#362)
//! so `CFBundleExecutable` and `pgrep -f <name>` agree with `labelle run`.
//!
//! ## Runtime layout (cli#364)
//!
//! A `.app` launched by LaunchServices (Finder, Dock, `open`) starts with
//! cwd `/`. The generated game still resolves some runtime files RELATIVE
//! TO CWD: the rendering backend streams video from `assets/<name>` (it is not
//! `@embedFile`d), the engine's save/load mixin writes save files to a
//! cwd-relative path, and games write `saves/` / `snapshots/` the same
//! way (flying-platform-labelle#773). `labelle run` hides all of this by
//! spawning the exe with cwd = the generated target dir, where the
//! assembler left `assets -> ../../assets` (and `scenes/`, `prefabs/`, …)
//! as relative symlinks into the project. Scenes and prefabs are
//! unconditionally embedded (`addEmbeddedSceneSource` /
//! `addEmbeddedPrefab`, engine 2.x) so only `assets/` needs to travel.
//!
//! The bundle reproduces that layout: `assets/` is copied into
//! `Contents/Resources/` and `CFBundleExecutable` names a two-line
//! `sh` launcher that `cd`s into `Contents/Resources` and `exec`s the
//! real Mach-O beside it (`<exe>-bin`). LaunchServices is fine with a
//! script executable; AppKit still finds the bundle from the Mach-O's
//! path, so the Dock icon and name are unaffected. No engine change is
//! needed — once the engine grows an asset root (`LABELLE_ASSET_ROOT`-
//! style, issue #364 option 2) the script can go away. The launcher also
//! exports `LABELLE_DATA_DIR` (a per-user writable dir) so the game can
//! stop writing saves next to a read-only installed bundle once it
//! adopts the variable; it does NOT do so yet (#773).
//!
//! ## Icon
//!
//! Source precedence and failure policy are the shared `app_icon.zig`
//! rules (custom `.app_icon` → hard error if missing; assembler default
//! → degrade to "no icon" if absent). The `.icns` is produced the way
//! Apple documents it: write an `AppIcon.iconset/` holding the ten
//! standard PNGs (16…512 at @1x/@2x, i.e. 16…1024 px) and run
//! `iconutil -c icns` (the iconset is scratch under `~/.labelle/tmp/`,
//! never under the output dir). Sizes at or below the master use the shared
//! box filter (`app_icon.zig`); sizes ABOVE it use nearest-neighbour so a
//! pixel-art master (flying-platform: 576×576 on a 24-px grid) is not
//! blurred into the 1024 slot. 1024 is not a multiple of 24, so a 1152
//! or 1536 master (24×48 / 24×64) gives integer ratios for most entries.
//!
//! ## Scope
//!
//! macOS only, at RUNTIME: `iconutil` is a macOS tool and a `.app` is
//! only meaningful there. Other hosts get a one-line refusal (see
//! `printUnsupported`). Windows (`.ico` resource) and Linux (`.desktop`)
//! are the remaining halves of #359. DMG/zip packaging is out of scope.
//! `labelle run`/`build` are unchanged — no bundle unless asked.

const std = @import("std");
const builtin = @import("builtin");
const config = @import("config.zig");
const util = @import("util.zig");
const project_config = @import("project_config.zig");
const app_icon = @import("app_icon.zig");
const asm_cache = @import("asm_cache.zig");

/// `CFBundleIconFile` value. macOS resolves it to
/// `Contents/Resources/<value>.icns` (extension optional in the plist;
/// we keep it off, matching Apple's toolchain default).
pub const icon_file_key = "AppIcon";
pub const icns_name = icon_file_key ++ ".icns";
/// Conventional iconset dir name; only used by tests as a fixture name.
/// The real scratch dir is `makeScratchIconset`'s uniquely-suffixed path
/// in CLI-owned storage, never a fixed name under the output dir.
pub const iconset_dir_name = icon_file_key ++ ".iconset";

/// Suffix of the real Mach-O inside `Contents/MacOS/`; `<exe>` itself is
/// the launcher script (cli#364, see the module doc).
pub const bin_suffix = "-bin";
/// Env var the launcher exports for writable per-user data. The game does
/// not read it yet (flying-platform-labelle#773); exported so it can.
pub const data_dir_env = "LABELLE_DATA_DIR";
/// Project subtree staged into `Contents/Resources/` — the one tree the
/// game reads from disk at runtime (streamed video; see module doc).
pub const assets_dir_name = "assets";
/// Bound on directory nesting while staging `assets/`. Symlinked
/// directories are FOLLOWED (a shared-art link must land as real files or
/// it dangles inside the bundle), so a link cycle would recurse forever;
/// any real asset tree is far shallower than this.
pub const max_stage_depth: u32 = 32;

/// Oldest macOS the bundle claims to run on. Big Sur is the first
/// release with the current Dock/Launchpad icon pipeline and the oldest
/// macOS the toolchain's Metal backends still
/// target; we have no evidence for anything older, so don't claim it.
pub const min_system_version = "11.0";

/// One entry of the `.iconset`. `name` is what `iconutil` expects
/// verbatim; `size` is the PNG's edge in pixels (the `@2x` entries are
/// twice the nominal point size in their name).
pub const IconsetEntry = struct {
    name: []const u8,
    size: u32,
};

/// The ten PNGs Apple's `iconutil` accepts. Nothing else is read: a
/// stray file makes iconutil fail, and a missing one is silently
/// dropped from the `.icns` (so the Dock would pick the nearest present
/// size and scale it). All ten keep every context crisp.
pub const iconset_entries = [_]IconsetEntry{
    .{ .name = "icon_16x16.png", .size = 16 },
    .{ .name = "icon_16x16@2x.png", .size = 32 },
    .{ .name = "icon_32x32.png", .size = 32 },
    .{ .name = "icon_32x32@2x.png", .size = 64 },
    .{ .name = "icon_128x128.png", .size = 128 },
    .{ .name = "icon_128x128@2x.png", .size = 256 },
    .{ .name = "icon_256x256.png", .size = 256 },
    .{ .name = "icon_256x256@2x.png", .size = 512 },
    .{ .name = "icon_512x512.png", .size = 512 },
    .{ .name = "icon_512x512@2x.png", .size = 1024 },
};

/// Largest edge the iconset carries — what a master should be sized
/// for; surfaced in the decode-failure hint.
pub const iconset_max_px: u32 = iconset_entries[iconset_entries.len - 1].size;

/// Whether this host can produce a bundle at all. Checked at dispatch
/// time (cli.zig) so a Linux/Windows user gets the refusal BEFORE the
/// multi-minute generate+build, not after.
pub fn hostSupported() bool {
    return builtin.target.os.tag == .macos;
}

/// One line, exit non-zero. Windows/Linux icon paths are tracked on the
/// same issue; point there rather than pretending to succeed.
pub fn printUnsupported() void {
    std.debug.print("labelle bundle: macOS only for now (see #359)\n", .{});
}

/// `CFBundleIdentifier` from the project `.name`, following the
/// `com.labelle.<name>` scheme the other platform packagers use (the
/// providers' bundle and package ids) so one project is
/// the same "app" everywhere.
///
/// Apple's allowed alphabet is narrow: `[A-Za-z0-9-.]` — no underscore,
/// though other platforms require underscore over hyphen. So
/// the map is `_`/space → `-` and any other disallowed byte dropped,
/// falling back to `game` (like `sanitizeExeName`) if nothing survives.
/// Caller owns the slice.
pub fn deriveBundleId(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "com.labelle.");
    const prefix_len = buf.items.len;
    for (name) |ch| {
        const keep = (ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z') or
            (ch >= '0' and ch <= '9') or ch == '-';
        if (keep) {
            try buf.append(allocator, ch);
        } else if (ch == '_' or ch == ' ') {
            try buf.append(allocator, '-');
        }
    }
    if (buf.items.len == prefix_len) try buf.appendSlice(allocator, "game");
    return buf.toOwnedSlice(allocator);
}

/// Append `raw` to `buf` as a single legal path component: `/` is the
/// separator, `\` is one on Windows (and confuses Finder), `:` is the
/// legacy HFS separator Finder still displays as `/` — all become `-`;
/// control bytes are dropped. Everything else (spaces, unicode,
/// punctuation) is fine on APFS. Leading/trailing spaces and dots are
/// then trimmed: a name of only those is invisible or hidden in Finder,
/// and a leading `..` is how `<out>/../x.app` would escape `<out>`.
/// Returns false when nothing usable survived (buf is left empty).
fn appendComponent(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), raw: []const u8) !bool {
    const start = buf.items.len;
    for (raw) |ch| {
        if (ch < 0x20 or ch == 0x7f) continue;
        try buf.append(allocator, if (ch == '/' or ch == '\\' or ch == ':') '-' else ch);
    }
    const trimmed = std.mem.trim(u8, buf.items[start..], " .");
    if (trimmed.len == 0) {
        buf.items.len = start;
        return false;
    }
    if (trimmed.len != buf.items.len - start) {
        std.mem.copyForwards(u8, buf.items[start .. start + trimmed.len], trimmed);
        buf.items.len = start + trimmed.len;
    }
    return true;
}

/// `<Title>.app`. The bundle is a DIRECTORY that `layoutBundle` deletes
/// and recreates, so the name MUST be one legal path component — see
/// `appendComponent`. Falls back to `.name` when the title has nothing
/// usable, and the fallback goes through the SAME sanitizer (Codex on
/// #362: a raw `.name` of `../Saved` produced `<out>/../Saved.app` and
/// the deleteTree that followed would have destroyed a sibling app).
/// Last resort is `game`, so there is always a bundle to `open`. Caller
/// owns the slice; the result always satisfies `isSafeBundleDirName`.
pub fn bundleDirName(allocator: std.mem.Allocator, title: []const u8, name: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    if (!try appendComponent(allocator, &buf, title)) {
        if (!try appendComponent(allocator, &buf, name)) {
            try buf.appendSlice(allocator, "game");
        }
    }
    try buf.appendSlice(allocator, ".app");
    return buf.toOwnedSlice(allocator);
}

/// Belt and braces for the delete in `layoutBundle`: true only for a
/// bare `<something>.app` component — no separators, no `.`/`..`, not
/// hidden, not the bare extension. Anything else could point the
/// recursive delete outside `<out>`, so it is refused.
pub fn isSafeBundleDirName(dir_name: []const u8) bool {
    if (dir_name.len <= ".app".len) return false;
    if (!std.mem.endsWith(u8, dir_name, ".app")) return false;
    if (dir_name[0] == '.') return false;
    if (std.mem.indexOfAny(u8, dir_name, "/\\:") != null) return false;
    if (std.mem.indexOfAny(u8, dir_name, "\x00\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c\x0d\x0e\x0f\x10\x11\x12\x13\x14\x15\x16\x17\x18\x19\x1a\x1b\x1c\x1d\x1e\x1f\x7f") != null) return false;
    return true;
}

/// Normalize the project version for BOTH plist version keys.
///
/// Apple requires `CFBundleShortVersionString` (the marketing version)
/// and `CFBundleVersion` (the build number) to be period-separated
/// integers, at most three components — a raw semver `1.2.3-beta` or
/// `2.0.0+build.7` fails distribution validation. So keep the leading
/// run of `digits(.digits)*` up to three components and drop prerelease
/// / build metadata: `1.2.3-beta` → `1.2.3`, `1.2.3.4` → `1.2.3`,
/// `2.` → `2`. Nothing usable (`""`, `v2`) → `1.0`. Pure slice into
/// `version` (or the literal fallback).
pub fn plistVersion(version: []const u8) []const u8 {
    return plistVersionOrNull(version) orelse "1.0";
}

/// `plistVersion` without the fallback: null when `version` has no
/// leading integer component at all, so `buildVersion` can tell a real
/// `1.0` from the "no version" stand-in.
fn plistVersionOrNull(version: []const u8) ?[]const u8 {
    var end: usize = 0;
    var components: u8 = 0;
    while (components < 3) {
        var i = end;
        if (components > 0) {
            if (i >= version.len or version[i] != '.') break;
            i += 1;
        }
        const digits_start = i;
        while (i < version.len and std.ascii.isDigit(version[i])) : (i += 1) {}
        if (i == digits_start) break;
        end = i;
        components += 1;
    }
    return if (components == 0) null else version[0..end];
}

/// Apple's size limits for `CFBundleVersion` components (TN2420): the
/// first may have up to four digits, the second and third up to two.
pub const max_first_digits = 4;
pub const max_other_digits = 2;

/// `CFBundleVersion` — the BUILD number, which is NOT the marketing
/// version. Apple only requires it to be period-separated integers (up
/// to three, within `max_first_digits`/`max_other_digits`) whose first
/// component is POSITIVE, and to be HIGHER than the previous upload of
/// the same app: App Store Connect / TestFlight reject a build whose
/// `CFBundleVersion` does not exceed the last one. It never has to equal
/// `CFBundleShortVersionString`, which stays the normalized marketing
/// version (`plistVersion`).
///
/// Derived rule: `<major+1>.<minor>.<patch>` of the normalized marketing
/// version — `0.1.0` → `1.1.0`, `0.9.0` → `1.9.0`, `1.0.0` → `2.0.0`,
/// `2.3.4` → `3.3.4`. The shift applies to EVERY major, not just 0: the
/// #362 fix bumped only a zero major, which mapped `0.9.0` → `1.9.0` and
/// then `1.0.0` → `1.0.0` — a DECREASE across the 1.0 release that the
/// store rejects (cli#363). A uniform shift orders build numbers exactly
/// like the semver they came from, is deterministic, and needs no VCS.
/// Prerelease / build metadata is dropped first (`1.2.3-beta` → `2.2.3`).
/// No usable version at all (`""`, `v2`) → `1.0`: below every real
/// version's build number, so adding a `.version` later still goes UP.
///
/// A component past Apple's digit limit (a 150th minor, a 10000th
/// major) is CLAMPED to its maximum (`0.150.3` → `1.99.3`) with a
/// warning, so the plist is never invalid — but ordering is lost at
/// that point, and a project there should pin `--build-number`. The
/// increment is done on the digit string, so a major of any length
/// cannot overflow. Caller owns the slice. See `resolveBuildVersion`
/// for the override precedence.
pub fn buildVersion(allocator: std.mem.Allocator, version: []const u8) ![]u8 {
    const marketing = plistVersionOrNull(version) orelse return allocator.dupe(u8, "1.0");
    var parts = std.mem.splitScalar(u8, marketing, '.');
    const bumped = try incrementDecimal(allocator, parts.next().?);
    defer allocator.free(bumped);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var clamped = false;
    try out.appendSlice(allocator, clampComponent(bumped, max_first_digits, &clamped));
    while (parts.next()) |component| {
        try out.append(allocator, '.');
        try out.appendSlice(allocator, clampComponent(component, max_other_digits, &clamped));
    }
    if (clamped) {
        std.debug.print(
            "labelle bundle: warning: .version '{s}' exceeds Apple's CFBundleVersion digit limits ({d}/{d}/{d} digits per component) — build number clamped to {s}; pass --build-number to control it\n",
            .{ version, max_first_digits, max_other_digits, max_other_digits, out.items },
        );
    }
    return out.toOwnedSlice(allocator);
}

/// `digits` + 1 in decimal, on the digit string: leading zeros are
/// dropped first (`00` → `1`, not `001`), all-nines grows by a digit.
fn incrementDecimal(allocator: std.mem.Allocator, digits: []const u8) ![]u8 {
    const significant = std.mem.trimStart(u8, digits, "0");
    const grows = std.mem.allEqual(u8, significant, '9');
    const out = try allocator.alloc(u8, significant.len + @intFromBool(grows));
    if (grows) {
        out[0] = '1';
        @memset(out[1..], '0');
        return out;
    }
    @memcpy(out, significant);
    var k = out.len;
    while (true) {
        k -= 1;
        if (out[k] == '9') {
            out[k] = '0';
        } else {
            out[k] += 1;
            return out;
        }
    }
}

/// One `CFBundleVersion` component, or its all-nines maximum when its
/// significant digits exceed `max_digits`; `clamped` is set on the latter.
fn clampComponent(component: []const u8, comptime max_digits: usize, clamped: *bool) []const u8 {
    if (std.mem.trimStart(u8, component, "0").len <= max_digits) return component;
    clamped.* = true;
    return &@as([max_digits]u8, @splat('9'));
}

/// Digit-length check of a validated component (`digits` is a non-empty
/// digit run): leading zeros do not count, so `007` is one digit.
fn componentFits(digits: []const u8, max_digits: usize) bool {
    return std.mem.trimStart(u8, digits, "0").len <= max_digits;
}

pub const BuildNumberError = error{ InvalidBuildNumber, BuildNumberTooLarge };

/// Accept exactly what Apple accepts for `CFBundleVersion`: one to three
/// period-separated unsigned decimal integers with a positive first
/// component — `42`, `1.2`, `1.2.3` — within the digit limits
/// (`9999.99.99` is the largest). `InvalidBuildNumber` for `""`, `0`,
/// `0.1`, a sign, letters, an empty component (`1.2.`, `.1`, `1..2`) or a
/// fourth component; `BuildNumberTooLarge` for `10000`, `1.100`,
/// `1.2.100`. Pure check, no diagnostic — callers name the source via
/// `printInvalidBuildNumber`.
pub fn validateBuildNumber(s: []const u8) BuildNumberError!void {
    var components: u8 = 0;
    var i: usize = 0;
    while (true) {
        const start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
        if (i == start) return error.InvalidBuildNumber;
        const digits = s[start..i];
        if (components == 0 and std.mem.allEqual(u8, digits, '0')) return error.InvalidBuildNumber;
        if (!componentFits(digits, if (components == 0) max_first_digits else max_other_digits)) return error.BuildNumberTooLarge;
        components += 1;
        if (i == s.len) return;
        if (s[i] != '.' or components == 3) return error.InvalidBuildNumber;
        i += 1;
    }
}

/// The `CFBundleVersion` actually written, by precedence: `labelle bundle
/// --build-number <n>` (`flag`), then `.build_number` in `project.labelle`
/// (`project`; `""` counts as unset, like `.app_icon`), then the derived
/// rule in `buildVersion` on the project's `.version`. An explicit value
/// is validated (`validateBuildNumber`) and passed through verbatim — it
/// is the caller's counter, not ours — and a bad one is an error naming
/// its source, not a silent fall-through to the derived rule that would
/// upload the wrong build number. A valid flag wins even over an invalid
/// project field, which is then never read. Caller owns the slice.
pub fn resolveBuildVersion(
    allocator: std.mem.Allocator,
    version: []const u8,
    project: ?[]const u8,
    flag: ?[]const u8,
) ![]u8 {
    const chosen = (try checkExplicitBuildNumber(project, flag)) orelse
        return buildVersion(allocator, version);
    return allocator.dupe(u8, chosen);
}

/// The explicit build number `resolveBuildVersion` would write — the flag,
/// else a non-empty `.build_number` — validated, with the diagnostic
/// naming its source on failure; `null` when neither is set (the derived
/// rule applies). Allocation-free, so the pipeline runs it before the
/// generate + build of a core `labelle bundle` (cli#547): a bad project
/// field then fails up front, as a bad `--build-number` already does in
/// the arg parser, instead of after a multi-minute build.
pub fn checkExplicitBuildNumber(project: ?[]const u8, flag: ?[]const u8) BuildNumberError!?[]const u8 {
    const chosen: struct { value: []const u8, source: []const u8 } = blk: {
        if (flag) |n| break :blk .{ .value = n, .source = "--build-number" };
        if (project) |n| {
            if (n.len > 0) break :blk .{ .value = n, .source = "project.labelle .build_number" };
        }
        return null;
    };
    validateBuildNumber(chosen.value) catch |err| {
        printInvalidBuildNumber(chosen.source, chosen.value, err);
        return err;
    };
    return chosen.value;
}

/// The one diagnostic for a rejected explicit build number, shared by the
/// arg parser and `resolveBuildVersion` so both paths fail with the same
/// words; `err` picks the shape complaint or the size limit.
pub fn printInvalidBuildNumber(source: []const u8, value: []const u8, err: BuildNumberError) void {
    switch (err) {
        error.InvalidBuildNumber => std.debug.print(
            "labelle bundle: {s} '{s}' is not a valid CFBundleVersion — expected a positive integer or up to three period-separated integers with a positive first component (e.g. 42 or 1.2.3)\n",
            .{ source, value },
        ),
        error.BuildNumberTooLarge => std.debug.print(
            "labelle bundle: {s} '{s}' exceeds Apple's CFBundleVersion limits — the first component may have at most {d} digits, the second and third at most {d} (largest is 9999.99.99)\n",
            .{ source, value, max_first_digits, max_other_digits },
        ),
    }
}

/// Validate `s` as UTF-8 and strip the code points XML 1.0 forbids in
/// character data — C0 controls other than TAB/LF/CR, and U+FFFE/U+FFFF
/// — so a ZON escape like `\x01` in a title can't produce an
/// `Info.plist` that is not well-formed (Codex on #362: escaping the
/// five markup characters alone is not enough). Returns null for
/// invalid UTF-8 (the caller decides between fallback and error); the
/// returned slice is owned by the caller. Surrogates never appear in
/// valid UTF-8, so they need no separate check.
pub fn sanitizePlistString(allocator: std.mem.Allocator, s: []const u8) !?[]u8 {
    const view = std.unicode.Utf8View.init(s) catch return null;
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    var it = view.iterator();
    while (it.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch return null;
        const forbidden = (cp < 0x20 and cp != '\t' and cp != '\n' and cp != '\r') or cp == 0xFFFE or cp == 0xFFFF;
        if (forbidden) continue;
        try buf.appendSlice(allocator, slice);
    }
    return try buf.toOwnedSlice(allocator);
}

/// Bytes that make a title "unusable" when they are all it contains:
/// whitespace and dots (a dots-only name is hidden in Finder; a blank
/// one is an empty Dock label). Shared by the bundle dir name and the
/// plist display names so the two can never disagree about what the
/// title is.
const title_strip = std.ascii.whitespace ++ [_]u8{'.'};

/// `CFBundleName` / `CFBundleDisplayName`: the trimmed `.title` when
/// anything usable remains, else the project `.name`, else `game` —
/// the SAME usable-title rule `bundleDirName` applies (Codex on #362:
/// a length-only check let a dots-only title through to a blank Dock
/// label while the bundle itself was sensibly named after `.name`).
/// Pure slice into one of the inputs (or the literal fallback).
pub fn displayName(title: []const u8, name: []const u8) []const u8 {
    const t = std.mem.trim(u8, title, &title_strip);
    if (t.len > 0) return t;
    const n = std.mem.trim(u8, name, &title_strip);
    return if (n.len > 0) n else "game";
}

/// Quote `s` as ONE POSIX shell word: wrap in single quotes, and turn
/// each embedded `'` into `'\''` (close, escaped quote, reopen). Inside
/// single quotes nothing else is special, so `"`, `$`, backticks and
/// spaces in a bundle path are literal — a double-quoted hint would let
/// a `$VAR` or `$(…)` in a project title expand when pasted (Codex on
/// #362). Caller owns the slice.
pub fn shellSingleQuote(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.append(allocator, '\'');
    for (s) |ch| {
        if (ch == '\'') {
            try buf.appendSlice(allocator, "'\\''");
        } else {
            try buf.append(allocator, ch);
        }
    }
    try buf.append(allocator, '\'');
    return buf.toOwnedSlice(allocator);
}

/// The exe name the generated `build.zig` declares: the `.name = "…"` of
/// its `addExecutable(.{ … })` call, which the assembler emits BEFORE
/// `.root_module` (the module's `.imports` carry their own `.name`
/// fields, so the search stops at `.root_module` rather than risk
/// picking up `"labelle-core"`). Null when the file has no executable,
/// the field is not where expected, or the value is not a bare file
/// name — the caller then falls back to probing. Pure slice into
/// `source`.
pub fn exeNameFromBuildZig(source: []const u8) ?[]const u8 {
    const call = std.mem.indexOf(u8, source, "addExecutable(") orelse return null;
    const rest = source[call..];
    const limit = std.mem.indexOf(u8, rest, ".root_module") orelse rest.len;
    const key = std.mem.indexOf(u8, rest[0..limit], ".name = \"") orelse return null;
    const start = key + ".name = \"".len;
    const close = std.mem.indexOfScalarPos(u8, rest, start, '"') orelse return null;
    const name = rest[start..close];
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "/\\") != null) return null;
    return name;
}

/// Suffix Zig gives the host-built game executable (`.exe` on Windows).
const exe_ext = builtin.target.exeFileExt();

/// The built desktop executable: `name` (what `CFBundleExecutable` gets)
/// and its `path` under `<target>/zig-out/bin/`. Both owned.
pub const ResolvedExe = struct {
    name: []u8,
    path: []u8,

    pub fn deinit(self: ResolvedExe, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.path);
    }
};

/// Find the exe the CURRENT build produced.
///
/// The assembler names the desktop exe after the sanitized project
/// (labelle-assembler#362); older generated `build.zig` emit `game`.
/// The obvious "sanitized if it exists, else `game`" probe (what the
/// `labelle run` spawn site does) has a hole Codex flagged on #362: a
/// project pinned to an older assembler REBUILDS `game`, but a stale
/// sanitized-name binary from an earlier build still sits in `bin/` and
/// wins, so the bundle silently ships an outdated game — precisely in
/// the legacy scenario the fallback exists for.
///
/// So decide by the build that just ran: read the target dir's
/// `build.zig` and take the exe it declares when that file exists. Only
/// when that fails (unreadable/unparseable build.zig, or it names
/// something the build didn't produce) fall back to probing the two
/// candidates, and then prefer the MOST RECENTLY MODIFIED one — the one
/// the build just wrote.
/// `<bin_dir>/<name>` if it exists, else `<bin_dir>/<name><exe_ext>` (what Zig
/// installs on a Windows host), else null. Caller owns the returned path.
fn existingExe(allocator: std.mem.Allocator, bin_dir: []const u8, name: []const u8) !?[]u8 {
    const bare = try std.fs.path.join(allocator, &.{ bin_dir, name });
    if (util.fileExists(bare)) return bare;
    allocator.free(bare);
    if (exe_ext.len == 0) return null;
    const file = try std.mem.concat(allocator, u8, &.{ name, exe_ext });
    defer allocator.free(file);
    const suffixed = try std.fs.path.join(allocator, &.{ bin_dir, file });
    if (util.fileExists(suffixed)) return suffixed;
    allocator.free(suffixed);
    return null;
}

pub fn resolveBuiltExe(allocator: std.mem.Allocator, target_dir: []const u8, project_name: []const u8) !ResolvedExe {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    const bin_dir = try std.fs.path.join(allocator, &.{ target_dir, "zig-out", "bin" });
    defer allocator.free(bin_dir);

    // 1. What the generated build.zig says.
    const build_zig = try std.fs.path.join(allocator, &.{ target_dir, "build.zig" });
    defer allocator.free(build_zig);
    if (cwd.readFileAlloc(io, build_zig, allocator, .limited(8 * 1024 * 1024))) |source| {
        defer allocator.free(source);
        if (exeNameFromBuildZig(source)) |declared_name| {
            if (try existingExe(allocator, bin_dir, declared_name)) |path| {
                errdefer allocator.free(path);
                return .{ .name = try allocator.dupe(u8, declared_name), .path = path };
            }
        }
    } else |_| {}

    // 2. Fallback: newest existing candidate.
    const sanitized = try util.sanitizeExeName(allocator, project_name);
    defer allocator.free(sanitized);
    const candidates = [_][]const u8{ sanitized, "game" };
    var best: ?ResolvedExe = null;
    errdefer if (best) |b| b.deinit(allocator);
    var best_mtime: i96 = 0;
    for (candidates) |cand_name| {
        const path = (try existingExe(allocator, bin_dir, cand_name)) orelse continue;
        const st = cwd.statFile(io, path, .{}) catch {
            allocator.free(path);
            continue;
        };
        if (best == null or st.mtime.nanoseconds > best_mtime) {
            if (best) |b| b.deinit(allocator);
            best = .{ .name = try allocator.dupe(u8, cand_name), .path = path };
            best_mtime = st.mtime.nanoseconds;
        } else {
            allocator.free(path);
        }
    }
    return best orelse {
        std.debug.print("labelle bundle: built executable not found in {s} (looked for '{s}' and 'game')\n", .{ bin_dir, sanitized });
        return error.BinaryNotFound;
    };
}

/// Turn `s` into well-formed plist text: validate/sanitize it first
/// (`sanitizePlistString` — invalid UTF-8 is `error.InvalidBundleMetadata`
/// here because by this point the caller has already applied its
/// fallbacks), THEN escape the five markup specials so a title like
/// `Rock & Roll` produces a plist `plutil -lint` accepts. Every string
/// `renderInfoPlist` writes goes through this, so no field can smuggle a
/// forbidden byte in. Caller owns the slice.
pub fn escapeXml(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const s = (try sanitizePlistString(allocator, raw)) orelse return error.InvalidBundleMetadata;
    defer allocator.free(s);
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    for (s) |ch| {
        switch (ch) {
            '&' => try buf.appendSlice(allocator, "&amp;"),
            '<' => try buf.appendSlice(allocator, "&lt;"),
            '>' => try buf.appendSlice(allocator, "&gt;"),
            '"' => try buf.appendSlice(allocator, "&quot;"),
            '\'' => try buf.appendSlice(allocator, "&apos;"),
            else => try buf.append(allocator, ch),
        }
    }
    return buf.toOwnedSlice(allocator);
}

/// Everything `renderInfoPlist` needs. Raw (unescaped) strings — the
/// renderer escapes. `icon_file` null omits `CFBundleIconFile` entirely,
/// as a platform manifest drops its icon attribute when there is no icon
/// to stage: a dangling reference makes Finder show a broken
/// document glyph, which is worse than the generic app icon.
pub const PlistInfo = struct {
    bundle_id: []const u8,
    /// `CFBundleName` — short name, ≤15 chars recommended by Apple but
    /// not enforced; we pass the title through.
    name: []const u8,
    /// `CFBundleDisplayName` — what the Dock/Finder show.
    display_name: []const u8,
    /// `CFBundleExecutable` — MUST equal the file name in `Contents/MacOS/`.
    executable: []const u8,
    short_version: []const u8,
    build_version: []const u8,
    min_system: []const u8 = min_system_version,
    icon_file: ?[]const u8 = icon_file_key,
};

/// Render `Contents/Info.plist`. Caller owns the slice.
///
/// Key choices, and why:
///   * `CFBundlePackageType = APPL` — marks a launchable application.
///   * `NSHighResolutionCapable = true` — without it macOS renders the
///     window at 1x and upscales it blurry on Retina displays.
///   * `LSApplicationCategoryType = games` — the App Store category
///     Launchpad uses for grouping; harmless elsewhere.
///   * `NSSupportsAutomaticGraphicsSwitching = true` — lets dual-GPU
///     Macs stay on the integrated GPU; a 2D game does not need the
///     discrete one spun up.
pub fn renderInfoPlist(allocator: std.mem.Allocator, info: PlistInfo) ![]u8 {
    const bundle_id = try escapeXml(allocator, info.bundle_id);
    defer allocator.free(bundle_id);
    const name = try escapeXml(allocator, info.name);
    defer allocator.free(name);
    const display_name = try escapeXml(allocator, info.display_name);
    defer allocator.free(display_name);
    const executable = try escapeXml(allocator, info.executable);
    defer allocator.free(executable);
    const short_version = try escapeXml(allocator, info.short_version);
    defer allocator.free(short_version);
    const build_version = try escapeXml(allocator, info.build_version);
    defer allocator.free(build_version);
    const min_system = try escapeXml(allocator, info.min_system);
    defer allocator.free(min_system);

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    const w = &aw.writer;

    try w.writeAll(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\    <key>CFBundleDevelopmentRegion</key>
        \\    <string>en</string>
        \\
    );
    try w.print("    <key>CFBundleDisplayName</key>\n    <string>{s}</string>\n", .{display_name});
    try w.print("    <key>CFBundleExecutable</key>\n    <string>{s}</string>\n", .{executable});
    if (info.icon_file) |icon| {
        const icon_esc = try escapeXml(allocator, icon);
        defer allocator.free(icon_esc);
        try w.print("    <key>CFBundleIconFile</key>\n    <string>{s}</string>\n", .{icon_esc});
    }
    try w.print("    <key>CFBundleIdentifier</key>\n    <string>{s}</string>\n", .{bundle_id});
    try w.writeAll("    <key>CFBundleInfoDictionaryVersion</key>\n    <string>6.0</string>\n");
    try w.print("    <key>CFBundleName</key>\n    <string>{s}</string>\n", .{name});
    try w.writeAll("    <key>CFBundlePackageType</key>\n    <string>APPL</string>\n");
    try w.print("    <key>CFBundleShortVersionString</key>\n    <string>{s}</string>\n", .{short_version});
    try w.print("    <key>CFBundleVersion</key>\n    <string>{s}</string>\n", .{build_version});
    try w.writeAll("    <key>LSApplicationCategoryType</key>\n    <string>public.app-category.games</string>\n");
    try w.print("    <key>LSMinimumSystemVersion</key>\n    <string>{s}</string>\n", .{min_system});
    try w.writeAll(
        \\    <key>NSHighResolutionCapable</key>
        \\    <true/>
        \\    <key>NSSupportsAutomaticGraphicsSwitching</key>
        \\    <true/>
        \\</dict>
        \\</plist>
        \\
    );
    return aw.toOwnedSlice();
}

/// Scale a decoded RGBA master to one square iconset size.
///
/// At or below the master's smaller edge → box filter (area average,
/// `app_icon.resampleBox` — crisp AND alias-free on non-integer ratios). Above
/// it → nearest-neighbour, because a box UPSCALE blends neighbours into
/// every output pixel and smears pixel art. Caller owns the buffer.
pub fn scaleForEntry(
    allocator: std.mem.Allocator,
    px: []const u8,
    src_w: usize,
    src_h: usize,
    size: u32,
) ![]u8 {
    const upscaling = size > @min(src_w, src_h);
    return if (upscaling)
        app_icon.resampleNearest(allocator, px, src_w, src_h, size, size)
    else
        app_icon.resampleBox(allocator, px, src_w, src_h, size, size);
}

/// Write the ten iconset PNGs into `iconset_dir` (created if needed).
/// Pure Zig — no Apple tool involved, so it is unit-tested on every CI
/// host; only the `iconutil` step below is macOS-bound.
pub fn writeIconset(
    allocator: std.mem.Allocator,
    iconset_dir: []const u8,
    px: []const u8,
    src_w: usize,
    src_h: usize,
) !void {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, iconset_dir);

    for (iconset_entries) |entry| {
        const scaled = try scaleForEntry(allocator, px, src_w, src_h, entry.size);
        defer allocator.free(scaled);
        const png = try app_icon.encodePng(allocator, scaled, entry.size, entry.size);
        defer allocator.free(png);
        const out = try std.fs.path.join(allocator, &.{ iconset_dir, entry.name });
        defer allocator.free(out);
        try cwd.writeFile(io, .{ .sub_path = out, .data = png });
    }
}

/// `iconutil -c icns -o <icns_path> <iconset_dir>`. Spawned like the
/// CLI's other external tools (`util.runCmd` → `std.process.run`). A
/// missing binary is the ONE failure worth a tailored message: iconutil
/// ships with macOS itself, so its absence means Apple's Command Line
/// Tools were never installed.
pub fn buildIcns(allocator: std.mem.Allocator, iconset_dir: []const u8, icns_path: []const u8) !void {
    const argv = [_][]const u8{ "iconutil", "-c", "icns", "-o", icns_path, iconset_dir };
    const result = util.runCmd(allocator, &argv) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print(
                \\labelle bundle: `iconutil` not found — it ships with macOS / Apple's Command Line Tools.
                \\  fix: install Apple's Command Line Tools, then re-run `labelle bundle`
                \\
            , .{});
            return error.IconutilMissing;
        },
        else => {
            std.debug.print("labelle bundle: could not spawn iconutil: {s}\n", .{@errorName(err)});
            return err;
        },
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) {
            std.debug.print("labelle bundle: iconutil failed (exit {d}):\n{s}\n", .{ code, result.stderr });
            return error.IconutilFailed;
        },
        else => {
            std.debug.print("labelle bundle: iconutil terminated abnormally\n{s}\n", .{result.stderr});
            return error.IconutilFailed;
        },
    }
}

/// Where the `.app` goes. `--output` absolute → as given; relative →
/// anchored to the PROJECT dir (same rule as the export `--output`, so
/// `labelle bundle ../game --output dist` lands under the game, next to
/// where its build output already lives); none → the target dir's
/// `zig-out/bundle/desktop/`, the step output directory provider `bundle`
/// hooks receive as `output_dir` (`provider_hooks.stepOutputDir`), so the
/// core packager and every hook agree on where the artifact is. Caller
/// owns the slice.
///
/// Unlike the export command this never wipes the output dir itself — only
/// the one `<Title>.app` inside it — so no destructive-path guard is
/// needed.
pub fn resolveOutputDir(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    target_dir: []const u8,
    output: ?[]const u8,
) ![]u8 {
    if (output) |o| {
        if (std.fs.path.isAbsolute(o)) return allocator.dupe(u8, o);
        return std.fs.path.join(allocator, &.{ project_dir, o });
    }
    return std.fs.path.join(allocator, &.{ target_dir, "zig-out", "bundle", "desktop" });
}

/// `child` is `parent` itself or lies below it. A plain prefix test is not
/// enough: `assets-dist` starts with `assets` but is a sibling, so the
/// match must end at a path separator (or `parent` must already end in one,
/// e.g. a filesystem root).
pub fn pathIsWithin(child: []const u8, parent: []const u8) bool {
    if (!std.mem.startsWith(u8, child, parent)) return false;
    if (child.len == parent.len) return true;
    if (parent.len > 0 and std.fs.path.isSep(parent[parent.len - 1])) return true;
    return std.fs.path.isSep(child[parent.len]);
}

/// Refuse an output placement that would make the assets copy feed on
/// itself (Codex on #366). `--output assets/dist` puts `<Title>.app` INSIDE
/// `<project>/assets/`, so `stageAssets` would descend into the bundle it
/// is filling and fail with `AssetTreeTooDeep` — after `layoutBundle` had
/// already wiped the previous bundle. The inverse — the project's `assets/`
/// living under `<out>/<Title>.app` — would have that wipe delete the
/// project's assets. Both are compared as REAL paths (symlinks resolved;
/// `out_dir` exists by the time this runs, `assets/` may not — then there
/// is nothing to overlap) with the separator-aware `pathIsWithin`, and
/// the check runs BEFORE anything is deleted.
pub fn checkAssetsOverlap(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    out_dir: []const u8,
    dir_name: []const u8,
) !void {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    const assets = try std.fs.path.join(allocator, &.{ project_dir, assets_dir_name });
    defer allocator.free(assets);
    const assets_real = cwd.realPathFileAlloc(io, assets, allocator) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return,
        else => return err,
    };
    defer allocator.free(assets_real);
    const out_real = try cwd.realPathFileAlloc(io, out_dir, allocator);
    defer allocator.free(out_real);

    if (pathIsWithin(out_real, assets_real)) {
        std.debug.print("labelle bundle: --output '{s}' is inside the project's {s}/ — the bundle would copy itself into itself\n  choose a directory outside {s}/, e.g. --output ./dist\n", .{ out_dir, assets_dir_name, assets_dir_name });
        return error.OutputInsideAssets;
    }
    const bundle_real = try std.fs.path.join(allocator, &.{ out_real, dir_name });
    defer allocator.free(bundle_real);
    if (pathIsWithin(assets_real, bundle_real)) {
        std.debug.print("labelle bundle: the project's {s}/ lies inside '{s}', which the bundle step replaces — refusing\n", .{ assets_dir_name, bundle_real });
        return error.AssetsInsideBundle;
    }
}

/// Name of the real Mach-O beside the launcher: `<exe>-bin`. Caller owns.
pub fn binName(allocator: std.mem.Allocator, exe_name: []const u8) ![]u8 {
    return allocator.print("{s}{s}", .{ exe_name, bin_suffix });
}

/// Render the `Contents/MacOS/<exe>` launcher script (cli#364).
///
/// Why a script and not a chdir in the game: LaunchServices starts every
/// `.app` with cwd `/`, and the game resolves streamed video, saves and
/// snapshots relative to cwd (see the module doc). `labelle run` gives it
/// cwd = target dir where `assets/` is a symlink into the project; the
/// launcher gives it cwd = `Contents/Resources` where `assets/` was
/// staged. That reproduces the working layout with zero engine/assembler
/// changes and keeps `pgrep -f <exe>` working (the Mach-O is `<exe>-bin`).
/// When the engine grows an asset root the script becomes redundant.
///
/// It also (a) exports `LABELLE_DATA_DIR` = `~/Library/Application
/// Support/<bundle-id>` and creates it — an installed bundle is read-only
/// so saves must not land beside the assets; the game has to start
/// honouring it (flying-platform-labelle#773), this only makes the target
/// available — and (b) appends the Homebrew prefixes to `PATH`: apps get
/// the launchd default `/usr/bin:/bin:/usr/sbin:/sbin`, and the rendering
/// backend's desktop video path shells out to `ffmpeg`/`ffprobe` via `popen`, so a
/// Finder launch would otherwise fail to play video that a terminal
/// launch plays (ffmpeg is a system dependency, not shipped in the app).
///
/// `exe_name` is single-quoted so a name with spaces or shell specials
/// stays one word; `bundle_id` is `[A-Za-z0-9-.]` by construction
/// (`deriveBundleId`) but is quoted the same way. Caller owns the slice.
pub fn renderLauncher(allocator: std.mem.Allocator, exe_name: []const u8, bundle_id: []const u8, has_video_tools: bool) ![]u8 {
    const bin = try binName(allocator, exe_name);
    defer allocator.free(bin);
    const bin_q = try shellSingleQuote(allocator, bin);
    defer allocator.free(bin_q);
    const id_q = try shellSingleQuote(allocator, bundle_id);
    defer allocator.free(id_q);

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll(
        \\#!/bin/sh
        \\# Launcher generated by `labelle bundle` (labelle-cli#364) -- do not edit.
        \\#
        \\# LaunchServices (Finder, Dock, `open`) starts a .app with cwd "/", but the
        \\# game resolves some runtime files RELATIVE TO CWD -- streamed video under
        \\# assets/, saves/, snapshots/ -- exactly as `labelle run` does from the
        \\# generated target dir, where assets/ is a symlink into the project. This
        \\# script re-creates that layout: cwd = Contents/Resources (where `labelle
        \\# bundle` staged assets/), then exec the real Mach-O beside this script.
        \\# A future engine-side asset root (LABELLE_ASSET_ROOT-style) would let the
        \\# game resolve against the bundle itself and retire this script.
        \\here=$(cd "$(dirname "$0")" && pwd)
        \\
        \\# Writable per-user data. An installed bundle (/Applications) is read-only,
        \\# so saves/snapshots must NOT land next to the assets. The game does not
        \\# honour this yet (flying-platform-labelle#773) -- it is exported so it can.
        \\if [ -n "$HOME" ]; then
        \\
    );
    try w.print("    {s}=\"$HOME/Library/Application Support\"/{s}\n", .{ data_dir_env, id_q });
    try w.print("    mkdir -p \"${s}\" 2>/dev/null\n", .{data_dir_env});
    try w.print("    export {s}\n", .{data_dir_env});
    try w.writeAll(
        \\fi
        \\
        \\# LaunchServices hands apps a minimal PATH (/usr/bin:/bin:/usr/sbin:/sbin).
        \\# The backend's desktop video path shells out to ffmpeg/ffprobe, which Homebrew
        \\# installs under /opt/homebrew/bin or /usr/local/bin -- append them so a
        \\# Finder launch finds the same tools a terminal launch does.
        \\PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
        \\export PATH
        \\
        \\
    );
    if (has_video_tools) try w.writeAll(
        \\LABELLE_VIDEO_BIN_DIR="$here/../Helpers/labelle-video"
        \\export LABELLE_VIDEO_BIN_DIR
        \\# Older desktop backends still discover the executables on PATH.
        \\PATH="$LABELLE_VIDEO_BIN_DIR:$PATH"
        \\export PATH
        \\
    );
    try w.print("cd \"$here/../Resources\" && exec \"$here\"/{s} \"$@\"\n", .{bin_q});
    return aw.toOwnedSlice();
}

/// What `stageAssets` copied, for the summary line.
pub const StageReport = struct {
    files: usize = 0,
    bytes: u64 = 0,
};

/// Copy `<project_dir>/assets/` into `<bundle_dir>/Contents/Resources/assets/`
/// (cli#364). Returns null when the project has no `assets/` (a legal
/// project; nothing to stage). Every regular file is copied byte for byte
/// with its permissions; symlinks are FOLLOWED — a file link becomes a
/// real file, a directory link is descended — because a relative link
/// copied verbatim would dangle inside the bundle (the very failure this
/// fixes). A dangling source link is skipped with a warning; any other
/// stat failure propagates (see `resolveProbedKind`).
///
/// Two kinds of directory link are NOT followed, each skipped with a
/// warning that names the link (Codex on #366): one whose canonical
/// target lies in the bundle output — `assets/generated -> ../dist` with
/// `--output dist` would otherwise walk into the `.app` being filled and
/// die at the depth cap after the previous bundle was wiped — and one
/// that points at an ancestor of itself (`assets/loop -> .`), a cycle.
/// "Bundle output" is `<out>` itself, except when `<out>` is an ancestor
/// of `assets/` (`--output .`) where only `<out>/<Title>.app` is
/// off-limits — a link to a sibling of `assets/` is a real asset there.
/// `checkAssetsOverlap` stays the pre-flight for the two ROOTS; this is
/// the per-entry guard for what links can reach. As a last net every
/// directory's canonical path is checked against the bundle before
/// descending, whatever route led to it.
///
/// Everything is copied. The project has no manifest that separates
/// `@embedFile`d assets from runtime-streamed ones (the atlases here are
/// embedded twice over, on FP ~35 MB in total), and a wrongly skipped
/// file is a broken game while a redundant one is disk — correctness
/// beats size. A manifest-driven trim is a follow-up.
pub fn stageAssets(allocator: std.mem.Allocator, project_dir: []const u8, bundle_dir: []const u8) !?StageReport {
    return stageAssetsForBundle(allocator, project_dir, bundle_dir, bundle_dir, null);
}

fn stageAssetsForBundle(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    bundle_dir: []const u8,
    final_bundle: []const u8,
    staging_root: ?[]const u8,
) !?StageReport {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    const src = try std.fs.path.join(allocator, &.{ project_dir, assets_dir_name });
    defer allocator.free(src);
    if (!util.dirExists(src)) return null;
    const dst = try std.fs.path.join(allocator, &.{ bundle_dir, "Contents", "Resources", assets_dir_name });
    defer allocator.free(dst);

    // Canonical roots, computed once and threaded through the walk.
    const src_real = try cwd.realPathFileAlloc(io, src, allocator);
    defer allocator.free(src_real);
    const out_dir = std.fs.path.dirname(final_bundle) orelse ".";
    const out_real = try cwd.realPathFileAlloc(io, out_dir, allocator);
    defer allocator.free(out_real);
    const bundle_real = try std.fs.path.join(allocator, &.{ out_real, std.fs.path.basename(final_bundle) });
    defer allocator.free(bundle_real);

    const staging_real = if (staging_root) |root| try cwd.realPathFileAlloc(io, root, allocator) else null;
    defer if (staging_real) |root| allocator.free(root);

    // The previous app stays in place while we stage its replacement. Resolve
    // it too: assets may reach its target through a symlink even when that
    // target lives outside the lexical output path.
    const previous_real = if (staging_root != null)
        cwd.realPathFileAlloc(io, final_bundle, allocator) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => null,
            else => return err,
        }
    else
        null;
    defer if (previous_real) |root| allocator.free(root);

    const previous_root: ?[]const u8 = if (previous_real) |root| blk: {
        // Do not hide the source tree if the output points at one of its
        // ancestors. Likewise, a symlink directly into assets is replaced as
        // a link, not as a directory: its target is still a source asset.
        // Keep excluding real old bundles, even inside the assets tree.
        if (pathIsWithin(src_real, root)) break :blk null;
        if (pathIsWithin(root, src_real)) {
            const entry = try cwd.statFile(io, final_bundle, .{ .follow_symlinks = false });
            if (entry.kind == .sym_link) break :blk null;
        }
        break :blk root;
    } else null;

    var ctx = StageCtx{
        .allocator = allocator,
        .io = io,
        .cwd = cwd,
        .staging_root = staging_real,
        .previous_root = previous_root,
        .forbidden_root = if (pathIsWithin(src_real, out_real)) bundle_real else out_real,
    };
    try copyTreeFollowingLinks(&ctx, src, src_real, dst, 0);
    return ctx.report;
}

/// Per-walk state for `copyTreeFollowingLinks`, so the canonical roots are
/// resolved once rather than per entry.
const StageCtx = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cwd: std.Io.Dir,
    /// An in-progress replacement next to the final app.
    staging_root: ?[]const u8,
    /// Canonical target of the previous app, if it still exists.
    previous_root: ?[]const u8,
    /// Canonical root no reached directory may lie in: `<out>`, or
    /// `bundle_real` when `<out>` is an ancestor of `assets/` itself.
    forbidden_root: []const u8,
    /// Canonical paths of the directories on the ACTIVE recursion stack
    /// (pushed on entry, popped on exit). A followed link whose target is
    /// one of them, or an ancestor of one, is a cycle — this catches
    /// sibling ping-pong (`a/to-b -> ../b`, `b/to-a -> ../a`) that no
    /// "ancestor of the link's own dir" test can (Codex on #366). Depth
    /// is capped at `max_stage_depth`, so a fixed array suffices.
    stack: [max_stage_depth + 1][]const u8 = undefined,
    stack_len: usize = 0,
    report: StageReport = .{},

    fn active(self: *const StageCtx) []const []const u8 {
        return self.stack[0..self.stack_len];
    }
};

/// Entry kinds the directory listing cannot be trusted on: a symlink
/// (we copy what it points at) and `.unknown` (the filesystem gave no
/// type). Both go through a follow-`statFile` before dispatch.
pub fn needsStat(kind: std.Io.File.Kind) bool {
    return kind == .sym_link or kind == .unknown;
}

/// Classify the outcome of that follow-stat. `null` = the target does not
/// exist (a dangling link: skip it, nothing to copy). Every other error is
/// returned as-is: an unreadable or unmountable target is not "nothing to
/// copy", it is a bundle we cannot complete, and the caller's `errdefer`
/// must get to remove it. Kept separate from the I/O so the policy is
/// unit-testable with injected errors.
pub fn resolveProbedKind(probe: anyerror!std.Io.File.Kind) anyerror!?std.Io.File.Kind {
    const kind = probe catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return kind;
}

/// Why a directory reached through a link is not descended. Pure decision
/// over canonical paths so it is unit-testable without a filesystem.
pub const LinkVerdict = enum { follow, into_output, cycle };

/// `target_real` is the link's canonical target, `active` the canonical
/// directories currently being walked (innermost last). A target inside
/// the forbidden output root can never be a real asset (the bundle must
/// not contain itself); a target that IS one of the active directories,
/// or an ancestor of one, would re-enter a directory still being copied —
/// a cycle the walk would otherwise unroll until the depth cap. Each
/// cycle is cut at its first repeat: the link that closes it is skipped,
/// everything before it is copied once.
pub fn linkVerdict(target_real: []const u8, active: []const []const u8, forbidden_root: []const u8) LinkVerdict {
    if (pathIsWithin(target_real, forbidden_root)) return .into_output;
    for (active) |dir_real| {
        if (pathIsWithin(dir_real, target_real)) return .cycle;
    }
    return .follow;
}

/// `src_real` is the canonical path of `src`; a real (non-link) child
/// directory's canonical path is then just `src_real/<name>`, so only
/// links and `.unknown` entries pay for a `realPath`.
fn copyTreeFollowingLinks(
    ctx: *StageCtx,
    src: []const u8,
    src_real: []const u8,
    dst: []const u8,
    depth: u32,
) !void {
    if (depth > max_stage_depth) {
        std.debug.print("labelle bundle: assets/ nests deeper than {d} levels at '{s}' — symlink cycle?\n", .{ max_stage_depth, src });
        return error.AssetTreeTooDeep;
    }
    const allocator = ctx.allocator;
    const io = ctx.io;
    const cwd = ctx.cwd;
    try cwd.createDirPath(io, dst);
    ctx.stack[ctx.stack_len] = src_real;
    ctx.stack_len += 1;
    defer ctx.stack_len -= 1;

    var dir = try cwd.openDir(io, src, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const src_sub = try std.fs.path.join(allocator, &.{ src, entry.name });
        defer allocator.free(src_sub);
        const dst_sub = try std.fs.path.join(allocator, &.{ dst, entry.name });
        defer allocator.free(dst_sub);

        // A symlink is resolved to what it points at, and so is `.unknown`
        // (NFS/SMB/FUSE enumerations may report no type at all — dropping
        // those would silently ship a partial tree). `statFile` follows
        // links, so a MISSING target is the one skippable outcome; any
        // other failure (permissions, I/O) propagates so `createFromBuild`
        // tears the half-built bundle down (Codex/CodeRabbit on #366).
        const via_link = needsStat(entry.kind);
        const kind: std.Io.File.Kind = if (via_link) blk: {
            const probe: anyerror!std.Io.File.Kind = if (cwd.statFile(io, src_sub, .{})) |st| st.kind else |err| err;
            break :blk (try resolveProbedKind(probe)) orelse {
                std.debug.print("labelle bundle: skipping dangling symlink '{s}' in assets/\n", .{src_sub});
                continue;
            };
        } else entry.kind;

        switch (kind) {
            .directory => {
                // `realPathFileAlloc` hands back a `[:0]u8` whose allocation
                // is len+1; it must be freed under that type or the
                // allocator sees a size mismatch (see assembler.zig).
                const real_z: ?[:0]u8 = if (via_link) try cwd.realPathFileAlloc(io, src_sub, allocator) else null;
                defer if (real_z) |z| allocator.free(z);
                const joined: ?[]u8 = if (via_link) null else try std.fs.path.join(allocator, &.{ src_real, entry.name });
                defer if (joined) |j| allocator.free(j);
                const child_real: []const u8 = if (real_z) |z| z else joined.?;
                if (via_link) switch (linkVerdict(child_real, ctx.active(), ctx.forbidden_root)) {
                    .follow => {},
                    .into_output => {
                        std.debug.print("labelle bundle: skipping '{s}' -> '{s}': it resolves into the bundle output, which cannot be an asset\n", .{ src_sub, child_real });
                        continue;
                    },
                    .cycle => {
                        std.debug.print("labelle bundle: skipping '{s}' -> '{s}': symlink cycle (points back into a directory still being copied)\n", .{ src_sub, child_real });
                        continue;
                    },
                };
                // EVERY reached directory — not only followed links — is
                // checked against the forbidden root: a link to an ANCESTOR
                // of `<out>` (`assets/shared -> /srv/shared` with
                // `--output /srv/shared/dist`) is legitimately followed, and
                // ordinary descent then arrives at `dist/`, which must not be
                // staged either (Codex on #366). Cheap: real child dirs get
                // their canonical path by a lexical join.
                if (pathIsWithin(child_real, ctx.forbidden_root) or
                    (ctx.staging_root != null and pathIsWithin(child_real, ctx.staging_root.?)) or
                    (ctx.previous_root != null and pathIsWithin(child_real, ctx.previous_root.?)))
                {
                    std.debug.print("labelle bundle: skipping '{s}' ({s}): it lies in the bundle output, which cannot be an asset\n", .{ src_sub, child_real });
                    continue;
                }
                try copyTreeFollowingLinks(ctx, src_sub, child_real, dst_sub, depth + 1);
            },
            .file => {
                try cwd.copyFile(src_sub, cwd, dst_sub, io, .{});
                ctx.report.files += 1;
                const st = cwd.statFile(io, dst_sub, .{}) catch continue;
                ctx.report.bytes += st.size;
            },
            else => {},
        }
    }
}

/// Lay the bundle skeleton down at `<out_dir>/<dir_name>`: dirs, the
/// launcher, the exe copy, `Info.plist`, `PkgInfo`. Wipes any previous
/// bundle there first so a renamed exe or a removed icon can't leave
/// stale files behind. Filesystem-only (no Apple tools), so it is
/// unit-tested everywhere.
///
/// The wipe is the ONLY recursive delete `labelle bundle` performs under
/// a user-chosen directory, so it is guarded twice: `bundleDirName`
/// only ever produces a safe component, and this refuses
/// (`error.UnsafeBundleName`) any `dir_name` that is not a bare
/// `<x>.app` — a caller bug can then not turn into `rm -rf <out>/..`.
///
/// `MacOS/<exe_name>` receives `launcher` (mode 0755; the plist's
/// `CFBundleExecutable` names it) and the built exe lands beside it as
/// `MacOS/<exe_name>-bin` (cli#364). `copyFile` with default options
/// copies the source's permissions, so the exec bit survives without a
/// `chmod` spawn.
/// Returns the caller-owned bundle path.
pub fn layoutBundle(
    allocator: std.mem.Allocator,
    out_dir: []const u8,
    dir_name: []const u8,
    exe_src: []const u8,
    exe_name: []const u8,
    launcher: []const u8,
    plist: []const u8,
) ![]u8 {
    if (!isSafeBundleDirName(dir_name)) {
        std.debug.print("labelle bundle: refusing to replace '{s}' — not a plain <name>.app component\n", .{dir_name});
        return error.UnsafeBundleName;
    }
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();

    const bundle_dir = try std.fs.path.join(allocator, &.{ out_dir, dir_name });
    errdefer allocator.free(bundle_dir);
    cwd.deleteTree(io, bundle_dir) catch {};

    const macos_dir = try std.fs.path.join(allocator, &.{ bundle_dir, "Contents", "MacOS" });
    defer allocator.free(macos_dir);
    try cwd.createDirPath(io, macos_dir);
    const resources_dir = try std.fs.path.join(allocator, &.{ bundle_dir, "Contents", "Resources" });
    defer allocator.free(resources_dir);
    try cwd.createDirPath(io, resources_dir);

    const bin = try binName(allocator, exe_name);
    defer allocator.free(bin);
    const exe_dst = try std.fs.path.join(allocator, &.{ macos_dir, bin });
    defer allocator.free(exe_dst);
    try cwd.copyFile(exe_src, cwd, exe_dst, io, .{});

    // The launcher must be executable or LaunchServices reports the app
    // as damaged. Windows has no mode bits (and no `.fromMode`); the
    // bundle is never launched there, only laid out by tests.
    const launcher_dst = try std.fs.path.join(allocator, &.{ macos_dir, exe_name });
    defer allocator.free(launcher_dst);
    const launcher_flags: std.Io.Dir.CreateFileOptions = if (builtin.target.os.tag == .windows) .{} else .{ .permissions = .fromMode(0o755) };
    try cwd.writeFile(io, .{ .sub_path = launcher_dst, .data = launcher, .flags = launcher_flags });

    const plist_path = try std.fs.path.join(allocator, &.{ bundle_dir, "Contents", "Info.plist" });
    defer allocator.free(plist_path);
    try cwd.writeFile(io, .{ .sub_path = plist_path, .data = plist });

    // Type `APPL`, creator `????` (none). Modern macOS reads the plist
    // instead, but Finder still consults PkgInfo on some paths and every
    // app Apple's toolchain builds ships it — cheap insurance.
    const pkginfo_path = try std.fs.path.join(allocator, &.{ bundle_dir, "Contents", "PkgInfo" });
    defer allocator.free(pkginfo_path);
    try cwd.writeFile(io, .{ .sub_path = pkginfo_path, .data = "APPL????" });

    return bundle_dir;
}

/// Create a fresh, uniquely named `<cache-root>/tmp/AppIcon-<n>.iconset`
/// for `iconutil` to read (the suffix must be `.iconset` or iconutil
/// refuses it). Caller owns the returned path AND the directory: remove
/// it with `deleteTree` on every exit path.
///
/// It lives in CLI-owned storage (`~/.labelle/`, or `LABELLE_HOME` —
/// the same tree as the assembler/zig caches) and NOT under `<out>`:
/// `AppIcon.iconset` is the conventional name for a developer's own
/// source iconset and `--output` may be the project root, so a fixed
/// scratch path there would have deleted real assets (Codex on #362).
/// Uniqueness follows the `zig_toolchain` staging idiom — 0.16 has no
/// `std.crypto.random`, so a PRNG seeded from a stack address mixed with
/// the path; collisions between concurrent bundles are what the suffix
/// guards against, not adversaries.
pub fn makeScratchIconset(allocator: std.mem.Allocator) ![]u8 {
    const root = try asm_cache.getCacheRoot(allocator);
    defer allocator.free(root);
    const tmp_root = try std.fs.path.join(allocator, &.{ root, "tmp" });
    defer allocator.free(tmp_root);
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, tmp_root);

    var prng = std.Random.DefaultPrng.init(@intFromPtr(&tmp_root) ^ std.hash.Wyhash.hash(0, tmp_root));
    var attempt: u8 = 0;
    while (attempt < 8) : (attempt += 1) {
        const name = try allocator.print("{s}-{x}.iconset", .{ icon_file_key, prng.random().int(u64) });
        defer allocator.free(name);
        const path = try std.fs.path.join(allocator, &.{ tmp_root, name });
        errdefer allocator.free(path);
        // createDir (not createDirPath) so an existing dir is an error and
        // we never adopt — let alone later delete — someone else's tree.
        cwd.createDir(io, path, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {
                allocator.free(path);
                continue;
            },
            else => return err,
        };
        return path;
    }
    return error.ScratchDirCollision;
}

/// Per-invocation knobs of `createFromBuild`, all optional; the flags of
/// `labelle bundle` land here (`args.parseBundleArgs`).
pub const Overrides = struct {
    /// `--output <dir>` (cli#359): where `<Title>.app` lands. `null` = the
    /// target dir's `zig-out/bundle/desktop/`; a relative path anchors to
    /// the project dir — see `resolveOutputDir`.
    output: ?[]const u8 = null,
    /// `--build-number <n>` (cli#363): the `CFBundleVersion` to write,
    /// already validated by the parser. `null` defers to `.build_number`
    /// in project.labelle, then to the derived rule on `.version` — see
    /// `resolveBuildVersion`.
    build_number: ?[]const u8 = null,
    /// Directory with redistributable ffmpeg and ffprobe executables.
    video_tools: ?[]const u8 = null,
};

const video_executables = [_][]const u8{ "ffmpeg", "ffprobe" };

/// Check the spelling first, then compare directory identities if the output
/// already exists. A case-insensitive volume may resolve two spellings to
/// the same directory even when the canonical strings differ.
fn pathInsideOutput(source: []const u8, output: []const u8) !bool {
    if (pathIsWithin(source, output)) return true;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    const dest = cwd.statFile(io, output, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (dest.kind != .directory) return false;
    var ancestor: ?[]const u8 = source;
    while (ancestor) |path| : (ancestor = std.fs.path.dirname(path)) {
        const st = try cwd.statFile(io, path, .{});
        // inode alone is not globally unique across mounted filesystems.
        if (st.kind == .directory and st.inode == dest.inode and
            st.ctime.nanoseconds == dest.ctime.nanoseconds and st.mtime.nanoseconds == dest.mtime.nanoseconds)
            return true;
    }
    return false;
}

fn resolveVideoTools(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    input: []const u8,
    out_dir: []const u8,
    bundle_name: []const u8,
) ![:0]u8 {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    const source = try std.fs.path.resolve(allocator, &.{ project_dir, input });
    defer allocator.free(source);
    const real = try cwd.realPathFileAlloc(io, source, allocator);
    errdefer allocator.free(real);
    const out_real = try cwd.realPathFileAlloc(io, out_dir, allocator);
    defer allocator.free(out_real);
    const bundle_path = try std.fs.path.join(allocator, &.{ out_real, bundle_name });
    defer allocator.free(bundle_path);
    if (try pathInsideOutput(real, bundle_path)) return error.VideoToolsInsideBundle;

    var dir = try cwd.openDir(io, real, .{});
    defer dir.close(io);
    for (video_executables) |name| {
        const info = try dir.statFile(io, name, .{ .follow_symlinks = false });
        if (info.kind != .file or info.size == 0) return error.InvalidVideoExecutable;
        try dir.access(io, name, .{ .execute = true });
    }
    return real;
}

fn stageVideoTools(allocator: std.mem.Allocator, source: []const u8, bundle_dir: []const u8) !void {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var dir = try cwd.openDir(io, source, .{});
    defer dir.close(io);
    const destination = try std.fs.path.join(allocator, &.{ bundle_dir, "Contents", "Helpers", "labelle-video" });
    defer allocator.free(destination);
    try cwd.createDirPath(io, destination);
    var dest = try cwd.openDir(io, destination, .{});
    defer dest.close(io);
    for (video_executables) |name| try dir.copyFile(name, dest, name, io, .{});

    var notices = dir.openDir(io, "notices", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer notices.close(io);
    const resources = try std.fs.path.join(allocator, &.{ bundle_dir, "Contents", "Resources", "labelle-video-notices" });
    defer allocator.free(resources);
    try cwd.createDirPath(io, resources);
    var notice_dest = try cwd.openDir(io, resources, .{});
    defer notice_dest.close(io);
    var entries = notices.iterate();
    while (try entries.next(io)) |entry| {
        if ((try notices.statFile(io, entry.name, .{ .follow_symlinks = false })).kind != .file)
            return error.InvalidVideoNotice;
        try notices.copyFile(entry.name, notice_dest, entry.name, io, .{});
    }
}

/// Post-build entry point called from `pipeline.zig` once `zig build`
/// has produced the desktop exe. Returns the caller-owned `.app` path.
///
/// Order matters: the icon is resolved FIRST so a misconfigured
/// `.app_icon` fails before anything is written, and the `.icns` is
/// built before the plist so `CFBundleIconFile` is only emitted when
/// the file it names exists.
pub fn createFromBuild(
    allocator: std.mem.Allocator,
    project_dir: []const u8,
    target_dir: []const u8,
    cfg: project_config.ProjectConfig,
    overrides: Overrides,
) ![]u8 {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();

    // 0. Build number (cli#363, #547). Resolved before anything else so a
    //    bad value fails here, before anything is written. The parser
    //    already validated the flag, so this mostly guards the
    //    `.build_number` project field (and callers that bypass
    //    `parseBundleArgs`).
    const build_ver = try resolveBuildVersion(allocator, cfg.version, cfg.build_number, overrides.build_number);
    defer allocator.free(build_ver);

    // 1. Icon (may legitimately be absent — older assembler, no default).
    const maybe_img = try app_icon.load(allocator, project_dir, target_dir, cfg.app_icon, .{
        .label = "bundle icon",
        .recommended_px = iconset_max_px,
    });
    defer if (maybe_img) |img| img.free();
    if (maybe_img) |img| {
        if (img.width != img.height) {
            std.debug.print(
                "labelle bundle: app icon is {d}x{d} (not square) — macOS icons are square, it will be stretched to fit\n",
                .{ img.width, img.height },
            );
        }
    }

    // 2. Locate the exe the CURRENT build produced (see `resolveBuiltExe`
    //    for why this is not a plain existence probe).
    const exe = try resolveBuiltExe(allocator, target_dir, cfg.name);
    defer exe.deinit(allocator);
    const exe_name: []const u8 = exe.name;
    const exe_src: []const u8 = exe.path;

    // 3. Paths. Only `<out>/<Title>.app` is ever created or removed under
    //    the user's chosen directory — nothing else there is touched.
    const out_dir = try resolveOutputDir(allocator, project_dir, target_dir, overrides.output);
    defer allocator.free(out_dir);
    try cwd.createDirPath(io, out_dir);
    // Metadata hygiene (Codex on #362): the plist must be well-formed XML
    // and the label must agree with the file name. A title that is not
    // valid UTF-8 is treated as unusable — it falls back to `.name`, for
    // BOTH the bundle dir and the Dock label — while a `.name` that is
    // not valid UTF-8 has nowhere left to fall back to and is an error.
    const safe_title_opt = try sanitizePlistString(allocator, cfg.title);
    defer if (safe_title_opt) |t| allocator.free(t);
    const safe_title: []const u8 = safe_title_opt orelse "";
    const safe_name = (try sanitizePlistString(allocator, cfg.name)) orelse {
        std.debug.print("labelle bundle: project .name is not valid UTF-8 — cannot name the bundle\n", .{});
        return error.InvalidBundleMetadata;
    };
    defer allocator.free(safe_name);
    const dir_name = try bundleDirName(allocator, safe_title, safe_name);
    defer allocator.free(dir_name);
    // Before anything is wiped: the assets copy must not overlap the
    // bundle in either direction (cli#364 staging, Codex on #366).
    try checkAssetsOverlap(allocator, project_dir, out_dir, dir_name);
    const video_tools = if (overrides.video_tools) |source|
        resolveVideoTools(allocator, project_dir, source, out_dir, dir_name) catch |err| {
            std.debug.print("labelle bundle: invalid --video-tools directory '{s}': {s}\n", .{ source, @errorName(err) });
            return err;
        }
    else
        null;
    defer if (video_tools) |source| allocator.free(source);

    const final_bundle = try std.fs.path.join(allocator, &.{ out_dir, dir_name });
    errdefer allocator.free(final_bundle);
    const staging_root = try makeBundleStagingDir(allocator, out_dir);
    defer allocator.free(staging_root);
    var keep_backup = false;
    defer if (!keep_backup) cwd.deleteTree(io, staging_root) catch {};

    // 4. Skeleton + exe. The plist is rendered knowing whether an icon
    //    will land; the .icns itself is built right after.
    const bundle_id = try deriveBundleId(allocator, cfg.name);
    defer allocator.free(bundle_id);
    const display = displayName(safe_title, safe_name);
    const has_icon = maybe_img != null;
    const plist = try renderInfoPlist(allocator, .{
        .bundle_id = bundle_id,
        .name = display,
        .display_name = display,
        .executable = exe_name,
        .short_version = plistVersion(cfg.version),
        .build_version = build_ver,
        .icon_file = if (has_icon) icon_file_key else null,
    });
    defer allocator.free(plist);
    const launcher = try renderLauncher(allocator, exe_name, bundle_id, video_tools != null);
    defer allocator.free(launcher);
    const bundle_dir = try layoutBundle(allocator, staging_root, dir_name, exe_src, exe_name, launcher, plist);
    defer allocator.free(bundle_dir);
    if (video_tools) |source| try stageVideoTools(allocator, source, bundle_dir);

    // 4b. Runtime-read project files (cli#364): `assets/` → Resources/,
    //     the tree the launcher makes cwd. Read the project's, not the
    //     target dir's — there it is a symlink back into the project.
    if (try stageAssetsForBundle(allocator, project_dir, bundle_dir, final_bundle, staging_root)) |staged| {
        std.debug.print("labelle: staged {s}/ into Contents/Resources ({d} files, {d} KiB)\n", .{ assets_dir_name, staged.files, staged.bytes / 1024 });
    } else {
        std.debug.print("labelle: project has no {s}/ — nothing to stage into Contents/Resources\n", .{assets_dir_name});
    }

    // 5. Icon → iconset → icns. The iconset is scratch in CLI-owned temp
    //    storage (see `makeScratchIconset` for why not under `<out>`),
    //    removed once iconutil has consumed it, on success and on error.
    if (maybe_img) |img| {
        const iconset_dir = try makeScratchIconset(allocator);
        defer allocator.free(iconset_dir);
        defer cwd.deleteTree(io, iconset_dir) catch {};
        try writeIconset(allocator, iconset_dir, img.pixels, img.width, img.height);

        const icns_path = try std.fs.path.join(allocator, &.{ bundle_dir, "Contents", "Resources", icns_name });
        defer allocator.free(icns_path);
        try buildIcns(allocator, iconset_dir, icns_path);
    }

    try publishStagedBundle(allocator, bundle_dir, final_bundle, staging_root, &keep_backup);
    std.debug.print("labelle: bundle ready: {s}\n", .{final_bundle});
    return final_bundle;
}

/// Stage on the destination volume so publishing never needs a cross-device copy.
fn makeBundleStagingDir(allocator: std.mem.Allocator, out_dir: []const u8) ![]u8 {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var prng = std.Random.DefaultPrng.init(@intFromPtr(&out_dir) ^ std.hash.Wyhash.hash(0, out_dir));
    for (0..8) |_| {
        const name = try allocator.print(".labelle-bundle-{x}", .{prng.random().int(u64)});
        defer allocator.free(name);
        const path = try std.fs.path.join(allocator, &.{ out_dir, name });
        errdefer allocator.free(path);
        cwd.createDir(io, path, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {
                allocator.free(path);
                continue;
            },
            else => return err,
        };
        return path;
    }
    return error.BundleStagingCollision;
}

/// Do not touch a working app until the replacement is completely staged.
fn publishStagedBundle(
    allocator: std.mem.Allocator,
    staged: []const u8,
    final: []const u8,
    staging_root: []const u8,
    keep_backup: *bool,
) !void {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    const backup = try std.fs.path.join(allocator, &.{ staging_root, "previous" });
    defer allocator.free(backup);

    const had_previous = blk: {
        cwd.rename(final, cwd, backup, io) catch |err| switch (err) {
            error.FileNotFound => break :blk false,
            else => return err,
        };
        break :blk true;
    };
    cwd.renamePreserve(staged, cwd, final, io) catch |err| {
        if (had_previous) cwd.renamePreserve(backup, cwd, final, io) catch |restore_err| {
            keep_backup.* = true;
            std.debug.print("labelle: could not restore previous bundle: {s}; kept at '{s}'\n", .{ @errorName(restore_err), backup });
        };
        return err;
    };
}

// ── Tests ──────────────────────────────────────────────────────────
//
// CI runs these on ubuntu and windows too, so nothing here spawns
// `iconutil` or needs macOS: the plist, the id/name/version derivations,
// the iconset table, the scale-mode choice and the on-disk layout are
// all exercised with fixtures.

const testing = std.testing;

test "deriveBundleId follows com.labelle.<name> and swaps _ for - (Apple's alphabet)" {
    const a = testing.allocator;
    const fp = try deriveBundleId(a, "flying_platform");
    defer a.free(fp);
    try testing.expectEqualStrings("com.labelle.flying-platform", fp);

    const clean = try deriveBundleId(a, "my-game-2");
    defer a.free(clean);
    try testing.expectEqualStrings("com.labelle.my-game-2", clean);

    const spaced = try deriveBundleId(a, "My Game!");
    defer a.free(spaced);
    try testing.expectEqualStrings("com.labelle.My-Game", spaced);

    const empty = try deriveBundleId(a, "!!!");
    defer a.free(empty);
    try testing.expectEqualStrings("com.labelle.game", empty);
}

test "bundleDirName uses the title, sanitizes path separators, falls back to name" {
    const a = testing.allocator;
    const fp = try bundleDirName(a, "Flying Platform", "flying_platform");
    defer a.free(fp);
    try testing.expectEqualStrings("Flying Platform.app", fp);

    const slashed = try bundleDirName(a, "Rock/Roll: Live", "rr");
    defer a.free(slashed);
    try testing.expectEqualStrings("Rock-Roll- Live.app", slashed);

    const blank = try bundleDirName(a, "   ", "my_game");
    defer a.free(blank);
    try testing.expectEqualStrings("my_game.app", blank);

    const nothing = try bundleDirName(a, "", "");
    defer a.free(nothing);
    try testing.expectEqualStrings("game.app", nothing);
}

test "bundleDirName sanitizes the .name fallback exactly like the title (Codex on #362)" {
    const a = testing.allocator;
    // Empty title, traversal-shaped name: must NOT become `<out>/../Saved.app`.
    const traversal = try bundleDirName(a, "", "../Saved");
    defer a.free(traversal);
    try testing.expectEqualStrings("-Saved.app", traversal);
    try testing.expect(isSafeBundleDirName(traversal));

    const dots = try bundleDirName(a, " . ", "..");
    defer a.free(dots);
    try testing.expectEqualStrings("game.app", dots);

    const backslash = try bundleDirName(a, "", "a\\b");
    defer a.free(backslash);
    try testing.expectEqualStrings("a-b.app", backslash);

    // Every output — from title, from name, or the last resort — passes
    // the guard `layoutBundle` applies before its recursive delete.
    const from_title = try bundleDirName(a, "Rock/Roll: Live", "x");
    defer a.free(from_title);
    try testing.expect(isSafeBundleDirName(from_title));
}

test "isSafeBundleDirName accepts only a bare <name>.app component" {
    try testing.expect(isSafeBundleDirName("Flying Platform.app"));
    try testing.expect(isSafeBundleDirName("game.app"));
    try testing.expect(isSafeBundleDirName("-Saved.app"));
    try testing.expect(!isSafeBundleDirName("../Saved.app"));
    try testing.expect(!isSafeBundleDirName("..\\Saved.app"));
    try testing.expect(!isSafeBundleDirName("a/b.app"));
    try testing.expect(!isSafeBundleDirName("a:b.app"));
    try testing.expect(!isSafeBundleDirName(".hidden.app"));
    try testing.expect(!isSafeBundleDirName(".app"));
    try testing.expect(!isSafeBundleDirName("noext"));
    try testing.expect(!isSafeBundleDirName(""));
    try testing.expect(!isSafeBundleDirName("bad\nname.app"));
}

test "layoutBundle refuses to delete anything that is not <name>.app inside out_dir" {
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();

    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    // `<work>/out` is the output dir; `<work>/Saved.app` is an unrelated
    // sibling that a traversal-shaped name would have pointed the wipe at.
    const out = try std.fs.path.join(a, &.{ work, "out" });
    defer a.free(out);
    try cwd.createDirPath(io, out);
    const sibling = try std.fs.path.join(a, &.{ work, "Saved.app", "keep.txt" });
    defer a.free(sibling);
    const sibling_dir = std.fs.path.dirname(sibling).?;
    try cwd.createDirPath(io, sibling_dir);
    try cwd.writeFile(io, .{ .sub_path = sibling, .data = "precious" });
    const exe_src = try std.fs.path.join(a, &.{ work, "exe" });
    defer a.free(exe_src);
    try cwd.writeFile(io, .{ .sub_path = exe_src, .data = "bin" });

    try testing.expectError(error.UnsafeBundleName, layoutBundle(a, out, "../Saved.app", exe_src, "exe", "#!/bin/sh\n", "<plist/>"));
    try testing.expectError(error.UnsafeBundleName, layoutBundle(a, out, "Saved", exe_src, "exe", "#!/bin/sh\n", "<plist/>"));
    try testing.expectError(error.UnsafeBundleName, layoutBundle(a, out, ".app", exe_src, "exe", "#!/bin/sh\n", "<plist/>"));
    try testing.expect(util.fileExists(sibling));
}

test "makeScratchIconset lives under the CLI cache root, is unique, and ends in .iconset" {
    const a = testing.allocator;

    var root_dir = std.testing.tmpDir(.{});
    defer root_dir.cleanup();
    var root_buf: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, ".zig-cache/tmp/{s}", .{root_dir.sub_path});
    // Tests can't see env vars (empty environ under `zig build test`), so
    // pin the cache root the way the other cache modules' tests do.
    asm_cache.setCacheRootOverride(root);
    defer asm_cache.clearCacheRootOverride();

    const first = try makeScratchIconset(a);
    defer a.free(first);
    const second = try makeScratchIconset(a);
    defer a.free(second);

    const tmp_root = try std.fs.path.join(a, &.{ root, "tmp" });
    defer a.free(tmp_root);
    const tmp_prefix = try std.fs.path.join(a, &.{ tmp_root, icon_file_key ++ "-" });
    defer a.free(tmp_prefix);
    try testing.expect(std.mem.startsWith(u8, first, tmp_prefix));
    try testing.expect(std.mem.endsWith(u8, first, ".iconset"));
    try testing.expect(util.dirExists(first));
    try testing.expect(util.dirExists(second));
    try testing.expect(!std.mem.eql(u8, first, second));
}

test "createFromBuild touches nothing under <out> except <Title>.app (Codex on #362)" {
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try bundleFixture(a, work, "my_game");
    const target = try std.fs.path.join(a, &.{ work, "target" });
    defer a.free(target);

    // `<out>` already holds a developer's own source iconset (the fixed
    // scratch path used to deleteTree exactly this), an unrelated file, a
    // DIFFERENT app bundle, and a stale copy of ours with a stray file.
    const out = try std.fs.path.join(a, &.{ work, "dist" });
    defer a.free(out);
    const dev_iconset = try std.fs.path.join(a, &.{ out, iconset_dir_name, "icon_16x16.png" });
    defer a.free(dev_iconset);
    try cwd.createDirPath(io, std.fs.path.dirname(dev_iconset).?);
    try cwd.writeFile(io, .{ .sub_path = dev_iconset, .data = "dev's own" });
    const other_file = try std.fs.path.join(a, &.{ out, "notes.txt" });
    defer a.free(other_file);
    try cwd.writeFile(io, .{ .sub_path = other_file, .data = "keep" });
    const other_app = try std.fs.path.join(a, &.{ out, "Other.app", "Contents", "Info.plist" });
    defer a.free(other_app);
    try cwd.createDirPath(io, std.fs.path.dirname(other_app).?);
    try cwd.writeFile(io, .{ .sub_path = other_app, .data = "other" });
    const stale_stray = try std.fs.path.join(a, &.{ out, "My Game.app", "stray" });
    defer a.free(stale_stray);
    try cwd.createDirPath(io, std.fs.path.dirname(stale_stray).?);
    try cwd.writeFile(io, .{ .sub_path = stale_stray, .data = "stale" });

    const cfg = project_config.ProjectConfig{ .name = "my_game", .title = "My Game" };
    const bundle = try createFromBuild(a, work, target, cfg, .{ .output = "dist" });
    defer a.free(bundle);

    // Ours was replaced wholesale...
    try testing.expect(!util.fileExists(stale_stray));
    const exe = try std.fs.path.join(a, &.{ bundle, "Contents", "MacOS", "my_game" });
    defer a.free(exe);
    try testing.expect(util.fileExists(exe));
    // ...and everything else in <out> is exactly as it was.
    const dev_bytes = try cwd.readFileAlloc(io, dev_iconset, a, .unlimited);
    defer a.free(dev_bytes);
    try testing.expectEqualStrings("dev's own", dev_bytes);
    try testing.expect(util.fileExists(other_file));
    try testing.expect(util.fileExists(other_app));
}

test "plistVersion keeps up to three integer components and falls back to 1.0" {
    try testing.expectEqualStrings("0.1.0", plistVersion("0.1.0"));
    try testing.expectEqualStrings("1.2.3", plistVersion("1.2.3-beta"));
    try testing.expectEqualStrings("2.0.0", plistVersion("2.0.0+build.7"));
    try testing.expectEqualStrings("1.2.3", plistVersion("1.2.3-beta+5"));
    try testing.expectEqualStrings("1.2.3", plistVersion("1.2.3.4"));
    try testing.expectEqualStrings("2", plistVersion("2."));
    try testing.expectEqualStrings("1.0", plistVersion(""));
    try testing.expectEqualStrings("1.0", plistVersion("v2"));
    try testing.expectEqualStrings("1.0", plistVersion(".5"));
}

test "buildVersion shifts EVERY major by one: 0.9.0 → 1.9.0, 1.0.0 → 2.0.0 (cli#363)" {
    const a = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "0.1.0", "1.1.0" },
        .{ "0.0.7", "1.0.7" },
        .{ "0.9.0", "1.9.0" },
        .{ "1.0.0", "2.0.0" },
        .{ "2.3.4", "3.3.4" },
        .{ "9.0.0", "10.0.0" },
        .{ "19.2", "20.2" },
        .{ "99", "100" },
        .{ "0", "1" },
        .{ "00.2", "1.2" },
        // Prerelease / build metadata is stripped BEFORE the shift.
        .{ "1.2.3-beta", "2.2.3" },
        .{ "2.0.0+build.7", "3.0.0" },
        .{ "1.2.3-beta+5", "2.2.3" },
        .{ "1.2.3.4", "2.2.3" },
        // No usable version: the stand-in stays 1.0, below any real build.
        .{ "", "1.0" },
        .{ "v2", "1.0" },
        // Apple's 4/2/2 digit limits: clamp, never an invalid plist (Codex on #367).
        .{ "0.150.3", "1.99.3" },
        .{ "1.2.100", "2.2.99" },
        .{ "9999.0.0", "9999.0.0" },
        .{ "12345.1.2", "9999.1.2" },
        .{ "0.99.99", "1.99.99" },
        .{ "0.007.0", "1.007.0" },
    };
    for (cases) |c| {
        const got = try buildVersion(a, c[0]);
        defer a.free(got);
        try testing.expectEqualStrings(c[1], got);
    }
    // The marketing version is untouched: 0.1.0 stays 0.1.0 there.
    try testing.expectEqualStrings("0.1.0", plistVersion("0.1.0"));
    try testing.expectEqualStrings("1.0.0", plistVersion("1.0.0"));
}

test "buildVersion never goes DOWN along a release history that crosses 1.0 (the #363 regression)" {
    const a = testing.allocator;
    // The #362 rule produced 1.9.0 for 0.9.0 and then 1.0.0 for 1.0.0.
    const history = [_][]const u8{ "", "0.1.0", "0.9.0", "0.10.0", "1.0.0", "1.0.1", "1.10.0", "2.0.0", "10.0.0" };
    var prev: ?std.SemanticVersion = null;
    for (history) |v| {
        const got = try buildVersion(a, v);
        defer a.free(got);
        // `""` → `1.0` has two components; pad so SemanticVersion can order it.
        const padded = if (std.mem.count(u8, got, ".") == 1) try a.print("{s}.0", .{got}) else try a.dupe(u8, got);
        defer a.free(padded);
        const cur = try std.SemanticVersion.parse(padded);
        if (prev) |p| try testing.expect(p.order(cur) == .lt);
        prev = .{ .major = cur.major, .minor = cur.minor, .patch = cur.patch };
    }
}

test "validateBuildNumber accepts 1-3 integer components with a positive first one, rejects the rest" {
    for ([_][]const u8{ "1", "42", "1.2", "1.2.3", "10.0.0", "7.00.0", "007", "9999.99.99", "00042.007" }) |ok| {
        try validateBuildNumber(ok);
    }
    for ([_][]const u8{ "", "0", "00", "0.1", "0.0.0", "-1", "+1", "abc", "1a", "1.2.", ".1", "1..2", "1.2.3.4", " 7", "7 ", "1.2.3-beta" }) |bad| {
        try testing.expectError(error.InvalidBuildNumber, validateBuildNumber(bad));
    }
    // Apple's digit limits: 4 for the first component, 2 for the others.
    for ([_][]const u8{ "10000", "1.100", "1.2.100", "99999.1", "1.2.3456" }) |big| {
        try testing.expectError(error.BuildNumberTooLarge, validateBuildNumber(big));
    }
}

test "resolveBuildVersion: --build-number > .build_number > derived rule; a bad explicit value is an error, not a fall-through (cli#547)" {
    const a = testing.allocator;
    const cases = [_]struct { version: []const u8, project: ?[]const u8, flag: ?[]const u8, want: []const u8 }{
        .{ .version = "0.9.0", .project = null, .flag = "42", .want = "42" },
        .{ .version = "0.9.0", .project = null, .flag = "1.2.3", .want = "1.2.3" },
        .{ .version = "0.9.0", .project = null, .flag = null, .want = "1.9.0" },
        .{ .version = "1.0.0", .project = null, .flag = null, .want = "2.0.0" },
        // The project field beats the derived rule...
        .{ .version = "0.9.0", .project = "7", .flag = null, .want = "7" },
        .{ .version = "0.9.0", .project = "3.1.4", .flag = null, .want = "3.1.4" },
        // ...the flag beats the project field...
        .{ .version = "0.9.0", .project = "7", .flag = "42", .want = "42" },
        // ...and a valid flag wins even when the field is invalid (never read).
        .{ .version = "0.9.0", .project = "not-a-number", .flag = "42", .want = "42" },
        // `""` is unset, like `.app_icon`: the derived rule applies.
        .{ .version = "0.9.0", .project = "", .flag = null, .want = "1.9.0" },
    };
    for (cases) |c| {
        const got = try resolveBuildVersion(a, c.version, c.project, c.flag);
        defer a.free(got);
        try testing.expectEqualStrings(c.want, got);
    }
    // A bad explicit value is an error (that would otherwise upload the
    // wrong build number), with the size limit reported as its own error.
    try testing.expectError(error.InvalidBuildNumber, resolveBuildVersion(a, "0.9.0", null, "0"));
    try testing.expectError(error.InvalidBuildNumber, resolveBuildVersion(a, "0.9.0", null, "abc"));
    try testing.expectError(error.InvalidBuildNumber, resolveBuildVersion(a, "0.9.0", null, "1.2."));
    try testing.expectError(error.InvalidBuildNumber, resolveBuildVersion(a, "0.9.0", null, "-1"));
    try testing.expectError(error.BuildNumberTooLarge, resolveBuildVersion(a, "0.9.0", null, "10000"));
    try testing.expectError(error.BuildNumberTooLarge, resolveBuildVersion(a, "0.9.0", null, "1.100"));
    // Same checks for the project field: no fall-through to the derived rule.
    try testing.expectError(error.InvalidBuildNumber, resolveBuildVersion(a, "0.9.0", "0", null));
    try testing.expectError(error.InvalidBuildNumber, resolveBuildVersion(a, "0.9.0", "1..2", null));
    try testing.expectError(error.InvalidBuildNumber, resolveBuildVersion(a, "0.9.0", "1.2.3.4", null));
    try testing.expectError(error.InvalidBuildNumber, resolveBuildVersion(a, "0.9.0", " 42", null));
    try testing.expectError(error.BuildNumberTooLarge, resolveBuildVersion(a, "0.9.0", "10000", null));
    try testing.expectError(error.BuildNumberTooLarge, resolveBuildVersion(a, "0.9.0", "1.2.100", null));
}

test "checkExplicitBuildNumber: the value resolveBuildVersion would pin, validated up front (cli#547)" {
    try testing.expect((try checkExplicitBuildNumber(null, null)) == null);
    try testing.expect((try checkExplicitBuildNumber("", null)) == null);
    try testing.expectEqualStrings("7", (try checkExplicitBuildNumber("7", null)).?);
    try testing.expectEqualStrings("42", (try checkExplicitBuildNumber("7", "42")).?);
    // A valid flag shadows an invalid field, exactly as in resolveBuildVersion.
    try testing.expectEqualStrings("42", (try checkExplicitBuildNumber("1.x", "42")).?);
    try testing.expectError(error.InvalidBuildNumber, checkExplicitBuildNumber("1.x", null));
    try testing.expectError(error.BuildNumberTooLarge, checkExplicitBuildNumber("1.100", null));
}

test "sanitizePlistString drops XML-forbidden code points and rejects invalid UTF-8" {
    const a = testing.allocator;
    const ctrl = (try sanitizePlistString(a, "a\x01b\x7fc\td\n")).?;
    defer a.free(ctrl);
    // \x01 gone; DEL, TAB and LF are legal XML chars and stay.
    try testing.expectEqualStrings("ab\x7fc\td\n", ctrl);
    const nonchar = (try sanitizePlistString(a, "x\u{FFFE}y\u{FFFF}z\u{FFFD}")).?;
    defer a.free(nonchar);
    try testing.expectEqualStrings("xyz\u{FFFD}", nonchar);
    const unicode = (try sanitizePlistString(a, "Vol\u{E9} \u{1F600}")).?;
    defer a.free(unicode);
    try testing.expectEqualStrings("Vol\u{E9} \u{1F600}", unicode);
    try testing.expect((try sanitizePlistString(a, "Fl\xffying")) == null);
    try testing.expect((try sanitizePlistString(a, "\xc3")) == null); // truncated sequence
}

test "renderInfoPlist strips forbidden bytes from every field and rejects invalid UTF-8" {
    const a = testing.allocator;
    const plist = try renderInfoPlist(a, .{
        .bundle_id = "com.labelle.x",
        .name = "Bad\x01Title",
        .display_name = "Bad\x01Title",
        .executable = "x\x02",
        .short_version = "1.0",
        .build_version = "1.0",
    });
    defer a.free(plist);
    try testing.expect(std.mem.indexOf(u8, plist, "<string>BadTitle</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "<string>x</string>") != null);
    try testing.expect(std.mem.indexOfScalar(u8, plist, 0x01) == null);
    try testing.expect(std.mem.indexOfScalar(u8, plist, 0x02) == null);

    try testing.expectError(error.InvalidBundleMetadata, renderInfoPlist(a, .{
        .bundle_id = "com.labelle.x",
        .name = "Fl\xffying",
        .display_name = "Fl\xffying",
        .executable = "x",
        .short_version = "1.0",
        .build_version = "1.0",
    }));
}

test "displayName shares bundleDirName's usable-title rule" {
    try testing.expectEqualStrings("Flying Platform", displayName("Flying Platform", "flying_platform"));
    try testing.expectEqualStrings("Trim Me", displayName("  Trim Me. ", "x"));
    // Dots/whitespace-only title: NOT a blank Dock label — the project name.
    try testing.expectEqualStrings("my_game", displayName("...", "my_game"));
    try testing.expectEqualStrings("my_game", displayName(" \t ", "my_game"));
    try testing.expectEqualStrings("game", displayName("", ""));
}

test "shellSingleQuote yields one literal POSIX word" {
    const a = testing.allocator;
    const plain = try shellSingleQuote(a, "/tmp/My Game.app");
    defer a.free(plain);
    try testing.expectEqualStrings("'/tmp/My Game.app'", plain);
    const nasty = try shellSingleQuote(a, "it's $HOME `x` \"q\"");
    defer a.free(nasty);
    try testing.expectEqualStrings("'it'\\''s $HOME `x` \"q\"'", nasty);
    const empty = try shellSingleQuote(a, "");
    defer a.free(empty);
    try testing.expectEqualStrings("''", empty);
}

test "exeNameFromBuildZig reads the addExecutable name and ignores import names" {
    const generated =
        \\    const exe = b.addExecutable(.{
        \\        .name = "flying_platform",
        \\        .root_module = b.createModule(.{
        \\            .imports = &.{
        \\                .{ .name = "labelle-core", .module = core_mod },
        \\            },
        \\        }),
        \\    });
    ;
    try testing.expectEqualStrings("flying_platform", exeNameFromBuildZig(generated).?);
    // No executable at all (a lib-only / tests build.zig).
    try testing.expect(exeNameFromBuildZig("const lib = b.addLibrary(.{ .name = \"x\" });") == null);
    // `.root_module` first: the only `.name` in reach is an import's — refuse.
    const inverted =
        \\    const exe = b.addExecutable(.{
        \\        .root_module = b.createModule(.{ .imports = &.{ .{ .name = "labelle-core", .module = m } } }),
        \\        .name = "game",
        \\    });
    ;
    try testing.expect(exeNameFromBuildZig(inverted) == null);
    // A path is not a file name.
    try testing.expect(exeNameFromBuildZig("b.addExecutable(.{ .name = \"../x\", .root_module = m })") == null);
}

test "renderInfoPlist emits every required key and escapes XML specials" {
    const a = testing.allocator;
    const plist = try renderInfoPlist(a, .{
        .bundle_id = "com.labelle.rock-roll",
        .name = "Rock & Roll <Live>",
        .display_name = "Rock & Roll <Live>",
        .executable = "rock_roll",
        .short_version = "1.2.3-beta",
        .build_version = "1.2.3",
    });
    defer a.free(plist);

    try testing.expect(std.mem.startsWith(u8, plist, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"));
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleIdentifier</key>\n    <string>com.labelle.rock-roll</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleExecutable</key>\n    <string>rock_roll</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleIconFile</key>\n    <string>AppIcon</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundlePackageType</key>\n    <string>APPL</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleShortVersionString</key>\n    <string>1.2.3-beta</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleVersion</key>\n    <string>1.2.3</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>LSMinimumSystemVersion</key>\n    <string>" ++ min_system_version ++ "</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>NSHighResolutionCapable</key>\n    <true/>") != null);
    // Escaped title, in both name keys; raw specials must be gone.
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleName</key>\n    <string>Rock &amp; Roll &lt;Live&gt;</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleDisplayName</key>\n    <string>Rock &amp; Roll &lt;Live&gt;</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "Rock & Roll") == null);
    try testing.expect(std.mem.endsWith(u8, plist, "</dict>\n</plist>\n"));
}

test "renderInfoPlist omits CFBundleIconFile when there is no icon" {
    const a = testing.allocator;
    const plist = try renderInfoPlist(a, .{
        .bundle_id = "com.labelle.x",
        .name = "X",
        .display_name = "X",
        .executable = "x",
        .short_version = "0.1.0",
        .build_version = "0.1.0",
        .icon_file = null,
    });
    defer a.free(plist);
    try testing.expect(std.mem.indexOf(u8, plist, "CFBundleIconFile") == null);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleExecutable</key>") != null);
}

test "iconset table is the ten iconutil names with sizes that match them" {
    try testing.expectEqual(@as(usize, 10), iconset_entries.len);
    try testing.expectEqual(@as(u32, 1024), iconset_max_px);
    var prev: u32 = 0;
    for (iconset_entries) |e| {
        // `icon_<n>x<n>[@2x].png`, with size == n or 2n.
        try testing.expect(std.mem.startsWith(u8, e.name, "icon_"));
        try testing.expect(std.mem.endsWith(u8, e.name, ".png"));
        const body = e.name["icon_".len .. e.name.len - ".png".len];
        const is_2x = std.mem.endsWith(u8, body, "@2x");
        const dims = if (is_2x) body[0 .. body.len - "@2x".len] else body;
        const x = std.mem.indexOfScalar(u8, dims, 'x') orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(dims[0..x], dims[x + 1 ..]);
        const nominal = try std.fmt.parseInt(u32, dims[0..x], 10);
        try testing.expectEqual(if (is_2x) nominal * 2 else nominal, e.size);
        // Non-decreasing so "largest = last" holds for iconset_max_px.
        try testing.expect(e.size >= prev);
        prev = e.size;
    }
}

test "scaleForEntry box-filters when shrinking and point-samples when enlarging" {
    const a = testing.allocator;
    // 2x2 of distinct colours.
    const src = [_]u8{
        0,   0,   0,   255, 100, 100, 100, 255,
        200, 200, 200, 255, 255, 255, 255, 255,
    };
    // Shrink to 1: the mean (box), not a corner.
    const down = try scaleForEntry(a, &src, 2, 2, 1);
    defer a.free(down);
    try testing.expectEqual(@as(u8, 139), down[0]);
    // Enlarge to 4: exact source colours only (nearest), no blends.
    const up = try scaleForEntry(a, &src, 2, 2, 4);
    defer a.free(up);
    for (0..16) |i| {
        const v = up[i * 4];
        try testing.expect(v == 0 or v == 100 or v == 200 or v == 255);
    }
    // Top-left block is the top-left source pixel, verbatim.
    try testing.expectEqualSlices(u8, src[0..4], up[0..4]);
    try testing.expectEqualSlices(u8, src[0..4], up[(1 * 4 + 1) * 4 ..][0..4]);
    // Equal size is "not upscaling" → box path, which is the identity here.
    const same = try scaleForEntry(a, &src, 2, 2, 2);
    defer a.free(same);
    try testing.expectEqualSlices(u8, &src, same);
}

test "writeIconset emits all ten PNGs at their sizes, upscaling a small master" {
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();

    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    const iconset = try std.fs.path.join(a, &.{ work, iconset_dir_name });
    defer a.free(iconset);

    // 48px master: below every @2x entry from 64 up, so most entries take
    // the nearest path; 16/32 take the box path.
    const src = try app_icon.gradientRgba(a, 48, 48);
    defer a.free(src);
    try writeIconset(a, iconset, src, 48, 48);

    for (iconset_entries) |e| {
        const path = try std.fs.path.join(a, &.{ iconset, e.name });
        defer a.free(path);
        const bytes = try cwd.readFileAlloc(io, path, a, .unlimited);
        defer a.free(bytes);
        const img = try app_icon.decodePng(bytes);
        defer img.free();
        try testing.expectEqual(@as(usize, e.size), img.width);
        try testing.expectEqual(@as(usize, e.size), img.height);
    }
}

test "resolveOutputDir: absolute passes through, relative anchors to the project, default is target zig-out/bundle/desktop" {
    const a = testing.allocator;
    const abs_in = if (builtin.target.os.tag == .windows) "C:\\dist" else "/dist";
    const abs = try resolveOutputDir(a, "/proj", "/proj/.labelle/fixture_desktop", abs_in);
    defer a.free(abs);
    try testing.expectEqualStrings(abs_in, abs);

    const rel = try resolveOutputDir(a, "/proj", "/proj/.labelle/fixture_desktop", "dist");
    defer a.free(rel);
    const want_rel = try std.fs.path.join(a, &.{ "/proj", "dist" });
    defer a.free(want_rel);
    try testing.expectEqualStrings(want_rel, rel);

    const def = try resolveOutputDir(a, "/proj", "/proj/.labelle/fixture_desktop", null);
    defer a.free(def);
    const want_def = try std.fs.path.join(a, &.{ "/proj/.labelle/fixture_desktop", "zig-out", "bundle", "desktop" });
    defer a.free(want_def);
    try testing.expectEqualStrings(want_def, def);
}

test "layoutBundle writes Contents/{MacOS/<exe>,Info.plist,PkgInfo,Resources/} and replaces a stale bundle" {
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();

    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try cwd.createDirPath(io, work);

    const exe_src = try std.fs.path.join(a, &.{ work, "my_game" });
    defer a.free(exe_src);
    try cwd.writeFile(io, .{ .sub_path = exe_src, .data = "#!/bin/sh\necho hi\n" });

    const want_bundle = try std.fs.path.join(a, &.{ work, "My Game.app" });
    defer a.free(want_bundle);
    // A stale file from a "previous" bundle with a different exe name.
    const stale_dir = try std.fs.path.join(a, &.{ want_bundle, "Contents", "MacOS" });
    defer a.free(stale_dir);
    try cwd.createDirPath(io, stale_dir);
    const stale = try std.fs.path.join(a, &.{ stale_dir, "game" });
    defer a.free(stale);
    try cwd.writeFile(io, .{ .sub_path = stale, .data = "old" });

    const bundle = try layoutBundle(a, work, "My Game.app", exe_src, "my_game", "#!/bin/sh\nexec launcher\n", "<plist/>");
    defer a.free(bundle);
    try testing.expectEqualStrings(want_bundle, bundle);

    // `MacOS/<exe>` is the launcher; the built exe sits beside it as
    // `<exe>-bin` (cli#364).
    const launcher_dst = try std.fs.path.join(a, &.{ bundle, "Contents", "MacOS", "my_game" });
    defer a.free(launcher_dst);
    const launcher = try cwd.readFileAlloc(io, launcher_dst, a, .unlimited);
    defer a.free(launcher);
    try testing.expectEqualStrings("#!/bin/sh\nexec launcher\n", launcher);
    if (builtin.target.os.tag != .windows) {
        const st = try cwd.statFile(io, launcher_dst, .{});
        try testing.expect(st.permissions.toMode() & 0o111 == 0o111);
    }

    const exe_dst = try std.fs.path.join(a, &.{ bundle, "Contents", "MacOS", "my_game-bin" });
    defer a.free(exe_dst);
    const copied = try cwd.readFileAlloc(io, exe_dst, a, .unlimited);
    defer a.free(copied);
    try testing.expectEqualStrings("#!/bin/sh\necho hi\n", copied);

    const plist_path = try std.fs.path.join(a, &.{ bundle, "Contents", "Info.plist" });
    defer a.free(plist_path);
    const plist = try cwd.readFileAlloc(io, plist_path, a, .unlimited);
    defer a.free(plist);
    try testing.expectEqualStrings("<plist/>", plist);

    const pkginfo_path = try std.fs.path.join(a, &.{ bundle, "Contents", "PkgInfo" });
    defer a.free(pkginfo_path);
    const pkginfo = try cwd.readFileAlloc(io, pkginfo_path, a, .unlimited);
    defer a.free(pkginfo);
    try testing.expectEqualStrings("APPL????", pkginfo);

    const resources = try std.fs.path.join(a, &.{ bundle, "Contents", "Resources" });
    defer a.free(resources);
    try testing.expect(util.dirExists(resources));

    // The stale exe from the previous layout is gone.
    try testing.expect(!util.fileExists(stale));
}

/// A fixture project + target dir with a fake built exe at
/// `<target>/zig-out/bin/<exe>`. Returns the work root; caller deletes.
fn bundleFixture(a: std.mem.Allocator, work: []const u8, exe: []const u8) !void {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    cwd.deleteTree(io, work) catch {};
    const bin = try std.fs.path.join(a, &.{ work, "target", "zig-out", "bin" });
    defer a.free(bin);
    try cwd.createDirPath(io, bin);
    const exe_path = try std.fs.path.join(a, &.{ bin, exe });
    defer a.free(exe_path);
    try cwd.writeFile(io, .{ .sub_path = exe_path, .data = "ELF-ish" });
}

/// Set a file's mtime to an explicit instant so ordering in tests does
/// not depend on filesystem timestamp granularity.
fn setMtime(path: []const u8, nanoseconds: i96) !void {
    const io = config.globalIo();
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = nanoseconds } } });
}

/// Lay a small `assets/` tree under `<work>/assets`: a top-level file, a
/// nested one, and (POSIX only — Windows CI has no symlink privilege) a
/// file symlink plus a dangling one. Returns nothing; callers know the
/// names.
fn assetsFixture(a: std.mem.Allocator, work: []const u8) !void {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    const assets = try std.fs.path.join(a, &.{ work, "assets" });
    defer a.free(assets);
    const nested = try std.fs.path.join(a, &.{ assets, "video", "cut" });
    defer a.free(nested);
    try cwd.createDirPath(io, nested);
    const top = try std.fs.path.join(a, &.{ assets, "intro.mp4" });
    defer a.free(top);
    try cwd.writeFile(io, .{ .sub_path = top, .data = "\x00\x00\x00\x1cftypisom-intro" });
    const deep = try std.fs.path.join(a, &.{ nested, "outro.mp4" });
    defer a.free(deep);
    try cwd.writeFile(io, .{ .sub_path = deep, .data = "outro-bytes" });
    if (builtin.target.os.tag != .windows) {
        const link = try std.fs.path.join(a, &.{ assets, "alias.mp4" });
        defer a.free(link);
        try cwd.symLink(io, "intro.mp4", link, .{});
        const dangling = try std.fs.path.join(a, &.{ assets, "gone.mp4" });
        defer a.free(dangling);
        try cwd.symLink(io, "does-not-exist.mp4", dangling, .{});
    }
}

/// Count the entries of a directory (files, dirs and links alike).
fn countEntries(path: []const u8) !usize {
    const io = config.globalIo();
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(io)) |_| n += 1;
    return n;
}

test "renderLauncher: cd into Resources, export LABELLE_DATA_DIR, exec <exe>-bin (cli#364)" {
    const a = testing.allocator;
    const script = try renderLauncher(a, "my_game", "com.labelle.my-game", false);
    defer a.free(script);
    try testing.expectEqualStrings(
        \\#!/bin/sh
        \\# Launcher generated by `labelle bundle` (labelle-cli#364) -- do not edit.
        \\#
        \\# LaunchServices (Finder, Dock, `open`) starts a .app with cwd "/", but the
        \\# game resolves some runtime files RELATIVE TO CWD -- streamed video under
        \\# assets/, saves/, snapshots/ -- exactly as `labelle run` does from the
        \\# generated target dir, where assets/ is a symlink into the project. This
        \\# script re-creates that layout: cwd = Contents/Resources (where `labelle
        \\# bundle` staged assets/), then exec the real Mach-O beside this script.
        \\# A future engine-side asset root (LABELLE_ASSET_ROOT-style) would let the
        \\# game resolve against the bundle itself and retire this script.
        \\here=$(cd "$(dirname "$0")" && pwd)
        \\
        \\# Writable per-user data. An installed bundle (/Applications) is read-only,
        \\# so saves/snapshots must NOT land next to the assets. The game does not
        \\# honour this yet (flying-platform-labelle#773) -- it is exported so it can.
        \\if [ -n "$HOME" ]; then
        \\    LABELLE_DATA_DIR="$HOME/Library/Application Support"/'com.labelle.my-game'
        \\    mkdir -p "$LABELLE_DATA_DIR" 2>/dev/null
        \\    export LABELLE_DATA_DIR
        \\fi
        \\
        \\# LaunchServices hands apps a minimal PATH (/usr/bin:/bin:/usr/sbin:/sbin).
        \\# The backend's desktop video path shells out to ffmpeg/ffprobe, which Homebrew
        \\# installs under /opt/homebrew/bin or /usr/local/bin -- append them so a
        \\# Finder launch finds the same tools a terminal launch does.
        \\PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
        \\export PATH
        \\
        \\cd "$here/../Resources" && exec "$here"/'my_game-bin' "$@"
        \\
    , script);
}

test "desktop video tools are copied with their notices and selected by the launcher" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    var paths = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer paths.deinit();
    try bundleFixture(a, work, "my_game");
    try cwd.createDirPath(io, under(&paths, work, "/input tools/notices"));
    for (video_executables) |name| {
        const path = try std.fs.path.join(a, &.{ work, "input tools", name });
        defer a.free(path);
        try cwd.writeFile(io, .{ .sub_path = path, .data = "#!/bin/sh\nexit 0\n", .flags = .{ .permissions = .fromMode(0o755) } });
    }
    try cwd.writeFile(io, .{ .sub_path = under(&paths, work, "/input tools/notices/LICENSE"), .data = "license" });

    const cfg = project_config.ProjectConfig{ .name = "my_game", .title = "Game With Spaces" };
    const bundle = try createFromBuild(a, work, under(&paths, work, "/target"), cfg, .{
        .output = "dist",
        .video_tools = "input tools",
    });
    defer a.free(bundle);
    const launcher_path = try std.fs.path.join(a, &.{ bundle, "Contents", "MacOS", "my_game" });
    defer a.free(launcher_path);
    const launcher = try cwd.readFileAlloc(io, launcher_path, a, .unlimited);
    defer a.free(launcher);
    try testing.expect(std.mem.indexOf(u8, launcher, "LABELLE_VIDEO_BIN_DIR=\"$here/../Helpers/labelle-video\"") != null);
    for (video_executables) |name| {
        const path = try std.fs.path.join(a, &.{ bundle, "Contents", "Helpers", "labelle-video", name });
        defer a.free(path);
        try cwd.access(io, path, .{ .execute = true });
    }
    const notice_path = try std.fs.path.join(a, &.{ bundle, "Contents", "Resources", "labelle-video-notices", "LICENSE" });
    defer a.free(notice_path);
    try testing.expect(util.fileExists(notice_path));

    try testing.expectError(error.FileNotFound, createFromBuild(a, work, under(&paths, work, "/target"), cfg, .{
        .output = "dist",
        .video_tools = "missing",
    }));
    try testing.expect(util.fileExists(launcher_path));
}

test "failed publication restores the previous app" {
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    var paths = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer paths.deinit();
    try bundleFixture(a, work, "my_game");
    const final = under(&paths, work, "/Previous.app");
    try cwd.createDirPath(io, final);
    try cwd.writeFile(io, .{ .sub_path = under(&paths, work, "/Previous.app/old-release"), .data = "keep" });
    const staging = try makeBundleStagingDir(a, work);
    defer a.free(staging);
    var keep_backup = false;
    try testing.expectError(error.FileNotFound, publishStagedBundle(a, under(&paths, work, "/missing.app"), final, staging, &keep_backup));
    try testing.expect(!keep_backup);
    const contents = try cwd.readFileAlloc(io, under(&paths, work, "/Previous.app/old-release"), a, .limited(32));
    defer a.free(contents);
    try testing.expectEqualStrings("keep", contents);
}

test "video tools do not collide with a launcher named labelle-video" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    var paths = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer paths.deinit();
    try bundleFixture(a, work, "labelle-video");
    try makeVideoTestTools(under(&paths, work, "/tools"));

    const cfg = project_config.ProjectConfig{ .name = "labelle-video", .title = "Launch Test" };
    const bundle = try createFromBuild(a, work, under(&paths, work, "/target"), cfg, .{ .output = "dist", .video_tools = "tools" });
    defer a.free(bundle);
    try cwd.access(io, under(&paths, work, "/dist/Launch Test.app/Contents/MacOS/labelle-video"), .{ .execute = true });
    try cwd.access(io, under(&paths, work, "/dist/Launch Test.app/Contents/Helpers/labelle-video/ffprobe"), .{ .execute = true });
}

test "invalid video notices leave the previous bundle untouched" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    var paths = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer paths.deinit();
    try bundleFixture(a, work, "my_game");
    try makeVideoTestTools(under(&paths, work, "/tools"));
    try cwd.createDirPath(io, under(&paths, work, "/tools/notices/nested"));
    const cfg = project_config.ProjectConfig{ .name = "my_game", .title = "Preserve Test" };
    const previous = try createFromBuild(a, work, under(&paths, work, "/target"), cfg, .{ .output = "dist" });
    defer a.free(previous);
    const sentinel = under(&paths, work, "/dist/Preserve Test.app/old-release");
    try cwd.writeFile(io, .{ .sub_path = sentinel, .data = "keep" });
    try testing.expectError(error.InvalidVideoNotice, createFromBuild(a, work, under(&paths, work, "/target"), cfg, .{ .output = "dist", .video_tools = "tools" }));
    const contents = try cwd.readFileAlloc(io, sentinel, a, .limited(32));
    defer a.free(contents);
    try testing.expectEqualStrings("keep", contents);
}

test "video tools cannot come from an existing destination, including case aliases" {
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    var paths = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer paths.deinit();
    try bundleFixture(a, work, "my_game");
    const tools_path = under(&paths, work, "/dist/Existing.app/tools");
    try cwd.createDirPath(io, tools_path);
    const source = try cwd.realPathFileAlloc(io, tools_path, a);
    defer a.free(source);
    try testing.expect(try pathInsideOutput(source, under(&paths, work, "/dist/Existing.app")));
    try testing.expect(!try pathInsideOutput(source, under(&paths, work, "/dist/NotPresent.app")));
    if (util.dirExists(under(&paths, work, "/dist/existing.app")))
        try testing.expect(try pathInsideOutput(source, under(&paths, work, "/dist/existing.app")));
}

fn makeVideoTestTools(path: []const u8) !void {
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, path);
    for (video_executables) |tool| {
        const file = try std.fs.path.join(a, &.{ path, tool });
        defer a.free(file);
        try cwd.writeFile(io, .{ .sub_path = file, .data = "#!/bin/sh\nexit 0\n", .flags = .{ .permissions = .fromMode(0o755) } });
    }
}

test "renderLauncher single-quotes an exe name with spaces or a quote so it stays one word" {
    const a = testing.allocator;
    const spaced = try renderLauncher(a, "my game", "com.labelle.my-game", false);
    defer a.free(spaced);
    try testing.expect(std.mem.indexOf(u8, spaced, "exec \"$here\"/'my game-bin' \"$@\"") != null);

    const quoted = try renderLauncher(a, "it's", "com.labelle.its", false);
    defer a.free(quoted);
    // `'\''` is the POSIX way to embed a single quote in a single-quoted word.
    try testing.expect(std.mem.indexOf(u8, quoted, "exec \"$here\"/'it'\\''s-bin' \"$@\"") != null);
    // The bin name is derived through one helper so the script and the
    // file `layoutBundle` writes can never disagree.
    const bin = try binName(a, "it's");
    defer a.free(bin);
    try testing.expectEqualStrings("it's-bin", bin);
}

test "stageAssets copies assets/ into Contents/Resources byte for byte, following links, leaving none dangling" {
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try cwd.createDirPath(io, work);
    try assetsFixture(a, work);
    const bundle = try std.fs.path.join(a, &.{ work, "Fixture.app" });
    defer a.free(bundle);

    const report = (try stageAssets(a, work, bundle)) orelse return error.TestUnexpectedResult;
    const posix = builtin.target.os.tag != .windows;
    // intro + nested outro (+ the alias, dereferenced, on POSIX); the
    // dangling link is skipped, never reproduced.
    try testing.expectEqual(@as(usize, if (posix) 3 else 2), report.files);
    const intro_len: u64 = "\x00\x00\x00\x1cftypisom-intro".len;
    try testing.expectEqual(intro_len * (if (posix) 2 else 1) + "outro-bytes".len, report.bytes);

    const staged_root = try std.fs.path.join(a, &.{ bundle, "Contents", "Resources", "assets" });
    defer a.free(staged_root);
    const intro = try std.fs.path.join(a, &.{ staged_root, "intro.mp4" });
    defer a.free(intro);
    const intro_bytes = try cwd.readFileAlloc(io, intro, a, .unlimited);
    defer a.free(intro_bytes);
    try testing.expectEqualStrings("\x00\x00\x00\x1cftypisom-intro", intro_bytes);
    const outro = try std.fs.path.join(a, &.{ staged_root, "video", "cut", "outro.mp4" });
    defer a.free(outro);
    const outro_bytes = try cwd.readFileAlloc(io, outro, a, .unlimited);
    defer a.free(outro_bytes);
    try testing.expectEqualStrings("outro-bytes", outro_bytes);
    try testing.expectEqual(@as(usize, if (posix) 3 else 2), try countEntries(staged_root));

    if (posix) {
        // The alias is a REAL file in the bundle (a relative link would
        // resolve against the bundle and dangle) …
        const alias = try std.fs.path.join(a, &.{ staged_root, "alias.mp4" });
        defer a.free(alias);
        const alias_st = try cwd.statFile(io, alias, .{ .follow_symlinks = false });
        try testing.expectEqual(std.Io.File.Kind.file, alias_st.kind);
        const alias_bytes = try cwd.readFileAlloc(io, alias, a, .unlimited);
        defer a.free(alias_bytes);
        try testing.expectEqualStrings("\x00\x00\x00\x1cftypisom-intro", alias_bytes);
        // … and the dangling source link has no counterpart at all.
        const gone = try std.fs.path.join(a, &.{ staged_root, "gone.mp4" });
        defer a.free(gone);
        try testing.expectError(error.FileNotFound, cwd.statFile(io, gone, .{ .follow_symlinks = false }));
    }
}

test "stageAssets is a no-op (null) for a project without assets/" {
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try cwd.createDirPath(io, work);
    const bundle = try std.fs.path.join(a, &.{ work, "Fixture.app" });
    defer a.free(bundle);
    try testing.expect((try stageAssets(a, work, bundle)) == null);
    const resources_assets = try std.fs.path.join(a, &.{ bundle, "Contents", "Resources", "assets" });
    defer a.free(resources_assets);
    try testing.expect(!util.dirExists(resources_assets));
}

test "resolveProbedKind: only a missing target is a skippable dangling link; other stat errors propagate (#366)" {
    // `.sym_link` and `.unknown` both need the follow-stat; real kinds don't.
    try testing.expect(needsStat(.sym_link));
    try testing.expect(needsStat(.unknown));
    try testing.expect(!needsStat(.file));
    try testing.expect(!needsStat(.directory));

    // Dangling → null (skip). Anything else → the error, verbatim.
    try testing.expectEqual(@as(?std.Io.File.Kind, null), try resolveProbedKind(error.FileNotFound));
    try testing.expectError(error.AccessDenied, resolveProbedKind(error.AccessDenied));
    try testing.expectError(error.InputOutput, resolveProbedKind(error.InputOutput));
    try testing.expectError(error.NotDir, resolveProbedKind(error.NotDir));
    // A resolved `.unknown`/link dispatches on the REAL kind.
    try testing.expectEqual(@as(?std.Io.File.Kind, .directory), try resolveProbedKind(.directory));
    try testing.expectEqual(@as(?std.Io.File.Kind, .file), try resolveProbedKind(.file));
}

test "stageAssets fails (does not skip) on a symlink whose target is unreadable (#366)" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    // root ignores mode bits, so the probe would succeed and prove nothing.
    if (std.c.getuid() == 0) return error.SkipZigTest;
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try cwd.createDirPath(io, work);
    const locked = try std.fs.path.join(a, &.{ work, "assets", "locked" });
    defer a.free(locked);
    try cwd.createDirPath(io, locked);
    const inner = try std.fs.path.join(a, &.{ locked, "inner.txt" });
    defer a.free(inner);
    try cwd.writeFile(io, .{ .sub_path = inner, .data = "secret" });
    const link = try std.fs.path.join(a, &.{ work, "assets", "peek.txt" });
    defer a.free(link);
    try cwd.symLink(io, "locked/inner.txt", link, .{});
    // No search permission on the dir → stat through it is EACCES, not ENOENT.
    try cwd.setFilePermissions(io, locked, .fromMode(0), .{});
    defer {
        cwd.setFilePermissions(io, locked, .fromMode(0o755), .{}) catch {};
        cwd.deleteTree(io, work) catch {};
    }
    const bundle = try std.fs.path.join(a, &.{ work, "Fixture.app" });
    defer a.free(bundle);
    try testing.expectError(error.AccessDenied, stageAssets(a, work, bundle));
}

test "pathIsWithin matches only at a separator boundary" {
    try testing.expect(pathIsWithin("/p/assets", "/p/assets"));
    try testing.expect(pathIsWithin("/p/assets/dist", "/p/assets"));
    try testing.expect(pathIsWithin("/p/assets/dist", "/p/assets/"));
    try testing.expect(pathIsWithin("/p/assets", "/"));
    try testing.expect(!pathIsWithin("/p/assets-dist", "/p/assets"));
    try testing.expect(!pathIsWithin("/p/assets", "/p/assets/dist"));
    try testing.expect(!pathIsWithin("/p/asset", "/p/assets"));
}

test "createFromBuild refuses --output inside assets/ before deleting anything (#366)" {
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try bundleFixture(a, work, "my_game");
    try assetsFixture(a, work);
    const target = try std.fs.path.join(a, &.{ work, "target" });
    defer a.free(target);
    // A previous bundle already sits there — it must survive the refusal.
    const stale = try std.fs.path.join(a, &.{ work, "assets", "dist", "My Game.app", "Contents", "keep" });
    defer a.free(stale);
    try cwd.createDirPath(io, std.fs.path.dirname(stale).?);
    try cwd.writeFile(io, .{ .sub_path = stale, .data = "still here" });

    const cfg = project_config.ProjectConfig{ .name = "my_game", .title = "My Game" };
    const nested = try std.fs.path.join(a, &.{ "assets", "dist" });
    defer a.free(nested);
    try testing.expectError(error.OutputInsideAssets, createFromBuild(a, work, target, cfg, .{ .output = nested }));
    try testing.expect(util.fileExists(stale));
    // `assets/` itself as the output is the same refusal.
    try testing.expectError(error.OutputInsideAssets, createFromBuild(a, work, target, cfg, .{ .output = "assets" }));
    try testing.expect(util.fileExists(stale));
}

test "createFromBuild refuses a project whose assets/ lies under <out>/<Title>.app, allows a sibling `assets-dist` (#366)" {
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try bundleFixture(a, work, "my_game");
    const target = try std.fs.path.join(a, &.{ work, "target" });
    defer a.free(target);
    const cfg = project_config.ProjectConfig{ .name = "my_game", .title = "My Game" };

    // Project rooted INSIDE the would-be bundle: <work>/dist/My Game.app/proj,
    // `--output ../..` → <work>/dist → bundle = <work>/dist/My Game.app,
    // which contains the project's assets/. Wiping it would eat them.
    const proj = try std.fs.path.join(a, &.{ work, "dist", "My Game.app", "proj" });
    defer a.free(proj);
    try cwd.createDirPath(io, proj);
    try assetsFixture(a, proj);
    const up_two = try std.fs.path.join(a, &.{ "..", ".." });
    defer a.free(up_two);
    try testing.expectError(error.AssetsInsideBundle, createFromBuild(a, proj, target, cfg, .{ .output = up_two }));
    const src_intro = try std.fs.path.join(a, &.{ proj, "assets", "intro.mp4" });
    defer a.free(src_intro);
    try testing.expect(util.fileExists(src_intro));

    // The prefix test respects the separator: `assets-dist` is a sibling
    // of `assets`, not inside it — a legal output.
    try assetsFixture(a, work);
    const bundle = try createFromBuild(a, work, target, cfg, .{ .output = "assets-dist" });
    defer a.free(bundle);
    const staged = try std.fs.path.join(a, &.{ bundle, "Contents", "Resources", "assets", "intro.mp4" });
    defer a.free(staged);
    try testing.expect(util.fileExists(staged));
}

test "linkVerdict: into the output root → skip, back onto the active stack → cycle, elsewhere → follow (#366)" {
    const root_only = [_][]const u8{"/p/assets"};
    try testing.expectEqual(LinkVerdict.into_output, linkVerdict("/p/dist", &root_only, "/p/dist"));
    try testing.expectEqual(LinkVerdict.into_output, linkVerdict("/p/dist/My Game.app/Contents", &root_only, "/p/dist"));
    try testing.expectEqual(LinkVerdict.follow, linkVerdict("/p/dist-old", &root_only, "/p/dist"));
    try testing.expectEqual(LinkVerdict.follow, linkVerdict("/p/shared", &root_only, "/p/dist"));
    // Self and ancestor of the innermost dir are cycles …
    const nested = [_][]const u8{ "/p/assets", "/p/assets/a" };
    try testing.expectEqual(LinkVerdict.cycle, linkVerdict("/p/assets/a", &nested, "/p/dist"));
    try testing.expectEqual(LinkVerdict.cycle, linkVerdict("/p/assets", &nested, "/p/dist"));
    try testing.expectEqual(LinkVerdict.cycle, linkVerdict("/p", &nested, "/p/dist"));
    // … a sibling is not, until it is itself on the stack (the a/b ping-pong).
    try testing.expectEqual(LinkVerdict.follow, linkVerdict("/p/assets/b", &nested, "/p/dist"));
    const ping_pong = [_][]const u8{ "/p/assets", "/p/assets/a", "/p/assets/b" };
    try testing.expectEqual(LinkVerdict.cycle, linkVerdict("/p/assets/a", &ping_pong, "/p/dist"));
    try testing.expectEqual(LinkVerdict.cycle, linkVerdict("/p/assets/b", &ping_pong, "/p/dist"));
    try testing.expectEqual(LinkVerdict.follow, linkVerdict("/p/assets/c", &ping_pong, "/p/dist"));
}

test "stageAssets cuts a sibling-directory link cycle (a/to-b -> ../b, b/to-a -> ../a) instead of ping-ponging to the depth cap (#366)" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try cwd.createDirPath(io, work);
    try assetsFixture(a, work);
    const dir_a = try std.fs.path.join(a, &.{ work, "assets", "a" });
    defer a.free(dir_a);
    const dir_b = try std.fs.path.join(a, &.{ work, "assets", "b" });
    defer a.free(dir_b);
    try cwd.createDirPath(io, dir_a);
    try cwd.createDirPath(io, dir_b);
    const x = try std.fs.path.join(a, &.{ dir_a, "x.txt" });
    defer a.free(x);
    try cwd.writeFile(io, .{ .sub_path = x, .data = "x" });
    const y = try std.fs.path.join(a, &.{ dir_b, "y.txt" });
    defer a.free(y);
    try cwd.writeFile(io, .{ .sub_path = y, .data = "y" });
    const to_b = try std.fs.path.join(a, &.{ dir_a, "to-b" });
    defer a.free(to_b);
    try cwd.symLink(io, "../b", to_b, .{ .is_directory = true });
    const to_a = try std.fs.path.join(a, &.{ dir_b, "to-a" });
    defer a.free(to_a);
    try cwd.symLink(io, "../a", to_a, .{ .is_directory = true });
    const out = try std.fs.path.join(a, &.{ work, "dist" });
    defer a.free(out);
    try cwd.createDirPath(io, out);
    const bundle = try std.fs.path.join(a, &.{ out, "Fixture.app" });
    defer a.free(bundle);

    // Terminates (no AssetTreeTooDeep). Each cycle is cut at its first
    // repeat: `a/to-b` is a legitimate alias of `b` and is copied once
    // (a link into a sibling is indistinguishable from a real alias
    // until it closes the loop), and `to-a` INSIDE it — pointing back at
    // `a`, which is still on the stack — is where the cut lands. Same
    // for `b/to-a`. So: fixture files 3 + x + y + (y under a/to-b) +
    // (x under b/to-a) = 7, and no third level.
    const report = (try stageAssets(a, work, bundle)) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 7), report.files);
    const staged = try std.fs.path.join(a, &.{ bundle, "Contents", "Resources", "assets" });
    defer a.free(staged);
    const ax = try std.fs.path.join(a, &.{ staged, "a", "x.txt" });
    defer a.free(ax);
    try testing.expect(util.fileExists(ax));
    const by = try std.fs.path.join(a, &.{ staged, "b", "y.txt" });
    defer a.free(by);
    try testing.expect(util.fileExists(by));
    const alias_y = try std.fs.path.join(a, &.{ staged, "a", "to-b", "y.txt" });
    defer a.free(alias_y);
    try testing.expect(util.fileExists(alias_y));
    const cut_1 = try std.fs.path.join(a, &.{ staged, "a", "to-b", "to-a" });
    defer a.free(cut_1);
    try testing.expect(!util.dirExists(cut_1));
    const cut_2 = try std.fs.path.join(a, &.{ staged, "b", "to-a", "to-b" });
    defer a.free(cut_2);
    try testing.expect(!util.dirExists(cut_2));
}

test "stageAssets skips <out> reached by ordinary descent through a link to an ANCESTOR of <out> (#366)" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try bundleFixture(a, work, "my_game");
    try assetsFixture(a, work);
    const target = try std.fs.path.join(a, &.{ work, "target" });
    defer a.free(target);
    // shared/{data.txt, dist/My Game.app/Contents/stale}; assets/shared -> ../shared; --output shared/dist.
    const data = try std.fs.path.join(a, &.{ work, "shared", "data.txt" });
    defer a.free(data);
    try cwd.createDirPath(io, std.fs.path.dirname(data).?);
    try cwd.writeFile(io, .{ .sub_path = data, .data = "real asset" });
    const stale = try std.fs.path.join(a, &.{ work, "shared", "dist", "My Game.app", "Contents", "stale" });
    defer a.free(stale);
    try cwd.createDirPath(io, std.fs.path.dirname(stale).?);
    try cwd.writeFile(io, .{ .sub_path = stale, .data = "old" });
    const shared_link = try std.fs.path.join(a, &.{ work, "assets", "shared" });
    defer a.free(shared_link);
    try cwd.symLink(io, "../shared", shared_link, .{ .is_directory = true });

    const cfg = project_config.ProjectConfig{ .name = "my_game", .title = "My Game" };
    const out_rel = try std.fs.path.join(a, &.{ "shared", "dist" });
    defer a.free(out_rel);
    const bundle = try createFromBuild(a, work, target, cfg, .{ .output = out_rel });
    defer a.free(bundle);
    try testing.expect(!util.fileExists(stale));
    const staged_data = try std.fs.path.join(a, &.{ bundle, "Contents", "Resources", "assets", "shared", "data.txt" });
    defer a.free(staged_data);
    const bytes = try cwd.readFileAlloc(io, staged_data, a, .unlimited);
    defer a.free(bytes);
    try testing.expectEqualStrings("real asset", bytes);
    // `shared/dist` IS <out>: reached through the followed link by plain
    // descent, and still not staged.
    const staged_dist = try std.fs.path.join(a, &.{ bundle, "Contents", "Resources", "assets", "shared", "dist" });
    defer a.free(staged_dist);
    try testing.expect(!util.dirExists(staged_dist));
}

test "staging excludes an existing app reached via symlink, but keeps sibling assets" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    var paths = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer paths.deinit();
    try bundleFixture(a, work, "my_game");
    try cwd.createDirPath(io, under(&paths, work, "/releases/Old.app"));
    try cwd.writeFile(io, .{ .sub_path = under(&paths, work, "/releases/Old.app/previous-only"), .data = "old release" });
    try cwd.createDirPath(io, under(&paths, work, "/shared"));
    try cwd.writeFile(io, .{ .sub_path = under(&paths, work, "/shared/legitimate"), .data = "asset" });
    try cwd.createDirPath(io, under(&paths, work, "/assets"));
    try cwd.symLink(io, "releases/Old.app", under(&paths, work, "/Game.app"), .{ .is_directory = true });
    try cwd.symLink(io, "../Game.app", under(&paths, work, "/assets/previous"), .{ .is_directory = true });
    try cwd.symLink(io, "../shared", under(&paths, work, "/assets/shared"), .{ .is_directory = true });

    const cfg = project_config.ProjectConfig{ .name = "my_game", .title = "Game" };
    const bundle = try createFromBuild(a, work, under(&paths, work, "/target"), cfg, .{ .output = "." });
    defer a.free(bundle);
    try testing.expect(!util.dirExists(under(&paths, work, "/Game.app/Contents/Resources/assets/previous")));
    try testing.expect(util.fileExists(under(&paths, work, "/Game.app/Contents/Resources/assets/shared/legitimate")));
    try testing.expect(util.fileExists(under(&paths, work, "/releases/Old.app/previous-only")));
}

test "an app symlink into assets is replaced without dropping its target from the bundle" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    var paths = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer paths.deinit();
    try bundleFixture(a, work, "my_game");
    try cwd.createDirPath(io, under(&paths, work, "/assets/video"));
    try cwd.writeFile(io, .{ .sub_path = under(&paths, work, "/assets/video/intro.mp4"), .data = "intro asset" });
    try cwd.symLink(io, "assets/video", under(&paths, work, "/Game.app"), .{ .is_directory = true });

    const cfg = project_config.ProjectConfig{ .name = "my_game", .title = "Game" };
    const bundle = try createFromBuild(a, work, under(&paths, work, "/target"), cfg, .{ .output = "." });
    defer a.free(bundle);
    const app = try cwd.statFile(io, bundle, .{ .follow_symlinks = false });
    try testing.expectEqual(std.Io.File.Kind.directory, app.kind);
    const source = try cwd.readFileAlloc(io, under(&paths, work, "/assets/video/intro.mp4"), a, .unlimited);
    defer a.free(source);
    const staged = try cwd.readFileAlloc(io, under(&paths, work, "/Game.app/Contents/Resources/assets/video/intro.mp4"), a, .unlimited);
    defer a.free(staged);
    try testing.expectEqualStrings("intro asset", source);
    try testing.expectEqualStrings(source, staged);
}

test "createFromBuild skips a directory link that resolves into <out> and still replaces the stale bundle (#366)" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try bundleFixture(a, work, "my_game");
    try assetsFixture(a, work);
    const target = try std.fs.path.join(a, &.{ work, "target" });
    defer a.free(target);
    // <out> = <work>/dist already holds a previous bundle …
    const stale = try std.fs.path.join(a, &.{ work, "dist", "My Game.app", "Contents", "stale" });
    defer a.free(stale);
    try cwd.createDirPath(io, std.fs.path.dirname(stale).?);
    try cwd.writeFile(io, .{ .sub_path = stale, .data = "old" });
    // … and assets/generated points at it.
    const generated = try std.fs.path.join(a, &.{ work, "assets", "generated" });
    defer a.free(generated);
    try cwd.symLink(io, "../dist", generated, .{ .is_directory = true });

    const cfg = project_config.ProjectConfig{ .name = "my_game", .title = "My Game" };
    const bundle = try createFromBuild(a, work, target, cfg, .{ .output = "dist" });
    defer a.free(bundle);
    try testing.expect(!util.fileExists(stale));
    const staged_root = try std.fs.path.join(a, &.{ bundle, "Contents", "Resources", "assets" });
    defer a.free(staged_root);
    const staged_generated = try std.fs.path.join(a, &.{ staged_root, "generated" });
    defer a.free(staged_generated);
    try testing.expect(!util.dirExists(staged_generated));
    try testing.expect(!util.fileExists(staged_generated));
    const staged_intro = try std.fs.path.join(a, &.{ staged_root, "intro.mp4" });
    defer a.free(staged_intro);
    try testing.expect(util.fileExists(staged_intro));
    // intro, alias (dereferenced), video/ — the link contributed nothing.
    try testing.expectEqual(@as(usize, 3), try countEntries(staged_root));
}

test "stageAssets follows a directory link to a sibling outside <out>, also when <out> is the project root (#366)" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try bundleFixture(a, work, "my_game");
    try assetsFixture(a, work);
    const target = try std.fs.path.join(a, &.{ work, "target" });
    defer a.free(target);
    const extra = try std.fs.path.join(a, &.{ work, "shared", "extra.txt" });
    defer a.free(extra);
    try cwd.createDirPath(io, std.fs.path.dirname(extra).?);
    try cwd.writeFile(io, .{ .sub_path = extra, .data = "shared art" });
    const shared_link = try std.fs.path.join(a, &.{ work, "assets", "shared" });
    defer a.free(shared_link);
    try cwd.symLink(io, "../shared", shared_link, .{ .is_directory = true });
    const cfg = project_config.ProjectConfig{ .name = "my_game", .title = "My Game" };

    // `--output dist`: <out> is not an ancestor of assets/, the sibling is fine.
    {
        const bundle = try createFromBuild(a, work, target, cfg, .{ .output = "dist" });
        defer a.free(bundle);
        const got = try std.fs.path.join(a, &.{ bundle, "Contents", "Resources", "assets", "shared", "extra.txt" });
        defer a.free(got);
        const bytes = try cwd.readFileAlloc(io, got, a, .unlimited);
        defer a.free(bytes);
        try testing.expectEqualStrings("shared art", bytes);
    }
    // `--output .`: <out> IS an ancestor of assets/ — the whole project is
    // under it, so only the `.app` itself is off-limits and the sibling
    // link must still be followed (no over-refusal).
    {
        const bundle = try createFromBuild(a, work, target, cfg, .{ .output = "." });
        defer a.free(bundle);
        const got = try std.fs.path.join(a, &.{ bundle, "Contents", "Resources", "assets", "shared", "extra.txt" });
        defer a.free(got);
        try testing.expect(util.fileExists(got));
    }
}

test "stageAssets skips a symlink cycle inside assets/ with the link named, instead of hitting the depth cap (#366)" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try cwd.createDirPath(io, work);
    try assetsFixture(a, work);
    // assets/loop -> . and assets/video/up -> .. : both point at an ancestor.
    const loop = try std.fs.path.join(a, &.{ work, "assets", "loop" });
    defer a.free(loop);
    try cwd.symLink(io, ".", loop, .{ .is_directory = true });
    const up = try std.fs.path.join(a, &.{ work, "assets", "video", "up" });
    defer a.free(up);
    try cwd.symLink(io, "..", up, .{ .is_directory = true });
    const out = try std.fs.path.join(a, &.{ work, "dist" });
    defer a.free(out);
    try cwd.createDirPath(io, out);
    const bundle = try std.fs.path.join(a, &.{ out, "Fixture.app" });
    defer a.free(bundle);

    const report = (try stageAssets(a, work, bundle)) orelse return error.TestUnexpectedResult;
    // Exactly the fixture's files: intro, alias, video/cut/outro.
    try testing.expectEqual(@as(usize, 3), report.files);
    const staged_loop = try std.fs.path.join(a, &.{ bundle, "Contents", "Resources", "assets", "loop" });
    defer a.free(staged_loop);
    try testing.expect(!util.dirExists(staged_loop));
    const staged_up = try std.fs.path.join(a, &.{ bundle, "Contents", "Resources", "assets", "video", "up" });
    defer a.free(staged_up);
    try testing.expect(!util.dirExists(staged_up));
}

test "createFromBuild: CFBundleExecutable names the launcher, the launcher execs <exe>-bin, assets/ rides along (cli#364)" {
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try bundleFixture(a, work, "my_game");
    try assetsFixture(a, work);
    const target = try std.fs.path.join(a, &.{ work, "target" });
    defer a.free(target);
    const project_assets = try std.fs.path.join(a, &.{ work, "assets" });
    defer a.free(project_assets);
    const project_entries_before = try countEntries(work);
    const assets_entries_before = try countEntries(project_assets);

    const cfg = project_config.ProjectConfig{ .name = "my_game", .title = "My Game" };
    const bundle = try createFromBuild(a, work, target, cfg, .{ .output = "dist" });
    defer a.free(bundle);

    // Plist → launcher → Mach-O chain.
    const plist_path = try std.fs.path.join(a, &.{ bundle, "Contents", "Info.plist" });
    defer a.free(plist_path);
    const plist = try cwd.readFileAlloc(io, plist_path, a, .unlimited);
    defer a.free(plist);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleExecutable</key>\n    <string>my_game</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "my_game-bin") == null);

    const launcher_path = try std.fs.path.join(a, &.{ bundle, "Contents", "MacOS", "my_game" });
    defer a.free(launcher_path);
    const launcher = try cwd.readFileAlloc(io, launcher_path, a, .unlimited);
    defer a.free(launcher);
    try testing.expect(std.mem.startsWith(u8, launcher, "#!/bin/sh\n"));
    try testing.expect(std.mem.indexOf(u8, launcher, "cd \"$here/../Resources\" && exec \"$here\"/'my_game-bin' \"$@\"\n") != null);
    try testing.expect(std.mem.indexOf(u8, launcher, "LABELLE_DATA_DIR=\"$HOME/Library/Application Support\"/'com.labelle.my-game'") != null);

    const bin_path = try std.fs.path.join(a, &.{ bundle, "Contents", "MacOS", "my_game-bin" });
    defer a.free(bin_path);
    const bin = try cwd.readFileAlloc(io, bin_path, a, .unlimited);
    defer a.free(bin);
    try testing.expectEqualStrings("ELF-ish", bin);

    // Resources/assets mirrors the project's tree where the launcher's cwd lands.
    const staged_intro = try std.fs.path.join(a, &.{ bundle, "Contents", "Resources", "assets", "intro.mp4" });
    defer a.free(staged_intro);
    try testing.expect(util.fileExists(staged_intro));
    const staged_outro = try std.fs.path.join(a, &.{ bundle, "Contents", "Resources", "assets", "video", "cut", "outro.mp4" });
    defer a.free(staged_outro);
    try testing.expect(util.fileExists(staged_outro));

    // The project itself is untouched: same entries at its root and in
    // its assets/ (nothing was moved, hardlinked into, or written there).
    try testing.expectEqual(project_entries_before + 1, try countEntries(work)); // +1: the `dist` output dir we asked for
    try testing.expectEqual(assets_entries_before, try countEntries(project_assets));
    const src_intro = try std.fs.path.join(a, &.{ project_assets, "intro.mp4" });
    defer a.free(src_intro);
    const src_intro_bytes = try cwd.readFileAlloc(io, src_intro, a, .unlimited);
    defer a.free(src_intro_bytes);
    try testing.expectEqualStrings("\x00\x00\x00\x1cftypisom-intro", src_intro_bytes);
}

test "resolveBuiltExe prefers the exe the generated build.zig declares, even if a stale one is newer" {
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try bundleFixture(a, work, "my_game");
    const target = try std.fs.path.join(a, &.{ work, "target" });
    defer a.free(target);
    // A second, NEWER candidate that the current build.zig does not name.
    const legacy = try std.fs.path.join(a, &.{ target, "zig-out", "bin", "game" });
    defer a.free(legacy);
    try cwd.writeFile(io, .{ .sub_path = legacy, .data = "stale legacy" });
    const named = try std.fs.path.join(a, &.{ target, "zig-out", "bin", "my_game" });
    defer a.free(named);
    try setMtime(named, 1_000_000_000_000_000_000);
    try setMtime(legacy, 1_000_000_000_000_000_000 + 100 * std.time.ns_per_s);
    const build_zig = try std.fs.path.join(a, &.{ target, "build.zig" });
    defer a.free(build_zig);
    try cwd.writeFile(io, .{ .sub_path = build_zig, .data = "const exe = b.addExecutable(.{ .name = \"my_game\", .root_module = m });" });

    const exe = try resolveBuiltExe(a, target, "my_game");
    defer exe.deinit(a);
    try testing.expectEqualStrings("my_game", exe.name);
    try testing.expectEqualStrings(named, exe.path);
}

test "resolveBuiltExe falls back to the most recently modified candidate (Codex on #362)" {
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try bundleFixture(a, work, "my_game");
    const target = try std.fs.path.join(a, &.{ work, "target" });
    defer a.free(target);
    const legacy = try std.fs.path.join(a, &.{ target, "zig-out", "bin", "game" });
    defer a.free(legacy);
    try cwd.writeFile(io, .{ .sub_path = legacy, .data = "fresh legacy build" });
    const named = try std.fs.path.join(a, &.{ target, "zig-out", "bin", "my_game" });
    defer a.free(named);
    // The legacy-assembler scenario: `my_game` is a leftover from an earlier
    // build, `game` is what the build that just ran wrote. No build.zig to
    // consult (or one naming a binary that isn't there) → newest wins.
    try setMtime(named, 1_000_000_000_000_000_000);
    try setMtime(legacy, 1_000_000_000_000_000_000 + 100 * std.time.ns_per_s);

    const exe = try resolveBuiltExe(a, target, "my_game");
    defer exe.deinit(a);
    try testing.expectEqualStrings("game", exe.name);

    // build.zig names something the build never produced → same fallback.
    const build_zig = try std.fs.path.join(a, &.{ target, "build.zig" });
    defer a.free(build_zig);
    try cwd.writeFile(io, .{ .sub_path = build_zig, .data = "b.addExecutable(.{ .name = \"renamed\", .root_module = m })" });
    const exe2 = try resolveBuiltExe(a, target, "my_game");
    defer exe2.deinit(a);
    try testing.expectEqualStrings("game", exe2.name);

    // And the reverse ordering picks the sanitized name.
    try setMtime(named, 1_000_000_000_000_000_000 + 200 * std.time.ns_per_s);
    cwd.deleteFile(io, build_zig) catch {};
    const exe3 = try resolveBuiltExe(a, target, "my_game");
    defer exe3.deinit(a);
    try testing.expectEqualStrings("my_game", exe3.name);
}

test "resolveBuiltExe errors when no candidate exists" {
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try cwd.createDirPath(io, work);
    try testing.expectError(error.BinaryNotFound, resolveBuiltExe(a, work, "my_game"));
}

test "createFromBuild fails loudly on a missing custom icon before writing anything" {
    const a = testing.allocator;
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try bundleFixture(a, work, "my_game");
    const target = try std.fs.path.join(a, &.{ work, "target" });
    defer a.free(target);

    const cfg = project_config.ProjectConfig{ .name = "my_game", .title = "My Game", .app_icon = "art/nope.png" };
    try testing.expectError(error.AppIconNotFound, createFromBuild(a, work, target, cfg, .{}));

    // Precedence: the custom path is fatal even though nothing else is
    // wrong — and no half-written bundle is left behind.
    const bundle = try std.fs.path.join(a, &.{ target, "zig-out", "bundle", "desktop", "My Game.app" });
    defer a.free(bundle);
    try testing.expect(!util.dirExists(bundle));
}

test "createFromBuild without any icon still produces a launchable bundle whose plist has no icon key" {
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try bundleFixture(a, work, "my_game");
    const target = try std.fs.path.join(a, &.{ work, "target" });
    defer a.free(target);

    // No `.app_icon`, and the fixture target has no default_icon.png —
    // the "older assembler" case: degrade, don't fail. No iconutil spawn
    // happens on this path, which is what lets it run on Linux/Windows CI.
    const cfg = project_config.ProjectConfig{ .name = "my_game", .title = "My Game", .version = "2.0.1" };
    const bundle = try createFromBuild(a, work, target, cfg, .{ .output = "dist" });
    defer a.free(bundle);

    const want = try std.fs.path.join(a, &.{ work, "dist", "My Game.app" });
    defer a.free(want);
    try testing.expectEqualStrings(want, bundle);

    const exe = try std.fs.path.join(a, &.{ bundle, "Contents", "MacOS", "my_game" });
    defer a.free(exe);
    try testing.expect(util.fileExists(exe));

    const plist_path = try std.fs.path.join(a, &.{ bundle, "Contents", "Info.plist" });
    defer a.free(plist_path);
    const plist = try cwd.readFileAlloc(io, plist_path, a, .unlimited);
    defer a.free(plist);
    try testing.expect(std.mem.indexOf(u8, plist, "CFBundleIconFile") == null);
    try testing.expect(std.mem.indexOf(u8, plist, "<string>com.labelle.my-game</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "<string>My Game</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "<string>2.0.1</string>") != null);

    const icns = try std.fs.path.join(a, &.{ bundle, "Contents", "Resources", icns_name });
    defer a.free(icns);
    try testing.expect(!util.fileExists(icns));
}

test "createFromBuild gives a dots-only title the project name as its Dock label and normalizes the version" {
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try bundleFixture(a, work, "my_game");
    const target = try std.fs.path.join(a, &.{ work, "target" });
    defer a.free(target);

    const cfg = project_config.ProjectConfig{ .name = "my_game", .title = "...", .version = "1.2.3-beta" };
    const bundle = try createFromBuild(a, work, target, cfg, .{});
    defer a.free(bundle);
    try testing.expect(std.mem.endsWith(u8, bundle, "my_game.app"));

    const plist_path = try std.fs.path.join(a, &.{ bundle, "Contents", "Info.plist" });
    defer a.free(plist_path);
    const plist = try cwd.readFileAlloc(io, plist_path, a, .unlimited);
    defer a.free(plist);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleDisplayName</key>\n    <string>my_game</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleName</key>\n    <string>my_game</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleShortVersionString</key>\n    <string>1.2.3</string>") != null);
    // Build number = marketing with the major shifted by one (cli#363).
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleVersion</key>\n    <string>2.2.3</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "beta") == null);
    try testing.expect(std.mem.indexOf(u8, plist, "<string>...</string>") == null);
}

/// Run `createFromBuild` on a fresh fixture and return the rendered plist.
fn plistFor(a: std.mem.Allocator, work: []const u8, cfg: project_config.ProjectConfig, overrides: Overrides, bundle_out: *[]u8) ![]u8 {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    try bundleFixture(a, work, "my_game");
    const target = try std.fs.path.join(a, &.{ work, "target" });
    defer a.free(target);
    const bundle = try createFromBuild(a, work, target, cfg, overrides);
    errdefer a.free(bundle);
    const plist_path = try std.fs.path.join(a, &.{ bundle, "Contents", "Info.plist" });
    defer a.free(plist_path);
    bundle_out.* = bundle;
    return cwd.readFileAlloc(io, plist_path, a, .unlimited);
}

test "createFromBuild: a control byte in the title is dropped from the plist and the file name" {
    const a = testing.allocator;
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    var bundle: []u8 = undefined;
    const plist = try plistFor(a, work, .{ .name = "my_game", .title = "My\x01 Game" }, .{}, &bundle);
    defer a.free(plist);
    defer a.free(bundle);
    try testing.expect(std.mem.endsWith(u8, bundle, "My Game.app"));
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleDisplayName</key>\n    <string>My Game</string>") != null);
    try testing.expect(std.mem.indexOfScalar(u8, plist, 0x01) == null);
}

test "createFromBuild: an invalid-UTF-8 title falls back to the project name for label AND file name" {
    const a = testing.allocator;
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    var bundle: []u8 = undefined;
    const plist = try plistFor(a, work, .{ .name = "my_game", .title = "Fl\xffying" }, .{}, &bundle);
    defer a.free(plist);
    defer a.free(bundle);
    try testing.expect(std.mem.endsWith(u8, bundle, "my_game.app"));
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleDisplayName</key>\n    <string>my_game</string>") != null);
    try testing.expect(std.mem.indexOfScalar(u8, plist, 0xff) == null);
}

test "createFromBuild: an invalid-UTF-8 project name is a hard error" {
    const a = testing.allocator;
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try bundleFixture(a, work, "my_game");
    const target = try std.fs.path.join(a, &.{ work, "target" });
    defer a.free(target);
    // The exe fixture is `my_game`; sanitizeExeName drops the bad byte so
    // the probe still finds it — the metadata check must fail FIRST.
    try testing.expectError(error.InvalidBundleMetadata, createFromBuild(a, work, target, .{ .name = "my_game\xff", .title = "" }, .{}));
}

test "createFromBuild writes a positive CFBundleVersion for a 0.x project" {
    const a = testing.allocator;
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    var bundle: []u8 = undefined;
    // `.version` left at the ProjectConfig default, 0.1.0 — flying-platform's case.
    const plist = try plistFor(a, work, .{ .name = "my_game", .title = "My Game" }, .{}, &bundle);
    defer a.free(plist);
    defer a.free(bundle);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleShortVersionString</key>\n    <string>0.1.0</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleVersion</key>\n    <string>1.1.0</string>") != null);
}

test "createFromBuild: 1.0.0 gets CFBundleVersion 2.0.0, above every 0.x build (cli#363)" {
    const a = testing.allocator;
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    var bundle: []u8 = undefined;
    const plist = try plistFor(a, work, .{ .name = "my_game", .title = "My Game", .version = "1.0.0" }, .{}, &bundle);
    defer a.free(plist);
    defer a.free(bundle);
    // Marketing version untouched; build number shifted, so the upload
    // after a 0.9.0 (1.9.0) release is 2.0.0 — higher, as the store demands.
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleShortVersionString</key>\n    <string>1.0.0</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleVersion</key>\n    <string>2.0.0</string>") != null);
}

test "createFromBuild: --build-number beats the derived rule (cli#363)" {
    const a = testing.allocator;
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    var bundle: []u8 = undefined;
    const plist = try plistFor(a, work, .{ .name = "my_game", .title = "My Game", .version = "0.9.0" }, .{ .build_number = "42" }, &bundle);
    defer a.free(plist);
    defer a.free(bundle);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleShortVersionString</key>\n    <string>0.9.0</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleVersion</key>\n    <string>42</string>") != null);
}

test "createFromBuild: .build_number in project.labelle beats the derived rule, --build-number beats it (cli#547)" {
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    const cfg = project_config.ProjectConfig{ .name = "my_game", .title = "My Game", .version = "0.9.0", .build_number = "7" };
    {
        var bundle: []u8 = undefined;
        const plist = try plistFor(a, work, cfg, .{}, &bundle);
        defer a.free(plist);
        defer a.free(bundle);
        try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleShortVersionString</key>\n    <string>0.9.0</string>") != null);
        try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleVersion</key>\n    <string>7</string>") != null);
    }
    cwd.deleteTree(io, work) catch {};
    {
        var bundle: []u8 = undefined;
        const plist = try plistFor(a, work, cfg, .{ .build_number = "42" }, &bundle);
        defer a.free(plist);
        defer a.free(bundle);
        try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleVersion</key>\n    <string>42</string>") != null);
    }
}

test "createFromBuild: a .version past Apple's digit limits is clamped, not written invalid (cli#363)" {
    const a = testing.allocator;
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    var bundle: []u8 = undefined;
    const plist = try plistFor(a, work, .{ .name = "my_game", .title = "My Game", .version = "0.150.3" }, .{}, &bundle);
    defer a.free(plist);
    defer a.free(bundle);
    // The marketing version is written as-is; only the build number is clamped.
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleShortVersionString</key>\n    <string>0.150.3</string>") != null);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleVersion</key>\n    <string>1.99.3</string>") != null);
}

test "createFromBuild re-checks a --build-number that bypassed the parser and a bad .build_number, before writing anything (cli#363, #547)" {
    const a = testing.allocator;
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try bundleFixture(a, work, "my_game");
    const target = try std.fs.path.join(a, &.{ work, "target" });
    defer a.free(target);

    const cfg = project_config.ProjectConfig{ .name = "my_game", .title = "My Game" };
    try testing.expectError(error.InvalidBuildNumber, createFromBuild(a, work, target, cfg, .{ .build_number = "1.2." }));
    try testing.expectError(error.BuildNumberTooLarge, createFromBuild(a, work, target, cfg, .{ .build_number = "10000" }));
    // A bad `.build_number` in project.labelle fails the same way (cli#547).
    const bad_field = project_config.ProjectConfig{ .name = "my_game", .title = "My Game", .build_number = "1.x" };
    try testing.expectError(error.InvalidBuildNumber, createFromBuild(a, work, target, bad_field, .{}));
    const big_field = project_config.ProjectConfig{ .name = "my_game", .title = "My Game", .build_number = "1.100" };
    try testing.expectError(error.BuildNumberTooLarge, createFromBuild(a, work, target, big_field, .{}));

    const bundle = try std.fs.path.join(a, &.{ target, "zig-out", "bundle", "desktop", "My Game.app" });
    defer a.free(bundle);
    try testing.expect(!util.dirExists(bundle));
}

test "createFromBuild falls back to the legacy `game` exe name" {
    const a = testing.allocator;
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    var work_dir = std.testing.tmpDir(.{});
    defer work_dir.cleanup();
    var work_buf: [64]u8 = undefined;
    const work = try std.fmt.bufPrint(&work_buf, ".zig-cache/tmp/{s}", .{work_dir.sub_path});
    try bundleFixture(a, work, "game");
    const target = try std.fs.path.join(a, &.{ work, "target" });
    defer a.free(target);

    const cfg = project_config.ProjectConfig{ .name = "my_game", .title = "My Game" };
    const bundle = try createFromBuild(a, work, target, cfg, .{});
    defer a.free(bundle);

    const exe = try std.fs.path.join(a, &.{ bundle, "Contents", "MacOS", "game" });
    defer a.free(exe);
    try testing.expect(util.fileExists(exe));
    const plist_path = try std.fs.path.join(a, &.{ bundle, "Contents", "Info.plist" });
    defer a.free(plist_path);
    const plist = try cwd.readFileAlloc(io, plist_path, a, .unlimited);
    defer a.free(plist);
    try testing.expect(std.mem.indexOf(u8, plist, "<key>CFBundleExecutable</key>\n    <string>game</string>") != null);
}

/// `work ++ rel` for a test whose `work` is a `std.testing.tmpDir` path
/// (cli#563), so not comptime-known. Freed with `paths`.
fn under(paths: *std.heap.ArenaAllocator, work: []const u8, comptime rel: []const u8) []const u8 {
    return std.fmt.allocPrint(paths.allocator(), "{s}" ++ rel, .{work}) catch @panic("OOM");
}
