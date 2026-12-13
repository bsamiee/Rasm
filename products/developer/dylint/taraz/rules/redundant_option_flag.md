# [REDUNDANT_OPTION_FLAG]

Reports private `bool` fields that every construction sets from whether an `Option` field is `Some`.

## [01]-[REASON]

`bool` fields every construction sets from an `Option` field's state restate `is_some` or `is_none`, and can drift from it.

## [02]-[REWRITE]

```rust
struct Lookup {
    found: bool,
    value: Option<u32>,
}
```

```rust
struct Lookup {
    value: Option<u32>,
}
```

- Readers call `value.is_some()` or match `value`
- Records with a serialization contract, explicit representation, or `Default` implementation stay unreported
- Diagnostics state the rewrite in their help, with no automatic fix
