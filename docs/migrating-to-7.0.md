# Migrating a project to labelle CLI 7.0

CLI 7.0 pairs with labelle-assembler 0.156.0. Since 0.155.0 the assembler knows no graphics backend
([Epic labelle-assembler#1050](https://github.com/labelle-toolkit/labelle-assembler/issues/1050)).
A project names the backend it uses, and its version, the way it names plugins.

## In short

```
labelle upgrade all
```

This moves the pins and names the backend the project already used, at the same
version. If you keep your own pins, set `.assembler_version = "0.156.0"` first
and then run `labelle upgrade backend`: on a project that still has `.backend`,
that changes no version. Comments and layout are kept. Commit the result.

A project that already names its backend in `.backend_package` is not migrated,
so for it both commands move the backend to its latest release. If it uses
labelle-imgui, move that with it (see [below](#labelle-imgui)). A local
checkout, a branch or a commit stays as it is. If the project has a `tests/`
directory and no `.tests_backend_package`, the first run adds that line and
leaves the backend version as it is, even when `upgrade all` moves the other
pins. Run it again before you generate, to move the backend.

## `.backend` is removed

```zig
// before
.backend = .bgfx,

// after
.backend_package = .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.59.2" },
```

- **A project with `.backend = .<tag>`, or with no backend at all** (which meant
  bgfx), fails to generate. The error prints the line to write.
- **A project that already has `.backend_package`** only has to delete its
  `.backend` line; `labelle upgrade` does it too.
- **The version** no longer follows the assembler. Once the package is named,
  `labelle upgrade backend` moves it to the latest release, and
  `labelle upgrade backend 0.62.0` to a given one. Offline, give the version.

## `labelle test` needs `.tests_backend_package`

Tests run on labelle-null, a backend that draws nothing, so they need no
graphics libraries. The assembler used to pick its version. Now the project does:

```zig
.tests_backend_package = .{ .name = "null", .repo = "github.com/labelle-toolkit/labelle-null", .version = "0.6.0" },
```

`labelle upgrade` adds the line when it rewrites a `.backend` key, and whenever
the project has a `tests/` directory. It writes the labelle-null release the
assembler used to pick or, in a project whose own backend is labelle-null, that
same package. The two then need the same version, and `labelle upgrade backend`
moves them together.
(`labelle upgrade assembler` only changes the pin.) Without the line,
`labelle test` fails if the project has a `tests/` directory.

## labelle-imgui

labelle-imgui and labelle-bgfx have to be updated together, because both compile
against the same zbgfx. labelle-imgui 0.24.0 goes with labelle-bgfx 0.62.0. If
you move one with `labelle upgrade backend`, move the other too. The versions
that match are in the
[labelle-imgui README](https://github.com/labelle-toolkit/labelle-imgui#versions-that-go-together).

## New projects

`labelle init` looks up the latest labelle-bgfx and labelle-null releases, so it
needs a network connection. Offline, give both versions:

```
labelle init my-game --backend-version=0.62.0 --tests-backend-version=0.6.0
```

`--backend=<name>` picks another labelle backend, for example `wgpu`.
