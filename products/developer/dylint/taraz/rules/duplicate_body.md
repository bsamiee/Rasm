# [DUPLICATE_BODY]

Reports functions and methods that repeat the body and signature of another function.

## [01]-[REASON]

Repeated bodies drift apart once one copy changes, and each copy adds code to read and test.

Equal source spellings can refer to different declarations. The comparison resolves each name and keeps arithmetic with order-sensitive operands apart.

## [02]-[REWRITE]

```rust
impl Route {
    fn path(&self) -> String { self.segments.join("/") }

    fn url_path(&self) -> String { self.segments.join("/") }
}
```

```rust
impl Route {
    fn path(&self) -> String { self.segments.join("/") }
}
```

- Callers of the repeated function call the kept one, and impls of one trait repeating a method body move it into the trait as its default
- Diagnostics state the rewrite in their help, with no automatic fix
