# [EFFECT_IN_RCU]

Reports sends and notifications to shared observers from an `ArcSwapAny::rcu` callback.

## [01]-[REASON]

Concurrent writers can force `rcu` to discard a proposed snapshot and run the callback again. Observers can receive duplicate notifications or learn about a change before it commits.

The rule resolves synchronous channel and notification APIs and follows receivers captured by the callback, reached through the published snapshot, or stored in a static. It also checks closures declared and invoked synchronously within the callback. A channel created inside the callback and an async send future constructed for later execution can be part of a proposed snapshot.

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

When an update may be a no-op, use the previous value returned by `rcu` to determine whether the successful attempt changed it.
