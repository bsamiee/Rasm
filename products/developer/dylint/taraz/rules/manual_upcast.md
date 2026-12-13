# [MANUAL_UPCAST]

Reports trait methods returning `self` as an object of a supertrait or of `Any`.

## [01]-[REASON]

Trait upcasting and unsizing coercion convert a value to a supertrait object or `Any` without a method returning `self`.

## [02]-[REWRITE]

```rust
trait Shape: Display {
    fn as_display(&self) -> &dyn Display;
}
```

```rust
trait Shape: Display {}

fn shown(shape: &dyn Shape) -> &dyn Display { shape }
```

- Call sites coerce the receiver in place of calling the method
- Diagnostics state the rewrite in their help, with no automatic fix
