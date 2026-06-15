---
name: Bug report
about: Something is broken or wrong
labels: bug
---

## Which phase / surface?

(e.g., site, relay, Mac app, remote-bridge, design memo)

## What you expected

## What actually happened

## Reproduction steps

1.
2.
3.

## Environment

- macOS version (`sw_vers`):
- Arch (`uname -m`):
- Swift version (`swift --version`):
- Node version if site-related (`node --version`):

## Logs / screenshots (optional)

## Hard invariant check

Did any of the 5 hard invariants get violated? See `SECURITY.md`.

- [ ] Hooks fail open within 200 ms
- [ ] Mac is the only source of truth
- [ ] One reducer
- [ ] E2E encryption is non-optional
- [ ] Local-first
