# [MANUAL_DROP_GUARD]

Reports one-field structs with a `Drop` impl that calls the generic closure they hold.

## [01]-[REASON]

One-field structs calling the closure they hold from `Drop` restate `core::mem::DropGuard`.

## [02]-[REWRITE]

```rust
struct OnExit<F: FnMut()>(F);

impl<F: FnMut()> Drop for OnExit<F> {
    fn drop(&mut self) { (self.0)() }
}
```

```rust
let guard = DropGuard::new((), |()| cleanup());
```

- Code disarming the guard calls `DropGuard::dismiss`
- Crates stating `rust-version` get reports once the replacing API is stable, and other crates get the `#![feature(..)]` the rewrite needs
- Diagnostics state the rewrite in their help, with no automatic fix
