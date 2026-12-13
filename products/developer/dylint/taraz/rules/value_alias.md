# [VALUE_ALIAS]

Reports a binding that only copies an immutable value under a second name. Its uses consume the copy by value in the same body.

## [01]-[REASON]

Each use can read the existing value. Borrows, captures, moves, and snapshots of mutable state give the new binding its own role.

## [02]-[REWRITE]

```rust
let amount = LIMIT;
charge(amount);
```

```rust
charge(LIMIT);
```
