# [SINGLE_READER]

Reports crate-private free items and inherent methods with one reference site when their declarations can move to the reader.

## [01]-[REASON]

One reference can use the item where it is read. Distinct references can share one definition, including references within the same function.

## [02]-[REWRITE]

```rust
fn trimmed(line: &str) -> &str { line.trim_end_matches('\r') }

fn lines(text: &str) -> Vec<&str> { text.lines().map(trimmed).collect() }
```

```rust
fn lines(text: &str) -> Vec<&str> { text.lines().map(|line| line.trim_end_matches('\r')).collect() }
```

- Diagnostics state the rewrite in their help, with no automatic fix
