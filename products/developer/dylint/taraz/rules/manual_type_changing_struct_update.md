# [MANUAL_TYPE_CHANGING_STRUCT_UPDATE]

Reports struct literals copying each unchanged field from the same struct with other type arguments.

## [01]-[REASON]

Literals copying each unchanged field to change a struct's type arguments restate functional update syntax.

## [02]-[REWRITE]

```rust
fn send(self) -> Message<Sent> { Message { state: PhantomData, body: self.body, id: self.id } }
```

```rust
fn send(self) -> Message<Sent> { Message { state: PhantomData, ..self } }
```

- Crates stating `rust-version` get reports once the replacing API is stable, and other crates get the `#![feature(..)]` the rewrite needs
- Diagnostics hold the rewrite as a suggestion to review, as it can change meaning in some reported cases
