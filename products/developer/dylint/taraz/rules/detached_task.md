# [DETACHED_TASK]

Reports task and thread handle drops that detach work, and `JoinSet::detach_all` calls.

## [01]-[REASON]

Dropping a task or thread handle detaches its work: panics and errors go unobserved, and nothing waits for it at shutdown.

Reading the handle's ID or completion flag leaves it in the same scope. Join the handle or hand it to an owner that joins it.

## [02]-[REWRITE]

```rust
fn start() { tokio::spawn(work()); }
```

```rust
fn start(tasks: &mut JoinSet<Result<(), Failure>>) { tasks.spawn(work()); }
```

- Owners join each handle they hold (`JoinSet`, `JoinQueue`, `TaskTracker`) and read its outcome
- Diagnostics name the dropped handle, with no automatic fix
