# [OPTION_FIELDS_AS_RESULT]

Reports private `Option` value and `Option` error field pairs when every construction sets exactly one of them.

## [01]-[REASON]

Separate optional fields allow simultaneous success and failure and permit a record without an outcome. `Result` encodes success and failure as exclusive cases.

## [02]-[REWRITE]

```rust
struct Parsed {
    port: Option<u16>,
    failure: Option<ParseIntError>,
}
```

```rust
struct Parsed {
    port: Result<u16, ParseIntError>,
}
```

- Records with a serialization contract, an explicit representation, or a `Default` implementation stay unreported
- Diagnostics state the rewrite in their help, with no automatic fix
