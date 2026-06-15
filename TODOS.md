# TODOs

Deferred work that isn't on the critical path. Curated; not exhaustive.

### Wire Swift test targets into a Mac app project
**Priority:** P2
**Effort:** S
**Where to start:** `Sources/ControlMac/`, `Package.swift`
Once the Mac app moves from `swift run` to an Xcode-managed bundle (for
signing, entitlements, Sparkle), the existing `ControlCoreTests` need to
be reachable from the Xcode test scheme as well as `swift test`.

### iPhone app is paid + closed-source — split repos before scaffolding the iOS target
**Priority:** P1
**Effort:** M
**Where to start:** `Sources/ControlPhone/`, `Package.swift`, before phase 3/4 app shell
The iPhone companion ships as a **paid** App Store app, and its app-shell
source should be **closed** (open-core model — same shape as MioIsland's
paid Code Light). Today `Sources/ControlPhone/` (the SwiftUI cards, companion
model, seal/ingest engine, Live Activity) lives in this Apache-2.0 repo, so
its source is fully public. Apache permits selling the compiled app, but not
keeping the source closed while it sits here.
Decision to make **before** building the Xcode iOS app target (phases 3–4):
keep `ControlCore` (reducer, codecs, crypto, pairing) open in this repo, and
move the **app shell** — and likely the premium `ControlPhone` UI — into a
**separate private repo** that depends on `ControlCore` as a Swift package.
Retrofitting a repo split after the iOS target exists is painful; decide the
boundary first. Knock-on edits: comparison tables (README + Comparison.astro)
currently imply a free companion; `plan.md` phase 3/4 should note the split.

### Enforce `.editorconfig` in CI
**Priority:** P3
**Effort:** S
**Where to start:** `.github/workflows/`, `.editorconfig`
The file exists but nothing fails a PR when it's ignored. Add a
lightweight `editorconfig-checker` step so whitespace drift doesn't
land silently.

### Decide a real product name before v0.1
**Priority:** P1
**Effort:** S
**Where to start:** `plan.md` §9 Open items
`control-tower` is the working title in `README.md`. App Store
submission, the relay domain, and the installer URL all bake the final
name in; pick it before phase 8.

### Decide on a contributor channel
**Priority:** P3
**Effort:** S
**Where to start:** `CONTRIBUTING.md`
Right now the only contributor surface is GitHub PRs. Decide whether to
add GitHub Discussions, a Discord, or neither, and document it.

### Verify the site CSP doesn't block legitimate features
**Priority:** P2
**Effort:** S
**Where to start:** `site/public/_headers`
The Astro site sets a strict CSP. Smoke-test that fonts, prefers-color-scheme
flips, and any future embed (changelog images, code samples) all load
under it before phase 8.

## Deferred from the May 2026 refinement pass

Items the multi-agent audit flagged that were intentionally not
applied. Listed so they don't get forgotten.

### Add a Hero visual to the site
**Priority:** P2
**Effort:** M
**Where to start:** `site/src/components/Hero.astro`
The Hero is text-only because no real notch UI or Live Activity exists
to screenshot yet. When phase 2 produces a usable Mac shell, capture a
PNG mockup and slot it under the headline. Avoid faked screenshots —
ship one when the UI is real.

### Cut a v0.1.0 release tag when phase 1 is publicly announced
**Priority:** P2
**Effort:** S
**Where to start:** GitHub releases
Phase 1 is complete (spec, design memos, gates green) but the repo has
no tag. When the site goes public, cut `v0.1.0` with release notes that
link to the phase-1 changelog entry, so RSS subscribers and GitHub
watchers have a real milestone to anchor against.

### Reconcile Apple Watch scope between plan.md and docs/SCOPE.md
**Priority:** P2
**Effort:** S
**Where to start:** `plan.md`, `docs/SCOPE.md`
`plan.md` defers Watch to v0.5; `docs/SCOPE.md` lists it as v1
"phase-6-budget-permitting." Pick one and update both. The site's
Comparison row already says "soon · v0.5" — that's the honest answer
unless phase budget changes.

### Bilingual CONTRIBUTING / site once external contributors arrive
**Priority:** P3
**Effort:** M
**Where to start:** `CONTRIBUTING.md`, `site/src/content/changelog/`
English-only for now. If the user base or contributor pool tilts
non-English, add a zh-CN (or other) translation of CONTRIBUTING.md and
the changelog entries. Don't pre-translate — wait for demand signal.

### Pre-commit hook for accidental secret commits
**Priority:** P3
**Effort:** S
**Where to start:** `.git/hooks/pre-commit` or husky
`.gitignore` covers the known patterns (`*.p8`, `*.pem`, `.sparkle-keys/`).
A pre-commit grep would catch the case where someone stages a key from
outside the ignore patterns. Low ROI until phase 5 (APNs key) is in play.

### Sync the comparison table between README.md and Comparison.astro
**Priority:** P3
**Effort:** S
**Where to start:** `README.md`, `site/src/components/Comparison.astro`
Both render the same comparison data; CONTRIBUTING.md says drift is a
bug but nothing enforces it. Either extract the data to a shared JSON
file both consume, or add a CI check that diffs the row content. Manual
discipline is fine until the table grows.
