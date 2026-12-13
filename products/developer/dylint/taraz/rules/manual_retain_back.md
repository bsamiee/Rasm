# [MANUAL_RETAIN_BACK]

Reports `pop_front` loops and `drain` calls keeping the last `n` elements of a `VecDeque`.

## [01]-[REASON]

`pop_front` loops and front `drain` calls restate `VecDeque::retain_back`.

## [02]-[REWRITE]

```rust
recent.drain(..recent.len().saturating_sub(kept));
```

```rust
recent.retain_back(kept);
```

- `cargo dylint --fix` applies the rewrite in crates linking `std`, and `no_std` crates get it as help
