# [SINGLE_READER]

Reports a private function, inherent method, constant, or static when its single expression can move to its only reference site.

## [01]-[REASON]

Inline a calculation at its only use. Distinct sites can share a definition even inside the same function. A recursive call also counts as a use, including one inside a closure. The recursive definition must remain callable after the outer call.

Local bindings, statement sequences, loops, and explicit unsafe blocks keep their own scope and evaluation order. A decision over a workspace enum belongs with its operation. Resource release and dispatch across foreign operations also keep their definition.

The rule uses the authored body inside an async function's generated future. It counts the nesting at every candidate reference, including a direct call. Keep the definition when its body and destination would exceed the limit in `NESTED_LOGIC`.

## [02]-[REWRITE]

```rust
fn trimmed(line: &str) -> &str { line.trim_end_matches('\r') }

fn lines(text: &str) -> Vec<&str> { text.lines().map(trimmed).collect() }
```

```rust
fn lines(text: &str) -> Vec<&str> { text.lines().map(|line| line.trim_end_matches('\r')).collect() }
```

- Diagnostics state the rewrite in their help, with no automatic fix
