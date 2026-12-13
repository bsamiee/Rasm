# [ASSERT_MATCHES]

Reports asserting a pattern through a boolean when the subject supports native pattern assertion.

## [01]-[REASON]

`assert_matches!` and `debug_assert_matches!` print the value that failed its pattern, where a boolean assertion prints `false`.

## [02]-[REWRITE]

```rust
assert!(value.is_some());
```

```rust
assert_matches!(value, Some(_));
```

- Custom messages carry over to the new assertion
- Diagnostics state the rewrite in their help, with no automatic fix
