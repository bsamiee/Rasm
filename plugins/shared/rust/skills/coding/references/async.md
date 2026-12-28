# [ASYNC]

## [01]-[CANCELLATION]

Cancellation stops polling an operation. Ownership determines whether the operation itself drops, and effects already applied can survive either outcome.

- `tokio::select!` drops its owned branches. Race a pinned reborrow with `as_mut()` to retain an operation, or use `future::select` to receive the losing future
- `timeout` returns an error on expiry. Drop the wrapper to drop its child, or recover the child with `into_inner` if you retain the wrapper
- Cancellation-safe operations such as `mpsc::Receiver::recv`, `TcpListener::accept`, and `Lines::next_line` can be recreated without losing an item
- A dropped `read_exact`, `read_line`, or `write_all` can lose track of partial progress. Retain the original future or store progress in the reader or writer
- Fixed-width integers take their typed read (`read_u8`, `read_u32_le`), one-byte reads losing nothing on drop and wider ones their partial bytes
- `mpsc::Sender::send` loses its message on drop, and a raced send awaits `reserve()` and sends through the `Permit` it returns
- Queued waits (`Mutex::lock`, `Semaphore::acquire`, `Notify::notified`, `Sender::reserve`) lose their queue position on drop
- Settle a race before flushing output. Keep a completed child's result with `maybe_done` when its parent can still be polled
- Arms returning differing future types meet as one `Either` through `left_future` and `right_future`
- Drop temporary allocations before an unrelated `.await`. A future's inline size excludes heap allocations it retains
- `Box::pin` enables recursion and type erasure. Boxing a child can shrink the parent future at the cost of a heap allocation

## [02]-[TASKS]

Use a `TaskTracker` to wait for active tasks when the service handles each task's outcome separately. Stop accepting before waiting for the tracker to empty.

```rust
async fn serve<H>(handler: Arc<H>, stop: CancellationToken, listener: TcpListener) -> io::Result<()>
where
    H: Handler<handle(..): Send> + Send + Sync + 'static,
{
    let tracker = TaskTracker::new();
    let accepted = TcpListenerStream::new(listener)
        .take_until(stop.cancelled())
        .try_for_each(|stream| {
            let handler = Arc::clone(&handler);
            drop(tracker.spawn(async move { handler.handle(stream).await }));
            future::ready(Ok(()))
        })
        .await;

    tracker.close();
    tracker.wait().await;
    accepted
}
```

`Handler::handle` is an async method returning `()` after handling the connection's outcome. The accept loop stops on cancellation or an accept error, then waits for accepted connections before returning the accept result.

- Classify retryable accept failures at the listener boundary when the server policy allows recovery
- `TaskTracker::close` enables `wait` to complete once the tracker is empty. Dropping the tracker leaves its tasks running
- `axum::serve(..).with_graceful_shutdown(stop.cancelled_owned())` stops accepting on the token and waits for open connections
- `drop_guard` (`drop_guard_ref` while a scope reads the token) cancels a scope's token and each child on every exit path
- `child_token` hands a consumer a token that cancels with its parent and never cancels the parent
- `JoinQueue` joins in spawn order and `JoinSet` in completion order. Dropping either requests cancellation of its remaining tasks
- Dropping a `JoinHandle` detaches the task. A running `spawn_blocking` closure outlives an abort and needs a way to finish
- Use `JoinSet` when the supervisor observes task results. `join_all` panics on a failed join, and `JoinHandle` errors can yield their original panic with `into_panic`
- `From<JoinError> for io::Error` erases the panic payload, so no join result converts through `io::Error::from`
- Tasks many holders share go in an `Arc<AbortOnDropHandle<T>>`, and the last holder's drop aborts the task
- Blocking threads read a stream as an iterator through `executor::block_on_stream`

## [03]-[SHUTDOWN]

Make shutdown escalation a single future beside the service. It starts the drain on the first signal and completes on a second signal or after the grace period.

```rust
async fn drained<F: Future>(
    grace: Duration,
    stop: &CancellationToken,
    signals: impl Stream + Unpin,
    serving: F,
) -> Option<F::Output> {
    let escalate = async {
        let mut signals = signals.chain(stream::pending());
        _ = signals.next().await;
        stop.cancel();
        tokio::select! {
            _ = signals.next() => (),
            _ = time::sleep(grace) => (),
        }
    };

    tokio::select! {
        biased;
        output = serving => Some(output),
        () = escalate => None,
    }
}
```

`drained(grace, &stop, signals, serve(handler, stop.child_token(), listener))` returns the serving output or abandons the drain. The pending tail keeps EOF from becoming a signal. The outer race polls the service first and drops it on escalation. A deadline that must also end detached tasks needs their own cancellation or abort path.

