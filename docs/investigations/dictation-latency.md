# Why dictation pastes the raw text first

Measured on 2026-07-16, on macOS 26.5.2 with codex-cli 0.144.5 and gpt-5.5, which was the model at the time.
Twenty dictations of 10 to 25 words went into a focused text field.
The first two ran right after launch and are left out of the table, so each row covers 18 runs.

| Time | Median | 90th percentile |
| --- | --- | --- |
| Codex cleanup | 2998 ms | 5323 ms |
| Release to text on screen | 3242 ms | 5575 ms |

- Cleanup was almost all of the wait.
  The rest was about 250 ms in every run.
- The two runs after launch were not slower, so starting Codex earlier would not help.
- The budget was a median of 1500 ms for cleanup and 2500 ms in total, and both were missed.

Lorelei therefore pastes the raw transcript first and replaces it when the cleanup arrives (`SPEC.md` 4.1).
The raw text appeared after about 250 ms in a check of that version.

These numbers predate gpt-6.1-terra, so measure again before you use them for a new decision.
