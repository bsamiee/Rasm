# [REDUNDANT_FIELD_WILDCARD]

Reports struct patterns naming a field as `_` beside the `..` that already skips it.

## [01]-[REASON]

`..` skips every field a pattern leaves unnamed. Writing `field: _` beside `..` restates that skip and reads as a field the arm tests.

## [02]-[REWRITE]

```rust
const fn level(point: &Point) -> bool { matches!(point, Point { z: 0, y: _, .. }) }
```

```rust
const fn level(point: &Point) -> bool { matches!(point, Point { z: 0, .. }) }
```

- Patterns naming every field without `..` stay, as they track each field the struct declares
- `cargo dylint --fix` deletes each `field: _`
