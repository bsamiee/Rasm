# [MANUAL_DROP_GUARD]

Reports private one-field guards whose destructor only calls the closure they own.

## [01]-[REASON]

`core::mem::DropGuard` runs its closure on drop and destroys captured values. A `ManuallyDrop` callback keeps its captures alive unless the destructor takes or drops them.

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
