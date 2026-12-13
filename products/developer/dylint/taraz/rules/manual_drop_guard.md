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
let guard = DropGuard::new(cleanup, |mut cleanup| cleanup());
```

- `DropGuard::dismiss` returns the stored callback. With an optional callback, run the present value in the drop closure.
