"""`labelle run --watch`: stopping the session while a rebuild COMPILES leaves no orphan.

python test/provider_watch_compile_cancel_e2e.py --zig /absolute/path/to/zig [--cli ...]

RFC cli#466 §8 (cli#501). `provider_watch_e2e.py` stops a session while a
rebuild runs a provisioning hook (`before generate`) and an `after build`
hook; this covers the phase between them, the compile. A fake assembler
generates a host build whose install step depends on a `slow_compile.py`
run step (side effects, so it runs on every build). Once `<marker>.arm`
exists, that step starts a lingering grandchild, writes `<own pid>
<grandchild pid>` to `<marker>` and sleeps. The suite then stops the
session through the `test/fixtures/provider` watch replacement and checks
that the session cancels the compile instead of waiting it out, and that
the step and its grandchild are gone (POSIX process groups; Windows job
objects). Hermetic: no network, no game dependencies; runs on Windows,
macOS and Linux.
"""
import argparse
import ctypes
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import time

parser = argparse.ArgumentParser()
parser.add_argument("--zig", default=shutil.which("zig"))
parser.add_argument("--cli", default=str(Path(__file__).resolve().parents[1] / "zig-out" / "bin" / ("labelle.exe" if os.name == "nt" else "labelle")))
options = parser.parse_args()
assert options.zig, "pass --zig or put zig on PATH"
zig = str(Path(options.zig).resolve())
cli = str(Path(options.cli).resolve())
version = subprocess.check_output([zig, "version"], text=True).strip()
fixture = Path(__file__).parent / "fixtures" / "provider"
TARGET = "android"  # a schema platform the fake assembler can generate for

# The build's slow step. Unarmed it exits at once; armed it lingers the way
# a compiler's own helpers can, and reports both pids (written last, whole).
SLOW_COMPILE = '''import os, subprocess, sys, time
marker = sys.argv[1]
if os.path.exists(marker + ".arm"):
    child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(600)"],
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    with open(marker + ".tmp", "w") as f:
        f.write(f"{os.getpid()} {child.pid}\\n")
    os.replace(marker + ".tmp", marker)
    time.sleep(600)
'''

# The provider_watch_e2e assembler, with the slow step added to the build.
# `SLOW_COMPILE_CMD` is the step's argv as a Zig array body.
FAKE_ASSEMBLER = '''import os, sys
from pathlib import Path
argv = sys.argv[1:]
if argv and argv[0] == "--protocol-version":
    print(99)
elif argv and argv[0] == "describe":
    import json
    target_name = argv[argv.index("--target") + 1]
    print(json.dumps({"schema": "labelle.describe/v1", "target": target_name,
                      "target_dir": ".labelle/bgfx_" + target_name,
                      "backend": {"name": "bgfx"}, "asset_format": "png", "supported": True}))
elif argv and argv[0] == "install":
    print("FIXTURE_INSTALL_DONE", file=sys.stderr, flush=True)
elif argv and argv[0] == "generate":
    root = Path(argv[argv.index("--project-root") + 1])
    target = root / ".labelle" / ("bgfx_" + argv[argv.index("--target") + 1])
    target.mkdir(parents=True, exist_ok=True)
    (target / "build.zig").write_text(
        'const std = @import("std");\\n'
        'pub fn build(b: *std.Build) void {\\n'
        '    const exe = b.addExecutable(.{ .name = "game", .root_module = b.createModule(.{\\n'
        '        .root_source_file = b.path("main.zig"), .target = b.graph.host,\\n'
        '        .optimize = b.standardOptimizeOption(.{}) }) });\\n'
        '    b.installArtifact(exe);\\n'
        '    b.installFile("data.txt", "bin/data.txt");\\n'
        '    const slow = b.addSystemCommand(&.{ ' + os.environ["SLOW_COMPILE_CMD"] + ' });\\n'
        '    slow.has_side_effects = true;\\n'
        '    b.getInstallStep().dependOn(&slow.step);\\n'
        '}\\n', encoding="utf-8")
    (target / "data.txt").write_text((root / "assets" / "data.txt").read_text())
    (target / "main.zig").write_text("pub fn main() void {}\\n")
    print("FIXTURE_GENERATE", file=sys.stderr, flush=True)
else:
    raise SystemExit("unexpected assembler invocation: " + repr(sys.argv))
'''

MANIFEST = (f'.{{ .name = "probe", .manifest_version = 2, .command_contract = ">=1.0.0 <2.0.0",\n'
            f'    .targets = .{{ "{TARGET}" }}, .hooks = .{{ .{{ .id = "serve", .step = .run, .target = "{TARGET}", '
            f'.when = .replace, .build_step = "probe-tool", .executable = "bin/provider-probe", .watch = true }} }} }}')


def alive(pid):
    if os.name == "nt":
        kernel32 = ctypes.windll.kernel32
        handle = kernel32.OpenProcess(0x1000 | 0x00100000, False, pid)  # QUERY_LIMITED | SYNCHRONIZE
        if not handle:
            return False
        try:
            return kernel32.WaitForSingleObject(handle, 0) != 0  # WAIT_OBJECT_0 = exited
        finally:
            kernel32.CloseHandle(handle)
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    # A zombie awaiting its (reparented) reaper answers kill 0 but is dead.
    try:
        state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
        return bool(state) and not state.startswith("Z")
    except OSError:
        return True


def wait_for(what, predicate, timeout=300):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.1)
    raise AssertionError(f"timed out waiting for {what}")


