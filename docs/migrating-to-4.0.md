# Migrating a project to labelle CLI 4.0

CLI 4.0 finishes [RFC #406](rfc-package-commands.md) with its last phase,
[RFC cli#471](https://github.com/labelle-toolkit/labelle-cli/issues/471): the
CLI core no longer knows any platform, backend or store. What it used to
hard-code now comes from two places:

- **The assembler** answers every backend and target question through
  `labelle-assembler describe`: which backend package the project resolves
  to, the generated target directory, the asset format, and whether the pair
  is supported.
- **Providers** own everything platform-specific: SDL2 on Windows comes from
  the `sdl2` provider in
  [labelle-sdl](https://github.com/labelle-toolkit/labelle-sdl). iOS came
  from labelle-ios, which was withdrawn later ([step 2](#2-ios-no-provider)).

A `desktop` project on bgfx with `.gamepad = .none`, pinned
to assembler 0.118.0 through 0.143.x, needs no edit. From assembler 0.144.0
the key is gone (labelle-assembler#954): delete `.gamepad` when you move to
it, and declare the
[labelle-gamepad](https://github.com/labelle-toolkit/labelle-gamepad) plugin
if you want a gamepad. (raylib was also listed here; the
raylib backend was removed later, [Epic
labelle-assembler#913](https://github.com/labelle-toolkit/labelle-assembler/issues/913).)

## Checklist

1. [Pin assembler 0.118.0 or newer](#1-pin-assembler-01180-or-newer).
2. [iOS: no provider](#2-ios-no-provider) if you built for `ios`.
3. [SDL2 on Windows: add the `sdl2` provider](#3-sdl2-add-the-sdl2-provider)
   if a Windows build links SDL2.
4. [Check the smaller changes](#4-also-changed).

## 1. Pin assembler 0.118.0 or newer

`generate`, `describe` and `upgrade backend` need assembler protocol 7, which
shipped in assembler 0.118.0. An older `.assembler_version` fails with a
one-line error that names `labelle upgrade assembler`.

```zig
.assembler_version = "0.120.0",
```

`labelle upgrade all` bumps the assembler first, then asks it to bump the
backend (`labelle-assembler upgrade backend`). If the assembler refuses,
`project.labelle` is restored, unless you pass `--force`.

## 2. iOS: no provider

The core `labelle ios` command, the simulator launch and the forced iOS
backend are gone, and `labelle ios …` is an unknown command. The `ios`
target first moved to the labelle-ios provider (`--platform=ios`, settings
in `providers/ios.json`). labelle-ios supported only the sokol backend, and
both were removed later ([Epic
labelle-assembler#913](https://github.com/labelle-toolkit/labelle-assembler/issues/913)).

iOS has no provider now. Its records were withdrawn from the public
registry
([labelle-registry#24](https://github.com/labelle-toolkit/labelle-registry/issues/24)),
so where no pinned provider declares `ios`, `labelle build|run|bundle
--platform=ios` fails with the no-provider error, and the public registry
suggests no package (a verified custom registry may still list one).
Withdrawing the records does not remove an existing pin: a project that
still pins labelle-ios reaches the assembler, which refuses the `ios`
target, `.platform = .ios` and an `.ios` block in `project.labelle`
([labelle-assembler#951](https://github.com/labelle-toolkit/labelle-assembler/issues/951)).

To migrate:

- Remove `ios` from `.plugins`, then run `labelle providers resolve` and
  `--accept` so `labelle.providers.lock` drops its pin.
- Delete the `.ios` block.
- If `project.labelle` has `.platform = .ios`, set `.platform = .desktop`
  (or another supported target): a build without `--platform` uses it.

iOS comes back when a new labelle-ios is released to the registry.

## 3. SDL2: add the `sdl2` provider

The CLI no longer downloads SDL2 on Windows, sets `LABELLE_SDL2_LIB`, or
copies `SDL2.dll` beside the game. Any of these replaces it:

- Add the provider. It provisions SDL2 on Windows and stages the DLLs, and
  does nothing on macOS or Linux:

  ```zig
  .{ .name = "sdl2", .repo = "github.com/labelle-toolkit/labelle-sdl", .version = "0.4.0" },
  ```

  `labelle sdl2 doctor` checks the install; `labelle sdl2 install` fetches it.
- Point `LABELLE_SDL2_LIB` at your own SDL2 MinGW `lib` directory.
- On an assembler before 0.144.0, turn the gamepad off with
  `.gamepad = .none`, if you don't use one. Keep the key there: an omitted
  `.gamepad` means `.auto`, which links SDL2 on desktop. Assembler 0.144.0
  removed `.gamepad` (labelle-assembler#954) and gamepad support moved to the
  [labelle-gamepad](https://github.com/labelle-toolkit/labelle-gamepad)
  plugin: once you pin 0.144.0 or newer, delete the key and declare the
  plugin if you want a gamepad.

Without any of them, a Windows build that needs SDL2 stops with one line:
`SDL2 not found: set LABELLE_SDL2_LIB or use .gamepad = .none`.
The core `labelle doctor` no longer mentions SDL2: `labelle sdl2 doctor`
reports it, and a plain `labelle doctor` runs that too once the project
lists `sdl2`.

## 4. Also changed

- **Target directory.** The generated directory is the one the assembler
  reports. For a third-party `.backend_package` without a matching
  `.backend`, that is `.labelle/<package>_<target>`, where 3.x wrongly used
  `.labelle/bgfx_<target>`.
- **Unknown targets.** The assembler judges them. A name no provider declares
  and the assembler can't generate for stops with describe's reason, for
  example: `backend 'bgfx' has no target 'probe-target': this assembler
  generates for desktop ios android wasm`.
- **`labelle astc --backend`** is accepted and ignored, with a deprecation
  line. Texture capabilities come from the project's backend package, and for
  the `.backend` shorthand `describe` locates it, so the declared default
  block is used instead of the conservative one.
- **`.platform`** must be an enum literal (`.platform = .desktop`); the CLI
  reads it as a target name.
- **`labelle doctor --fix`** has nothing left to fix in the core. It is
  forwarded to every provider doctor, as `labelle <namespace> doctor --fix`
  (`--json --fix` too). A provider's `doctor` must accept `--fix`, ignoring
  it when it has nothing to fix; one that rejects it fails its own check.
- **`labelle test`** always runs the generated tests in `.labelle/tests/`.
- **`--docker`** refuses macOS targets, including a bare `--docker` on a Mac
  (since 3.1). Linux and Windows cross builds are unchanged.

## Troubleshooting

| Message | Fix |
|---|---|
| `assembler … protocol … labelle upgrade assembler` | [Step 1](#1-pin-assembler-01180-or-newer) |
| `unknown command 'ios'` | [Step 2](#2-ios-no-provider) |
| `SDL2 not found: set LABELLE_SDL2_LIB …` | [Step 3](#3-sdl2-add-the-sdl2-provider) |
| `backend '…' cannot build target '…'` | Pick a backend that supports the target, or add the provider that owns it |
