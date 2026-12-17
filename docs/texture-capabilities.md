# Backend texture capabilities

`labelle astc` reads the pinned `.backend_package`'s `backend.manifest.zon`.
With an assembler that speaks protocol 9 (labelle-assembler#992), it reads
`backend.manifest.v2.zon` instead when that file declares a `.texture_caps`
section (cli#592). The assembler picks its blocks from the same file, so both
sides agree. A v2 section without an entry for the target is the 4x4 default,
not the legacy file's entry.
The CLI does not infer upload support from backend names or release versions.
The build pipeline installs dependencies before conversion. For a standalone
`labelle astc` on a cold cache, run `labelle install` first.

```zig
.texture_caps = .{
    .wasm = .{
        .astc = .{
            .blocks = .{ .@"4x4", .@"8x8" },
            .default_block = .@"8x8",
        },
        .fallback = .png,
    },
},
```

Target keys are the exact names supplied by the build pipeline or `--platform`.
There is no target-name table or implicit aliasing: a backend serving both
`wasm` and `web` declares both. Unknown unrelated root fields are ignored;
the texture declarations themselves are strict. Blocks must be supported ASTC
sizes, unique and nonempty, and `default_block` must be a member of `blocks`.
The optional `fallback` is `png` or `none` (default `none`). This records the
runtime fallback contract for assembler consumers; this change does not move
the assembler's existing PNG-fallback generation (assembler #378).

A missing package declaration, missing manifest/texture section, or undeclared
target uses the conservative 4x4-only default. A missing package directory or
malformed declaration is an error, never a silent fallback. The command logs
`manifest` or `conservative_default` so its decision is visible. An explicit
`--backend` switch away from the project's backend cannot reuse the previous
backend's package metadata and therefore uses the conservative default.

Selection precedence remains `--block`, then the atlas's `.astc_block`, then
the backend default. Unsupported explicit flags fail; unsupported atlas pins
warn and use the backend default. Existing sibling headers are checked before
reuse, so a capability/default change re-encodes stale blocks.

Siblings are named after their block, `<name>.<block>.astc` (`rooms.4x4.astc`,
`rooms.8x8.astc`; cli#401), when the project's assembler looks for that name
first (protocol 8, labelle-assembler#988). Each block is its own file, so two
targets with different blocks built from one checkout, one after the other or
at the same time, never overwrite each other's file or re-encode on a switch.
astcenc writes a unique scratch file that is renamed into place, so a reader
never sees a half-written sibling. The legacy shared `<name>.astc` is removed
on such a run. With an older assembler the CLI keeps writing `<name>.astc`,
and drops a `<name>.<block>.astc` that is no longer current, since a newer
assembler would prefer it. Only a run killed mid-encode leaves its scratch
file behind; ignore those with `*.tmp-*.astc` in `.gitignore`.
The assembler resolves the block with the same rule (`src/astc_block.zig`).

Older backend releases without this extension safely use 4x4. To retain an
8x8 default, pin a backend release carrying the declaration. In particular,
the companion bgfx manifest declares 4x4/8x8 with an 8x8 default and web PNG
fallback. It deliberately does not advertise unverified intermediate blocks.
