# [SHORT_CIRCUITED_JOIN]

Reports completed native future batches collected into a `Result` that keeps only the first error.

## [01]-[REASON]

Joining a batch runs each future to completion. Collecting outcomes into `Result` keeps the first error, including when collection runs through `process_results`.

Inputs that yield at most one future can produce at most one error.

## [02]-[REWRITE]

```rust
async fn fetched(ids: Vec<u32>) -> Result<Vec<u32>, io::Error> { future::join_all(ids.into_iter().map(fetch)).await.into_iter().collect() }
```

```rust
async fn fetched(ids: Vec<u32>) -> Result<Vec<u32>, NEVec<io::Error>> { future::join_all(ids.into_iter().map(fetch)).await.into_iter().collect::<Validated<_, _>>().ok() }
```

- Diagnostics state the rewrite in their help, with no automatic fix
