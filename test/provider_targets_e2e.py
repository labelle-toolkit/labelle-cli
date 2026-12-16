"""Provider-declared targets and --platform resolution through the real CLI.

python test/provider_targets_e2e.py --zig /absolute/path/to/zig [--cli ...]

Hermetic: a fake assembler (the plugin_compat pattern) records the target it
was asked to generate for, and the `test/fixtures/provider` tool serves as
every provider. No network, no game dependencies. Runs on Windows, macOS
and Linux; every workspace is temporary.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument("--zig", default=shutil.which("zig"))
parser.add_argument("--cli", default=str(Path(__file__).resolve().parents[1] / "zig-out" / "bin" / ("labelle.exe" if os.name == "nt" else "labelle")))
options = parser.parse_args()
assert options.zig, "pass --zig or put zig on PATH"
zig = str(Path(options.zig).resolve())
cli = str(Path(options.cli).resolve())
version = subprocess.check_output([zig, "version"], text=True).strip()
fixture = Path(__file__).parent / "fixtures" / "provider"

# The fake assembler answers the protocol probe, `install` and `generate`.
# `generate` names the target it received on stderr and writes the trivial
# host executable of the hooks suite into `.labelle/<backend>_<target>/`.
# `install` populates the package cache from FAKE_INSTALL_PLUGIN="<src>|<dest>"
# when set (a remote package landing in the ordinary cache), and only
# prints otherwise.
FAKE_ASSEMBLER = '''import os, shutil, sys
from pathlib import Path
argv = sys.argv[1:]
def backend_of(root):
    # The `.backend` shorthand as the assembler reads it (bgfx when absent):
    # the CLI takes the backend and the target dir from `describe` (cli#471 D4).
    text = (root / "project.labelle").read_text()
    at = text.find(".backend = .")
    return text[at + len(".backend = ."):].split()[0].strip(",}") if at >= 0 else "bgfx"
if argv and argv[0] == "--protocol-version":
    print(99)
elif argv and argv[0] == "describe":
    import json
    target_name = argv[argv.index("--target") + 1]
    root = Path(argv[argv.index("--project-root") + 1])
    backend = backend_of(root)
    # Like the real assembler: it generates for its own three targets (iOS
    # was removed, labelle-assembler#958) and
    # answers `supported: false` with a reason for any other name (exit 0),
    # and reads `.asset_compression` by the target name.
    known = target_name in ("desktop", "android", "wasm")
    text = (root / "project.labelle").read_text()
    at = text.find(".asset_compression = .{")
    compression = text[at:text.find("}", at)] if at >= 0 else ""
    astc = f".{target_name} = .astc" in compression
    doc = {"schema": "labelle.describe/v1", "target": target_name,
           "target_dir": ".labelle/" + backend + "_" + target_name,
           "backend": {"name": backend}, "asset_format": "astc" if astc else "png", "supported": known}
    if not known:
        doc["reason"] = f"backend '{backend}' has no target '{target_name}': this assembler generates for desktop android wasm"
    print(json.dumps(doc))
elif argv and argv[0] == "install":
    if os.environ.get("FAKE_INSTALL_PLUGIN"):
        src, dest = os.environ["FAKE_INSTALL_PLUGIN"].split("|")
        shutil.copytree(src, dest, dirs_exist_ok=True)
    print("FIXTURE_INSTALL_DONE", file=sys.stderr, flush=True)
elif argv and argv[0] == "generate":
    root = Path(argv[argv.index("--project-root") + 1])
    backend = backend_of(root)
    platform_name = argv[argv.index("--target") + 1]
    target = root / ".labelle" / f"{backend}_{platform_name}"
    target.mkdir(parents=True, exist_ok=True)
    (target / "build.zig").write_text(
        'const std = @import("std");\\n'
        'pub fn build(b: *std.Build) void {\\n'
        '    const exe = b.addExecutable(.{ .name = "game", .root_module = b.createModule(.{\\n'
        '        .root_source_file = b.path("main.zig"), .target = b.graph.host,\\n'
        '        .optimize = b.standardOptimizeOption(.{}) }) });\\n'
        '    b.installArtifact(exe);\\n'
        '}\\n')
    (target / "main.zig").write_text("pub fn main() void {}\\n")
    print(f"FIXTURE_GENERATE platform={platform_name}", file=sys.stderr, flush=True)
else:
    raise SystemExit("unexpected assembler invocation: " + repr(sys.argv))
'''

TOOL = '.build_step = "probe-tool", .executable = "bin/provider-probe"'
NO_PROVIDER = ("labelle: no provider for target '{t}' in this project; "
               "add and pin the package that declares target '{t}'")
# The generation gate's refusal: `describe`'s reason for a name the
# assembler does not generate for (the fake's backend is bgfx).
UNGENERATABLE = ("labelle: backend 'bgfx' cannot build target 'probe-target': "
                 "backend 'bgfx' has no target 'probe-target'")


def hook(id, step, when, target):
    return f'.{{ .id = "{id}", .step = .{step}, .target = "{target}", .when = .{when}, {TOOL} }}'


def manifest(name, targets, hooks=(), contract=">=1.0.0 <2.0.0"):
    declared = ", ".join(json.dumps(t) for t in targets)
    attached = f',\n    .hooks = .{{ {", ".join(hooks)} }}' if hooks else ""
    return (f'.{{ .name = "{name}", .manifest_version = 2, .command_contract = "{contract}",\n'
            f'    .targets = .{{ {declared} }}{attached} }}')


with tempfile.TemporaryDirectory(prefix="labelle-targets-") as temp:
    base = Path(temp).resolve()
    provider = base / "fixture"
    shutil.copytree(fixture, provider)
    provider_manifest = provider / "plugin.labelle"
    script = base / "fake_assembler.py"
    script.write_text(FAKE_ASSEMBLER)
    if os.name == "nt":
        assembler = base / "fake-assembler.cmd"
        assembler.write_text(f'@echo off\r\n"{sys.executable}" "{script}" %*\r\nexit /b %ERRORLEVEL%\r\n')
    else:
        assembler = base / "fake-assembler"
        assembler.write_text(f"#!/bin/sh\nexec \"{sys.executable}\" \"{script}\" \"$@\"\n")
        assembler.chmod(0o755)
    project = base / "project"
    project.mkdir()
    dep = '.{ .name = "fixture", .repo = "local:../fixture", .version = "1.0.0" }'
    home = base / "home"
    # Hermetic: the no-provider diagnostic's registry download is off
    # (LABELLE_OFFLINE), so no owner is named here.
    env = dict(os.environ, LABELLE_OFFLINE="1", LABELLE_HOME=str(home), LABELLE_ZIG=zig, LABELLE_ASSEMBLER=str(assembler),
               LABELLE_NO_PREBUILD="1")
    env.pop("PROVIDER_PROBE_FAIL", None)
    checks = 0

    def declare(*deps, platform=None, extra=""):
        declared = f', .platform = .{platform}' if platform else ""
        plugins = f', .plugins = .{{ {", ".join(deps)} }}' if deps else ""
        (project / "project.labelle").write_text(
            f'.{{ .name = "game", .zig_version = "{version}", .backend = .bgfx{declared}{plugins}{extra} }}')

    # LABELLE_ZIG and LABELLE_ASSEMBLER pointing nowhere: reaching either
    # would fail differently, so a success under `dead` proves neither ran.
    dead = {"LABELLE_ZIG": str(base / "nonexistent-zig"), "LABELLE_ASSEMBLER": str(base / "nonexistent-assembler")}

    def run(*args, code=0, cwd=project, extra_env=None):
        global checks
        quiet = [] if args[0] in ("help", "targets") else ["--progress=off"]
        result = subprocess.run([cli, *args, *quiet], cwd=cwd, env=dict(env, **(extra_env or {})), text=True,
                                capture_output=True, timeout=600)
        assert result.returncode == code, (args, result.returncode, result.stdout, result.stderr)
        assert "leaked" not in result.stderr, result.stderr
        checks += 1
        return result

    def reset():
        shutil.rmtree(project / ".labelle", ignore_errors=True)
        # The lock is written only past discovery; clear the previous run's
        # so `installed_only` can prove a refused target never reached it.
        (project / "labelle.lock").unlink(missing_ok=True)

    def log(step_dir):
        path = step_dir / "hooks.log"
        if not path.exists():
            return []
        return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]

    def nothing_ran(result, target):
        """No assembler, no generated tree, no compiler."""
        assert "FIXTURE_INSTALL_DONE" not in result.stderr and "FIXTURE_GENERATE" not in result.stderr, result.stderr
        assert not (project / ".labelle").exists(), f"the pipeline ran for target {target}"

    def untouched(result, target):
        """Nothing ran, and the cache was never even created."""
        nothing_ran(result, target)
        assert not home.exists(), "the cache was touched"

    def snapshot(root):
        if not root.exists():
            return None
        return sorted((str(p.relative_to(root)), p.stat().st_size if p.is_file() else -1) for p in root.rglob("*"))

    def installed_only(result, target):
        """A verdict that needs the declared providers: discovery runs only
        once the assembler's `install` populated the package cache
        (docs/provider-hooks.md), so the install ran — and nothing after it:
        no generation, no lock, no compiler. The reporter may have created
        the target directory for its `failed` record; nothing else is in
        it."""
        assert "FIXTURE_INSTALL_DONE" in result.stderr, f"discovery ran before the package cache was populated: {result.stderr}"
        assert "FIXTURE_GENERATE" not in result.stderr, f"the assembler generated for target {target}: {result.stderr}"
        assert not (project / "labelle.lock").exists(), "the lock was written for a refused target"
        for name in (f"bgfx_{target}", "bgfx_desktop"):
            tree = project / ".labelle" / name
            leftovers = [p.name for p in tree.iterdir() if not p.name.startswith(".build-progress")] if tree.exists() else []
            assert not leftovers, f"the pipeline ran past discovery for target {target}: {leftovers}"

    # ── No provider: the schema name alone resolves nothing ───────────────
    declare()
    reset()
    for args in (("build", "--platform=wasm"), ("run", "--platform=wasm"), ("generate", "--platform=wasm")):
        refused = run(*args, code=1)
        assert NO_PROVIDER.format(t="wasm") in refused.stderr, refused.stderr
        assert "(registry:" not in refused.stderr, "a registry owner was invented"
        untouched(refused, "wasm")
    # `ios` has no core fallback either since RFC cli#471 I5: no simulator
    # launch, no forced backend — the plain no-provider verdict.
    for args in (("build", "--platform=ios"), ("run", "--platform=ios")):
        refused = run(*args, code=1)
        assert NO_PROVIDER.format(t="ios") in refused.stderr, (args, refused.stderr)
        untouched(refused, "ios")
    # `android` (cli#405), the legacy `wasm serve|export` (RFC cli#466 PR B)
    # and `ios` (RFC cli#471 I5) are no built-ins any more: each is a
    # provider namespace like any other, so with no package declaring it the
    # word is an unknown command and nothing is generated
    # (test/provider_android_like_e2e.py covers the registry hint).
    for args in (("android", "build"), ("wasm", "serve", "--no-open"), ("wasm", "export"),
                 ("wasm", "serve", "--no-build"), ("ios", "build"), ("ios", "run")):
        refused = run(*args, code=1)
        assert f"labelle: unknown command '{args[0]}'" in refused.stderr, (args, refused.stderr)
        assert NO_PROVIDER.format(t=args[0]) not in refused.stderr, (args, refused.stderr)
        untouched(refused, args[0])
    # `--docker` builds the core target only (RFC cli#466 D5): a provider
    # target is refused before resolution, so before the no-provider verdict
    # and before anything is installed or generated.
    # A Mac's default target is rejected before provider resolution. Use a
    # supported container target to exercise the provider-target guard.
    for args in (("build", "--docker", "--platform=wasm", "--target=x86_64-linux"), ("run", "--docker", "--platform=probe-target", "--target=x86_64-linux"),
                 ("generate", "--docker", "--platform=probe-target")):
        refused = run(*args, code=1)
        assert "--docker builds the `desktop` target only" in refused.stderr, (args, refused.stderr)
        assert NO_PROVIDER.format(t=args[2].split("=")[1]) not in refused.stderr, (args, refused.stderr)
        untouched(refused, args[2].split("=")[1])
    # The project's own declared platform goes through the resolver too.
    declare(platform="wasm")
    refused = run("generate", code=1)
    assert NO_PROVIDER.format(t="wasm") in refused.stderr, refused.stderr
    untouched(refused, "wasm")
    declare()
    # A malformed value never reaches resolution.
    malformed = run("build", "--platform=Windows", code=1)
    assert "invalid target 'Windows'" in malformed.stderr and "labelle targets" in malformed.stderr, malformed.stderr
    untouched(malformed, "Windows")
    malformed = run("bundle", "--platform=Probe", code=1)
    assert "labelle bundle: invalid target 'Probe'" in malformed.stderr, malformed.stderr
    untouched(malformed, "Probe")
    # The core target needs nobody.
    run("generate", "--platform=desktop")
    assert (project / ".labelle" / "bgfx_desktop" / "build.zig").exists()
    reset()

    # ── The registry lookup behind the no-provider steps (cli v2.0.0) ─────
    # A stand-in `curl` first on PATH serves the registry URL from a local
    # file and logs every request, so the real lookup runs without the
    # network and the log shows which path ran. POSIX only: Windows resolves
    # `curl` through PATHEXT differently. Every case fails exactly like the
    # hermetic runs above (exit 1, nothing touched); only the steps differ.
    if os.name != "nt":
        shim_dir = base / "registry-shim"
        shim_dir.mkdir()
        served = base / "registry-served.json"
        requests = base / "registry-requests.log"
        shim = shim_dir / "curl"
        # The CLI asks for the HTTP status with `--write-out`; the shim
        # honours it like curl. While `no_v3` exists, providers.v3.json
        # answers 404 (as before the registry published it).
        no_v3 = base / "registry-no-v3"
        shim.write_text(f"""#!{sys.executable}
