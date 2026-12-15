# [QUALIFIED_CLONE]

Reports `Clone::clone` called through a type or trait path on a shared borrow of its receiver, which method syntax resolves to the same impl.

## [01]-[REASON]

`Arc::clone(&handle)` and `handle.clone()` call one impl, and one spelling keeps clones of shared handles and owned values alike in a method chain.

## [02]-[REWRITE]

```rust
fn spawned(index: &Arc<Index>) -> JoinHandle<usize> {
    let index = Arc::clone(index);
    thread::spawn(move || index.len())
}
```

```rust
fn spawned(index: &Arc<Index>) -> JoinHandle<usize> {
    let index = index.clone();
    thread::spawn(move || index.len())
}
```

- Paths passed as a function value (`map(Arc::clone)`) stay, as no receiver exists to call on
- Receivers of a reference type, a deref coercion, or a type with an inherent `clone` stay, as method syntax resolves elsewhere there
- `cargo dylint --fix` applies the rewrite
