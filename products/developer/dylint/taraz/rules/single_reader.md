# [SINGLE_READER]

Reports a private function, inherent method, constant or static whose single expression can move to its only reference site.

## [01]-[REASON]

Inline a calculation at its only use. Distinct sites can share a definition even inside the same function.

Local bindings, nested definitions and sequences of statements introduce a scope with its own evaluation order and lifetimes. Keep that scope with the operation it implements. Inspect the body of an async function inside the compiler's generated future.

Keep an implementation with the module that handles its enum variant. Keep a sequence of foreign calls with the type responsible for cleanup.

Keep a calculation separate when moving it inside a callback would exceed the limit in `NESTED_LOGIC`.

## [02]-[REWRITE]

```rust
fn trimmed(line: &str) -> &str { line.trim_end_matches('\r') }

fn lines(text: &str) -> Vec<&str> { text.lines().map(trimmed).collect() }
```

```rust
fn lines(text: &str) -> Vec<&str> { text.lines().map(|line| line.trim_end_matches('\r')).collect() }
```

- Diagnostics state the rewrite in their help, with no automatic fix
