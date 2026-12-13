# [PARTITION_BY_RESULT]

Reports `partition` calls splitting `Result` items by `is_ok`, `is_err`, or an `Ok` or `Err` pattern.

## [01]-[REASON]

Halves split by `is_ok` or an `Ok` pattern stay wrapped in `Ok` and `Err`, so each reader unwraps a variant the split already decided.

## [02]-[REWRITE]

```rust
let (passed, failed): (Vec<_>, Vec<_>) = results.into_iter().partition(Result::is_ok);
let values = passed.into_iter().map(Result::unwrap).collect::<Vec<_>>();
```

```rust
let (values, errors): (Vec<_>, Vec<_>) = results.into_iter().partition_result();
```

- Borrowed results map through `Result::as_ref` before `Itertools::partition_result`
- Diagnostics state the rewrite in their help, with no automatic fix
