# [REEXPORTED_DEPENDENCY]

Reports exported `use` items naming a dependency's module, glob, value, or macro, or a dependency type or trait no exported signature names.

## [01]-[REASON]

Re-exported dependency modules, globs, values, macros, and types no exported signature names tie the crate's API to that dependency without serving it.

## [02]-[REWRITE]

```rust
pub use futures::future::join;
pub use itertools;
```

```rust
use futures::future::join;
use itertools::Itertools as _;
```

- Consumers depend on the dependency and import it themselves, and types an exported signature names stay re-exported
- Diagnostics state the rewrite in their help, with no automatic fix
