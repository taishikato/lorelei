# Show every approval request to the user

Accepted 2026-12-16.
Superseded on 2026-12-24 by [ADR 0007](0007-never-ask-for-approval.md).
It replaces the automatic acceptance of repeated requests that was added on 2026-07-18.

Lorelei shows each approval request of the current command turn, and never reuses an answer for a later request.
`SPEC.md` 2.5 lists the requests it declines without showing them.

## Considered options

- Accept a request whose title matches one the user accepted in the same turn.
  Computer Use can ask several times in a turn, and this rule removed the repeats.
  Most titles are fixed for each kind of request, so one Accept also approved every later command of that turn unseen.
- Match on more fields, such as the question text.
  Two requests with the same text can still approve different actions.

## Consequences

- Computer Use may ask several times in one turn.
- A future fix must show the user the scope of what they allow.
