# Security policy

## Supported versions

| Version | Status |
|---|---|
| v0.x (pre-development) | Phase 1 only; no deployed runtime yet |
| Future v0.1+ | Will receive security fixes; policy will be revised when phase 5 (relay + APNs) ships. |

## Reporting a vulnerability

Until v0.1 ships, the public attack surface is limited to source code —
there is no deployed relay, no signed apps, no users at risk. Report by
emailing `hh3043@nyu.edu` or opening a GitHub issue prefixed with
`[security]`. Don't post exploit details publicly until we acknowledge.

## Scope

In scope:

- The relay Worker code (`relay/`).
- The Swift cryptography: X25519 pairing handshake, AES-256-GCM
  transport (`Sources/ControlCore/` and downstream).
- The Python edge daemon (`remote-bridge/`).
- The hook shims (must fail open within 200 ms).

Out of scope (pre-v1):

- Denial-of-service against unhosted infrastructure.
- Theoretical issues in unwritten code.

## Disclosure timeline

90 days from acknowledgment to public fix. Critical issues may publish
sooner; non-exploitable issues may be tracked openly.

## Hard invariants

- Hooks fail open within 200 ms.
- Mac is the only source of truth.
- One reducer.
- E2E encryption is non-optional.
- Local-first.

A patch that erodes any of these is a security bug, not a refactor.
