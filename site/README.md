# site/

Promo site for control-tower. Static Astro + Tailwind. No tracking, no
third-party JS, no email capture in v0.

## Develop

```bash
conda activate control-tower   # Node 20 + ruff + pytest
npm install                    # first time
npm run dev                    # http://localhost:4321
```

## Gate before committing

```bash
npm run check                  # astro check — strict TS + content schema
npm run build                  # outputs to dist/
```

CI runs the same two commands on every PR that touches `site/**` (see
`.github/workflows/site.yml`).

## Deploy

GitHub Pages, project page at `https://scaliaven.github.io/Reviewer-2`.
Deploy runs from `.github/workflows/deploy-site.yml` on push to `main`
when anything under `site/**` (or the workflow itself) changes.

One-time setup on the GitHub repo:

- Settings → Pages → Source: **GitHub Actions**.

No deploy secrets to manage; the workflow uses the built-in
`GITHUB_TOKEN` via `actions/deploy-pages`.

If the deployed URL changes (org rename, custom domain, etc.), update
`site:` and `base:` in `astro.config.mjs` in the same PR — canonical
URLs, OG tags, and the RSS feed all read from there.

The CSP and custom cache headers in `public/_headers` are a no-op on
GitHub Pages (Cloudflare-only). If headers become load-bearing,
revisit via `<meta http-equiv>` in `Base.astro` or move back to a host
that honors them.

## Editing checklist

When you touch the architecture diagram or the comparison table, update
the matching block in the repo root `README.md` in the **same PR**. They
are duplicated on purpose (different audiences); drift between them is a
bug.

When you add a phase milestone, drop a new MDX file under
`src/content/changelog/` with `YYYY-MM-phase-N-slug.mdx` and the
frontmatter schema in `src/content/config.ts`.

## What's intentionally absent

- No analytics SDK, no tracking pixel, no third-party fonts.
- No email capture / waitlist (GitHub star + RSS are the follow surfaces).
- No client-side router, no SPA, no hydration islands in v0.
