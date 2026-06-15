# Contributing to control-tower

Phase-1 ground rules. These will harden once we have more than one
contributor; for now they exist so that future-us (and any early
collaborators) inherit a consistent workflow.

See [`README.md`](./README.md) for the product summary and
[`plan.md`](./plan.md) for the phased v1 delivery plan.

## Dev environment

We pin Python and Node versions through a conda env so contributors
don't end up debugging "works on my Node 12" problems. The env is
removable in one command and does not touch your system Python or
system Node.

```bash
conda env create -f environment.yml
conda activate control-tower

# Per-project dev installs (run once after env activation):
cd remote-bridge && pip install -e ".[dev]" && cd ..
```

What the env provides:

- Python 3.11 (matches CI).
- Node 20 (matches CI; system Node may be older).
- `ruff` and `pytest` available globally inside the env.
- `pip` and `npm` for per-project installs.

What the env does **not** provide — you'll set these up separately:

- **Swift toolchain**: ships with Xcode 15+. `swift build` / `swift test`
  use this; conda does not manage it.
- **Xcode**: install from the App Store; needed for iOS targets and for
  notarisation.
- **Apple Developer credentials**: separate account ($99/yr), needed
  before phase 5 (APNs) and phase 8 (TestFlight).
- **Cloudflare account**: needed before phase 5 (relay deploy).

To remove the env: `conda env remove -n control-tower`.

If you don't have conda installed, get
[Miniforge](https://github.com/conda-forge/miniforge) (community-built,
defaults to conda-forge, no Anaconda licence to worry about).

## Worktree-per-branch

Every non-trivial change lives in its own git worktree, not on a
checked-out branch in the main clone. The pattern:

```
control-tower/                 # main worktree, always on main
control-tower-<branch-slug>/   # sibling worktree per feature/fix
```

Rationale: in-flight branches do not stomp on each other's build
artefacts (`.build/`, `node_modules/`, `.venv/`), and switching
context is `cd` instead of `git checkout`. Create with
`git worktree add ../control-tower-feat-foo feat/foo`, remove with
`git worktree remove` when the branch is merged.

## Branch naming

- `feat/<slug>` — new functionality.
- `fix/<slug>` — bug fixes.
- `docs/<slug>` — documentation only (including design memos).

Slugs are lowercase, hyphen-separated, and short enough to read in
`git branch` output.

## Commit messages

[Conventional Commits](https://www.conventionalcommits.org/):
`<type>(<scope>): <summary>`, with `type` drawn from `feat`, `fix`,
`docs`, `chore`, `refactor`, `test`, `build`, `ci`. Scope is the
sub-project (`mac`, `phone`, `core`, `bridge`, `relay`, `docs`,
`ci`) when one applies.

## Site

The promo site lives at `site/` (Astro + Tailwind, static, no third-party JS). Local workflow:

```bash
cd site
npm install              # first time only
npm run dev              # http://localhost:4321
npm run check            # astro check — strict TS + content schema
npm run build            # outputs to site/dist/
```

CI runs `npm run check` and `npm run build` on every PR that touches `site/**` (see `.github/workflows/site.yml`). On push to `main`, `.github/workflows/deploy-site.yml` publishes to GitHub Pages at `https://scaliaven.github.io/Reviewer-2`. One-time repo setup: Settings → Pages → Source: **GitHub Actions**. No deploy secret needed; the workflow uses the built-in `GITHUB_TOKEN`.

When you change the architecture diagram or the comparison table, update both `README.md` (ASCII version) and the matching component in `site/src/components/` in the **same PR**. They are duplicated intentionally for different audiences; drift between them is a bug.

When you ship a phase milestone, drop a new MDX file under `site/src/content/changelog/` named `YYYY-MM-phase-N-slug.mdx` matching the schema in `site/src/content/config.ts`.

## Don't commit secrets

The `.gitignore` excludes the following categories of file. If you
find yourself wanting to bypass any of these, stop and ask:

- APNs auth keys (`*.p8`).
- Sparkle update-signing keys (`.sparkle-keys/`, `*.pem`, `*.key`).
- Per-site X25519 secrets and any paired-device keying material.
- Cloudflare Worker local secrets (`relay/.dev.vars`).
- direnv local overrides (`*.envrc.local`).
- Anything matching `*-secret.*`.

If you suspect a secret has been committed, rotate it first and
discuss scrubbing history second. Rotation is fast; rewriting
history is not.

## Design memos are normative

The files under `docs/spec/` and `docs/design/` are the single source
of truth for their domain. If you change how a documented system
works (hook payload contract, NDJSON envelope shape, pairing
handshake, SSH bridge architecture), update the memo in the same PR.
Implementation that drifts from these memos is a bug — open an issue
and fix the code, or open a PR that updates the memo and explains
why.

Current normative memos:

- `docs/spec/hooks.md` — Claude Code hook payload contract.
- `docs/design/ssh-bridge.md` — remote-host architecture.
- `docs/design/protocol.md` — NDJSON envelope and state machine.
- `docs/design/pairing.md` — X25519 pairing handshake.

## Phase milestones and the site changelog

When a phase ships, land a new entry under
`site/src/content/changelog/YYYY-MM-phase-N-title.mdx` with
frontmatter matching `site/src/content/config.ts`. That entry
surfaces on `https://scaliaven.github.io/Reviewer-2/changelog`
and in `/control-tower/changelog.xml`. GitHub releases are for distribution artifacts;
site changelog entries are for narrative — the product story over
time. Both can coexist; one isn't a substitute for the other.

## Secret rotation

control-tower will eventually hold several long-lived secrets — the
Sparkle EdDSA private key for Mac auto-update, the APNs `.p8` signing
key for iPhone wakeups, and per-relay tokens. None of these exist yet
(phase 1 has no signed binaries and no deployed relay), but the
rotation procedure is the same shape regardless of which one leaks.
Below is the runbook by class.

**Sparkle EdDSA signing key (Mac auto-update).** If the private key
leaks: generate a new pair, rebuild the Mac app embedding the new
public key in `Info.plist`'s `SUPublicEDKey`, ship the rebuild as a
hand-side-loaded update (Sparkle won't auto-update because old
clients trust the old key), and let the old key remain decommissioned
with no signed artifacts. There is no graceful rotation of an
embedded public key — users must install the rebuild manually.

**APNs `.p8` signing key (iPhone wakeup, phase 5+).** Revoke the
leaked key in Apple Developer; generate a new one; update the relay's
secret store with the new key ID and team ID. There is no
client-side action — APNs key changes are invisible to paired
iPhones, but in-flight tokens may fail until the relay restarts.

**Per-relay tokens (Cloudflare API, future).** Rotate via the
Cloudflare dashboard; update `wrangler.toml` or the GitHub Actions
secret used to deploy. Old tokens stop working immediately; no
user-visible effect.

If a private key is committed to the repo by mistake, treat it as
leaked even if you immediately revert — assume the world saw it.
Git history is forever.
