# [MANUAL_PARTITION]

Reports adjacent `filter` collections splitting one unchanged slice on a pure predicate and its negation.

## [01]-[REASON]

Two `filter` passes over one slice test each item twice, where `Iterator::partition` splits it in one pass.

## [02]-[REWRITE]

```rust
let blank = words.iter().filter(|word| word.is_empty()).copied().collect();
let filled = words.iter().filter(|word| !word.is_empty()).copied().collect();
```

```rust
let (blank, filled): (Vec<&str>, Vec<&str>) = words.iter().copied().partition(|word| word.is_empty());
```

- Diagnostics state the rewrite in their help, with no automatic fix
