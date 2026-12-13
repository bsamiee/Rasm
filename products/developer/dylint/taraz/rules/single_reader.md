# [SINGLE_READER]

An inherent method that coordinates multiple foreign operations stays with the type that owns their cleanup.
Reports crate-private free items and inherent methods with one reference site when their declarations can move to the reader.

## [01]-[REASON]

One reference can use the item where it is read. Distinct references can share one definition, including references within the same function.

Local enum dispatch can select separate implementations in the same module. Each implementation owns the callbacks and functions that carry out its branch.

Scopes that own a local recursive function keep it alongside the operation that invokes it.

## [02]-[REWRITE]

```rust
fn trimmed(line: &str) -> &str { line.trim_end_matches('\r') }

fn lines(text: &str) -> Vec<&str> { text.lines().map(trimmed).collect() }
```

```rust
fn lines(text: &str) -> Vec<&str> { text.lines().map(|line| line.trim_end_matches('\r')).collect() }
```

- Diagnostics state the rewrite in their help, with no automatic fix
