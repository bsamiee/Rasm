# [RUST_ASYNC]

## [01]-[PROGRESS]

Break after the relevant `.await` to catch resumption. A breakpoint on the async function can stop at future construction. While it is suspended, inspect the owner's saved coroutine state. A multithreaded runtime can resume a `Send` task on another worker.

- A poll that never returns -> sample worker stacks and identify synchronous I/O, lock waits, or CPU work inside the poll
- `Pending` after readiness with no later poll -> follow readiness publication, registration of the most recent context's waker, and submission to the ready queue
- Readiness between the first read and registration -> trace the readiness recheck that closes the gap, as in Tokio's `mpsc` receiver
- Repeated polls without progress -> correlate the pending operation with its producer. Multiple wake calls can coalesce into one poll

On supported Linux targets Tokio's `Handle::dump` re-polls tasks to collect await traces. Enable Tokio's `taskdump` feature and compile it with `--cfg tokio_unstable`. Keep debug info in the executable with a nonzero `debug` level and `split-debuginfo = "off"`.

- Await a current-thread dump from the runtime being dumped. Bound the wait with a timeout where the runtime can still drive the timer
- Read OS thread stacks when the workers cannot drive the runtime. Follow the owning task's await chain for nested futures and local executors missing from the dump

## [02]-[SUSPENDED_STATE]

For a non-`Send` future, use the compiler's await note to find the capture or local held across suspension. Trace that value to the operation that owns it.

- For a held lock or allocation, find the owner's drop scope. A loan can end before the owner drops
- For a large future, use `-Zprint-type-sizes` on the concrete coroutine to find its largest fields and variants. Measure heap allocations separately from the stored handles
- For an address-sensitive failure, trace the pinned pointee and fields reached through structural projections. Moving the handle preserves those addresses. `Pin::set` drops the old value in place before replacement. Trace unsafe replacement or reuse to the old value's destructor

## [03]-[CANCELLATION]

At a timeout or losing branch, trace the owner of the future. An owned future can drop with the loser. A borrowed future stays with its caller. A handle can outlive the race and refer to a separately scheduled task.

- Partial transfer -> locate progress in the future, caller state, and transport. A retry starts with the surviving state and completed external effects
- Resource still held -> follow the drop path for the suspension state
- Task still running -> dropping a Tokio `JoinHandle` detaches the task. `abort` requests cancellation at a point the runtime can regain control. Await the handle to observe termination. A started `spawn_blocking` closure needs its own stop mechanism

[Future polling](https://doc.rust-lang.org/nightly/std/future/trait.Future.html) · [Pin's drop guarantee](https://doc.rust-lang.org/nightly/std/pin/index.html#drop-guarantee) · [Tokio task dumps](https://docs.rs/tokio/latest/tokio/runtime/struct.Handle.html#method.dump)
