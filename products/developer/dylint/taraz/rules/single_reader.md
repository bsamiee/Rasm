# [SINGLE_READER]

Reports crate-private free items and inherent methods with one reader outside macro output, reading no item hidden from it, with no signature type of their module, read in no other module's enum branch.

## [01]-[REASON]

Crate-private items with one reader split one step across two places, where the reader's own chain holds it whole.

## [02]-[REWRITE]

```rust
fn trimmed(line: &str) -> &str { line.trim_end_matches('\r') }

fn lines(text: &str) -> Vec<&str> { text.lines().map(trimmed).collect() }
```

```rust
fn lines(text: &str) -> Vec<&str> { text.lines().map(|line| line.trim_end_matches('\r')).collect() }
```

- Diagnostics state the rewrite in their help, with no automatic fix
