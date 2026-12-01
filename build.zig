const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Version from build.zig.zon, overridable via -Dversion (used by CI release)
    const version: []const u8 = b.option([]const u8, "version", "Override version string (e.g. from git tag)") orelse @import("build.zig.zon").version;

    // Library versions from versions.zon — the tested compatible set for this CLI release
    const versions = @import("versions.zon");

    // ── Build options ────────────────────────────────────────────────
    // Issue #217: the CLI is a thin driver over the standalone
    // labelle-assembler binary and no longer links the assembler's
    // `generator` module. The `project.labelle` schema the CLI reads
    // (src/cli/project_config.zig) pins default framework versions and
    // the CLI version — those come from this `build_options` module
    // instead of the assembler package's build options.
    const options = b.addOptions();
    options.addOption([]const u8, "cli_version", version);
    options.addOption([]const u8, "core_version", versions.core);
    options.addOption([]const u8, "engine_version", versions.engine);
    options.addOption([]const u8, "gfx_version", versions.gfx);
    const build_options_mod = options.createModule();

    const gen_exe = b.addExecutable(.{
        .name = "labelle",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "build_options", .module = build_options_mod },
            },
        }),
    });
    wireStb(b, gen_exe.root_module);
    b.installArtifact(gen_exe);

    const gen_run = b.addRunArtifact(gen_exe);
    gen_run.addPassthruArgs();
    const gen_step = b.step("generate", "Generate assembler from project.labelle");
    gen_step.dependOn(&gen_run.step);

    // ── Tests ────────────────────────────────────────────────────────
    const zspec_dep = b.dependency("zspec", .{ .target = target, .optimize = optimize });

    const cli_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "build_options", .module = build_options_mod },
                .{ .name = "zspec", .module = zspec_dep.module("zspec") },
            },
        }),
    });
    wireStb(b, cli_tests.root_module);
    // Child-process fixture for the runner's exit-status tests (cli#390):
    // the tests spawn a REAL process and read its real termination status
    // back, so the mapping is proven at the process boundary rather than
    // on a mocked `Term`. The path reaches the tests through a test-only
    // options module; the `labelle` exe never sees it.
    const child_fixture = b.addExecutable(.{
        .name = "labelle-test-child",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/fixtures/child.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const test_fixtures = b.addOptions();
    // Zig 0.17: install paths are not known while build.zig runs (the
    // configurer is a separate process from the maker), so the fixture is
    // handed over as the compile step's emitted binary rather than its
    // `zig-out/bin` copy. That also makes the test depend on it directly.
    test_fixtures.addOptionPath("child_exe", child_fixture.getEmittedBin());
    // The source tree, for the reserved-environment-name guard
    // (`config.zig`), which checks every `LABELLE_*` name the CLI spells.
    test_fixtures.addOptionPathDirectory("src_dir", b.path("src"));
    cli_tests.root_module.addOptions("test_fixtures", test_fixtures);
    // `docs/shader-materials.md` quotes material_toolchain.zig's diagnostics
    // and its Windows extension lists verbatim. The toolchain tests embed the
    // doc so the quotes are asserted against the source, not maintained by
    // hand (cli#389 follow-up: two stale quotes shipped in one PR).
    cli_tests.root_module.addAnonymousImport("shader_materials_doc", .{ .root_source_file = b.path("docs/shader-materials.md") });
    const run_cli_tests = b.addRunArtifact(cli_tests);
    const test_step = b.step("test", "Run CLI unit tests");
    test_step.dependOn(&run_cli_tests.step);

    // Provider wire-contract tests are independent of CLI/package resolution.
    const provider_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/cli/provider_contract.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const run_provider_tests = b.addRunArtifact(provider_tests);
    test_step.dependOn(&run_provider_tests.step);
    const provider_step = b.step("test-provider-contract", "Validate provider contract v1");
    provider_step.dependOn(&run_provider_tests.step);
    const capability_tests = b.addTest(.{ .root_module = cli_tests.root_module, .filters = &.{"texture capabilities"} });
    b.step("test-texture-caps", "Validate texture capability resolution").dependOn(&b.addRunArtifact(capability_tests).step);
    const material_tests = b.addTest(.{ .root_module = cli_tests.root_module, .filters = &.{"shader tool override"} });
    const dispatch_tests = b.addTest(.{ .root_module = cli_tests.root_module, .filters = &.{"provider "} });
    b.step("test-provider-dispatch", "Validate provider manifest and dispatch rules").dependOn(&b.addRunArtifact(dispatch_tests).step);
    b.step("test-material-toolchain", "Validate shader compiler override diagnostics").dependOn(&b.addRunArtifact(material_tests).step);

    // ── Progress-feed subprocess e2e (cli#319) ───────────────────────
    // Spawns the REAL built CLI (`zig-out/bin/labelle build
    // --progress=json`) on a scaffolded fixture and asserts the NDJSON
    // feed contract, the live status file from a concurrent process, and
    // the forced-compile-failure variant. NOT part of `zig build test`:
    // it needs sibling checkouts (labelle-core/-engine/-gfx/-assembler)
    // and a built assembler binary, so it is opt-in via env — the test
    // skips unless LABELLE_E2E_DEPS and LABELLE_ASSEMBLER are set (see
    // the header of test/progress_e2e.zig). CI runs it in the dedicated
    // `progress-e2e` job. Depends on the install step so the binary
    // under test is always fresh.
    const progress_e2e_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/progress_e2e.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_progress_e2e = b.addRunArtifact(progress_e2e_tests);
    // The RUN step itself must wait for the install: as mere siblings under
    // `test-e2e` the two run in parallel, and the test can start against the
    // previous `zig-out/bin/labelle` and have it replaced mid-run.
    run_progress_e2e.step.dependOn(b.getInstallStep());
    const e2e_step = b.step("test-e2e", "Run the progress-feed subprocess e2e (opt-in: needs LABELLE_E2E_DEPS + LABELLE_ASSEMBLER)");
    e2e_step.dependOn(b.getInstallStep());
    e2e_step.dependOn(&run_progress_e2e.step);

    // `labelle run` exit-status contract (cli#390): spawns the REAL built
    // CLI on a headless (`null` backend) fixture whose script exits with a
    // chosen status, and asserts the CLI's own exit status. Same opt-in
    // gate and sibling checkouts as above, plus `labelle-null`. Part of
    // `test-e2e`; `test-e2e-run` runs it alone.
    const run_exit_e2e_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/run_exit_e2e.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_run_exit_e2e = b.addRunArtifact(run_exit_e2e_tests);
    run_run_exit_e2e.step.dependOn(b.getInstallStep());
    e2e_step.dependOn(&run_run_exit_e2e.step);
    const e2e_run_step = b.step("test-e2e-run", "Run only the `labelle run` exit-status e2e (opt-in: needs LABELLE_E2E_DEPS + LABELLE_ASSEMBLER + a labelle-null sibling)");
    e2e_run_step.dependOn(b.getInstallStep());
    e2e_run_step.dependOn(&run_run_exit_e2e.step);

    // `labelle test` freshness (labelle-assembler#722): the REAL built CLI on
    // a headless fixture, with ONLY `labelle test` between edits — edit, add,
    // delete, rename, a copy-mode transitive import, and a failed refresh.
    // Same opt-in gate and siblings as the run-exit e2e. Part of `test-e2e`;
    // `test-e2e-fresh` runs it alone.
    const test_fresh_e2e_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/test_freshness_e2e.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_test_fresh_e2e = b.addRunArtifact(test_fresh_e2e_tests);
    run_test_fresh_e2e.step.dependOn(b.getInstallStep());
    e2e_step.dependOn(&run_test_fresh_e2e.step);
    const e2e_fresh_step = b.step("test-e2e-fresh", "Run only the `labelle test` freshness e2e (opt-in: needs LABELLE_E2E_DEPS + LABELLE_ASSEMBLER + a labelle-null sibling)");
    e2e_fresh_step.dependOn(b.getInstallStep());
    e2e_fresh_step.dependOn(&run_test_fresh_e2e.step);

    // Build-time ASTC conversion core (assembler#340). `src/astc/convert.zig`
    // is pure command/path/cache logic (std-only), so it runs standalone on the
    // host — independent of the full CLI module graph.
    const astc_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/astc/convert.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(astc_tests).step);

    addAgnosticGuard(b, test_step, optimize);
}