with tempfile.TemporaryDirectory(prefix="labelle-watch-compile-") as temp:
    base = Path(temp).resolve()
    provider = base / "probe"
    shutil.copytree(fixture, provider)
    (provider / "plugin.labelle").write_text(MANIFEST)
    slow_script = base / "slow_compile.py"
    slow_script.write_text(SLOW_COMPILE)
    marker = base / "slow-compile"  # outside the project: writing it triggers no rebuild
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
    (project / "assets").mkdir(parents=True)
    (project / "assets" / "data.txt").write_text("one")
    (project / "project.labelle").write_text(
        f'.{{ .name = "game", .zig_version = "{version}", '
        f'.plugins = .{{ .{{ .name = "probe", .repo = "local:../probe", .version = "1.0.0" }} }} }}')
    stop = base / "stop"
    # JSON string literals are valid Zig string literals once non-ASCII is
    # kept as raw UTF-8 (Zig has no `\uXXXX` escape), e.g. a Windows %TEMP%
    # under a non-ASCII user name.
    slow_cmd = ", ".join(json.dumps(str(p), ensure_ascii=False) for p in (sys.executable, slow_script, marker))
    env = dict(os.environ, LABELLE_OFFLINE="1", LABELLE_HOME=str(base / "home"), LABELLE_ZIG=zig,
               LABELLE_ASSEMBLER=str(assembler), LABELLE_NO_PREBUILD="1", PROVIDER_PROBE_WATCH_STOP=str(stop),
               PROVIDER_PROBE_WATCH_CHILD=str(base / "server-child"), SLOW_COMPILE_CMD=slow_cmd)
    for leftover in ("PROVIDER_PROBE_FAIL", "PROVIDER_PROBE_COPY", "PROVIDER_PROBE_PATCH", "PROVIDER_PROBE_SLOW"):
        env.pop(leftover, None)
    target_dir = project / ".labelle" / f"bgfx_{TARGET}"
    session_dir = project / ".labelle" / ".watch" / f"bgfx_{TARGET}"
    watch_log = target_dir / "zig-out" / "watch.log"

    err_path = base / "session.err"
    err = open(err_path, "w")
    kwargs = {"creationflags": subprocess.CREATE_NEW_PROCESS_GROUP} if os.name == "nt" else {}
    proc = subprocess.Popen([cli, "run", f"--platform={TARGET}", "--watch", "--progress=off"], cwd=project, env=env,
                            stdout=err, stderr=subprocess.STDOUT, text=True, **kwargs)

    def output():
        return err_path.read_bytes().decode("utf-8", errors="replace")

    def log():
        return watch_log.read_text().splitlines() if watch_log.exists() else []

    def published():
        """The session's published (generation, data), or None once it is torn down."""
        try:
            return ((session_dir / "generation").read_text().strip(),
                    (session_dir / "current" / "bin" / "data.txt").read_text().strip())
        except OSError:
            return None

    # Watch publication from the test itself while the session stops: the
    # replacement stops polling once it exits, and teardown removes the
    # session directory, so neither `watch.log` nor the directory can show a
    # publication made in between.
    observed = set()
    stopping = threading.Event()

    def observe():
        while not stopping.is_set():
            state = published()
            if state:
                observed.add(state)
            time.sleep(0.005)

    observer = threading.Thread(target=observe, daemon=True)
    pids = []
    server_child = []
    try:
        wait_for("generation 0", lambda: "gen=0 data=one" in log() or (proc.poll() is not None and "exited"))
        assert "gen=0 data=one" in log(), f"labelle exited before generation 0:\n{output()}"
        server_child = [int(p) for p in (base / "server-child").read_text().split()]
        # Arm the slow step, then save an edit: the rebuild hangs in the compile.
        Path(f"{marker}.arm").write_text("1")
        (project / "assets" / "data.txt").write_text("slow")
        pids = [int(p) for p in wait_for("the slow compile step", lambda: marker.exists() and marker.read_text().split())]
        assert all(alive(p) for p in pids), pids
        assert published() == ("0", "one"), published()
        observer.start()
        started = time.monotonic()
        stop.write_text("0")
        status = proc.wait(timeout=120)
        stopping.set()
        observer.join()
        assert status == 0, (status, output())
        assert time.monotonic() - started < 60, "the session waited the slow compile out instead of cancelling it"
        assert "rebuild cancelled" in output(), output()
        assert not session_dir.exists(), "no cleanup"
        # Nothing from the cancelled rebuild was published, as seen by the
        # replacement and by the test up to teardown.
        assert log() == ["gen=0 data=one"], log()
        assert observed <= {("0", "one")}, observed
        # The build step, its grandchild and the replacement's grandchild
        # are all gone (POSIX process groups; Windows job objects).
        for pid in pids + [server_child[1]]:
            wait_for(f"process {pid} to end", lambda: not alive(pid), timeout=30)
    except BaseException:
        print("---- labelle output ----\n" + output(), file=sys.stderr)
        raise
    finally:
        stopping.set()
        Path(f"{marker}.arm").unlink(missing_ok=True)
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        err.close()
        # Never leave a lingering helper behind on failure either: on POSIX
        # the replacement and its grandchild run in their own process group,
        # out of reach of `proc.kill()`.
        leftovers = [pid for pid in pids + server_child if alive(pid)]
        for pid in leftovers:
            try:
                os.kill(pid, 9)
            except OSError:
                pass
        deadline = time.monotonic() + 10
        while any(alive(pid) for pid in leftovers) and time.monotonic() < deadline:
            time.sleep(0.1)

    print("PASS: a watch session stopped mid-compile cancels the rebuild and leaves no process behind")
