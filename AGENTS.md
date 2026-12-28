# AGENTS.md

Pointers for coding agents. The facts live in the files named here, so read those instead of a copy.

## Start here

Run `zig build audit-map`. It prints the public modules and what they import, the build steps, and the entrypoints, all
read from the source.

## Commands

Needs Zig 0.17.1. There are no dependencies to install.

| Command | Purpose |
| --- | --- |
| `zig build` | Build `zig-out/bin/turret` |
| `zig fmt --check build.zig build.zig.zon src examples tests tools` | Check the formatting |
| `zig build test -j2 --summary all` | All tests in Debug |
| `zig build audit -j2 --summary all` | All tests in Debug and ReleaseSafe, and every check except the formatting |
| `zig build audit-map` | Modules, build steps and entrypoints |
| `zig build audit-boundaries` | Required files are there, private ones are not |
| `zig build check-guards` | `src/guards/` uses no I/O, clock or allocator |
| `zig build bench` | The measurements in the README |

The full CI gate needs both `zig fmt --check build.zig build.zig.zon src examples tests tools` and
`zig build audit -j2 --summary all`. The audit does not check the formatting.

## Where to look

- What it is, the language, and the security model: [README.md](README.md)
- How to report a vulnerability: [SECURITY.md](SECURITY.md)
- What each part does: the `//!` header of its file in `src/`
- What is true of a machine at rest: [src/invariants.zig](src/invariants.zig)
- What a snapshot may contain: [src/snapshot.zig](src/snapshot.zig)
- What a guard may use: [tests/leak_control/source_gate.zig](tests/leak_control/source_gate.zig)
- Seeded random tests, with `SEED` and `SCALE`: [tests/fuzz.zig](tests/fuzz.zig)
- An example host: [src/main.zig](src/main.zig) and [examples/showcase.zig](examples/showcase.zig)
- What CI runs: [.github/workflows/ci.yml](.github/workflows/ci.yml)
- What a commit and a push must pass: [.githooks/](.githooks)

## Rules that the checks do not explain

- A change to the meaning of bytecode raises `ISA_VERSION` in `src/bytecode.zig`. A change to the bytes of a snapshot
  raises `FORMAT_VERSION` in `src/snapshot.zig`.
- A new file in `src/guards/` goes into `GUARD_FILES` in `build.zig`.
- Text files are ASCII where possible, with LF line endings and a plain `-` instead of longer dashes.
