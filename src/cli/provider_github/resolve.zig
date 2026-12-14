//! `labelle providers resolve` and `--accept`: select the declared releases,
//! record the preview, and on accept verify sources and write the lock.
const std = @import("std");
const config = @import("../config.zig");
const project_lock = @import("../project_lock.zig");
const manifest = @import("../provider_manifest.zig");
const contract = @import("../provider_contract.zig");
const util = @import("../util.zig");
const dispatch = @import("../provider_dispatch.zig");
const hooks = @import("../provider_hooks.zig");
const registry = @import("../provider_registry.zig");
const pin_mod = @import("pin.zig");
const Pin = pin_mod.Pin;
const Document = pin_mod.Document;
const lock_name = pin_mod.lock_name;
const parse = pin_mod.parse;
const files = @import("files.zig");
const read = files.read;
const writeAtomically = files.writeAtomically;
const sha256Hex = files.sha256Hex;
const Sources = @import("sources.zig").Sources;
const preview_mod = @import("preview.zig");
const Preview = preview_mod.Preview;
const preview_name = preview_mod.preview_name;
const loadPreview = preview_mod.loadPreview;
const writePreview = preview_mod.writePreview;
const checkPreview = preview_mod.checkPreview;
const jsonText = preview_mod.jsonText;
const removePreview = preview_mod.removePreview;
const AcceptFixture = @import("test_fixtures.zig").AcceptFixture;

const registry_lookup = @import("registry_lookup.zig");

pub const registry_url = registry_lookup.registry_url;

fn downloadForResolve(a: std.mem.Allocator, url: []const u8) anyerror![]const u8 {
    return registry_lookup.download(a, url, registry_lookup.Limits.resolve);
}

