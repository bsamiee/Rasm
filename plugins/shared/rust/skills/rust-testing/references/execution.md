# [EXECUTION]

Choose the smallest caller-visible witness for a type restriction, suspension point, thread interleaving, or unsafe boundary. Use an ordinary runtime case for the permitted operation's effects and a compiler test for a caller that must be rejected.

## [01]-[TYPE_CONTRACTS]

Pair the legal state transition with a caller that tries the protected operation one step too early. A completed HTTP request exposes the parts its builder assembles first.

```rust
fn main() -> Result<(), http::Error> {
    let draft = http::Request::builder().uri("/chunks");
    let (parts, ()) = draft.body(())?.into_parts();
    assert_eq!(parts.uri.path(), "/chunks");
    Ok(())
}
```

```compile_fail
let draft = http::Request::builder().uri("/chunks");
let _ = draft.into_parts();
```

- Use a `compile_fail` doctest for public misuse a reader is likely to try. It accepts any compilation error. Keep the same imports, feature context, and setup in the passing example so the forbidden operation is the cause of failure
- Use `trybuild` for the error and span a derive, macro, or type-driven API must present. Its `compile_fail` cases compare adjacent `.stderr` files. Add a neighboring `pass` case for the corrected call and review changed diagnostics against the misuse
- Test the restrictions that carry consequences for callers, such as a scoped loan escaping, a consumed handle being reused, or a builder step being skipped. Check a promised auto trait through a consumer with that bound, such as a spawned future or a handle passed to a worker
- Runtime errors during a permitted transition take ordinary cases. Assert the error and the old state or retry handle when the API preserves them

[Rustdoc doctest attributes](https://doc.rust-lang.org/rustdoc/write-documentation/documentation-tests.html#attributes) · [Trybuild diagnostics](https://docs.rs/trybuild/latest/trybuild/) · [HTTP request builder](https://docs.rs/http/latest/http/request/struct.Builder.html#method.body)

## [02]-[SUSPENSION]

Hold the awaited input until the operation returns `Pending`. Drop the pending operation, release the input, then use the same handle to observe what survived. The transport supplies a frame header and a payload prefix, which the reader must retain across receive attempts.

```rust
use tokio_stream::StreamExt;
use tokio_test::{assert_pending, io::Builder, task};
use tokio_util::codec::{FramedRead, LengthDelimitedCodec};

#[tokio::test]
async fn cancelled_receive_keeps_a_partial_frame() -> Result<(), Box<dyn std::error::Error>> {
    let payload = b"chunk";
    let header = u32::try_from(payload.len())?.to_be_bytes();
    let (prefix, suffix) = payload.split_at(2);
    let (reader, mut peer) = Builder::new().read(&header).read(prefix).build_with_handle();
    let mut frames = FramedRead::new(reader, LengthDelimitedCodec::new());

    {
        let mut receive = task::spawn(frames.next());
        assert_pending!(receive.poll());
    }
    assert_eq!(frames.read_buffer().as_ref(), prefix);

    peer.read(suffix);
    drop(peer);
    let received = frames.next().await.transpose()?;
    assert_eq!(received.as_deref(), Some(payload.as_slice()));
    assert_eq!(frames.next().await.transpose()?, None, "closed peer sent one frame");
    Ok(())
}
```

- Separate waiting for capacity from waiting after ownership transfer. Before transfer, observe the item or permit that remains available. After transfer, observe the operation's delivery, retry, or cleanup guarantee
- When wakeup is the contract, retain the pending future, release its peer, and observe `task::Spawn::is_woken` before polling for the output
- Poll the same pinned future with a second context to test waker replacement. Release the peer after `Pending` and observe which waker receives the notification
- For a spawned task, use a channel or a permit to observe its entry into the intended phase, abort it, and await its join result before observing cleanup. A dropped Tokio `JoinHandle` detaches the task
- Give deadlines an in-memory peer and the paused Tokio clock. Use a real peer for kernel and protocol behavior

[FramedRead cancellation](https://docs.rs/tokio-util/latest/tokio_util/codec/struct.FramedRead.html#cancellation-safety) · [Scripted peer](https://docs.rs/tokio-test/latest/tokio_test/io/struct.Builder.html#method.build_with_handle) · [Tokio test task](https://docs.rs/tokio-test/latest/tokio_test/task/struct.Spawn.html) · [Tokio task cancellation](https://docs.rs/tokio/latest/tokio/task/struct.JoinHandle.html#method.abort)

## [03]-[INTERLEAVINGS]

Use one explicitly ordered scenario for a known race window and a Loom model when multiple schedules must preserve the same invariant. Model a small instance of the real synchronization code, with inputs fixed inside `loom::model` and all operations relevant to the schedule using Loom's threads, atomics, channels, and cells. Select these primitives by configuration at their module boundary so both builds exercise the same implementation.

- Start with the fewest actors that can change the outcome, such as one sender racing receiver shutdown. Assert that an accepted item can still be received exactly once and that the closed receiver eventually terminates
- Assert the outcome before a test-only join or barrier can make a missing synchronization edge appear. Join workers when their completion is part of the claim or needed for teardown
- Use a preemption bound for a model whose schedules are too numerous and record the bound with the result. Loom sees operations routed through its primitives and models a subset of weak-memory behaviors
- A test on the real runtime exercises its actual scheduler and I/O. Stress can expose occasional failures. Use a modeled or explicitly ordered witness to reproduce the failure independently of load

[Loom model and limitations](https://docs.rs/loom/latest/loom/#limitations-and-caveats) · [Tokio channel models](https://github.com/tokio-rs/tokio/blob/master/tokio/src/sync/tests/loom_mpsc.rs)

## [04]-[UNSAFE_BOUNDARIES]

Start from the invariant of the safe abstraction. Exercise permitted callers that reach the risky state, then run those same cases under Miri. An unsafe call in a fixture must satisfy its documented preconditions so a report identifies the implementation under test.

- For aliasing and allocation lifetimes, keep split views, cloned handles, and borrows alive across the operation allowed to move or release storage. Read and write every surviving view whose validity the API promises
- For partial initialization and unwind, put a distinct observable drop token in each initialized slot. Induce failure at an initialization boundary the API permits, then compare the surviving contents and exactly-once drops with the expected initialized prefix
- Cover zero length and allocation boundaries where pointer arithmetic changes. A nonzero offset and an over-aligned element help expose assumptions that a base pointer or incidental allocator alignment would hide
- A Miri pass covers the paths and executions exercised. Retain the invariant argument for every permitted caller. Use `rust:rust-debugging` for Miri, native sanitizer selection, and interpreting their reports

[Miri coverage and limits](https://github.com/rust-lang/miri#readme) · [Bytes split cases](https://github.com/tokio-rs/bytes/blob/master/tests/test_bytes.rs)
