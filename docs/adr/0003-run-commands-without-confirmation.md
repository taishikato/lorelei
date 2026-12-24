# Run voice commands without a confirmation from Lorelei

Accepted 2026-07-02.

A transcribed command runs as soon as the shortcut is released.
Two things protect the user: the approvals that Codex asks for, and Stop.
[ADR 0007](0007-never-ask-for-approval.md) later removed the approvals.

## Considered options

- Confirm each Codex request in Lorelei first, which an earlier version did.
  It asks for a second action on harmless requests too, and Codex already asks about the risky ones.

## Consequences

- Routing must fail toward less access.
  Questions are matched before actions, and a command that matches nothing runs read-only (`SPEC.md` 2.1).
- From the moment of Stop, Lorelei must refuse the turn's approvals and `lorelei.*` calls, even while Codex is still ending the turn (`SPEC.md` 2.3).
