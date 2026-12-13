# [BLOCKING_CALL_IN_ASYNC]

Reports blocking `std`, `fs_err`, `futures`, and `tokio` calls inside an async body.

## [01]-[REASON]

Blocking calls stall the runtime worker polling the future, and every task scheduled on that worker waits with it.

Generic I/O reports when a reader or writer holds a blocking handle, including through standard adapters.

Iteration over blocking I/O reports where it reads the handle. Creating a channel, socket, or file iterator defers its reads.

## [02]-[REWRITE]

```rust
async fn load(path: &Path) -> io::Result<String> { fs_err::read_to_string(path) }
```

```rust
async fn load(path: &Path) -> io::Result<String> { fs_err::tokio::read_to_string(path).await }
```

- Calls with no async counterpart run inside `tokio::task::spawn_blocking`
- Diagnostics name the blocking call, with no automatic fix