/// Guard: no platform, store, package or backend names in `src/` outside
/// the shrinking migration allowlist (RFC #406, docs/rfc-package-commands.md
/// "Enforcement"). The test walks src/, so it always runs on the HOST, from
/// the repo root. Part of `zig build test`; `zig build test-guard` runs it alone.
fn addAgnosticGuard(b: *std.Build, test_step: *std.Build.Step, optimize: std.lang.Optimize) void {
    const guard_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/agnostic_guard_test.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const guard_run = b.addRunArtifact(guard_tests);
    guard_run.setCwd(b.path("."));
    // The walk reads src/ at run time, which the test binary's cache inputs
    // do not cover: without this, a cached result (local, or a restored CI
    // cache) would skip the walk and let a new forbidden name through.
    guard_run.has_side_effects = true;
    test_step.dependOn(&guard_run.step);
    b.step("test-guard", "Check src/ for platform, store and package names (RFC #406 agnosticism guard)").dependOn(&guard_run.step);
}

/// Compile the vendored stb implementation (`vendor/stb/`, unmodified
/// upstream bytes apart from the LOCAL PATCH noted in `stb_image_write.h`;
/// third-party code lives outside `src/`, so the agnostic guard does not
/// scan upstream comments — cli#471 X2): PNG/TGA/BMP decode and
/// PNG/BMP/TGA/JPEG encode, with its headers on the include path.
/// Three consumers call into it through `src/stb.zig`: `src/cli/bake.zig` (decode,
/// for the PNG→LRGBA prebake), `src/texpack/` (decode + encode, for
/// `labelle pack`), and `src/cli/screenshot_format.zig` (decode + encode,
/// to re-encode a `--screenshot` capture into the requested format —
/// cli#356). A single `.c` provides one definition of the symbols for all.
fn wireStb(b: *std.Build, mod: *std.Build.Module) void {
    mod.addCSourceFile(.{
        .file = b.path("vendor/stb/stb_image_impl.c"),
        .flags = &.{"-std=c99"},
    });
    mod.addIncludePath(b.path("vendor/stb"));
    mod.link_libc = true;
}
