# [MANUAL_SLICE_AS_ARRAY]

Reports `try_into` and `try_from` conversions checking a slice's length to view it as an array.

## [01]-[REASON]

Fallible conversions test a slice's length to view it as an array, which `as_array`, `first_chunk`, and `last_chunk` state.

## [02]-[REWRITE]

```rust
fn viewed(slice: &[u8]) -> Option<&[u8; 4]> { <&[u8; 4]>::try_from(slice).ok() }
```

```rust
fn viewed(slice: &[u8]) -> Option<&[u8; 4]> { <[_]>::as_array::<4>(slice) }
```

- Conversions handling the error in place of `ok` get the call in help, as `None` takes its handling
- `cargo dylint --fix` applies the rewrite outside macro output
