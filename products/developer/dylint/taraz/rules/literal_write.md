# [LITERAL_WRITE]

Reports writing a literal through `Formatter::write_fmt` in place of `Formatter::write_str`.

## [01]-[REASON]

Literals need no formatting arguments, and `Formatter::write_str` writes them directly.

## [02]-[REWRITE]

```rust
write!(formatter, "plain")?;
```

```rust
formatter.write_str("plain")?;
```

- `cargo dylint --fix` applies the rewrite outside macro output
