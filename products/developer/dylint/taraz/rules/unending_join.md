# [UNENDING_JOIN]

Reports joined futures draining a `watch` or `broadcast` stream with a sender that outlives the join.

## [01]-[REASON]

`watch` and `broadcast` streams end when every sender drops. A sender held across the join keeps it pending, including when the drain filters or transforms the values.

## [02]-[REWRITE]

```rust
let (sender, received) = broadcast::channel::<u32>(4);
let (seen, ()) = tokio::join!(BroadcastStream::new(received).count(), work(&sender));
```

```rust
let (sender, received) = broadcast::channel::<u32>(4);
let raced = future::select(pin!(BroadcastStream::new(received).count()), pin!(work(&sender))).await;
```

- Joins race the draining call against the pinned remaining futures through `futures::future::select`
- Diagnostics state the rewrite in their help, with no automatic fix