## [04]-[FAN_OUT]

Batches run one call per held item (a session, a peer, a replica), each call reaching its outcome:

```rust
pub async fn closed<S>(sessions: &[S]) -> Result<Vec<Summary>, NEVec<SessionError>>
where S: Session {
    future::join_all(sessions.iter().map(Session::close)).await.into_iter().collect::<Validated<Vec<_>, _>>().ok()
}
```

`Session::close` ends one session with its `Summary`:
- Pair a fixed set of independent effects with `join` or `tokio::join!`. Combine their outcomes after all finish. Sequence dependent effects with `.await?`
- Take `NonZero<usize>` for a required concurrency or batch bound. `ready_chunks(0)` panics
- Use `buffer_unordered` for completion order or `buffered` for input order. Preserve all failures when every initiated effect must finish
- Phases acting on what an earlier phase left run one fan-out each, `?` ending the run after the first phase holding a failure
- Worklists growing as items finish unfold over a `FuturesUnordered`, each step filling free slots up to the bound before awaiting one

| [INDEX] | [FOUND]                                                                                | [REBUILD]                                |
| :-----: | :------------------------------------------------------------------------------------- | :--------------------------------------- |
|  [01]   | Batch outcomes reduced by a `Result` collect, `process_results`, `fold`, or `try_fold` | `collect::<Validated<Vec<_>, _>>().ok()` |

## [05]-[STREAMS]

`tokio_stream::wrappers` adapt tokio's receivers, listeners, and intervals into streams:

```rust
pub fn sample<S>(sensor: &S, ticks: Interval) -> impl Stream<Item = Result<Reading, SensorError>>
where S: Sensor {
    IntervalStream::new(ticks).then(move |_| sensor.read())
}
```

`sample` consumes an `Interval` holding its period and missed-tick policy, and each tick yields a reading or an `Err` item while the stream continues:
- `interval` ticks at once, then each period, and `set_missed_tick_behavior` replaces its default `Burst` of missed ticks with `Delay` or `Skip`
- Consumers stop at the first `Err` through `try_for_each`, or record each failure and continue through `for_each` over a `match`
- Consume through the source's terminal result when the caller depends on complete delivery. An early item can precede a transport failure
- `ready_chunks(limit.get())` batches waiting items into one write or one commit per batch
- Sources of different item types merge in arrival order through `stream::select` into `Either` for a pair, `stream_select!` over an enum for more
- `stream_select!` polls its sources alike, where a nested `select` gives its outer source half the polls
- `chain(stream::iter([<Enum>::End]))` marks where one merged source ends
- Streams a program starts over time arrive on a channel and merge through `flatten_unordered(None)`
- Sources with a consumer each run as one `future::join` of their `for_each` calls
- `WatchStream::new` yields the held value and each change, `from_changes` the changes alone
- `watch` channels empty until their first value hold `Option<T>`
- Streams ending only with their sender (`WatchStream`, `BroadcastStream`) end beside other work through `take_until(stop.cancelled())`

Paged sources unfold into one stream of items:

```rust
pub fn listed<C>(catalog: &C) -> impl Stream<Item = Result<Item, SourceError>>
where C: Catalog {
    stream::try_unfold(Some(Cursor::default()), async |cursor: Option<Cursor>| {
        let page = OptionFuture::from(cursor.map(|key| catalog.page(key))).await.transpose()?;
        Ok(page.map(|Page { items, next }| (stream::iter(items).map(Ok), next)))
    })
    .try_flatten()
}
```

`page` returns its items beside the `next` cursor, `None` after the last page:
- `try_unfold` fetches a page only when the consumer polls past the previous one, and `take(n)` stops paging
- Failed pages end the stream after their `Err`

## [06]-[POLLING]

Use an `async` body for sequencing and an existing combinator for a named operation. Implement `poll` or `poll_next` when the type owns readiness, backpressure, or behavior at the poll boundary.

```rust
use std::{future::Future, pin::Pin, task::{Context, Poll}, time::Instant};

#[pin_project::pin_project]
struct Measured<F> {
    #[pin]
    inner: F,
    started: Instant,
    latency: metrics::Histogram,
}

impl<F: Future> Future for Measured<F> {
    type Output = F::Output;

    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let this = self.project();
        this.inner.poll(cx).map(|output| {
            this.latency.record(this.started.elapsed());
            output
        })
    }
}
```

The wrapper records time from `started` through readiness, including time between polls. It delegates wake registration to the child and records no sample for a dropped pending operation.

