# Migrating a project to labelle CLI 6.0

CLI 6.0 removes Docker support ([Epic
cli#597](https://github.com/labelle-toolkit/labelle-cli/issues/597)). A project
that never passed `--docker` needs no edit.

## Checklist

1. [Drop `--docker` and `--target`](#1-drop---docker-and---target) from your
   scripts and CI.

## 1. Drop `--docker` and `--target`

`labelle build`, `labelle run` and `labelle generate` no longer accept
`--docker`, and no longer accept `--target=<triple>`, which only applied to a
`--docker` build. Both now fail like any other unknown flag, with exit status 1
for `build`/`generate` and 2 for `run`:

```
labelle build: unknown flag '--docker'
```

What to use instead:

- **A build for the host:** run `labelle build` or `labelle run` without the
  flag. The CLI builds with its managed Zig toolchain on the host.
- **A build for another OS:** build on that OS, for example in a CI job on a
  Linux or Windows runner. The CLI no longer cross-compiles the `desktop`
  target in a container.
- **A provider target** (`--platform=<t>`): nothing changes. `--docker` was
  already refused for provider targets.

`LABELLE_SHADERC` is now always used as given. Before, a `--docker` build only
validated it and printed a note that the container ignores it.
