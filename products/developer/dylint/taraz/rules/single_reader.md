# [SINGLE_READER]

Reports crate-private free items and inherent methods with one reference site when their declarations can move to the reader.

## [01]-[REASON]

One reference can use the item where it is read. Distinct references can share one definition, including references within the same function.

Local enum dispatch can select separate implementations in the same module. Each implementation owns the callbacks and functions that carry out its branch.

Scopes that own a local recursive function keep it alongside the operation that invokes it.

Inherent methods that coordinate distinct foreign operations stay with the type that owns their cleanup.

Items read once inside a closure stay where moving their body to that read nests the reader past the 3 levels of `NESTED_LOGIC`, as no rewrite removes the level of a callback its owner runs the step in (`send_modify(|state| state.heard(event))`).

## [02]-[REWRITE]

```rust
fn trimmed(line: &str) -> &str { line.trim_end_matches('\r') }

fn lines(text: &str) -> Vec<&str> { text.lines().map(trimmed).collect() }
```

```rust
fn lines(text: &str) -> Vec<&str> { text.lines().map(|line| line.trim_end_matches('\r')).collect() }
```

- Diagnostics state the rewrite in their help, with no automatic fix
