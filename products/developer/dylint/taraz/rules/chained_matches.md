# [CHAINED_MATCHES]

Reports repeated native pattern tests over the same stable subject.

## [01]-[REASON]

Pattern tests over one stable subject join in one `matches!` with an or-pattern.

## [02]-[REWRITE]

```rust
matches!(state, State::Ready(_)) || matches!(state, State::Waiting)
```

```rust
matches!(state, State::Ready(_) | State::Waiting)
```

- Negated chains joined by `&&` become one negated `matches!`
- `cargo dylint --fix` applies the rewrite outside macro output
