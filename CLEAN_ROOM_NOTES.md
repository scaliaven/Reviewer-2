# Clean-room notes

control-tower was built from the public Anthropic Claude Code
documentation and standard engineering primitives. It is not a fork or
port of any existing project.

## What clean-room means here

We read prior-art repositories for understanding — architecture, the
shape of the problem, the edge cases other people had already
discovered. We did not copy source code, type names, distinctive
identifiers, marketing copy, or visual assets from those projects into
this one. The license boundaries (CC BY-NC 4.0 on one prior project,
GPL v3 on the other) mean code-level borrowing is forbidden
regardless of intent; the clean-room posture exists so the question
"did anything cross the line" has an honest answer of "no, and here
is the audit trail."

## Prior art we acknowledge

### MioIsland (CC BY-NC 4.0)

Demonstrated the macOS-notch UI pattern for monitoring an AI coding
agent and showed that a polished commercial iPhone companion (their
"Code Light" app) is a viable product surface in this space. We
learned from the idea; we share no code. The non-commercial license
is the specific reason we couldn't fork: we want the paid-iPhone
outcome that license forbids.

### open-vibe-island (GPL v3)

Demonstrated agent-agnostic event modelling — a single envelope shape
that doesn't bake in any one runtime's vocabulary — and a
worktree-per-branch contributor workflow that keeps in-flight changes
from stomping on each other. We learned from the posture; we share no
code. GPL v3's copyleft would force the same license on every
downstream binary, including the iPhone app, which is incompatible
with our distribution plan.

## Where we deliberately depart

- **Apache 2.0 across all source.** Chosen specifically so a paid
  iPhone app on the App Store is unblocked while the Mac, relay, and
  remote-bridge stay open.
- **Claude Code only for v1.** Focus over breadth. The envelope is
  agent-agnostic so v1.x can add agents without redesign, but v1
  ships one.
- **Hub-relay topology with mandatory E2E.** A Cloudflare Worker +
  Durable Object brokers off-LAN traffic; the relay sees ciphertext
  only. Neither prior project ships this exact transport.
- **Mac as single source of truth via one reducer in `ControlCore`.**
  Session state mutates in exactly one place; Mac and iPhone share
  the reducer; UI is a pure projection. This eliminates per-runtime
  drift by construction.

## If you find a likeness

If you spot anything in control-tower source that resembles either
prior project's code in form (not just function) — type names,
structural arrangement, distinctive identifiers, comment phrasings,
copied algorithmic micro-patterns — open an issue with `[clean-room]`
in the title. We will investigate and, if warranted, rewrite. The
clean-room defense is only as strong as the audit trail; reports make
the trail stronger, they don't weaken it.