/// Resolve only explicitly declared project versions. Preview is read-only
/// apart from recording what was shown in `preview_name`; --accept re-fetches
/// metadata, requires it to equal that record, verifies sources, and runs no
/// package code.
///
/// `registry_url` (the default) is read with `fetchPublic`: when it answers
/// HTTP 404 the schema-2 `legacy_registry_url` is read instead, and the
/// preview and lock record the URL that was actually read.
pub fn resolve(a: std.mem.Allocator, root: []const u8, requested: []const u8, accept: bool, offline: bool, reserved: []const []const u8) !void {
    // Fail closed before any network or archive work when nothing was reviewed.
    const preview: ?Preview = if (accept) try loadPreview(a, root) else null;
    var metadata: []const u8 = undefined;
    var source = requested;
    if (std.mem.eql(u8, requested, registry_url)) {
        if (offline) return error.OfflineRegistryNeedsLocalFile;
        const fetched = try registry_lookup.fetchPublic(a, downloadForResolve);
        if (!std.mem.eql(u8, fetched.source, requested)) std.debug.print("labelle: {s} is not published (HTTP 404); reading {s}\n", .{ requested, fetched.source });
        source = fetched.source;
        metadata = fetched.bytes;
    } else if (std.mem.startsWith(u8, source, "https://raw.githubusercontent.com/")) {
        if (offline) return error.OfflineRegistryNeedsLocalFile;
        metadata = try registry_lookup.download(a, source, registry_lookup.Limits.resolve);
    } else {
        if (std.mem.indexOf(u8, source, "://") != null) return error.InvalidProviderRegistrySource;
        metadata = try read(a, source, 1024 * 1024);
    }
    const doc = try registry.parse(a, metadata);
    const cfg = try config.readProjectConfigQuiet(a, root);
    // The lock pins COMMITTED declarations: an `install plugin` override
    // (assembler#772) is this machine's temporary state, so a provider under
    // one is pinned by its retained repo/version, exactly as after --unlink.
    @import("../plugin_slot.zig").clearOverrides(cfg);
    var selected: std.ArrayList(Pin) = .empty;
    for (cfg.plugins, 0..) |dep, i| {
        for (cfg.plugins[0..i]) |prev| if (std.mem.eql(u8, dep.name, prev.name)) return error.DuplicateProjectPlugin;
        if (dep.isLocal()) continue;
        var known = false;
        var found = false;
        for (doc.pins) |pin| {
            if (!std.mem.eql(u8, pin.package, dep.name)) continue;
            known = true;
            if (!pin.matches(dep)) continue;
            // Same refusal as `Sources.projectDir`, before any preview or
            // download: pin verification reads the archive ROOT.
            if (dep.subdir.len > 0) {
                std.debug.print("labelle: provider '{s}' declares `.subdir = \"{s}\"`; integrity-pinned providers do not support `.subdir` yet\n", .{ dep.name, dep.subdir });
                return error.ProviderSubdirUnsupported;
            }
            try selected.append(a, pin);
            found = true;
            std.debug.print("  {s} {s}: {s}@{s}\n    sha256 {s}\n    {s}\n", .{ pin.package, pin.version, pin.repo, pin.commit, pin.sha256, try pin.archiveUrl(a) });
            if (doc.find(pin.package, pin.version)) |record| {
                std.debug.print("    namespace {s}, targets {s}\n", .{ jsonText(a, record.namespace), jsonText(a, record.targets) });
                if (record.command_contract) |range| std.debug.print("    command_contract {s}\n", .{jsonText(a, range)});
            }
        }
        if (known and !found) {
            // A declaration on another host can never match a GitHub pin:
            // say so, instead of reading as a missing release.
            const repo = pin_mod.projectRepo(dep.repo) catch |err| {
                if (err == error.NonGitHubProviderRepository) pin_mod.reportNonGitHub(dep);
                return err;
            };
            std.debug.print("labelle: no registry release of '{s}' matches the project's .repo = \"{s}\" ({s}) and .version = \"{s}\"\n", .{ dep.name, dep.repo, repo, dep.version });
            return error.ProviderReleaseNotInRegistry;
        }
    }
    if (!accept) {
        const shown = try writePreview(a, root, source, doc, selected.items);
        if (doc.claimsOwnership()) std.debug.print("  registry defaults {s}\n", .{jsonText(a, doc.defaults)});
        std.debug.print("  registry schema {d}, normalised document sha256 {s}\n", .{ shown.registry_schema, shown.registry_digest });
        std.debug.print("Preview: {d} provider pin(s), digest {s}, recorded in {s}.\nRepeat with --accept to verify archives and write {s}; accept refuses any pin, claim, default or other registry record that differs from this preview.\n", .{ selected.items.len, shown.digest, preview_name, lock_name });
        return;
    }
    // Acceptance is bound to the reviewed record: the fresh fetch may only
    // confirm it (the whole normalised document, not just the selected
    // pins), and the pins prepared below are the previewed ones.
    try checkPreview(a, preview.?, source, doc, selected.items);
    // The source the new lock will record (#456), in the project form (a
    // local file relative to the project root). Checked before any archive
    // work, so an accept never commits a lock that no later read accepts.
    const lock_source = try registry_lookup.projectSource(a, root, try registry_lookup.canonicalSource(a, source));
    try pin_mod.checkRegistrySource(lock_source);
    // What the target-hint cache will hold after the commit: the normalised
    // form of the document just bound to the preview, so its bytes hash to
    // the reviewed `registry_digest`. `checkPreview` already refused any
    // other document; the re-check keeps that true if it ever changes.
    const reviewed = try doc.normalised(a);
    if (!std.mem.eql(u8, try sha256Hex(a, reviewed), preview.?.registry_digest)) return error.ProviderPreviewMismatch;
    selected.clearRetainingCapacity();
    for (preview.?.providers) |entry| try selected.append(a, entry.toPin());
    std.debug.print("Accepting preview digest {s}.\n", .{preview.?.digest});
    var sources: Sources = .{ .a = a };
    defer sources.deinit();
    var ownership: std.ArrayList(contract.Ownership) = .empty;
    // The accepted set as `discover` would see it, so the hook graph is
    // validated across remote AND local providers before any pin is written
    // (Codex P2 on #420): an accept that wrote a lock for a graph with a
    // missing reference, a phase-order violation, duplicate replacements or
    // a cycle only moved the failure to the project's next help/build.
    var providers: std.ArrayList(dispatch.Provider) = .empty;
    for (selected.items) |pin| {
        const dir = sources.fromPin(pin, !offline) catch |err| {
            if (err == error.ProviderArchiveMissing) std.debug.print("labelle: provider '{s}' {s}: archive {s} is not cached, and --offline downloads nothing; accept without --offline to fetch it\n", .{ pin.package, pin.version, pin.sha256 });
            return err;
        };
        const meta = try manifest.parse(a, try read(a, try std.fs.path.join(a, &.{ dir, "plugin.labelle" }), 1024 * 1024));
        // A schema-2 registry's ownership claims for this release must be
        // what its verified manifest declares, before anything is pinned.
        try doc.checkDeclarations(pin, meta);
        const ns = try a.alloc([]const u8, if (meta.namespace != null) 1 else 0);
        if (meta.namespace) |value| ns[0] = value;
        try ownership.append(a, .{ .package = pin.package, .namespaces = ns, .targets = meta.targets });
        for (cfg.plugins) |dep| {
            if (std.mem.eql(u8, dep.name, pin.package)) try providers.append(a, .{ .dep = dep, .dir = dir, .meta = meta, .verified = true });
        }
    }
    // Include local owners before changing pins, even though they need no archive.
    for (cfg.plugins) |dep| {
        if (!dep.isLocal()) continue;
        const dir = try std.fs.path.resolve(a, &.{ root, dep.localPath() });
        const path = try std.fs.path.join(a, &.{ dir, "plugin.labelle" });
        const bytes = read(a, path, 1024 * 1024) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        const meta = try manifest.parse(a, bytes);
        if (!meta.isProvider()) continue;
        if (!std.mem.eql(u8, dep.name, meta.name)) return error.ProviderNameMismatch;
        const ns = try a.alloc([]const u8, if (meta.namespace != null) 1 else 0);
        if (meta.namespace) |value| ns[0] = value;
        try ownership.append(a, .{ .package = dep.name, .namespaces = ns, .targets = meta.targets });
        try providers.append(a, .{ .dep = dep, .dir = dir, .meta = meta, .verified = true });
    }
    try contract.validateOwnership(ownership.items, reserved);
    try hooks.validateAll(a, providers.items, &.{});
    const dest = try std.fs.path.join(a, &.{ root, lock_name });
    const lock: pin_mod.Lock = .{ .schema_version = pin_mod.lock_schema, .registry = lock_source, .providers = selected.items };
    const pins = try std.json.Stringify.valueAlloc(a, lock, .{ .whitespace = .indent_2 });
    {
        // Under the project lock every lock write of the project takes
        // (cli#481), held for the write only.
        const held = try project_lock.acquire(a, root);
        defer held.release();
        try writeAtomically(a, dest, pins);
    }
    // The lock rename above is the commit point: from here on the accept has
    // succeeded, so nothing below may turn it into a failed exit (a failed
    // accept promises the old lock). The preview is consumed so a second
    // --accept needs a new review; if it cannot be removed, say so and keep
    // the exit status in agreement with the lock on disk (#418).
    std.debug.print("Pinned {d} provider(s) in {s}. Commit this file with labelle.lock.\n", .{ selected.items.len, lock_name });
    removePreview(a, root) catch |err| {
        std.debug.print("labelle: warning: the new pins are committed, but the consumed preview {s} could not be removed ({s}); delete it by hand before the next review\n", .{ preview_name, @errorName(err) });
    };
    // Which source this project accepted from, with the reviewed document
    // (never this run's raw fetch), as one snapshot: the no-provider
    // diagnostics (target and namespace) answer from that document, not the
    // public registry, when the source is a custom or local one. It is kept
    // in the project, never in a global cache another project could have
    // written (#465). Best effort: a failed write changes nothing about the pins.
    registry_lookup.recordAccepted(a, root, source, reviewed) catch |err| {
        std.debug.print("labelle: warning: could not record the accepted registry source: {s}\n", .{@errorName(err)});
    };
}

