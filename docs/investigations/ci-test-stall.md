# Why the tests stopped on CI and passed on a Mac

On 2026-12-24 the `test` job went silent about 40 seconds after the first test and ran into its 45-minute limit, twice in a row (runs 51509642016 and 51509241618, Xcode 26.6).
The same commit, `a427120`, passed on a 15-core Mac with Xcode 27.3 on macOS 27.3.1.

## Cause

The fake App Server transports waited for their next line with `try? await Task.sleep(for: .milliseconds(5))` in a loop.
In a cancelled task `Task.sleep` throws at once, and `try?` drops the error, so the loop never suspends: it turned 69,049 times in 500 ms.
Each such loop keeps one thread of the shared Swift concurrency pool for good, unless something terminates the transport.
`CompanionManager.stop()` cancels the turn but does not terminate the transport, and the Finder tests of PR 73 end with it.

The pool has about one thread for each core.
A Mac with 15 cores had enough threads left, and the CI runner did not.

| Commit | CPU after the last test | Suite with 3 pool threads |
| --- | --- | --- |
| `fdc9086`, the last green run | about 20% | passes in 8 s |
| `a427120` | about 420% | stops, with all 3 threads in `nextLine()` of a fake |
| `a427120` with the fix | about 1% | passes in 8 s, 3 of 3 runs |

A read from the real pipe behaves differently: after a cancellation it stays suspended until the pipe closes.
The fakes now do the same with `Arrival` in `TestSupport.swift`.

Four tests failed before the silence because they raced a real timer against a machine with no threads left.
They now use a signal or a time that the test sets.

`-default-test-execution-time-allowance 60` did not end the run.
It stops a single test that sleeps for 100 s, but no test timed out in the 132 s that the suite stood still with a full pool.
The likely reason is that the limit runs in the test process and needs a thread of the same pool.
So a silent job without a timeout message points to a full pool.

## To reproduce a stall like this

This gives the test host a pool with one thread, so a single loop that never suspends stops the suite:

```bash
TEST_RUNNER_LIBDISPATCH_COOPERATIVE_POOL_STRICT=1 xcodebuild test -project Lorelei.xcodeproj -scheme Lorelei \
  -destination 'platform=macOS' -derivedDataPath DerivedData
```

While it is silent, `sample <pid of the test host> 3` shows the loop on the thread whose queue name ends in `cooperative`.
