# [BLOCKING_CALL_IN_ASYNC]

Reports blocking `std`, `fs_err`, `futures`, and `tokio` calls inside an async body.

## [01]-[REASON]

Blocking calls stall the runtime worker polling the future, and every task scheduled on that worker waits with it.

`Read`, `Write`, and generic I/O functions use their input types to distinguish operating system handles from in-memory buffers.

## [02]-[REWRITE]

```rust
async fn load(path: &Path) -> io::Result<String> { fs_err::read_to_string(path) }
```

```rust
async fn load(path: &Path) -> io::Result<String> { fs_err::tokio::read_to_string(path).await }
```

- Calls with no async counterpart run inside `tokio::task::spawn_blocking`
- Diagnostics name the blocking call, with no automatic fix