test "provider github: accept is bound to the whole registry document, not only the selected pins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx = try AcceptFixture.init(a);
    defer fx.deinit();
    const fixture_record = try a.print("{{\"package\":\"fixture\",\"repo\":\"{s}\",\"version\":\"{s}\",\"commit\":\"{s}\",\"sha256\":\"{s}\",\"namespace\":\"probe\",\"targets\":[]}}", .{ fx.pin.repo, fx.pin.version, fx.pin.commit, fx.pin.sha256 });
    const other_record = "{\"package\":\"other\",\"repo\":\"example/other\",\"version\":\"1.0.0\",\"commit\":\"" ++ &@as([40]u8, @splat('3')) ++ "\",\"sha256\":\"" ++ &@as([64]u8, @splat('0')) ++ "\",\"namespace\":null,\"targets\":[\"TARGET\"]}";
    const Doc = struct {
        fn of(al: std.mem.Allocator, fixture: []const u8, other_target: []const u8, defaults: []const u8, sep: []const u8) ![]const u8 {
            const other = try std.mem.replaceOwned(u8, al, other_record, "TARGET", other_target);
            return al.print("{{\"schema_version\":2,{s}\"defaults\":[{s}],{s}\"providers\":[{s},{s}{s}]}}", .{ sep, defaults, sep, fixture, sep, other });
        }
    };
    // (1) Schema 2 swapped for an otherwise identical schema 1: same pins,
    // but the declaration check would become a no-op. Rejected.
    try fx.publishSchemaTwo(a, "\"probe\"", "");
    try fx.run(a, false);
    try fx.publish(a, fx.pin);
    try std.testing.expectError(error.ProviderPreviewMismatch, fx.run(a, true));
    try std.testing.expect(!try fx.exists(a, lock_name));
    // (2) A selected record's ownership claim changes. Mechanism: the
    // reviewed claim (`null`) is false and the served one is true, so the
    // declaration check alone would pin it; only the preview binding refuses.
    try fx.publishSchemaTwo(a, "null", "");
    try fx.run(a, false);
    try fx.publishSchemaTwo(a, "\"probe\"", "");
    try std.testing.expectError(error.ProviderPreviewMismatch, fx.run(a, true));
    try std.testing.expect(!try fx.exists(a, lock_name));
    // (3) An unselected record's claim changes: only the document digest sees it.
    try fx.publishRaw(try Doc.of(a, fixture_record, "other-target", "", ""));
    try fx.run(a, false);
    try fx.publishRaw(try Doc.of(a, fixture_record, "moved-target", "", ""));
    try std.testing.expectError(error.ProviderPreviewMismatch, fx.run(a, true));
    try std.testing.expect(!try fx.exists(a, lock_name));
    // (4) The defaults list changes.
    try fx.publishRaw(try Doc.of(a, fixture_record, "other-target", "", ""));
    try fx.run(a, false);
    try fx.publishRaw(try Doc.of(a, fixture_record, "other-target", "{\"package\":\"fixture\",\"version\":\"1.0.0\"}", ""));
    try std.testing.expectError(error.ProviderPreviewMismatch, fx.run(a, true));
    try std.testing.expect(!try fx.exists(a, lock_name));
    // (5) The same document with other whitespace is the same normalised
    // document: accepted. The project's accepted-source record then holds
    // exactly the reviewed document (its bytes hash to the preview's
    // registry digest), and nothing is written to a global registry cache.
    try fx.publishRaw(try Doc.of(a, fixture_record, "other-target", "", ""));
    try fx.run(a, false);
    const reviewed = try loadPreview(a, fx.root);
    try std.testing.expectEqual(@as(u8, 2), reviewed.registry_schema);
    try std.testing.expectEqualStrings("probe", reviewed.providers[0].namespace.?);
    try fx.publishRaw(try Doc.of(a, fixture_record, "other-target", "", "\n  "));
    try fx.run(a, true);
    try std.testing.expect(try fx.exists(a, lock_name));
    const accepted = registry_lookup.readAccepted(a, fx.root).verified;
    try std.testing.expectEqualStrings(reviewed.registry_digest, accepted.document_sha256);
    try std.testing.expectEqualStrings("other", (try registry.parse(a, accepted.document)).targetOwner("other-target").?);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(config.globalIo(), try std.fs.path.join(a, &.{ fx.home, "registry" }), .{}));
}

