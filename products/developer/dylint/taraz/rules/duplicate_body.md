# [DUPLICATE_BODY]

Reports functions and methods that repeat the body and signature of another function.

## [01]-[REASON]

Repeated bodies drift apart once one copy changes, and each copy adds code to read and test.

Duplicate-body detection follows resolved declarations, local bindings, and const parameter positions across different names. It compares operands in order when swapping them could change effects or overload dispatch.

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
