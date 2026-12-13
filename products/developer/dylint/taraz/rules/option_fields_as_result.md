# [OPTION_FIELDS_AS_RESULT]

Reports `Option` value and `Option` error field pairs that every construction sets exactly one of.

## [01]-[REASON]

Value and error `Option` pairs set one at a time hold two states no construction builds, where one `Result` field holds the two valid ones.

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

- Diagnostics state the rewrite in their help, with no automatic fix