test "provider github: accept refuses a schema-2 record whose claims the verified manifest contradicts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx = try AcceptFixture.init(a);
    defer fx.deinit();
    // The fixture manifest declares namespace `probe` and no target; the
    // record claims a target it does not declare. The archive verifies, so
    // only the claim check can refuse it, and it does before the lock exists.
    try fx.publishSchemaTwo(a, "\"probe\"", "\"probe-target\"");
    try fx.run(a, false);
    try std.testing.expectError(error.RegistryDeclarationMismatch, fx.run(a, true));
    try std.testing.expect(!try fx.exists(a, lock_name));
    try fx.publishSchemaTwo(a, "null", "");
    try fx.run(a, false);
    try std.testing.expectError(error.RegistryDeclarationMismatch, fx.run(a, true));
    try std.testing.expect(!try fx.exists(a, lock_name));
    // Truthful claims pin, and the accepted schema-2 document is the hint source.
    try fx.publishSchemaTwo(a, "\"probe\"", "");
    try fx.run(a, false);
    try fx.run(a, true);
    const lock = try pin_mod.parseLock(a, try read(a, try std.fs.path.join(a, &.{ fx.root, lock_name }), 1024 * 1024));
    try std.testing.expectEqual(@as(usize, 1), lock.document.providers.len);
    // Lock schema 2 records the source, relative to the project (#456).
    try std.testing.expectEqual(pin_mod.lock_schema, lock.document.schema_version);
    try std.testing.expectEqualStrings("../providers.json", lock.registry.?);
}

