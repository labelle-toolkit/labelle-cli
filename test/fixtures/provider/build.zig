const std = @import("std");
pub fn build(b: *std.Build) void {
    // Zig 0.17 caches the configure phase and does not track the environment
    // reads below: without this, a cached configuration skips both checks.
    b.graph.poisonCache();
    // A hook's environment contribution (contract §2 `env_file`) reaches the
    // hooks' own processes and the project's zig invocations, never the
    // build of a provider's host tool: this build refuses to run with one.
    if (b.graph.environ_map.get("PROBE_TOOLCHAIN") != null) @panic("a hook environment contribution reached the provider tool build");
    const exe = b.addExecutable(.{
        .name = "provider-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = b.graph.host,
        }),
    });
    const install = b.addInstallArtifact(exe, .{});
    // `PROVIDER_PROBE_BUILD_STDOUT=<text>`: the tool's build prints `<text>`
    // on stdout, the way a chatty provider build might, so a suite can check
    // it never reaches a stdout the CLI owns (`labelle doctor --json`). A
    // build step prints it: in Zig 0.17 the stdout of `build.zig` itself
    // carries the configuration to the build runner.
    if (b.graph.environ_map.get("PROVIDER_PROBE_BUILD_STDOUT")) |text| {
        const noise = b.addRunArtifact(exe);
        noise.addArgs(&.{ "build-noise", text });
        noise.stdio = .inherit;
        install.step.dependOn(&noise.step);
    }
    b.step("probe-tool", "Install the host probe").dependOn(&install.step);
    _ = b.step("missing-tool", "Succeed without installing the declared artifact");
}
