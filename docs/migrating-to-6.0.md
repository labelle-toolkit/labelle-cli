# Migrating a project to labelle CLI 6.0

CLI 6.0 drops Docker support ([Epic
cli#597](https://github.com/labelle-toolkit/labelle-cli/issues/597)).

## `--docker` is removed

`labelle build`, `run`, `generate` and the other commands no longer take
`--docker`: it fails as an unknown flag, like any other
([cli#595](https://github.com/labelle-toolkit/labelle-cli/issues/595)).
Build on the host instead, on the OS you are targeting. There is no
container build image to keep in step with the CLI any more.

The `--docker` sections of the [3.0](migrating-to-3.0.md) and
[4.0](migrating-to-4.0.md) guides are history: they describe how the flag
behaved while it existed.
