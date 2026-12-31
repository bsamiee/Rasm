# [EFFECT_IN_RCU]

Reports sends and notifications to shared observers from an `ArcSwapAny::rcu` callback.

## [01]-[REASON]

Concurrent writers can force `rcu` to discard a proposed snapshot and run the callback again. Observers can receive duplicate notifications or learn about a change before it commits.

Detection resolves synchronous channel and notification APIs on receivers captured by the callback, reached through the published snapshot, or stored in a static. It checks closures declared and invoked synchronously within the callback. Proposed snapshots can hold channels created inside the callback and async send futures constructed for later execution.

## [02]-[REWRITE]

```rust
counter.rcu(|count| {
    changed.notify_waiters();
    Arc::new(**count + 1)
});
```

```rust
counter.rcu(|count| Arc::new(**count + 1));
changed.notify_waiters();
```

- When an update can be a no-op, use the previous value returned by `rcu` to check whether the successful attempt changed it
- Diagnostics state the rewrite in their help, with no automatic fix
