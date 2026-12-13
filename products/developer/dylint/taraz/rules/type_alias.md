# [TYPE_ALIAS]

Reports free and inherent associated aliases that rename an existing type, and trait aliases that rename one bound.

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
- Each trait implementation supplies the associated type its trait declares
- Trait aliases composing distinct bounds keep the combined requirement in one place
- Opaque declarations own their type's identity, including inside another type
- Dependency macros own the aliases they generate even when they reuse source spans from their arguments
