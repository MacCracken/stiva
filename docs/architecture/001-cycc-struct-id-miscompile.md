# 001 — Typed struct field access can silently read garbage (cycc)

**Status: fixed, and the workarounds are gone (3.2.1, cyrius 6.7.24).** Two compiler faults made
up what this describes. Struct ids 20 and 21 met the SIMD sentinels until cyrius **6.4.14**. After
that, a struct pointer held in a local that was declared after a closed block had its fields read off
the stack frame instead of through the pointer, until **6.6.5**. That one depends on the function and
not on the struct's id, and cyrius's changelog names a case of it here, the accelerator branch of
`node_matches_constraints`, whose comment blamed the first.

What holds it now is `tests/field_layout.cyr` and `tests/field_layout_run.cyr`, which every test unit
with these structs includes: typed reads compared with words placed by offset, in the two shapes that
went wrong. The rest is kept as it was written, for the lesson in it.

---

cycc assigned each struct a numeric id. Ids **20 and 21** collided with the SIMD `f64v2` /
`f64v4` sentinels, so a scalar field access on such a struct could compile to a **vector
load**. The consequences:

- The read returns **garbage** — usually silently. Sometimes it **segfaults**, because a
  scalar field compiled as a vector load reads past the end of the allocation.
- It is **per-function**: the same struct, the same field, read in two different functions
  in the same file, can give different answers.
- It is **per-compilation-unit**: it moves with the unit's struct-id assignment, so it is
  present in some `.tcyr` include sets and absent in others.

## Why this was written down rather than fixed

It has been "fixed" upstream twice and regressed both times as stiva's struct count grew.
6.4.14 fixed it; it came back. 6.4.76 partially fixed it, the workarounds were retired on
the strength of a green probe, and the suite then SIGSEGV'd in `image_store_save_archive`
under the 6-module `store.tcyr` unit. All of it was reverted.

## The expensive lesson (2026-07-24)

At 6.4.77 a probe asserting typed `Image` / `Layer` field access against raw-offset ground
truth passed in **all four unit shapes**, so the bug was recorded as "appears fixed". Hours
later, in the *same* 6-module `tests/registry.tcyr` unit that probe had certified, an
`ImageRef` obtained from a **wrapper function** read back as garbage: `image_ref_new` wrote
`"reg.test"` correctly and the wrapper's caller saw `0@!Z`. Both the direct-return and the
return-via-local wrapper forms failed; constructing the ref inline in the caller worked.

The symptom was **not a crash**. It was a cache key silently built from junk, which merely
made every registry request re-authenticate. It was caught only because a test built the
same cache key independently and compared.

Two rules follow:

1. **A probe certifies the exact expression it runs, in the exact function it runs in —
   nothing more.** "Green in every unit shape" is not a property this bug respects.
2. **Prefer assertions that reconstruct a value from a second source** over assertions that
   read it back the way the code under test does. The latter reads the same garbage and
   passes.

## What was in the code because of this

Raw-offset accessors (`_img_id`, `_img_layers`, `_img_manifest_digest`, `_layer_digest`) and
`load64(res + N)` reads in `scan_output`, `container_manager_start`, `_fleet_select_and_reserve` and
the accelerator branch of `node_matches_constraints`. 3.2.1 converted them all to typed reads. The
accessors keep their names. `build_registration` in `src/agent.cyr` still reads a `Container` by
offset, for another reason: it names no type of another file, so `cyrius check src/agent.cyr` passes.

Retiring them asked for four things, and each was done: a probe in every unit shape, the conversion
itself and not just the probe, a full-suite run, and an assertion that fails on a silent wrong value.
Of the four repro programs in `docs/development/`, `cycc-bug-struct-sid-20-21.cyr` and
`cycc-repro/repro_min.tcyr` also give the right answers at 6.7.24. The other two do not build there:
`cycc-repro/repro.tcyr` calls `_repro2`, which nothing here defines, and `cycc-repro/mini.tcyr` has more
structs than the compiler's limit of 1024.
