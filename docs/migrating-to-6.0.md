# Migrating a project to labelle CLI 6.0

CLI 6.0 drops Docker support ([Epic
cli#597](https://github.com/labelle-toolkit/labelle-cli/issues/597)). A project
that never passed `--docker` or `--target=<triple>` needs no edit.

## `--docker` is removed

`labelle build`, `run`, `generate` and the other commands no longer take
`--docker`: it fails as an unknown flag, like any other
([cli#595](https://github.com/labelle-toolkit/labelle-cli/issues/595)).
Build on the host instead, on the OS you are targeting. There is no
container build image to keep in step with the CLI any more.

```
labelle build: unknown flag '--docker'
```

The exit status is 1 for `build`, `generate` and `bundle`, and 2 for `run`,
the same as any other usage error.

- **A build for the host:** run `labelle build` or `labelle run` without the
  flag. The CLI builds with its managed Zig toolchain.
- **A build for another OS:** build on that OS, for example in a CI job on a
  Linux or Windows runner. The CLI no longer cross-compiles the `desktop`
  target in a container.
- **A provider target** (`--platform=<t>`): nothing changes. `--docker` was
  already refused for provider targets.
- **`LABELLE_SHADERC`** is now always used as given. Before, a `--docker`
  build only validated it and printed a note that the container ignored it.

## `--target=<triple>` is removed

`--target=<triple>` only chose the cross-compile target of a `--docker` build;
without `--docker` it did nothing but print a warning. It is removed with
`--docker` and now fails as an unknown flag too. Pick the target with
`--platform=<t>`, which is unchanged.

The `--docker` sections of the [3.0](migrating-to-3.0.md) and
[4.0](migrating-to-4.0.md) guides are history: they describe how the flag
behaved while it existed.
