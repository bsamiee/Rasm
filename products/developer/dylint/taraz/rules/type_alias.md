# [TYPE_ALIAS]

Reports type aliases renaming a type every use can write directly.

## [01]-[REASON]

Aliases renaming a type make readers resolve a second name for a type each use can write.

## [02]-[REWRITE]

```rust
type Ports = Vec<u16>;
```

```rust
fn open(ports: Vec<u16>) -> Listener { Listener::bind(ports) }
```

- Each use writes the aliased type, and the alias is deleted
- Diagnostics state the rewrite in their help, with no automatic fix
