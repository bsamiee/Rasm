# [NEEDLESS_IMPORT_RENAME]

Reports `use .. as` renames of imports with a name that collides with no other item in scope.

## [01]-[REASON]

Renames no name clash forces make readers map two names to one item, and searches for the item miss the alias.

## [02]-[REWRITE]

```rust
use core::mem::take as taken;
```

```rust
use core::mem::take;
```

- Diagnostics state the rewrite in their help, with no automatic fix
