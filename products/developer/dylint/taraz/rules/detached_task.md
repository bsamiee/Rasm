# [DETACHED_TASK]

Reports task and thread handle drops that detach work, and `JoinSet::detach_all` calls.

## [01]-[REASON]

Dropping a task or thread handle detaches its work: panics and errors go unobserved, and nothing waits for it at shutdown.

Shared borrows leave the handle in scope, including reads of its ID, completion flag, or thread.

## [02]-[REWRITE]

```rust
fn start() { tokio::spawn(work()); }
```

```rust
fn start(tasks: &mut JoinSet<Result<(), Failure>>) { tasks.spawn(work()); }
```

- Drain `JoinSet` to read task outcomes, or close a `TaskTracker` and await its `wait` future to wait for tracked tasks
- Diagnostics name the dropped handle, with no automatic fix