import os, sys
url = sys.argv[-1]
write_out = sys.argv[sys.argv.index("--write-out") + 1]
with open({str(requests)!r}, "a") as log:
    log.write(url + "\\n")
if url.endswith("/providers.v3.json") and os.path.exists({str(no_v3)!r}):
    sys.stderr.write("curl: (56) The requested URL returned error: 404\\n")
    sys.stdout.write(write_out.replace("%{{http_code}}", "404"))
    sys.exit(56)
try:
    data = open({str(served)!r}).read()
except FileNotFoundError:
    sys.stderr.write("curl: (6) Could not resolve host\\n")
    sys.stdout.write(write_out.replace("%{{http_code}}", "000"))
    sys.exit(6)
sys.stdout.write(data + write_out.replace("%{{http_code}}", "200"))
""")
        shim.chmod(0o755)
        registry_url = "https://raw.githubusercontent.com/labelle-toolkit/labelle-registry/main/providers.v3.json"
        legacy_registry_url = "https://raw.githubusercontent.com/labelle-toolkit/labelle-registry/main/providers.json"

        def release(version, target="probe-far"):
            return {"package": "fixture-owner", "repo": "example/fixture-owner", "version": version,
                    "commit": "1" * 40, "sha256": "a" * 64, "namespace": None, "targets": [target]}

        # The newest release (0.11.0) dropped `probe-far`.
        served.write_text(json.dumps({"schema_version": 2, "defaults": [],
                                      "providers": [release("0.9.0"), release("0.10.0"), release("0.11.0", "probe-later")]}))
        online = {"PATH": str(shim_dir) + os.pathsep + env.get("PATH", ""), "LABELLE_OFFLINE": ""}

        def lookup(target, extra, requested):
            before = requests.read_text().splitlines() if requests.exists() else []
            refused = run("build", f"--platform={target}", code=1, extra_env=extra)
            after = requests.read_text().splitlines() if requests.exists() else []
            expected = requested if isinstance(requested, list) else ([registry_url] if requested else [])
            assert after[len(before):] == expected, (target, before, after)
            assert NO_PROVIDER.format(t=target) in refused.stderr, refused.stderr
            for step in ("labelle providers resolve ", "labelle providers resolve --accept", "labelle providers fetch",
                         "docs/migrating-to-2.0.md"):
                assert step in refused.stderr, (step, refused.stderr)
            untouched(refused, target)
            return refused.stderr

        generic = '.{ .name = "<package>", .repo = "github.com/<owner>/<repo>", .version = "<version>" },'
        # Hit: the owner and, as a candidate --accept checks, its newest
        # release that still declares the target (semver: 0.10.0 > 0.9.0;
        # 0.11.0 dropped it), from registry data.
        err = lookup("probe-far", online, True)
        assert "(registry: fixture-owner)" in err, err
        assert "The provider registry lists package 'fixture-owner' as the provider of target 'probe-far'." in err, err
        assert "0.10.0, is a candidate: `labelle providers resolve --accept`\n  checks whether this CLI supports it" in err, err
        assert '.{ .name = "fixture-owner", .repo = "github.com/example/fixture-owner", .version = "0.10.0" },' in err, err
        assert generic not in err and "0.11.0" not in err, err
        assert "0.11.0, is a candidate" in lookup("probe-later", online, True)
        # providers.v3.json not published (HTTP 404): providers.json answers.
        no_v3.write_text("")
        err = lookup("probe-far", online, [registry_url, legacy_registry_url])
        assert "0.10.0, is a candidate" in err, err
        no_v3.unlink()
        # Reached, but nobody declares the target: generic steps.
        err = lookup("probe-nowhere", online, True)
        assert "(the provider registry lists no package for this target)" in err and generic in err, err
        assert "(registry:" not in err, err
        # Unreachable registry: generic steps, same failure.
        served.rename(base / "registry-hidden.json")
        err = lookup("probe-far", online, True)
        assert "(the provider registry could not be read)" in err and generic in err and "(registry:" not in err, err
        (base / "registry-hidden.json").rename(served)
        # Oversize: a response past the 1 MiB cap (as from a curl older than
        # 8.4.0, which ignores --max-filesize on a chunked response) is a
        # failed download, capped by the CLI itself.
        real_doc = served.read_text()
        served.write_text(real_doc + " " * (1024 * 1024))
        err = lookup("probe-far", online, True)
        assert "(the provider registry could not be read)" in err and generic in err and "(registry:" not in err, err
        served.write_text(real_doc)
        # Schema 1 publishes no owners: generic steps, whatever it lists.
        served.write_text(json.dumps({"schema_version": 1, "providers": [
            {k: v for k, v in release("0.10.0").items() if k not in ("namespace", "targets")}]}))
        err = lookup("probe-far", online, True)
        assert "(the provider registry does not publish target owners: registry schema 1)" in err, err
        assert generic in err and "(registry:" not in err and "fixture-owner" not in err, err
        served.write_text(real_doc)
        # Offline: no request at all, even though the registry would answer.
        err = lookup("probe-far", dict(online, LABELLE_OFFLINE="1"), False)
        assert "(registry not consulted: LABELLE_OFFLINE is set)" in err and generic in err and "(registry:" not in err, err

    # ── A provider that owns the target but replaces nothing on generate ──
    # The assembler's `describe` says it cannot generate a name it does not
    # know, so the build stops with its reason before the assembler's
    # `generate`. With a package declared, every verdict that needs its
    # manifest — this one, ownership, the bundle replacement — is reached
    # only after the install populated the cache; the target directory is
    # named after the requested target throughout.
    declare(dep)
    provider_manifest.write_text(manifest("fixture", ["probe-target"], [hook("pack", "bundle", "replace", "probe-target")]))
    for args in (("build", "--platform=probe-target"), ("generate", "--platform=probe-target"), ("bundle", "--platform=probe-target")):
        reset()
        stopped = run(*args, code=1)
        assert UNGENERATABLE in stopped.stderr, stopped.stderr
        assert "package 'fixture' declares target 'probe-target' but no `.when = .replace` hook on `generate`" in stopped.stderr, stopped.stderr
        installed_only(stopped, "probe-target")
    # Ownership is per target: this provider does not make `wasm` resolvable.
    # Its manifest is local, so every declared package is readable before
    # the install and the verdict lands early — before `.prebuild`, the
    # assembler, the ASTC prepass or the install: nothing ran at all.
    reset()
    refused = run("build", "--platform=wasm", code=1)
    assert NO_PROVIDER.format(t="wasm") in refused.stderr, refused.stderr
    assert "(registry:" not in refused.stderr, "a registry owner was invented"
    untouched(refused, "wasm")
    # An identifier-shaped typo is refused the same way, and a `.prebuild`
    # step — the first side effect of the pipeline — never runs for it. The
    # control run below proves the marker step does run when a target
    # resolves, so its absence here is the early rejection, not a dead step.
    marker = project / "prebuild-ran"
    marker_script = base / "prebuild_marker.py"
    marker_script.write_text(f"from pathlib import Path\nPath({str(marker)!r}).write_text('ran')\n")
    prebuild = f', .prebuild = .{{ .{{ .run = .{{ {json.dumps(sys.executable)}, {json.dumps(str(marker_script))} }} }} }}'
    declare(dep, extra=prebuild)
    reset()
    typo = run("build", "--platform=waasm", code=1, extra_env={"LABELLE_NO_PREBUILD": "0"})
    assert NO_PROVIDER.format(t="waasm") in typo.stderr, typo.stderr
    assert not marker.exists(), "the prebuild step ran for a target nobody declares"
    untouched(typo, "waasm")
    reset()
    control = run("build", "--platform=probe-target", code=1, extra_env={"LABELLE_NO_PREBUILD": "0"})
    assert UNGENERATABLE in control.stderr, control.stderr
    assert marker.exists(), "the prebuild marker step did not run for a declared target"
    marker.unlink()
    declare(dep)
    # ── A remote package: read only after the install, and never an owner unpinned ──
    # Declared without an integrity pin, a remote package has no readable
    # manifest on a cold cache, so the early verdict waits and the
    # post-install discovery decides (the authoritative check, with the
    # `failed` progress record). It declares `probe-target` and a `generate`
    # replacement — but read from the ordinary cache without a pin it is an
    # UNVERIFIED provider, and a target owner is held to the pinned boundary
    # even though no hook of its would ever ask for the pin.
    remote_src = base / "fixture-remote"
    shutil.copytree(fixture, remote_src)
    (remote_src / "plugin.labelle").write_text(manifest("fixture-remote", ["probe-target"], [hook("gen", "generate", "replace", "probe-target")]))
    remote_cache = home / "packages" / "plugins" / "example" / "fixture-remote" / "1.0.0"
    dep_remote = '.{ .name = "fixture-remote", .repo = "example/fixture-remote", .version = "1.0.0" }'
    populate = {"FAKE_INSTALL_PLUGIN": f"{remote_src}|{remote_cache}"}
    UNPINNED = "target 'probe-target' is declared by remote package 'fixture-remote', which is unpinned"
    declare(dep_remote)
    # Cold: the install populates the cache, then `wasm` has no owner.
    reset()
    shutil.rmtree(home, ignore_errors=True)
    refused = run("build", "--platform=wasm", code=1, extra_env=populate)
    assert NO_PROVIDER.format(t="wasm") in refused.stderr, refused.stderr
    installed_only(refused, "wasm")
    assert remote_cache.exists(), "the fake install did not populate the cache"
    status = json.loads((project / ".labelle" / "bgfx_wasm" / ".build-progress.json").read_text())
    assert status["phase"] == "failed" and status["detail"] == "no provider for target", status
    # Cold: the owner it does declare is refused for its missing pin, after
    # the install and before the lock, its replacement or any compiler.
    reset()
    shutil.rmtree(home, ignore_errors=True)
    unpinned = run("generate", "--platform=probe-target", code=1, extra_env=populate)
    assert UNPINNED in unpinned.stderr and "--accept" in unpinned.stderr, unpinned.stderr
    installed_only(unpinned, "probe-target")
    assert not log(project / ".labelle" / "bgfx_probe-target"), "the unpinned provider's replacement ran"
    # Cold, through `build` (which keeps a progress feed; `generate` is
    # report-free): the `failed` record names THIS refusal, not the
    # absent-owner one above, so a status consumer advises pinning the
    # declared package rather than adding one.
    reset()
    shutil.rmtree(home, ignore_errors=True)
    unpinned = run("build", "--platform=probe-target", code=1, extra_env=populate)
    assert UNPINNED in unpinned.stderr, unpinned.stderr
    installed_only(unpinned, "probe-target")
    status = json.loads((project / ".labelle" / "bgfx_probe-target" / ".build-progress.json").read_text())
    assert status["phase"] == "failed" and status["detail"] == "unpinned provider for target", status
    assert "unpinned" in status["detail"] and status["detail"] != "no provider for target", status
    # Warm: the same manifest is readable before the install, so the same
    # verdicts land early, with nothing run and the cache left as it was.
    reset()
    cache_before = snapshot(home)
    warm = run("generate", "--platform=probe-target", code=1)
    assert UNPINNED in warm.stderr, warm.stderr
    nothing_ran(warm, "probe-target")
    reset()
    warm = run("build", "--platform=wasm", code=1)
    assert NO_PROVIDER.format(t="wasm") in warm.stderr, warm.stderr
    nothing_ran(warm, "wasm")
    assert snapshot(home) == cache_before, "an early verdict touched the cache"
    # The listing shows the declaration, marked as not resolving.
    listing = run("targets", extra_env=dead)
    assert "probe-target  provided by fixture-remote (unpinned)" in listing.stderr, listing.stderr
    shutil.rmtree(home, ignore_errors=True)
    declare(dep)

    # A provider target without a bundle replacement cannot be bundled.
    provider_manifest.write_text(manifest("fixture", ["probe-target"],
                                          [hook("gen", "generate", "replace", "probe-target"), hook("build", "build", "replace", "probe-target")]))
    reset()
    refused = run("bundle", "--platform=probe-target", code=1)
    assert "target 'probe-target' has no bundle replacement; package 'fixture' must declare a `.when = .replace` hook on `bundle`" in refused.stderr, refused.stderr
    assert "NoBundleReplacement" in refused.stderr, refused.stderr
    installed_only(refused, "probe-target")

    # ── A provider that replaces generate/build/bundle for its target ─────
    provider_manifest.write_text(manifest("fixture", ["probe-target"], [
        hook("gen", "generate", "replace", "probe-target"),
        hook("build", "build", "replace", "probe-target"),
        hook("pack", "bundle", "replace", "probe-target"),
    ]))
    target_dir = project / ".labelle" / "bgfx_probe-target"
    lock_file = project / "labelle.lock"
    reset()
    generated = run("generate", "--platform=probe-target")
    # The replacement generated; the assembler installed packages but never
    # generated, and the target directory is named after the resolved target.
    assert "FIXTURE_INSTALL_DONE" in generated.stderr and "FIXTURE_GENERATE" not in generated.stderr, generated.stderr
    assert "target: probe-target" in generated.stderr, generated.stderr
    entries = log(target_dir)
    assert [(e["invocation"]["step"], e["invocation"]["phase"], e["invocation"]["id"]) for e in entries] == [("generate", "replace", "gen")], entries
    assert entries[0]["target"] == "probe-target" and Path(entries[0]["output_dir"]) == target_dir.resolve(), entries
    assert lock_file.exists() and "fixture" in lock_file.read_text()
    # bundle: no macOS gate for a provider target, on every host. The replace
    # hook runs with the step output directory of the layout contract.
    reset()
    bundle_dir = target_dir / "zig-out" / "bundle" / "probe-target"
    bundled = run("bundle", "--platform=probe-target")
    assert "macOS only" not in bundled.stderr, bundled.stderr
    assert "FIXTURE_GENERATE" not in bundled.stderr, bundled.stderr
    entries = log(bundle_dir)
    assert [(e["invocation"]["step"], e["invocation"]["phase"], e["invocation"]["id"]) for e in entries] == [("bundle", "replace", "pack")], entries
    assert entries[0]["target"] == "probe-target", entries
    assert Path(entries[0]["output_dir"]) == bundle_dir.resolve() and Path(entries[0]["output_dir"]).name == "probe-target", entries
    assert not any(p.suffix == ".app" for p in bundle_dir.iterdir()), "the core packager ran for a provider target"
    build_entries = log(target_dir / "zig-out")
    assert [(e["invocation"]["step"], e["invocation"]["phase"]) for e in build_entries] == [("build", "replace")], build_entries
    # No `--build-number`: the key is absent from every context, not null.
    assert "build_number" not in json.loads((bundle_dir / "capture.json").read_text())["context"]
    # `--build-number` reaches the provider that packages the target: the
    # bundle replacement's context carries it (Codex P2 on #421: it used to
    # be validated and then silently dropped), and no other step's does.
    reset()
    run("bundle", "--platform=probe-target", "--build-number=42")
    packed = json.loads((bundle_dir / "capture.json").read_text())
    assert packed["context"]["invocation"]["step"] == "bundle", packed
    assert packed["context"]["build_number"] == "42", packed
    # `build_number` is a contract 1.1.0 key, negotiated from the range: an
    # open v1 range gets the newest wire (1.6.0), which carries it...
    assert packed["context"]["contract_version"] == "1.6.0", packed
    # ...while a provider capped below 1.1.0 gets the exact 1.0.0 wire with
    # no such key — a strict 1.0.0 decoder would reject it as unknown and fail
    # the bundle (Codex P2 on #421) — and the drop is said once, not silent.
    replacing = [hook("gen", "generate", "replace", "probe-target"), hook("build", "build", "replace", "probe-target"),
                 hook("pack", "bundle", "replace", "probe-target")]
    provider_manifest.write_text(manifest("fixture", ["probe-target"], replacing, contract=">=1.0.0 <1.1.0"))
    reset()
    capped = run("bundle", "--platform=probe-target", "--build-number=42")
    packed = json.loads((bundle_dir / "capture.json").read_text())
    assert packed["context"]["contract_version"] == "1.0.0", packed
    assert "build_number" not in packed["context"], packed
    assert "speaks provider contract 1.0.0, which has no build_number; --build-number=42 is not passed to it" in capped.stderr, capped.stderr
    provider_manifest.write_text(manifest("fixture", ["probe-target"], replacing))
    built = json.loads((target_dir / "zig-out" / "capture.json").read_text())
    assert built["context"]["invocation"]["step"] == "build", built
    assert "build_number" not in built["context"], built
    # The separate-value spelling resolves the same target.
    reset()
    run("bundle", "--platform", "probe-target")
    assert log(bundle_dir), "bundle --platform <t> did not reach the replace hook"
    # `--output` moves the bundle output directory for the hook too.
    reset()
    run("bundle", "--platform=probe-target", "--output", "dist")
    entries = log(project / "dist")
    assert entries and Path(entries[0]["output_dir"]) == (project / "dist").resolve(), entries
    assert not bundle_dir.exists(), "the default bundle directory was created despite --output"

    # ── The ASTC prepass keys on the target's own describe answer ─────────
    # With desktop atlases set to ASTC the prepass runs for `desktop` (the
    # control: it reports its tally even with no atlas) and never for
    # `probe-target`, whose generation its provider replaces.
    astc = ', .asset_compression = .{ .desktop = .astc }'
    declare(dep, extra=astc)
    reset()
    control = run("generate", "--platform=desktop")
    assert "labelle astc:" in control.stderr, control.stderr
    reset()
    generated = run("generate", "--platform=probe-target")
    assert "astc" not in generated.stderr.lower(), generated.stderr
    assert log(target_dir), "the provider's generate replacement did not run"
    declare(dep)

    # ── A provider declaring a schema-named target: the assembler gets it ─
    legacy = base / "fixture-legacy"
    shutil.copytree(fixture, legacy)
    (legacy / "plugin.labelle").write_text(manifest("fixture-legacy", ["wasm"]))
    dep_legacy = '.{ .name = "fixture-legacy", .repo = "local:../fixture-legacy", .version = "1.0.0" }'
    declare(dep, dep_legacy)
    reset()
    # Stop right after generation: the resolution is what is under test, not
    # the (toolchain-bound) link step. The assembler must receive
    # `--platform wasm` — the unchanged target name.
    generated = run("generate", "--platform=wasm")
    assert "FIXTURE_GENERATE platform=wasm" in generated.stderr, generated.stderr
    assert (project / ".labelle" / "bgfx_wasm" / "build.zig").exists()
    # The project's declared platform resolves the same way once provided.
    declare(dep, dep_legacy, platform="wasm")
    reset()
    generated = run("generate")
    assert "FIXTURE_GENERATE platform=wasm" in generated.stderr, generated.stderr
    declare(dep, dep_legacy)

    # ── labelle targets ───────────────────────────────────────────────────
    # Metadata only: every listing runs with no compiler and no assembler.
    listing = run("targets", extra_env=dead)
    lines = [line for line in listing.stderr.splitlines() if line.strip()]
    assert lines[0] == "desktop (core)", lines
    assert "probe-target  provided by fixture" in lines and "wasm  provided by fixture-legacy" in lines, lines
    declare()
    listing = run("targets", extra_env=dead)
    assert [line for line in listing.stderr.splitlines() if line.strip()] == ["desktop (core)"], listing.stderr
    # Outside a project only the core target exists.
    listing = run("targets", cwd=base, extra_env=dead)
    assert [line for line in listing.stderr.splitlines() if line.strip()] == ["desktop (core)"], listing.stderr
    # A broken provider is a warning on the listing, not a failure.
    declare(dep)
    provider_manifest.write_text(manifest("fixture", ["probe-target"], [hook("take-over", "build", "replace", "desktop")]))
    listing = run("targets", extra_env=dead)
    assert "desktop (core)" in listing.stderr and "ReplaceRequiresOwnedTarget" in listing.stderr, listing.stderr
    print(f"provider targets: {checks} real CLI invocations passed")
