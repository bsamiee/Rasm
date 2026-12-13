# [REDUNDANT_ERROR_CONVERSION]

Reports `map_err` conversions that `?` applies, and hand-written `From` impls that a `#[from]` field replaces.

## [01]-[REASON]

`?` converts an error through `From` already, and a hand-written `From` wrapping its source in one variant restates `#[from]`.

## [02]-[REWRITE]

```rust
fn read(path: &Path) -> Result<String, Failure> { Ok(fs_err::read_to_string(path).map_err(Failure::from)?) }
```

```rust
fn read(path: &Path) -> Result<String, Failure> { Ok(fs_err::read_to_string(path)?) }
```

- Hand-written `From` impls delete once their variant's field takes `#[from]`, and `map_err` calls in a homogeneous `try` block give way to the block's named type (`try bikeshed <result> { .. }`)
- `cargo dylint --fix` deletes a `map_err` call `?` repeats outside macro output, and the other cases state their rewrite in help
