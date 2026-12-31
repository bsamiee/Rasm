# [NEEDLESS_IMPORT_RENAME]

Reports named aliases in imports, re-exports, and explicit crate imports.

## [01]-[REASON]

Aliases add spellings for declarations. Module paths identify their owners when names collide.

## [02]-[REWRITE]

```rust
use core::mem::take as taken;
```

```rust
use core::mem::take;
```

- Qualify conflicting names with their owning modules
- Export an item under its declared name
- Anonymous imports bring traits into method scope or request linkage
- Self imports under the declared crate name let macros name their own crate
