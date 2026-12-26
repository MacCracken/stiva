# Architecture notes

Non-obvious constraints, quirks, and invariants that a reader cannot derive from the code alone. Numbered chronologically — never renumber.

Not decisions (those live in [`../adr/`](../adr/)) and not guides (those live in [`../guides/`](../guides/)). An item here describes *how the world is*, not *what we chose* or *how to do something*.

## Items

| # | Item | In one line |
|---|------|-------------|
| 001 | [Typed struct field access could silently read garbage (cycc)](001-cycc-struct-id-miscompile.md) | Fixed in cyrius 6.4.14 and 6.6.5, and the workarounds are gone since 3.2.1. Kept for its lesson: a probe certifies the expression it runs, in the function it runs in, and a value read back the way the code reads it matches the garbage |
| 002 | [CLI verb ids are registration-ordered](002-cli-verb-ids-are-registration-ordered.md) | Inserting a verb anywhere but the end of `main.cyr` silently renumbers every verb after it. `cli-smoke.sh` is the only thing that catches it |
| 003 | [A `path` dep override silently won over its `tag`](003-path-overrides-silently-win-over-tags.md) | Until cyrius 6.7.6, and `cyrius.lock` recorded nothing that would reveal it. A default build now builds the tag. Why every `path` line is commented out and CI compares bundles against tags |
| 004 | [A container rootfs has two possible layouts](004-two-rootfs-layouts.md) | Overlay vs flattened (`{croot}/.rootfs-flattened`). Anything reasoning about "what changed" needs both paths, or it reports a flattened container as clean. The overlay's mount outlives the process that made it, so ask the kernel for it |

_Add a numbered entry (`00N-kebab-case-title.md`) the next time the code has a non-obvious invariant a reader can't derive. Do not write entries for decisions — those are ADRs._