- Pin a local future with `pin!`. Reborrow with `as_mut()` for each poll or projection, and use `Option::as_pin_mut` to reach a pinned child held in an option
- Mark fields that must stay pinned with `#[pin]`. The projection lends those fields as `Pin<&mut _>` and other fields as `&mut _`. The generated `Unpin` implementation depends on the pinned fields alone
- Use `#[pin_project(PinnedDrop)]` with a `#[pinned_drop]` implementation when the destructor must work through a pinned receiver
- Give each phase of a poll state machine its own payload. After a child completes, `Pin::set` drops it in place before installing the next phase. `project_replace` also recovers unpinned fields from the outgoing state
- When the adapter owns readiness, register the current waker before returning `Pending`. Recheck readiness after registration when another thread can publish it concurrently
- Keep each poll bounded. Wake again before yielding when more work is ready and the poll's budget is spent

## [07]-[COMBINATORS]

Loops holding `.await` are streams, and `async` blocks that only await futures already built and combine their outputs are the future combinator, the body naming the form:

| [INDEX] | [BODY]                            | [FORM]                                                                                             |
| :-----: | :-------------------------------- | :------------------------------------------------------------------------------------------------- |
|  [01]   | One await per item, in order      | `stream::iter(items).then(step)`, `try_for_each` for fallible steps                                |
|  [02]   | Rounds threading state by value   | `stream::unfold(state, async \|state\| ..)`                                                        |
|  [03]   | Round loop ending with a value    | Rounds yielding `ControlFlow`, `try_filter_map(\|flow\| ready(Ok(flow.break_value()))).try_next()` |
|  [04]   | Poll on an interval               | `IntervalStream::new(interval).then(probe)` under `time::timeout_at`                               |
|  [05]   | Sources read together (`select!`) | `stream::select` of end-marked sources, then `try_fold` over state holding every sink              |
|  [06]   | One effect repeated on a schedule | `stream::once(ready(first)).chain(stream::repeat(period)).then(time::sleep)`                       |
|  [07]   | `join!` of built futures          | `future::join(a, b)`, `join_all` over a collection                                                 |
|  [08]   | Await, effect, return the value   | `future.inspect(\|_\| effect())`                                                                   |

Waits and checks every arm repeats are items of one stream, each arm returning its outcome alone:
- Arms each ending in `sleep(period).await` give their wait to the schedule stream, its `then(round)` running one round per tick
- `watch::Receiver::wait_for(predicate)` replaces a loop polling a watched value

## [08]-[SHARED_STATE]

Shared state takes the construct its access pattern names, and values changing together share one construct holding value and notification:

| [INDEX] | [ACCESS]                                      | [CONSTRUCT]                                     |
| :-----: | :-------------------------------------------- | :---------------------------------------------- |
|  [01]   | Read-mostly snapshot replaced whole           | `ArcSwap<T>`                                    |
|  [02]   | Latest value observed by many tasks           | `watch` channel                                 |
|  [03]   | Notifications whose readers can recover gaps  | `broadcast` channel                             |
|  [04]   | Commands serialized against one owner         | Task owning the state, `mpsc` in, `oneshot` out |
|  [05]   | Short edits no `.await` interrupts            | `std::sync::nonpoison::Mutex`                   |
|  [06]   | Keyed reads many threads run at once          | `papaya::HashMap`, `papaya::HashSet`            |
|  [07]   | Value set once, threads blocking on it        | `OnceLock<T>`, `set` and `wait`                 |
|  [08]   | Value set once, tasks awaiting it             | `tokio::sync::SetOnce<T>`, `set` and `wait`     |
|  [09]   | Keyed results with expiry and coalesced loads | `moka::future::Cache`                           |
|  [10]   | Reusable connections and handles              | `deadpool` pool                                 |

Owning tasks fold the request stream through a pure transition and answer each request on its `oneshot` sender:

```rust
pub async fn owned<S, C, R>(transition: impl Fn(S, C) -> (S, R), initial: S, requests: mpsc::Receiver<(C, oneshot::Sender<R>)>) -> S {
    ReceiverStream::new(requests)
        .fold(initial, |state, (command, reply)| {
            let (next, answer) = transition(state, command);
            ready(next).inspect(|_| _ = reply.send(answer))
        })
        .await
}
```

Transitions return the next state beside the reply, and a refused command keeps its state and answers with the refusal:
- State is the fold's accumulator, no lock guards it, and requests apply in arrival order
- Requesters send a command with the sender half of a fresh `oneshot::channel` and await the receiver
- Dropped receivers leave their command applied, and the fold returns the final state once every sender drops

