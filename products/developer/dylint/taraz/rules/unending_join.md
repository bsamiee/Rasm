# [UNENDING_JOIN]

Reports joined futures draining a `watch` or `broadcast` stream with a sender that outlives the join.

## [01]-[REASON]

`watch` and `broadcast` streams end when every sender drops. A sender held while the join runs keeps its drain pending, including through filters and transforms.

## [02]-[REWRITE]

```rust
let (sender, received) = broadcast::channel::<u32>(4);
let (seen, ()) = tokio::join!(BroadcastStream::new(received).count(), work(&sender));
```

```rust
let (sender, received) = broadcast::channel::<u32>(4);
let (seen, ()) = tokio::join!(
    BroadcastStream::new(received).count(),
    async move { work(&sender).await },
);
```

- Move the last sender into the producer so the drain sees channel closure after the producer returns
- Race the drain against completion only when the consumer can discard pending values
- Diagnostics state the rewrite in their help, with no automatic fix
