## Summary

What changes, in one paragraph.

## Why

Why now. Link to an issue or phase if applicable.

## Design memos touched

List any files in `docs/design/` or `docs/spec/` updated in this PR. If
you changed how a documented system works without updating its memo,
that's a bug.

## Verification

What you ran (`swift test`, `xcodebuild`, `pytest`, `npx vitest run`,
`npm run check`, etc.) and the result.

## Hard invariants

Confirm none of the 5 were eroded:

- [ ] Hooks fail open within 200 ms
- [ ] Mac is the only source of truth
- [ ] One reducer
- [ ] E2E encryption is non-optional
- [ ] Local-first

If one was — explain.
