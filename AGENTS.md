# EdgeStash working agreement

This repository is the independent EdgeStash product. These instructions
apply to human contributors and coding agents.

## Read order

1. `docs/contracts/edgestash.md` and `docs/contracts/local-first.md`.
2. `docs/contracts/screen-set-and-window-life.md` — accepted target for
   screen-set memory and which actions open a stash. Live code follows
   that target; owner multi-display review is still open.
3. `docs/design/logical-display-and-seam-beacon.md` — current surface.
4. `docs/design/glass-signal-and-repeatable-seam.md` — accepted 5pt glass
   chrome. Owner perceptual review is still open.
5. `docs/contracts/behavior-grammar.md` — the declared grammar of runtime
   effects (popups, overlays, alerts) and the expectation check that verifies
   code against it. Deviations from declared cardinality are defects.

`docs/plans/2026-08-29-edgestash.md` is historical reference only.

## Product boundaries

- Keep AppKit-free policy in `Sources/EdgeStashLogic` and live macOS
  behavior in `Sources/EdgeStash`.
- Preserve the local-first and permission boundaries in the product
  contracts.
- Do not import external scaffolding, reference code, or checkers.
- Do not commit unless the owner asks.

## Contract-first

- Do not deliver a material behavior change without a landed current or
  accepted target contract.
- Product intent, perceptual trade-offs, and risk acceptance belong to the
  owner.

## Experiments

The 2026-08-29 WindowServer-clipped slide and the 2026-08-30 present-only
hover path were discarded trials. Do not reintroduce them without a new
owner-accepted contract.

## Verification

Before committing, run the expectation check:

```bash
./scripts/check-expectations.sh   # presentation anchors + logic tests
```

It checks every presentation call site in `Sources/EdgeStash` against the
manifest in `docs/contracts/behavior-grammar.md`, enforces the local-first API
and English-copy checks, and runs `swift run EdgeStashLogicTests`. Rows marked
`executable=...` have automated cardinality tests; rows marked `structural-only`
check anchor presence only.

When the check reports a deviation, either fix the code or update the declared
entry in `docs/contracts/behavior-grammar.md` and state why.

Run `swift run EdgeStashLogicTests` for logic-only checks. App-target changes
also require a Debug build of `EdgeStash.xcodeproj`; visual and multi-display
changes require owner review on a Mac.

## Owner-runnable app

When the owner is asked to run a build, stage it with the same script and
the same three files.

```bash
./scripts/stage-app.sh          # Release (default)
./scripts/stage-app.sh Debug    # Debug; still the same output paths
```

Always tell the owner to quit the running EdgeStash and open
`dist/EdgeStash.app`. The zip is always `dist/EdgeStash.zip`.
`dist/CURRENT.txt` records configuration and build time.
