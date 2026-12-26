# stiva — Current State

> Refreshed every release. CLAUDE.md is preferences/process/procedures
> (durable); this file is **state** (volatile).

## Version

**3.2.1** — the Rust → Cyrius port is **COMPLETE**. 18622 lines of Rust preserved at
`rust-old/` as the frozen parity oracle (do not edit).

## Toolchain

- **Cyrius pin**: `6.7.24` (in `cyrius.cyml [package].cyrius`)

## Source

- Rust oracle: 18622 lines at `rust-old/` (frozen).
- Cyrius: **25,301 lines** across `src/*.cyr` — **27 domain modules** listed in
  `cyrius.cyml [lib].modules`, plus `src/lib.cyr` (aggregation header) and `src/main.cyr`
  (entry + CLI). `cyrius distlib` folds the 27 into `dist/stiva.cyr`.
- CLI: **36 registered verbs, 33 live**. `checkpoint` and `restore` print "not wired yet" —
  they need CRIU (roadmap v3.4.1). `restart` cannot succeed yet (v3.2.2).

## Tests

**3518** assertions across 6 `tests/*.tcyr` files — stiva 761 · runpath 1151 · registry 486 ·
store 515 · mgmt 467 · convert 138 — plus **256** CLI smoke assertions
(`./scripts/cli-smoke.sh`, which covers `src/main.cyr`; the `.tcyr` files cannot include it)
**21** fuzz targets (`tests/stiva.fcyr`) and **16** benchmarks.

⚠ Counting note: `cyrius test tests/` prints a trailing `6 passed, 0 failed`, which is the
**file** tally, not six extra assertions. Adding it to the per-file sum overstates the count
by 6 — a mistake that reached four documents before it was caught.

## Dependencies

`[deps].stdlib` declares a **40-entry** union (stdlib is opt-in; nothing is pulled that is not
named). Git-pinned AGNOS bundles, in declaration order:

| Dep | Pin | Dep | Pin |
|---|---|---|---|
| sigil | 3.14.9 | kavach | 3.14.10 |
| sakshi | 2.7.1 | samay | 1.5.2 |
| libro | 2.15.0 | ai-hwaccel | 2.5.7 |
| majra | 2.13.1 | cmdit | 1.5.3 |
| bote-core | 3.9.0 | nein | 1.9.4 |

`sigil` is declared **first** and deliberately — it claims the name before libro's transitive
thin sub-bundle selection, which would otherwise collide with the full bundle and break the
build outright. `bote-core` is named for its module for the same reason: nein declares that name
itself. Each tag is the newest that builds with cyrius 6.7.24, but for two: ai-hwaccel is held at 2.5.7 (see
the roadmap's upstream section), and sigil is at the version the toolchain folds, because `sigil` and `sakshi`
compile from the toolchain snapshot's folds, which at 6.7.24 are the same bytes as the tags above.

## Consumers

daimon (container management), sutra (fleet deployment).

⚠ Both are **cyrius-built**. A payload built with cyrius 6.7.21 or later reads its environment in any
container. One built with an earlier cyrius reads it from `/proc`, which the process backend does not
mount.

## Next

See [`roadmap.md`](roadmap.md). v3.2 is making one container correct: manageable lifecycle, then
mounts, user and secrets. Its **Recording a block** convention says what it
takes to call anything blocked in this tree.

⛔ The largest open security gap: every container runs as root, an image's `User` included (roadmap
v3.2.3). `exec` also has no seccomp filter and holds every capability in the container's user
namespace. See SECURITY.md.
