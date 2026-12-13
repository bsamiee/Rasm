# [REFLEXIVE_ASSERTION]

Reports test assertions comparing one ordered primitive binding with itself.

## [01]-[REASON]

Primitive integers, characters, booleans, and strings equal themselves for every input. A test comparing one binding with itself passes for every result.

## [02]-[REWRITE]

```rust
let actual = decoded.len();
assert_eq!(actual, actual);
```

```rust
assert_eq!(decoded.len(), expected_count);
```

Derive the expected value from the operation's contract or assert an independent property of the result.