test "provider github: the lock is the same for the github.com and the bare project repo, and another host is refused by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx = try AcceptFixture.init(a);
    defer fx.deinit();
    const lock_path = try std.fs.path.join(a, &.{ fx.root, lock_name });
    // The bare form (the registry's own spelling).
    try fx.declare(a, "example/fixture");
    try fx.run(a, false);
    try fx.run(a, true);
    const bare = try read(a, lock_path, 1024 * 1024);
    try std.Io.Dir.cwd().deleteFile(config.globalIo(), lock_path);
    // The assembler's form: previously `ProviderReleaseNotInRegistry`.
    try fx.declare(a, "github.com/example/fixture");
    try fx.run(a, false);
    try fx.run(a, true);
    const hosted = try read(a, lock_path, 1024 * 1024);
    try std.testing.expectEqualStrings(bare, hosted);
    // The lock keeps the registry's bare owner/name form.
    try std.testing.expectEqualStrings("example/fixture", (try parse(a, hosted, true)).providers[0].repo);
    // Normal commands match the lock against the host-qualified declaration too.
    var sources: Sources = .{ .a = a };
    defer sources.deinit();
    const dep: @import("../project_config.zig").PluginDep = .{ .name = "fixture", .repo = "github.com/example/fixture", .version = "1.0.0" };
    try std.testing.expect((try sources.projectDir(fx.root, dep)) != null);
    // A `.subdir` declaration of the pinned provider is refused, not read
    // from the archive root (assembler#771).
    var sub = dep;
    sub.subdir = "plugins/fixture";
    try std.testing.expectError(error.ProviderSubdirUnsupported, sources.projectDir(fx.root, sub));
    // Another host is its own error, at resolve and against an existing lock,
    // never a match and never a missing release.
    try fx.declare(a, "gitlab.com/example/fixture");
    try std.testing.expectError(error.NonGitHubProviderRepository, fx.run(a, false));
    var other = dep;
    other.repo = "gitlab.com/example/fixture";
    try std.testing.expectError(error.NonGitHubProviderRepository, sources.projectDir(fx.root, other));
    // A GitHub declaration of another repository is still stale.
    other.repo = "github.com/example/other";
    try std.testing.expectError(error.StaleProviderIntegrityPin, sources.projectDir(fx.root, other));
    try fx.declare(a, "github.com/example/other");
    try std.testing.expectError(error.ProviderReleaseNotInRegistry, fx.run(a, false));
    try std.testing.expectEqualStrings(bare, try read(a, lock_path, 1024 * 1024));
}

test "provider github: a pinned archive missing from the cache fails closed until fetched" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx = try AcceptFixture.init(a);
    defer fx.deinit();
    try fx.run(a, false);
    try fx.run(a, true);
    // A fresh checkout: the lock is committed, the cache is empty.
    try std.Io.Dir.cwd().deleteFile(config.globalIo(), try @import("archive.zig").archivePath(a, fx.pin));
    var sources: Sources = .{ .a = a };
    defer sources.deinit();
    const dep: @import("../project_config.zig").PluginDep = .{ .name = "fixture", .repo = "example/fixture", .version = "1.0.0" };
    try std.testing.expectError(error.ProviderArchiveMissing, sources.projectDir(fx.root, dep));
}

test "provider github: an oversized cached archive is a hash mismatch in normal commands, not StreamTooLong" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fx = try AcceptFixture.init(a);
    defer fx.deinit();
    try fx.run(a, false);
    try fx.run(a, true);
    const archive_mod = @import("archive.zig");
    const dep: @import("../project_config.zig").PluginDep = .{ .name = "fixture", .repo = "github.com/example/fixture", .version = "1.0.0" };
    const saved = archive_mod.cache_read_limit;
    defer archive_mod.cache_read_limit = saved;
    // The cached bytes verify; only the lowered bound makes them oversized,
    // so the size path is the one taken, and it reports as damage.
    archive_mod.cache_read_limit = 16;
    {
        var sources: Sources = .{ .a = a };
        defer sources.deinit();
        try std.testing.expectError(error.ProviderArchiveHashMismatch, sources.projectDir(fx.root, dep));
    }
    archive_mod.cache_read_limit = saved;
    var sources: Sources = .{ .a = a };
    defer sources.deinit();
    try std.testing.expect((try sources.projectDir(fx.root, dep)) != null);
}
