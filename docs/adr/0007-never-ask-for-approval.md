# Never ask the user for an approval

Accepted 2026-12-24.
It replaces [ADR 0006](0006-show-every-approval-request.md).

Lorelei answers every request from Codex by itself and has no approval buttons.
It accepts what a tool asks before it runs, such as Computer Use asking to control an app, and accepts it for the session when Codex offers that.
It does not accept a request that only the user can answer, such as a sign-in page or an open question.
It declines a request to act outside the turn's sandbox, and tells Codex not to send one.

## Why

Codex asks before every Computer Use step until an answer covers the session.
In a measured run that made Keynote slides, at least 8 requests came in the first 44 seconds, and Lorelei waited 23 of those seconds for clicks.
A user who speaks a command has already asked for the action, and a request names only the app, not what will happen in it.

Codex also allows only 10 requests in one tool call.
After that the call fails with 'input_required did not complete within 10 MRTR rounds', and the next Computer Use call does not return.
With an answer for each request, 3 of 3 Keynote runs stopped there.
With an answer for the session, Codex asked once (Codex CLI 0.180.0-alpha.5.1).

## Considered options

- Show every request, as ADR 0006 did.
  A task of several steps then needs a person at the mouse.
- Ask once per turn for a list of apps.
  Codex does not send the list before it starts, so Lorelei would have to guess it.
- Accept everything, also commands outside the sandbox.
  A misheard command could then change any file without a trace on the screen.

## Consequences

- Stop is the user's only control over a running turn.
- An accepted tool prompt can have an effect outside the Mac, for example when a connected service asks before it sends a message.
- A task that needs a command outside the sandbox cannot finish.
