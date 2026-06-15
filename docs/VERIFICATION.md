# Verification

What "done" means per phase. Each phase has an explicit gate so a
reviewer can decide green / red without re-deriving the plan.

## Phase 1 — Spec + scaffolding (complete)

Acceptance: every gate below passes locally and in CI on `macos-15` +
`ubuntu-24.04`.

```bash
swift build && swift test
# expected: ControlCore + ControlMac + ControlPhone + ControlHookMac
# all compile, 58 ControlCore tests passing, 0 failures.

cd remote-bridge && ruff check . && pytest -q
# expected: ruff clean, 33 tests passing, 0 failures.
# includes the fail-open and hook ↔ daemon round-trip suites.

cd site && npm run check && npm run build
# expected: astro check clean, site/dist/ produced, 0 errors.
```

If any of those drift, phase 1 is no longer green and the regression
blocks new work in adjacent phases.

## Phase 2 — Mac notch UI

Acceptance: a mock JSONL transcript replayed through the local hook
listener drives the Mac UI through every `SessionPhase` transition
(`.idle → .thinking → .runningTool(name) → .awaitingPermission(reqId)
→ .idle`), and an approve / deny from the notch round-trips back to
the hook within budget. Concrete commands land with the phase.

## Phase 3 — Pairing + LAN

Acceptance: six-digit pairing completes between Mac and iPhone on the
same Wi-Fi with the WAN interface disabled, derives the same `K_pair`
on both sides, and the iPhone receives `session.upsert` /
`session.event` envelopes over Bonjour TCP. Verified per
[`design/pairing.md`](./design/pairing.md).

## Phase 4 — Permission flow over LAN

Acceptance: a `permission.request` raised on the Mac surfaces on the
paired iPhone, the user's `permission.decision` returns to the Mac,
and the originating hook unblocks with the decision — all without
crossing the WAN.

## Phase 5 — Relay + APNs

Acceptance: with both devices on disjoint networks, off-LAN approve /
deny round-trips through the Cloudflare Worker; the relay logs
ciphertext envelopes only (no plaintext field ever written to
`console.log` or telemetry); APNs wakeup successfully resumes a
suspended iPhone client.

## Phase 6 — Live Activity / Dynamic Island

Acceptance: ActivityKit surface renders the active session and current
permission prompt; updates stay inside Apple's per-hour budget under a
synthetic burst test.

## Phase 7 — Remote-SSH bridge

Acceptance: the Python edge daemon, installed on a Linux VM via the
documented installer, registers with a paired Mac, surfaces a Claude
Code session running on that VM, and round-trips approve / deny end
to end.

## Phase 8 — Hardening + beta

Acceptance: closed TestFlight build distributed; crash reports (opt-in
only) surface in the configured channel; documented retry / backoff
behaviour holds under simulated network churn.

## Cross-cutting gates

These apply continuously, not per phase. Regression on any of them
is a security or correctness bug:

- **Hook fail-open budget.** The hook shim must return to the agent in
  under 200 ms when the listener is unreachable. See
  [`design/protocol.md`](./design/protocol.md) and
  [`design/ssh-bridge.md`](./design/ssh-bridge.md).
- **Relay confidentiality.** The relay must never log, persist, or
  expose plaintext payloads. See [`design/pairing.md`](./design/pairing.md)
  §5.10.
- **Pairing trust.** The pairing handshake must complete only over a
  confirmed-trusted transport — six-digit confirmation on both sides
  before any traffic key is committed. See
  [`design/pairing.md`](./design/pairing.md).
- **One reducer.** Session state mutates only through the reducer in
  `ControlCore`. UI on Mac and iPhone is a pure projection. See
  [`design/protocol.md`](./design/protocol.md).