Other constructs go through their own API:
- `ArcSwap::load` borrows a snapshot for a read with no `.await`, `load_full` returns an `Arc` held across one, and `store` replaces the whole value
- `ArcSwap::rcu` reruns its closure whenever another writer stores first, and the closure computes the next value alone
- `send_modify` edits a `watch` value in place and notifies on every call, and `send_replace` sets a new value
- `send_if_modified` notifies on a `true` closure return alone and returns that `bool`, which holds whether the edit changed the value
- `watch::Sender::send` discards its value while no receiver exists, and `send_replace` or `send_modify` keeps it for a later `subscribe`
- `broadcast::Receiver::recv` returns `RecvError::Lagged(n)` once `n` values passed unread, and a consumer needing each value resyncs from the owner
- `nonpoison::Mutex` state goes through `set`, `replace`, `get_cloned`, or `with_mut(mem::take)` (`lock_value_accessors`)
- Edits reading and writing the state run in one `with_mut`, one guard call stays `lock().call()`, and `nonpoison::RwLock` reads through `with`
- Counters sharded per thread index `thread::current_id().as_u64().get().wrapping_cast::<usize>() % N` into `CachePadded` cells
- `papaya::HashMap::pin` returns a guard that drops before the next `.await`, `pin_owned` a `Send` guard held across it
- `moka::future::Cache::try_get_with(key, load)` runs one load for concurrent callers of a missing key and caches only an `Ok`
- `try_get_with` returns `Result<V, Arc<E>>` with one failure every waiter shares, and a crate error variant holds the `Arc<E>` as its source
- `get_with_by_ref` and `try_get_with_by_ref` take a borrowed key and build the owned key on insertion alone
- Values `get` clones on each hit are an `Arc<T>` when large

## [09]-[TELEMETRY]

Values known after span entry fill a field the span declared empty:

```rust
#[tracing::instrument(skip_all, fields({ ACCOUNT } = %command.account, { BALANCE } = field::Empty))]
pub async fn deposited(deposit: &impl AsyncFn(Deposit) -> Result<Account, LedgerError>, command: Deposit) -> Result<Account, LedgerError> {
    deposit(command).await.inspect(|account| _ = Span::current().record(BALANCE, field::display(account.balance)))
}
```

Spans, events, metrics, and log fields read crate key constants (`ACCOUNT`, `BALANCE`):
- `opentelemetry_semantic_conventions::attribute` supplies each key it names (`{ SERVER_ADDRESS } = %address.ip()`)
- Keys the conventions lack or deprecate are crate constants beside the values a convention fixes (an operation name, bucket boundaries)
- Spans ending in failure take `OpenTelemetrySpanExt::set_status(Status::error(..))` and `ERROR_TYPE` from the error's classifier (`is_timeout`)
- Failures a program continues past record `%Report::new(error)` under `EXCEPTION_MESSAGE` through `unwrap_or_else(|error| tracing::debug!(..))`
- Trace context crosses a wire through a propagator over the carrier itself (`HeaderExtractor(&headers)`, an `Injector` over a JSON object)
- Forwarded requests inject the current `Context` into the outgoing carrier
- Received spans take the extracted context as parent only where their carrier holds one
- Instrumented functions take `skip_all` and name each argument a span records in `fields`
- Spawned tasks start outside the caller's span, `in_current_span()` entering it and `instrument(span)` giving the task its own
- Pure functions emit nothing, and the boundary calling them records what they returned

## [10]-[POLICIES]

Applications compose each failure policy around a library's own error, retry running through `backon` with its schedule a parameter:

```rust
pub async fn fetched<S>(source: &S, schedule: impl BackoffBuilder, id: ItemId) -> Result<Item, SourceError>
where S: Source {
    (|| source.fetch(id)).retry(schedule).when(SourceError::is_transient).adjust(|error, planned| planned.map(|delay| error.retry_after.unwrap_or(delay))).await
}
```

`when` names the failures that repeat, `retry_after` holds a server's `Retry-After` delay, and `adjust` replaces only a planned delay:
- `adjust` returning `Some` where the schedule gave `None` retries past its end
- `ExponentialBuilder` multiplies each delay as `f32` seconds, and a first delay `f32` cannot hold exactly (100 ms) drifts by nanoseconds each step
- `retry` takes any `Duration` iterator as schedule, and exact delays a test or protocol fixes step by `iter::successors` over `checked_mul`
- `notify` records each retried failure with the delay before its retry
- Waits sleep on the runtime clock, and dropping the retry future cancels its pending wait
- `TryFutureExt::or_else` runs a lower-priority fallback after the preferred effect fails, each policy reading only the result it wraps
- One `timeout` bounds every step of the future it wraps, and steps in separate calls share one deadline `Instant` through `timeout_at`
- Served routes take the same policies as `tower` layers on one `ServiceBuilder` (`load_shed`, `concurrency_limit`, `timeout`), outermost first
